import AVFoundation

struct Timeline {
    let composition: AVMutableComposition
    let videoComposition: AVMutableVideoComposition
    let audioMix: AVMutableAudioMix

    /// Собирает дорожки, громкость и инструкции компоновщика из модели проекта.
    /// Клипы чередуются на двух дорожках, чтобы соседние могли перекрываться в переходе.
    static func build(_ project: Project) async throws -> Timeline {
        guard !project.clips.isEmpty else { throw EditorError.empty }
        let composition = AVMutableComposition()
        func track(_ type: AVMediaType, _ id: CMPersistentTrackID) throws -> AVMutableCompositionTrack {
            guard let track = composition.addMutableTrack(withMediaType: type, preferredTrackID: id) else {
                throw EditorError.noVideo
            }
            return track
        }
        let video = [try track(.video, 1), try track(.video, 2)]
        let audio = [try track(.audio, 3), try track(.audio, 4)]
        let audioLevels = audio.map { AVMutableAudioMixInputParameters(track: $0) }
        var levels = audioLevels

        let starts = project.starts
        var layers: [ClipLayer] = []
        for (index, clip) in project.clips.enumerated() {
            let start = starts[index]
            let lane = index % 2
            let source = try await place(clip, until: clip.outPoint, at: start, video[lane], audio[lane])
            let half = clip.duration / 2   // затухания не должны наложиться друг на друга
            let fadeIn = min(half, edge(project, index)), fadeOut = min(half, edge(project, index + 1))
            setLevels(audioLevels[lane], volume: clip.volume, start: start, end: start + clip.duration,
                      fadeIn: fadeIn, fadeOut: fadeOut)
            layers.append(ClipLayer(trackID: video[lane].trackID, transform: source.transform, encoding: source.encoding,
                                    clip: clip, start: start))
        }

        // Каждый ряд наложений — своя пара дорожек. Кладём по возрастанию начала:
        // вставка в середину дорожки сдвинула бы то, что уже лежит правее.
        let lanes = project.overlayLanes
        var overlayTracks: [(video: AVMutableCompositionTrack, audio: AVMutableCompositionTrack, level: AVMutableAudioMixInputParameters)] = []
        var overlays: [OverlayLayer] = []
        for index in project.overlays.indices.sorted(by: { project.overlays[$0].start < project.overlays[$1].start }) {
            let item = project.overlays[index]
            let end = min(item.end, project.duration)
            guard end > item.start else { continue }
            while overlayTracks.count <= lanes[index] {
                let number = CMPersistentTrackID(overlayTracks.count)
                let sound = try track(.audio, 2000 + number)
                let level = AVMutableAudioMixInputParameters(track: sound)
                overlayTracks.append((try track(.video, 1000 + number), sound, level))
                levels.append(level)
            }
            let target = overlayTracks[lanes[index]]
            let clip = item.clip
            // За концом основного видео кадров нет, лишнее отрезаем.
            var out = end < item.end ? min(clip.outPoint, clip.sourceTime(at: end - item.start)) : clip.outPoint
            // Округление не должно вытолкнуть наложение за конец видео.
            if let length = clip.pieces(until: out).last?.offset.upperBound, length > end - item.start { out -= 1 }
            // Остался кадр меньше тика: дорожка была бы пустой, а инструкция ждала бы её.
            guard out > clip.inPoint else { continue }
            let source = try await place(clip, until: out, at: item.start, target.video, target.audio)
            let half = (end - item.start) / 2
            let fadeIn = min(item.fadeIn, half), fadeOut = min(item.fadeOut, half)
            setLevels(target.level, volume: clip.volume, start: item.start, end: end, fadeIn: fadeIn, fadeOut: fadeOut)
            overlays.append(OverlayLayer(
                layer: ClipLayer(trackID: target.video.trackID, transform: source.transform, encoding: source.encoding,
                                 clip: clip, start: item.start),
                lane: lanes[index], end: end, fadeIn: fadeIn, fadeOut: fadeOut))
        }
        overlays.sort { $0.lane < $1.lane }

        for (index, item) in project.music.enumerated() {
            let end = min(item.end, project.duration)
            guard end > item.start else { continue }
            let asset = AVURLAsset(url: item.url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            guard let source = try await asset.loadTracks(withMediaType: .audio).first else { continue }
            let wanted = CMTimeRange(start: cmTime(item.inPoint), duration: cmTime(end - item.start))
            let range = wanted.intersection(try await source.load(.timeRange))
            guard range.duration > .zero else { continue }
            let target = try track(.audio, CMPersistentTrackID(10 + index))
            try insert(range, of: source, into: target, at: cmTime(item.start), speed: 1)
            let level = AVMutableAudioMixInputParameters(track: target)
            let half = (end - item.start) / 2
            setLevels(level, volume: item.volume, start: item.start, end: end,
                      fadeIn: min(item.fadeIn, half), fadeOut: min(item.fadeOut, half))
            levels.append(level)
        }
        for track in composition.tracks where track.segments.isEmpty { composition.removeTrack(track) }

        let mix = AVMutableAudioMix()
        let present = Set(composition.tracks.map(\.trackID))
        mix.inputParameters = levels.filter { present.contains($0.trackID) }
        let size = project.aspect.renderSize
        let texts = project.texts.compactMap { item -> TextLayer? in
            guard !item.text.isEmpty, let image = TextRenderer.image(item, canvas: size) else { return nil }
            return TextLayer(item: item, image: image)
        }
        return Timeline(composition: composition,
                        videoComposition: videoComposition(project, layers, overlays, texts), audioMix: mix)
    }

    /// Кладёт картинку и звук клипа на дорожки, возвращает поворот и кодировку цвета исходника.
    private static func place(_ clip: Clip, until outPoint: Int64, at start: Int64, _ video: AVMutableCompositionTrack,
                              _ audio: AVMutableCompositionTrack) async throws -> (transform: CGAffineTransform, encoding: Encoding) {
        let asset = AVURLAsset(url: clip.url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let sourceVideo = try await asset.loadTracks(withMediaType: .video).first else {
            throw EditorError.noVideo
        }
        let (videoRange, transform, formats) = try await sourceVideo.load(.timeRange, .preferredTransform, .formatDescriptions)
        let result = (transform, formats.first.map({ Encoding.of($0) }) ?? .video)
        let sourceAudio = try await asset.loadTracks(withMediaType: .audio).first
        let audioRange = try await sourceAudio?.load(.timeRange)
        let pieces = clip.pieces(until: outPoint)
        // Звук с изменённой скоростью готовим сами и кладём одним куском. Если не вышло, его растянет система.
        var stretched = false
        if clip.hasRamp || clip.speed != 1, sourceAudio != nil, let length = pieces.last?.offset.upperBound,
           let url = try? await RampSound.shared.file(for: clip, length: length) {
            let file = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            if let sound = try await file.loadTracks(withMediaType: .audio).first {
                let range = CMTimeRange(start: .zero, duration: cmTime(length)).intersection(try await sound.load(.timeRange))
                try audio.insertTimeRange(range, of: sound, at: cmTime(start))
                stretched = true
            }
        }
        for piece in pieces {
            let wanted = CMTimeRange(start: cmTime(piece.source.lowerBound), end: cmTime(piece.source.upperBound))
            let speed = Double(piece.source.count) / Double(piece.offset.count)
            try insert(wanted, limit: videoRange, of: sourceVideo, into: video, at: start + piece.offset.lowerBound,
                       length: Int64(piece.offset.count), speed: speed)
            if !stretched, let sourceAudio, let audioRange {
                try insert(wanted, limit: audioRange.intersection(videoRange), of: sourceAudio, into: audio,
                           at: start + piece.offset.lowerBound, length: Int64(piece.offset.count), speed: speed)
            }
        }
        return result
    }

    /// Кладёт кусок клипа. Если в исходнике его часть отсутствует (звук начался позже), место остаётся пустым.
    private static func insert(_ wanted: CMTimeRange, limit: CMTimeRange, of source: AVAssetTrack,
                               into track: AVMutableCompositionTrack, at start: Int64, length: Int64, speed: Double) throws {
        let range = wanted.intersection(limit)
        guard range.duration > .zero else { return }
        if range == wanted {
            try track.insertTimeRange(range, of: source, at: cmTime(start))
            // Целые тики, как в Clip.duration: иначе соседние куски одной дорожки перекрылись бы на долю тика.
            if range.duration != cmTime(length) {
                track.scaleTimeRange(CMTimeRange(start: cmTime(start), duration: range.duration), toDuration: cmTime(length))
            }
            return
        }
        let delay = CMTimeMultiplyByFloat64(range.start - wanted.start, multiplier: 1 / speed)
        try insert(range, of: source, into: track, at: cmTime(start) + delay, speed: speed)
    }

    private static func insert(_ range: CMTimeRange, of source: AVAssetTrack, into track: AVMutableCompositionTrack,
                               at start: CMTime, speed: Double) throws {
        try track.insertTimeRange(range, of: source, at: start)
        if speed != 1 {
            // Целые тики, как в Clip.duration: иначе соседние клипы одной дорожки перекрылись бы на долю тика.
            let source = CMTimeConvertScale(range.duration, timescale: CMTimeScale(ticksPerSecond), method: .default).value
            let target = max(1, Int64((Double(source) / speed).rounded()))
            track.scaleTimeRange(CMTimeRange(start: start, duration: range.duration), toDuration: cmTime(target))
        }
    }

    /// Затухание на стыке перед клипом. Без перехода — сотая секунды, иначе обрыв звука щёлкает.
    /// Разрез, где исходник продолжается без пропуска, не трогаем.
    private static func edge(_ project: Project, _ index: Int) -> Int64 {
        let length = project.transitionLength(at: index)
        guard length == 0 else { return length }
        if index > 0, index < project.clips.count {
            let a = project.clips[index - 1], b = project.clips[index]
            if a.fileName == b.fileName, a.outPoint == b.inPoint { return 0 }
        }
        return ticksPerSecond / 100
    }

    private static func setLevels(_ level: AVMutableAudioMixInputParameters, volume: Double, start: Int64, end: Int64,
                                  fadeIn: Int64, fadeOut: Int64) {
        let volume = Float(volume)
        if fadeIn > 0 {
            level.setVolumeRamp(fromStartVolume: 0, toEndVolume: volume,
                                timeRange: CMTimeRange(start: cmTime(start), duration: cmTime(fadeIn)))
        } else {
            level.setVolume(volume, at: cmTime(start))
        }
        if fadeOut > 0 {
            level.setVolumeRamp(fromStartVolume: volume, toEndVolume: 0,
                                timeRange: CMTimeRange(start: cmTime(end - fadeOut), duration: cmTime(fadeOut)))
        }
    }

    private static func videoComposition(_ project: Project, _ layers: [ClipLayer], _ overlays: [OverlayLayer],
                                         _ texts: [TextLayer]) -> AVMutableVideoComposition {
        var instructions: [RenderInstruction] = []
        for (index, layer) in layers.enumerated() {
            let end = layer.start + layer.clip.duration
            let fadeIn = project.transitionLength(at: index)
            let fadeOut = project.transitionLength(at: index + 1)
            if end - fadeOut > layer.start + fadeIn {
                instructions.append(RenderInstruction(start: layer.start + fadeIn, end: end - fadeOut,
                                                      layer: layer, next: nil, overlays: overlays, texts: texts,
                                                      format: project.output))
            }
            if fadeOut > 0 {
                instructions.append(RenderInstruction(start: end - fadeOut, end: end,
                                                      layer: layer, next: layers[index + 1],
                                                      overlays: overlays, texts: texts, format: project.output))
            }
        }
        let result = AVMutableVideoComposition()
        let hdr = project.output == .hlg
        result.customVideoCompositorClass = hdr ? HDRCompositor.self : Compositor.self
        result.renderSize = project.aspect.renderSize
        result.frameDuration = CMTime(value: 1, timescale: CMTimeScale(project.frameRate))
        result.instructions = instructions
        result.colorPrimaries = hdr ? AVVideoColorPrimaries_ITU_R_2020 : AVVideoColorPrimaries_ITU_R_709_2
        result.colorTransferFunction = hdr ? AVVideoTransferFunction_ITU_R_2100_HLG : AVVideoTransferFunction_ITU_R_709_2
        result.colorYCbCrMatrix = hdr ? AVVideoYCbCrMatrix_ITU_R_2020 : AVVideoYCbCrMatrix_ITU_R_709_2
        return result
    }
}
