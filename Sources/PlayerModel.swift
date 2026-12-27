import AVFoundation
import SwiftUI
import UIKit

@MainActor
final class PlayerModel: ObservableObject {
    let player = AVPlayer()
    @Published var time: Int64 = 0
    @Published private(set) var isPlaying = false

    private var observer: Any?
    private var statusObserver: NSKeyValueObservation?
    private var rebuild: Task<Void, Never>?
    private var structure = ""
    private var scrubbing = false

    init() {
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] now in
            MainActor.assumeIsolated {
                guard let self, !self.scrubbing, self.isPlaying else { return }
                self.time = ticks(now.seconds)
            }
        }
        statusObserver = player.observe(\.timeControlStatus) { [weak self] player, _ in
            let playing = player.timeControlStatus != .paused
            Task { @MainActor in self?.isPlaying = playing }
        }
    }

    /// Всё, что меняет сами дорожки. Остальное (цвет, текст, громкость) обновляется на лету.
    private func structureKey(_ project: Project) -> String {
        let starts = project.starts
        let clips = project.clips.enumerated().map { "\($1.fileName):\($1.inPoint):\($1.outPoint):\($1.speed):\(starts[$0])" }
        let music = project.music.map { "\($0.fileName):\($0.inPoint):\($0.outPoint):\($0.start)" }
        return (clips + music).joined(separator: "|")
    }

    /// Пересобрать предпросмотр. Если дорожки не менялись, воспроизведение не прерывается.
    func load(_ project: Project, onError: @escaping (String) -> Void) {
        rebuild?.cancel()
        rebuild = Task {
            try? await Task.sleep(nanoseconds: 60_000_000)
            if Task.isCancelled { return }
            guard !project.clips.isEmpty else {
                player.replaceCurrentItem(with: nil)
                structure = ""
                time = 0
                return
            }
            do {
                let timeline = try await Timeline.build(project)
                if Task.isCancelled { return }
                let key = structureKey(project)
                if key == structure, let item = player.currentItem {
                    item.videoComposition = timeline.videoComposition
                    item.audioMix = timeline.audioMix
                } else {
                    let item = AVPlayerItem(asset: timeline.composition)
                    item.videoComposition = timeline.videoComposition
                    item.audioMix = timeline.audioMix
                    item.audioTimePitchAlgorithm = .spectral
                    player.replaceCurrentItem(with: item)
                    structure = key
                    seek(min(time, project.duration))
                }
            } catch {
                if !Task.isCancelled { onError(error.localizedDescription) }
            }
        }
    }

    func seek(_ target: Int64) {
        time = max(0, target)
        player.seek(to: cmTime(time), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func setScrubbing(_ value: Bool) {
        scrubbing = value
        if value { player.pause() }
    }

    func togglePlay(duration: Int64) {
        if isPlaying {
            player.pause()
        } else {
            if time >= duration - ticksPerSecond / 10 { seek(0) }
            player.play()
        }
    }
}

struct PlayerSurface: UIViewRepresentable {
    let player: AVPlayer

    final class LayerView: UIView {
        override static var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> LayerView {
        let view = LayerView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        return view
    }

    func updateUIView(_ view: LayerView, context: Context) {}
}
