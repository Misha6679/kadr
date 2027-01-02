import AVFoundation
import XCTest
@testable import Kadr

@MainActor
final class EngineTests: XCTestCase {
    typealias RGB = (r: Double, g: Double, b: Double)

    // MARK: - Картинка

    /// Наш компоновщик должен повернуть кадр так же, как это делает сама iOS, и не менять цвет.
    func testOrientationAndNeutralColorMatchSystem() async throws {
        let w = 640.0, h = 360.0
        let cases: [(String, CGAffineTransform, Aspect)] = [
            ("0", .identity, .horizontal),
            ("90", CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: h, ty: 0), .vertical),
            ("180", CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: w, ty: h), .horizontal),
            ("270", CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: w), .vertical)
        ]
        for (name, transform, aspect) in cases {
            let url = try await makeVideo(transform: transform, seconds: 1)
            let clip = try await MovieFile(url: url).makeClip()
            let system = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            system.appliesPreferredTrackTransform = true
            let expected = try await system.image(at: cmTime(300)).image
            let actual = try await frame(Project(aspect: aspect, clips: [clip]), at: 300)
            XCTAssertEqual(CGSize(width: actual.width, height: actual.height), aspect.renderSize)
            for (x, y) in [(0.25, 0.25), (0.75, 0.25), (0.25, 0.75), (0.75, 0.75)] {
                let a = sample(actual, x, y), e = sample(expected, x, y)
                let text = "поворот \(name), точка \(x),\(y): \(a) вместо \(e)"
                XCTAssertEqual(a.r, e.r, accuracy: 8, text)
                XCTAssertEqual(a.g, e.g, accuracy: 8, text)
                XCTAssertEqual(a.b, e.b, accuracy: 8, text)
            }
        }
    }

    func testColorControls() async throws {
        let url = try await makeVideo(seconds: 1)
        var clip = try await MovieFile(url: url).makeClip()
        func gray(_ change: (inout ColorNode) -> Void) async throws -> (gray: RGB, red: RGB) {
            clip.nodes = [ColorNode()]
            change(&clip.nodes[0])
            let image = try await frame(Project(aspect: .horizontal, clips: [clip]), at: 300)
            return (sample(image, 0.75, 0.75), sample(image, 0.25, 0.25))
        }
        let base = try await gray { _ in }
        let tiny = try await gray { $0.exposure = 0.0001 }
        XCTAssertEqual(tiny.gray.g, base.gray.g, accuracy: 4, "почти нулевая правка не должна менять картинку")
        XCTAssertEqual(tiny.red.r, base.red.r, accuracy: 4)
        XCTAssertEqual(tiny.red.b, base.red.b, accuracy: 4)

        let warm = try await gray { $0.temperature = 1 }.gray
        XCTAssertGreaterThan(warm.r - warm.b, base.gray.r - base.gray.b + 8, "вправо должно быть теплее: \(warm)")
        let cold = try await gray { $0.temperature = -1 }.gray
        XCTAssertLessThan(cold.r - cold.b, base.gray.r - base.gray.b - 8, "влево должно быть холоднее: \(cold)")
        let bright = try await gray { $0.exposure = 1 }.gray
        XCTAssertGreaterThan(bright.g, base.gray.g + 20)
        let mono = try await gray { $0.saturation = 0 }.red
        XCTAssertEqual(mono.r, mono.b, accuracy: 4, "насыщенность 0 даёт серый")
    }

    /// Горизонтальный клип в 9:16: «вписать» даёт чёрные поля, «заполнить» — нет.
    func testFitAndFill() async throws {
        let url = try await makeVideo(seconds: 1)
        var clip = try await MovieFile(url: url).makeClip()
        clip.fill = false
        let fit = sample(try await frame(Project(clips: [clip]), at: 300), 0.25, 0.05)
        XCTAssertLessThan(fit.r + fit.g + fit.b, 12)
        clip.fill = true
        let fill = sample(try await frame(Project(clips: [clip]), at: 300), 0.25, 0.05)
        XCTAssertGreaterThan(fill.r, 100)
    }

    /// HLG-видео доходит до графа таким, как записано, а нода CST переводит его в SDR по формуле.
    func testHDRSource() async throws {
        let url = try await makeVideo(seconds: 1, hlg: true)
        var clip = try await MovieFile(url: url).makeClip()
        XCTAssertEqual(clip.nodes.count, 2, "CST ставится при импорте")
        XCTAssertEqual(clip.nodes.last?.cst?.input, Encoding(gamut: .rec2020, curve: .hlg))
        let converted = try await frame(Project(aspect: .horizontal, clips: [clip]), at: 300)
        clip.nodes[1].enabled = false
        let raw = try await frame(Project(aspect: .horizontal, clips: [clip]), at: 300)
        let system = try await AVAssetImageGenerator(asset: AVURLAsset(url: url)).image(at: cmTime(300)).image
        // Четыре серых квадрата: код в файле и ожидаемый код после CST.
        let grays: [(x: Double, y: Double, code: Double, expected: Double)] = [
            (0.25, 0.25, 64, 71.8), (0.75, 0.75, 128, 143.6), (0.75, 0.25, 192, 227.2), (0.25, 0.75, 230, 246.9)
        ]
        for gray in grays {
            let after = signal(converted, gray.x, gray.y), before = signal(raw, gray.x, gray.y)
            XCTAssertEqual(after.g, gray.expected, accuracy: 4, "после CST")
            XCTAssertEqual(before.r, gray.code, accuracy: 3, "без CST")
            XCTAssertEqual(before.b, gray.code, accuracy: 3, "без CST")
            // Для справки в логе: как тот же серый показывает система.
            print("HLG \(gray.code): sRGB ours \(sample(converted, gray.x, gray.y).g), system \(sample(system, gray.x, gray.y).g)")
        }
    }

    /// Проект в HDR: HLG-источник проходит насквозь, SDR-видео встаёт на свою яркость, файл помечен как HLG 10 бит.
    func testHLGExport() async throws {
        let hdr = try await MovieFile(url: try await makeVideo(seconds: 1, hlg: true)).makeClip()
        let plain = try await MovieFile(url: try await makeVideo(seconds: 1)).makeClip()
        var project = Project(aspect: .horizontal, output: .hlg)
        project.clips = [project.matched(hdr)]
        XCTAssertEqual(project.clips[0].nodes[1].cst?.output, .hlg)
        var overlay = project.makeOverlay(plain, at: 0)
        overlay.clip.placement = Placement(scale: 0.5)
        project.overlays = [overlay]

        let result = try await Exporter().render(project)
        let track = try await AVURLAsset(url: result).loadTracks(withMediaType: .video)[0]
        let format = try await track.load(.formatDescriptions)[0]
        XCTAssertEqual(format.mediaSubType, .hevc)
        XCTAssertEqual(format.extensions[.transferFunction], .transferFunction(.itu_R_2100_HLG))
        XCTAssertEqual(format.extensions[.colorPrimaries], .colorPrimaries(.itu_R_2020))
        XCTAssertEqual(CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_BitsPerComponent) as? Int, 10)

        // Читаем готовый файл без преобразований: в SDR-проекте с выключенной CST видны числа как есть.
        let copy = ProjectStore.mediaDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
        try FileManager.default.copyItem(at: result, to: copy)
        var exported = try await MovieFile(url: copy).makeClip()
        exported.nodes[1].enabled = false
        let image = try await frame(Project(aspect: .horizontal, clips: [exported]), at: 300)
        for (x, y, code) in [(0.1, 0.1, 64.0), (0.9, 0.9, 128), (0.9, 0.1, 192), (0.1, 0.9, 230)] {
            XCTAssertEqual(signal(image, x, y).g, code, accuracy: 4, "HLG насквозь")
        }
        XCTAssertEqual(signal(image, 0.65, 0.65).g, 114.1, accuracy: 4, "серый 128 из SDR")
    }

    /// Клетчатый квадрат едет вправо, форма должна поехать за ним в обе стороны от середины клипа.
    func testTracker() async throws {
        let url = try await makeVideo(seconds: 1) { base, stride, frame in
            for y in 0..<360 {
                for x in 0..<640 {
                    let dx = x - 100 - frame * 6, dy = y - 130
                    let inside = (0..<100).contains(dx) && (0..<100).contains(dy)
                    let cell: Int = inside ? (dx / 20 + dy / 20) % 2 : (x / 40 + y / 40) % 3
                    let light: Int = inside ? (cell == 0 ? 235 : 30) : 100 + cell * 8
                    let pixel = base + y * stride + x * 4
                    pixel[0] = UInt8(light)
                    pixel[1] = UInt8(light)
                    pixel[2] = UInt8(inside ? min(255, light + 20) : light)
                    pixel[3] = 255
                }
            }
        }
        let clip = try await MovieFile(url: url).makeClip()
        // На 15-м кадре квадрат стоит на 190...290 по ширине.
        let window = Window(x: 240.0 / 640, y: 0.5, width: 110.0 / 640, height: 110.0 / 360)
        var reported = 0.0
        let steps = try await Tracker.follow(window, in: clip, from: 300) { reported = $0 }
        XCTAssertGreaterThan(reported, 0.9)
        XCTAssertEqual(steps.map(\.time), steps.map(\.time).sorted())
        let first = try XCTUnwrap(steps.first), last = try XCTUnwrap(steps.last)
        XCTAssertLessThan(first.time, 60)
        XCTAssertGreaterThan(last.time, 540)
        XCTAssertEqual(first.dx, -90.0 / 640, accuracy: 0.04, "назад")
        XCTAssertEqual(last.dx, 78.0 / 640, accuracy: 0.04, "вперёд")
        XCTAssertEqual(last.dy, 0, accuracy: 0.05)
    }

    /// Разговор целиком: команды применяются, кадр уходит картинкой, история только растёт, отмена одна на весь ответ.
    func testChatLoop() async throws {
        let store = ProjectStore()
        for old in store.project.clips { store.delete(old.id) }
        store.edit { $0.overlays = []; $0.texts = []; $0.music = [] }
        store.add([try await MovieFile(url: try await makeVideo(seconds: 2)).makeClip()])
        let before = store.project
        try Keychain.save("sk-ant-test", for: .claude)
        defer { Keychain.delete(.claude) }

        let clip = "c" + EditorCommands.tag(store.project.clips[0].id)
        func call(_ id: String, _ name: String, _ input: [String: Any]) -> [String: Any] {
            ["type": "tool_use", "id": id, "name": name, "input": input]
        }
        let thinking: [String: Any] = ["type": "thinking", "thinking": "", "signature": "abc"]
        var answers: [[String: Any]] = [
            ["stop_reason": "tool_use", "content": [thinking, call("1", "update_clip", ["id": clip, "speed": 2]), call("2", "view_frame", ["time": 0.5])]],
            ["stop_reason": "tool_use", "content": [call("3", "add_text", ["text": "Hi", "start": 0, "duration": 1]), call("4", "split_clip", ["id": clip, "time": 50])]],
            ["stop_reason": "end_turn", "content": [["type": "text", "text": "Готово"]]]
        ]
        var requests: [[[String: Any]]] = []
        let chat = ChatModel()
        chat.client.transport = { request in
            let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
            requests.append(body?["messages"] as? [[String: Any]] ?? [])
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (try JSONSerialization.data(withJSONObject: answers.removeFirst()), response)
        }
        chat.send("Ускорь", model: .opus, mayLook: true, store: store, player: PlayerModel())
        for _ in 0..<3000 where chat.busy { try await Task.sleep(nanoseconds: 10_000_000) }

        XCTAssertEqual(chat.entries.map(\.kind), [.user, .action, .action, .action, .answer], "\(chat.entries)")
        XCTAssertEqual(store.project.clips[0].speed, 2)
        XCTAssertEqual(store.project.texts.map(\.text), ["Hi"])
        XCTAssertEqual(requests.map(\.count), [1, 3, 5])
        for (old, new) in zip(requests, requests.dropFirst()) {
            XCTAssertEqual(NSArray(array: old), NSArray(array: Array(new.prefix(old.count))), "прошлые сообщения не меняются")
        }
        let echoed = try XCTUnwrap(requests[1][1]["content"] as? [[String: Any]])
        XCTAssertEqual(echoed[0]["signature"] as? String, "abc", "размышления возвращаются как есть")
        let results = try XCTUnwrap(requests[1][2]["content"] as? [[String: Any]])
        XCTAssertEqual(results.map { $0["tool_use_id"] as? String }, ["1", "2"])
        let image = try XCTUnwrap((results[1]["content"] as? [[String: Any]])?.first?["source"] as? [String: Any])
        let picture = try XCTUnwrap(Data(base64Encoded: image["data"] as? String ?? "").flatMap(UIImage.init(data:)))
        XCTAssertLessThanOrEqual(max(picture.size.width, picture.size.height), 768)
        let failed = try XCTUnwrap(requests[2][4]["content"] as? [[String: Any]])
        XCTAssertNil(failed[0]["is_error"])
        XCTAssertEqual(failed[1]["is_error"] as? Bool, true, "ошибка команды возвращается модели")

        store.undo()
        XCTAssertEqual(store.project, before, "весь ответ отменяется одним нажатием")
    }

    /// То же с Gemini: свои шаги он получает обратно без изменений, кадр уходит картинкой, без разрешения кадров нет и команды.
    func testGeminiLoop() async throws {
        let store = ProjectStore()
        for old in store.project.clips { store.delete(old.id) }
        store.edit { $0.overlays = []; $0.texts = []; $0.music = [] }
        store.add([try await MovieFile(url: try await makeVideo(seconds: 2)).makeClip()])
        for service in ChatService.allCases { try Keychain.save("test-key", for: service) }
        defer { ChatService.allCases.forEach(Keychain.delete) }

        let clip = "c" + EditorCommands.tag(store.project.clips[0].id)
        func call(_ id: String, _ name: String, _ input: [String: Any]) -> [String: Any] {
            ["type": "function_call", "id": id, "name": name, "arguments": input]
        }
        let thought: [String: Any] = ["type": "thought", "signature": "EpoGCpc=/abc"]
        let first = [thought, call("a1", "update_clip", ["id": clip, "speed": 2]), call("a2", "view_frame", ["time": 0.5])]
        let second = [thought, call("a3", "split_clip", ["id": clip, "time": 50])]
        let done: [String: Any] = ["type": "model_output", "content": [["type": "text", "text": "Готово"]]]
        var answers: [[String: Any]] = [
            ["status": "requires_action", "steps": first], ["status": "requires_action", "steps": second],
            ["status": "completed", "steps": [thought, done]], ["status": "completed", "steps": [done]]
        ]
        var bodies: [[String: Any]] = []
        let chat = ChatModel()
        chat.client.transport = { _ in throw URLError(.notConnectedToInternet) }
        chat.gemini.transport = { request in
            bodies.append(try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any] ?? [:])
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (try JSONSerialization.data(withJSONObject: answers.removeFirst()), response)
        }
        func finish() async throws { for _ in 0..<3000 where chat.busy { try await Task.sleep(nanoseconds: 10_000_000) } }

        // Claude недоступен: просьбу без ответа можно передать Gemini.
        let player = PlayerModel()
        chat.send("Ускорь", model: .opus, mayLook: true, store: store, player: player)
        try await finish()
        XCTAssertEqual(chat.entries.map(\.kind), [.user, .problem])
        XCTAssertTrue(chat.canRetry(with: .hydrogen))
        chat.retry(model: .hydrogen, mayLook: true, store: store, player: player)
        try await finish()

        XCTAssertEqual(chat.entries.map(\.kind), [.user, .problem, .action, .action, .answer], "\(chat.entries)")
        XCTAssertEqual(store.project.clips[0].speed, 2)
        XCTAssertEqual(bodies[0]["store"] as? Bool, false)
        XCTAssertEqual(bodies[0]["model"] as? String, "gemini-4-hydrogen")
        let steps = try bodies.map { try XCTUnwrap($0["input"] as? [[String: Any]]) }
        XCTAssertEqual(steps.map(\.count), [1, 6, 9])
        XCTAssertEqual(steps[0][0]["type"] as? String, "user_input")
        XCTAssertEqual(NSArray(array: Array(steps[1][1...3])), NSArray(array: first), "шаги Google возвращаются как есть")
        XCTAssertEqual(NSArray(array: Array(steps[2][6...7])), NSArray(array: second))
        let results = Array(steps[1][4...5])
        XCTAssertEqual(results.map { $0["type"] as? String }, ["function_result", "function_result"])
        XCTAssertEqual(results.map { $0["call_id"] as? String }, ["a1", "a2"])
        XCTAssertEqual(results.map { $0["name"] as? String }, ["update_clip", "view_frame"])
        let image = try XCTUnwrap((results[1]["result"] as? [[String: Any]])?.first)
        XCTAssertEqual([image["type"] as? String, image["mime_type"] as? String], ["image", "image/jpeg"])
        XCTAssertNotNil(Data(base64Encoded: image["data"] as? String ?? "").flatMap(UIImage.init(data:)))
        XCTAssertNil(results[0]["is_error"])
        XCTAssertEqual(steps[2][8]["is_error"] as? Bool, true, "ошибка команды возвращается модели")

        chat.send("Ещё", model: .flashLite, mayLook: false, store: store, player: player)
        try await finish()
        let last = try XCTUnwrap(bodies.last)
        XCTAssertEqual((last["input"] as? [Any])?.count, 12, "другая модель Gemini продолжает тот же разговор")
        let names = (last["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
        XCTAssertTrue(names.contains("update_clip") && !names.contains("view_frame"))
        XCTAssertFalse((last["system_instruction"] as? String ?? "view_frame").contains("view_frame"))
    }

    // MARK: - Монтаж и экспорт

    func testExportMixedClips() async throws {
        let silent = try await makeVideo(seconds: 1)
        let loud = try await addTone(to: try await makeVideo(
            transform: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 360, ty: 0), seconds: 2))
        var second = try await MovieFile(url: loud).makeClip()
        second.inPoint = 300
        second.outPoint = 900
        let project = Project(clips: [try await MovieFile(url: silent).makeClip(), second])

        let timeline = try await Timeline.build(project)
        let audio = try XCTUnwrap(timeline.composition.tracks(withMediaType: .audio).first)
        XCTAssertTrue(audio.segments[0].isEmpty, "звук второго клипа не должен сдвинуться на первый")
        XCTAssertEqual(audio.segments[0].timeMapping.target.duration.seconds, 1, accuracy: 0.05)

        let asset = AVURLAsset(url: try await Exporter().render(project))
        let duration = try await asset.load(.duration).seconds
        XCTAssertEqual(duration, 2, accuracy: 0.1)
        let track = try await asset.loadTracks(withMediaType: .video)[0]
        let (size, formats) = try await track.load(.naturalSize, .formatDescriptions)
        XCTAssertEqual(size, CGSize(width: 1080, height: 1920))
        XCTAssertEqual(formats[0].mediaSubType, .hevc)
        let tags = formats[0].extensions
        XCTAssertEqual(tags[.colorPrimaries], .colorPrimaries(.itu_R_709_2))
        XCTAssertEqual(tags[.transferFunction], .transferFunction(.itu_R_709_2))
    }

    func testStoreEditing() async throws {
        // Сначала хранилище: при открытии оно удаляет файлы, которых нет в сохранённом проекте.
        let store = ProjectStore()
        let url = try await makeVideo(seconds: 2)
        let clip = try await MovieFile(url: url).makeClip()
        XCTAssertEqual(clip.duration, 1200, accuracy: 20)
        while store.canUndo { store.undo() }
        for old in store.project.clips { store.delete(old.id) }
        var marked = clip
        marked.markers = [Marker(time: 100, text: "a"), Marker(time: 700, text: "b")]
        store.add([marked])
        store.split(at: 600)
        XCTAssertEqual(store.project.clips.map(\.duration), [600, clip.duration - 600])
        XCTAssertEqual(store.project.clips.map { $0.markers.map(\.text) }, [["a"], ["b"]])
        store.split(at: 605)
        XCTAssertEqual(store.project.clips.count, 2, "слишком короткий кусок не отрезается")

        let ids = store.project.clips.map(\.id)
        store.move(ids[0], to: ids[1])
        XCTAssertEqual(store.project.clips.map(\.id), [ids[1], ids[0]])
        store.undo()
        XCTAssertEqual(store.project.clips.map(\.id), ids)

        let reopened = ProjectStore()
        XCTAssertEqual(reopened.project, store.project, "проект должен пережить перезапуск")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    // MARK: - Этап 2

    /// Проект, сохранённый первой версией, должен открываться.
    func testOldProjectOpens() throws {
        let json = """
        {"schemaVersion":1,"aspect":"16:9","clips":[{"id":"6F9619FF-8B86-D011-B42D-00CF4FC964FF","fileName":"a.mov",
        "sourceDuration":1200,"inPoint":0,"outPoint":600,"fill":false,
        "nodes":[{"exposure":1,"contrast":1,"saturation":1,"temperature":0}],"markers":[]}]}
        """
        let project = try JSONDecoder().decode(Project.self, from: Data(json.utf8))
        XCTAssertEqual(project.clips[0].nodes[0].exposure, 1)
        XCTAssertEqual(project.clips[0].speed, 1)
        XCTAssertEqual(project.duration, 600)
        XCTAssertTrue(project.overlays.isEmpty)
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(project)), project)
    }

    func testTimeMathWithSpeedAndTransitions() {
        var a = Clip(fileName: "a", sourceDuration: 1200, inPoint: 0, outPoint: 1200)
        a.speed = 2
        var b = Clip(fileName: "b", sourceDuration: 1200, inPoint: 100, outPoint: 1100)
        b.transition = Transition(kind: .dissolve, duration: 300)
        var project = Project(clips: [a, b])
        XCTAssertEqual(project.starts, [0, 300])
        XCTAssertEqual(project.duration, 1300)
        XCTAssertEqual(project.locate(299)?.index, 0)
        XCTAssertEqual(project.locate(400)?.index, 1)
        XCTAssertEqual(project.clips[0].sourceTime(at: 100), 200)
        project.clips[1].transition?.duration = 5000
        XCTAssertEqual(project.transitionLength(at: 1), 300, "не больше половины соседа")
        XCTAssertEqual(assignLanes([(0, 10), (5, 15), (10, 20)]), [0, 1, 0])
    }

    func testTransitionsRender() async throws {
        let url = try await makeVideo(seconds: 2)
        var bright = try await MovieFile(url: url).makeClip()
        bright.nodes[0].saturation = 1
        var dark = bright
        dark.id = UUID()
        dark.nodes[0].exposure = -2
        for kind in TransitionKind.allCases {
            dark.transition = Transition(kind: kind, duration: 600)
            let project = Project(aspect: .horizontal, clips: [bright, dark])
            XCTAssertEqual(project.duration, 1800)
            let before = sample(try await frame(project, at: 500), 0.75, 0.75).g
            let middle = sample(try await frame(project, at: 900), 0.75, 0.75).g
            let after = sample(try await frame(project, at: 1300), 0.75, 0.75).g
            XCTAssertGreaterThan(before, after + 30, "\(kind)")
            switch kind {
            case .dissolve, .zoom:
                XCTAssertTrue(middle < before - 5 && middle > after + 5, "\(kind): \(before) \(middle) \(after)")
            case .black:
                XCTAssertLessThan(middle, 20, "середина перехода через чёрный")
            case .slide, .wipe: break
            }
        }
    }

    func testKeyframesMoveClip() async throws {
        let url = try await makeVideo(seconds: 2)
        var clip = try await MovieFile(url: url).makeClip()
        clip.addKeyframe(at: 0, Placement())
        clip.addKeyframe(at: 1100, Placement(scale: 0.5, x: 0.25))
        XCTAssertEqual(clip.placement(at: 550).scale, 0.75, accuracy: 0.001)
        clip.setPlacement(Placement(scale: 0.4, x: 0.25), at: 1105)
        XCTAssertEqual(clip.keyframes.count, 2, "рядом с ключом меняется он сам")
        let project = Project(aspect: .horizontal, clips: [clip])
        let first = sample(try await frame(project, at: 0), 0.1, 0.25)
        XCTAssertGreaterThan(first.r, 100)
        let last = sample(try await frame(project, at: 1140), 0.1, 0.25)
        XCTAssertLessThan(last.r + last.g + last.b, 12, "клип уехал вправо, слева чёрное")
    }

    func testTextAppearsOnlyInItsRange() async throws {
        let url = try await makeVideo(seconds: 2)
        let clip = try await MovieFile(url: url).makeClip()
        let text = TextItem(text: "██████", start: 600, duration: 400, x: 0.25, y: 0.25, size: 0.2, animation: .none)
        let project = Project(aspect: .horizontal, clips: [clip], texts: [text])
        let inside = sample(try await frame(project, at: 800), 0.25, 0.25)
        XCTAssertGreaterThan(min(inside.r, inside.g, inside.b), 230, "белый текст в левом верхнем квадрате: \(inside)")
        for time in [Int64(300), 1100] {
            let outside = sample(try await frame(project, at: time), 0.25, 0.25)
            XCTAssertLessThan(outside.g, 90, "вне диапазона текста нет: \(outside)")
        }
    }

    func testEffectsRender() async throws {
        let url = try await makeVideo(seconds: 1)
        var clip = try await MovieFile(url: url).makeClip()
        clip.effects = Effects(look: .mono, lookAmount: 1, blur: 0.3, sharpen: 0.3, vignette: 0.5, grain: 0.3)
        let image = try await frame(Project(aspect: .horizontal, clips: [clip]), at: 300)
        let red = sample(image, 0.3, 0.3)
        XCTAssertEqual(red.r, red.b, accuracy: 12, "чёрно-белый фильтр: \(red)")
        XCTAssertGreaterThan(red.r, 15, "картинка не должна стать чёрной")
        clip.effects = Effects()
        clip.blurredBackground = true
        let filled = sample(try await frame(Project(clips: [clip]), at: 300), 0.25, 0.05)
        XCTAssertGreaterThan(filled.r, 20, "вместо чёрных полей размытый фон: \(filled)")
    }

    func testExportSpeedMusicAndFades() async throws {
        let url = try await makeVideo(seconds: 1)
        var clip = try await MovieFile(url: url).makeClip()
        clip.speed = 0.5
        let wav = FileManager.default.temporaryDirectory.appendingPathComponent("song.wav")
        try? FileManager.default.removeItem(at: wav)
        try writeTone(to: wav, seconds: 10)
        var song = try await MusicItem.imported(from: wav, at: 300)
        XCTAssertEqual(song.title, "song")
        XCTAssertEqual(song.outPoint, 6000, accuracy: 5)
        song.volume = 1
        song.fadeOut = 300
        let project = Project(clips: [clip], music: [song])
        let result = try await Exporter().render(project)
        let length = try await AVURLAsset(url: result).load(.duration).seconds
        XCTAssertEqual(length, 2, accuracy: 0.1, "замедление вдвое, музыка обрезана по видео")
        let silence = try await loudness(result, 0.1, 0.4)
        let loud = try await loudness(result, 0.8, 1.3)
        let ending = try await loudness(result, 1.88, 1.97)
        XCTAssertLessThan(silence, 0.01)
        XCTAssertGreaterThan(loud, 0.1)
        XCTAssertLessThan(ending, loud * 0.4, "затухание")
    }

    // MARK: - Наложения

    /// Маленькая копия видео в правой верхней четверти кадра с 0,5 по 1,5 с.
    private func smallOverlay(_ source: Clip) -> Overlay {
        var clip = source
        clip.id = UUID()
        clip.inPoint = 0
        clip.outPoint = 600
        clip.fill = false
        clip.placement = Placement(scale: 0.5, x: 0.25, y: -0.25)
        return Overlay(clip: clip, start: 300)
    }

    func testOverlayDrawsOverMainVideo() async throws {
        let main = try await MovieFile(url: try await makeVideo(seconds: 2)).makeClip()
        var project = Project(aspect: .horizontal, clips: [main], overlays: [smallOverlay(main)])
        // В точке 0.6, 0.1 у основного видео зелёный, а у наложения красный.
        for time in [Int64(200), 1000] {
            let outside = sample(try await frame(project, at: time), 0.6, 0.1)
            XCTAssertGreaterThan(outside.g, outside.r + 50, "вне наложения видно основное видео: \(outside)")
        }
        let image = try await frame(project, at: 600)
        let red = sample(image, 0.6, 0.1)
        XCTAssertGreaterThan(red.r, red.g + 50, "наложение в правой верхней четверти: \(red)")
        let corner = sample(image, 0.9, 0.4)
        XCTAssertEqual(corner.r, corner.g, accuracy: 15, "правый нижний квадрат наложения серый: \(corner)")
        let below = sample(image, 0.25, 0.75)
        XCTAssertGreaterThan(below.b, below.r + 50, "вокруг наложения основное видео, а не чёрный: \(below)")

        project.overlays[0].fadeIn = 300
        let half = sample(try await frame(project, at: 460), 0.6, 0.1)
        XCTAssertTrue(half.r > 80 && half.r < red.r - 15, "половина появления: \(half)")

        // Второе наложение позже первого лежит выше.
        var dark = smallOverlay(main)
        dark.start = 500
        dark.clip.nodes[0].exposure = -3
        project.overlays = [dark, smallOverlay(main)]
        XCTAssertEqual(project.overlayLanes, [1, 0])
        let top = sample(try await frame(project, at: 600), 0.6, 0.1)
        XCTAssertLessThan(top.r, red.r - 60, "сверху тёмное: \(top)")
    }

    func testOverlayDuringTransitionAndCrop() async throws {
        let main = try await MovieFile(url: try await makeVideo(seconds: 1)).makeClip()
        var next = main
        next.id = UUID()
        next.nodes[0].exposure = -2
        next.transition = Transition(kind: .dissolve, duration: 300)
        var project = Project(aspect: .horizontal, clips: [main, next])
        let plain = sample(try await frame(project, at: 460), 0.25, 0.75)
        project.overlays = [smallOverlay(main)]
        let image = try await frame(project, at: 460)
        XCTAssertEqual(sample(image, 0.25, 0.75).b, plain.b, accuracy: 3, "переход под наложением не меняется")
        let red = sample(image, 0.6, 0.1)
        XCTAssertGreaterThan(red.r, red.g + 50, "наложение видно и во время перехода: \(red)")

        // «По форме кадра»: горизонтальное видео в 9:16 обрезается до вертикального окна.
        project = Project(clips: [main])
        let base = sample(try await frame(project, at: 400), 0.1, 0.4)
        var window = smallOverlay(main)
        window.clip.fill = true
        window.clip.placement = Placement(scale: 0.5)
        window.clip.nodes[0].exposure = -3
        project.overlays = [window]
        let cropped = try await frame(project, at: 400)
        XCTAssertEqual(sample(cropped, 0.1, 0.4).r, base.r, accuracy: 5, "за пределами окна основное видео")
        XCTAssertLessThan(sample(cropped, 0.3, 0.4).r, base.r - 60)
    }

    func testOverlayTimeline() async throws {
        let main = try await MovieFile(url: try await makeVideo(seconds: 2)).makeClip()
        // Встык на одном ряду, в проекте лежат в обратном порядке, у первого дробная скорость.
        var late = smallOverlay(main)
        late.clip.outPoint = 300
        late.start = 700
        var early = smallOverlay(main)
        early.clip.outPoint = 901
        early.clip.speed = 1.5
        early.start = 99
        var project = Project(clips: [main], overlays: [late, early])
        XCTAssertEqual(project.overlayLanes, [0, 0])
        let timeline = try await Timeline.build(project)
        let track = try XCTUnwrap(timeline.composition.track(withTrackID: 1000))
        let targets = track.segments.filter { !$0.isEmpty }.map(\.timeMapping.target)
        XCTAssertEqual(targets.map { ticks($0.start.seconds) }, [99, 700])
        XCTAssertEqual(targets.map { ticks($0.duration.seconds) }, [601, 300])

        // Наложение длиннее видео не удлиняет ролик.
        var long = smallOverlay(main)
        long.clip.outPoint = 1200
        long.clip.speed = 0.7
        long.start = 901
        project.overlays = [long]
        XCTAssertGreaterThan(project.contentEnd, project.duration)
        let cut = try await Timeline.build(project)
        XCTAssertLessThanOrEqual(ticks(cut.composition.duration.seconds), project.duration)

        // От замедленного наложения в кадр попадает меньше тика: оно пропускается, а не ломает ролик.
        long.clip.speed = 0.25
        long.start = project.duration - 1
        project.overlays = [long]
        let tail = try await Timeline.build(project)
        XCTAssertNil(tail.composition.track(withTrackID: 1000))
        let last = try XCTUnwrap(tail.videoComposition.instructions.last as? RenderInstruction)
        XCTAssertTrue(last.overlays.isEmpty)

        // Обрезка краёв: противоположный край остаётся на месте.
        var clip = main
        clip.inPoint = 200
        clip.outPoint = 800
        clip.speed = 2
        var item = Overlay(clip: clip, start: 300)
        item.trimStart(to: 400)
        XCTAssertEqual([item.start, item.clip.inPoint, item.end], [400, 400, 600])
        item.trimStart(to: 0)
        XCTAssertEqual([item.start, item.clip.inPoint, item.end], [200, 0, 600], "не раньше начала файла")
        item.trimStart(to: 5000)
        XCTAssertEqual([item.clip.outPoint - item.clip.inPoint, item.end], [ProjectStore.minClip, 600])
        item.trimEnd(to: 100_000)
        XCTAssertEqual(item.clip.outPoint, clip.sourceDuration)
    }

    func testOverlaySoundIsExported() async throws {
        let main = try await MovieFile(url: try await makeVideo(seconds: 1)).makeClip()
        let loud = try await MovieFile(url: try await addTone(to: try await makeVideo(seconds: 1))).makeClip()
        let project = Project(aspect: .horizontal, clips: [main], overlays: [smallOverlay(loud)])
        let result = try await Exporter().render(project)
        let length = try await AVURLAsset(url: result).load(.duration).seconds
        XCTAssertEqual(length, 1, accuracy: 0.1)
        let before = try await loudness(result, 0.1, 0.4)
        let during = try await loudness(result, 0.65, 0.95)
        XCTAssertLessThan(before, 0.01)
        XCTAssertGreaterThan(during, 0.1)
    }

    func testStoreOverlays() async throws {
        // Сначала хранилище: при открытии оно удаляет файлы, которых нет в сохранённом проекте.
        let store = ProjectStore()
        let main = try await MovieFile(url: try await makeVideo(seconds: 2)).makeClip()
        let file = try await makeVideo(seconds: 2)
        for old in store.project.clips { store.delete(old.id) }
        store.add([main])
        let overlay = store.project.makeOverlay(try await MovieFile(url: file).makeClip(), at: 9000)
        XCTAssertEqual([overlay.start, overlay.end], [store.project.duration - 600, store.project.duration], "не дальше конца видео")
        store.edit { $0.overlays = [overlay] }
        store.update(overlay.id) { $0.volume = 0.5 }
        XCTAssertEqual(store.project.overlays[0].clip.volume, 0.5)

        store.split(overlay.id, at: overlay.start - 10)
        XCTAssertEqual(store.project.overlays.count, 1, "курсор вне наложения")
        store.split(overlay.id, at: overlay.start + 200)
        XCTAssertEqual(store.project.overlays.map(\.start), [overlay.start, overlay.start + 200])
        XCTAssertEqual(store.project.overlays.last?.end, overlay.end)
        XCTAssertEqual(store.project.clips.count, 1, "основная дорожка не режется")

        let reopened = ProjectStore()
        XCTAssertEqual(reopened.project, store.project, "наложения должны пережить перезапуск")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "файл наложения не должен считаться лишним")

        store.delete(overlay.id)
        XCTAssertEqual(store.project.overlays.count, 1)
        store.undo()
        XCTAssertEqual(store.project.overlays.count, 2)
        store.edit { $0.overlays = [] }
    }

    /// Пока палец двигается без остановки, предпросмотр должен обновляться.
    func testPreviewFollowsGesture() async throws {
        let clip = try await MovieFile(url: try await makeVideo(seconds: 1)).makeClip()
        var project = Project(clips: [clip])
        let model = PlayerModel()
        model.load(project) { XCTFail($0) }
        for _ in 0..<500 where model.player.currentItem == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let item = try XCTUnwrap(model.player.currentItem)
        var shown = 0.0
        for step in 1...300 where shown == 0 {
            project.clips[0].nodes[0].exposure = Double(step) / 300
            model.load(project) { XCTFail($0) }
            try await Task.sleep(nanoseconds: 15_000_000)
            let instruction = item.videoComposition?.instructions.first as? RenderInstruction
            shown = instruction?.layer.clip.nodes[0].exposure ?? 0
        }
        XCTAssertGreaterThan(shown, 0)
        XCTAssertTrue(model.player.currentItem === item, "цвет не должен заменять сам ролик")
    }

    func testPlayAndPause() async throws {
        var clip = try await MovieFile(url: try await makeVideo(seconds: 3)).makeClip()
        clip.speed = 0.25   // 12 секунд: ролик точно не кончится сам
        let project = Project(clips: [clip])
        let model = PlayerModel()
        func wait(_ done: () -> Bool) async throws {
            for _ in 0..<500 where !done() { try await Task.sleep(nanoseconds: 10_000_000) }
        }
        model.load(project) { XCTFail($0) }
        try await wait { model.player.currentItem != nil }
        model.togglePlay(duration: project.duration)
        try await wait { model.time > 0 }
        XCTAssertTrue(model.isPlaying)
        model.togglePlay(duration: project.duration)
        try await wait { !model.isPlaying }
        XCTAssertFalse(model.isPlaying)
        XCTAssertGreaterThan(model.time, 0)
        XCTAssertLessThan(model.time, project.duration, "остановлено паузой, а не концом ролика")
    }

    func testCaptionGrouping() {
        let words: [Captioner.Word] = [
            .init("Привет,", 0, 0.4), .init("это", 0.4, 0.2), .init("новый", 0.6, 0.3), .init("ролик.", 0.9, 0.4),
            .init("Поехали", 1.4, 0.5), .init("дальше", 3, 0.5)
        ]
        let lines = Captioner.group(words, limit: ticks(3.3))
        XCTAssertEqual(lines.map(\.text), ["Привет, это новый ролик.", "Поехали", "дальше"])
        for (a, b) in zip(lines, lines.dropFirst()) { XCTAssertLessThanOrEqual(a.end, b.start) }
        XCTAssertEqual(lines.last?.end, ticks(3.3), "не дальше конца видео")
    }

    // MARK: - Проекты

    /// Проект версии 0.1 переезжает в список вместе со своими видео.
    func testLegacyProjectIsAdopted() async throws {
        _ = ProjectStore()   // уборка файлов сейчас, а не после создания видео
        let url = try await makeVideo(seconds: 1)
        var old = Project(clips: [try await MovieFile(url: url).makeClip()])
        old.schemaVersion = 4
        try JSONEncoder().encode(old).write(to: ProjectStore.legacyURL)

        let store = ProjectStore()
        defer { store.deleteProject(store.currentID) }
        let count = store.projects.count
        XCTAssertEqual(store.project.clips, old.clips)
        XCTAssertEqual(store.projects.first { $0.id == store.currentID }?.name, "Мой проект")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ProjectStore.legacyURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "видео на месте")

        let again = ProjectStore()
        XCTAssertEqual(again.currentID, store.currentID)
        XCTAssertEqual(again.projects.count, count, "второй раз не переносится")

        // Испорченный файл откладывается, видео никто не трогает.
        try Data("{".utf8).write(to: ProjectStore.legacyURL)
        let stray = try await makeVideo(seconds: 1)
        let third = ProjectStore()
        XCTAssertNotNil(third.errorMessage)
        XCTAssertEqual(third.projects.count, count)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stray.path), "вдруг оно из непрочитанного проекта")
        for name in try FileManager.default.contentsOfDirectory(atPath: ProjectStore.documents.path) where name.hasPrefix("project-") {
            try FileManager.default.removeItem(at: ProjectStore.documents.appendingPathComponent(name))
        }
    }

    func testSeveralProjects() async throws {
        let store = ProjectStore()
        let home = store.currentID
        let urls = [try await makeVideo(seconds: 1), try await makeVideo(seconds: 1), try await makeVideo(seconds: 1)]
        var clips: [Clip] = []
        for url in urls { clips.append(try await MovieFile(url: url).makeClip()) }

        store.createProject()
        let first = store.currentID
        XCTAssertFalse(store.projects.contains { $0.id == first }, "пустой проект в списке не появляется")
        store.add([clips[0]])
        store.renameProject(first, to: "  Свадьба ")
        store.createProject()
        let second = store.currentID
        XCTAssertFalse(store.canUndo, "отмена не переходит между проектами")
        store.add([clips[1]])
        XCTAssertEqual(store.projects.prefix(2).map(\.id), [second, first])
        XCTAssertEqual(store.projects[1].name, "Свадьба")

        // Долгий импорт закончился, когда открыт уже другой проект.
        store.add([clips[2]], to: first)
        XCTAssertEqual(store.project.clips.map(\.id), [clips[1].id])
        store.open(first)
        XCTAssertEqual(store.project.clips.map(\.id), [clips[0].id, clips[2].id])
        store.update(clips[0].id) { $0.volume = 0.3 }
        store.checkpoint()
        store.renameProject(first, to: "Другое имя")
        store.undo()
        XCTAssertEqual(store.projects.first { $0.id == first }?.name, "Другое имя", "отмена не меняет название")

        // Перезапуск: видео остальных проектов не считаются лишними.
        let reopened = ProjectStore()
        XCTAssertEqual(reopened.currentID, first)
        for url in urls { XCTAssertTrue(FileManager.default.fileExists(atPath: url.path)) }
        reopened.duplicateProject(first)
        let copy = try XCTUnwrap(reopened.projects.first { $0.name == "Другое имя копия" })
        XCTAssertEqual(copy.duration, reopened.project.duration)
        for id in [copy.id, first, second] { reopened.deleteProject(id) }
        XCTAssertNotEqual(reopened.currentID, first)
        _ = ProjectStore()
        for url in urls { XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "видео удалённых проектов убраны") }
        store.open(home)
    }

    // MARK: - Кривая скорости

    func testSpeedCurveMath() {
        var clip = Clip(fileName: "a", sourceDuration: 6000, inPoint: 600, outPoint: 4200)
        clip.ramp = [SpeedPoint(time: 600, speed: 2), SpeedPoint(time: 4200, speed: 2)]
        XCTAssertEqual(clip.duration, 1800, "ровная кривая — обычная скорость")
        for preset in RampPreset.allCases {
            clip.ramp = preset.points(for: clip)
            let pieces = clip.pieces(until: clip.outPoint)
            XCTAssertEqual(pieces.first?.source.lowerBound, clip.inPoint)
            XCTAssertEqual(pieces.last?.source.upperBound, clip.outPoint)
            XCTAssertEqual(pieces.last?.offset.upperBound, clip.duration, "\(preset): куски в сумме дают длину клипа")
            for (a, b) in zip(pieces, pieces.dropFirst()) {
                XCTAssertEqual(a.source.upperBound, b.source.lowerBound)
                XCTAssertEqual(a.offset.upperBound, b.offset.lowerBound)
            }
            // Туда и обратно, без шагов назад.
            var last = clip.inPoint - 1
            for offset in stride(from: Int64(0), through: clip.duration, by: 50) {
                let source = clip.sourceTime(at: offset)
                XCTAssertGreaterThan(source, last)
                XCTAssertEqual(clip.offset(of: source), offset, accuracy: 6)
                last = source
            }
            XCTAssertEqual(clip.sourceTime(at: clip.duration), clip.outPoint, accuracy: 6)
            // Разрез не меняет общую длину, обрезка края не сдвигает противоположный.
            if let (left, right) = clip.halves(at: clip.duration / 3) {
                XCTAssertEqual(left.duration + right.duration, clip.duration, accuracy: 1)
            } else { XCTFail("клип должен резаться") }
            var item = Overlay(clip: clip, start: 1000)
            let end = item.end
            item.trimStart(to: 1200)
            XCTAssertEqual(item.start, 1200, accuracy: 6)
            XCTAssertEqual(item.end, end, accuracy: 6)
        }
    }

    func testSpeedCurveRendersAndSounds() async throws {
        // Яркость кадра говорит, какой это момент исходника.
        let video = try await makeVideo(seconds: 2) { base, stride, frame in
            for y in 0..<360 { for x in 0..<(640 * 4) { base[y * stride + x] = UInt8(20 + frame * 3) } }
        }
        var clip = try await MovieFile(url: try await addTone(to: video)).makeClip()
        clip.ramp = RampPreset.slowMiddle.points(for: clip)
        let project = Project(aspect: .horizontal, clips: [clip])
        for share in [0.1, 0.3, 0.5, 0.7, 0.9] {
            let time = Int64(Double(project.duration) * share)
            let expected = 20 + Double(clip.sourceTime(at: time) / 20) * 3
            let shown = signal(try await frame(project, at: time), 0.5, 0.5).g
            XCTAssertEqual(shown, expected, accuracy: 8, "доля \(share)")
        }
        let result = try await Exporter().render(project)
        let length = try await AVURLAsset(url: result).load(.duration).seconds
        XCTAssertEqual(length, seconds(project.duration), accuracy: 0.1)
        try await checkSound(in: result, length: seconds(project.duration))

        // Готовый файл со сжатым звуком (AAC, как у айфона) сам служит исходником.
        let copy = ProjectStore.mediaDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
        try FileManager.default.copyItem(at: result, to: copy)
        var compressed = try await MovieFile(url: copy).makeClip()
        compressed.speed = 0.5
        let sound = try await RampSound.shared.file(for: compressed, length: compressed.duration)
        try await checkSound(in: sound, length: seconds(compressed.duration))
    }

    /// Соседние клипы и наложение с разной скоростью: звук не прерывается на стыках и доходит до конца.
    func testSpeedKeepsSound() async throws {
        let clip = try await MovieFile(url: try await addTone(to: try await makeVideo(seconds: 2))).makeClip()
        let clips = [1.0, 2, 0.5, 3, 0.25].map { speed in
            var copy = clip
            copy.id = UUID()
            copy.speed = speed
            copy.outPoint = 600
            return copy
        }
        try await checkSound(Project(aspect: .horizontal, clips: clips))
        var quiet = clip
        quiet.volume = 0
        var item = Overlay(clip: clip, start: 0)
        item.clip.id = UUID()
        // Наложение длиннее основного видео и обрезается по нему.
        item.clip.ramp = [SpeedPoint(time: 0, speed: 0.4), SpeedPoint(time: clip.outPoint, speed: 1)]
        XCTAssertGreaterThan(item.clip.duration, clip.duration)
        try await checkSound(Project(aspect: .horizontal, clips: [quiet], overlays: [item]))
    }

    /// Собирает только звук проекта (это быстро) и проверяет длину и отсутствие провалов.
    private func checkSound(_ project: Project, line: UInt = #line) async throws {
        let timeline = try await Timeline.build(project)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).m4a")
        let session = try XCTUnwrap(AVAssetExportSession(asset: timeline.composition, presetName: AVAssetExportPresetAppleM4A))
        session.audioMix = timeline.audioMix
        session.outputURL = url
        session.outputFileType = .m4a
        await session.export()
        XCTAssertEqual(session.status, .completed, "\(String(describing: session.error))", line: line)
        try await checkSound(in: url, length: seconds(project.duration), line: line)
    }

    private func checkSound(in url: URL, length: Double, line: UInt = #line) async throws {
        var place = 0.0
        while place < length - 0.1 {
            let level = try await loudness(url, place, place + 0.1)
            XCTAssertGreaterThan(level, 0.1, "звук пропал на \(place) с из \(length)", line: line)
            place += 0.1
        }
    }

    /// Высота тона не меняется вместе со скоростью, на обычной скорости звук остаётся прежним.
    func testTimeStretch() {
        let tone = (0..<96000).map { 0.3 * sin(Float($0) * 0.0576) }   // 440 Гц
        for speed in [0.1, 0.5, 1, 1.7, 4, 10] {
            let length = Int(min(48000, 90000 / speed))
            let result = TimeStretch.stretch([tone, tone], length: length) { Double($0) * speed }
            XCTAssertEqual(result.map(\.count), [length, length])
            let part = Array(result[0][2048..<(length - 2048)])
            let crossings = zip(part, part.dropFirst()).filter { ($0 < 0) != ($1 < 0) }.count
            XCTAssertEqual(Double(crossings) / 2 / Double(part.count) * 48000, 440, accuracy: 12, "скорость \(speed)")
            for start in stride(from: 0, to: part.count - 960, by: 960) {
                let level = part[start..<(start + 960)].reduce(0) { max($0, abs($1)) }
                XCTAssertGreaterThan(level, 0.2, "провал, скорость \(speed), отсчёт \(start)")
            }
            if speed == 1 { for index in 2048..<4096 { XCTAssertEqual(result[0][index], tone[index], accuracy: 0.001) } }
        }
        XCTAssertEqual(TimeStretch.stretch([[], []], length: 10) { Double($0) }.map(\.count), [10, 10])
    }

    // MARK: - Плагины

    private static let wipe = """
    // Author: Kadr
    // License: MIT
    // Description: верх показывает новый клип, низ — прежний
    // @range(0, 1) Граница
    uniform float edge; // = 0.5
    uniform vec2 shift; // = vec2(0.0)
    const int STEPS = 2;
    float height(in vec2 p, out float other);
    float height(in vec2 p, out float other) { other = 1.0 - p.t; return p.y; }
    vec4 transition(vec2 uv) {
      float other;
      float edge = height(uv, other) > edge ? 1.0 : 0.0;
      vec4 total = vec4(0.0);
      for (int i = 0; i < STEPS; i++) {
        total += mix(getFromColor(uv), getToColor(uv + shift), edge) / float(STEPS);
      }
      return total;
    }
    """
    private static let negative = """
    /*{ "CREDIT": "by Kadr", "INPUTS": [
        { "NAME": "inputImage", "TYPE": "image" },
        { "NAME": "level", "TYPE": "float", "MIN": 0, "MAX": 1, "DEFAULT": 1 },
        { "NAME": "flip", "TYPE": "bool", "DEFAULT": true },
        { "NAME": "tone", "TYPE": "color", "DEFAULT": [1, 1, 1, 1] }
    ] }*/
    void main() {
        vec2 place = isf_FragNormCoord;
        if (flip) place.y = 1.0 - place.y;
        vec4 color = IMG_NORM_PIXEL(inputImage, place);
        gl_FragColor = vec4(mix(color.rgb, 1.0 - color.rgb, level) * tone.rgb, color.a);
    }
    """

    func testShaderParsing() throws {
        let transition = try ShaderPlugin(source: Self.wipe)
        XCTAssertEqual(transition.kind, .transition)
        XCTAssertEqual([transition.author, transition.license], ["Kadr", "MIT"])
        XCTAssertEqual(transition.parameters.map(\.name), ["edge", "shift"])
        XCTAssertEqual(transition.parameters[0].title, "Граница")
        XCTAssertEqual(transition.parameters.map(\.initial), [[0.5], [0, 0]])
        let effect = try ShaderPlugin(source: Self.negative)
        XCTAssertEqual(effect.kind, .effect)
        XCTAssertEqual(effect.parameters.map(\.look), [.slider, .toggle, .color])
        XCTAssertThrowsError(try ShaderPlugin(source: "void main() {}")) { XCTAssertEqual($0 as? ShaderPlugin.Failure, .unknown) }
        XCTAssertThrowsError(try ShaderPlugin(source: "uniform sampler2D map;\nvec4 transition(vec2 uv) { return vec4(1.0); }")) {
            XCTAssertEqual($0 as? ShaderPlugin.Failure, .extraImage)
        }
    }

    func testPluginsRender() async throws {
        print("Metal: \(ShaderEngine.shared.device?.name ?? "нет")")
        try XCTSkipIf(ShaderEngine.shared.device == nil, "в этом симуляторе нет Metal")
        let library = PluginLibrary()
        let wipe = try await library.install(Self.wipe, id: "test-wipe", title: "Wipe")
        let negative = try await library.install(Self.negative, id: "test-negative", title: "Negative")
        defer { library.remove(wipe.id); library.remove(negative.id) }

        let bright = try await MovieFile(url: try await makeVideo(seconds: 1)).makeClip()
        var dark = bright
        dark.id = UUID()
        dark.nodes[0].exposure = -2
        dark.transition = Transition(duration: 300, plugin: PluginUse(plugin: wipe.id, title: "Wipe"))
        var project = Project(aspect: .horizontal, clips: [bright, dark])
        let plain = try await frame(Project(aspect: .horizontal, clips: [bright]), at: 300)
        let middle = try await frame(project, at: 450)
        let top = sample(middle, 0.25, 0.25), bottom = sample(middle, 0.25, 0.75)
        XCTAssertTrue(top.r > top.b && top.r < sample(plain, 0.25, 0.25).r - 60, "вверху новый, тёмный клип, красный слева: \(top)")
        let expected = sample(plain, 0.25, 0.75)
        XCTAssertEqual(bottom.b, expected.b, accuracy: 5, "внизу прежний клип без изменений")
        XCTAssertEqual(bottom.r, expected.r, accuracy: 5)
        project.clips[1].transition?.plugin?.values = ["edge": [1]]
        let lowered = sample(try await frame(project, at: 450), 0.25, 0.25)
        XCTAssertGreaterThan(lowered.r, top.r + 60, "настройка действует: весь кадр прежний")

        var clip = bright
        clip.plugins = [PluginUse(plugin: negative.id, title: "Negative")]
        let turned = signal(try await frame(Project(aspect: .horizontal, clips: [clip]), at: 300), 0.25, 0.25)
        XCTAssertTrue(turned.r > 180 && turned.b < 90, "перевёрнутый негатив синего: \(turned)")
        clip.plugins[0].amount = 0
        let off = signal(try await frame(Project(aspect: .horizontal, clips: [clip]), at: 300), 0.25, 0.25)
        XCTAssertEqual(off.r, signal(plain, 0.25, 0.25).r, accuracy: 3)
        clip.plugins = [PluginUse(plugin: "missing", title: "Нет такого")]
        let without = signal(try await frame(Project(aspect: .horizontal, clips: [clip]), at: 300), 0.25, 0.25)
        XCTAssertEqual(without.r, signal(plain, 0.25, 0.25).r, accuracy: 3, "удалённый плагин ничего не ломает")

        let again = PluginLibrary()
        XCTAssertTrue(again.has(wipe.id) && again.has(negative.id), "плагины переживают перезапуск")
    }

    /// Каталог в приложении читается, а его плагины собираются на этом Metal. Берём каждый двадцатый.
    func testCatalogSample() async throws {
        let catalog = PluginLibrary.catalog
        XCTAssertGreaterThan(catalog.count, 100)
        XCTAssertEqual(Set(catalog.map(\.id)).count, catalog.count, "номера не повторяются")
        try XCTSkipIf(ShaderEngine.shared.device == nil, "в этом симуляторе нет Metal")
        var failed: [String] = []
        for item in stride(from: 0, to: catalog.count, by: 20).map({ catalog[$0] }) {
            let data = try await download(try XCTUnwrap(item.url))
            do { _ = try ShaderEngine.shared.compile(String(decoding: data, as: UTF8.self)) } catch { failed.append("\(item.name): \(error.localizedDescription)") }
        }
        XCTAssertEqual(failed, [])
    }

    /// GitHub иногда отвечает ошибкой вместо файла: это не повод считать плагин негодным.
    private func download(_ url: URL) async throws -> Data {
        var status = 0
        for attempt in 1...4 {
            if let (data, response) = try? await URLSession.shared.data(from: url) {
                status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status == 200 { return data }
            }
            try await Task.sleep(nanoseconds: UInt64(attempt) * 5_000_000_000)
        }
        throw EditorError.plugin("каталог не ответил, код \(status): \(url.lastPathComponent)")
    }

    /// Последним: готовит проект, который откроет UI-тест.
    func testZPrepareDemoProject() async throws {
        let vertical = try await addTone(to: try await makeVideo(
            transform: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 360, ty: 0), seconds: 2))
        let horizontal = try await makeVideo(seconds: 3)
        var first = try await MovieFile(url: vertical).makeClip()
        first.markers = [Marker(time: 0, text: "Проверка маркера")]
        let wav = FileManager.default.temporaryDirectory.appendingPathComponent("Demo song.wav")
        try? FileManager.default.removeItem(at: wav)
        try writeTone(to: wav, seconds: 3)
        let second = try await MovieFile(url: horizontal).makeClip()
        var project = Project(clips: [first, second], music: [try await MusicItem.imported(from: wav, at: 600)])
        var small = second
        small.id = UUID()
        small.outPoint = 1200
        small.effects.look = .mono
        project.overlays = [project.makeOverlay(small, at: 1500)]
        // Файл версии 0.1: при запуске приложение перенесёт его в список проектов.
        try JSONEncoder().encode(project).write(to: ProjectStore.legacyURL)
    }

    /// Настоящий файл: разбор читает и картинку, и звук, а второй раз берёт готовое.
    func testFootageReading() async throws {
        _ = ProjectStore()
        let url = try await addTone(to: try await makeVideo(
            transform: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 360, ty: 0), seconds: 4))
        var steps: [Double] = []
        var footage = try await FootageReader.look(url, Span(from: 0, to: 4), step: 0.5, target: 3) { steps.append($0) }
        _ = try await FootageReader.hear(url, &footage)
        XCTAssertEqual([footage.width, footage.height], [360, 640], "размер после поворота")
        XCTAssertTrue(footage.listened && footage.hasSound)
        XCTAssertEqual(footage.pieces.map(\.shot), [0], "\(footage.pieces)")
        XCTAssertEqual(try XCTUnwrap(footage.pieces.last).to, 4, accuracy: 0.1)
        // Файл без звука — это тишина, а не ошибка.
        let silent = try await makeVideo(seconds: 1)
        var quiet = try await FootageReader.look(silent, Span(from: 0, to: 1), step: 0.5, target: 3) { _ in }
        _ = try await FootageReader.hear(silent, &quiet)
        XCTAssertTrue(quiet.listened && !quiet.hasSound)
        XCTAssertGreaterThan(steps.count, 4)
        Library.write(footage, url.lastPathComponent)
        XCTAssertEqual(Library.read(Footage.self, url.lastPathComponent), footage)
        let clip = try await MovieFile(url: url).makeClip()
        XCTAssertEqual(Library.load(for: Project(clips: [clip]), language: "ru-RU").footage.count, 1)
    }

    /// Листы с кадрами: рисуются из настоящего файла, второй раз берутся готовые, номера переживают перезапуск.
    func testSheets() async throws {
        _ = ProjectStore()
        let clip = try await MovieFile(url: try await makeVideo(seconds: 4)).makeClip(), id = UUID()
        let project = Project(clips: [clip])
        var footage = Footage(covered: Span(from: 0, to: 4), first: 0, width: 640, height: 360)
        footage.pieces = (0..<4).map { Piece(from: Double($0), to: Double($0 + 1), shot: $0, blurred: false, light: 0.5, pan: 0) }
        Library.write(footage, clip.fileName)
        defer {
            for file in [clip.fileName, "sheets"] { try? FileManager.default.removeItem(at: Library.url(file)) }
        }
        var steps = 0
        let pages = try await Sheet.make(project, id, language: "ru-RU") { _ in steps += 1 }
        XCTAssertEqual([pages.count, steps], [1, 4])
        let image = try XCTUnwrap(UIImage(contentsOfFile: XCTUnwrap(pages.first).path)?.cgImage)
        XCTAssertEqual([image.width, image.height], [356 * 4, 664], "один ряд")
        // Под полосой с номером — картинка, а не пустое место.
        let middle = sample(image, 0.125, 0.55)
        XCTAssertGreaterThan(middle.r + middle.g + middle.b, 60)
        let again = try await Sheet.make(project, id, language: "ru-RU") { _ in steps += 1 }
        XCTAssertEqual(again, pages)
        XCTAssertEqual(steps, 4, "готовые листы заново не рисуются")
        XCTAssertEqual(Sheet.saved(id)?.cells.map(\.time), [0.5, 1.5, 2.5, 3.5])
        XCTAssertNil(Sheet.saved(UUID()), "листы другого проекта не годятся")

        // Клип подрезали, пока ответ был у Claude: новые номера прежних не стирают, по коду находятся и те и другие.
        let first = try XCTUnwrap(Sheet.saved(id))
        let second = Sheet.remember(Array(first.cells.dropFirst()), for: id, .vertical)
        XCTAssertNotEqual(first.code, second.code)
        XCTAssertEqual(Sheet.saved(id)?.cells.count, 3)
        XCTAssertEqual(Sheet.pages(second), [], "листов к ним нет")
        XCTAssertEqual(Sheet.find(first.code)?.cells, first.cells)
        XCTAssertEqual(Sheet.find(first.code).map(Sheet.pages), pages)
        XCTAssertEqual(Sheet.remember(first.cells, for: id, .vertical).code, first.code, "те же кадры — тот же код")
        for (aspect, count) in [(Aspect.vertical, 5), (.vertical, 96), (.horizontal, 96)] {
            let layout = Sheet.Layout(aspect, count: count)
            XCTAssertLessThanOrEqual(max(layout.width, CGFloat(layout.rows) * layout.row), 2000)
            XCTAssertLessThanOrEqual((min(count, Sheet.limit) + layout.count - 1) / layout.count, 4)
        }
    }

    // MARK: - Помощники

    private func frame(_ project: Project, at time: Int64) async throws -> CGImage {
        let timeline = try await Timeline.build(project)
        let generator = AVAssetImageGenerator(asset: timeline.composition)
        generator.videoComposition = timeline.videoComposition
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return try await generator.image(at: cmTime(time)).image
    }

    /// Средняя громкость (RMS) куска файла.
    private func loudness(_ url: URL, _ from: Double, _ to: Double) async throws -> Double {
        let asset = AVURLAsset(url: url)
        let track = try await asset.loadTracks(withMediaType: .audio)[0]
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: cmTime(ticks(from)), end: cmTime(ticks(to)))
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false
        ])
        reader.add(output)
        reader.startReading()
        var sum = 0.0, count = 0.0
        while let buffer = output.copyNextSampleBuffer(), let block = CMSampleBufferGetDataBuffer(buffer) {
            var data = [Int16](repeating: 0, count: CMBlockBufferGetDataLength(block) / 2)
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: data.count * 2, destination: &data)
            for value in data { sum += pow(Double(value) / 32768, 2) }
            count += Double(data.count)
        }
        return count > 0 ? (sum / count).squareRoot() : 0
    }

    /// Цвет точки, координаты 0...1 от левого верхнего угла.
    private func sample(_ image: CGImage, _ x: Double, _ y: Double, in space: CGColorSpace? = nil) -> RGB {
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: space ?? CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let w = Double(image.width), h = Double(image.height)
        context.draw(image, in: CGRect(x: -x * w, y: -(1 - y) * h, width: w, height: h))
        return (Double(pixel[0]), Double(pixel[1]), Double(pixel[2]))
    }

    /// Записанное в кадре число, без перевода в sRGB.
    private func signal(_ image: CGImage, _ x: Double, _ y: Double) -> RGB {
        sample(image, x, y, in: image.colorSpace)
    }

    /// Четыре цветных квадрата: красный, зелёный / синий, серый.
    private func makeVideo(transform: CGAffineTransform = .identity, seconds: Int, hlg: Bool = false,
                           draw: ((UnsafeMutablePointer<UInt8>, Int, Int) -> Void)? = nil) async throws -> URL {
        let width = 640, height = 360
        let url = ProjectStore.mediaDirectory.appendingPathComponent("\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: hlg ? AVVideoCodecType.hevc : .h264,
            AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: hlg ? AVVideoColorPrimaries_ITU_R_2020 : AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: hlg ? AVVideoTransferFunction_ITU_R_2100_HLG : AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: hlg ? AVVideoYCbCrMatrix_ITU_R_2020 : AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        ])
        input.transform = transform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        var created: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &created)
        let buffer = try XCTUnwrap(created)
        if hlg {
            // Числа уже в HLG: с этими тегами кодировщик их не пересчитывает.
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_2100_HLG, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let colors: [[UInt8]] = hlg
            ? [64, 192, 230, 128].map { [$0, $0, $0, 255] }
            : [[40, 40, 200, 255], [40, 180, 40, 255], [200, 60, 40, 255], [128, 128, 128, 255]]
        for y in 0..<height {
            for x in 0..<width {
                let color = colors[(y < height / 2 ? 0 : 2) + (x < width / 2 ? 0 : 1)]
                for c in 0..<4 { base[y * stride + x * 4 + c] = color[c] }
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])

        for index in 0..<(seconds * 30) {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 5_000_000) }
            var frame = buffer
            if let draw {
                // Кодировщик может ещё держать прошлый кадр, поэтому каждый рисуется в новый буфер.
                var fresh: CVPixelBuffer?
                CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &fresh)
                frame = try XCTUnwrap(fresh)
                CVPixelBufferLockBaseAddress(frame, [])
                draw(CVPixelBufferGetBaseAddress(frame)!.assumingMemoryBound(to: UInt8.self), CVPixelBufferGetBytesPerRow(frame), index)
                CVPixelBufferUnlockBaseAddress(frame, [])
            }
            XCTAssertTrue(adaptor.append(frame, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: 30)))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(seconds), timescale: 1))
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, "\(String(describing: writer.error))")
        return url
    }

    private func addTone(to video: URL) async throws -> URL {
        let source = AVURLAsset(url: video)
        let duration = try await source.load(.duration)
        let wav = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        try writeTone(to: wav, seconds: duration.seconds)

        let composition = AVMutableComposition()
        let range = CMTimeRange(start: .zero, duration: duration)
        let videoTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!
        let sourceVideo = try await source.loadTracks(withMediaType: .video)[0]
        try videoTrack.insertTimeRange(range, of: sourceVideo, at: .zero)
        videoTrack.preferredTransform = try await sourceVideo.load(.preferredTransform)
        let audioTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!
        let tone = AVURLAsset(url: wav)
        try audioTrack.insertTimeRange(range, of: try await tone.loadTracks(withMediaType: .audio)[0], at: .zero)

        let url = ProjectStore.mediaDirectory.appendingPathComponent("\(UUID().uuidString).mov")
        let session = try XCTUnwrap(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough))
        session.outputURL = url
        session.outputFileType = .mov
        await session.export()
        XCTAssertEqual(session.status, .completed, "\(String(describing: session.error))")
        return url
    }

    private func writeTone(to url: URL, seconds: Double) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
        let frames = AVAudioFrameCount(seconds * 44100)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for i in 0..<Int(frames) { buffer.floatChannelData![0][i] = 0.3 * sin(Float(i) * 0.0627) }
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false
        ])
        try file.write(from: buffer)
    }
}
