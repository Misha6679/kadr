import AVFoundation
import Combine
import Photos
import UIKit

@MainActor
final class Exporter: ObservableObject {
    @Published private(set) var progress: Double?
    @Published var message: String?

    func export(_ project: Project) async {
        guard progress == nil else { return }
        progress = 0
        // Если экран погаснет, iOS прервёт экспорт.
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            progress = nil
            UIApplication.shared.isIdleTimerDisabled = false
        }
        do {
            let url = try await render(project)
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                throw EditorError.export("нет доступа к «Фото». Разрешите в Настройках.")
            }
            try await PHPhotoLibrary.shared().performChanges {
                _ = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }
            message = "Видео сохранено в «Фото»."
        } catch {
            message = error.localizedDescription
        }
    }

    /// Готовый HEVC-файл во временной папке.
    func render(_ project: Project) async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("kadr-export.mp4")
        try? FileManager.default.removeItem(at: url)
        let timeline = try await Timeline.build(project)
        guard let session = AVAssetExportSession(asset: timeline.composition,
                                                 presetName: AVAssetExportPresetHEVCHighestQuality) else {
            throw EditorError.export("HEVC недоступен")
        }
        session.videoComposition = timeline.videoComposition
        session.audioMix = timeline.audioMix
        session.audioTimePitchAlgorithm = .timeDomain   // нужен, только если RampSound не справился
        session.outputURL = url
        session.outputFileType = .mp4

        let watcher = Task {
            while !Task.isCancelled {
                if progress != nil { progress = Double(session.progress) }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        await session.export()
        watcher.cancel()
        _ = await watcher.value
        guard session.status == .completed else {
            throw EditorError.export(session.error?.localizedDescription ?? "прерван")
        }
        return url
    }
}
