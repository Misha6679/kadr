import Foundation

/// Работа через приложение Claude: пользователь сам переносит туда запрос, а обратно — ответ со списком команд. Сети здесь нет.
enum Handoff {
    struct Command {
        let name: String
        let input: [String: Any]
        /// Имя, под которым следующие команды обращаются к новому клипу: его номер Claude заранее не знает.
        let saveAs: String?
    }

    struct Answer {
        let note: String
        let commands: [Command]
    }

    /// Ошибка в самих командах: исправить её может только Claude.
    struct Rejection: LocalizedError {
        let reason: String
        var errorDescription: String? { "Claude ошибся в командах, проект не изменён. \(reason)" }
    }

    /// Ссылка открывает приложение Claude, а без него — сайт в браузере.
    static let link = URL(string: "https://claude.ai/new")!
    private static let mark = "<project>"

    // MARK: - Запрос

    /// Каждый запрос самодостаточен: ссылка всегда открывает новый разговор.
    static func prompt(_ request: String, project: String, footage: String? = nil, talk: [String] = [], failure: String? = nil) -> String {
        var parts = [ChatTools.handoff, "Команды (input_schema — JSON Schema поля input):\n" + tools, "\(mark)\(project)</project>"]
        if let footage { parts.append(footage) }
        if !talk.isEmpty { parts.append("Что было раньше:\n" + talk.joined(separator: "\n")) }
        parts.append("Что сделать: " + request)
        if let failure { parts.append(failure) }
        return parts.joined(separator: "\n\n")
    }

    static func correction(_ answer: String, _ rejection: Rejection) -> String {
        "Ты уже ответил, но команды не подошли, и проект не изменился. Ошибка: \(rejection.reason)\nТвой прошлый ответ:\n\(answer)\n\nПришли весь список заново, исправленный."
    }

    private static let tools: String = {
        let usable = ChatTools.blindTools.filter { $0["name"] as? String != "get_project" }
        let data = (try? JSONSerialization.data(withJSONObject: usable, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }()

    // MARK: - Ответ

    static func read(_ text: String) throws -> Answer {
        // Частая ошибка: в буфере остался сам запрос, а в нём есть пример команд.
        if text.contains(mark) { throw ChatError.message("Это ваш запрос, а не ответ. Вставьте его в Claude, дождитесь ответа и скопируйте ответ.") }
        let found = lists(in: text)
        guard let list = found.first else {
            if text.contains("\"commands\"") { throw Rejection(reason: "The JSON with commands is broken or cut off.") }
            throw ChatError.message("В скопированном тексте нет команд. Скопируйте ответ Claude целиком. Если он задал вопрос, ответьте ему там же и скопируйте следующий ответ.")
        }
        guard found.count == 1 else { throw Rejection(reason: "There are \(found.count) command lists, exactly one is needed.") }
        guard let items = list.value["commands"] as? [[String: Any]], !items.isEmpty else {
            throw Rejection(reason: "commands must be a non-empty list of objects.")
        }
        let commands = try items.enumerated().map { index, item in
            guard let name = item["name"] as? String, let input = item["input"] as? [String: Any] else {
                throw Rejection(reason: "Command \(index + 1) needs name and input.")
            }
            return Command(name: name, input: input, saveAs: (item["save_as"] as? String).map(alias))
        }
        let around = String(text[..<list.range.lowerBound]) + "\n" + String(text[list.range.upperBound...])
        let lines = around.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }
        return Answer(note: lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines), commands: commands)
    }

    /// Подставляет настоящие номера вместо имён из save_as.
    static func resolve(_ input: [String: Any], _ names: [String: String]) throws -> [String: Any] {
        func real(_ id: String) throws -> String {
            guard id.hasPrefix("$") else { return id }
            guard let found = names[id] else { throw ChatError.message("\(id) was not created by an earlier command with save_as") }
            return found
        }
        var input = input
        if let id = input["id"] as? String { input["id"] = try real(id) }
        if let ids = input["ids"] as? [String] { input["ids"] = try ids.map(real) }
        return input
    }

    private static func alias(_ name: String) -> String { name.hasPrefix("$") ? name : "$" + name }

    /// Списки команд в тексте: в блоке кода или без него, если скопировали только сам список.
    private static func lists(in text: String) -> [(range: Range<String.Index>, value: [String: Any])] {
        var found: [(range: Range<String.Index>, value: [String: Any])] = []
        var from = text.startIndex
        while let open = text[from...].firstIndex(of: "{") {
            from = text.index(after: open)
            guard let end = closing(open, in: text),
                  let value = try? JSONSerialization.jsonObject(with: Data(text[open..<end].utf8)) as? [String: Any],
                  value["commands"] != nil else { continue }
            found.append((open..<end, value))
            from = end
        }
        return found
    }

    /// Место сразу за скобкой, которая закрывает объект. Скобки внутри строк не считаются.
    private static func closing(_ open: String.Index, in text: String) -> String.Index? {
        var depth = 0, quoted = false, escaped = false
        for index in text[open...].indices {
            let character = text[index]
            if escaped { escaped = false; continue }
            switch character {
            case "\\": escaped = quoted
            case "\"": quoted.toggle()
            case "{" where !quoted: depth += 1
            case "}" where !quoted:
                depth -= 1
                if depth == 0 { return text.index(after: index) }
            default: break
            }
        }
        return nil
    }
}
