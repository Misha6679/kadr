import AVFoundation
import CoreTransferable
import UniformTypeIdentifiers

/// Видео из «Фото»: временный файл копируется сразу, после выхода из замыкания он исчезает.
struct MovieFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let target = ProjectStore.mediaDirectory.appendingPathComponent("\(UUID().uuidString).\(ext)")
            try FileManager.default.copyItem(at: received.file, to: target)
            return MovieFile(url: target)
        }
    }

    func makeClip() async throws -> Clip {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw EditorError.noVideo
        }
        let range = try await track.load(.timeRange)
        let start = ticks(range.start.seconds)
        let end = ticks(range.end.seconds)
        return Clip(fileName: url.lastPathComponent, sourceDuration: end, inPoint: start, outPoint: end)
    }
}

enum EditorError: LocalizedError {
    case noVideo
    case empty
    case export(String)

    var errorDescription: String? {
        switch self {
        case .noVideo: return "В файле нет видеодорожки."
        case .empty: return "В проекте нет клипов."
        case .export(let reason): return "Экспорт не удался: \(reason)"
        }
    }
}
