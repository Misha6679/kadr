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
    private var pending: Project?
    /// Страница Color на время показывает проект иначе: без коррекции, маску ноды или её вход.
    var adjust: ((Project) -> Project)?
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
        func key(_ clip: Clip, _ start: Int64) -> String {
            let ramp = clip.ramp.map { "\($0.time)x\($0.speed)" }.joined(separator: ",")
            return "\(clip.fileName):\(clip.inPoint):\(clip.outPoint):\(clip.speed):\(ramp):\(start)"
        }
        let clips = zip(project.clips, starts).map { key($0, $1) }
        let music = project.music.map { "\($0.fileName):\($0.inPoint):\($0.outPoint):\($0.start)" }
        let overlays = project.overlays.map { key($0.clip, $0.start) }
        return [clips, overlays, music, [project.output.rawValue]].map { $0.joined(separator: "|") }.joined(separator: "/")
    }

    /// Обновить предпросмотр. Одновременно идёт одна сборка, следом берётся самое свежее состояние проекта,
    /// поэтому картинка меняется прямо во время жеста.
    func load(_ project: Project, onError: @escaping (String) -> Void) {
        pending = adjust?(project) ?? project
        guard rebuild == nil else { return }
        rebuild = Task {
            while let next = pending {
                pending = nil
                if structureKey(next) != structure {
                    // Сами дорожки меняем, когда палец остановился: замена ролика на каждом шаге мигает.
                    try? await Task.sleep(nanoseconds: 60_000_000)
                    if pending != nil { continue }
                }
                do {
                    try await show(next)
                } catch {
                    onError(error.localizedDescription)
                }
            }
            rebuild = nil
        }
    }

    /// Если дорожки не менялись, воспроизведение не прерывается.
    private func show(_ project: Project) async throws {
        guard !project.clips.isEmpty else {
            player.replaceCurrentItem(with: nil)
            structure = ""
            time = 0
            return
        }
        let timeline = try await Timeline.build(project)
        let key = structureKey(project)
        if key == structure, let item = player.currentItem {
            item.videoComposition = timeline.videoComposition
            item.audioMix = timeline.audioMix
        } else {
            let item = AVPlayerItem(asset: timeline.composition)
            item.audioTimePitchAlgorithm = .timeDomain   // нужен, только если RampSound не справился
            item.videoComposition = timeline.videoComposition
            item.audioMix = timeline.audioMix
            player.replaceCurrentItem(with: item)
            structure = key
            seek(min(time, project.duration))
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
