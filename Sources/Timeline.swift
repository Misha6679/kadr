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
            let asset = AVURLAsset(url: clip.url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            guard let sourceVideo = try await asset.loadTracks(withMediaType: .video).first else {
                throw EditorError.noVideo
            }
            let (videoRange, transform) = try await sourceVideo.load(.timeRange, .preferredTransform)
            let wanted = CMTimeRange(start: cmTime(clip.inPoint), end: cmTime(clip.outPoint))
            let range = wanted.intersection(videoRange)
            if range.duration > .zero {
                try insert(range, of: sourceVideo, into: video[lane], at: cmTime(start), speed: clip.speed)
                if let sourceAudio = try await asset.loadTracks(withMediaType: .audio).first {
                    let audioRange = range.intersection(try await sourceAudio.load(.timeRange))
                    if audioRange.duration > .zero {
                        let delay = CMTimeMultiplyByFloat64(audioRange.start - range.start, multiplier: 1 / clip.speed)
                        try insert(audioRange, of: sourceAudio, into: audio[lane], at: cmTime(start) + delay, speed: clip.speed)
                    }
                }
            }
            let fadeIn = project.transitionLength(at: index)
            let fadeOut = project.transitionLength(at: index + 1)
            setLevels(audioLevels[lane], volume: clip.volume, start: start, end: start + clip.duration,
                      fadeIn: fadeIn, fadeOut: fadeOut)
            layers.append(ClipLayer(trackID: video[lane].trackID, transform: transform, clip: clip, start: start))
        }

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
                        videoComposition: videoComposition(project, layers, texts), audioMix: mix)
    }

    private static func insert(_ range: CMTimeRange, of source: AVAssetTrack, into track: AVMutableCompositionTrack,
                               at start: CMTime, speed: Double) throws {
        try track.insertTimeRange(range, of: source, at: start)
        if speed != 1 {
            track.scaleTimeRange(CMTimeRange(start: start, duration: range.duration),
                                 toDuration: CMTimeMultiplyByFloat64(range.duration, multiplier: 1 / speed))
        }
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

    private static func videoComposition(_ project: Project, _ layers: [ClipLayer],
                                         _ texts: [TextLayer]) -> AVMutableVideoComposition {
        var instructions: [RenderInstruction] = []
        for (index, layer) in layers.enumerated() {
            let end = layer.start + layer.clip.duration
            let fadeIn = project.transitionLength(at: index)
            let fadeOut = project.transitionLength(at: index + 1)
            if end - fadeOut > layer.start + fadeIn {
                instructions.append(RenderInstruction(start: layer.start + fadeIn, end: end - fadeOut,
                                                      layer: layer, next: nil, texts: texts))
            }
            if fadeOut > 0 {
                instructions.append(RenderInstruction(start: end - fadeOut, end: end,
                                                      layer: layer, next: layers[index + 1], texts: texts))
            }
        }
        let result = AVMutableVideoComposition()
        result.customVideoCompositorClass = Compositor.self
        result.renderSize = project.aspect.renderSize
        result.frameDuration = CMTime(value: 1, timescale: CMTimeScale(project.frameRate))
        result.instructions = instructions
        result.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        result.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        result.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        return result
    }
}
