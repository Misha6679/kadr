import Foundation

/// Кто отвечает в чате.
enum ChatService: String, CaseIterable, Identifiable {
    case claude, gemini

    var id: String { rawValue }
    var title: String { self == .claude ? "Claude" : "Gemini" }
    var company: String { self == .claude ? "Anthropic" : "Google" }
    var models: [AIModel] { AIModel.allCases.filter { $0.service == self } }
    /// Сколько запросов можно потратить на одну просьбу. Бесплатных запросов Gemini в день немного.
    var stepLimit: Int { self == .claude ? 30 : 10 }
    var keyPage: URL {
        URL(string: self == .claude ? "https://platform.claude.com/keys/api-keys" : "https://aistudio.google.com/apikey")!
    }

    /// У ключей Google вид менялся, поэтому проверяется только явная ошибка: ключ от другой службы.
    func accepts(_ key: String) -> Bool {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return self == .claude ? key.hasPrefix("sk-ant-") : key.count >= 8 && !key.hasPrefix("sk-") && !key.contains(" ")
    }
}

enum AIModel: String, CaseIterable, Identifiable {
    case opus = "claude-opus-5-6"
    case sonnet = "claude-sonnet-5-6"
    case haiku = "claude-haiku-5-5"
    case hydrogen = "gemini-4-hydrogen"
    case helium = "gemini-helium"
    case flashLite = "gemini-3.5-flash-lite"

    var id: String { rawValue }
    var service: ChatService {
        switch self {
        case .opus, .sonnet, .haiku: return .claude
        case .hydrogen, .helium, .flashLite: return .gemini
        }
    }
    var title: String {
        switch self {
        case .opus: return "Opus 5.6, самая сильная"
        case .sonnet: return "Sonnet 5.6, вдвое дешевле"
        case .haiku: return "Haiku 5.5, самая дешёвая"
        case .hydrogen: return "Gemini 4 Hydrogen"
        case .helium: return "Gemini Helium"
        case .flashLite: return "Gemini 3.5 Flash-Lite, проще и быстрее"
        }
    }
}

enum ChatError: LocalizedError {
    case message(String)
    /// Команда верна, но всё уже так, как она просит.
    case unchanged
    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        case .unchanged: return "Nothing to change"
        }
    }
}

/// Ответ модели. Блоки content — в виде Messages API: text, tool_use, thinking.
struct ChatReply {
    let content: [[String: Any]]
    let stopReason: String
    let cost: Double
}

typealias ChatTransport = (URLRequest) async throws -> (Data, URLResponse)

func chatLoad(_ request: URLRequest, _ service: ChatService, _ transport: ChatTransport) async throws -> (Data, HTTPURLResponse?) {
    do {
        let (data, response) = try await transport(request)
        return (data, response as? HTTPURLResponse)
    } catch let error as URLError where error.code == .cancelled {
        throw CancellationError()
    } catch let error as URLError {
        throw ChatError.message("Нет связи с \(service.title): \(error.localizedDescription)")
    }
}
