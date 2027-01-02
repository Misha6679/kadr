import Foundation

/// Команды, которыми чат меняет проект. Всё, что пришло снаружи, проверяется здесь; сеть и экран сюда не входят.
enum EditorCommands {
    struct Outcome {
        /// Что ответить модели.
        var reply: [String: Any]
        /// Что показать пользователю.
        var note: String
        /// Участок таймлайна, где видна правка.
        var focus: Range<Int64>?
    }

    /// library — разборы исходников, нужны только автомонтажу.
    static func run(_ name: String, _ input: [String: Any], on project: inout Project, library: Library = Library()) throws -> Outcome {
        let args = Arguments(input)
        // Меняем копию: ошибка посередине команды не оставит проект наполовину изменённым.
        var draft = project
        let outcome: Outcome
        do {
            switch name {
            case "set_project": outcome = try setProject(args, &draft)
            case "update_clip": outcome = try updateClip(args, &draft)
            case "split_clip": outcome = try split(args, &draft)
            case "move_clip": outcome = try move(args, &draft)
            case "delete_items": outcome = try delete(args, &draft)
            case "set_keyframes": outcome = try setKeyframes(args, &draft)
            case "add_text": outcome = try addText(args, &draft)
            case "update_text": outcome = try updateText(args, &draft)
            case "update_music": outcome = try updateMusic(args, &draft)
            case "add_color_node": outcome = try addNode(args, &draft)
            case "set_color": outcome = try setColor(args, &draft)
            case "build_montage": outcome = try buildMontage(args, &draft, library)
            default: throw ChatError.message("Unknown tool \(name)")
            }
        } catch ChatError.unchanged {
            try args.checkUnknown()   // менять нечего, потому что в названии поля опечатка
            throw ChatError.unchanged
        }
        try args.checkUnknown()
        project = draft
        return outcome
    }

    // MARK: - Проект

    private static func setProject(_ args: Arguments, _ project: inout Project) throws -> Outcome {
        var parts: [String] = []
        if let aspect = try args.choice("aspect", Aspect.self) {
            if aspect != project.aspect {
                project.aspect = aspect
                Montage.reframe(&project)
            }
            parts.append("формат \(aspect.rawValue)")
        }
        if let rate = try args.number("frame_rate", 1...240) {
            guard [24, 30, 60].contains(Int(rate)) else { throw ChatError.message("frame_rate must be 24, 30 or 60") }
            project.frameRate = Int(rate)
            parts.append("\(Int(rate)) кадров/с")
        }
        if let output = try args.choice("output", Output.self) {
            project.setOutput(output)
            parts.append(output.title)
        }
        guard !parts.isEmpty else { throw ChatError.unchanged }
        return Outcome(reply: ["ok": true], note: "Проект: " + parts.joined(separator: ", "))
    }

    // MARK: - Клипы и наложения

    private static func updateClip(_ args: Arguments, _ project: inout Project) throws -> Outcome {
        let id = try clipID(args.required("id"), project)
        let title = name(of: id, project)
        var parts: [String] = []

        // Сначала скорость: от неё зависит длина.
        if let speed = try args.number("speed", SpeedMap.range) {
            project.update(id) { $0.speed = speed; $0.ramp = [] }
            parts.append("скорость \(short(speed))×")
        }
        if let points = try args.objects("speed_ramp") {
            let ramp = try points.map { point -> SpeedPoint in
                guard let time = try point.time("source_time"), let speed = try point.number("speed", SpeedMap.range) else {
                    throw ChatError.message("Every speed_ramp point needs source_time and speed")
                }
                try point.checkUnknown()
                return SpeedPoint(time: time, speed: speed)
            }.sorted { $0.time < $1.time }
            guard Set(ramp.map(\.time)).count == ramp.count, ramp.count != 1 else {
                throw ChatError.message("speed_ramp needs at least two points with different source_time, or an empty list to remove it")
            }
            project.update(id) { clip in clip.ramp = ramp.map { SpeedPoint(time: min($0.time, clip.sourceDuration), speed: $0.speed) } }
            parts.append(ramp.isEmpty ? "скорость без кривой" : "скорость по кривой")
        }
        let sourceIn = try args.time("source_in"), sourceOut = try args.time("source_out")
        if sourceIn != nil || sourceOut != nil {
            var failure: String?
            project.update(id) { clip in
                let from = clamp(sourceIn ?? clip.inPoint, 0, clip.sourceDuration)
                let to = clamp(sourceOut ?? clip.outPoint, 0, clip.sourceDuration)
                if to - from < ProjectStore.minClip {
                    failure = "The clip would be shorter than 0.1 s. source_in/source_out are seconds of the source file (0...\(short(seconds(clip.sourceDuration))))."
                } else {
                    clip.inPoint = from
                    clip.outPoint = to
                }
            }
            if let failure { throw ChatError.message(failure) }
            parts.append("обрезка")
        }
        if let volume = try args.number("volume", 0...1) {
            project.update(id) { $0.volume = volume }
            parts.append("громкость \(percent(volume))")
        }
        if let frame = try args.string("frame", oneOf: ["fill", "fit", "blur"]) {
            project.update(id) { $0.fill = frame == "fill"; $0.blurredBackground = frame == "blur" }
            parts.append(frame == "fill" ? "заполнить кадр" : frame == "fit" ? "вписать целиком" : "размытый фон")
        }
        if let place = try placement(args) {
            project.update(id) { clip in
                var value = clip.keyframes.first?.placement ?? clip.placement
                place(&value)
                clip.keyframes = []
                clip.placement = value
            }
            parts.append("положение в кадре")
        }
        try applyTransition(args, id, &project, &parts)
        try applyOverlay(args, id, &project, &parts)
        guard !parts.isEmpty else { throw ChatError.unchanged }
        return Outcome(reply: changed(project, clip: id), note: "\(title): " + parts.joined(separator: ", "), focus: range(of: id, project))
    }

    private static func placement(_ args: Arguments) throws -> ((inout Placement) -> Void)? {
        let scale = try args.number("scale", 0.1...4), x = try args.number("x", -1...1), y = try args.number("y", -1...1)
        let rotation = try args.number("rotation", -180...180), opacity = try args.number("opacity", 0...1)
        if scale == nil, x == nil, y == nil, rotation == nil, opacity == nil { return nil }
        return {
            $0.scale = scale ?? $0.scale
            $0.x = x ?? $0.x
            $0.y = y ?? $0.y
            $0.rotation = rotation ?? $0.rotation
            $0.opacity = opacity ?? $0.opacity
        }
    }

    private static func applyTransition(_ args: Arguments, _ id: Clip.ID, _ project: inout Project, _ parts: inout [String]) throws {
        let kind = try args.string("transition", oneOf: ["none"] + TransitionKind.allCases.map(\.rawValue))
        let length = try args.time("transition_duration")
        guard kind != nil || length != nil else { return }
        guard let index = project.clips.firstIndex(where: { $0.id == id }), index > 0 else {
            throw ChatError.message("A transition sits between a main-track clip and the one before it, so the first clip and overlays cannot have one. Overlays use fade_in and fade_out.")
        }
        if kind == "none" {
            project.clips[index].transition = nil
            parts.append("без перехода")
            return
        }
        var value = project.clips[index].transition ?? Transition()
        if let kind = kind.flatMap(TransitionKind.init(rawValue:)) { value.kind = kind; value.plugin = nil }
        if let length { value.duration = clamp(length, ticks(0.1), ticks(2)) }
        project.clips[index].transition = value
        parts.append("переход «\(value.plugin?.title ?? value.kind.title)» \(short(seconds(value.duration))) с")
    }

    private static func applyOverlay(_ args: Arguments, _ id: Clip.ID, _ project: inout Project, _ parts: inout [String]) throws {
        let start = try args.time("start"), fadeIn = try args.time("fade_in"), fadeOut = try args.time("fade_out")
        guard start != nil || fadeIn != nil || fadeOut != nil else { return }
        guard let index = project.overlays.firstIndex(where: { $0.id == id }) else {
            throw ChatError.message("start, fade_in and fade_out work only for overlays. Main-track clips follow one another: use move_clip.")
        }
        if let start {
            project.overlays[index].start = clamp(start, 0, max(0, project.duration - ProjectStore.minClip))
            parts.append("начало \(short(seconds(project.overlays[index].start))) с")
        }
        if let fadeIn {
            project.overlays[index].fadeIn = clamp(fadeIn, 0, ticks(5))
            parts.append("появление")
        }
        if let fadeOut {
            project.overlays[index].fadeOut = clamp(fadeOut, 0, ticks(5))
            parts.append("уход")
        }
    }

    private static func split(_ args: Arguments, _ project: inout Project) throws -> Outcome {
        let id = try clipID(args.required("id"), project)
        let title = name(of: id, project)
        guard let time = try args.time("time") else { throw ChatError.message("time is required") }
        guard let right = project.split(id, at: time) else {
            throw ChatError.message("Cannot split there: time must be a timeline time inside the clip, at least 0.1 s from its edges.")
        }
        var reply = changed(project, clip: id)
        reply["new_clip"] = describe(project, clip: right)
        return Outcome(reply: reply, note: "\(title): разрез на \(short(seconds(time))) с", focus: range(of: right, project))
    }

    private static func move(_ args: Arguments, _ project: inout Project) throws -> Outcome {
        let id = try clipID(args.required("id"), project)
        guard let from = project.clips.firstIndex(where: { $0.id == id }) else {
            throw ChatError.message("move_clip is for the main track. Move an overlay with update_clip and start.")
        }
        guard let position = try args.number("position", 1...10_000) else { throw ChatError.message("position is required") }
        let title = name(of: id, project)
        let clip = project.clips.remove(at: from)
        let place = clamp(Int(position) - 1, 0, project.clips.count)
        project.clips.insert(clip, at: place)
        let order = project.clips.map { "c" + tag($0.id) }
        return Outcome(reply: ["ok": true, "order": order, "duration": number(seconds(project.duration))],
                       note: "\(title) теперь на месте \(place + 1)", focus: range(of: id, project))
    }

    private static func delete(_ args: Arguments, _ project: inout Project) throws -> Outcome {
        guard let ids = try args.strings("ids"), !ids.isEmpty else { throw ChatError.message("ids is required") }
        var names: [String] = []
        // Сначала находим всё: если одного номера нет, не удаляем ничего.
        let found = try ids.map { try item($0, project) }
        for item in found {
            switch item {
            case .clip(let id): names.append(name(of: id, project))
            case .text(let id): names.append("надпись «\(project.texts.first { $0.id == id }?.text.prefix(20) ?? "")»")
            case .music(let id): names.append("музыка «\(project.music.first { $0.id == id }?.title ?? "")»")
            }
        }
        for item in found {
            switch item {
            case .clip(let id):
                project.clips.removeAll { $0.id == id }
                project.overlays.removeAll { $0.id == id }
            case .text(let id): project.texts.removeAll { $0.id == id }
            case .music(let id): project.music.removeAll { $0.id == id }
            }
        }
        let list = names.count > 3 ? names.prefix(3).joined(separator: ", ") + " и ещё \(names.count - 3)" : names.joined(separator: ", ")
        return Outcome(reply: ["ok": true, "duration": number(seconds(project.duration))], note: "Удалено: " + list)
    }

    private static func setKeyframes(_ args: Arguments, _ project: inout Project) throws -> Outcome {
        let id = try clipID(args.required("id"), project)
        guard let list = try args.objects("keyframes") else { throw ChatError.message("keyframes is required") }
        guard let clip = describeSource(id, project) else { throw ChatError.message("No such clip") }
        var frames: [Keyframe] = []
        for entry in list {
            guard let time = try entry.time("time") else { throw ChatError.message("Every keyframe needs time") }
            var value = Placement()
            try placement(entry)?(&value)
            try entry.checkUnknown()
            frames.append(Keyframe(time: project.sourceTime(of: clip, at: time), placement: value))
        }
        frames.sort { $0.time < $1.time }
        guard Set(frames.map(\.time)).count == frames.count else {
            throw ChatError.message("Two keyframes fall on the same moment. time is timeline time within the clip.")
        }
        project.update(id) { $0.keyframes = frames }
        return Outcome(reply: changed(project, clip: id),
                       note: name(of: id, project) + (frames.isEmpty ? ": анимация убрана" : ": анимация, ключей \(frames.count)"),
                       focus: range(of: id, project))
    }

    // MARK: - Надписи и музыка

    private static func addText(_ args: Arguments, _ project: inout Project) throws -> Outcome {
        guard project.duration > 0 else { throw ChatError.message("The project has no clips yet") }
        let text = try args.required("text")
        guard let start = try args.time("start"), let duration = try args.time("duration") else {
            throw ChatError.message("start and duration are required")
        }
        var item = TextItem(text: text, start: 0, duration: ticksPerSecond)
        item.start = clamp(start, 0, max(0, project.duration - ProjectStore.minClip))
        item.duration = clamp(duration, ticksPerSecond / 5, max(ticksPerSecond / 5, project.duration - item.start))
        try style(args, &item)
        project.texts.append(item)
        return Outcome(reply: ["ok": true, "text": describe(item)], note: "Надпись «\(text.prefix(30))»", focus: item.start..<item.end)
    }

    private static func updateText(_ args: Arguments, _ project: inout Project) throws -> Outcome {
        let wanted = try args.required("id")
        guard case .text(let id) = try item(wanted, project), let index = project.texts.firstIndex(where: { $0.id == id }) else {
            throw ChatError.message("\(wanted) is not a text")
        }
        var changed = project.texts[index]
        if let text = try args.string("text") { changed.text = text }
        if let start = try args.time("start") { changed.start = clamp(start, 0, max(0, project.duration - ProjectStore.minClip)) }
        if let duration = try args.time("duration") { changed.duration = max(ticksPerSecond / 5, duration) }
        try style(args, &changed)
        guard changed != project.texts[index] else { throw ChatError.unchanged }
        project.texts[index] = changed
        return Outcome(reply: ["ok": true, "text": describe(changed)], note: "Надпись «\(changed.text.prefix(30))» изменена", focus: changed.start..<changed.end)
    }

    private static func style(_ args: Arguments, _ item: inout TextItem) throws {
        item.x = try args.number("x", 0...1) ?? item.x
        item.y = try args.number("y", 0...1) ?? item.y
        item.size = try args.number("size", 0.03...0.25) ?? item.size
        item.font = try args.choice("font", TextFont.self) ?? item.font
        item.color = try args.choice("color", TextColor.self) ?? item.color
        item.boxed = try args.flag("boxed") ?? item.boxed
        item.animation = try args.choice("animation", TextAnimation.self) ?? item.animation
    }

    private static func updateMusic(_ args: Arguments, _ project: inout Project) throws -> Outcome {
        let wanted = try args.required("id")
        guard case .music(let id) = try item(wanted, project), let index = project.music.firstIndex(where: { $0.id == id }) else {
            throw ChatError.message("\(wanted) is not music")
        }
        var changed = project.music[index]
        if let start = try args.time("start") { changed.start = clamp(start, 0, max(0, project.duration - ProjectStore.minClip)) }
        let from = clamp(try args.time("source_in") ?? changed.inPoint, 0, changed.sourceDuration)
        let to = clamp(try args.time("source_out") ?? changed.outPoint, 0, changed.sourceDuration)
        guard to - from >= ticksPerSecond / 5 else { throw ChatError.message("The music would be shorter than 0.2 s") }
        changed.inPoint = from
        changed.outPoint = to
        changed.volume = try args.number("volume", 0...1) ?? changed.volume
        if let fade = try args.time("fade_in") { changed.fadeIn = clamp(fade, 0, ticks(5)) }
        if let fade = try args.time("fade_out") { changed.fadeOut = clamp(fade, 0, ticks(5)) }
        guard changed != project.music[index] else { throw ChatError.unchanged }
        project.music[index] = changed
        return Outcome(reply: ["ok": true, "music": describe(changed)], note: "Музыка «\(changed.title)» изменена")
    }

    // MARK: - Цвет

    private static func addNode(_ args: Arguments, _ project: inout Project) throws -> Outcome {
        let id = try clipID(args.required("id"), project)
        let join = try args.choice("join", Join.self) ?? .serial
        guard let clip = describeSource(id, project) else { throw ChatError.message("No such clip") }
        let after = clamp(Int(try args.number("after", 1...1000) ?? Double(clip.nodes.count)), 1, clip.nodes.count) - 1
        if join != .serial, clip.nodes[after].cst != nil { throw ChatError.message("Only a serial node can follow a CST node") }
        var place = 0
        project.update(id) { place = $0.nodes.insertNode(ColorNode(join: join, strength: join == .layer ? 0.5 : 1), after: after) }
        var reply = changed(project, clip: id)
        reply["node"] = place + 1
        return Outcome(reply: reply, note: "\(name(of: id, project)): новая нода \(place + 1)", focus: range(of: id, project))
    }

    private static func setColor(_ args: Arguments, _ project: inout Project) throws -> Outcome {
        let id = try clipID(args.required("id"), project)
        guard let clip = describeSource(id, project) else { throw ChatError.message("No such clip") }
        let index = Int(try args.number("node", 1...1000) ?? 1) - 1
        guard clip.nodes.indices.contains(index) else { throw ChatError.message("The clip has \(clip.nodes.count) node(s)") }
        var node = clip.nodes[index]
        guard node.cst == nil else { throw ChatError.message("Node \(index + 1) is a CST, it converts color and is not graded. Choose another node.") }
        node.exposure = try args.number("exposure", -4...4) ?? node.exposure
        node.contrast = try args.number("contrast", 0.5...2) ?? node.contrast
        node.saturation = try args.number("saturation", 0...2) ?? node.saturation
        node.temperature = try args.number("temperature", -1...1) ?? node.temperature
        node.tint = try args.number("tint", -1...1) ?? node.tint
        node.strength = try args.number("strength", 0...1) ?? node.strength
        node.enabled = try args.flag("enabled") ?? node.enabled
        let wheels: [(String, WritableKeyPath<Wheels, Wheel>)] = [
            ("lift", \.lift), ("gamma", \.gamma), ("gain", \.gain), ("offset", \.offset)
        ]
        for (key, path) in wheels {
            guard let value = try args.object(key) else { continue }
            let x = try value.number("x", -1...1) ?? 0, y = try value.number("y", -1...1) ?? 0
            let length = max(1, (x * x + y * y).squareRoot())
            node.wheels[keyPath: path] = Wheel(x: x / length, y: y / length, master: try value.number("level", -1...1) ?? 0)
            try value.checkUnknown()
        }
        if let points = try args.objects("curve") {
            var curve = ToneCurve()
            curve.points = try points.map { point in
                guard let x = try point.number("x", 0...1), let y = try point.number("y", 0...1) else {
                    throw ChatError.message("Curve points need x and y")
                }
                try point.checkUnknown()
                return CurvePoint(x: x, y: y)
            }.sorted { $0.x < $1.x }
            let gaps = zip(curve.points, curve.points.dropFirst()).map { $1.x - $0.x }
            guard curve.points.count >= 2, gaps.allSatisfy({ $0 >= 0.01 }) else {
                throw ChatError.message("The curve needs at least two points with different x")
            }
            node.curves.master = curve
        }
        guard node != clip.nodes[index] else { throw ChatError.unchanged }
        project.update(id) { $0.nodes[index] = node }
        return Outcome(reply: changed(project, clip: id), note: "\(name(of: id, project)): цвет, нода \(index + 1)", focus: range(of: id, project))
    }

    // MARK: - Автомонтаж

    /// Мелкие неточности исправляют Arguments и Montage: иначе каждая стоила бы пользователю ещё одного похода в Claude.
    private static func buildMontage(_ strict: Arguments, _ project: inout Project, _ library: Library) throws -> Outcome {
        let args = strict.loose
        guard let list = try args.objects("segments"), !list.isEmpty else { throw ChatError.message("segments is required") }
        // Номера кадров действуют только для своих листов. В ответе из буфера код раньше проверяет ChatModel.
        if let code = try args.string("sheet"), !library.code.isEmpty, code != library.code {
            throw ChatError.message("sheet \(code) does not match the current footage, its code is \(library.code)")
        }
        let files = Dictionary(project.footageClips.map { (tag(file: $0.fileName), $0.fileName) }, uniquingKeysWith: { first, _ in first })
        func file(_ args: Arguments) throws -> String? {
            files[(try args.string("source") ?? "").trimmingCharacters(in: .whitespaces).lowercased()]
        }
        var skipped = 0, framed = false, timed = false
        let segments = try list.compactMap { entry -> Montage.Segment? in
            var segment: Montage.Segment
            let from = try entry.number("from"), to = try entry.number("to"), length = try entry.number("seconds")
            if let number = try entry.number("frame").map({ Int(clamp($0, 0, 9999)) - 1 }), library.cells.indices.contains(number) {
                let cell = library.cells[number]
                guard files.values.contains(cell.file) else {
                    skipped += 1
                    return nil
                }
                // Без сетки длину называет Claude, а кадр с листа остаётся внутри куска.
                let asked = from.flatMap { start in to.map { end in abs(end - start) } }
                let need = clamp(length ?? asked ?? 1.5, 0.4, 10)
                let low = clamp(cell.time - 0.4 * need, min(cell.piece.from, cell.time), cell.time)
                segment = Montage.Segment(file: cell.file, from: low, to: low + need)
                segment.moment = cell.time
                framed = true
                if length != nil { timed = true }
            } else if let source = try file(entry), let from, let to {
                segment = Montage.Segment(file: source, from: from, to: to)
            } else {
                skipped += 1
                return nil
            }
            segment.slots = Int(clamp(try entry.number("slots") ?? 1, 1, 8))
            segment.speed = clamp(try entry.number("speed") ?? 1, 0.25, 4)
            segment.transition = try entry.string("transition").flatMap(TransitionKind.init(rawValue:))
            segment.text = try entry.string("text")
            if let cover = try entry.object("cover"), let source = try file(cover) { segment.cover = (source, try cover.number("from") ?? 0) }
            return segment
        }
        guard !segments.isEmpty else {
            throw ChatError.message("No usable segments: each needs frame, or source with from and to. Frames: 1 to \(library.cells.count). Sources: \(files.keys.sorted().joined(separator: ", "))")
        }
        // Если Claude выбрал кадры, а про сетку промолчал, музыка всё равно важнее его длин. Но фразы в сетку не режем.
        let spoken = segments.filter { piece in
            piece.moment == nil && library.words(piece.file).contains { $0.start + $0.duration / 2 > min(piece.from, piece.to) && $0.start + $0.duration / 2 < max(piece.from, piece.to) }
        }.count
        let wanted = try spoken * 2 < segments.count && (args.flag("grid") ?? (framed && !timed && spoken == 0))
        let built = try Montage.build(segments, grid: wanted ? Montage.grid(project, library) : nil, in: project, library)
        let note = skipped > 0 ? built.note + ", непонятных кусков пропущено: \(skipped)" : built.note
        project = built.project
        let clips = project.clips.map { describe(project, clip: $0.id) }
        return Outcome(reply: ["ok": true, "duration": number(seconds(project.duration)), "clips": clips], note: note,
                       focus: 0..<min(project.duration, ticksPerSecond))
    }

    // MARK: - Описание проекта для модели

    /// Значения по умолчанию опущены: они перечислены в инструкции.
    static func summary(_ project: Project, playhead: Int64) -> [String: Any] {
        [
            "aspect": project.aspect.rawValue, "frame_rate": project.frameRate, "output": project.output.rawValue,
            "duration": number(seconds(project.duration)), "playhead": number(seconds(playhead)),
            "clips": project.clips.map { describe(project, clip: $0.id) },
            "overlays": project.overlays.map { describe(project, clip: $0.id) },
            "texts": project.texts.map(describe), "music": project.music.map(describe)
        ]
    }

    private static func changed(_ project: Project, clip id: Clip.ID) -> [String: Any] {
        ["ok": true, "clip": describe(project, clip: id), "duration": number(seconds(project.duration))]
    }

    private static func describeSource(_ id: Clip.ID, _ project: Project) -> Clip? {
        project.clips.first { $0.id == id } ?? project.overlays.first { $0.id == id }?.clip
    }

    private static func describe(_ project: Project, clip id: Clip.ID) -> [String: Any] {
        guard let clip = describeSource(id, project) else { return [:] }
        let overlay = project.overlays.first { $0.id == id }
        let start = project.start(of: id)
        var result: [String: Any] = [
            "id": (overlay == nil ? "c" : "o") + tag(id), "source": tag(file: clip.fileName), "start": number(seconds(start)), "end": number(seconds(start + clip.duration)),
            "source_in": number(seconds(clip.inPoint)), "source_out": number(seconds(clip.outPoint)),
            "source_length": number(seconds(clip.sourceDuration)),
            "frame": clip.blurredBackground ? "blur" : clip.fill ? "fill" : "fit"
        ]
        func put(_ key: String, _ value: Double, unless normal: Double) { if value != normal { result[key] = number(value) } }
        if clip.hasRamp {
            result["speed_ramp"] = clip.ramp.map { ["source_time": number(seconds($0.time)), "speed": number($0.speed)] as [String: Any] }
        } else {
            put("speed", clip.speed, unless: 1)
        }
        put("volume", clip.volume, unless: 1)
        if clip.keyframes.isEmpty {
            result.merge(describe(clip.placement)) { $1 }
        } else {
            result["keyframes"] = clip.keyframes.map { frame -> [String: Any] in
                let offset = clip.played(at: frame.time) - clip.played(at: clip.inPoint)
                return describe(frame.placement).merging(["time": number(seconds(start) + offset / Double(ticksPerSecond))]) { $1 }
            }
        }
        if let transition = clip.transition, overlay == nil {
            result["transition"] = transition.plugin?.title ?? transition.kind.rawValue
            result["transition_duration"] = number(seconds(transition.duration))
        }
        if !clip.plugins.isEmpty { result["effects"] = clip.plugins.map(\.title) }
        if let overlay {
            put("fade_in", seconds(overlay.fadeIn), unless: 0)
            put("fade_out", seconds(overlay.fadeOut), unless: 0)
        }
        if clip.nodes != [ColorNode()] { result["nodes"] = clip.nodes.enumerated().map { describe($1, $0 + 1) } }
        if !clip.markers.isEmpty {
            result["markers"] = clip.markers.map { ["source_time": number(seconds($0.time)), "text": $0.text] as [String: Any] }
        }
        return result
    }

    private static func describe(_ place: Placement) -> [String: Any] {
        var result: [String: Any] = [:]
        if place.scale != 1 { result["scale"] = number(place.scale) }
        if place.x != 0 { result["x"] = number(place.x) }
        if place.y != 0 { result["y"] = number(place.y) }
        if place.rotation != 0 { result["rotation"] = number(place.rotation) }
        if place.opacity != 1 { result["opacity"] = number(place.opacity) }
        return result
    }

    private static func describe(_ node: ColorNode, _ index: Int) -> [String: Any] {
        var result: [String: Any] = ["node": index]
        if node.join != .serial { result["join"] = node.join.rawValue }
        if !node.enabled { result["enabled"] = false }
        if let cst = node.cst {
            result["cst"] = "\(cst.input.curve.title) -> \(cst.output.curve.title)"
            return result
        }
        let normal = ColorNode()
        let sliders: [(String, KeyPath<ColorNode, Double>)] = [
            ("exposure", \.exposure), ("contrast", \.contrast), ("saturation", \.saturation),
            ("temperature", \.temperature), ("tint", \.tint), ("strength", \.strength)
        ]
        for (key, path) in sliders where node[keyPath: path] != normal[keyPath: path] { result[key] = number(node[keyPath: path]) }
        let wheels: [(String, Wheel)] = [("lift", node.wheels.lift), ("gamma", node.wheels.gamma),
                                         ("gain", node.wheels.gain), ("offset", node.wheels.offset)]
        for (key, wheel) in wheels where wheel != Wheel() {
            result[key] = ["x": number(wheel.x), "y": number(wheel.y), "level": number(wheel.master)] as [String: Any]
        }
        if !node.curves.master.isNeutral {
            result["curve"] = node.curves.master.points.map { ["x": number($0.x), "y": number($0.y)] as [String: Any] }
        }
        if let lut = node.lut { result["lut"] = lut.title }
        if !node.mask.isEmpty { result["has_mask"] = true }
        return result
    }

    private static func describe(_ item: TextItem) -> [String: Any] {
        [
            "id": "t" + tag(item.id), "text": item.text, "start": number(seconds(item.start)), "duration": number(seconds(item.duration)),
            "x": number(item.x), "y": number(item.y), "size": number(item.size), "font": item.font.rawValue, "color": item.color.rawValue,
            "boxed": item.boxed, "animation": item.animation.rawValue, "is_subtitle": item.isSubtitle
        ]
    }

    private static func describe(_ item: MusicItem) -> [String: Any] {
        [
            "id": "m" + tag(item.id), "title": item.title, "start": number(seconds(item.start)),
            "source_in": number(seconds(item.inPoint)), "source_out": number(seconds(item.outPoint)),
            "source_length": number(seconds(item.sourceDuration)), "volume": number(item.volume),
            "fade_in": number(seconds(item.fadeIn)), "fade_out": number(seconds(item.fadeOut))
        ]
    }

    // MARK: - Номера и подписи

    private enum Item { case clip(Clip.ID), text(TextItem.ID), music(MusicItem.ID) }

    /// Короткий номер вместо длинного UUID.
    static func tag(_ id: UUID) -> String { String(id.uuidString.prefix(6)).lowercased() }

    /// Метка исходного файла: имя файла — UUID, поэтому она не меняется от перестановки клипов.
    static func tag(file: String) -> String { "f" + file.prefix(6).lowercased() }

    private static func item(_ wanted: String, _ project: Project) throws -> Item {
        let key = String(wanted.lowercased().dropFirst())
        switch wanted.lowercased().first {
        case "c": if let clip = project.clips.first(where: { tag($0.id) == key }) { return .clip(clip.id) }
        case "o": if let overlay = project.overlays.first(where: { tag($0.id) == key }) { return .clip(overlay.id) }
        case "t": if let text = project.texts.first(where: { tag($0.id) == key }) { return .text(text.id) }
        case "m": if let music = project.music.first(where: { tag($0.id) == key }) { return .music(music.id) }
        default: break
        }
        throw ChatError.message("There is no \(wanted) in the project. Call get_project for current ids.")
    }

    private static func clipID(_ wanted: String, _ project: Project) throws -> Clip.ID {
        guard case .clip(let id) = try item(wanted, project) else { throw ChatError.message("\(wanted) is not a clip or overlay") }
        return id
    }

    private static func name(of id: Clip.ID, _ project: Project) -> String {
        if let index = project.clips.firstIndex(where: { $0.id == id }) { return "Клип \(index + 1)" }
        if let index = project.overlays.firstIndex(where: { $0.id == id }) { return "Наложение \(index + 1)" }
        return "Клип"
    }

    private static func range(of id: Clip.ID, _ project: Project) -> Range<Int64>? {
        guard let clip = describeSource(id, project) else { return nil }
        let start = project.start(of: id)
        return start..<start + clip.duration
    }

    /// Число с тремя знаками: в JSON уходит 0.1, а не 0.10000000000000001.
    static func number(_ value: Double) -> NSDecimalNumber {
        NSDecimalNumber(string: String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), value.isFinite ? value : 0))
    }

    private static func short(_ value: Double) -> String { String(format: "%g", (value * 100).rounded() / 100) }
    private static func percent(_ value: Double) -> String { "\(Int((value * 100).rounded()))%" }
}

/// Входные данные команды. Ошибки читает модель и исправляется сама, поэтому они на английском и с подсказкой.
final class Arguments {
    private let values: [String: Any]
    private let forgiving: Bool
    private var used: Set<String> = []

    init(_ values: [String: Any], forgiving: Bool = false) {
        self.values = values
        self.forgiving = forgiving
    }

    /// Та же команда без придирок: число может быть строкой, значение не того вида и лишние поля пропускаются.
    var loose: Arguments {
        used = Set(values.keys)
        return Arguments(values, forgiving: true)
    }

    private func value(_ key: String) -> Any? {
        used.insert(key)
        let found = values[key]
        return found is NSNull ? nil : found
    }

    func number(_ key: String, _ range: ClosedRange<Double>? = nil) throws -> Double? {
        guard let found = value(key) else { return nil }
        if forgiving, let text = found as? String {
            return Double(text.trimmingCharacters(in: CharacterSet(charactersIn: " sс")).replacingOccurrences(of: ",", with: ".")).flatMap { $0.isFinite ? $0 : nil }
        }
        guard let number = found as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite else {
            if forgiving { return nil }
            throw ChatError.message("\(key) must be a number")
        }
        if let range, !range.contains(number.doubleValue) {
            throw ChatError.message("\(key) must be between \(range.lowerBound) and \(range.upperBound)")
        }
        return number.doubleValue
    }

    /// Секунды -> тики.
    func time(_ key: String) throws -> Int64? {
        try number(key, 0...36_000).map(ticks)
    }

    func flag(_ key: String) throws -> Bool? {
        guard let found = value(key) else { return nil }
        guard let number = found as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            if forgiving { return (found as? String).map { $0.lowercased() == "true" } }
            throw ChatError.message("\(key) must be true or false")
        }
        return number.boolValue
    }

    func string(_ key: String, oneOf options: [String]? = nil) throws -> String? {
        guard let found = value(key) else { return nil }
        guard let text = found as? String else {
            if forgiving { return nil }
            throw ChatError.message("\(key) must be a string")
        }
        if let options, !options.contains(text) { throw ChatError.message("\(key) must be one of: \(options.joined(separator: ", "))") }
        return text
    }

    func required(_ key: String) throws -> String {
        guard let text = try string(key), !text.isEmpty else { throw ChatError.message("\(key) is required") }
        return text
    }

    func choice<T: RawRepresentable & CaseIterable>(_ key: String, _ type: T.Type) throws -> T? where T.RawValue == String {
        try string(key, oneOf: T.allCases.map(\.rawValue)).flatMap(T.init(rawValue:))
    }

    func strings(_ key: String) throws -> [String]? {
        guard let found = value(key) else { return nil }
        guard let list = found as? [String] else { throw ChatError.message("\(key) must be a list of strings") }
        return list
    }

    func object(_ key: String) throws -> Arguments? {
        guard let found = value(key) else { return nil }
        guard let fields = found as? [String: Any] else {
            if forgiving { return nil }
            throw ChatError.message("\(key) must be an object")
        }
        return Arguments(fields, forgiving: forgiving)
    }

    func objects(_ key: String) throws -> [Arguments]? {
        guard let found = value(key) else { return nil }
        guard let list = found as? [[String: Any]] else { throw ChatError.message("\(key) must be a list of objects") }
        return list.map { Arguments($0, forgiving: forgiving) }
    }

    /// Незнакомое поле — почти всегда опечатка: лучше сказать, чем молча пропустить.
    func checkUnknown() throws {
        let extra = Set(values.keys).subtracting(used).sorted()
        if !extra.isEmpty { throw ChatError.message("Unknown parameters: \(extra.joined(separator: ", "))") }
    }
}
