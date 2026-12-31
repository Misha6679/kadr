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
        let (range, formats) = try await track.load(.timeRange, .formatDescriptions)
        // Округляем внутрь дорожки, чтобы клип не выходил за её границы.
        let start = Int64((range.start.seconds * Double(ticksPerSecond)).rounded(.up))
        let end = Int64((range.end.seconds * Double(ticksPerSecond)).rounded(.down))
        var clip = Clip(fileName: url.lastPathComponent, sourceDuration: end, inPoint: start, outPoint: end)
        // Log, HDR и широкий охват без преобразования выглядят блёкло: сразу ставим видимую ноду CST.
        if let encoding = formats.first.map({ Encoding.of($0) }), encoding != .video {
            clip.nodes.append(ColorNode(cst: CST(input: encoding)))
        }
        return clip
    }
}

enum EditorError: LocalizedError {
    case noVideo
    case empty
    case export(String)
    case speech(String)
    case noAudio
    case lut(String)
    case track(String)
    case plugin(String)
    case footage(String)

    var errorDescription: String? {
        switch self {
        case .noVideo: return "В файле нет видеодорожки."
        case .empty: return "В проекте нет клипов."
        case .export(let reason): return "Экспорт не удался: \(reason)"
        case .speech(let reason): return "Субтитры не сделаны: \(reason)"
        case .noAudio: return "В файле нет звука."
        case .lut(let reason): return "LUT не прочитан: \(reason)."
        case .track(let reason): return "Слежение не удалось: \(reason)."
        case .plugin(let reason): return "Плагин не подошёл: \(reason)"
        case .footage(let reason): return reason
        }
    }
}

extension MusicItem {
    /// Копирует выбранный в «Файлах» звук в медиатеку проекта.
    static func imported(from source: URL, at start: Int64) async throws -> MusicItem {
        let secured = source.startAccessingSecurityScopedResource()
        defer { if secured { source.stopAccessingSecurityScopedResource() } }
        let target = ProjectStore.mediaDirectory.appendingPathComponent("\(UUID().uuidString).\(source.pathExtension)")
        try FileManager.default.copyItem(at: source, to: target)
        guard let track = try await AVURLAsset(url: target).loadTracks(withMediaType: .audio).first else {
            try? FileManager.default.removeItem(at: target)
            throw EditorError.noAudio
        }
        let length = ticks(try await track.load(.timeRange).duration.seconds)
        return MusicItem(fileName: target.lastPathComponent, title: source.deletingPathExtension().lastPathComponent,
                         sourceDuration: length, start: start, outPoint: length)
    }
}
