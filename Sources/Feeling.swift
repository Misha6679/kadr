import AVFoundation
import CoreML
import SoundAnalysis

/// Заметная эмоция в промежутке файла: по лицу или по звуку.
struct Feeling: Codable, Equatable {
    var from: Double, to: Double
    var peak: Double          // где она сильнее всего
    var name: String
    var strength: Double      // 0...1

    /// Лицо в один момент: вероятности от модели.
    struct Look: Equatable {
        var time: Double
        var scores: [Double]  // в порядке Face.names
    }

    /// Отдельный кадр в профиль или с закрытыми глазами модель часто читает неверно. Поэтому верим только тому,
    /// что держится хотя бы на двух замерах подряд и хотя бы раз видно уверенно.
    static func join(_ looks: [Look], step: Double) -> [Feeling] {
        var result: [Feeling] = []
        for (kind, name) in Face.names.enumerated() {
            guard let name else { continue }
            var group: [Look] = []
            func close() {
                defer { group = [] }
                let steady = group.filter { look in group.contains { $0.time != look.time && abs($0.time - look.time) <= 1.5 * step } }
                guard let top = steady.max(by: { $0.scores[kind] < $1.scores[kind] }), top.scores[kind] >= 0.7 else { return }
                result.append(Feeling(from: max(0, group[0].time - step / 2), to: group[group.count - 1].time + step / 2,
                                      peak: top.time, name: name, strength: top.scores[kind]))
            }
            for look in looks.sorted(by: { $0.time < $1.time }) {
                if let last = group.last, look.time - last.time > 2.5 * step { close() }
                if look.scores[kind] >= 0.5 { group.append(look) } else if let last = group.last, look.time - last.time > 1.5 * step { close() }
            }
            close()
        }
        return result.sorted { $0.from < $1.from }
    }
}

/// Эмоция на лице. Модель FER+ (Microsoft, лицензия MIT) лежит внутри приложения, кадры никуда не уходят.
enum Face {
    /// Что показываем. Отвращение, страх и презрение модель различает плохо, о них молчим.
    static let names: [String?] = [nil, "радость", "удивление", "грусть", "злость", nil, nil, nil]
    static let side = 64

    private static let model: MLModel? = {
        guard let url = Bundle.main.url(forResource: "Emotions", withExtension: "mlmodelc") else { return nil }
        let setup = MLModelConfiguration()
        #if targetEnvironment(simulator)
        setup.computeUnits = .cpuOnly
        #endif
        return try? MLModel(contentsOf: url, configuration: setup)
    }()

    static var isReady: Bool { model != nil }

    /// box — лицо в долях кадра, начало внизу слева, как отдаёт Vision.
    /// Смотрим дважды, вплотную и с запасом: если ответы расходятся, среднее не дотянет до порога, и мы промолчим.
    static func scores(_ image: CGImage, _ box: CGRect) -> [Double]? {
        guard let near = answer(image, box), let far = answer(image, box.insetBy(dx: -0.15 * box.width, dy: -0.15 * box.height)) else { return nil }
        return zip(near, far).map { ($0 + $1) / 2 }
    }

    static func answer(_ image: CGImage, _ box: CGRect) -> [Double]? {
        guard let model, let pixels = crop(image, box),
              let input = try? MLMultiArray(shape: [1, 1, side as NSNumber, side as NSNumber], dataType: .float32) else { return nil }
        for (index, value) in pixels.enumerated() { input[index] = NSNumber(value: Float(value)) }
        guard let features = try? MLDictionaryFeatureProvider(dictionary: ["face": input]),
              let answer = try? model.prediction(from: features).featureValue(for: "scores")?.multiArrayValue, answer.count == names.count else { return nil }
        let values = (0..<answer.count).map { answer[$0].doubleValue }
        let top = values.max() ?? 0
        let powers = values.map { exp($0 - top) }, sum = powers.reduce(0, +)
        return powers.map { $0 / sum }
    }

    /// Квадрат вокруг лица, серый, 64×64, строки сверху вниз.
    static func crop(_ image: CGImage, _ box: CGRect) -> [UInt8]? {
        let width = Double(image.width), height = Double(image.height)
        let size = max(box.width * width, box.height * height)
        guard size >= 24 else { return nil }      // мельче — одни пятна
        let scale = Double(side) / size
        let left = box.midX * width - size / 2, bottom = box.midY * height - size / 2
        var bytes = [UInt8](repeating: 0, count: side * side)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: -left * scale, y: -bottom * scale, width: width * scale, height: height * scale))
            return true
        }
        return drawn ? bytes : nil
    }
}

/// Смех, аплодисменты и крики: звуки, по которым видно сильный момент. Распознаёт сам iPhone.
enum Reactions {
    /// Звуки, ради которых клип под музыкой не глушим.
    static let welcome: Set<String> = ["смех", "аплодисменты", "радостные крики"]
    private static let names: [String: String] = [
        "laughter": "смех", "giggling": "смех", "belly_laugh": "смех", "chuckle_chortle": "смех", "snicker": "смех", "baby_laughter": "смех",
        "applause": "аплодисменты", "clapping": "аплодисменты", "cheering": "радостные крики",
        "screaming": "крик", "shout": "крик", "yell": "крик", "children_shouting": "крик",
        "crying_sobbing": "плач", "baby_crying": "плач"
    ]

    private final class Listener: NSObject, SNResultsObserving {
        var found: [(from: Double, to: Double, name: String, score: Double)] = []
        let finished = DispatchSemaphore(value: 0)

        func request(_ request: SNRequest, didProduce result: SNResult) {
            guard let result = result as? SNClassificationResult else { return }
            for item in result.classifications.prefix(8) where item.confidence >= 0.6 {
                guard let name = names[item.identifier] else { continue }
                found.append((result.timeRange.start.seconds, result.timeRange.end.seconds, name, item.confidence))
            }
        }

        func request(_ request: SNRequest, didFailWithError error: Error) { finished.signal() }
        func requestDidComplete(_ request: SNRequest) { finished.signal() }
    }

    /// Ошибка не мешает автомонтажу: просто не будет подсказки. start — с какой секунды файла взят звук.
    /// nil — не успели, стоит попробовать в другой раз.
    static func find(_ samples: [Float], rate: Double, start: Double) -> [Feeling]? {
        guard samples.count > Int(rate * 1.5), let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let request = try? SNClassifySoundRequest(classifierIdentifier: .version1) else { return [] }
        request.windowDuration = CMTime(seconds: 1.5, preferredTimescale: 600)
        request.overlapFactor = 0.5
        let analyzer = SNAudioStreamAnalyzer(format: format), listener = Listener()
        guard (try? analyzer.add(request, withObserver: listener)) != nil else { return [] }
        let size = Int(rate * 10)
        for from in stride(from: 0, to: samples.count, by: size) {
            if Task.isCancelled { return [] }
            let count = min(size, samples.count - from)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)), let data = buffer.floatChannelData else { return [] }
            samples.withUnsafeBufferPointer { data[0].update(from: $0.baseAddress! + from, count: count) }
            buffer.frameLength = AVAudioFrameCount(count)
            analyzer.analyze(buffer, atAudioFramePosition: AVAudioFramePosition(from))
        }
        analyzer.completeAnalysis()
        guard listener.finished.wait(timeout: .now() + 20) == .success else { return nil }
        return join(listener.found.map { ($0.from + start, $0.to + start, $0.name, $0.score) })
    }

    /// Соседние окна с одним звуком — одно событие, даже если на миг уверенность просела.
    static func join(_ found: [(from: Double, to: Double, name: String, score: Double)]) -> [Feeling] {
        var result: [Feeling] = []
        for item in found.sorted(by: { $0.from < $1.from }) {
            if let index = result.lastIndex(where: { $0.name == item.name && item.from <= $0.to + 1 }) {
                result[index].to = max(result[index].to, item.to)
                if item.score > result[index].strength {
                    result[index].strength = item.score
                    result[index].peak = (item.from + item.to) / 2
                }
            } else {
                result.append(Feeling(from: item.from, to: item.to, peak: (item.from + item.to) / 2, name: item.name, strength: item.score))
            }
        }
        return result
    }
}

/// Громкость голоса по времени: сказанное с напором заметно громче обычного.
struct Voice: Codable, Equatable {
    static let step = 0.2
    var start: Double            // секунда файла, с которой идут замеры
    var levels: [Float]          // дБ

    init?(_ samples: [Float], rate: Double, start: Double) {
        let size = Int(rate * Voice.step)
        guard size > 0, samples.count >= size * 5 else { return nil }
        self.start = start
        levels = stride(from: 0, to: samples.count - size + 1, by: size).map { from in
            var energy: Float = 0
            for index in from..<from + size { energy += samples[index] * samples[index] }
            return max(-90, 10 * log10f(energy / Float(size) + 1e-12))
        }
    }

    /// Громкость фразы: громкая половина замеров, чтобы вдохи не занижали её.
    func level(_ from: Double, _ to: Double) -> Double? {
        let first = max(0, Int((from - start) / Voice.step)), last = min(levels.count, Int(((to - start) / Voice.step).rounded(.up)))
        guard last > first else { return nil }
        let sorted = levels[first..<last].sorted(by: >)
        let top = sorted.prefix(max(1, sorted.count / 2))
        return Double(top.reduce(0, +)) / Double(top.count)
    }
}
