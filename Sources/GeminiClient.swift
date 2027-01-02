import Foundation

/// Прямые запросы к Gemini Interactions API. Google ничего не хранит (store: false), история каждый раз уходит целиком.
/// Внутри приложения ответ лежит в том же виде, что у Claude, а исходный шаг Google — рядом, в поле raw:
/// возвращать его нужно без изменений, в нём подпись размышлений.
struct GeminiClient {
    /// Подменяется в тестах, чтобы не ходить в сеть.
    var transport: ChatTransport = { try await URLSession.shared.data(for: $0) }
    var pause: (Double) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }

    func send(key: String, model: AIModel, system: String, tools: [[String: Any]],
              messages: [[String: Any]]) async throws -> ChatReply {
        let body: [String: Any] = [
            "model": model.rawValue,
            "store": false,
            "system_instruction": system,
            "tools": tools.map(Self.tool),
            "input": Self.steps(messages),
            "generation_config": ["thinking_level": "medium"]
        ]
        var request = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/interactions")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 600   // ответ приходит целиком, до этого соединение молчит
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])

        for attempt in 0... {
            let (data, response) = try await chatLoad(request, .gemini, transport)
            let status = response?.statusCode ?? 0
            if status == 200 { return try Self.reply(data) }
            let failure = Failure(status: status, data: data, retryAfter: response?.value(forHTTPHeaderField: "retry-after"))
            guard attempt < 3, let wait = failure.wait(attempt) else { throw ChatError.message(failure.explanation) }
            try await pause(wait)
        }
        throw CancellationError()   // недостижимо: цикл выходит сам
    }

    // MARK: - Перевод истории и команд

    static func steps(_ messages: [[String: Any]]) -> [[String: Any]] {
        var names: [String: String] = [:]
        var steps: [[String: Any]] = []
        for message in messages {
            let blocks = message["content"] as? [[String: Any]] ?? []
            if message["role"] as? String == "assistant" {
                for block in blocks {
                    if let raw = block["raw"] as? [String: Any] { steps.append(raw) }
                    if let id = block["id"] as? String { names[id] = block["name"] as? String }
                }
                continue
            }
            let said = blocks.filter { $0["type"] as? String == "text" || $0["type"] as? String == "image" }.compactMap { block -> [String: Any]? in
                block["type"] as? String == "image" ? image(block) : block
            }
            if !said.isEmpty { steps.append(["type": "user_input", "content": said]) }
            for block in blocks where block["type"] as? String == "tool_result" {
                let id = block["tool_use_id"] as? String ?? ""
                var step: [String: Any] = ["type": "function_result", "call_id": id, "name": names[id] ?? "",
                                           "result": result(block["content"])]
                if block["is_error"] as? Bool == true { step["is_error"] = true }
                steps.append(step)
            }
        }
        return steps
    }

    private static func result(_ content: Any?) -> [[String: Any]] {
        guard let blocks = content as? [[String: Any]] else { return [["type": "text", "text": content as? String ?? ""]] }
        return blocks.compactMap(image)
    }

    private static func image(_ block: [String: Any]) -> [String: Any]? {
        guard let source = block["source"] as? [String: Any], let data = source["data"], let type = source["media_type"] else { return nil }
        return ["type": "image", "mime_type": type, "data": data]
    }

    static func tool(_ tool: [String: Any]) -> [String: Any] {
        var result: [String: Any] = ["type": "function"]
        result["name"] = tool["name"]
        result["description"] = tool["description"]
        let schema = tool["input_schema"] as? [String: Any] ?? [:]
        if (schema["properties"] as? [String: Any])?.isEmpty == false { result["parameters"] = simple(schema) }
        return result
    }

    /// Google понимает не всю JSON Schema. Лишнее убирается: значения всё равно проверяет EditorCommands.
    private static func simple(_ schema: [String: Any]) -> [String: Any] {
        var result = schema
        result["additionalProperties"] = nil
        if (schema["required"] as? [String])?.isEmpty == true { result["required"] = nil }
        if let numbers = schema["enum"] as? [Int] {
            result["enum"] = nil
            result["description"] = "\(schema["description"] as? String ?? ""), one of: \(numbers.map(String.init).joined(separator: ", "))"
        }
        if let fields = schema["properties"] as? [String: [String: Any]] { result["properties"] = fields.mapValues(simple) }
        if let items = schema["items"] as? [String: Any] { result["items"] = simple(items) }
        return result
    }

    // MARK: - Ответ

    private static func reply(_ data: Data) throws -> ChatReply {
        guard let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let steps = answer["steps"] as? [[String: Any]] else { throw ChatError.message("Gemini прислал непонятный ответ.") }
        let content: [[String: Any]] = steps.map { step in
            switch step["type"] as? String {
            case "function_call":
                return ["type": "tool_use", "id": step["id"] as? String ?? "", "name": step["name"] as? String ?? "",
                        "input": step["arguments"] as? [String: Any] ?? [:], "raw": step]
            case "model_output":
                let parts = step["content"] as? [[String: Any]] ?? []
                return ["type": "text", "text": parts.compactMap { $0["text"] as? String }.joined(), "raw": step]
            default:
                return ["type": "thinking", "raw": step]
            }
        }
        let calls = content.contains { $0["type"] as? String == "tool_use" }
        let spoke = content.contains { ($0["text"] as? String)?.isEmpty == false }
        switch answer["status"] as? String {
        case "incomplete":
            return ChatReply(content: content, stopReason: "max_tokens", cost: 0)
        case "requires_action" where calls, "completed" where calls:
            return ChatReply(content: content, stopReason: "tool_use", cost: 0)
        case "completed" where spoke:
            return ChatReply(content: content, stopReason: "end_turn", cost: 0)
        case "completed":
            throw ChatError.message("Gemini прислал пустой ответ. Нажмите «Продолжить».")
        case let status:
            let detail = (answer["error"] as? [String: Any])?["message"] as? String ?? status ?? "без статуса"
            throw ChatError.message("Gemini не закончил ответ (\(detail)).")
        }
    }

    // MARK: - Ошибки

    /// Ошибка приходит в двух видах: объект со строковым кодом или список с числовым кодом и подробностями.
    /// Поэтому признаки ищутся по всему тексту ответа.
    private struct Failure {
        let status: Int
        let message: String?
        private let body: String
        private let retryAfter: Double?

        init(status: Int, data: Data, retryAfter: String?) {
            self.status = status
            self.retryAfter = retryAfter.flatMap(Double.init)
            body = String(decoding: data, as: UTF8.self).lowercased()
            let parsed = try? JSONSerialization.jsonObject(with: data)
            let root = (parsed as? [[String: Any]])?.first ?? parsed as? [String: Any]
            message = (root?["error"] as? [String: Any])?["message"] as? String
        }

        private func says(_ signs: String...) -> Bool { signs.contains(where: body.contains) }
        private var dayIsOver: Bool { status == 429 && says("quota_exceeded", "perday", "per day") }

        /// Сколько подождать перед повтором, nil — повтор не поможет.
        func wait(_ attempt: Int) -> Double? {
            if [500, 502, 503, 504].contains(status) { return 2 * pow(2, Double(attempt)) }
            guard status == 429, !dayIsOver else { return nil }
            // Бесплатный лимит — несколько запросов в минуту, короткие паузы его не переждут.
            let asked = retryAfter ?? askedInBody ?? 20
            return asked <= 60 ? max(asked, 1) : nil
        }

        private var askedInBody: Double? {
            guard let found = body.range(of: #"(retrydelay"\s*:\s*"|retry in )[0-9.]+"#, options: .regularExpression) else { return nil }
            return Double(body[found].drop { !$0.isNumber })
        }

        var explanation: String {
            let detail = message.map { " (\($0))" } ?? ""
            if dayIsOver {
                return "Бесплатные запросы к этой модели на сегодня закончились. Выберите другую модель в настройках чата или подождите до \(Self.reset)."
            }
            if status == 401 || says("api_key_invalid", "api key not valid") {
                return "Ключ не подошёл. Новый ключ начинает работать примерно через минуту: подождите и нажмите «Продолжить». Если не поможет, удалите ключ в настройках чата и вставьте заново."
            }
            if says("verification_required") {
                return "Google просит подтвердить аккаунт. Откройте aistudio.google.com и пройдите проверку."
            }
            if says("\"safety\"", "\"recitation\"", "\"prohibited_content\"", "\"spii\"", "\"blocklist\"", "\"content_blocked\"") {
                return "Google не стал отвечать на этот запрос. Переформулируйте его или начните новый чат."
            }
            switch status {
            case 402: return "На платном счёте Google закончились деньги." + detail
            case 403: return "У ключа нет доступа к Gemini." + detail
            case 404: return "Эта модель недоступна для вашего ключа. Выберите другую в настройках чата." + detail
            case 413: return "Разговор стал слишком длинным. Начните новый чат."
            case 429: return "Слишком много запросов подряд. Подождите минуту и нажмите «Продолжить»." + detail
            case 500...: return "Серверы Google сейчас перегружены. Повторите чуть позже."
            default: return "Google отклонил запрос, код \(status)" + detail
            }
        }

        /// Дневной лимит обновляется в полночь по Калифорнии.
        private static var reset: String {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "America/Los_Angeles") ?? .current
            guard let midnight = calendar.nextDate(after: Date(), matching: DateComponents(hour: 0, minute: 0), matchingPolicy: .nextTime) else {
                return "завтра"
            }
            return midnight.formatted(date: .omitted, time: .shortened)
        }
    }
}
