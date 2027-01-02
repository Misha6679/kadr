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

    /// Распознанная речь. Пополняется по частям: остановка на середине не теряет готового.
    struct Heard: Codable, Equatable {
        var words: [Captioner.Word] = []
        var until = 0.0        // до какой секунды файла распознано
        var missed: [Span] = []   // части, на которых распознаватель сбоил
        var done = false
    }

    static let version = 3
    var version = Footage.version
    var covered: Span          // какая часть файла разобрана
    var first: Double          // начало видеодорожки, не всегда 0
    var width: Double, height: Double
    var step = 0.5             // как часто смотрели на кадр
    var pieces: [Piece] = []
    var gaze: [Gaze] = []
    var listened = false       // звук прочитан; без этого «звука нет» сказать нельзя
    var hasSound = false
    var loud: [Span]?          // nil — разница между тихим и громким мала, о паузах судить нельзя
    var speech: [String: Heard] = [:]   // по языкам
    // Появилось во второй версии. В разборах первой этих полей нет.
    var takes: [Take]?         // рабочие части планов; nil — ход камеры не измерен
    var moods: [Feeling]?      // эмоции на лице; nil — не смотрели
    var sounds: [Feeling]?     // смех, аплодисменты, крики
    var voice: Voice?
    var unsteady: Bool?        // ход камеры пробовали измерить, но файл так не читается

    /// Слова на этом языке. nil — ещё не распознаны.
    func words(_ language: String) -> [Captioner.Word]? {
        guard let heard = speech[language], heard.done else { return nil }
        return heard.words
    }

    /// Точно ли в этом промежутке никто не говорит.
    func isSilent(_ from: Double, _ to: Double, _ language: String) -> Bool {
        guard listened else { return false }
        if !hasSound { return true }
        guard let heard = speech[language], heard.done, !heard.missed.contains(where: { $0.from < to && $0.to > from }) else { return false }
        return !heard.words.contains { $0.start + $0.duration / 2 >= from && $0.start + $0.duration / 2 < to }
    }

    /// Куда смотреть в этом промежутке: лица, а если их почти нет — центр внимания.
    func focus(_ from: Double, _ to: Double) -> Double? {
        func middle(_ values: [Double]) -> Double? { values.isEmpty ? nil : values.sorted()[values.count / 2] }
        let near = pieces.filter { $0.from < to && $0.to > from }
        let margin = step * 0.6
        let seen = gaze.filter { $0.time >= from - margin && $0.time <= to + margin }.map(\.x)
        // Лицо мелькнуло один раз — это ещё не герой кадра.
        let enough = max(1, (to - from) / step * 0.3)
        if Double(seen.count) >= enough { return middle(seen) }
        return middle(near.compactMap(\.focus))
    }

    /// Камеру наводили на кадр или опускали хотя бы полсекунды.
    var startsLate: Bool {
        guard let takes, let first = takes.first, let last = takes.last else { return false }
        return first.from - max(covered.from, self.first) >= 0.5 || covered.to - last.to >= 0.5
    }

    /// Эмоции на лице и в звуке, которые задевают промежуток.
    func feelings(_ from: Double, _ to: Double) -> [Feeling] {
        ((moods ?? []) + (sounds ?? [])).filter { $0.from < to - 0.1 && $0.to > from + 0.1 }.sorted { $0.from < $1.from }
    }

    /// Слышен ли здесь смех или аплодисменты. Крики и плач на фоне под музыкой только мешают.
    func reacts(_ from: Double, _ to: Double) -> Bool {
        (sounds ?? []).contains { Reactions.welcome.contains($0.name) && $0.strength >= 0.7 && $0.from < to - 0.3 && $0.to > from + 0.3 }
    }

    /// До какой секунды тянется рабочая часть плана, а без замеров камеры — сам план.
    func shotEnd(at time: Double) -> Double {
        if let takes { return takes.first { $0.from <= time && $0.to >= time }?.to ?? time }
        guard let shot = pieces.last(where: { $0.from <= time })?.shot else { return covered.to }
        return pieces.last { $0.shot == shot }?.to ?? covered.to
    }
}

struct Span: Codable, Equatable {
    var from: Double, to: Double
}

/// Ритм, удары и громкие места песни.
struct Tune: Codable, Equatable {
    static let version = 2
    var version = Tune.version
    var length: Double
    var rhythm: Rhythm?
    var loud: [Span] = []
    var hits: [Hit] = []
    var pulse = Data()         // огибающая атак, 100 значений в секунду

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
    /// Номер места съёмки для каждого куска файла. Пусто, пока места не сравнивали.
    var places: [String: [Int]] = [:]
    /// Кадры с листов, которые видел Claude: по ним номер кадра превращается в файл и секунду.
    var cells: [Sheet.Cell] = []
    var code = ""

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

    /// Какая часть файла нужна клипу, с запасом в секунду.
    static func need(_ clip: Clip) -> Span {
        Span(from: max(0, seconds(clip.inPoint) - 1), to: min(seconds(clip.sourceDuration), seconds(clip.outPoint) + 1))
    }

    /// Готовый разбор, если он охватывает весь клип. Иначе неразобранное место сошло бы за тишину.
    static func ready(_ clip: Clip) -> Footage? {
        guard let found = read(Footage.self, clip.fileName), found.version == Footage.version else { return nil }
        let inner = Span(from: seconds(clip.inPoint), to: seconds(clip.outPoint))
        return found.covered.from <= inner.from + 0.05 && found.covered.to >= inner.to - 0.05 ? found : nil
    }

    static func load(for project: Project, language: String) -> Library {
        var result = Library(language: language)
        for clip in project.footageClips {
            if let ready = ready(clip) { result.footage[clip.fileName] = ready }
        }
        for item in project.music {
            if let ready = read(Tune.self, item.fileName), ready.version == Tune.version { result.tunes[item.fileName] = ready }
        }
        result.places = Atlas.ready(result.footage)?.places ?? [:]
        return result
    }

    func words(_ file: String) -> [Captioner.Word] { footage[file]?.words(language) ?? [] }

    /// Язык могли сменить, пока ответ был у Claude: тогда берём тот, на котором речь распознана.
    func spoken() -> Library {
        guard !footage.values.contains(where: { $0.words(language) != nil }),
              let other = footage.values.flatMap({ item in item.speech.filter { $0.value.done }.keys }).first else { return self }
        var result = self
        result.language = other
        return result
    }
}

/// Какие куски сняты с одного места и ракурса. Считается сразу для всех видео проекта: номера имеют смысл только вместе.
struct Atlas: Codable, Equatable {
    var stamp: String
    var places: [String: [Int]]   // по кускам каждого файла

    /// У каждого набора видео свой файл: разбор другого проекта этот не сотрёт.
    private static func file(_ footage: [String: Footage]) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in footage.keys.sorted().joined(separator: " ").utf8 { hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211 }
        return "places-" + String(hash, radix: 16)
    }

    /// Годится ли сохранённое сравнение: те же файлы, разобранные так же.
    private static func stamp(_ footage: [String: Footage]) -> String {
        footage.keys.sorted().map { name -> String in
            guard let item = footage[name] else { return name }
            return "\(name) \(item.version) \(item.covered.from) \(item.covered.to) \(item.pieces.count)"
        }.joined(separator: "\n")
    }

    static func ready(_ footage: [String: Footage]) -> Atlas? {
        guard !footage.isEmpty, let found = Library.read(Atlas.self, file(footage)), found.stamp == stamp(footage) else { return nil }
        return found
    }

    static func refresh(_ footage: [String: Footage]) throws {
        guard !footage.isEmpty, ready(footage) == nil else { return }
        var prints: [PlacePrint?] = [], tied: [Int] = []
        var next = 0
        let names = footage.keys.sorted()
        for name in names {
            var known: [Int: Int] = [:]
            for piece in footage[name]?.pieces ?? [] {
                // Куски одной рабочей части продолжают друг друга: сравнивать их незачем.
                let middle = (piece.from + piece.to) / 2
                let take = footage[name]?.takes?.firstIndex { $0.from <= middle && $0.to >= middle } ?? 10_000 + piece.shot
                if known[take] == nil {
                    known[take] = next
                    next += 1
                }
                prints.append(piece.print)
                tied.append(known[take] ?? 0)
            }
        }
        let groups = Places.groups(prints, tied: tied)
        try Task.checkCancellation()
        var places: [String: [Int]] = [:]
        var from = 0
        for name in names {
            let count = footage[name]?.pieces.count ?? 0
            places[name] = Array(groups[from..<from + count])
            from += count
        }
        Library.write(Atlas(stamp: stamp(footage), places: places), file(footage))
    }
}

extension Project {
    /// По одному образцу на каждый исходный файл: и те, что в монтаже, и отложенные в запас прошлой сборкой.
    /// Границы — от начала первой до конца последней оставленной части, сами части отдаёт kept.
    var footageClips: [Clip] {
        var result: [Clip] = []
        for clip in clips + overlays.map(\.clip) {
            if let index = result.firstIndex(where: { $0.fileName == clip.fileName }) {
                result[index].inPoint = min(result[index].inPoint, clip.inPoint)
                result[index].outPoint = max(result[index].outPoint, clip.outPoint)
                result[index].volume = max(result[index].volume, clip.volume)
                let known = Set(result[index].markers.map(\.id))
                result[index].markers += clip.markers.filter { !known.contains($0.id) }
            } else {
                var plain = clip
                // Наложение стоит уменьшенным в углу, а на основной дорожке займёт весь кадр.
                if !clips.contains(where: { $0.id == clip.id }) { plain.fill = true }
                result.append(plain)
            }
        }
        for file in Set(sources.map(\.fileName)) {
            let spare = sources.filter { $0.fileName == file }
            let low = spare.map(\.inPoint).min() ?? 0, high = spare.map(\.outPoint).max() ?? 0
            guard let index = result.firstIndex(where: { $0.fileName == file }) else { continue }
            result[index].inPoint = min(low, result[index].inPoint)
            result[index].outPoint = max(high, result[index].outPoint)
            // Нули под музыкой поставил прошлый автомонтаж, а не пользователь.
            result[index].volume = spare[0].volume
            // Метки вне нынешних клипов удалить было нельзя, а те, что внутри, пользователь мог и убрать.
            let shown = clips.filter { $0.fileName == file }
            let known = Set(result[index].markers.map(\.id))
            result[index].markers += spare[0].markers.filter { marker in
                !known.contains(marker.id) && !shown.contains { marker.time >= $0.inPoint && marker.time < $0.outPoint }
            }
        }
        for spare in sources where !result.contains(where: { $0.fileName == spare.fileName }) {
            var whole = spare
            whole.outPoint = sources.filter { $0.fileName == spare.fileName }.map(\.outPoint).max() ?? spare.outPoint
            result.append(whole)
        }
        for index in result.indices { result[index].markers.sort { $0.time < $1.time } }
        // Порядок файлов не меняется от перестановки клипов автомонтажом: от него зависят номера кадров на листах.
        var order: [String: Int] = [:]
        for clip in sources + clips + overlays.map(\.clip) where order[clip.fileName] == nil { order[clip.fileName] = order.count }
        return result.sorted { order[$0.fileName, default: 0] < order[$1.fileName, default: 0] }
    }

    /// Части файла, которые оставил пользователь. Вырезанное им не показываем Claude и не возвращаем в ролик.
    func kept(_ file: String) -> [Range<Int64>] {
        let used = (clips + overlays.map(\.clip) + sources).filter { $0.fileName == file }
        var result: [Range<Int64>] = []
        for clip in used.sorted(by: { $0.inPoint < $1.inPoint }) where clip.outPoint > clip.inPoint {
            if let last = result.last, clip.inPoint <= last.upperBound {
                result[result.count - 1] = last.lowerBound..<max(last.upperBound, clip.outPoint)
            } else {
                result.append(clip.inPoint..<clip.outPoint)
            }
        }
        return result
    }

    /// Запас для следующих сборок: образец на каждую оставленную часть каждого файла.
    var stock: [Clip] {
        footageClips.flatMap { clip in
            kept(clip.fileName).enumerated().map { index, part in
                var piece = clip
                if index > 0 { piece.id = UUID() }
                piece.inPoint = part.lowerBound
                piece.outPoint = part.upperBound
                return piece
            }
        }
    }
}

/// Разбирает файлы проекта и складывает результат в кэш по одному: остановка не теряет готового.
enum FootageReader {
    struct Report {
        var summary: String
        var problems: [String]
        var files: Int   // сколько видео удалось разобрать
    }

    private static let rate = 16000.0
    private static let longest = 900.0   // секунд материала, по которым меряем ход камеры

    static func prepare(_ project: Project, language: String,
                        progress: @escaping @MainActor (String, Double) -> Void) async throws -> Report {
        let clips = project.footageClips
        let total = clips.reduce(0) { $0 + seconds($1.outPoint - $1.inPoint) }
        var problems: [String] = []
        var recognizer: Captioner.Recognizer?
        var refused = false, unheard = false
        var spoken = 0.0, files = 0
        var trimmed = 0
        var moods: [String] = []
        var coarse = false
        for (index, clip) in clips.enumerated() {
            let name = clips.count == 1 ? "видео" : "видео \(index + 1) из \(clips.count)"
            let base = Double(index) / Double(clips.count), share = 1 / Double(clips.count)
            // Лишний час записи, от которого оставили десять секунд, не разбираем.
            let need = Library.need(clip)
            do {
                var footage: Footage
                // Грубый разбор, сделанный из-за длины материала, повторяем, когда лишнее убрали.
                if let ready = Library.ready(clip), ready.takes != nil || ready.unsteady == true || total > longest {
                    footage = ready
                } else {
                    await progress("Смотрю \(name)", base)
                    footage = try await see(clip.url, need, total: total) { done in
                        await progress("Смотрю \(name)", base + share * 0.7 * done)
                    }
                    // Речь из разбора прошлой версии ещё годится: распознавать её дольше всего.
                    if let old = Library.read(Footage.self, clip.fileName), old.covered == footage.covered { footage.speech = old.speech }
                    Library.write(footage, clip.fileName)
                }
                files += 1
                if footage.takes == nil { coarse = true }
                if footage.startsLate { trimmed += 1 }
                let known = footage.words(language) != nil && footage.speech[language]?.missed.isEmpty == true
                if !footage.listened || (footage.hasSound && footage.sounds == nil) || (footage.hasSound && !known && !refused && !isFake) {
                    await progress("Слушаю \(name)", base + share * 0.7)
                    let sound = try await hear(clip.url, &footage)
                    Library.write(footage, clip.fileName)
                    if footage.hasSound, !known, !refused, !isFake {
                        do {
                            if recognizer == nil {
                                recognizer = try await Captioner.recognizer(Locale(identifier: language))
                                if recognizer?.supportsOnDeviceRecognition == false {
                                    problems.append("На телефоне нет модели для этого языка, речь распознаёт Apple на своих серверах")
                                }
                            }
                        } catch {
                            // Нет разрешения или языка: для остальных файлов будет то же самое.
                            refused = true
                            problems.append("Речь не разобрана: " + error.localizedDescription)
                        }
                        if let recognizer {
                            do {
                                footage = try await understand(sound, footage, clip.fileName, language, recognizer) { done in
                                    await progress("Слушаю \(name)", base + share * (0.7 + 0.3 * done))
                                }
                                if footage.speech[language]?.missed.isEmpty == false { problems.append("Часть речи не распознана: \(name)") }
                            } catch let error where !(error is CancellationError) {
                                problems.append("Речь не разобрана, \(name): \(error.localizedDescription)")
                            }
                        }
                    }
                }
                if footage.hasSound, footage.words(language) == nil { unheard = true }
                spoken += (footage.words(language) ?? []).reduce(0) { $0 + $1.duration }
                for feeling in footage.feelings(footage.covered.from, footage.covered.to) where !moods.contains(feeling.name) { moods.append(feeling.name) }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                unheard = true
                problems.append("Не разобрано \(name): \(error.localizedDescription)")
            }
            try Task.checkCancellation()
        }
        if files > 0 {
            await progress("Сравниваю места съёмки", 1)
            try Atlas.refresh(Library.load(for: project, language: language).footage)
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
        if coarse { problems.append("Ход камеры измерен не везде, там начало и конец кадра проверьте сами") }
        var found = [clips.count == 1 && files == 1 ? "Видео разобрано" : "Разобрано видео: \(files) из \(clips.count)"]
        if spoken >= 1 { found.append("речи \(timeLabel(ticks(spoken)))") } else if !unheard { found.append("речи нет") }
        if trimmed > 0 { found.append("неудачное начало или конец: \(trimmed)") }
        if !moods.isEmpty { found.append("эмоции и звуки: " + moods.prefix(4).joined(separator: ", ")) }
        if project.music.isEmpty { found.append("музыки нет, добавить можно на Edit") } else {
            found.append(bpm.map { "музыка \(Int($0.rounded())) уд/мин" } ?? "ритм музыки не найден")
        }
        return Report(summary: found.joined(separator: ", "), problems: problems, files: files)
    }

    /// Распознаёт речь и сохраняет её после каждой части.
    private static func understand(_ sound: [Float], _ ready: Footage, _ file: String, _ language: String,
                                   _ recognizer: Captioner.Recognizer, progress: (Double) async -> Void) async throws -> Footage {
        var result = ready
        result.speech[language] = try await Captioner.words(in: sound, rate: rate, start: ready.covered.from, loud: ready.loud,
                                                            after: ready.speech[language] ?? Footage.Heard(), with: recognizer) { heard, done in
            var part = ready
            part.speech[language] = heard
            Library.write(part, file)
            await progress(done)
        }
        Library.write(result, file)
        return result
    }

    /// Проверка экрана без настоящего распознавания: оно спросило бы разрешение.
    private static var isFake: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("-fakeClaude")
        #else
        return false
        #endif
    }

    /// Звук разобранной части. Файл без дорожки — это тишина, а ошибка чтения — нет: её запоминать нельзя.
    static func hear(_ url: URL, _ footage: inout Footage) async throws -> [Float] {
        let part = footage.covered
        var sound: [Float] = []
        do {
            sound = try await SoundFile.read(url, from: part.from, to: part.to, rate: rate, channels: 1)[0]
        } catch EditorError.noAudio {}
        try Task.checkCancellation()
        footage.listened = true
        footage.hasSound = sound.contains { abs($0) > 0.001 }
        footage.loud = Loudness.active(sound, rate: rate)?.map { Span(from: part.from + $0.lowerBound, to: part.from + $0.upperBound) }
        footage.voice = footage.hasSound ? Voice(sound, rate: rate, start: part.from) : nil
        footage.sounds = footage.hasSound ? Reactions.find(sound, rate: rate, start: part.from) : []
        try Task.checkCancellation()   // прерванный поиск ничего не нашёл бы, и это осталось бы в кэше навсегда
        return sound
    }

    static func listen(_ item: MusicItem) async throws -> Tune {
        if let ready = Library.read(Tune.self, item.fileName), ready.version == Tune.version { return ready }
        let length = seconds(item.sourceDuration), rate = 22050.0
        let sound = try await SoundFile.read(item.url, from: 0, to: length, rate: rate, channels: 1)[0]
        try Task.checkCancellation()
        let (hits, pulse) = CutGrid.listen(sound, rate: rate)
        let tune = Tune(length: length, rhythm: BeatFinder.find(sound, rate: rate), loud: Tune.loudParts(sound, rate: rate),
                        hits: hits, pulse: Data(pulse))
        Library.write(tune, item.fileName)
        return tune
    }

    // MARK: - Картинка

    /// Ход камеры меряем по всему видео подряд. Если материала больше 15 минут или файл так не читается, смотрим отдельные кадры.
    private static func see(_ url: URL, _ part: Span, total: Double, progress: (Double) async -> Void) async throws -> Footage {
        let target = max(2, total / 120)
        var failed = false
        if total <= longest {
            do {
                return try await watch(url, part, every: max(1.0 / 3, total / 900), target: target, progress: progress)
            } catch is CancellationError {
                throw CancellationError()
            } catch { failed = true }
        }
        var result = try await look(url, part, step: max(0.5, total / 600), target: target, progress: progress)
        if failed { result.unsteady = true }
        return result
    }

    /// Весь файл подряд: рабочие части планов, эмоции и лица.
    static func watch(_ url: URL, _ part: Span, every: Double, target: Double, progress: (Double) async -> Void) async throws -> Footage {
        let report = try await CameraReader.read(url, part, every: every, look: Eye.works ? Eye.faces : nil) { await progress(0.8 * $0) }
        var result = Footage(covered: part, first: report.first, width: report.width, height: report.height, step: every)
        result.gaze = report.seen.compactMap { Eye.gaze($0.faces, at: $0.time) }
        result.moods = Feeling.join(report.seen.compactMap { seen in seen.scores.map { Feeling.Look(time: seen.time, scores: $0) } }, step: every)
        var takes: [Take] = []
        for (number, (shot, usable)) in zip(report.shots, CameraReader.takes(report.shots)).enumerated() {
            takes += usable
            result.pieces += Piece.split(usable, in: shot, number: number, target: target)
        }
        result.takes = takes
        try await describe(&result, url) { await progress(0.8 + 0.2 * $0) }
        return result
    }

    /// Пары кадров через 1/15 секунды: по одиночным не видно ни движения, ни дрожания.
    static func look(_ url: URL, _ part: Span, step: Double, target: Double, progress: (Double) async -> Void) async throws -> Footage {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw EditorError.noVideo }
        let (range, size, transform, frames) = try await track.load(.timeRange, .naturalSize, .preferredTransform, .nominalFrameRate)
        let turned = CGRect(origin: .zero, size: size).applying(transform)
        let first = max(0, range.start.seconds), begin = max(first, part.from), end = min(range.end.seconds, part.to)
        guard end > begin else { throw EditorError.footage("кадры не читаются") }
        var result = Footage(covered: Span(from: part.from, to: part.to), first: first,
                             width: Double(abs(turned.width)), height: Double(abs(turned.height)), step: step)
        // У медленного видео второй кадр пары должен быть уже другим.
        let gap = max(1.0 / 15, frames > 0 ? 1.5 / Double(frames) : 0)

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 640)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let moments = Array(stride(from: begin, to: max(begin + 0.01, end - gap - 0.04), by: step))
        let times = moments.flatMap { [$0, $0 + gap] }.map { CMTime(seconds: $0, preferredTimescale: 6000) }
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
        result.pieces = Piece.split(looks, from: begin, length: end, target: target)
        try await describe(&result, url) { await progress(0.8 + 0.2 * $0) }
        return result
    }

    /// Что в кадре. Внутри куска содержание почти не меняется: хватает среднего кадра.
    private static func describe(_ result: inout Footage, _ url: URL, progress: (Double) async -> Void) async throws {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 640)
        generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 5)
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 5)
        var blind = 0
        let log = (try? await Encoding.of(url)).map { $0.curve.peak > 1 } ?? false
        for index in result.pieces.indices {
            try Task.checkCancellation()
            let piece = result.pieces[index]
            // У Log и HDR средняя яркость ничего не говорит о том, темно ли в кадре.
            if log { result.pieces[index].light = 0.5 }
            let faces = result.gaze.filter { $0.time >= piece.from && $0.time < piece.to }
            result.pieces[index].faceHeight = faces.map(\.height).max() ?? 0
            if let image = try? await generator.image(at: CMTime(seconds: piece.best ?? (piece.from + piece.to) / 2, preferredTimescale: 6000)).image {
                Eye.describe(image, &result.pieces[index])
                result.pieces[index].print = Places.describe(image)
            } else {
                blind += 1
            }
            await progress(Double(index + 1) / Double(result.pieces.count))
        }
        guard blind * 2 <= result.pieces.count else { throw EditorError.footage("кадры не читаются") }
        try Task.checkCancellation()
    }
}

/// Запросы Vision. Любая ошибка оставляет поля пустыми: автомонтаж обойдётся без подсказки.
enum Eye {
    /// В симуляторе Vision падает или выдаёт случайные метки.
    static var works: Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        return true
        #endif
    }

    static func gaze(_ image: CGImage, at time: Double) -> Footage.Gaze? {
        works ? gaze(boxes(image), at: time) : nil
    }

    /// Лица и эмоция самого крупного из них.
    static func faces(_ image: CGImage) -> (faces: [CGRect], scores: [Double]?) {
        let found = boxes(image)
        return (found, found.max { $0.height < $1.height }.flatMap { Face.scores(image, $0) })
    }

    private static func boxes(_ image: CGImage) -> [CGRect] {
        let request = VNDetectFaceRectanglesRequest()
        try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        return request.results?.map(\.boundingBox) ?? []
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
    /// cells — кадры под номерами, которые Claude уже видел; без них номера считаются заново.
    func describe(_ project: Project, cells seen: [Sheet.Cell]? = nil) -> String? {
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
        if let grid = Montage.grid(project, self) { lines.append(Self.describe(grid)) }
        let cells = seen ?? choice(project)
        for clip in clips { lines += describe(clip, in: project, cells) }
        return lines.joined(separator: "\n")
    }

    private static func describe(_ grid: Montage.Grid) -> String {
        let places = zip(grid.edges, grid.edges.dropFirst()).enumerated().map { index, edge in
            "\(index + 1): \(time(seconds(edge.0))) \(time(seconds(edge.1 - edge.0)))"
        }
        var text = "Сетка склеек, мест \(grid.count), вся длина \(time(seconds(grid.length))) с. Место: начало и длина, секунды. " + places.joined(separator: "; ")
        if grid.sampled > 0 {
            let end = time(seconds(grid.edges[grid.sampled]))
            text += ". Образец от пользователя: места 1–\(grid.sampled), до \(end) с, " + (grid.same ? "песня и склейки те же" : "длина кадров как в нём")
        }
        return text
    }

    /// Куски, из которых Claude выбирает, по порядку номеров. Много похожих только мешают: у каждого файла берём лучшие, у файлов с речью — несколько.
    func choice(_ project: Project) -> [Sheet.Cell] {
        let known = numbers()
        var lists = project.footageClips.map { clip -> [Sheet.Cell] in
            guard let footage = footage[clip.fileName] else { return [] }
            let found = pieces(clip, in: project).map { index, piece -> Sheet.Cell in
                let peak = footage.feelings(piece.from, piece.to).first { $0.peak >= piece.from && $0.peak < piece.to }?.peak
                var plain = piece
                plain.print = nil   // приметы нужны только сравнению мест
                let time = clamp(peak ?? piece.best ?? (piece.from + piece.to) / 2, piece.from, piece.to)
                plain.focus = footage.focus(max(piece.from, time - 0.5), min(piece.to, time + 0.5)) ?? piece.focus
                let place = index.flatMap { index in known[clip.fileName].flatMap { $0.indices.contains(index) ? $0[index] : nil } }
                return Sheet.Cell(file: clip.fileName, piece: plain, time: time, place: place)
            }
            // Кадры с эмоцией не пропадают из-за того, что рядом есть картинка ровнее.
            func rank(_ cell: Sheet.Cell) -> Double {
                let felt = footage.feelings(cell.piece.from, cell.piece.to).contains { $0.peak >= cell.piece.from && $0.peak < cell.piece.to }
                return cell.piece.quality + (felt ? 1 : 0)
            }
            let best = found.sorted { rank($0) > rank($1) }
            // В разговорном видео важны фразы, хватит нескольких кадров. Случайное слово за кадром его таким не делает.
            let kept = project.kept(clip.fileName)
            let whole = kept.reduce(0) { $0 + seconds($1.upperBound - $1.lowerBound) }
            let said = words(clip.fileName).filter { word in kept.contains { $0.contains(ticks(word.start + word.duration / 2)) } }.reduce(0) { $0 + $1.duration }
            return said < 0.15 * whole ? best : Array(best.prefix(4))
        }
        // По одному из каждого файла, пока есть место на листах: длинное видео не вытесняет короткие.
        var taken = lists.map { _ in 0 }, total = 0, grew = true
        while grew, total < Sheet.limit {
            grew = false
            for index in lists.indices where taken[index] < lists[index].count && total < Sheet.limit {
                taken[index] += 1
                total += 1
                grew = true
            }
        }
        for index in lists.indices { lists[index] = lists[index].prefix(taken[index]).sorted { $0.piece.from < $1.piece.from } }
        return lists.flatMap { $0 }
    }

    /// Номера мест по кускам. Пока места не сравнивали, у каждого плана своё.
    func numbers() -> [String: [Int]] {
        if !places.isEmpty, footage.allSatisfy({ places[$0.key]?.count == $0.value.pieces.count }) { return places }
        var result: [String: [Int]] = [:]
        var next = 0
        for file in footage.keys.sorted() {
            var known: [Int: Int] = [:]
            for piece in footage[file]?.pieces ?? [] {
                if known[piece.shot] == nil {
                    known[piece.shot] = next
                    next += 1
                }
                result[file, default: []].append(known[piece.shot] ?? 0)
            }
        }
        return result
    }

    /// С какого места снята эта секунда файла.
    func place(_ file: String, at time: Double, _ numbers: [String: [Int]]) -> Int? {
        guard let pieces = footage[file]?.pieces, let list = numbers[file], list.count == pieces.count else { return nil }
        func distance(_ piece: Piece) -> Double { max(0, piece.from - time, time - piece.to) }
        return pieces.indices.min { distance(pieces[$0]) < distance(pieces[$1]) }.map { list[$0] }
    }

    /// Куски оставленных пользователем частей. Номер — место куска в разборе.
    private func pieces(_ clip: Clip, in project: Project) -> [(index: Int?, piece: Piece)] {
        guard let footage = footage[clip.fileName] else { return [] }
        var result: [(index: Int?, piece: Piece)] = []
        for part in project.kept(clip.fileName).map({ Span(from: seconds($0.lowerBound), to: seconds($0.upperBound)) }) {
            let before = result.count
            for (index, piece) in footage.pieces.enumerated() where piece.from < part.to - 0.3 && piece.to > part.from + 0.3 {
                var shown = piece
                shown.from = max(piece.from, part.from)
                shown.to = min(piece.to, part.to)
                result.append((index, shown))
            }
            // Оставленный пользователем кусок виден всегда, даже если камера в нём не успокоилась.
            if result.count == before, footage.takes != nil {
                result.append((nil, Piece(from: part.from, to: part.to, shot: 0, blurred: false, light: 0.5, pan: 0, camera: "камера не успокоилась", rough: true)))
            }
        }
        return result
    }

    private func describe(_ clip: Clip, in project: Project, _ cells: [Sheet.Cell]) -> [String] {
        let from = seconds(clip.inPoint), to = seconds(clip.outPoint)
        let name = EditorCommands.tag(file: clip.fileName)
        guard let footage = footage[clip.fileName] else { return ["\(name): \(Self.range(from, to)) с, не разобран"] }
        let kept = project.kept(clip.fileName).map { Span(from: seconds($0.lowerBound), to: seconds($0.upperBound)) }
        var head: [String] = [kept.map { Self.range($0.from, $0.to) }.joined(separator: " и ") + " с"]
        head.append(footage.width > footage.height ? "горизонтальное" : "вертикальное")
        let words = self.words(clip.fileName).filter { word in
            let middle = word.start + word.duration / 2
            return kept.contains { middle >= $0.from && middle < $0.to }
        }
        if !footage.listened { head.append("звук не прочитан") } else if !footage.hasSound { head.append("без звука") } else {
            head.append(footage.words(language) == nil ? "речь не распознана" : words.isEmpty ? "речи нет" : "есть речь")
        }
        if clip.volume == 0 { head.append("звук выключен автором") }
        let ready = kept.flatMap { part in (footage.takes ?? []).map { Span(from: max($0.from, part.from), to: min($0.to, part.to)) } }.filter { $0.to - $0.from > 0.3 }
        if !ready.isEmpty { head.append("камера готова " + ready.map { Self.range($0.from, $0.to) }.joined(separator: " и ")) }
        if let missed = footage.speech[language]?.missed, !missed.isEmpty {
            head.append("не распознано " + missed.map { Self.range($0.from, $0.to) }.joined(separator: ", "))
        }
        var lines = ["\(name): " + head.joined(separator: ", ")]
        for (index, cell) in cells.enumerated() where cell.file == clip.fileName {
            lines.append("  №\(index + 1) " + Self.describe(cell, footage.feelings(cell.piece.from, cell.piece.to)))
        }
        let feelings = kept.flatMap { footage.feelings($0.from, $0.to) }
        if !feelings.isEmpty {
            lines.append("  эмоции: " + feelings.prefix(12).map { "\($0.name) \(Self.range($0.from, $0.to)), пик \(Self.time($0.peak))" }.joined(separator: "; "))
        }
        for marker in clip.markers where !marker.text.isEmpty { lines.append("  метка автора \(Self.time(seconds(marker.time))): \(marker.text)") }
        let phrases = Self.phrases(words)
        let levels = phrases.compactMap { footage.voice?.level($0[0].start, $0[$0.count - 1].end) }.sorted()
        for phrase in phrases {
            let from = phrase[0].start, to = phrase[phrase.count - 1].end
            var signs = Self.signs(footage.feelings(from, to))
            if levels.count >= 3, let level = footage.voice?.level(from, to) {
                let usual = levels[levels.count / 2]
                if level >= usual + 4 { signs.append("громче обычного") } else if level <= usual - 6 { signs.append("тихо") }
            }
            let note = signs.isEmpty ? "" : " [" + signs.joined(separator: ", ") + "]"
            lines.append("  " + Self.range(from, to) + note + " " + phrase.map(\.text).joined(separator: " "))
        }
        let extra = words.filter { Self.fillers.contains($0.text.lowercased().trimmingCharacters(in: .punctuationCharacters)) }
        if !extra.isEmpty {
            let places = extra.prefix(40).map { word -> String in "\(Self.range(word.start, word.end)) \(word.text)" }
            lines.append("  лишние слова: " + places.joined(separator: ", "))
        }
        return lines
    }

    /// Эмоции словами: чем сильнее, тем раньше. Пик нужен, чтобы не резать на нём.
    private static func signs(_ feelings: [Feeling]) -> [String] {
        feelings.sorted { $0.strength > $1.strength }.prefix(3).map { "\($0.name), пик \(time($0.peak))" }
    }

    private static func describe(_ cell: Sheet.Cell, _ feelings: [Feeling]) -> String {
        let piece = cell.piece
        var parts = [cell.place.map { "место \($0 + 1)" }, piece.camera].compactMap { $0 }
        if piece.faces > 1 { parts.append("лиц \(piece.faces)") } else if piece.faceHeight > 0 {
            parts.append(piece.faceHeight > 0.3 ? "лицо крупно" : piece.faceHeight > 0.12 ? "человек по пояс" : "человек вдали")
        }
        parts += signs(feelings)
        if piece.camera == nil, let shake = piece.shake { parts.append(shake > 0.2 ? "камера трясётся" : piece.pan > 0.1 ? "камера движется" : "камера спокойная") }
        if let life = piece.life { if life < 0.06 { parts.append("почти неподвижно") } else if life > 0.35 { parts.append("много движения") } }
        if piece.blurred { parts.append("размыто") }
        parts.append(String(format: "качество %.1f", piece.quality))
        parts += piece.labels
        return "\(range(piece.from, piece.to)): " + parts.joined(separator: ", ")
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
