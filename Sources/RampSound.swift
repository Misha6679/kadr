import Accelerate
import AVFoundation

/// Растягивает и сжимает звук во времени, не меняя высоту: кладёт куски по 43 мс внахлёст
/// и каждый сдвигает туда, где его волна продолжает предыдущую.
enum TimeStretch {
    static let hop = 1024
    private static let reach = 512   // насколько кусок можно сдвинуть в поисках совпадения

    /// position — какой отсчёт исходника должен звучать в данном отсчёте результата.
    static func stretch(_ input: [[Float]], length: Int, position: (Int) -> Double) -> [[Float]] {
        let count = input.first?.count ?? 0
        guard count > 0, length > 0 else { return input.map { _ in [Float](repeating: 0, count: max(0, length)) } }
        let size = hop * 2
        let window = (0..<size).map { Float(0.5 - 0.5 * cos(2 * .pi * Double($0) / Double(size))) }

        // Поля тишины по краям, чтобы кусок никогда не вышел за массив.
        let pad = size + reach
        let edge = [Float](repeating: 0, count: pad)
        let channels = input.map { edge + $0 + edge }
        var mono = channels[0]
        for channel in channels.dropFirst() { vDSP.add(mono, channel, result: &mono) }
        var energy = [Double](repeating: 0, count: mono.count + 1)
        for index in mono.indices { energy[index + 1] = energy[index] + Double(mono[index] * mono[index]) }

        let frames = (length + hop - 1) / hop
        var output = [[Float]](repeating: [Float](repeating: 0, count: frames * hop + size), count: input.count)
        var match = [Float](repeating: 0, count: reach * 2 + 1)
        var previous: Int?
        for frame in 0...frames {
            let center = clamp(position(min(frame * hop, length)), 0, Double(count))
            let wanted = Int(center.rounded()) - hop + pad
            var start = wanted
            if let previous {
                let natural = previous + hop
                if abs(natural - wanted) <= reach {
                    start = natural   // прямое продолжение: на обычной скорости звук не меняется вовсе
                } else if natural + hop <= mono.count {
                    mono.withUnsafeBufferPointer { signal in
                        vDSP_conv(signal.baseAddress! + wanted - reach, 1, signal.baseAddress! + natural, 1,
                                  &match, 1, vDSP_Length(match.count), vDSP_Length(hop))
                    }
                    var best = -Double.infinity
                    for (shift, value) in match.enumerated() {
                        let from = wanted - reach + shift
                        let score = Double(value) / (energy[from + hop] - energy[from] + 1e-6).squareRoot()
                        if score > best { best = score; start = from }
                    }
                }
            }
            previous = start
            for channel in channels.indices {
                channels[channel].withUnsafeBufferPointer { source in
                    output[channel].withUnsafeMutableBufferPointer { target in
                        let place = target.baseAddress! + frame * hop
                        vDSP_vma(source.baseAddress! + start, 1, window, 1, place, 1, place, 1, vDSP_Length(size))
                    }
                }
            }
        }
        // Первый кусок начинается за hop отсчётов до начала.
        return output.map { Array($0[hop..<(hop + length)]) }
    }
}

/// Звук клипа с изменённой скоростью, готовый к укладке на дорожку одним куском. Системное растягивание хуже:
/// .spectral после каждой смены скорости молчит до полсекунды и съедает конец звука, .timeDomain фальшивит на стыках.
actor RampSound {
    static let shared = RampSound()
    static let rate = 48000.0

    private var ready: [String: Task<URL, Error>] = [:]
    /// Файлы нужны, пока открыто приложение: при первом обращении прошлые удаляются.
    private let folder: URL = {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("RampSound")
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }()

    /// Звук клипа от его начала, length — длина на таймлайне в тиках.
    func file(for clip: Clip, length: Int64) async throws -> URL {
        let ramp = clip.ramp.map { "\($0.time)x\($0.speed)" }.joined(separator: ",")
        let key = "\(clip.fileName):\(clip.inPoint):\(length):\(clip.speed):\(ramp)"
        let scale = Double(ticksPerSecond)
        guard clip.hasRamp else {
            let begin = Double(clip.inPoint) / scale, speed = clip.speed
            return try await file(key: key, from: clip.url, length: seconds(length)) { begin + $0 * speed }
        }
        let map = SpeedMap(clip.ramp, length: clip.sourceDuration)
        let base = map.played(at: clip.inPoint)
        return try await file(key: key, from: clip.url, length: seconds(length)) { map.source(at: base + $0 * scale) / scale }
    }

    /// Файл заданной длины. source переводит секунды результата в секунды исходника.
    private func file(key: String, from original: URL, length: Double, source: @escaping @Sendable (Double) -> Double) async throws -> URL {
        if let task = ready[key] { return try await task.value }
        let url = folder.appendingPathComponent("\(UUID().uuidString).caf")
        let task = Task.detached(priority: .userInitiated) {
            try await Self.render(original, length: length, source: source, to: url)
            return url
        }
        ready[key] = task
        do { return try await task.value } catch {
            ready[key] = nil
            throw error
        }
    }

    private static func render(_ original: URL, length: Double, source: (Double) -> Double, to url: URL) async throws {
        // Небольшой запас по краям, чтобы первый и последний куски не упирались в тишину.
        let from = max(0, source(0) - 0.1)
        let samples = try await SoundFile.read(original, from: from, to: source(length) + 0.1, rate: rate, channels: 2)
        let result = TimeStretch.stretch(samples, length: Int((length * rate).rounded())) {
            (source(Double($0) / rate) - from) * rate
        }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(1, result[0].count))),
              let channels = buffer.floatChannelData else { throw EditorError.export("не удалось подготовить звук") }
        buffer.frameLength = AVAudioFrameCount(result[0].count)
        for (index, channel) in result.enumerated() {
            channel.withUnsafeBufferPointer { channels[index].update(from: $0.baseAddress!, count: channel.count) }
        }
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: buffer)
    }
}

enum SoundFile {
    /// Отсчёты по каналам. Место каждого куска берётся из его времени: звук мог начаться позже картинки.
    static func read(_ url: URL, from: Double, to: Double, rate: Double, channels: Int) async throws -> [[Float]] {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw EditorError.noAudio }
        let count = max(1, Int(((to - from) * rate).rounded(.up)))
        var result = [[Float]](repeating: [Float](repeating: 0, count: count), count: channels)
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: CMTime(seconds: from, preferredTimescale: 48000),
                                       end: CMTime(seconds: to, preferredTimescale: 48000))
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels, AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw EditorError.export("звук клипа не читается") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? EditorError.export("звук клипа не читается") }
        let frame = 4 * channels
        while let sample = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            let size = CMBlockBufferGetDataLength(block) / frame
            guard size > 0 else { continue }
            var mixed = [Float](repeating: 0, count: size * channels)
            guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: size * frame, destination: &mixed) == noErr else { continue }
            let start = Int(((CMSampleBufferGetPresentationTimeStamp(sample).seconds - from) * rate).rounded())
            let range = max(0, -start)..<max(max(0, -start), min(size, count - start))
            for channel in 0..<channels {
                result[channel].withUnsafeMutableBufferPointer { target in
                    for index in range { target[start + index] = mixed[index * channels + channel] }
                }
            }
        }
        if reader.status == .failed { throw reader.error ?? EditorError.export("звук клипа не читается") }
        return result
    }
}
