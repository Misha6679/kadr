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
        /// Конец ответа потерялся при копировании, а монтаж уцелел.
        var cut = false
    }

    /// Ошибка в самих командах: исправить её может только Claude.
    struct Rejection: LocalizedError {
        let reason: String
        var errorDescription: String? { "В ответе ошибка, которую Kadr не смог исправить сам. Проект не изменён. \(reason)" }
    }

    /// Ссылка открывает приложение Claude, а без него — сайт в браузере.
    static let link = URL(string: "https://claude.ai/new")!
    private static let mark = "<project>"

    // MARK: - Запрос

    /// Каждый запрос самодостаточен: ссылка всегда открывает новый разговор.
    static func prompt(_ request: String, project: String, footage: String? = nil, talk: [String] = [], failure: String? = nil, sheets: Bool = false) -> String {
        var parts = [sheets ? ChatTools.handoffWithSheets : ChatTools.handoff, "Команды (input_schema — JSON Schema поля input):\n" + tools, "\(mark)\(project)</project>"]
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

    /// Похож ли текст на ответ Claude или на наш же запрос. Такой текст — не просьба: отправить его в Claude значило бы ходить по кругу.
    static func isCarried(_ text: String) -> Bool {
        if text.contains(mark) { return true }
        let plain = straight(text)
        guard plain.contains("{") else { return false }
        return ["\"commands\"", "\"segments\""].contains { plain.contains($0) } || (plain.contains("\"name\"") && plain.contains("\"input\""))
    }

    static func read(_ text: String) throws -> Answer {
        // Частая ошибка: в буфере остался сам запрос, а в нём есть пример команд.
        if text.contains(mark) { throw ChatError.message("Это ваш запрос, а не ответ. Вставьте его в Claude, дождитесь ответа и скопируйте ответ.") }
        // Мелочи, которые портит копирование: фигурные кавычки, неразрывные пробелы, лишние запятые. Целый ответ не трогаем.
        let mended = mend(text)
        let steps: [(text: String, find: (String) -> [Found])] = [(text, lists), (mended, lists), (text, scattered), (mended, scattered)]
        var source = text
        var found: [Found] = []
        for step in steps where found.isEmpty {
            source = step.text
            found = step.find(step.text)
        }
        guard let last = found.last else {
            if isCarried(text) { throw Rejection(reason: "The JSON with commands is broken or cut off.") }
            throw ChatError.message("В скопированном тексте нет команд. Скопируйте ответ Claude целиком. Если он задал вопрос, ответьте ему там же и скопируйте следующий ответ.")
        }
        var items = last.items
        var first = found.count - 1
        if !found.allSatisfy({ NSArray(array: $0.items).isEqual(to: last.items) }) {
            // Скопировали вместе с прошлыми вариантами. Монтаж собирает ролик заново, поэтому из сказанного до него важны только цвет, музыка и формат,
            // и то если они относятся к этому варианту, а не к прошлому.
            guard let index = found.lastIndex(where: { rebuilds($0.items) }) else {
                throw Rejection(reason: "There are \(found.count) different command lists, exactly one is needed.")
            }
            first = (found[..<index].lastIndex { rebuilds($0.items) } ?? -1) + 1
            let lasting = ["set_color", "add_color_node", "update_music", "set_project"]
            items = found[first..<index].flatMap(\.items).filter { lasting.contains($0["name"] as? String ?? "") } + found[index...].flatMap(\.items)
        }
        guard !items.isEmpty else { throw Rejection(reason: "commands must be a non-empty list of objects.") }
        let commands = try items.enumerated().map { index, item in
            guard let name = item["name"] as? String else { throw Rejection(reason: "Command \(index + 1) needs name and input.") }
            // Поля команды иногда лежат прямо рядом с name.
            let input = item["input"] as? [String: Any] ?? item.filter { !["name", "save_as", "input"].contains($0.key) }
            return Command(name: name, input: input, saveAs: (item["save_as"] as? String).map(alias))
        }
        // Слова Claude вокруг списков, без прошлых вариантов.
        var around = ""
        var from = first > 0 ? found[first - 1].range.upperBound : source.startIndex
        for list in found[first...] {
            around += source[from..<list.range.lowerBound] + "\n"
            from = list.range.upperBound
        }
        around += source[from...]
        let cut = lists(in: source).isEmpty && (straight(source).contains("\"commands\"") || source[last.range.upperBound...].contains("{"))
        if cut, let brace = around.firstIndex(of: "{") { around = String(around[..<brace]) }
        let lines = around.components(separatedBy: "\n").filter { line in
            let line = line.trimmingCharacters(in: .whitespaces)
            return !line.hasPrefix("```") && !["[", "]", ",", "{", "}", "]}"].contains(line)
        }
        let note = lines.joined(separator: "\n").replacingOccurrences(of: "\n\\s*\n", with: "\n\n", options: .regularExpression)
        return Answer(note: note.trimmingCharacters(in: .whitespacesAndNewlines), commands: commands, cut: cut)
    }

    private static func rebuilds(_ items: [[String: Any]]) -> Bool { items.contains { $0["name"] as? String == "build_montage" } }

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

    private typealias Found = (range: Range<String.Index>, items: [[String: Any]])

    /// Списки команд в тексте: в блоке кода или без него, если скопировали только сам список.
    private static func lists(in text: String) -> [Found] {
        objects(in: text) { value in value["commands"].map { $0 as? [[String: Any]] ?? [] } }
    }

    /// Команды без общего списка: одна команда, несколько подряд или голый монтаж из segments.
    private static func scattered(in text: String) -> [Found] {
        let found = objects(in: text) { value in
            if value["segments"] is [Any] { return [["name": "build_montage", "input": value]] }
            return value["name"] is String && value["input"] is [String: Any] ? [value] : nil
        }
        guard let first = found.first, let last = found.last else { return [] }
        let items = found.flatMap(\.items)
        // Список был, но оборвался: половина обычных правок опасна, а целый монтаж годится и без хвоста.
        let torn = straight(text).contains("\"commands\"") || text[last.range.upperBound...].contains("{")
        if torn, !rebuilds(items) { return [] }
        return [(range: first.range.lowerBound..<last.range.upperBound, items: items)]
    }

    private static func objects(in text: String, _ pick: ([String: Any]) -> [[String: Any]]?) -> [Found] {
        var found: [Found] = []
        var from = text.startIndex
        while let open = text[from...].firstIndex(of: "{") {
            from = text.index(after: open)
            guard let end = closing(open, in: text),
                  let value = try? JSONSerialization.jsonObject(with: Data(text[open..<end].utf8)) as? [String: Any],
                  let items = pick(value) else { continue }
            found.append((range: open..<end, items: items))
            from = end
        }
        return found
    }

    private static func straight(_ text: String) -> String {
        var text = text
        for quote in ["\u{201C}", "\u{201D}", "\u{201E}", "\u{2033}"] { text = text.replacingOccurrences(of: quote, with: "\"") }
        return text
    }

    /// Правит JSON, который испортило копирование: кавычки, невидимые знаки, переносы внутри строк, запятая перед скобкой.
    private static func mend(_ text: String) -> String {
        guard let open = text.firstIndex(of: "{") else { return text }
        var result = String(text[..<open])
        let body = String(text[open...])
        let source = Array(body.contains("\"") ? body : straight(body))
        var quoted = false, escaped = false
        for (index, character) in source.enumerated() {
            if quoted {
                if escaped { escaped = false } else if character == "\\" { escaped = true } else if character == "\"" { quoted = false }
                if character.isNewline { result += "\\n" } else { result.append(character) }
                continue
            }
            switch character {
            case "\u{200B}", "\u{FEFF}": continue
            case "\u{00A0}", "\u{202F}", "\u{2028}": result.append(" ")
            case ",":
                if let next = source[(index + 1)...].first(where: { !$0.isWhitespace }), next == "]" || next == "}" { continue }
                result.append(character)
            default:
                quoted = character == "\""
                result.append(character)
            }
        }
        return result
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
