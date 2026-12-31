import AVFoundation
import Vision

/// Что снято и сказано в исходном файле. Считается один раз и лежит отдельно от проектов, в кэше.
struct Footage: Codable, Equatable {
    /// Лицо крупнее остальных в этот момент: по нему сдвигается обрезанный кадр.
    struct Gaze: Codable, Equatable {
        var time: Double
        var x: Double          // 0...1 по ширине
        var height: Double     // доля высоты кадра
    }

    static let version = 1
    var version = Footage.version
    var length: Double         // секунды файла
    var first: Double          // начало видеодорожки, не всегда 0
    var width: Double, height: Double
    var pieces: [Piece] = []
    var gaze: [Gaze] = []
    var hasSound = false
    var loud: [Span]?          // nil — разница между тихим и громким мала, о паузах судить нельзя
    /// Слова по языкам. Нет языка — ещё не распознавали или не вышло.
    var speech: [String: [Captioner.Word]] = [:]

    /// Куда смотреть в этом промежутке: лица, а если их почти нет — центр внимания.
    func focus(_ from: Double, _ to: Double) -> Double? {
        func middle(_ values: [Double]) -> Double? { values.isEmpty ? nil : values.sorted()[values.count / 2] }
        let near = pieces.filter { $0.from < to && $0.to > from }
        let seen = gaze.filter { $0.time >= from - 0.3 && $0.time <= to + 0.3 }.map(\.x)
        // Замеры идут раз в полсекунды. Лицо мелькнуло один раз — это ещё не герой кадра.
        if Double(seen.count) >= max(1, (to - from) / 0.5 * 0.3) { return middle(seen) }
        return middle(near.compactMap(\.focus))
    }

    /// До какой секунды тянется план, в котором лежит это место.
    func shotEnd(at time: Double) -> Double {
        guard let shot = pieces.last(where: { $0.from <= time })?.shot else { return length }
        return pieces.last { $0.shot == shot }?.to ?? length
    }
}

struct Span: Codable, Equatable {
    var from: Double, to: Double
}

/// Ритм и громкие места песни.
struct Tune: Codable, Equatable {
    var version = Footage.version
    var length: Double
    var rhythm: Rhythm?
    var loud: [Span] = []

    /// Места, где песня звучит в полную силу, не короче четырёх секунд.
    static func loudParts(_ samples: [Float], rate: Double) -> [Span] {
        let size = Int(rate)
        let levels = stride(from: 0, to: samples.count - size + 1, by: size).map { start -> Float in
            var energy: Float = 0
            for index in start..<start + size { energy += samples[index] * samples[index] }
            return (energy / Float(size)).squareRoot()
        }
        guard levels.count >= 4 else { return [] }
        let smooth = levels.indices.map { index -> Float in
            let part = levels[max(0, index - 1)...min(levels.count - 1, index + 1)]
            return part.reduce(0, +) / Float(part.count)
        }
        let top = smooth.sorted()[(smooth.count - 1) * 95 / 100]
        var result: [Span] = []
        for (index, level) in smooth.enumerated() where top > 0 && level >= 0.6 * top {
            if let last = result.last, last.to == Double(index) {
                result[result.count - 1].to += 1
            } else {
                result.append(Span(from: Double(index), to: Double(index + 1)))
            }
        }
        return result.filter { $0.to - $0.from >= 4 }
    }
}

/// Готовые разборы файлов проекта. Читаются с диска: пока открыт Claude, iOS могла выгрузить Kadr из памяти.
struct Library {
    var footage: [String: Footage] = [:]
    var tunes: [String: Tune] = [:]
    var language = "ru-RU"

    /// Папка кэша. Система может её очистить, тогда разбор повторится.
    static var folder: URL {
        let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Footage", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func url(_ file: String) -> URL { folder.appendingPathComponent(file + ".json") }

    static func read<T: Decodable>(_ type: T.Type, _ file: String) -> T? {
        guard let data = try? Data(contentsOf: url(file)) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    static func write<T: Encodable>(_ value: T, _ file: String) {
        try? JSONEncoder().encode(value).write(to: url(file), options: .atomic)
    }

    static func load(for project: Project, language: String) -> Library {
        var result = Library(language: language)
        for clip in project.footageClips {
            if let ready = read(Footage.self, clip.fileName), ready.version == Footage.version { result.footage[clip.fileName] = ready }
        }
        for item in project.music {
            if let ready = read(Tune.self, item.fileName), ready.version == Footage.version { result.tunes[item.fileName] = ready }
        }
        return result
    }

    func words(_ file: String) -> [Captioner.Word] { footage[file]?.speech[language] ?? [] }
}

extension Project {
    /// По одному образцу на каждый исходный файл: и те, что в монтаже, и отложенные в запас прошлой сборкой.
    /// Границы — самые широкие из тех, что оставил пользователь: отрезанное им раньше обратно не предлагаем.
    var footageClips: [Clip] {
        var result: [Clip] = []
        for clip in clips + overlays.map(\.clip) {
            if let index = result.firstIndex(where: { $0.fileName == clip.fileName }) {
                result[index].inPoint = min(result[index].inPoint, clip.inPoint)
                result[index].outPoint = max(result[index].outPoint, clip.outPoint)
            } else {
                var plain = clip
                // Наложение стоит уменьшенным в углу, а на основной дорожке займёт весь кадр.
                if !clips.contains(where: { $0.id == clip.id }) { plain.fill = true }
                result.append(plain)
            }
        }
        for spare in sources {
            if let index = result.firstIndex(where: { $0.fileName == spare.fileName }) {
                result[index].inPoint = spare.inPoint
                result[index].outPoint = spare.outPoint
                result[index].markers = spare.markers
            } else {
                result.append(spare)
            }
        }
        return result
    }
}

/// Разбирает файлы проекта и складывает результат в кэш по одному: остановка не теряет готового.
enum FootageReader {
    private static let rate = 16000.0

    /// Возвращает строки для пользователя: что нашлось и что не получилось.
    static func prepare(_ project: Project, language: String,
                        progress: @escaping @MainActor (String, Double) -> Void) async throws -> [String] {
        let clips = project.footageClips
        let total = clips.reduce(0) { $0 + seconds($1.sourceDuration) }
        // Много материала — смотрим реже, иначе разбор займёт минуты.
        let step = max(0.5, total / 600)
        var problems: [String] = []
        var recognizer: Captioner.Recognizer?
        var refused = false
        var spoken = 0.0
        for (index, clip) in clips.enumerated() {
            let name = clips.count == 1 ? "видео" : "видео \(index + 1) из \(clips.count)"
            let base = Double(index) / Double(clips.count), share = 1 / Double(clips.count)
            do {
                var ready = Library.read(Footage.self, clip.fileName)
                if ready?.version != Footage.version { ready = nil }
                if ready == nil {
                    await progress("Смотрю \(name)", base)
                    let found = try await look(clip.url, step: step, target: max(3, total / 120)) { done in
                        await progress("Смотрю \(name)", base + share * 0.7 * done)
                    }
                    Library.write(found, clip.fileName)
                    ready = found
                }
                guard var footage = ready else { continue }
                if footage.hasSound, footage.speech[language] == nil, !refused, !isFake {
                    await progress("Слушаю \(name)", base + share * 0.7)
                    do {
                        if recognizer == nil { recognizer = try await Captioner.recognizer(Locale(identifier: language)) }
                    } catch {
                        // Нет разрешения или языка: для остальных файлов будет то же самое.
                        refused = true
                        problems.append("Речь не разобрана: " + error.localizedDescription)
                    }
                    if let recognizer {
                        let sound = try await SoundFile.read(clip.url, from: 0, to: footage.length, rate: rate, channels: 1)[0]
                        footage.speech[language] = try await Captioner.words(in: sound, rate: rate, loud: footage.loud, with: recognizer) { done in
                            await progress("Слушаю \(name)", base + share * (0.7 + 0.3 * done))
                        }
                        Library.write(footage, clip.fileName)
                    }
                }
                spoken += (footage.speech[language] ?? []).reduce(0) { $0 + $1.duration }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                problems.append("Не разобрано \(name): \(error.localizedDescription)")
            }
            try Task.checkCancellation()
        }
        var bpm: Double?
        for item in project.music {
            await progress("Слушаю музыку", 1)
            do {
                let tune = try await listen(item)
                bpm = bpm ?? tune.rhythm?.bpm
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                problems.append("Музыка «\(item.title)» не разобрана: \(error.localizedDescription)")
            }
        }
        var found = [clips.count == 1 ? "Видео разобрано" : "Видео разобрано: \(clips.count)"]
        found.append(spoken >= 1 ? "речи \(timeLabel(ticks(spoken)))" : "речи нет")
        if project.music.isEmpty { found.append("музыки нет, добавить можно на Edit") } else {
            found.append(bpm.map { "музыка \(Int($0.rounded())) уд/мин" } ?? "ритм музыки не найден")
        }
        return [found.joined(separator: ", ")] + problems
    }

    /// Проверка экрана без настоящего распознавания: оно спросило бы разрешение.
    private static var isFake: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("-fakeClaude")
        #else
        return false
        #endif
    }

    static func listen(_ item: MusicItem) async throws -> Tune {
        if let ready = Library.read(Tune.self, item.fileName), ready.version == Footage.version { return ready }
        let length = seconds(item.sourceDuration), rate = 22050.0
        let sound = try await SoundFile.read(item.url, from: 0, to: length, rate: rate, channels: 1)[0]
        try Task.checkCancellation()
        let tune = Tune(length: length, rhythm: BeatFinder.find(sound, rate: rate), loud: Tune.loudParts(sound, rate: rate))
        Library.write(tune, item.fileName)
        return tune
    }

    // MARK: - Картинка

    /// Пары кадров через 1/15 секунды: по одиночным не видно ни движения, ни дрожания.
    static func look(_ url: URL, step: Double, target: Double, progress: (Double) async -> Void) async throws -> Footage {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw EditorError.noVideo }
        let (range, size, transform) = try await track.load(.timeRange, .naturalSize, .preferredTransform)
        let turned = CGRect(origin: .zero, size: size).applying(transform)
        let first = max(0, range.start.seconds), end = range.end.seconds
        var result = Footage(length: end, first: first, width: Double(abs(turned.width)), height: Double(abs(turned.height)))

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 640)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let moments = Array(stride(from: first, to: max(first + 0.01, end - 0.1), by: step))
        let times = moments.flatMap { [$0, $0 + 1.0 / 15] }.map { CMTime(seconds: $0, preferredTimescale: 6000) }
        let order = Dictionary(zip(times.map(\.value), times.indices), uniquingKeysWith: { first, _ in first })
        var looks: [Glance] = []
        var failed = 0
        var opened: [Int: (time: Double, big: GrayFrame, small: GrayFrame)] = [:]
        for await answer in generator.images(for: times) {
            if Task.isCancelled { generator.cancelAllCGImageGeneration() }
            try Task.checkCancellation()
            guard case .success(requestedTime: let wanted, image: let image, actualTime: let actual) = answer,
                  let index = order[wanted.value] else {
                failed += 1
                continue
            }
            guard let small = GrayFrame(image, side: 160) else { continue }
            if index % 2 == 0 {
                if let big = GrayFrame(image, side: 640) { opened[index / 2] = (actual.seconds, big, small) }
                if let gaze = Eye.gaze(image, at: actual.seconds) { result.gaze.append(gaze) }
                await progress(Double(index) / Double(times.count) * 0.8)
            } else if let start = opened.removeValue(forKey: index / 2),
                      let look = Glance(big: start.big, first: start.small, second: small, time: start.time, gap: actual.seconds - start.time) {
                looks.append(look)
            }
        }
        looks.sort { $0.time < $1.time }
        // Приложение свернули или файл повреждён: такой разбор запоминать нельзя.
        guard failed * 5 <= times.count, !looks.isEmpty else { throw EditorError.footage("кадры не читаются") }
        result.pieces = Piece.split(looks, from: first, length: end, target: target)

        // Содержание внутри куска почти не меняется: хватает среднего кадра.
        generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 5)
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 5)
        let log = (try? await Encoding.of(url)).map { $0.curve.peak > 1 } ?? false
        for index in result.pieces.indices {
            try Task.checkCancellation()
            let piece = result.pieces[index]
            // У Log и HDR средняя яркость ничего не говорит о том, темно ли в кадре.
            if log { result.pieces[index].light = 0.5 }
            let faces = result.gaze.filter { $0.time >= piece.from && $0.time < piece.to }
            result.pieces[index].faceHeight = faces.map(\.height).max() ?? 0
            if let image = try? await generator.image(at: CMTime(seconds: (piece.from + piece.to) / 2, preferredTimescale: 6000)).image {
                Eye.describe(image, &result.pieces[index])
            }
            await progress(0.8 + 0.2 * Double(index + 1) / Double(result.pieces.count))
        }

        if let sound = try? await SoundFile.read(url, from: 0, to: end, rate: rate, channels: 1)[0] {
            result.hasSound = sound.contains { abs($0) > 0.001 }
            result.loud = Loudness.active(sound, rate: rate)?.map { Span(from: $0.lowerBound, to: $0.upperBound) }
        }
        try Task.checkCancellation()
        return result
    }
}

/// Запросы Vision. Любая ошибка оставляет поля пустыми: автомонтаж обойдётся без подсказки.
enum Eye {
    /// В симуляторе Vision падает или выдаёт случайные метки.
    private static var works: Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        return true
        #endif
    }

    static func gaze(_ image: CGImage, at time: Double) -> Footage.Gaze? {
        guard works else { return nil }
        let request = VNDetectFaceRectanglesRequest()
        try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        return gaze(request.results?.map(\.boundingBox) ?? [], at: time)
    }

    /// Рядом стоящих людей держим в кадре вместе, иначе следим за самым крупным лицом.
    static func gaze(_ faces: [CGRect], at time: Double) -> Footage.Gaze? {
        guard let main = faces.max(by: { $0.height < $1.height }) else { return nil }
        let group = faces.filter { $0.height >= 0.4 * main.height }.reduce(main) { $0.union($1) }
        let shown = group.width < 0.25 ? group : main   // в 9:16 из 16:9 видна треть ширины
        return Footage.Gaze(time: time, x: Double(shown.midX), height: Double(main.height))
    }

    static func describe(_ image: CGImage, _ piece: inout Piece) {
        guard works else { return }
        let faces = VNDetectFaceRectanglesRequest(), labels = VNClassifyImageRequest()
        let attention = VNGenerateAttentionBasedSaliencyImageRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        for request in [faces, labels, attention] as [VNRequest] { try? handler.perform([request]) }
        piece.faces = faces.results?.count ?? 0
        piece.labels = (labels.results ?? []).filter { $0.hasMinimumRecall(0.01, forPrecision: 0.9) }
            .sorted { $0.confidence > $1.confidence }.prefix(3).map { $0.identifier.replacingOccurrences(of: "_", with: " ") }
        let areas = attention.results?.first?.salientObjects ?? []
        piece.focus = areas.max { $0.confidence < $1.confidence }.map { Double($0.boundingBox.midX) }
        if #available(iOS 18.0, *) {
            let beauty = VNCalculateImageAestheticsScoresRequest()
            try? handler.perform([beauty])
            piece.beauty = beauty.results?.first.map { Double($0.overallScore) }
        }
    }
}

// MARK: - Описание для чата

extension Library {
    /// Короткие вставки, которые в речи обычно лишние. Решает Claude, здесь только места.
    private static let fillers: Set<String> = ["ну", "вот", "короче", "типа", "значит", "э", "эм", "ээ", "мм", "um", "uh"]

    /// Текст разбора для Claude. nil, если ни один файл ещё не разобран.
    func describe(_ project: Project) -> String? {
        let clips = project.footageClips
        guard clips.contains(where: { footage[$0.fileName] != nil }) else { return nil }
        var lines = ["Язык речи: \(language)"]
        for item in project.music {
            guard let tune = tunes[item.fileName] else { continue }
            var parts = [tune.rhythm.map { "\(Int($0.bpm.rounded())) уд/мин" } ?? "ритм не найден"]
            if !tune.loud.isEmpty { parts.append("громко " + tune.loud.map { Self.range($0.from, $0.to) }.joined(separator: ", ")) }
            lines.append("Музыка m\(EditorCommands.tag(item.id)) «\(item.title)»: " + parts.joined(separator: ", "))
        }
        if project.music.isEmpty { lines.append("Музыки нет") }
        // Много похожих строк только мешают выбирать: у файлов без речи показываем лучшие куски.
        let limit = max(3, 60 / max(1, clips.count))
        for clip in clips { lines += describe(clip, limit: min(limit, 14)) }
        return lines.joined(separator: "\n")
    }

    private func describe(_ clip: Clip, limit: Int) -> [String] {
        let from = seconds(clip.inPoint), to = seconds(clip.outPoint)
        let name = EditorCommands.tag(file: clip.fileName)
        guard let footage = footage[clip.fileName] else { return ["\(name): \(Self.range(from, to)) с, не разобран"] }
        var head: [String] = ["\(Self.range(from, to)) с"]
        head.append(footage.width > footage.height ? "горизонтальное" : "вертикальное")
        let words = self.words(clip.fileName).filter { $0.start < to && $0.end > from }
        if !footage.hasSound { head.append("без звука") } else if footage.speech[language] == nil { head.append("речь не распознана") } else {
            head.append(words.isEmpty ? "речи нет" : "есть речь")
        }
        var lines = ["\(name): " + head.joined(separator: ", ")]
        let inside = footage.pieces.filter { $0.from < to - 0.3 && $0.to > from + 0.3 }
        let best = inside.sorted { $0.quality > $1.quality }.prefix(words.isEmpty ? limit : 4).sorted { $0.from < $1.from }
        for piece in best { lines.append("  кадр " + Self.describe(piece, max(from, piece.from), min(to, piece.to))) }
        for marker in clip.markers where !marker.text.isEmpty { lines.append("  метка автора \(Self.time(seconds(marker.time))): \(marker.text)") }
        for phrase in Self.phrases(words) {
            let place = Self.range(phrase[0].start, phrase[phrase.count - 1].end)
            lines.append("  " + place + " " + phrase.map(\.text).joined(separator: " "))
        }
        let extra = words.filter { Self.fillers.contains($0.text.lowercased().trimmingCharacters(in: .punctuationCharacters)) }
        if !extra.isEmpty {
            let places = extra.prefix(40).map { word -> String in "\(Self.range(word.start, word.end)) \(word.text)" }
            lines.append("  лишние слова: " + places.joined(separator: ", "))
        }
        return lines
    }

    private static func describe(_ piece: Piece, _ from: Double, _ to: Double) -> String {
        var parts: [String] = []
        if piece.faces > 1 { parts.append("лиц \(piece.faces)") } else if piece.faceHeight > 0 {
            parts.append(piece.faceHeight > 0.3 ? "лицо крупно" : piece.faceHeight > 0.12 ? "человек по пояс" : "человек вдали")
        }
        if let shake = piece.shake { parts.append(shake > 0.2 ? "камера трясётся" : piece.pan > 0.1 ? "камера движется" : "камера спокойная") }
        if piece.blurred { parts.append("размыто") }
        parts.append(String(format: "качество %.1f", piece.quality))
        parts += piece.labels
        return "\(range(from, to)): " + parts.joined(separator: ", ")
    }

    /// Фразы: новая после паузы или конца предложения.
    static func phrases(_ words: [Captioner.Word]) -> [[Captioner.Word]] {
        var result: [[Captioner.Word]] = []
        for word in words {
            if let last = result.last?.last, word.start - last.end < 0.3, !".!?…".contains(last.text.last ?? " ") {
                result[result.count - 1].append(word)
            } else {
                result.append([word])
            }
        }
        return result
    }

    private static func time(_ value: Double) -> String { String(format: "%.2f", value) }
    private static func range(_ from: Double, _ to: Double) -> String { "\(time(from))-\(time(to))" }
}
