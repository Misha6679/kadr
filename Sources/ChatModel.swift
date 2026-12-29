import AVFoundation
import SwiftUI
import UIKit

/// Разговор с Claude: отправляет сообщения, выполняет команды, хранит историю в памяти до закрытия приложения.
@MainActor
final class ChatModel: ObservableObject {
    struct Entry: Identifiable, Equatable {
        enum Kind { case user, claude, action, problem }
        let id = UUID()
        let kind: Kind
        let text: String
    }

    @Published private(set) var entries: [Entry] = []
    @Published private(set) var busy = false
    /// Можно ли продолжить прерванный ответ без нового сообщения.
    @Published private(set) var canRetry = false
    @Published private(set) var spent = 0.0
    @Published private(set) var hasKey = Keychain.key != nil

    var client = ClaudeClient()
    /// История для API. Только дополняется: изменённую историю Claude отклоняет.
    private(set) var messages: [[String: Any]] = []
    private var work: Task<Void, Never>?
    private static let stepLimit = 30

    // MARK: - Ключ

    func saveKey(_ key: String) throws {
        try Keychain.save(key.trimmingCharacters(in: .whitespacesAndNewlines))
        hasKey = true
    }

    func deleteKey() {
        Keychain.delete()
        hasKey = false
        reset()
    }

    func reset() {
        work?.cancel()
        entries = []
        messages = []
        spent = 0
        canRetry = false
    }

    // MARK: - Разговор

    func send(_ text: String, model: ClaudeModel, mayLook: Bool, store: ProjectStore, player: PlayerModel) {
        guard !busy else { return }
        entries.append(Entry(kind: .user, text: text))
        let snapshot = Self.json(EditorCommands.summary(store.project, playhead: player.time))
        let content = [["type": "text", "text": "<project>\(snapshot)</project>"], ["type": "text", "text": text]]
        messages.append(["role": "user", "content": content])
        run(model: model, mayLook: mayLook, store: store, player: player)
    }

    func retry(model: ClaudeModel, mayLook: Bool, store: ProjectStore, player: PlayerModel) {
        guard !busy, canRetry else { return }
        run(model: model, mayLook: mayLook, store: store, player: player)
    }

    func stop() { work?.cancel() }

    private func run(model: ClaudeModel, mayLook: Bool, store: ProjectStore, player: PlayerModel) {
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

    private func answer(_ model: ClaudeModel, _ mayLook: Bool, _ store: ProjectStore, _ player: PlayerModel) async throws {
        guard let key = Keychain.key else { throw ClaudeError.message("Нет ключа API.") }
        // Все правки ответа — одна запись в истории отмены.
        var saved = false
        for _ in 0..<Self.stepLimit {
            let reply = try await client.send(key: key, model: model, system: ClaudeTools.system, tools: ClaudeTools.all, messages: messages)
            try Task.checkCancellation()
            spent += reply.cost
            switch reply.stopReason {
            case "tool_use":
                show(reply.content)
                var results: [[String: Any]] = []
                for block in reply.content where block["type"] as? String == "tool_use" {
                    results.append(await perform(block, mayLook, store, player, &saved))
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
                throw ClaudeError.message("Claude отказался отвечать на этот запрос. Переформулируйте его или начните новый чат.")
            case "max_tokens":
                throw ClaudeError.message("Ответ получился слишком длинным. Попросите сделать меньше за один раз.")
            default:
                throw ClaudeError.message("Claude остановился: \(reply.stopReason).")
            }
        }
        throw ClaudeError.message("Claude сделал \(Self.stepLimit) шагов и не закончил. Нажмите «Продолжить», если всё идёт как надо.")
    }

    private func show(_ content: [[String: Any]]) {
        let text = content.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
            .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { entries.append(Entry(kind: .claude, text: text)) }
    }

    // MARK: - Команды

    private func perform(_ block: [String: Any], _ mayLook: Bool, _ store: ProjectStore, _ player: PlayerModel,
                         _ saved: inout Bool) async -> [String: Any] {
        let name = block["name"] as? String ?? ""
        let input = block["input"] as? [String: Any] ?? [:]
        var result: [String: Any] = ["type": "tool_result", "tool_use_id": block["id"] as? String ?? ""]
        do {
            switch name {
            case "get_project":
                result["content"] = Self.json(EditorCommands.summary(store.project, playhead: player.time))
            case "view_frame":
                guard mayLook else { throw ClaudeError.message("The user has turned off frame viewing in the chat settings. Work without it and mention this if the picture matters.") }
                let args = Arguments(input)
                guard let time = try args.time("time") else { throw ClaudeError.message("time is required") }
                guard time < store.project.duration else {
                    throw ClaudeError.message("The video is \(EditorCommands.number(seconds(store.project.duration))) seconds long")
                }
                let picture = try await Self.frame(store.project, at: time)
                entries.append(Entry(kind: .action, text: "Посмотрел кадр \(timeLabel(time))"))
                let source = ["type": "base64", "media_type": "image/jpeg", "data": picture.base64EncodedString()]
                let image: [String: Any] = ["type": "image", "source": source]
                result["content"] = [image]
            case "add_captions":
                guard let language = try Arguments(input).string("language", oneOf: ["ru-RU", "en-US", "tr-TR"]) else {
                    throw ClaudeError.message("language is required")
                }
                let lines = try await Captioner.captions(for: store.project, locale: Locale(identifier: language))
                try Task.checkCancellation()   // пока шло распознавание, могли открыть другой проект
                if lines.isEmpty { throw ClaudeError.message("No speech was recognized") }
                save(store, &saved)
                store.edit(checkpoint: false) { project in
                    project.texts.removeAll(where: \.isSubtitle)
                    project.texts.append(contentsOf: lines)
                }
                entries.append(Entry(kind: .action, text: "Субтитры, строк: \(lines.count)"))
                result["content"] = Self.json(["ok": true, "project": EditorCommands.summary(store.project, playhead: player.time)])
            default:
                var project = store.project
                let outcome = try EditorCommands.run(name, input, on: &project)
                if project != store.project {
                    save(store, &saved)
                    store.edit(checkpoint: false) { $0 = project }
                }
                entries.append(Entry(kind: .action, text: outcome.note))
                if let focus = outcome.focus, !player.isPlaying,
                   player.time <= focus.lowerBound || player.time >= focus.upperBound {
                    // Показываем место правки; чуть глубже начала, где надпись уже проявилась.
                    player.seek(focus.lowerBound + min(ticksPerSecond / 4, (focus.upperBound - focus.lowerBound) / 2))
                }
                result["content"] = Self.json(outcome.reply)
            }
        } catch {
            result["is_error"] = true
            result["content"] = error.localizedDescription
        }
        return result
    }

    private func save(_ store: ProjectStore, _ saved: inout Bool) {
        if !saved { store.checkpoint() }
        saved = true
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
            throw ClaudeError.message("The frame could not be rendered")
        }
        return data
    }

    static func json(_ value: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}
