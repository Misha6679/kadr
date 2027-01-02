import AVFoundation
import Photos
import UIKit

/// Листы с пронумерованными кадрами исходников: по ним Claude выбирает моменты глазами, а не по описанию.
enum Sheet {
    /// Кадр на листе. Номер — его место в списке, считая с единицы.
    struct Cell: Codable, Equatable {
        var file: String
        var piece: Piece          // кусок, из которого взят кадр
        var time: Double          // сам кадр, секунды файла
        var place: Int?           // кадры с одним номером сняты с одного места и ракурса
    }

    /// Какие кадры под какими номерами видел Claude. Пока он отвечает, проект могли поправить, а Kadr — закрыть.
    struct Saved: Codable, Equatable {
        var code: String          // по нему ответ находит свои номера
        var project: UUID
        var aspect: Aspect
        var cells: [Cell]
        var pages = 0             // сколько листов нарисовано; 0 — только номера
    }

    /// Больше четырёх листов неудобно прикладывать, а кадры мельче Claude уже плохо видит.
    static let limit = 96
    private static let file = "sheets"

    private static var all: [Saved] { Library.read([Saved].self, file) ?? [] }

    /// Последние номера этого проекта.
    static func saved(_ project: UUID) -> Saved? { all.last { $0.project == project } }
    static func find(_ code: String) -> Saved? { all.last { $0.code == code } }

    /// Одинаковые кадры в том же проекте дают тот же код.
    static func code(_ cells: [Cell], _ project: UUID, _ aspect: Aspect) -> String {
        let text = project.uuidString + aspect.rawValue + cells.map { "\($0.file) \($0.time)" }.joined(separator: " ")
        var hash: UInt32 = 2_166_136_261
        for byte in text.utf8 { hash = (hash ^ UInt32(byte)) &* 16_777_619 }
        return String(format: "%06x", hash & 0xFFFFFF)
    }

    /// Запоминает номера кадров, которые уходят к Claude, даже если листов к ним нет.
    @discardableResult
    static func remember(_ cells: [Cell], for project: UUID, _ aspect: Aspect, pages: Int? = nil) -> Saved {
        var list = all
        let name = code(cells, project, aspect)
        var record = list.first { $0.code == name && $0.cells == cells } ?? Saved(code: name, project: project, aspect: aspect, cells: cells)
        if let pages {
            // Файлы листов общие: новые рисуются поверх прежних.
            for index in list.indices { list[index].pages = 0 }
            record.pages = pages
        }
        list.removeAll { $0.code == name }
        list.append(record)
        Library.write(Array(list.suffix(12)), file)
        return record
    }

    /// Файлы листов, если все на месте.
    static func pages(_ saved: Saved) -> [URL] {
        let urls = (0..<saved.pages).map(page)
        return urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) } ? urls : []
    }

    private static func page(_ index: Int) -> URL { Library.folder.appendingPathComponent("Kadr \(index + 1).jpg") }

    // MARK: - Рисование

    struct Layout: Equatable {
        var columns: Int, rows: Int
        var tile: CGSize
        static let strip: CGFloat = 32        // полоса с номером: на самом кадре он закрывал бы картинку

        var width: CGFloat { CGFloat(columns) * tile.width }
        var row: CGFloat { tile.height + Self.strip }
        var count: Int { columns * rows }

        /// Стороны листа до 2000 точек: крупнее Claude всё равно уменьшит, и номера стали бы мельче.
        init(_ aspect: Aspect, count: Int) {
            switch aspect {
            case .vertical where count <= 12: (columns, rows, tile) = (4, 3, CGSize(width: 356, height: 632))
            case .vertical: (columns, rows, tile) = (6, 4, CGSize(width: 262, height: 466))
            case .horizontal: (columns, rows, tile) = (4, 7, CGSize(width: 420, height: 236))
            }
        }
    }

    /// Рисует листы для выбора. Если такие уже есть, берёт готовые.
    static func make(_ project: Project, _ id: UUID, language: String,
                     progress: @escaping @MainActor (Double) -> Void) async throws -> [URL] {
        let library = Library.load(for: project, language: language).spoken()
        let cells = library.choice(project)
        guard !cells.isEmpty else { return [] }
        let record = remember(cells, for: id, project.aspect)
        let ready = pages(record)
        if !ready.isEmpty { return ready }
        remember(cells, for: id, project.aspect, pages: 0)   // оборванная работа не должна выглядеть законченной
        let layout = Layout(project.aspect, count: cells.count)
        let groups = stride(from: 0, to: cells.count, by: layout.count).map { $0..<min($0 + layout.count, cells.count) }
        var generators: [String: AVAssetImageGenerator] = [:]
        for (index, group) in groups.enumerated() {
            var pictures: [CGImage?] = []
            for number in group {
                try Task.checkCancellation()
                let cell = cells[number]
                let generator = generators[cell.file] ?? self.generator(cell.file)
                generators[cell.file] = generator
                pictures.append(try? await generator.image(at: CMTime(seconds: cell.time, preferredTimescale: 6000)).image)
                await progress(Double(number + 1) / Double(cells.count))
            }
            guard pictures.contains(where: { $0 != nil }) else { throw EditorError.footage("кадры не читаются") }
            try draw(pictures, Array(cells[group]), from: group.lowerBound, layout).write(to: page(index), options: .atomic)
        }
        try Task.checkCancellation()
        return pages(remember(cells, for: id, project.aspect, pages: groups.count))
    }

    private static func generator(_ file: String) -> AVAssetImageGenerator {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: ProjectStore.mediaDirectory.appendingPathComponent(file)))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1000, height: 1000)
        generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 15)
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 15)
        return generator
    }

    /// Кадры обрезаны так же, как встанут в ролик: сдвинуты к лицу или центру внимания.
    static func draw(_ pictures: [CGImage?], _ cells: [Cell], from first: Int, _ layout: Layout) throws -> Data {
        let rows = (cells.count + layout.columns - 1) / layout.columns
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        let whole = CGSize(width: layout.width, height: CGFloat(rows) * layout.row)
        let renderer = UIGraphicsImageRenderer(size: whole, format: format)
        let number: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 26, weight: .bold), .foregroundColor: UIColor.white]
        let note: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 18, weight: .medium), .foregroundColor: UIColor(white: 0.75, alpha: 1)]
        let data = renderer.jpegData(withCompressionQuality: 0.82) { context in
            UIColor.black.setFill()
            context.fill(CGRect(origin: .zero, size: whole))
            for (index, cell) in cells.enumerated() {
                let x = CGFloat(index % layout.columns) * layout.tile.width, y = CGFloat(index / layout.columns) * layout.row
                let label = "\(first + index + 1)" as NSString
                label.draw(at: CGPoint(x: x + 6, y: y), withAttributes: number)
                if let place = cell.place {
                    let shift = label.size(withAttributes: number).width + 16
                    ("место \(place + 1)" as NSString).draw(at: CGPoint(x: x + shift, y: y + 6), withAttributes: note)
                }
                guard let picture = pictures[index] else { continue }
                let frame = CGRect(x: x + 1, y: y + Layout.strip, width: layout.tile.width - 2, height: layout.tile.height - 2)
                let size = CGSize(width: picture.width, height: picture.height)
                let fit = max(frame.width / size.width, frame.height / size.height)
                let shown = CGSize(width: size.width * fit, height: size.height * fit)
                let focus = CGFloat(cell.piece.focus ?? 0.5)
                let left = clamp(frame.midX - focus * shown.width, frame.maxX - shown.width, frame.minX)
                context.cgContext.saveGState()
                context.cgContext.clip(to: frame)
                UIImage(cgImage: picture).draw(in: CGRect(x: left, y: frame.midY - shown.height / 2, width: shown.width, height: shown.height))
                context.cgContext.restoreGState()
            }
        }
        guard !data.isEmpty else { throw EditorError.footage("лист не получился") }
        return data
    }

    // MARK: - В «Фото»

    /// Кладёт листы в «Фото»: оттуда их прикладывают к сообщению в Claude.
    static func keep(_ pages: [URL]) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw ChatError.message("нет доступа к «Фото», его можно разрешить в Настройках") }
        try await PHPhotoLibrary.shared().performChanges {
            for page in pages { PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: page, options: nil) }
        }
    }
}
