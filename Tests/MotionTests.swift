import AVFoundation
import XCTest
@testable import Kadr

/// Где камера уже готова, куда она идёт, какие эмоции видно, и как это меняет монтаж.
@MainActor
final class MotionTests: XCTestCase {
    /// Повторяемый шум: тест не должен зависеть от случая.
    private struct Noise {
        var state: UInt64 = 7
        mutating func next(_ size: Double) -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return (Double(state >> 33) / Double(1 << 31) * 2 - 1) * size
        }
    }

    /// Большая картинка с пятнами: по ней «ездит» камера.
    private func picture() throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: 1920, height: 720, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(gray: 0.5, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 1920, height: 720))
        var noise = Noise()
        for _ in 0..<260 {
            context.setFillColor(gray: 0.5 + noise.next(0.45), alpha: 1)
            let x = 960 + noise.next(960), y = 360 + noise.next(360), size = 50 + noise.next(35)
            context.fillEllipse(in: CGRect(x: x, y: y, width: size, height: size))
        }
        return try XCTUnwrap(context.makeImage())
    }

    /// Кадр 640×360: центр камеры в точках картинки, наезд и наклон.
    private func shot(_ picture: CGImage, x: Double = 0, y: Double = 0, zoom: Double = 1, roll: Double = 0) throws -> GrayFrame {
        let context = try XCTUnwrap(CGContext(data: nil, width: 640, height: 360, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.interpolationQuality = .high
        context.translateBy(x: 320, y: 180)
        context.scaleBy(x: zoom, y: zoom)
        context.rotate(by: roll)
        context.translateBy(x: -960 - x, y: -360 + y)
        context.draw(picture, in: CGRect(x: 0, y: 0, width: 1920, height: 720))
        return try XCTUnwrap(GrayFrame(XCTUnwrap(context.makeImage()), side: 160))
    }

    func testAlignment() throws {
        let picture = try picture(), start = Alignment.pyramid(try shot(picture))
        func move(_ x: Double = 0, _ y: Double = 0, _ zoom: Double = 1, _ roll: Double = 0) throws -> Alignment.Result {
            try XCTUnwrap(Alignment.between(start, Alignment.pyramid(shot(picture, x: x, y: y, zoom: zoom, roll: roll))))
        }
        let still = try move()
        XCTAssertEqual([still.x, still.y, still.scale, still.roll].map { abs($0) }.max() ?? 1, 0, accuracy: 0.0005)
        // Камера ушла вправо и вниз — картинка едет влево и вверх.
        let side = try move(32, 16)
        XCTAssertEqual(side.x, -0.05, accuracy: 0.003)
        XCTAssertEqual(side.y, -0.025, accuracy: 0.003)
        XCTAssertGreaterThan(side.fit, 0.9)
        let jump = try move(110)
        XCTAssertEqual(jump.x, -110.0 / 640, accuracy: 0.005, "рывок на шестую часть кадра")
        let closer = try move(0, 0, 1.04)
        XCTAssertEqual(closer.scale, 0.04, accuracy: 0.004, "наезд")
        XCTAssertEqual(abs(try move(0, 0, 1, 0.03).roll), 0.03, accuracy: 0.004, "наклон")
        // Другая картинка не совмещается.
        let other = Alignment.between(start, Alignment.pyramid(try shot(picture, x: 480, y: 120, zoom: 1.5)))
        XCTAssertLessThan(other?.fit ?? 0, 0.5)
    }

    /// Замеры 12 раз в секунду: в каждом отрезке своя скорость и своя дрожь.
    private func steps(_ parts: [(length: Double, x: Double, y: Double, zoom: Double, shake: Double)]) -> [CameraStep] {
        var noise = Noise(), result: [CameraStep] = [], time = 0.0
        for part in parts {
            for _ in 0..<Int((part.length * 12).rounded()) {
                result.append(CameraStep(time: time + 1.0 / 24, x: part.x + noise.next(part.shake), y: part.y + noise.next(part.shake),
                                         zoom: part.zoom + noise.next(part.shake / 4)))
                time += 1.0 / 12
            }
        }
        return result
    }

    func testPhases() throws {
        // Телефон подняли, навели, повели вправо, остановили и опустили.
        let pan = Phases.takes(steps([(1, 0.1, 1.2, 0, 0.3), (0.8, 0, 0, 0, 0.03), (3, 0.16, 0, 0, 0.03), (0.6, 0, 0, 0, 0.03), (0.8, 0, -1.5, 0, 0.3)]), from: 0, to: 6.2)
        XCTAssertEqual(pan.map(\.kind), [.move], "\(pan)")
        XCTAssertEqual(pan[0].from, 1.8, accuracy: 0.25)
        XCTAssertEqual(pan[0].to, 4.8, accuracy: 0.25)
        XCTAssertEqual(pan[0].title, "камера едет вправо")

        let push = Phases.takes(steps([(1, 0, 0, 0, 0.03), (4, 0, 0, 0.04, 0.03), (0.8, 0, 0, 0, 0.03)]), from: 0, to: 5.8)
        XCTAssertEqual(push.map(\.kind), [.move], "слабый, но ровный наезд: \(push)")
        XCTAssertEqual(push[0].from, 1, accuracy: 0.3)
        XCTAssertEqual(push[0].title, "камера наезжает")

        let back = Phases.takes(steps([(2.5, 0.2, 0, 0, 0.02), (0.5, 0, 0, 0, 0.02), (2.5, -0.2, 0, 0, 0.02)]), from: 0, to: 5.5)
        XCTAssertEqual(back.map(\.title), ["камера едет вправо", "камера едет влево"], "\(back)")

        // Говорящий человек: камера стоит, у краёв толчок от кнопки записи.
        let talk = Phases.takes(steps([(0.3, 0, 0.2, 0, 0.1), (6, 0, 0, 0, 0.04), (0.3, 0, 0.2, 0, 0.1)]), from: 0, to: 6.6)
        XCTAssertEqual(talk.map(\.kind), [.still], "\(talk)")
        XCTAssertLessThan(talk[0].from, 0.7)
        XCTAssertGreaterThan(talk[0].to, 5.9)

        // Быстро навели и долго держали: рабочая часть — покой.
        let aim = Phases.takes(steps([(1, 0.9, 0, 0, 0.05), (4, 0, 0, 0, 0.03)]), from: 0, to: 5)
        XCTAssertEqual(aim.map(\.kind), [.still], "\(aim)")
        XCTAssertGreaterThan(aim[0].from, 0.95)

        // Камера стоит, а человек входит в кадр на второй секунде.
        var enters = steps([(7, 0, 0, 0, 0.02)])
        for index in enters.indices { enters[index].stir = enters[index].time > 2 && enters[index].time < 5 ? 0.06 : 0.005 }
        let action = Phases.takes(enters, from: 0, to: 7)
        XCTAssertEqual(action.map(\.kind), [.action], "\(action)")
        XCTAssertEqual(action[0].from, 1.8, accuracy: 0.3)
        XCTAssertEqual(action[0].to, 5.3, accuracy: 0.3)

        let short = Phases.takes(steps([(0.4, 0, 0, 0, 0.02)]), from: 2, to: 2.4)
        XCTAssertEqual(short.map(\.kind), [.rough], "слишком короткий план остаётся почти целиком")
        XCTAssertGreaterThan(short[0].length, 0.3)
        XCTAssertEqual(Phases.takes([], from: 0, to: 3).count, 1)
    }

    /// Настоящий файл, снятый «вертикально»: секунда покоя, проводка, остановка, рывок. Потом другой план.
    func testWatch() async throws {
        _ = ProjectStore()
        let url = ProjectStore.mediaDirectory.appendingPathComponent("\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let picture = try picture()
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 640, AVVideoHeightKey: 360])
        input.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 360, ty: 0)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for index in 0..<210 {
            let time = Double(index) / 30
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 5_000_000) }
            var created: CVPixelBuffer?
            CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_32BGRA, nil, &created)
            let buffer = try XCTUnwrap(created)
            CVPixelBufferLockBaseAddress(buffer, [])
            let context = try XCTUnwrap(CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: 640, height: 360, bitsPerComponent: 8,
                                                  bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
            // Второй план начинается на пятой секунде: та же картинка крупнее и темнее.
            let second = time >= 5
            let x = second ? -300 : -400 + clamp(time - 1, 0, 3) * 100 + max(0, time - 4.4) * 900
            context.interpolationQuality = .high
            context.translateBy(x: 320, y: 180)
            if second { context.scaleBy(x: 1.9, y: 1.9) }
            context.translateBy(x: -960 - x, y: -360)
            context.draw(picture, in: CGRect(x: 0, y: 0, width: 1920, height: 720))
            if second {
                context.setFillColor(gray: 0, alpha: 0.6)
                context.fill(CGRect(x: 0, y: 0, width: 1920, height: 720))
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            XCTAssertTrue(adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: 30)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)

        var told: [Double] = []
        let footage = try await FootageReader.watch(url, Span(from: 0, to: 7), every: 1.0 / 3, target: 3) { told.append($0) }
        XCTAssertEqual([footage.width, footage.height], [360, 640], "как на экране")
        let takes = try XCTUnwrap(footage.takes)
        let first = try XCTUnwrap(takes.first)
        XCTAssertEqual(first.kind, .move, "\(takes)")
        XCTAssertEqual(first.from, 1, accuracy: 0.25, "\(takes)")
        XCTAssertEqual(first.to, 4, accuracy: 0.3, "\(takes)")
        // Датчик повёрнут: его «вправо» на экране — «вниз».
        XCTAssertEqual(first.y, 100.0 / 640, accuracy: 0.02, "\(first)")
        XCTAssertEqual(first.x, 0, accuracy: 0.02)
        XCTAssertEqual(Set(footage.pieces.map(\.shot)), [0, 1], "смена плана: \(footage.pieces)")
        XCTAssertFalse(footage.pieces.contains { $0.from < 4.9 && $0.to > 5.05 }, "\(footage.pieces)")
        XCTAssertTrue(footage.startsLate)
        XCTAssertEqual(told, told.sorted())
        XCTAssertEqual(told.last ?? 0, 1, accuracy: 0.01)

        // Часть файла из середины: время остаётся временем файла.
        let part = try await FootageReader.watch(url, Span(from: 2, to: 4), every: 0.5, target: 3) { _ in }
        XCTAssertEqual(part.takes?.first?.from ?? 0, 2, accuracy: 0.3)
        XCTAssertEqual(part.covered, Span(from: 2, to: 4))
    }

    // MARK: - Монтаж

    private func sample() -> (Project, Library) {
        func clip(_ file: String, _ length: Int64) -> Clip { Clip(fileName: file, sourceDuration: length * 600, inPoint: 0, outPoint: length * 600) }
        var project = Project()
        project.clips = [clip("walk", 10), clip("talk", 12)]
        var library = Library()
        var walk = Footage(covered: Span(from: 0, to: 10), first: 0, width: 1080, height: 1920)
        walk.listened = true
        walk.takes = [Take(from: 2, to: 6, kind: .move, x: 0.1), Take(from: 7, to: 9.5, kind: .still)]
        walk.pieces = [Piece(from: 2, to: 6, shot: 0, blurred: false, light: 0.5, pan: 0.1, shake: 0, camera: "камера едет вправо"),
                       Piece(from: 7, to: 9.5, shot: 0, blurred: false, light: 0.5, pan: 0, shake: 0, camera: "камера стоит")]
        walk.moods = [Feeling(from: 4.5, to: 5.5, peak: 5, name: "радость", strength: 0.9)]
        var talk = Footage(covered: Span(from: 0, to: 12), first: 0, width: 1080, height: 1920)
        talk.listened = true
        talk.hasSound = true
        talk.takes = [Take(from: 3, to: 11.7, kind: .still)]
        talk.pieces = [Piece(from: 3, to: 11.7, shot: 0, blurred: false, light: 0.5, pan: 0, shake: 0, camera: "камера стоит")]
        talk.speech["ru-RU"] = Footage.Heard(words: [.init("Привет", 1, 0.5), .init("всем", 1.5, 0.5), .init("Смотрите", 6, 0.5), .init("сюда", 6.5, 0.5),
                                                     .init("Пока", 9, 0.5)], until: 12, done: true)
        talk.sounds = [Feeling(from: 6.5, to: 8, peak: 7.2, name: "смех", strength: 0.8)]
        library.footage = ["walk": walk, "talk": talk]
        return (project, library)
    }

    func testPiecesMoveToWorkingPart() throws {
        let (project, library) = sample()
        func cut(_ segments: [Montage.Segment], _ project: Project? = nil) throws -> [[Double]] {
            try Montage.build(segments, in: project ?? sample().0, library).project.clips.map { [seconds($0.inPoint), seconds($0.outPoint)] }
        }
        // Claude взял начало файла, где телефон ещё поднимают.
        XCTAssertEqual(try cut([.init(file: "walk", from: 0, to: 2)]), [[2, 4]], "та же длина, но в рабочей части")
        XCTAssertEqual(try cut([.init(file: "walk", from: 2.5, to: 4)]), [[2.5, 4]], "верный кусок не трогаем")
        XCTAssertEqual(try cut([.init(file: "walk", from: 8.5, to: 10)]), [[8, 9.5]])
        XCTAssertEqual(try cut([.init(file: "walk", from: 0, to: 9)]), [[2, 6]], "длиннее рабочей части кусок не бывает")
        // Два куска из одного места не показывают одно и то же.
        XCTAssertEqual(try cut([.init(file: "walk", from: 2, to: 3.5), .init(file: "walk", from: 0.2, to: 1.7)]), [[2, 3.5], [3.5, 5.4]], "и не режет улыбку на пике")
        // Улыбка на пятой секунде: конец сдвигается за неё.
        XCTAssertEqual(try cut([.init(file: "walk", from: 3, to: 5.1)]), [[3, 5.4]])
        // Слова важнее камеры.
        let words = try cut([.init(file: "talk", from: 0.9, to: 2.2)])
        XCTAssertEqual(words.count, 1)
        XCTAssertLessThanOrEqual(words[0][0], 1)
        XCTAssertGreaterThanOrEqual(words[0][1], 2)

        // Место, которое отметил автор, остаётся.
        var marked = project
        marked.clips[0].markers = [Marker(time: 600, text: "Вот это")]
        XCTAssertEqual(try cut([.init(file: "walk", from: 0.5, to: 1.5)], marked), [[0.5, 1.5]])
        // Вырезанное пользователем не возвращается, даже если камера там готова.
        var trimmed = project
        trimmed.clips[0].inPoint = 2400
        XCTAssertEqual(try cut([.init(file: "walk", from: 1, to: 2)], trimmed), [[4, 5.4]])

        let note = try Montage.build([.init(file: "walk", from: 0, to: 2)], in: project, library).note
        XCTAssertTrue(note.contains("начало и конец кадра уточнены: 1"), note)

        // Перебивка тоже начинается с рабочей части.
        let covered = try Montage.build([.init(file: "talk", from: 5.9, to: 7.1, cover: ("walk", 0))], in: project, library).project
        XCTAssertEqual(seconds(try XCTUnwrap(covered.overlays.first).clip.inPoint), 2, accuracy: 0.01)
        XCTAssertEqual(covered.overlays.first?.end, covered.duration)
    }

    /// Подгонка под удары не должна вернуть в ролик опускание камеры.
    func testBeatsStayInside() throws {
        var (project, library) = sample()
        project.music = [MusicItem(fileName: "song", title: "Песня", sourceDuration: 36000, start: 0, outPoint: 36000)]
        library.tunes["song"] = Tune(length: 60, rhythm: Rhythm(bpm: 120, beats: (0..<120).map { Double($0) / 2 + 0.2 }, confidence: 1))
        let built = try Montage.build([.init(file: "walk", from: 4, to: 6), .init(file: "walk", from: 7, to: 8)], in: project, library).project
        XCTAssertLessThanOrEqual(built.clips[0].outPoint, 3600, "дальше шестой секунды камеру опускают")
    }

    func testDescription() throws {
        var (project, library) = sample()
        library.footage["talk"]?.voice = Voice((0..<16000 * 12).map { index -> Float in
            let time = Double(index) / 16000
            return (time > 6 && time < 7 ? 0.5 : 0.05) * sinf(Float(index) * 0.1)
        }, rate: 16000, start: 0)
        project.clips[0].inPoint = 600
        let text = try XCTUnwrap(library.describe(project))
        for part in ["камера готова 2.00-6.00 и 7.00-9.50", "кадр 2.00-6.00: камера едет вправо", "радость, пик 5.00", "смех, пик 7.20", "громче обычного] Смотрите сюда"] {
            XCTAssertTrue(text.contains(part), "\(part)\n\(text)")
        }
        XCTAssertFalse(text.contains("0.00-2.00"), "нерабочее место не предлагаем")
        for word in ["Камера готова", "Пик не режь"] { XCTAssertTrue(ChatTools.montage.contains(word), word) }
    }

    /// Разбор версии 0.5 читается: речь из него берётся, а картинка смотрится заново.
    func testOldAnalysis() throws {
        let old = """
        {"version":1,"covered":{"from":0,"to":5},"first":0,"width":1920,"height":1080,"step":0.5,"gaze":[],"listened":true,"hasSound":true,
         "pieces":[{"from":0,"to":5,"shot":0,"blurred":false,"light":0.5,"pan":0,"faces":0,"faceHeight":0,"labels":[]}],
         "speech":{"ru-RU":{"words":[{"text":"да","start":1,"duration":0.5}],"until":5,"missed":[],"done":true}}}
        """
        let footage = try JSONDecoder().decode(Footage.self, from: Data(old.utf8))
        XCTAssertEqual(footage.words("ru-RU")?.map(\.text), ["да"])
        XCTAssertNil(footage.takes)
        XCTAssertEqual(footage.shotEnd(at: 2), 5)
        defer { try? FileManager.default.removeItem(at: Library.url("old")) }
        try Data(old.utf8).write(to: Library.url("old"))
        XCTAssertNil(Library.ready(Clip(fileName: "old", sourceDuration: 3000, inPoint: 0, outPoint: 3000)))
    }

    // MARK: - Эмоции

    func testFeelings() {
        func look(_ time: Double, _ joy: Double) -> Feeling.Look { .init(time: time, scores: [1 - joy, joy, 0, 0, 0, 0, 0, 0]) }
        let joy = [0.1, 0.6, 0.9, 0.95, 0.4, 0.7, 0.1, 0.1, 0.99, 0.1, 0.55, 0.6, 0.1]
        let found = Feeling.join(joy.enumerated().map { look(Double($0) / 2, $1) }, step: 0.5)
        XCTAssertEqual(found.map(\.name), ["радость"], "одиночный всплеск и неуверенное не считаются: \(found)")
        XCTAssertEqual(found[0].from, 0.25, accuracy: 0.01)
        XCTAssertEqual(found[0].to, 2.75, accuracy: 0.01)
        XCTAssertEqual(found[0].peak, 1.5)
        XCTAssertTrue(Feeling.join([], step: 0.5).isEmpty)

        let sounds = Reactions.join([(1, 2.5, "смех", 0.7), (1.75, 3.25, "смех", 0.9), (6, 7.5, "смех", 0.8), (1.5, 3, "крик", 0.7)])
        XCTAssertEqual(sounds.map(\.name), ["смех", "крик", "смех"])
        XCTAssertEqual([sounds[0].from, sounds[0].to, sounds[0].peak], [1, 3.25, 2.5])
    }

    /// Модель лежит в приложении и отвечает так же, как исходная FER+: числа сняты с неё на тех же картинках.
    func testFaceModel() throws {
        XCTAssertTrue(Face.isReady, "Emotions.mlmodelc нет в приложении")
        func image(_ value: (Int, Int) -> Double) throws -> CGImage {
            let bytes = (0..<64 * 64).map { UInt8(clamping: Int(value($0 % 64, $0 / 64).rounded())) }
            let data = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
            return try XCTUnwrap(CGImage(width: 64, height: 64, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: 64, space: CGColorSpaceCreateDeviceGray(),
                                         bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: data, decode: nil,
                                         shouldInterpolate: false, intent: .defaultIntent))
        }
        let whole = CGRect(x: 0, y: 0, width: 1, height: 1)
        let waves = try image { x, y in 128 + 100 * sin(Double(x) / 9) * cos(Double(y) / 7) }
        let scores = try XCTUnwrap(Face.scores(waves, whole))
        for (value, right) in zip(scores, [0.7214, 0.1322, 0.0618, 0.0750, 0.0055, 0.0004, 0.0025, 0.0012]) { XCTAssertEqual(value, right, accuracy: 0.06, "\(scores)") }
        XCTAssertEqual(scores.reduce(0, +), 1, accuracy: 0.001)

        // Верх лица остаётся верхом: светлая половина сверху.
        let split = try image { _, y in y < 32 ? 220 : 30 }
        let pixels = try XCTUnwrap(Face.crop(split, whole))
        XCTAssertGreaterThan(pixels[10 * 64 + 30], 200)
        XCTAssertLessThan(pixels[50 * 64 + 30], 50)
        XCTAssertNil(Face.crop(split, CGRect(x: 0, y: 0, width: 0.2, height: 0.2)), "слишком мелкое лицо")
    }
}
