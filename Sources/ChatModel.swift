import AVFoundation
import SwiftUI
import UIKit

/// Разговор с Claude или Gemini: отправляет сообщения, выполняет команды, хранит историю в памяти до закрытия приложения.
@MainActor
final class ChatModel: ObservableObject {
    struct Entry: Identifiable, Equatable {
        enum Kind { case user, answer, action, problem }
        let id = UUID()
        let kind: Kind
        let text: String
    }

    @Published private(set) var entries: [Entry] = []
    @Published private(set) var busy = false
    /// Служба просит подождать: на бесплатном тарифе лимит на минуту невелик.
    @Published private(set) var waiting = false
    /// Новый запрос для приложения Claude, если его команды не подошли.
    @Published private(set) var correction: String?
    /// Ход разбора видео перед автомонтажом.
    @Published private(set) var reading: (text: String, done: Double)?
    /// Просьба, для которой видео уже разобраны: ждёт нажатия, потому что за время разбора пользователь мог отвлечься.
    @Published private(set) var ready: String?
    /// Просьба, разбор для которой прервали.
    @Published private(set) var paused: String?
    /// Вставленный ответ, применение которого прервали: Claude для него больше не нужен.
    @Published private(set) var unfinished: String?
    /// Листы с кадрами исходников для нынешней просьбы.
    @Published private(set) var sheets: [URL] = []
    /// Прерван ли ответ, который можно продолжить без нового сообщения.
    @Published private var canRetry = false
    @Published private(set) var spent = 0.0
    @Published private var keys = Set(ChatService.allCases.filter { Keychain.key($0) != nil })

    var client = ClaudeClient()
    var gemini = GeminiClient()
    /// История для API. Только дополняется: изменённую историю Claude отклоняет.
    private(set) var messages: [[String: Any]] = []
    /// С кем идёт этот разговор. Чужую историю другая служба не примет.
    private var service = ChatService.claude
    private var work: Task<Void, Never>?
    /// Просьба, ответ на которую ждём из приложения Claude, и разговор до неё.
    private var asked: (text: String, talk: [String], montage: Bool)?
    /// Меняется при новом разговоре: запоздавший разбор прежнего проекта сюда уже ничего не пишет.
    private var session = 0
    /// Ролик сразу после автомонтажа. Если проект от него отличается, в нём есть ручная работа.
    private var assembled: Project?
    private var copied: Project?   // чтобы «отменить и ещё раз» не плодило одинаковые копии
    /// Язык речи в исходниках, его выбирает пользователь.
    @AppStorage("speechLanguage") private var language = "ru-RU"

    // MARK: - Ключ

    func hasKey(_ service: ChatService) -> Bool { keys.contains(service) }

    func saveKey(_ key: String, for service: ChatService) throws {
        try Keychain.save(key.trimmingCharacters(in: .whitespacesAndNewlines), for: service)
        keys.insert(service)
    }

    func deleteKey(_ service: ChatService) {
        Keychain.delete(service)
        keys.remove(service)
        if service == self.service { reset() }
    }

    func reset() {
        work?.cancel()
        entries = []
        messages = []
        spent = 0
        canRetry = false
        correction = nil
        asked = nil
        ready = nil
        paused = nil
        unfinished = nil
        reading = nil
        sheets = []
        session += 1
        assembled = nil
    }

    // MARK: - Разговор

    /// montage — вместе с просьбой уходит разбор видео. Без спроса его не шлём: в нём вся речь.
    func send(_ text: String, model: AIModel, mayLook: Bool, montage: Bool = false, store: ProjectStore, player: PlayerModel) {
        guard !busy else { return }
        ready = nil
        paused = nil
        unfinished = nil
        if model.service != service {
            messages = []
            service = model.service
        }
        if !mayLook { hidePictures() }
        entries.append(Entry(kind: .user, text: text))
        func said(_ text: String) -> [String: Any] { ["type": "text", "text": text] }
        var content = [said("<project>\(Self.snapshot(store, player))</project>")]
        if montage {
            let pictures = mayLook ? sheets.compactMap { try? Data(contentsOf: $0) } : []
            if let footage = footage(store, sheets: !pictures.isEmpty) { content.append(said(footage)) }
            content += pictures.map(Self.picture)
        }
        content.append(said(text))
        messages.append(["role": "user", "content": content])
        run(model: model, mayLook: mayLook, store: store, player: player)
    }

    /// Есть ли в неотвеченной просьбе расшифровка речи: другой службе её без согласия не отправляем.
    var carriesFootage: Bool {
        (unanswered?["content"] as? [[String: Any]])?.contains { ($0["text"] as? String)?.contains("<footage>") == true } ?? false
    }

    /// После смены службы можно продолжить, только если на просьбу ещё никто не начал отвечать.
    func canRetry(with model: AIModel) -> Bool { canRetry && (model.service == service || unanswered != nil) }

    private var unanswered: [String: Any]? {
        guard let last = messages.last, last["role"] as? String == "user",
              let blocks = last["content"] as? [[String: Any]], blocks.first?["type"] as? String == "text" else { return nil }
        return last
    }

    func retry(model: AIModel, mayLook: Bool, store: ProjectStore, player: PlayerModel) {
        guard !busy, canRetry(with: model) else { return }
        if model.service != service {
            messages = [unanswered].compactMap { $0 }
            service = model.service
        }
        if !mayLook { hidePictures() }
        run(model: model, mayLook: mayLook, store: store, player: player)
    }

    /// Показ кадров выключили, пока просьба ждала ответа: листы из неё убираем.
    private func hidePictures() {
        guard var message = unanswered else { return }
        message["content"] = (message["content"] as? [[String: Any]] ?? []).compactMap { block -> [String: Any]? in
            if block["type"] as? String == "image" { return nil }
            var block = block
            if let text = block["text"] as? String { block["text"] = text.replacingOccurrences(of: ChatTools.sheets + "\n\n", with: "") }
            return block
        }
        messages[messages.count - 1] = message
    }

    private static func picture(_ jpeg: Data) -> [String: Any] {
        let source = ["type": "base64", "media_type": "image/jpeg", "data": jpeg.base64EncodedString()]
        return ["type": "image", "source": source]
    }

    func stop() { work?.cancel() }

    private func run(model: AIModel, mayLook: Bool, store: ProjectStore, player: PlayerModel) {
        busy = true
        canRetry = false
        work = Task {
            defer { busy = false }
            do {
                try await answer(model, mayLook, store, player)
            } catch is CancellationError {
                canRetry = !messages.isEmpty
                if !messages.isEmpty { entries.append(Entry(kind: .problem, text: "Остановлено.")) }
            } catch {
                canRetry = true
                entries.append(Entry(kind: .problem, text: error.localizedDescription))
            }
        }
    }

    private func answer(_ model: AIModel, _ mayLook: Bool, _ store: ProjectStore, _ player: PlayerModel) async throws {
        guard let key = Keychain.key(service) else { throw ChatError.message("Нет ключа API.") }
        // Все правки ответа — одна запись в истории отмены. Здесь проект до первой из них.
        var original: Project?
        var built = false
        for _ in 0..<service.stepLimit {
            let reply = try await ask(model, key, mayLook)
            try Task.checkCancellation()
            spent += reply.cost
            switch reply.stopReason {
            case "tool_use":
                show(reply.content)
                var results: [[String: Any]] = []
                for block in reply.content where block["type"] as? String == "tool_use" {
                    results.append(await perform(block, mayLook, store, player, &original, &built))
                    try Task.checkCancellation()
                }
                // Ответ и результаты уходят в историю вместе: команда без результата сделала бы её негодной.
                messages.append(["role": "assistant", "content": reply.content])
                messages.append(["role": "user", "content": results])
            case "end_turn", "stop_sequence":
                messages.append(["role": "assistant", "content": reply.content])
                show(reply.content)
                return
            case "refusal":
                throw ChatError.message("\(service.title) отказался отвечать на этот запрос. Переформулируйте его или начните новый чат.")
            case "max_tokens":
                throw ChatError.message("Ответ получился слишком длинным. Попросите сделать меньше за один раз.")
            default:
                throw ChatError.message("\(service.title) остановился: \(reply.stopReason).")
            }
        }
        throw ChatError.message("\(service.title) сделал \(service.stepLimit) шагов и не закончил. Нажмите «Продолжить», если всё идёт как надо.")
    }

    private func ask(_ model: AIModel, _ key: String, _ mayLook: Bool) async throws -> ChatReply {
        switch model.service {
        case .claude:
            var client = self.client
            client.pause = announced(client.pause)
            // Набор команд для Claude постоянный: от этого зависят кэш и проверка истории.
            return try await client.send(key: key, model: model, system: ChatTools.system, tools: ChatTools.all, messages: messages)
        case .gemini:
            var gemini = self.gemini
            gemini.pause = announced(gemini.pause)
            // Без кадров нет и команды: отказ в просмотре стоил бы запроса из дневного лимита.
            return try await gemini.send(key: key, model: model, system: mayLook ? ChatTools.system : ChatTools.blindSystem,
                                         tools: mayLook ? ChatTools.all : ChatTools.blindTools, messages: messages)
        }
    }

    private func announced(_ pause: @escaping (Double) async throws -> Void) -> (Double) async throws -> Void {
        { @MainActor [weak self] seconds in
            self?.waiting = true
            defer { self?.waiting = false }
            try await pause(seconds)
        }
    }

    private func show(_ content: [[String: Any]]) {
        let text = content.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
            .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { entries.append(Entry(kind: .answer, text: text)) }
    }

    // MARK: - Автомонтаж

    static func wantsMontage(_ text: String) -> Bool {
        let text = text.lowercased().replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "авто монтаж", with: "автомонтаж")
        return text.contains("автомонтаж") || ["смонтируй ролик", "смонтируй видео", "смонтируй всё", "смонтируй все", "сделай монтаж"].contains { text.hasPrefix($0) }
    }

    /// Просят ли собрать ролик заново: тогда Claude нужны листы с кадрами.
    static func rebuilds(_ text: String) -> Bool {
        let text = text.lowercased()
        return wantsMontage(text) || ["монтаж", "пересобер", "короче", "длиннее", "динамич", "вариант", "быстре", "медленне", "спокойне", "другие кадр", "другой кадр",
                                      "замени кадр", "в ритм", "по ритму"].contains { text.contains($0) }
    }

    /// Разбирает видео проекта, рисует листы с кадрами и вызывает done. Просьба ждёт нажатия в ready, если разбор занял время,
    /// прошёл не полностью или листы пользователь прикладывает сам.
    func prepareMontage(_ wish: String, store: ProjectStore, waits: Bool, always: Bool = false, pictures: Bool = true, done: @escaping () -> Void) {
        guard !busy else { return }
        busy = true
        ready = nil
        paused = nil
        unfinished = nil
        correction = nil
        canRetry = false
        sheets = []
        let project = store.project, current = session, language = language, id = store.currentID
        work = Task {
            let started = Date()
            UIApplication.shared.isIdleTimerDisabled = true   // погасший экран остановил бы разбор
            var report: FootageReader.Report?
            var pages: [URL] = []
            var stopped = false
            do {
                var found = try await FootageReader.prepare(project, language: language) { [weak self] text, share in
                    if self?.session == current { self?.reading = (text, share) }
                }
                if pictures, found.files > 0 {
                    do {
                        pages = try await Sheet.make(project, id, language: language) { [weak self] share in
                            if self?.session == current { self?.reading = ("Готовлю листы с кадрами", share) }
                        }
                    } catch let error where !(error is CancellationError) {
                        found.problems.append("Листы с кадрами не получились, моменты будут выбраны по описанию: \(error.localizedDescription)")
                    }
                }
                try Task.checkCancellation()
                report = found
            } catch {
                report = nil
                stopped = true
            }
            UIApplication.shared.isIdleTimerDisabled = false
            busy = false
            guard session == current else { return }
            reading = nil
            if stopped {
                paused = wish
                entries.append(Entry(kind: .problem, text: "Разбор остановлен. Готовые видео сохранены, остальные разберу, когда продолжите."))
                return
            }
            guard let report else { return }
            entries.append(Entry(kind: .action, text: report.summary))
            entries += report.problems.map { Entry(kind: .problem, text: $0) }
            guard report.files > 0 else {
                paused = wish   // просьбу не придётся набирать заново
                return
            }
            sheets = pages
            // Об ошибках пользователь должен узнать до отправки, а не после.
            let slow = waits && (Date().timeIntervalSince(started) > 2 || !pages.isEmpty)
            if slow || always || !report.problems.isEmpty { ready = wish } else { done() }
        }
    }

    /// Разбор и правила монтажа для запроса. Читается с диска: пока открыт Claude, Kadr могли закрыть.
    /// Нужны автомонтажу и правкам собранного им ролика: «короче» иначе пришлось бы делать вслепую.
    /// seen — номера из прошлого ответа, который просим исправить.
    private func footage(_ store: ProjectStore, sheets: Bool, seen: Sheet.Saved? = nil) -> String? {
        let library = Library.load(for: store.project, language: language).spoken()
        let record = seen ?? Sheet.remember(library.choice(store.project), for: store.currentID, store.project.aspect)
        guard let text = library.describe(store.project, cells: record.cells) else { return nil }
        return ([ChatTools.montage] + (sheets ? [ChatTools.sheets] : []) + ["<footage>\nКод листов: \(record.code)\n\(text)\n</footage>"]).joined(separator: "\n\n")
    }

    /// Разборы файлов и кадры под теми номерами, которые видел Claude. code — из его ответа.
    private func library(_ store: ProjectStore, _ code: String? = nil) -> Library {
        var result = Library.load(for: store.project, language: language).spoken()
        let record = code.flatMap(Sheet.find) ?? Sheet.saved(store.currentID)
        result.cells = record?.cells ?? result.choice(store.project)
        result.code = record?.code ?? ""
        return result
    }

    /// Проект поправили после того, как листы нарисованы: номера на них уже не те.
    func outdated(_ store: ProjectStore) -> Bool {
        guard !sheets.isEmpty else { return false }
        let library = Library.load(for: store.project, language: language).spoken()
        let now = Sheet.code(library.choice(store.project), store.currentID, store.project.aspect)
        return Sheet.saved(store.currentID)?.code != now
    }

    /// Код листов из вставленного ответа. Ошибка, если он от другого проекта: там под теми же номерами другие кадры.
    private static func sheet(_ commands: [Handoff.Command], _ store: ProjectStore) throws -> String? {
        guard let code = commands.first(where: { $0.name == "build_montage" })?.input["sheet"] as? String else { return nil }
        guard let record = Sheet.find(code.lowercased().trimmingCharacters(in: .whitespaces)) else { return nil }
        guard record.project == store.currentID else {
            throw ChatError.message("Этот ответ для другого проекта. Откройте тот проект и вставьте ответ там.")
        }
        return record.code
    }

    // MARK: - Образец

    /// Запоминает ритм чужого ролика: когда в нём меняется кадр и как звучит песня. Само видео не остаётся.
    func learn(store: ProjectStore, _ load: @escaping () async throws -> URL) {
        guard !busy else { return warn("Образец не взят: Kadr ещё занят. Выберите его, когда закончится нынешняя работа.") }
        busy = true
        let current = session, id = store.currentID
        reading = ("Загружаю образец", 0)
        work = Task {
            UIApplication.shared.isIdleTimerDisabled = true
            defer {
                UIApplication.shared.isIdleTimerDisabled = false
                busy = false
                if session == current { reading = nil }
            }
            do {
                let url = try await load()
                defer { try? FileManager.default.removeItem(at: url) }
                let found = try await CutFinder.read(url) { @MainActor [weak self] share in
                    if self?.session == current { self?.reading = ("Смотрю образец", share) }
                }
                guard !found.cuts.isEmpty else { throw ChatError.message("В этом ролике кадр не меняется, ритм взять не из чего.") }
                // Звука в образце может не быть: тогда повторяется только длина кадров.
                let sound = (try? await SoundFile.read(url, from: 0, to: min(found.length, 60), rate: 22050, channels: 1))?.first ?? []
                let pulse = await Task.detached { CutGrid.listen(sound, rate: 22050).pulse }.value
                try Task.checkCancellation()
                let sample = Template(length: found.length, cuts: found.cuts, pulse: Data(pulse))
                store.edit(in: id) { $0.template = sample }
                guard session == current else { return }
                let usual = String(format: "%.1f", found.length / Double(sample.shots))
                entries.append(Entry(kind: .action, text: "Образец запомнен: кадров \(sample.shots) за \(timeLabel(ticks(found.length))), в среднем по \(usual) с. Следующий автомонтаж возьмёт этот ритм"))
            } catch is CancellationError {
                if session == current { entries.append(Entry(kind: .problem, text: "Образец не разобран: работу остановили. Выберите его ещё раз и не сворачивайте Kadr")) }
            } catch {
                if session == current { entries.append(Entry(kind: .problem, text: "Образец не подошёл: \(error.localizedDescription)")) }
            }
        }
    }

    func warn(_ text: String) { entries.append(Entry(kind: .problem, text: text)) }

    // MARK: - Через приложение Claude

    /// Запрос, который пользователь сам перенесёт в приложение Claude.
    func handOff(_ text: String, montage: Bool = false, store: ProjectStore, player: PlayerModel) -> String {
        let talk = entries.compactMap { entry -> String? in
            switch entry.kind {
            case .user: return "Пользователь: \(entry.text)"
            case .answer: return "Ты: \(entry.text)"
            default: return nil
            }
        }.suffix(6)
        let montage = montage || !store.project.sources.isEmpty
        asked = (text, Array(talk), montage)
        correction = nil
        unfinished = nil
        ready = nil
        paused = nil
        entries.append(Entry(kind: .user, text: text))
        let pictures = montage && !sheets.isEmpty
        entries.append(Entry(kind: .action, text: pictures
            ? "Запрос скопирован. Вставьте его в Claude и прикрепите через «+» последние фото, листов: \(sheets.count). Готовый ответ скопируйте и вставьте сюда"
            : "Запрос скопирован. Вставьте его в Claude, а готовый ответ скопируйте и вставьте сюда"))
        return Handoff.prompt(text, project: Self.snapshot(store, player), footage: montage ? footage(store, sheets: pictures) : nil, talk: Array(talk), sheets: pictures)
    }

    /// Ответ из приложения Claude. Команды применяются все сразу или не применяется ни одна.
    func paste(_ text: String, store: ProjectStore, player: PlayerModel) {
        guard !busy else { return }
        busy = true
        correction = nil
        ready = nil
        paused = nil
        unfinished = nil
        let current = session
        work = Task {
            defer { busy = false }
            do {
                let answer = try Handoff.read(text)
                let code = try Self.sheet(answer.commands, store)
                // Разбора может не быть: систему попросили освободить место или Kadr обновили. Без него монтаж собрался бы вслепую.
                if answer.commands.contains(where: { $0.name == "build_montage" }) { try await readAgain(store.project) }
                try await apply(answer.commands, code, store, player)
                sheets = []
                if answer.cut { entries.append(Entry(kind: .problem, text: "Конец ответа не скопировался: монтаж собран, остальное, например субтитры, не применено.")) }
                if !answer.note.isEmpty { entries.append(Entry(kind: .answer, text: answer.note)) }
            } catch is CancellationError {
                if session == current { unfinished = text }
                if !entries.isEmpty { entries.append(Entry(kind: .problem, text: "Остановлено, проект не изменён.")) }
            } catch {
                if let rejection = error as? Handoff.Rejection {
                    // Kadr могли закрыть, пока открыт Claude: тогда о просьбе говорит только прошлый ответ.
                    let montage = asked?.montage ?? (text.contains("build_montage") || !store.project.sources.isEmpty)
                    correction = Handoff.prompt(asked?.text ?? "то, что задумано в твоём прошлом ответе", project: Self.snapshot(store, player),
                                                footage: montage ? footage(store, sheets: false, seen: Sheet.saved(store.currentID)) : nil, talk: asked?.talk ?? [], failure: Handoff.correction(text, rejection))
                }
                entries.append(Entry(kind: .problem, text: error.localizedDescription))
            }
        }
    }

    private func readAgain(_ project: Project) async throws {
        // Разбор мог прерваться на середине: картинка есть, а речи ещё нет.
        let complete = project.footageClips.allSatisfy { clip in
            guard let ready = Library.ready(clip), ready.listened else { return false }
            return !ready.hasSound || ready.speech.values.contains(where: \.done)
        }
        let heard = project.music.allSatisfy { Library.read(Tune.self, $0.fileName)?.version == Tune.version }
        if complete, heard {
            // Места сравнивают для всех видео сразу: набор мог измениться, пока ответ был у Claude.
            let footage = Library.load(for: project, language: language).footage
            if Atlas.ready(footage) == nil { try await Task.detached { try Atlas.refresh(footage) }.value }
            return
        }
        let current = session
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            UIApplication.shared.isIdleTimerDisabled = false
            if session == current { reading = nil }
        }
        let report = try await FootageReader.prepare(project, language: language) { [weak self] text, share in
            if self?.session == current { self?.reading = (text, share) }
        }
        try Task.checkCancellation()
        entries.append(Entry(kind: .action, text: report.summary))
        entries += report.problems.map { Entry(kind: .problem, text: $0) }
    }

    /// Названия команд для сообщений пользователю.
    private static let titles = ["update_clip": "правка клипа", "split_clip": "разрез", "move_clip": "перестановка", "delete_items": "удаление",
                                 "set_keyframes": "анимация", "add_text": "надпись", "update_text": "правка надписи", "update_music": "музыка",
                                 "add_color_node": "новая нода", "set_color": "цвет", "set_project": "формат"]

    private func apply(_ commands: [Handoff.Command], _ code: String?, _ store: ProjectStore, _ player: PlayerModel) async throws {
        let start = store.project
        var draft = start
        var names: [String: String] = [:]
        var notes: [String] = []
        var focus: Range<Int64>?
        var troubles: [String] = []
        var library = self.library(store, code)
        library.code = ""   // код уже проверен; опечатка в нём не повод отправлять весь ответ обратно
        let builds = commands.contains { $0.name == "build_montage" }
        for (index, command) in commands.enumerated() {
            if command.name == "add_captions" {
                let lines: [TextItem]
                do {
                    lines = try await Self.captions(command.input, for: draft)
                } catch let error where !(error is CancellationError) {
                    // Собранный ролик важнее субтитров: их можно сделать отдельно.
                    if builds {
                        troubles.append("Субтитры не получились: \(error.localizedDescription)")
                        continue
                    }
                    throw ChatError.message("Субтитры не получились, проект не изменён: \(error.localizedDescription)")
                }
                draft.texts.removeAll(where: \.isSubtitle)
                draft.texts.append(contentsOf: lines)
                notes.append("Субтитры, строк: \(lines.count)")
                continue
            }
            do {
                let outcome = try EditorCommands.run(command.name, Handoff.resolve(command.input, names), on: &draft, library: library)
                notes.append(outcome.note)
                focus = outcome.focus
                if let name = command.saveAs, let created = (outcome.reply["new_clip"] ?? outcome.reply["text"]) as? [String: Any] {
                    names[name] = created["id"] as? String
                }
            } catch ChatError.unchanged {
                continue
            } catch let error where builds && command.name != "build_montage" {
                // Ролик собирается заново, поэтому от одной неудачной мелочи остальное не зависит. Возвращать весь ответ в Claude незачем.
                troubles.append("Не применилось, \(Self.titles[command.name] ?? command.name): \(error.localizedDescription)")
            } catch {
                throw Handoff.Rejection(reason: "Command \(index + 1) of \(commands.count), \(command.name): \(error.localizedDescription)")
            }
        }
        try Task.checkCancellation()
        guard store.project == start else {
            throw ChatError.message("Проект изменился, пока готовились правки. Вставьте ответ ещё раз.")
        }
        guard draft != start else { throw ChatError.message("Менять нечего: в проекте уже всё так.") }
        if builds { keepOriginal(start, store) }
        store.edit { $0 = draft }
        if builds { assembled = draft }
        entries += notes.map { Entry(kind: .action, text: $0) }
        entries += troubles.map { Entry(kind: .problem, text: $0) }
        reveal(focus, player)
    }

    // MARK: - Команды

    private func perform(_ block: [String: Any], _ mayLook: Bool, _ store: ProjectStore, _ player: PlayerModel,
                         _ original: inout Project?, _ built: inout Bool) async -> [String: Any] {
        let name = block["name"] as? String ?? ""
        let input = block["input"] as? [String: Any] ?? [:]
        var result: [String: Any] = ["type": "tool_result", "tool_use_id": block["id"] as? String ?? ""]
        do {
            switch name {
            case "get_project":
                result["content"] = Self.snapshot(store, player)
            case "view_frame":
                guard mayLook else { throw ChatError.message("The user has turned off frame viewing in the chat settings. Work without it and mention this if the picture matters.") }
                let args = Arguments(input)
                guard let time = try args.time("time") else { throw ChatError.message("time is required") }
                guard time < store.project.duration else {
                    throw ChatError.message("The video is \(EditorCommands.number(seconds(store.project.duration))) seconds long")
                }
                let picture = try await Self.frame(store.project, at: time)
                entries.append(Entry(kind: .action, text: "Посмотрел кадр \(timeLabel(time))"))
                result["content"] = [Self.picture(picture)]
            case "add_captions":
                let lines = try await Self.captions(input, for: store.project)
                save(store, &original)
                let own = store.project == assembled
                store.edit(checkpoint: false) { project in
                    project.texts.removeAll(where: \.isSubtitle)
                    project.texts.append(contentsOf: lines)
                }
                if own { assembled = store.project }
                entries.append(Entry(kind: .action, text: "Субтитры, строк: \(lines.count)"))
                result["content"] = Self.json(["ok": true, "project": EditorCommands.summary(store.project, playhead: player.time)])
            default:
                var project = store.project
                let outcome = try EditorCommands.run(name, input, on: &project, library: library(store))
                if project != store.project {
                    if name == "build_montage", !built {
                        keepOriginal(original ?? store.project, store)
                        built = true
                    }
                    save(store, &original)
                    let own = name == "build_montage" || store.project == assembled
                    store.edit(checkpoint: false) { $0 = project }
                    if own { assembled = project }
                }
                entries.append(Entry(kind: .action, text: outcome.note))
                reveal(outcome.focus, player)
                result["content"] = Self.json(outcome.reply)
            }
        } catch {
            result["is_error"] = true
            result["content"] = error.localizedDescription
        }
        return result
    }

    /// Автомонтаж заменяет весь ролик, а история отмены живёт только до закрытия проекта.
    /// Поэтому прежний вариант остаётся отдельным проектом, если в нём есть ручная работа.
    private func keepOriginal(_ old: Project, _ store: ProjectStore) {
        guard old != assembled, old != copied else { return }
        store.keepCopy(of: old, "до автомонтажа")
        copied = old
    }

    private static func captions(_ input: [String: Any], for project: Project) async throws -> [TextItem] {
        guard let language = try Arguments(input).string("language", oneOf: ["ru-RU", "en-US", "tr-TR"]) else {
            throw ChatError.message("language is required")
        }
        // После автомонтажа слова уже известны, распознавать заново не нужно.
        var lines = Montage.captions(project, Library.load(for: project, language: language))
        if lines == nil { lines = try await Captioner.captions(for: project, locale: Locale(identifier: language)) }
        try Task.checkCancellation()   // пока шло распознавание, могли открыть другой проект
        guard let lines, !lines.isEmpty else { throw ChatError.message("No speech was recognized") }
        return lines
    }

    /// Показывает место правки; чуть глубже начала, где надпись уже проявилась.
    private func reveal(_ focus: Range<Int64>?, _ player: PlayerModel) {
        guard let focus, !player.isPlaying, player.time <= focus.lowerBound || player.time >= focus.upperBound else { return }
        player.seek(focus.lowerBound + min(ticksPerSecond / 4, (focus.upperBound - focus.lowerBound) / 2))
    }

    private func save(_ store: ProjectStore, _ original: inout Project?) {
        guard original == nil else { return }
        original = store.project
        store.checkpoint()
    }

    /// Готовый кадр в обычном цвете, уменьшенный: для оценки картинки хватает, а стоит немного.
    private static func frame(_ project: Project, at time: Int64) async throws -> Data {
        var plain = project
        plain.setOutput(.sdr)
        let timeline = try await Timeline.build(plain)
        let generator = AVAssetImageGenerator(asset: timeline.composition)
        generator.videoComposition = timeline.videoComposition
        generator.maximumSize = CGSize(width: 768, height: 768)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let image = try await generator.image(at: cmTime(time)).image
        guard let data = UIImage(cgImage: image).jpegData(compressionQuality: 0.75) else {
            throw ChatError.message("The frame could not be rendered")
        }
        return data
    }

    private static func snapshot(_ store: ProjectStore, _ player: PlayerModel) -> String {
        json(EditorCommands.summary(store.project, playhead: player.time))
    }

    static func json(_ value: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}
