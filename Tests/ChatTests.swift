import XCTest
@testable import Kadr

@MainActor
final class ChatTests: XCTestCase {
    override func tearDown() async throws { Keychain.delete() }

    private func sample() -> Project {
        var project = Project()
        project.clips = [Clip(fileName: "a", sourceDuration: 6000, inPoint: 0, outPoint: 3000),
                         Clip(fileName: "b", sourceDuration: 3000, inPoint: 600, outPoint: 1800)]
        project.overlays = [Overlay(clip: Clip(fileName: "c", sourceDuration: 1200, inPoint: 0, outPoint: 600), start: 1200)]
        project.texts = [TextItem(text: "Привет", start: 0, duration: 600)]
        project.music = [MusicItem(fileName: "m", title: "Песня", sourceDuration: 9000, start: 0, outPoint: 4200)]
        return project
    }

    private func ids(_ project: Project) -> (clips: [String], overlay: String, text: String, music: String) {
        (project.clips.map { "c" + EditorCommands.tag($0.id) }, "o" + EditorCommands.tag(project.overlays[0].id),
         "t" + EditorCommands.tag(project.texts[0].id), "m" + EditorCommands.tag(project.music[0].id))
    }

    // MARK: - Команды

    func testClipCommands() throws {
        var project = sample()
        let id = ids(project)
        func run(_ name: String, _ input: [String: Any]) throws { _ = try EditorCommands.run(name, input, on: &project) }

        try run("update_clip", ["id": id.clips[0], "source_in": 1, "source_out": 4.5, "speed": 2, "volume": 0.5, "frame": "blur"])
        XCTAssertEqual([project.clips[0].inPoint, project.clips[0].outPoint, project.clips[0].duration], [600, 2700, 1050])
        XCTAssertTrue(project.clips[0].blurredBackground && !project.clips[0].fill)
        try run("update_clip", ["id": id.clips[1], "transition": "wipe", "transition_duration": 0.5])
        XCTAssertEqual(project.clips[1].transition, Transition(kind: .wipe, duration: 300))
        try run("update_clip", ["id": id.clips[1], "transition": "none"])
        XCTAssertNil(project.clips[1].transition)
        try run("update_clip", ["id": id.overlay, "start": 0.5, "fade_in": 1, "scale": 0.4, "x": 0.2])
        XCTAssertEqual([project.overlays[0].start, project.overlays[0].fadeIn], [300, 600])
        XCTAssertEqual(project.overlays[0].clip.placement, Placement(scale: 0.4, x: 0.2))

        let ramp = [["source_time": 4, "speed": 4], ["source_time": 1, "speed": 0.5]]
        try run("update_clip", ["id": id.clips[0], "speed_ramp": ramp])
        XCTAssertEqual(project.clips[0].ramp, [SpeedPoint(time: 600, speed: 0.5), SpeedPoint(time: 2400, speed: 4)])
        let described = EditorCommands.summary(project, playhead: 0)["clips"] as? [[String: Any]]
        XCTAssertEqual((described?[0]["speed_ramp"] as? [Any])?.count, 2)
        try run("update_clip", ["id": id.clips[0], "speed": 2])
        XCTAssertFalse(project.clips[0].hasRamp, "ровная скорость убирает кривую")

        try run("split_clip", ["id": id.clips[0], "time": 1])
        XCTAssertEqual(project.clips.count, 3)
        XCTAssertEqual(project.clips[0].duration, 600)
        try run("move_clip", ["id": id.clips[1], "position": 1])
        XCTAssertEqual("c" + EditorCommands.tag(project.clips[0].id), id.clips[1])
        try run("delete_items", ["ids": [id.clips[1], id.text, id.music, id.overlay]])
        XCTAssertEqual([project.clips.count, project.texts.count, project.music.count, project.overlays.count], [2, 0, 0, 0])
        try run("set_project", ["aspect": "16:9", "frame_rate": 60, "output": "hlg"])
        XCTAssertEqual([project.aspect.rawValue, "\(project.frameRate)", project.output.rawValue], ["16:9", "60", "hlg"])
    }

    func testTextMusicColorAndKeyframes() throws {
        var project = sample()
        let id = ids(project)
        func run(_ name: String, _ input: [String: Any]) throws -> [String: Any] { try EditorCommands.run(name, input, on: &project).reply }

        _ = try run("add_text", ["text": "Лето", "start": 6.5, "duration": 10, "y": 0.8, "color": "yellow", "boxed": true])
        let added = project.texts[1]
        XCTAssertEqual([added.start, added.end], [3900, project.duration], "надпись не выходит за конец видео")
        XCTAssertTrue(added.boxed && added.color == .yellow)
        _ = try run("update_text", ["id": id.text, "text": "Пока", "size": 0.1])
        XCTAssertEqual([project.texts[0].text, "\(project.texts[0].size)"], ["Пока", "0.1"])
        _ = try run("update_music", ["id": id.music, "volume": 0.2, "source_in": 2, "fade_out": 3])
        XCTAssertEqual([project.music[0].inPoint, project.music[0].fadeOut], [1200, 1800])

        let node = try run("add_color_node", ["id": id.clips[0], "join": "parallel"])["node"] as? Int
        XCTAssertEqual(node, 2)
        _ = try run("set_color", ["id": id.clips[0], "node": 2, "exposure": 0.5, "gain": ["y": 0.1, "level": 0.2],
                                  "curve": [["x": 0, "y": 0], ["x": 0.5, "y": 0.6], ["x": 1, "y": 1]]])
        XCTAssertEqual(project.clips[0].nodes[1].exposure, 0.5)
        XCTAssertEqual(project.clips[0].nodes[1].wheels.gain, Wheel(x: 0, y: 0.1, master: 0.2))
        XCTAssertEqual(project.clips[0].nodes[1].curves.master.points.count, 3)

        _ = try run("set_keyframes", ["id": id.clips[1], "keyframes": [["time": 5, "scale": 1], ["time": 7, "scale": 1.5]]])
        XCTAssertEqual(project.clips[1].keyframes.map(\.time), [600, 1800], "время таймлайна переведено во время исходника")
        let text = ChatModel.json(EditorCommands.summary(project, playhead: 90))
        XCTAssertTrue(text.contains("\"playhead\":0.15,"), "числа короткие: \(text)")
        XCTAssertTrue(text.contains("\"time\":7"), text)
        _ = try run("set_keyframes", ["id": id.clips[1], "keyframes": [[String: Any]]()])
        XCTAssertTrue(project.clips[1].keyframes.isEmpty)
    }

    /// Неверная команда объясняет ошибку и ничего не меняет.
    func testBadCommandsChangeNothing() {
        let start = sample()
        let id = ids(start)
        let bad: [(String, [String: Any])] = [
            ("update_clip", ["id": "c000000", "speed": 2]), ("update_clip", ["id": id.clips[0]]),
            ("update_clip", ["id": id.clips[0], "speed": 20]), ("update_clip", ["id": id.clips[0], "speed": "2"]),
            ("update_clip", ["id": id.clips[0], "speed": 2, "colour": "red"]), ("update_clip", ["id": id.clips[0], "volume": true]),
            ("update_clip", ["id": id.clips[0], "speed": 2, "source_in": 4, "source_out": 4]),
            ("update_clip", ["id": id.clips[0], "transition": "wipe"]), ("update_clip", ["id": id.clips[1], "speed": 2, "start": 1]),
            ("update_clip", ["id": id.text, "speed": 2]), ("split_clip", ["id": id.clips[0], "time": 9]),
            ("split_clip", ["id": id.overlay, "time": 0.5]), ("move_clip", ["id": id.overlay, "position": 1]),
            ("delete_items", ["ids": [id.clips[0], "t000000"]]), ("add_text", ["text": "a"]),
            ("set_color", ["id": id.clips[0], "node": 5, "exposure": 1]), ("set_color", ["id": id.clips[0], "curve": [["x": 0.5, "y": 0.5]]]),
            ("set_project", ["frame_rate": 25]), ("set_project", [:]), ("export", [:])
        ]
        for (name, input) in bad {
            var project = start
            XCTAssertThrowsError(try EditorCommands.run(name, input, on: &project), "\(name) \(input)")
            XCTAssertEqual(project, start, "\(name) \(input)")
        }
    }

    /// Каждое поле из описания инструмента редактор действительно понимает.
    func testToolDefinitionsMatchCommands() throws {
        XCTAssertTrue(JSONSerialization.isValidJSONObject(ClaudeTools.all))
        let project = sample()
        let id = ids(project)
        for tool in ClaudeTools.all {
            let name = try XCTUnwrap(tool["name"] as? String)
            if ["get_project", "view_frame", "add_captions"].contains(name) { continue }
            let schema = try XCTUnwrap(tool["input_schema"] as? [String: Any])
            let fields = try XCTUnwrap(schema["properties"] as? [String: Any])
            var input: [String: Any] = [:]
            for key in fields.keys { input[key] = NSNull() }
            if fields["id"] != nil {
                input["id"] = ["update_text": id.text, "update_music": id.music][name] ?? id.clips[0]
            }
            var copy = project
            do {
                _ = try EditorCommands.run(name, input, on: &copy)
            } catch {
                let text = error.localizedDescription
                XCTAssertFalse(text.contains("Unknown"), "\(name): \(text)")
            }
        }
    }

    // MARK: - Ключ и сеть

    func testKeychain() throws {
        Keychain.delete()
        XCTAssertNil(Keychain.key)
        try Keychain.save("sk-ant-one")
        try Keychain.save("sk-ant-two")
        XCTAssertEqual(Keychain.key, "sk-ant-two")
        Keychain.delete()
        XCTAssertNil(Keychain.key)
    }

    func testRequestAndErrors() async throws {
        var answers: [(Int, [String: Any])] = []
        var requests: [URLRequest] = []
        var pauses: [Double] = []
        var client = ClaudeClient()
        client.pause = { pauses.append($0) }
        client.transport = { request in
            requests.append(request)
            let (status, body) = answers.removeFirst()
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: status == 429 ? ["retry-after": "3"] : nil)!
            return (try JSONSerialization.data(withJSONObject: body), response)
        }
        func send(_ model: ClaudeModel = .opus) async throws -> ClaudeClient.Reply {
            try await client.send(key: "sk-ant-x", model: model, system: "s", tools: [], messages: [["role": "user", "content": "hi"]])
        }
        let good: [String: Any] = ["stop_reason": "end_turn", "content": [["type": "text", "text": "ok"]],
                                   "usage": ["input_tokens": 1000, "cache_read_input_tokens": 10_000, "output_tokens": 500]]
        let busy: [String: Any] = ["type": "error", "error": ["type": "overloaded_error", "message": "busy"]]

        answers = [(429, busy), (529, busy), (200, good)]
        let reply = try await send()
        XCTAssertEqual(reply.stopReason, "end_turn")
        XCTAssertEqual(reply.cost, 0.016, accuracy: 0.0001, "4 + 2 + 10 тысячных доллара")
        XCTAssertEqual(pauses, [3, 2], "сначала сколько попросил сервер, потом по нарастающей")
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "x-api-key"), "sk-ant-x")
        XCTAssertEqual(requests[0].url?.host, "api.anthropic.com")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: requests[0].httpBody ?? Data()) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "claude-opus-5-6")
        XCTAssertEqual(body["fallbacks"] as? String, "default")

        answers = [(200, good)]
        _ = try await send(.haiku)
        XCTAssertNil(requests.last?.value(forHTTPHeaderField: "anthropic-beta"), "у Haiku нет запасной модели")

        for (status, word) in [(401, "Ключ"), (402, "денег"), (404, "модель"), (529, "перегружены")] {
            answers = Array(repeating: (status, busy), count: 3)
            do {
                _ = try await send()
                XCTFail("\(status) должен дать ошибку")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(word), "\(status): \(error.localizedDescription)")
            }
        }
    }
}
