import AVFoundation
import XCTest
@testable import Kadr

@MainActor
final class MontageTests: XCTestCase {
    private let rate = 22050.0

    override func tearDown() async throws {
        for file in ["talk", "beach", "walk", "song"] { try? FileManager.default.removeItem(at: Library.url(file)) }
    }

    // MARK: - Звук

    /// Щелчки с заданным темпом поверх тихого шума.
    private func clicks(bpm: Double, seconds: Double, offset: Double) -> [Float] {
        var random = SystemRandomNumberGenerator()
        var sound = (0..<Int(seconds * rate)).map { _ in Float.random(in: -0.002...0.002, using: &random) }
        var time = offset
        while time < seconds {
            let start = Int(time * rate)
            for index in 0..<900 where start + index < sound.count {
                let fade: Float = expf(-Float(index) / 150), wave: Float = sinf(Float(index) * 0.9)
                sound[start + index] += 0.7 * fade * wave
            }
            time += 60 / bpm
        }
        return sound
    }

    func testBeats() throws {
        for (bpm, offset) in [(120.0, 0.3), (96, 0.1), (150, 0.2)] {
            let rhythm = try XCTUnwrap(BeatFinder.find(clicks(bpm: bpm, seconds: 20, offset: offset), rate: rate), "\(bpm)")
            XCTAssertEqual(rhythm.bpm, bpm, accuracy: 1.5)
            for beat in rhythm.beats {
                let step: Double = 60 / bpm
                let phase: Double = ((beat - offset) / step).rounded() * step + offset
                XCTAssertEqual(beat, phase, accuracy: 0.03, "\(bpm)")
            }
            XCTAssertGreaterThan(rhythm.beats.count, Int(18 * bpm / 60))
        }
        let tone = (0..<Int(10 * rate)).map { index -> Float in 0.3 * sinf(Float(index) * 0.0627) }
        XCTAssertNil(BeatFinder.find(tone, rate: rate), "у ровного тона ритма нет")
        XCTAssertNil(BeatFinder.find([Float](repeating: 0, count: 200_000), rate: rate))
        XCTAssertNil(BeatFinder.find([], rate: rate))
    }

    /// Три «фразы» по секунде с паузами: распознавание получит их отдельно, а паузы можно вырезать.
    func testLoudnessAndSpeechParts() throws {
        let rate = 16000.0
        var sound = (0..<Int(9 * rate)).map { _ in Float.random(in: -0.001...0.001) }
        for start in [1.0, 2.5, 6.0] {
            let first = Int(start * rate)
            for index in 0..<Int(rate) { sound[first + index] += 0.3 * sinf(Float(index) * 0.2) }
        }
        let loud = try XCTUnwrap(Loudness.active(sound, rate: rate))
        XCTAssertEqual(loud.count, 3)
        for (span, start) in zip(loud, [1.0, 2.5, 6.0]) {
            XCTAssertEqual(span.lowerBound, start - 0.1, accuracy: 0.06)
            XCTAssertEqual(span.upperBound, start + 1.2, accuracy: 0.06)
        }
        let spans = loud.map { Span(from: $0.lowerBound, to: $0.upperBound) }
        let parts = Captioner.parts(of: sound, rate: rate, loud: spans).map { (Double($0.lowerBound) / rate, Double($0.upperBound) / rate) }
        XCTAssertEqual(parts.count, 2, "пауза короче 0,7 секунды часть не делит: \(parts)")
        XCTAssertLessThan(parts[0].0, 1)
        XCTAssertGreaterThan(parts[1].1, 7)
        let steady = (0..<48000).map { index -> Float in 0.3 * sinf(Float(index) * 0.2) }
        XCTAssertNil(Loudness.active(steady, rate: rate), "сплошной звук: о паузах судить нельзя")

        // Две минуты без единой паузы режутся на части не длиннее 50 секунд, ничего не теряя.
        let long = Captioner.parts(of: [Float](repeating: 0.1, count: Int(120 * rate)), rate: rate, loud: nil)
        XCTAssertEqual(long.first?.lowerBound, 0)
        XCTAssertEqual(long.last?.upperBound, Int(120 * rate))
        for (a, b) in zip(long, long.dropFirst()) { XCTAssertEqual(a.upperBound, b.lowerBound) }
        XCTAssertLessThanOrEqual(long.map(\.count).max() ?? 0, Int(50 * rate))
        XCTAssertEqual(Captioner.trimmed(.init("да", 1.5, 1), spans).end, spans[0].to, accuracy: 0.001, "пауза не относится к слову")
    }

    // MARK: - Картинка

    /// Кадр с пятнами, сдвинутый на offset точек.
    private func scene(_ offset: Int, dark: Bool = false) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: 640, height: 360, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(gray: dark ? 0.05 : 0.8, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 640, height: 360))
        for index in 0..<9 {
            context.setFillColor(gray: dark ? 0.15 : CGFloat(index % 3) * 0.2, alpha: 1)
            let x: Int = 40 + index * 67 + offset, y: Int = 30 + (index * 53) % 250, width: Int = 30 + index * 3
            context.fill(CGRect(x: x, y: y, width: width, height: 60))
        }
        return try XCTUnwrap(context.makeImage())
    }

    private func look(_ time: Double, shift: Int = 0, dark: Bool = false) throws -> Glance {
        let a = try scene(0, dark: dark), b = try scene(shift, dark: dark)
        return try XCTUnwrap(Glance(big: XCTUnwrap(GrayFrame(a, side: 640)), first: XCTUnwrap(GrayFrame(a, side: 160)),
                                  second: XCTUnwrap(GrayFrame(b, side: 160)), time: time, gap: 0.1))
    }

    func testLooks() throws {
        XCTAssertEqual(try look(0).speedX, 0, accuracy: 0.02)
        // 16 точек из 640 за 0,1 секунды — четверть ширины в секунду.
        XCTAssertEqual(abs(try look(0, shift: 16).speedX), 0.25, accuracy: 0.05)
        let looks = try (0..<20).map { try look(Double($0) / 2, dark: $0 >= 8) }
        let pieces = Piece.split(looks, length: 10)
        XCTAssertEqual(Set(pieces.map(\.shot)), [0, 1], "\(pieces)")
        XCTAssertEqual(pieces.last?.to, 10)
        XCTAssertFalse(pieces.contains { $0.from < 3.7 && $0.to > 3.8 }, "кусок не заходит на соседний план: \(pieces)")
        XCTAssertLessThan(try XCTUnwrap(pieces.last).quality, try XCTUnwrap(pieces.first).quality, "тёмное хуже")
    }

    // MARK: - Сборка

    /// talk — человек говорит, 20 секунд, 16:9; beach и walk — без речи.
    private func sample(music: Bool) -> (Project, Library) {
        func clip(_ file: String, _ seconds: Int64) -> Clip { Clip(fileName: file, sourceDuration: seconds * 600, inPoint: 0, outPoint: seconds * 600) }
        var project = Project()
        project.clips = [clip("talk", 20), clip("beach", 10), clip("walk", 8)]
        project.clips[0].nodes[0].exposure = 0.5
        project.texts = [TextItem(text: "Старая", start: 0, duration: 600)]
        if music { project.music = [MusicItem(fileName: "song", title: "Песня", sourceDuration: 36000, start: 0, outPoint: 36000)] }
        var library = Library()
        var talk = Footage(covered: Span(from: 0, to: 20), first: 0, width: 1920, height: 1080)
        talk.listened = true
        talk.hasSound = true
        talk.gaze = stride(from: 0, to: 20, by: 0.5).map { Footage.Gaze(time: $0, x: 0.7, height: 0.4) }
        talk.pieces = [Piece(from: 0, to: 20, shot: 0, blurred: false, light: 0.5, pan: 0, shake: 0)]
        // Фразы 1-3, 5-7 и 10-12: слова по полсекунды.
        talk.loud = [Span(from: 0.9, to: 3.2), Span(from: 4.9, to: 7.2), Span(from: 9.9, to: 12.2)]
        var words: [Captioner.Word] = []
        for start in [1.0, 5, 10] {
            for index in 0..<4 { words.append(Captioner.Word("слово\(index)", start + Double(index) / 2, 0.5)) }
        }
        talk.speech["ru-RU"] = Footage.Heard(words: words, until: 20, done: true)
        library.footage["talk"] = talk
        for (file, length) in [("beach", 10.0), ("walk", 8)] {
            var silent = Footage(covered: Span(from: 0, to: length), first: 0, width: 1920, height: 1080)
            silent.listened = true
            silent.hasSound = true
            silent.speech["ru-RU"] = Footage.Heard(until: length, done: true)
            silent.gaze = [Footage.Gaze(time: 2, x: 0.2, height: 0.3), Footage.Gaze(time: 2.5, x: 0.2, height: 0.3), Footage.Gaze(time: 3, x: 0.2, height: 0.3)]
            silent.pieces = [Piece(from: 0, to: 5, shot: 0, blurred: false, light: 0.5, pan: 0, shake: 0),
                             Piece(from: 5.5, to: length, shot: 1, blurred: false, light: 0.5, pan: 0, shake: 0)]
            library.footage[file] = silent
        }
        library.tunes["song"] = Tune(length: 60, rhythm: Rhythm(bpm: 120, beats: (0..<120).map { Double($0) / 2 }, confidence: 1))
        return (project, library)
    }

    func testTalkingHead() throws {
        let (project, library) = sample(music: true)
        // Границы посреди слов и пауза внутри куска: первая фраза и вторая.
        let segments = [Montage.Segment(file: "talk", from: 9.95, to: 12.05, text: "Заголовок"),
                        Montage.Segment(file: "talk", from: 1.2, to: 7.1, cover: ("beach", 2))]
        let (result, note) = try Montage.build(segments, in: project, library)
        XCTAssertEqual(result.clips.count, 3, "пауза вырезана: \(note)")
        XCTAssertEqual(result.clips.map(\.fileName), ["talk", "talk", "talk"])
        for clip in result.clips {
            for word in library.words("talk") {
                let middle = ticks(word.start + 0.25)
                guard middle > clip.inPoint, middle < clip.outPoint else { continue }
                XCTAssertLessThanOrEqual(clip.inPoint, ticks(word.start), "слово целиком")
                XCTAssertGreaterThanOrEqual(clip.outPoint, ticks(word.end), "слово целиком")
            }
            XCTAssertEqual(clip.volume, 1)
            XCTAssertEqual(clip.nodes[0].exposure, 0.5, "цвет исходника")
            XCTAssertLessThan(clip.placement.x, -0.5, "лицо справа, кадр сдвинут к нему")
        }
        XCTAssertEqual(result.clips.map(\.placement.scale), [1, 1.1, 1], "рывок внутри плана становится сменой крупности")
        XCTAssertLessThan(seconds(result.duration), 7.2)
        XCTAssertEqual(result.texts.map(\.text), ["Заголовок"])
        XCTAssertEqual(result.overlays.count, 1)
        XCTAssertEqual(result.overlays[0].start, result.start(of: 1))
        XCTAssertEqual(result.overlays[0].end, result.duration, "перебивка закрывает весь кусок вместе с вырезанной паузой")
        XCTAssertEqual(result.overlays[0].clip.volume, 0)
        XCTAssertEqual(result.overlays[0].clip.placement, Placement(), "перебивка закрывает весь кадр")

        let lines = try XCTUnwrap(Montage.captions(result, library))
        XCTAssertEqual(lines.map(\.text).joined(separator: " ").components(separatedBy: " ").count, 12, "все слова по одному разу")
        for (a, b) in zip(lines, lines.dropFirst()) { XCTAssertLessThanOrEqual(a.end, b.start) }
        XCTAssertLessThanOrEqual(lines.last?.end ?? 0, result.duration)
    }

    func testMusicMontage() throws {
        let (project, library) = sample(music: true)
        let segments = [Montage.Segment(file: "beach", from: 0, to: 1.85), Montage.Segment(file: "walk", from: 1, to: 2.7),
                        Montage.Segment(file: "beach", from: 6, to: 8.2, transition: .wipe), Montage.Segment(file: "walk", from: 4, to: 4.9),
                        Montage.Segment(file: "walk", from: 7.95, to: 30), Montage.Segment(file: "beach", from: 3, to: 3.1)]
        let (result, note) = try Montage.build(segments, in: project, library)
        XCTAssertEqual(result.clips.count, 4, "негодные куски пропущены: \(note)")
        XCTAssertEqual(Set(result.clips.map(\.volume)), [0], "под музыкой без речи звук клипов выключен")
        for index in 1..<result.clips.count {
            let overlap = result.transitionLength(at: index)
            let cut = result.start(of: index) + overlap / 2
            let distance = min(cut % 300, 300 - cut % 300)
            // Последний кусок упирается в конец плана на 5-й секунде и может не дотянуться.
            XCTAssertLessThanOrEqual(distance, 20, "склейка \(index) на \(seconds(cut)) с")
        }
        for clip in result.clips where clip.inPoint < 3000 { XCTAssertLessThanOrEqual(clip.outPoint, 3000, "не заходит на соседний план") }
        XCTAssertNotNil(result.clips[2].transition)
        XCTAssertGreaterThan(result.clips[1].placement.x, 0.5, "лицо слева")
        var wide = result
        wide.aspect = .horizontal
        Montage.reframe(&wide)
        XCTAssertEqual(Set(wide.clips.map(\.placement.x)), [0], "в 16:9 прежний сдвиг открыл бы чёрную полосу")

        // Невошедший файл остаётся в запасе, и из него можно собрать новый вариант.
        XCTAssertEqual(Set(result.sources.map(\.fileName)), ["talk", "beach", "walk"])
        let again = try Montage.build([Montage.Segment(file: "talk", from: 1, to: 3)], in: result, library).project
        XCTAssertEqual(again.clips.map(\.fileName), ["talk"])
        XCTAssertEqual(again.clips[0].nodes[0].exposure, 0.5)
        XCTAssertEqual(Set(again.sources.map(\.fileName)), ["talk", "beach", "walk"])
        let saved = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(again))
        XCTAssertEqual(saved, again, "запас сохраняется вместе с проектом")

        let quiet = try Montage.build([Montage.Segment(file: "beach", from: 0, to: 2)], in: sample(music: false).0, library).project
        XCTAssertEqual(quiet.clips[0].volume, 1, "без музыки звук клипа нужен")
    }

    /// Вырезанное пользователем не возвращается ни в разбор, ни в ролик; короткие слова на краю фразы не теряются.
    func testKeptPartsAndShortWords() throws {
        var (project, library) = sample(music: false)
        // Из talk вырезана середина 4-8 с вместе со второй фразой.
        var tail = project.clips[0]
        tail.id = UUID()
        project.clips[0].outPoint = 2400
        tail.inPoint = 4800
        tail.markers = [Marker(time: 6000, text: "Важно")]
        project.clips.insert(tail, at: 1)
        XCTAssertEqual(project.kept("talk"), [0..<2400, 4800..<12000])
        let text = try XCTUnwrap(library.describe(project))
        XCTAssertTrue(text.contains("ftalk: 0.00-4.00 и 8.00-20.00 с"), text)
        XCTAssertFalse(text.contains("5.00-7.00"), "удалённая фраза не отправляется: \(text)")
        XCTAssertTrue(text.contains("метка автора 10.00: Важно"), text)
        let built = try Montage.build([Montage.Segment(file: "talk", from: 1, to: 12.1)], in: project, library).project
        XCTAssertFalse(built.clips.contains { $0.inPoint < 4800 && $0.outPoint > 2400 }, "\(built.clips.map { ($0.inPoint, $0.outPoint) })")
        XCTAssertEqual(built.clips.count, 2)
        XCTAssertEqual(built.kept("talk"), [0..<2400, 4800..<12000], "и при следующей сборке тоже")
        XCTAssertEqual(built.clips[1].markers.map(\.text), ["Важно"])

        let guarded = Guarded([600..<642, 642..<900, 1260..<1320])   // «Я» 0,07 с слитно со следующим словом, «да» 0,1 с
        XCTAssertLessThan(guarded.nearest(600) { _ in true }, 600, "«Я» остаётся")
        XCTAssertGreaterThan(guarded.nearest(1320) { _ in true }, 1320, "«да» остаётся")

        // Слово вплотную к вырезанному месту: запас не помещается, но само слово остаётся.
        XCTAssertEqual(guarded.nearest(1320, low: 0, high: 1340) { _ in true }, 1340)
        XCTAssertEqual(guarded.nearest(600, low: 590, high: 9000) { _ in true }, 590)

        // Тихое слово перед громким: «не» на 9,3 с раньше участка, который начинается с 9,9.
        library.footage["talk"]?.speech["ru-RU"]?.words.insert(Captioner.Word("не", 9.3, 0.2), at: 8)
        let quiet = try Montage.build([Montage.Segment(file: "talk", from: 9.3, to: 12)], in: project, library).project
        XCTAssertLessThanOrEqual(quiet.clips[0].inPoint, 5580, "«не» остаётся")
    }

    /// Музыка, до которой ролик не дотягивается, сдвигается к началу; клипы глушатся, только если она звучит.
    func testMusicPlace() throws {
        var (project, library) = sample(music: true)
        project.music[0].start = 20000
        let segments = [Montage.Segment(file: "beach", from: 0, to: 2), Montage.Segment(file: "walk", from: 1, to: 3)]
        let moved = try Montage.build(segments, in: project, library)
        XCTAssertEqual(moved.project.music[0].start, 0, moved.note)
        XCTAssertEqual(Set(moved.project.clips.map(\.volume)), [0])
        project.music[0].start = 1300
        XCTAssertEqual(try Montage.build(segments, in: project, library).project.clips[0].volume, 1, "музыки здесь ещё нет")
        project.music[0].start = 0
        project.music[0].volume = 0
        XCTAssertEqual(Set(try Montage.build(segments, in: project, library).project.clips.map(\.volume)), [1])
        project.clips[1].volume = 0.3
        XCTAssertEqual(try Montage.build(segments, in: project, library).project.clips[0].volume, 0.3, "громкость, которую поставил пользователь")
        library.footage["beach"]?.listened = false
        project.music[0].volume = 1
        XCTAssertEqual(try Montage.build(segments, in: project, library).project.clips[0].volume, 0.3, "звук не прочитан: глушить нельзя")
    }

    /// Перебивка закрывает кадр, даже если исходник стоял вписанным; разбор короче клипа не считается готовым.
    func testCoverAndCoverage() throws {
        var (project, library) = sample(music: false)
        project.clips[1].blurredBackground = true
        project.clips[1].fill = false
        let cover = Montage.Segment(file: "talk", from: 1, to: 3, cover: ("beach", 1))
        let overlay = try XCTUnwrap(Montage.build([cover], in: project, library).project.overlays.first)
        XCTAssertTrue(overlay.clip.fill && !overlay.clip.blurredBackground)

        library.footage["beach"]?.covered = Span(from: 0, to: 4)
        Library.write(try XCTUnwrap(library.footage["beach"]), "beach")
        XCTAssertNil(Library.ready(project.clips[1]), "разобраны только первые 4 секунды из 10")
        project.clips[1].outPoint = 2400
        XCTAssertNotNil(Library.ready(project.clips[1]))
    }

    func testCaptionsNeedKnownSpeech() throws {
        let (project, library) = sample(music: false)
        var built = try Montage.build([Montage.Segment(file: "talk", from: 1, to: 3)], in: project, library).project
        XCTAssertEqual(Montage.captions(built, library)?.isEmpty, false)
        built.overlays = [Overlay(clip: project.clips[1], start: 0)]
        XCTAssertNil(Montage.captions(built, library), "голос в наложении нужно распознать")
        built.overlays = []
        var partial = library
        partial.footage["talk"]?.speech["ru-RU"]?.missed = [Span(from: 2, to: 3)]
        XCTAssertNil(Montage.captions(built, partial))
        partial.language = "tr-TR"
        XCTAssertEqual(partial.spoken().language, "ru-RU", "язык сменили, пока ответ был у Claude")
    }

    func testMontageCommand() throws {
        var (project, library) = sample(music: false)
        let start = project
        let bad: [[[String: Any]]] = [
            [], [["source": "fnone", "from": 0, "to": 2]], [["source": "ftalk", "from": 0]],
            [["source": "ftalk", "from": 50, "to": 60]]
        ]
        for list in bad {
            XCTAssertThrowsError(try EditorCommands.run("build_montage", ["segments": list], on: &project, library: library), "\(list)")
            XCTAssertEqual(project, start)
        }
        let list: [[String: Any]] = [["source": "ftalk", "from": 1, "to": 3, "text": "Да", "cover": ["source": "fbeach", "from": 1]],
                                     ["source": "fwalk", "from": 4, "to": 2, "speed": 2, "transition": "none"]]
        let outcome = try EditorCommands.run("build_montage", ["segments": list], on: &project, library: library)
        XCTAssertEqual(project.clips.map(\.fileName), ["talk", "walk"])
        XCTAssertEqual(project.clips[1].speed, 2)
        XCTAssertEqual((outcome.reply["clips"] as? [[String: Any]])?.map { $0["source"] as? String }, ["ftalk", "fwalk"])
        // Из-за мелочей ответ обратно в Claude не возвращаем.
        let messy: [[String: Any]] = [["source": "FTALK ", "from": "1,0", "to": "3.0s", "end": 3, "transition": "zoom-blur-9000", "text": 5],
                                      ["source": "fnone", "from": 0, "to": 2], ["source": "fwalk", "from": 2, "to": 4, "cover": "нет"]]
        var mended = start
        let result = try EditorCommands.run("build_montage", ["segments": messy, "title": "Лето"], on: &mended, library: library)
        XCTAssertEqual(mended.clips.map(\.fileName), ["talk", "walk"])
        XCTAssertTrue(result.note.contains("непонятных кусков пропущено: 1"), result.note)
        // Без разбора монтаж тоже собирается, просто без подгонки.
        _ = try EditorCommands.run("build_montage", ["segments": list], on: &project)
        XCTAssertEqual(project.clips.count, 2)

        library.footage["walk"] = nil
        let text = try XCTUnwrap(library.describe(start))
        for part in ["ftalk: 0.00-20.00 с, горизонтальное, есть речь", "1.00-3.00 слово0 слово1 слово2 слово3", "fbeach", "fwalk: 0.00-8.00 с, не разобран", "Музыки нет"] {
            XCTAssertTrue(text.contains(part), "\(part)\n\(text)")
        }
        XCTAssertNil(Library().describe(start), "без разбора раздела нет")
    }

    // MARK: - Под музыку

    /// Шесть видео по 6 секунд: a и b сняты с одного места, остальные — с разных.
    private func reel(music length: Double = 8) -> (Project, Library) {
        let files = ["a", "b", "c", "d", "e", "f"]
        var project = Project()
        project.clips = files.map { Clip(fileName: $0, sourceDuration: 3600, inPoint: 0, outPoint: 3600) }
        project.music = [MusicItem(fileName: "song", title: "Песня", sourceDuration: ticks(length), start: 600, outPoint: 1200)]
        var library = Library()
        for (index, file) in files.enumerated() {
            var footage = Footage(covered: Span(from: 0, to: 6), first: 0, width: 1080, height: 1920)
            footage.listened = true
            footage.takes = [Take(from: 1, to: 5, kind: .move, x: 0.1)]
            footage.pieces = [Piece(from: 1, to: 3, shot: 0, blurred: false, light: 0.5, pan: 0.1, shake: 0, best: 2, life: 0.5),
                              Piece(from: 3, to: 5, shot: 0, blurred: false, light: 0.5, pan: 0.1, shake: 0, best: 4, life: 0.5)]
            library.footage[file] = footage
            library.places[file] = [max(0, index - 1), max(0, index - 1)]
        }
        // Ровный ритм 120 ударов в минуту, каждый второй сильнее.
        let hits = stride(from: 0.5, to: length, by: 0.5).enumerated().map { Hit(time: $1, power: $0 % 2 == 0 ? 0.6 : 1) }
        library.tunes["song"] = Tune(length: length, rhythm: Rhythm(bpm: 120, beats: hits.map(\.time), confidence: 1), hits: hits)
        library.cells = library.choice(project)
        return (project, library)
    }

    func testSpread() {
        XCTAssertEqual(Montage.spread([1, 2, 3]), [0, 1, 2], "менять нечего")
        XCTAssertEqual(Montage.spread([1, 1, 2, 3, 4]), [0, 2, 1, 3, 4], "вперёд переносится ближайший другой")
        XCTAssertEqual(Montage.spread([1, 2, 3, 1, 1]), [0, 1, 4, 2, 3], "дальше других мест нет: кадр уходит назад")
        XCTAssertEqual(Montage.spread([1, 1, 1]), [0, 1, 2], "других мест нет")
        XCTAssertEqual(Montage.spread([nil, nil, nil]), [0, 1, 2], "место не известно")
        for places in [[1, 1, 2, 2, 3, 3, 1, 1], [5, 5, 5, 1, 2, 3], [1, 2, 2, 2, 3, 4, 1]] {
            let order = Montage.spread(places)
            XCTAssertEqual(order.sorted(), Array(places.indices), "каждый кадр один раз")
            let result = order.map { places[$0] }
            XCTAssertFalse(zip(result, result.dropFirst()).contains { $0 == $1 }, "\(places) -> \(result)")
        }
    }

    func testGridMontage() throws {
        let (project, library) = reel()
        let grid = try XCTUnwrap(Montage.grid(project, library))
        XCTAssertEqual(grid.edges.first, 0)
        XCTAssertEqual(seconds(grid.length), 8, accuracy: 0.05, "песня целиком, а не до прежнего конца")
        XCTAssertGreaterThan(grid.count, 8, "кадр меняется чаще раза в секунду: \(grid.edges)")
        XCTAssertTrue(grid.edges.allSatisfy { $0 % 20 == 0 }, "границы на кадрах")
        XCTAssertEqual(library.cells.count, 12)

        // Кадры с листа: первые два сняты с одного места.
        var draft = project
        let list: [[String: Any]] = [["frame": 1, "text": "Лето"], ["frame": 3], ["frame": 5, "slots": 2], ["frame": 7], ["frame": 99], ["frame": "9"], ["frame": 11]]
        let outcome = try EditorCommands.run("build_montage", ["segments": list, "grid": true], on: &draft, library: library)
        XCTAssertEqual(draft.clips.map(\.fileName), ["a", "c", "b", "d", "e", "f"], outcome.note)
        XCTAssertTrue(outcome.note.contains("непонятных кусков пропущено: 1"), outcome.note)
        let starts = draft.starts
        for (index, clip) in draft.clips.enumerated() {
            XCTAssertTrue(grid.edges.contains(starts[index]), "склейка на ударе: \(starts)")
            XCTAssertEqual(clip.volume, 0)
            XCTAssertGreaterThanOrEqual(clip.inPoint, 600, "камера ещё не готова")
            XCTAssertLessThanOrEqual(clip.outPoint, 3000)
            XCTAssertTrue(clip.inPoint <= 1200 && clip.outPoint >= 1200, "выбранный кадр попал в ролик: \(clip.inPoint)-\(clip.outPoint)")
        }
        XCTAssertEqual(draft.clips[1].duration, grid.edges[3] - grid.edges[1], "два места подряд")
        XCTAssertEqual(draft.duration, grid.edges[7])
        XCTAssertEqual([draft.music[0].start, draft.music[0].end], [0, draft.duration], "музыка начинается и кончается вместе с роликом")
        XCTAssertEqual(draft.texts.map(\.start), [0])

        // Про сетку Claude промолчал: музыка всё равно важнее. Один и тот же кадр дважды не показываем.
        draft = project
        _ = try EditorCommands.run("build_montage", ["segments": [["frame": 1], ["frame": 5], ["frame": 1]]], on: &draft, library: library)
        XCTAssertEqual(draft.clips.map(\.fileName), ["a", "c", "a"])
        XCTAssertFalse((draft.clips[0].inPoint..<draft.clips[0].outPoint).overlaps(draft.clips[2].inPoint..<draft.clips[2].outPoint))
        // Кусков больше, чем мест: ролик не длиннее песни.
        draft = project
        _ = try EditorCommands.run("build_montage", ["segments": (0..<60).map { ["frame": $0 % 12 + 1] }, "grid": true], on: &draft, library: library)
        XCTAssertLessThanOrEqual(draft.duration, grid.length)
        // С длиной вместо сетки кусок собирается по-старому.
        draft = project
        _ = try EditorCommands.run("build_montage", ["segments": [["frame": 1, "seconds": 2], ["frame": 5, "seconds": 2]]], on: &draft, library: library)
        XCTAssertEqual(draft.clips.map(\.fileName), ["a", "c"])
        XCTAssertEqual(seconds(draft.duration), 4, accuracy: 0.7)

        // Переход на длинных местах: середина остаётся на ударе.
        draft = project
        let soft: [[String: Any]] = [["frame": 1, "slots": 3], ["frame": 5, "slots": 3, "transition": "dissolve"]]
        _ = try EditorCommands.run("build_montage", ["segments": soft, "grid": true], on: &draft, library: library)
        XCTAssertEqual(draft.transitionLength(at: 1), 120)
        XCTAssertEqual(draft.starts[1] + 60, grid.edges[3])
        XCTAssertEqual(draft.duration, grid.edges[6])
    }

    /// Немой ролик не длиннее песни и без сетки; образец задаёт длину кадров.
    func testMusicEndAndSample() throws {
        var (project, library) = reel()
        project.music[0].start = 0
        project.music[0].sourceDuration = ticks(5)
        let long = ["a", "c", "d", "e"].map { Montage.Segment(file: $0, from: 1, to: 3) }
        let built = try Montage.build(long, in: project, library)
        XCTAssertLessThanOrEqual(built.project.duration, 3000 + 1, built.note)
        XCTAssertTrue(built.note.contains("конец подрезан по музыке"), built.note)

        project.template = Template(length: 4, cuts: [1, 1.5, 2, 3])
        let grid = try XCTUnwrap(Montage.grid(project, library))
        XCTAssertEqual(grid.sampled, 5, "\(grid)")
        XCTAssertFalse(grid.same)
        XCTAssertEqual(grid.edges.prefix(6).map(seconds), [0, 1, 1.5, 2, 3, 4], "удары стоят там же, где склейки образца")
        XCTAssertTrue(try XCTUnwrap(library.describe(project)).contains("Образец от пользователя: места 1–5, до 4.00 с"))
        let saved = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(project))
        XCTAssertEqual(saved, project, "образец сохраняется вместе с проектом")
        // Песни нет: остаётся длина кадров образца. Нет и его — нет и сетки.
        project.music = []
        XCTAssertEqual(Montage.grid(project, library)?.edges.map(seconds), [0, 1, 1.5, 2, 3, 4])
        project.template = nil
        XCTAssertNil(Montage.grid(project, library))
    }

    /// Фразы в сетку не режутся, длинное место дозаполняется, вторая песня не перекрывается.
    func testGridLimits() throws {
        var (project, library) = reel()
        // Claude взял фразу из файла с речью и добавил кадр без длины.
        library.footage["a"]?.hasSound = true
        library.footage["a"]?.speech["ru-RU"] = Footage.Heard(words: [.init("Смотрите", 2, 0.5), .init("сюда", 2.5, 0.5)], until: 6, done: true)
        var draft = project
        let talk: [[String: Any]] = [["source": "fa", "from": 1.5, "to": 3.5], ["frame": 5]]
        _ = try EditorCommands.run("build_montage", ["segments": talk, "grid": true], on: &draft, library: library)
        XCTAssertEqual(draft.clips[0].volume, 1, "речь слышна")
        XCTAssertGreaterThan(seconds(draft.clips[0].duration), 1, "фраза целиком")

        // Место длиннее любого кадра: его закрывают два, остальные не теряются.
        let long = Montage.Grid(edges: [0, 300, 2100, 2400, 2700])
        var tight = library
        for file in tight.footage.keys {
            tight.footage[file]?.takes = [Take(from: 1.5, to: 2.9, kind: .still)]
            tight.footage[file]?.hasSound = false
        }
        let picks = ["a", "c", "d", "e", "f"].map { name -> Montage.Segment in
            var piece = Montage.Segment(file: name, from: 1, to: 3)
            piece.moment = 2
            return piece
        }
        let filled = try Montage.build(picks, grid: long, in: project, tight)
        XCTAssertEqual(filled.project.clips.count, 5, filled.note)
        XCTAssertEqual(filled.project.duration, 2700, filled.note)

        // Вторая песня начинается на третьей секунде: первая на неё не заходит.
        project.music[0].start = 0
        var second = project.music[0]
        second.id = UUID()
        second.start = 1800
        project.music.append(second)
        XCTAssertLessThanOrEqual(try XCTUnwrap(Montage.grid(project, library)).length, 1800)
        // Короткий звук перед песней — не песня.
        project.music = [MusicItem(fileName: "boom", title: "Удар", sourceDuration: 900, start: 0, outPoint: 900), project.music[0]]
        project.music[1].start = 300
        XCTAssertGreaterThan(try XCTUnwrap(Montage.grid(project, library)).length, 4000)
    }

    /// Номера кадров не меняются от того, что автомонтаж переставил клипы.
    func testFrameNumbersStay() throws {
        let (project, library) = reel()
        var draft = project
        _ = try EditorCommands.run("build_montage", ["segments": [["frame": 11], ["frame": 7], ["frame": 2]], "grid": true], on: &draft, library: library)
        XCTAssertNotEqual(draft.clips.map(\.fileName), ["a", "d", "f"])
        XCTAssertEqual(library.choice(draft), library.cells)
        _ = try EditorCommands.run("build_montage", ["segments": [["frame": 3], ["frame": 9]], "grid": true], on: &draft, library: library)
        XCTAssertEqual(library.choice(draft), library.cells)
        // Много кусков: на листы попадает ограниченное число, из каждого файла поровну.
        var crowd = library
        for file in crowd.footage.keys {
            crowd.footage[file]?.pieces = (0..<40).map { Piece(from: Double($0) * 0.15, to: Double($0) * 0.15 + 0.4, shot: 0, blurred: false, light: 0.5, pan: 0) }
        }
        let cells = crowd.choice(project)
        XCTAssertEqual(cells.count, Sheet.limit)
        XCTAssertEqual(Set(Dictionary(grouping: cells, by: \.file).values.map(\.count)), [Sheet.limit / 6])
    }

    func testLiveliest() throws {
        let calm = (0..<36).map { CameraStep(time: Double($0) / 12) }
        XCTAssertEqual(try XCTUnwrap(Piece.liveliest(calm, 0, 3)).time, 1.5, accuracy: 0.1, "спокойный кусок: середина")
        var busy = calm
        for index in 26..<32 { busy[index].stir = 0.3 }
        for index in 4..<8 { busy[index].stir = 0.9; busy[index].soft = true }
        let found = try XCTUnwrap(Piece.liveliest(busy, 0, 3))
        XCTAssertEqual(found.time, 28.5 / 12, accuracy: 0.2, "размытое место не годится")
        XCTAssertGreaterThan(found.life, 0.4)
    }

    func testWantsMontage() {
        for text in ["Автомонтаж", "сделай авто-монтаж, 20 секунд", "авто монтаж", "Смонтируй ролик динамично"] { XCTAssertTrue(ChatModel.wantsMontage(text), text) }
        for text in ["Смонтируй первые два клипа встык", "сделай короче", ""] { XCTAssertFalse(ChatModel.wantsMontage(text), text) }
    }

    /// Файлы запаса не удаляются при запуске, прежний монтаж остаётся отдельным проектом.
    func testSourcesSurviveLaunch() throws {
        let store = ProjectStore()
        let original = store.project
        let file = ProjectStore.mediaDirectory.appendingPathComponent("\(UUID().uuidString).mov")
        try Data([1]).write(to: file)
        store.edit { $0.sources = [Clip(fileName: file.lastPathComponent, sourceDuration: 600, inPoint: 0, outPoint: 600)] }
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        store.keepCopy(of: original, "до автомонтажа")
        let copy = try XCTUnwrap(store.projects.first { $0.name.hasSuffix("(до автомонтажа)") })
        let next = ProjectStore()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "нужен проекту")
        XCTAssertEqual(next.currentID, store.currentID, "копия не становится открытым проектом")
        next.deleteProject(copy.id)
        next.edit { $0 = original }
        _ = ProjectStore()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
}
