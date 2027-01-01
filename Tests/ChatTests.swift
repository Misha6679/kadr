import XCTest
@testable import Kadr

@MainActor
final class ChatTests: XCTestCase {
    override func tearDown() async throws { ChatService.allCases.forEach(Keychain.delete) }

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
        XCTAssertTrue(JSONSerialization.isValidJSONObject(ChatTools.all))
        let project = sample()
        let id = ids(project)
        for tool in ChatTools.all {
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

    // MARK: - Через приложение Claude

    private func reply(_ commands: String) -> String { "Готово, проверьте звук.\n\n```json\n{\"commands\": \(commands)}\n```" }

    func testHandoffPrompt() throws {
        let prompt = Handoff.prompt("Убери паузу", project: "{\"clips\":[]}", talk: ["Пользователь: Привет"])
        for part in ["<project>{\"clips\":[]}</project>", "Что сделать: Убери паузу", "Пользователь: Привет"] {
            XCTAssertTrue(prompt.contains(part), part)
        }
        for tool in ChatTools.all {
            let name = try XCTUnwrap(tool["name"] as? String)
            XCTAssertEqual(prompt.contains("\"name\":\"\(name)\""), !["get_project", "view_frame"].contains(name), name)
        }
        XCTAssertThrowsError(try Handoff.read(prompt), "в буфере остался сам запрос") { XCTAssertFalse($0 is Handoff.Rejection) }
        // Пример из инструкции сам должен быть верным.
        let example = try XCTUnwrap(Handoff.read(ChatTools.handoff).commands.first)
        var project = sample()
        _ = try EditorCommands.run(example.name, example.input, on: &project)
        XCTAssertEqual(project.texts.count, 2)
    }

    func testHandoffRead() throws {
        let answer = try Handoff.read(reply("[{\"name\": \"add_text\", \"input\": {\"text\": \"} \\\" {\"}, \"save_as\": \"a\"}]"))
        XCTAssertEqual(answer.note, "Готово, проверьте звук.")
        XCTAssertEqual(answer.commands.map(\.saveAs), ["$a"])
        XCTAssertEqual(answer.commands[0].input["text"] as? String, "} \" {")
        XCTAssertEqual(try Handoff.read("{\"commands\":[{\"name\":\"a\",\"input\":{}}]}").note, "", "скопировали только блок кода")
        XCTAssertThrowsError(try Handoff.read("Какой клип {первый} или второй?")) { XCTAssertFalse($0 is Handoff.Rejection) }
        let one = "{\"commands\": [{\"name\": \"a\", \"input\": {}}]}"
        let two = one.replacingOccurrences(of: "\"a\"", with: "\"b\"")
        for bad in [String(reply("[{\"name\": \"a\", \"input\": {}}]").dropLast(6)), one + "\n" + two, reply("[]"), reply("[{\"input\": {}}]")] {
            XCTAssertThrowsError(try Handoff.read(bad), bad) { XCTAssertTrue($0 is Handoff.Rejection, bad) }
        }
        XCTAssertEqual(try Handoff.read(one + "\n" + one).commands.count, 1, "скопировали дважды")
    }

    /// Что портит копирование, Kadr исправляет сам, а не отправляет обратно в Claude.
    func testDamagedAnswers() throws {
        let montage = "{\"name\": \"build_montage\", \"input\": {\"segments\": [{\"source\": \"f1\", \"from\": 0, \"to\": 2}]}}"
        let captions = "{\"name\": \"add_captions\", \"input\": {\"language\": \"ru-RU\"}}"
        let whole = "{\"commands\": [\(montage), \(captions)]}"
        func names(_ text: String) -> [String] { (try? Handoff.read(text).commands.map(\.name)) ?? [] }
        let both = ["build_montage", "add_captions"]
        XCTAssertEqual(names(whole), both)
        let curly = whole.replacingOccurrences(of: "\"", with: "\u{201C}")
        XCTAssertEqual(names("Готово!\n" + curly), both, "фигурные кавычки")
        XCTAssertEqual(names(whole.replacingOccurrences(of: " ", with: "\u{00A0}")), both, "неразрывные пробелы")
        XCTAssertEqual(names(whole.replacingOccurrences(of: "}]}", with: "},\n]}")), both, "лишняя запятая")
        XCTAssertEqual(names("[\(montage),\n\(captions)]"), both, "список без commands")
        XCTAssertEqual(names(montage), ["build_montage"], "одна команда")
        XCTAssertEqual(names("{\"segments\": [{\"source\": \"f1\", \"from\": 0, \"to\": 2}]}"), ["build_montage"])
        XCTAssertEqual(names("```json\n{\"commands\": [\(montage)]}\n```\nСубтитры:\n```json\n{\"commands\": [\(captions)]}\n```"), both, "два блока подряд")
        XCTAssertEqual(names("{\"commands\": [\(captions)]}\nТеперь короче:\n" + whole), both, "вместе с прошлым вариантом")
        XCTAssertEqual(names(String(whole.dropLast(12))), ["build_montage"], "оборван хвост, а монтаж целый")
        XCTAssertEqual(names(String(whole.prefix(60))), [], "оборван сам монтаж")
        let cut = try Handoff.read("Ролик 20 секунд.\n" + whole.dropLast(12))
        XCTAssertTrue(cut.cut)
        XCTAssertEqual(cut.note, "Ролик 20 секунд.", "обрывки команд за слова Claude не считаем")
        XCTAssertFalse(try Handoff.read(whole).cut)
        // Цвет и музыка отдельным блоком перед монтажом остаются в силе, а от прошлого варианта — нет.
        let color = "{\"commands\": [{\"name\": \"set_color\", \"input\": {\"id\": \"c1\", \"exposure\": 1}}]}"
        XCTAssertEqual(names("Светлее.\n\(color)\nТеперь монтаж:\n\(whole)"), ["set_color"] + both)
        XCTAssertEqual(try Handoff.read("Светлее.\n\(color)\nТеперь монтаж:\n\(whole)").note, "Светлее.\n\nТеперь монтаж:")
        XCTAssertEqual(names("\(color)\n\(whole)\nКороче:\n{\"commands\": [\(montage)]}"), ["build_montage"])
        XCTAssertEqual(names("[{\"name\": \"split_clip\", \"input\": {\"id\": \"c1\", \"time\": 3}}, {\"name\": \"delete_it"), [], "половина правок без списка")
        let flat = try Handoff.read("{\"commands\": [{\"name\": \"add_captions\", \"language\": \"ru-RU\"}]}")
        XCTAssertEqual(flat.commands[0].input["language"] as? String, "ru-RU")
        let broken = "{\"commands\": [{\"name\": \"add_text\", \"input\": {\"text\": \"Две\nстроки\", \"start\": 0, \"duration\": 2}}]}"
        XCTAssertEqual(try Handoff.read(broken).commands[0].input["text"] as? String, "Две\nстроки")
        // Половина обычных правок опасна: разрез без удаления.
        let edits = "{\"commands\": [{\"name\": \"split_clip\", \"input\": {\"id\": \"c1\", \"time\": 1}}, {\"name\": \"delete_it"
        XCTAssertThrowsError(try Handoff.read(edits)) { XCTAssertTrue($0 is Handoff.Rejection) }

        // Ответ, вставленный в поле для просьбы, — не просьба.
        for text in [whole, curly, montage, "Готово.\n" + whole, Handoff.prompt("Убери паузу", project: "{}")] { XCTAssertTrue(Handoff.isCarried(text), text) }
        for text in ["Автомонтаж, 20 секунд", "Убери {паузу}", "Добавь надпись \"name\"", ""] { XCTAssertFalse(Handoff.isCarried(text), text) }
    }

    /// Правки применяются все сразу и отменяются одним нажатием; из-за одной неверной не применяется ни одна.
    func testHandoffApplies() async throws {
        let store = ProjectStore(), player = PlayerModel(), chat = ChatModel()
        let original = store.project
        defer { store.edit { $0 = original } }
        store.edit { $0 = self.sample() }
        let before = store.project, id = ids(before)
        func paste(_ text: String) async throws {
            chat.paste(text, store: store, player: player)
            for _ in 0..<1000 where chat.busy { try await Task.sleep(nanoseconds: 10_000_000) }
        }

        XCTAssertTrue(chat.handOff("Вырежи третью секунду", store: store, player: player).contains(id.clips[0]))
        try await paste(reply("""
        [{"name": "split_clip", "input": {"id": "\(id.clips[0])", "time": 2}, "save_as": "$middle"},
         {"name": "split_clip", "input": {"id": "$middle", "time": 3}},
         {"name": "delete_items", "input": {"ids": ["$middle"]}},
         {"name": "set_color", "input": {"id": "\(id.clips[0])", "saturation": 1}}]
        """))
        XCTAssertEqual(chat.entries.map(\.kind), [.user, .action, .action, .action, .action, .answer], "\(chat.entries)")
        XCTAssertEqual(store.project.clips.map(\.inPoint), [0, 1800, 600])
        XCTAssertEqual(store.project.clips.map(\.outPoint), [1200, 3000, 1800])
        XCTAssertNil(chat.correction)
        store.undo()
        XCTAssertEqual(store.project, before, "весь ответ отменяется одним нажатием")

        let bad = reply("[{\"name\": \"delete_items\", \"input\": {\"ids\": [\"\(id.text)\"]}}, {\"name\": \"update_clip\", \"input\": {\"id\": \"\(id.clips[0])\", \"speed\": 20}}]")
        try await paste(bad)
        XCTAssertEqual(store.project, before)
        XCTAssertEqual(chat.entries.last?.kind, .problem)
        let correction = try XCTUnwrap(chat.correction)
        for part in ["Command 2 of 2, update_clip", bad, "Вырежи третью секунду", id.clips[1]] { XCTAssertTrue(correction.contains(part), part) }

        try await paste(reply("[{\"name\": \"set_color\", \"input\": {\"id\": \"\(id.clips[0])\", \"saturation\": 1}}]"))
        XCTAssertEqual([chat.entries.last?.text, chat.correction], ["Менять нечего: в проекте уже всё так.", nil])
        XCTAssertEqual(store.project, before)
    }

    /// Автомонтаж не отменяется из-за одной неудачной мелочи рядом с ним.
    func testMontageSurvivesSmallErrors() async throws {
        let store = ProjectStore(), player = PlayerModel(), chat = ChatModel()
        let original = store.project
        defer { store.edit { $0 = original } }
        var project = sample()
        project.overlays = []
        store.edit { $0 = project }
        let old = ids(sample()), before = store.project
        let source = EditorCommands.tag(file: "a")
        chat.paste(reply("""
        [{"name": "build_montage", "input": {"segments": [{"source": "\(source)", "from": 1, "to": 3}]}},
         {"name": "set_color", "input": {"id": "\(old.clips[0])", "exposure": 0.2}},
         {"name": "update_music", "input": {"id": "m\(EditorCommands.tag(project.music[0].id))", "volume": 0.3}}]
        """), store: store, player: player)
        for _ in 0..<3000 where chat.busy { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(store.project.clips.map(\.inPoint), [600], "\(chat.entries)")
        XCTAssertEqual(store.project.music[0].volume, 0.3)
        XCTAssertNil(chat.correction, "обратно в Claude не просим")
        XCTAssertTrue(chat.entries.contains { $0.kind == .problem && $0.text.hasPrefix("Не применилось, цвет") }, "\(chat.entries)")
        store.undo()
        XCTAssertEqual(store.project, before)
        if let copy = store.projects.first(where: { $0.name.contains("до автомонтажа") }) { store.deleteProject(copy.id) }
    }

    // MARK: - Ключ и сеть

    func testKeychain() throws {
        Keychain.delete(.claude)
        XCTAssertNil(Keychain.key(.claude))
        try Keychain.save("sk-ant-one", for: .claude)
        try Keychain.save("sk-ant-two", for: .claude)
        try Keychain.save("google", for: .gemini)
        XCTAssertEqual(Keychain.key(.claude), "sk-ant-two")
        Keychain.delete(.claude)
        XCTAssertNil(Keychain.key(.claude))
        XCTAssertEqual(Keychain.key(.gemini), "google", "ключи служб не мешают друг другу")
        XCTAssertFalse(ChatService.claude.accepts("AIzaSomething"))
        XCTAssertFalse(ChatService.gemini.accepts("sk-ant-api03-something"))
        XCTAssertTrue(ChatService.gemini.accepts(" AIzaSomething\n") && ChatService.gemini.accepts("AQ.Something"))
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
        func send(_ model: AIModel = .opus) async throws -> ChatReply {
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

    // MARK: - Gemini

    /// Команды описаны так, как их точно понимает Google: без пустых и незнакомых ему полей.
    func testGeminiTools() throws {
        let tools = ChatTools.all.map(GeminiClient.tool)
        XCTAssertEqual(tools.count, ChatTools.all.count)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(tools))
        let text = String(decoding: try JSONSerialization.data(withJSONObject: tools), as: UTF8.self)
        for word in ["additionalProperties", "input_schema", "\"required\":[]"] { XCTAssertFalse(text.contains(word), word) }
        XCTAssertTrue(tools.allSatisfy { $0["type"] as? String == "function" })
        XCTAssertNil(tools.first { $0["name"] as? String == "get_project" }?["parameters"])
        let project = tools.first { $0["name"] as? String == "set_project" }?["parameters"] as? [String: Any]
        let rate = try XCTUnwrap((project?["properties"] as? [String: Any])?["frame_rate"] as? [String: Any])
        XCTAssertNil(rate["enum"])
        XCTAssertEqual(rate["description"] as? String, "Frames per second, one of: 24, 30, 60")

        XCTAssertTrue(ChatTools.system.contains("view_frame"))
        XCTAssertFalse(ChatTools.blindSystem.contains("view_frame"), "без кадров о них не напоминаем")
        XCTAssertEqual(ChatTools.blindTools.count, ChatTools.all.count - 1)
    }

    func testGeminiErrors() async throws {
        var answers: [(Int, Any)] = []
        var requests: [URLRequest] = []
        var pauses: [Double] = []
        var client = GeminiClient()
        client.pause = { pauses.append($0) }
        client.transport = { request in
            requests.append(request)
            let (status, body) = answers.removeFirst()
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            return (try JSONSerialization.data(withJSONObject: body), response)
        }
        func send() async throws -> ChatReply {
            try await client.send(key: "google-key", model: .hydrogen, system: "s", tools: [],
                                  messages: [["role": "user", "content": [["type": "text", "text": "hi"]]]])
        }
        func new(_ code: String, _ message: String) -> Any { ["error": ["code": code, "message": message]] }
        /// Так на самом деле отвечает сервер на неверный ключ: списком и с числовым кодом.
        func old(_ code: Int, _ message: String, _ detail: [String: Any]) -> Any {
            [["error": ["code": code, "message": message, "details": [detail]] as [String: Any]]]
        }
        let good: [String: Any] = ["status": "completed", "steps": [["type": "model_output", "content": [["type": "text", "text": "ok"]]]]]

        answers = [(429, new("rate_limit_exceeded", "Please retry in 23.5s.")), (429, new("rate_limit_exceeded", "Slow down")),
                   (429, old(429, "Quota", ["retryDelay": "7s"])), (200, good)]
        let reply = try await send()
        XCTAssertEqual(reply.stopReason, "end_turn")
        XCTAssertEqual(pauses, [23.5, 20, 7], "ждём, сколько просит сервер, иначе 20 секунд")
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "x-goog-api-key"), "google-key")
        XCTAssertEqual(requests[0].url?.absoluteString, "https://generativelanguage.googleapis.com/v1beta/interactions", "ключа в адресе нет")

        let cases: [(Int, Any, String)] = [
            (429, new("quota_exceeded", "Daily quota"), "на сегодня закончились"),
            (429, old(429, "Quota", ["quotaId": "GenerateRequestsPerDayPerProjectPerModel-FreeTier"]), "на сегодня закончились"),
            (400, old(400, "API key not valid. Please pass a valid API key.", ["reason": "API_KEY_INVALID"]), "Ключ не подошёл"),
            (401, new("authentication", "Bad key"), "Ключ не подошёл"),
            (403, old(403, "Denied", ["reason": "FREE_TIER_VERIFICATION_REQUIRED"]), "подтвердить аккаунт"),
            (404, new("model_not_found", "No such model"), "модель недоступна"),
            (400, new("safety", "Blocked"), "Переформулируйте"),
            (400, new("invalid_request", "Unknown field at tools[3]"), "Unknown field at tools[3]")
        ]
        for (status, body, words) in cases {
            answers = [(status, body)]
            pauses = []
            do {
                _ = try await send()
                XCTFail("\(status) должен дать ошибку")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(words), "\(status): \(error.localizedDescription)")
            }
            XCTAssertTrue(pauses.isEmpty && answers.isEmpty, "повтор не поможет: \(words)")
        }

        let call: [String: Any] = ["type": "function_call", "id": "1", "name": "get_project", "arguments": [String: Any]()]
        let half: [String: Any] = ["status": "incomplete", "steps": [call]]
        answers = [(200, half)]
        let cut = try await send()
        XCTAssertEqual(cut.stopReason, "max_tokens", "команды из оборванного ответа не выполняются")
    }
}
