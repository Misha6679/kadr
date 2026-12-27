import AVFoundation

struct Timeline {
    let composition: AVMutableComposition
    let videoComposition: AVMutableVideoComposition

    /// Собирает дорожки и инструкции компоновщика из модели проекта.
    static func build(_ project: Project) async throws -> Timeline {
        guard !project.clips.isEmpty else { throw EditorError.empty }
        let composition = AVMutableComposition()
        guard let video = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let audio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw EditorError.noVideo }

        var instructions: [ClipInstruction] = []
        var cursor = CMTime.zero
        var hasAudio = false

        for clip in project.clips {
            let asset = AVURLAsset(url: clip.url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            guard let sourceVideo = try await asset.loadTracks(withMediaType: .video).first else {
                throw EditorError.noVideo
            }
            let (videoRange, transform) = try await sourceVideo.load(.timeRange, .preferredTransform)
            let wanted = CMTimeRange(start: cmTime(clip.inPoint), end: cmTime(clip.outPoint))
            let range = wanted.intersection(videoRange)
            guard range.duration > .zero else { continue }
            try video.insertTimeRange(range, of: sourceVideo, at: cursor)

            if let sourceAudio = try await asset.loadTracks(withMediaType: .audio).first {
                let audioRange = range.intersection(try await sourceAudio.load(.timeRange))
                if audioRange.duration > .zero {
                    try audio.insertTimeRange(audioRange, of: sourceAudio, at: cursor + (audioRange.start - range.start))
                    hasAudio = true
                }
            }

            instructions.append(ClipInstruction(
                timeRange: CMTimeRange(start: cursor, duration: range.duration),
                trackID: video.trackID, transform: transform, fill: clip.fill, nodes: clip.nodes))
            cursor = cursor + range.duration
        }
        guard !instructions.isEmpty else { throw EditorError.empty }
        if !hasAudio { composition.removeTrack(audio) }

        let videoComposition = AVMutableVideoComposition()
        videoComposition.customVideoCompositorClass = Compositor.self
        videoComposition.renderSize = project.aspect.renderSize
        videoComposition.frameDuration = CMTime(value: 1, timescale: 30)
        videoComposition.instructions = instructions
        videoComposition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        videoComposition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        videoComposition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        return Timeline(composition: composition, videoComposition: videoComposition)
    }
}
