#if DEBUG
import Foundation

/// Ответы для проверки экрана чата без сети и ключа. В версию для телефона не попадает.
extension ClaudeClient {
    static var fake: ClaudeClient {
        var client = ClaudeClient()
        client.transport = { request in
            try await Task.sleep(nanoseconds: 800_000_000)
            let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any] ?? [:]
            let messages = body["messages"] as? [[String: Any]] ?? []
            let last = messages.last?["content"] as? [[String: Any]] ?? []
            var reply: [String: Any] = ["usage": ["input_tokens": 3000, "output_tokens": 200]]
            if last.first?["type"] as? String == "tool_result" {
                reply["stop_reason"] = "end_turn"
                reply["content"] = [["type": "text", "text": "Готово: первый клип стал теплее, внизу появилась надпись. Проверьте, не мешает ли она лицу."]]
            } else {
                let snapshot = (last.first?["text"] as? String ?? "").dropFirst("<project>".count).dropLast("</project>".count)
                let project = try JSONSerialization.jsonObject(with: Data(snapshot.utf8)) as? [String: Any] ?? [:]
                let clip = (project["clips"] as? [[String: Any]])?.first?["id"] as? String ?? ""
                let color: [String: Any] = ["type": "tool_use", "id": "toolu_1", "name": "set_color", "input": ["id": clip, "temperature": 0.5] as [String: Any]]
                let title: [String: Any] = ["type": "tool_use", "id": "toolu_2", "name": "add_text",
                                            "input": ["text": "Лето", "start": 0, "duration": 2, "y": 0.75] as [String: Any]]
                reply["stop_reason"] = "tool_use"
                reply["content"] = [color, title]
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (try JSONSerialization.data(withJSONObject: reply), response)
        }
        return client
    }
}
#endif
