import Foundation

private extension AIModel {
    /// Доллары за миллион токенов: вход, чтение кэша, выход. Запись в кэш стоит 1,25 от входа.
    var price: (input: Double, cached: Double, output: Double) {
        switch self {
        case .opus: return (4, 0.2, 20)
        case .sonnet: return (2, 0.1, 10)
        case .haiku: return (0.1, 0.01, 0.5)
        case .hydrogen, .helium, .flashLite: return (0, 0, 0)
        }
    }
    /// Если защитный фильтр остановил ответ, API сам повторит запрос на другой модели. У Haiku такого режима нет.
    var hasFallback: Bool { self != .haiku }
}

/// Прямые запросы к Messages API. Официального SDK для Swift нет.
struct ClaudeClient {
    /// Подменяется в тестах, чтобы не ходить в сеть.
    var transport: ChatTransport = { try await URLSession.shared.data(for: $0) }
    var pause: (Double) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }

    func send(key: String, model: AIModel, system: String, tools: [[String: Any]],
              messages: [[String: Any]]) async throws -> ChatReply {
        var body: [String: Any] = [
            "model": model.rawValue,
            "max_tokens": 16000,
            "system": system,
            "tools": tools,
            "messages": messages,
            "output_config": ["effort": "medium"],
            // Инструкция, команды и прошлые сообщения повторяются в каждом запросе: из кэша они в разы дешевле.
            "cache_control": ["type": "ephemeral"]
        ]
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 600   // ответ приходит целиком, до этого соединение молчит
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if model.hasFallback {
            body["fallbacks"] = "default"
            request.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
        }
        // Постоянный порядок ключей: иначе кэш не узнает начало запроса.
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])

        for attempt in 0... {
            let (data, response) = try await chatLoad(request, .claude, transport)
            let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            let status = response?.statusCode ?? 0
            if status == 200 {
                guard let content = answer["content"] as? [[String: Any]], let stop = answer["stop_reason"] as? String else {
                    throw ChatError.message("Claude прислал непонятный ответ.")
                }
                return ChatReply(content: content, stopReason: stop, cost: cost(answer["usage"] as? [String: Any] ?? [:], model))
            }
            let error = answer["error"] as? [String: Any] ?? [:]
            let code = (error["details"] as? [String: Any])?["error_code"] as? String
            let temporary = [429, 500, 502, 503, 504, 529].contains(status) && code != "enforced_spend_limit_reached"
            guard temporary, attempt < 2 else { throw ChatError.message(explain(status, code, error["message"] as? String)) }
            let asked = response?.value(forHTTPHeaderField: "retry-after").flatMap(Double.init)
            try await pause(min(asked ?? pow(2, Double(attempt)), 30))
        }
        throw CancellationError()   // недостижимо: цикл выходит сам
    }

    private func cost(_ usage: [String: Any], _ model: AIModel) -> Double {
        func tokens(_ name: String) -> Double { (usage[name] as? NSNumber)?.doubleValue ?? 0 }
        let price = model.price
        let input: Double = tokens("input_tokens") * price.input
        let written: Double = tokens("cache_creation_input_tokens") * price.input * 1.25
        let read: Double = tokens("cache_read_input_tokens") * price.cached
        let output: Double = tokens("output_tokens") * price.output
        return (input + written + read + output) / 1_000_000
    }

    private func explain(_ status: Int, _ code: String?, _ message: String?) -> String {
        let detail = message.map { " (\($0))" } ?? ""
        switch status {
        case 401: return "Ключ не подошёл. Проверьте его в настройках чата."
        case 402: return "На счёте API нет денег или проблема с оплатой. Проверьте раздел Billing в Claude Console."
        case 403: return "У ключа нет доступа." + detail
        case 404: return "Эта модель недоступна для вашего ключа. Выберите другую в настройках чата."
        case 413: return "Разговор стал слишком длинным. Начните новый чат."
        case 429 where code == "enforced_spend_limit_reached": return "Достигнут месячный лимит расходов API."
        case 429: return "Слишком много запросов. Подождите минуту и повторите."
        case 500...: return "Серверы Claude сейчас перегружены. Повторите чуть позже."
        default: return "Claude отклонил запрос" + detail
        }
    }
}
