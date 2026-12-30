import CoreImage
import XCTest
import simd
@testable import Kadr

/// Точность цвета. Ожидаемые числа посчитаны отдельной программой по опубликованным формулам, а не этим кодом.
final class ColorTests: XCTestCase {
    private typealias Pixel = SIMD3<Double>
    private let step = 1.0 / 1023   // одна ступень 10-битного сигнала
    private let context = CIContext(options: [.workingColorSpace: NSNull(), .workingFormat: CIFormat.RGBAf])

    // MARK: - CST

    /// Сигнал для линейного света 0, 0.005, 0.18, 0.9 и 4.
    private let encoded: [(Curve, [Double])] = [
        (.gamma22, [0.000000, 0.089966, 0.458656, 0.953238, 1.877862]),
        (.gamma24, [0.000000, 0.109961, 0.489437, 0.957049, 1.781797]),
        (.gamma26, [0.000000, 0.130313, 0.517090, 0.960287, 1.704361]),
        (.srgb, [0.000000, 0.061009, 0.461356, 0.954687, 1.824796]),
        (.rec709, [0.000000, 0.022500, 0.409008, 0.949110, 1.951807]),
        (.hlg, [0.000000, 0.098006, 0.436229, 0.732553, 0.968139]),
        (.pq, [0.000001, 0.150706, 0.410897, 0.569704, 0.729145]),
        (.appleLog, [0.150476, 0.178334, 0.488272, 0.681687, 0.864676]),
        (.slog3, [0.092864, 0.125974, 0.410557, 0.584453, 0.749099]),
        (.vlog, [0.125000, 0.153000, 0.423311, 0.588167, 0.743841]),
        (.logC3, [0.092809, 0.119647, 0.391007, 0.559432, 0.718702]),
        (.logC4, [0.092864, 0.107889, 0.278396, 0.417959, 0.555135]),
        (.clog, [0.125122, 0.135927, 0.343390, 0.599814, 0.879178]),
        (.clog2, [0.092864, 0.134233, 0.398255, 0.562304, 0.717736]),
        (.clog3, [0.125122, 0.136097, 0.343389, 0.564474, 0.794469]),
        (.davinci, [0.000000, 0.049698, 0.336043, 0.502784, 0.659830])
    ]

    func testCurvesMatchPublishedFormulas() {
        let light = [0, 0.005, 0.18, 0.9, 4]
        XCTAssertEqual(encoded.count, Curve.allCases.count - 2, "кроме линейной и BT.1886, равной гамме 2.4")
        for (curve, expected) in encoded {
            let signal = convert(light, from: .linear, to: curve)
            for (value, want) in zip(signal, expected) {
                XCTAssertEqual(value, want, accuracy: step, "\(curve): в сигнал")
            }
            let back = convert(expected, from: curve, to: .linear)
            for (value, want) in zip(back, light) {
                XCTAssertEqual(value, want, accuracy: 0.0004 + want * 0.004, "\(curve): в свет")
            }
            XCTAssertEqual(curve.middleGray, expected[2], accuracy: 0.00001, "\(curve): серый")
            XCTAssertEqual(convert([1], from: curve, to: .linear)[0], curve.peak, accuracy: curve.peak * 0.005, "\(curve): потолок")
        }
    }

    func testMatricesMatchManufacturers() {
        // Красный, зелёный, синий столбцы RGB -> XYZ из документов Sony, Panasonic, ARRI и Blackmagic.
        let published: [(Gamut, [Double])] = [
            (.sGamut3, [0.706483, 0.270980, -0.009678, 0.128801, 0.786606, 0.004600, 0.115172, -0.057586, 1.094136]),
            (.sGamut3Cine, [0.599084, 0.215076, -0.032066, 0.248926, 0.885069, -0.027658, 0.102446, -0.100144, 1.148782]),
            (.vGamut, [0.679644, 0.260686, -0.009310, 0.152211, 0.774894, -0.004612, 0.118600, -0.035580, 1.102980]),
            (.arriWG3, [0.638008, 0.291954, 0.002798, 0.214704, 0.823841, -0.067034, 0.097744, -0.115795, 1.153294]),
            (.arriWG4, [0.704858, 0.254524, 0, 0.129760, 0.781478, 0, 0.115837, -0.036002, 1.089058]),
            (.davinciWG, [0.700622, 0.274119, -0.098963, 0.148775, 0.873632, -0.137895, 0.101059, -0.147750, 1.325916])
        ]
        for (gamut, expected) in published {
            let m = gamut.toXYZ
            let values = [m.columns.0, m.columns.1, m.columns.2].flatMap { [$0.x, $0.y, $0.z] }
            for (value, want) in zip(values, expected) { XCTAssertEqual(value, want, accuracy: 0.000002, "\(gamut)") }
        }
        for gamut in Gamut.allCases {
            let white = gamut.toXYZ * SIMD3(1, 1, 1)
            XCTAssertEqual(white.y, 1, accuracy: 1e-9, "\(gamut): белый остаётся белым")
        }
    }

    /// Полный путь без сжатия тонов: эти же числа должен показать CST в DaVinci Resolve.
    func testCSTMatchesReference() {
        let cases: [(Encoding, Encoding, Pixel, Pixel)] = [
            (Encoding(gamut: .rec2020, curve: .appleLog), .video, [0.55, 0.45, 0.40], [0.69754, 0.39585, 0.33874]),
            (Encoding(gamut: .sGamut3Cine, curve: .slog3), .video, [0.45, 0.40, 0.35], [0.62856, 0.46626, 0.35036]),
            (Encoding(gamut: .vGamut, curve: .vlog), Encoding(gamut: .rec2020, curve: .pq),
             [0.50, 0.45, 0.40], [0.48746, 0.43819, 0.38622]),
            (Encoding(gamut: .arriWG3, curve: .logC3), Encoding(gamut: .davinciWG, curve: .davinci),
             [0.50, 0.40, 0.35], [0.43623, 0.35538, 0.31998]),
            (Encoding(gamut: .rec2020, curve: .hlg), Encoding(gamut: .rec709, curve: .srgb),
             [0.55, 0.50, 0.45], [0.62804, 0.53244, 0.48171]),
            (.video, Encoding(gamut: .rec2020, curve: .appleLog), [0.70, 0.40, 0.20], [0.55033, 0.45190, 0.31133])
        ]
        for (input, output, color, expected) in cases {
            let node = ColorNode(cst: CST(input: input, output: output, toneMap: false, fitGamut: false))
            check(run([node], input, [color])[0], expected, "\(input.curve) -> \(output.curve)")
        }
    }

    func testToneAndGamutMapping() {
        let log = Encoding(gamut: .rec2020, curve: .appleLog)
        let node = ColorNode(cst: CST(input: log))
        // Серый карты на месте, потолок Apple Log становится белым.
        let grays = run([node], log, [0.488272, 0.681687, 0.864676, 1].map { Pixel(repeating: $0) })
        for (value, want) in zip(grays, [0.48944, 0.87337, 0.97597, 1]) {
            check(value, Pixel(repeating: want), "серый", 0.002)
        }
        // Насыщенные цвета Rec.2020 не помещаются в Rec.709: без вписывания уходят в минус, с ним — нет.
        let vivid: [Pixel] = [[0.2, 0.7, 0.2], [0.75, 0.2, 0.2], [0.2, 0.2, 0.7], [0.2, 0.9, 0.9]]
        for value in run([node], log, vivid) {
            XCTAssertGreaterThanOrEqual(value.min(), 0)
            XCTAssertLessThanOrEqual(value.max(), 1.001)
        }
        let open = ColorNode(cst: CST(input: log, toneMap: false, fitGamut: false))
        XCTAssertLessThan(run([open], log, [vivid[0]])[0].min(), -0.05)
    }

    // MARK: - Коррекции

    /// Экспозиция — стопы света и в Rec.709, и в логарифме.
    func testExposureIsLinearLight() {
        let node = ColorNode(exposure: 1)
        check(run([node], .video, [Pixel(repeating: 0.489437)])[0], Pixel(repeating: 0.65332), "Rec.709")
        let log = Encoding(gamut: .rec2020, curve: .appleLog)
        check(run([node], log, [Pixel(repeating: 0.488272)])[0], Pixel(repeating: 0.570601), "Apple Log")
        // После CST сигнал уже не логарифм, и нода это знает.
        let after = run([ColorNode(cst: CST(input: log, toneMap: false)), node], log, [Pixel(repeating: 0.488272)])[0]
        check(after, Pixel(repeating: 0.65332), "после CST")
        // Баланс белого не меняет яркость серого и действует в свою сторону.
        let warm = run([ColorNode(temperature: 1)], .video, [Pixel(repeating: 0.5)])[0]
        XCTAssertGreaterThan(warm.x, 0.52)
        XCTAssertLessThan(warm.z, 0.48)
        let magenta = run([ColorNode(tint: 1)], .video, [Pixel(repeating: 0.5)])[0]
        XCTAssertGreaterThan(magenta.x, magenta.y + 0.02)
    }

    func testWheels() {
        let samples: [Pixel] = [.zero, Pixel(repeating: 0.5), Pixel(repeating: 1)]
        func result(_ change: (inout Wheels) -> Void) -> [Pixel] {
            var node = ColorNode()
            change(&node.wheels)
            return run([node], .video, samples)
        }
        let lift = result { $0.lift.master = 0.2 }
        check(lift[0], Pixel(repeating: 0.1), "Lift поднимает чёрный")
        check(lift[2], Pixel(repeating: 1), "Lift не трогает белый")
        let gain = result { $0.gain.master = 0.2 }
        check(gain[0], .zero, "Gain не трогает чёрный")
        XCTAssertGreaterThan(gain[2].x, 1.1)
        let gamma = result { $0.gamma.master = 0.5 }
        check(gamma[0], .zero, "Gamma не трогает чёрный")
        check(gamma[2], Pixel(repeating: 1), "Gamma не трогает белый")
        XCTAssertGreaterThan(gamma[1].x, 0.6)
        let offset = result { $0.offset.master = 0.2 }
        check(offset[1], Pixel(repeating: 0.6), "Offset сдвигает всё")
        // Точка вверх — к красному, влево вниз — к зелёному.
        let red = result { $0.gain.y = 1 }[1]
        XCTAssertTrue(red.x > 0.5 && red.y < 0.5 && red.z < 0.5, "\(red)")
        let green = result { $0.gain.x = -0.866; $0.gain.y = -0.5 }[1]
        XCTAssertTrue(green.y > 0.5 && green.x < 0.5 && green.z < 0.5, "\(green)")
    }

    func testCurves() {
        var curve = ToneCurve()
        XCTAssertEqual(curve.insert(x: 0.5, y: 0.7), 1)
        XCTAssertEqual(curve.function(0.5), 0.7, accuracy: 1e-9)
        XCTAssertEqual(curve.function(0), 0, accuracy: 1e-9)
        var last = -1.0
        for step in 0...200 {
            let value = curve.function(Double(step) / 200)
            XCTAssertGreaterThan(value, last, "кривая без провалов")
            last = value
        }
        curve.move(1, x: 2, y: -1)
        XCTAssertEqual(curve.points[1], CurvePoint(x: 0.99, y: 0), "точка не обгоняет соседнюю")
        curve.remove(0)
        XCTAssertEqual(curve.points.count, 3, "крайние точки остаются")

        var node = ColorNode()
        node.curves.master.points.insert(CurvePoint(x: 0.5, y: 0.7), at: 1)
        node.curves.blue.points[1].y = 0.5
        let colors: [Pixel] = [.zero, Pixel(repeating: 0.5), [0.2, 0.4, 0.8], Pixel(repeating: 1), Pixel(repeating: 1.1)]
        let master = node.curves.master.function, blue = node.curves.blue.function
        for (color, value) in zip(colors, run([node], .video, colors)) {
            check(value, [master(color.x), master(color.y), blue(master(color.z))], "кривые \(color)", 0.002)
        }
    }

    func testLut() async throws {
        // Таблица 3x3x3, которая меняет местами красный и синий и гасит зелёный вдвое.
        var text = "TITLE \"test\"\n# comment\nLUT_3D_SIZE 3\r\nDOMAIN_MIN 0 0 0\nDOMAIN_MAX 1.0 1.0 1.0\n\n"
        let steps = [0.0, 0.5, 1.0]
        for b in steps { for g in steps { for r in steps { text += "\(b) \(g / 2) \(r)\n" } } }
        let colors: [Pixel] = [[0.1, 0.6, 0.9], [0.25, 0.5, 0.75], .zero, Pixel(repeating: 1)]
        let table = try Lut.parse(text)
        for (color, value) in zip(colors, apply(table, colors)) {
            check(value, [color.z, color.y / 2, color.x], "3D LUT \(color)", 0.002)
        }
        // Одномерная: обратная линия, вход от 0 до 2.
        let line = try Lut.parse("LUT_1D_SIZE 2\nLUT_1D_INPUT_RANGE 0 2\n1 1 1\n0 0 0\n")
        for (color, value) in zip(colors, apply(line, colors)) {
            check(value, Pixel(repeating: 1) - color / 2, "1D LUT \(color)", 0.002)
        }
        // 65 — обычный размер таблиц из DaVinci Resolve.
        var big = "LUT_3D_SIZE 65\n"
        for b in 0..<65 { for g in 0..<65 { for r in 0..<65 { big += "\(Double(r) / 64) \(Double(g) / 64) \(Double(b) / 64)\n" } } }
        for (color, value) in zip(colors, apply(try Lut.parse(big), colors)) { check(value, color, "LUT 65", 0.002) }

        for broken in ["", "LUT_3D_SIZE 2\n0 0 0\n", "LUT_3D_SIZE 2\n0 0\n", "<html>"] {
            XCTAssertThrowsError(try Lut.parse(broken), broken)
        }
        // Файл проходит через медиатеку проекта и читается обратно.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("Swap.cube")
        try text.write(to: file, atomically: true, encoding: .utf8)
        let lut = try await Lut.imported(from: file)
        XCTAssertEqual(lut.title, "Swap")
        let value = run([ColorNode(lut: lut)], .video, [colors[0]])[0]
        check(value, [0.9, 0.3, 0.1], "LUT в ноде", 0.002)
    }

    /// Пока таблица читается и разбирается, экран продолжает отвечать.
    @MainActor
    func testLutDoesNotFreezeScreen() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("Big.cube")
        let rows = (0..<65 * 65 * 65).map { "\(Double($0 % 65) / 64) \(Double($0 / 65 % 65) / 64) \(Double($0 / 4225) / 64)" }
        try ("LUT_3D_SIZE 65\n" + rows.joined(separator: "\n")).write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let screen = Task { @MainActor in
            var longest = 0.0, last = Date()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000)
                longest = max(longest, Date().timeIntervalSince(last))
                last = Date()
            }
            return longest
        }
        await Task.yield()
        let start = Date()
        let lut = try await Lut.imported(from: file)
        let total = Date().timeIntervalSince(start)
        screen.cancel()
        let longest = await screen.value
        print("LUT 65: \(total) с, самая долгая пауза экрана \(longest) с")
        XCTAssertLessThan(longest, max(0.25, total / 2), "загрузка \(total) с")
        XCTAssertEqual(lut.title, "Big")
    }

    // MARK: - Маски

    func testQualifier() {
        let red: Pixel = [0.8, 0.2, 0.2], blue: Pixel = [0.2, 0.2, 0.8], gray = Pixel(repeating: 0.5)
        var node = ColorNode()
        node.wheels.offset.master = 0.2   // +0.1 к сигналу там, где действует маска
        node.mask.qualifier = .around(red: red.x, green: red.y, blue: red.z)
        XCTAssertEqual(node.mask.qualifier?.hue ?? -1, 0, accuracy: 1e-9)
        var result = run([node], .video, [red, blue, gray])
        check(result[0], red + 0.1, "красный выбран")
        check(result[1], blue, "синий не тронут")
        check(result[2], gray, "серый не тронут")
        node.mask.inverted = true
        result = run([node], .video, [red, blue])
        check(result[0], red, "наоборот: красный не тронут")
        check(result[1], blue + 0.1, "наоборот: синий выбран")
        node.showsMask = true
        check(run([node], .video, [blue])[0], Pixel(repeating: 1), "вид маски")
        node.showsMask = false
        node.mask.inverted = false
        node.mask.qualifier = .around(red: 0.2, green: 0.2, blue: 0.8)
        XCTAssertEqual(node.mask.qualifier?.hue ?? -1, 2.0 / 3, accuracy: 1e-9)
        check(run([node], .video, [blue])[0], blue + 0.1, "синий выбран")
        node.mask.qualifier = .around(red: 0.5, green: 0.5, blue: 0.5)
        result = run([node], .video, [gray, red])
        check(result[0], gray + 0.1, "серый выбран")
        check(result[1], red, "красный насыщен, не выбран")
        node.mask.qualifier = Qualifier()
        check(run([node], .video, [red])[0], red + 0.1, "без ограничений выбрано всё")
    }

    func testWindow() {
        let area = CGRect(x: 0, y: 0, width: 200, height: 100)
        let image = CIImage(color: .black).cropped(to: area)
        var node = ColorNode()
        node.wheels.offset.master = 1   // чёрный станет 0.5
        node.mask.window = Window(x: 0.25, y: 0.25, width: 0.2, height: 0.4, softness: 0)
        /// Точка в долях от левого верхнего угла.
        func value(_ x: Double, _ y: Double, at time: Int64 = 0) -> Double {
            var output = [Float](repeating: -1, count: 4)
            let spot = CGRect(x: Int(x * 200), y: Int((1 - y) * 100), width: 1, height: 1)
            context.render(Grader.apply([node], to: image, encoding: .video, time: time).image, toBitmap: &output, rowBytes: 16,
                           bounds: spot, format: .RGBAf, colorSpace: nil)
            return Double(output[0])
        }
        XCTAssertEqual(value(0.25, 0.25), 0.5, accuracy: step, "внутри овала")
        XCTAssertEqual(value(0.33, 0.25), 0.5, accuracy: step, "по ширине помещается")
        XCTAssertEqual(value(0.25, 0.75), 0, accuracy: step, "снизу пусто: ноль координат сверху")
        XCTAssertEqual(value(0.33, 0.41), 0, accuracy: step, "угол овала")
        node.mask.window?.shape = .rectangle
        XCTAssertEqual(value(0.33, 0.41), 0.5, accuracy: step, "угол прямоугольника")
        // Поворот на 90 градусов идёт в пикселях: было 40x40, станет таким же.
        node.mask.window?.rotation = 90
        XCTAssertEqual(value(0.33, 0.41), 0.5, accuracy: step)
        node.mask.window?.rotation = 0
        node.mask.window?.track = [Window.Step(time: 0, dx: 0, dy: 0, scale: 1), Window.Step(time: 600, dx: 0.5, dy: 0.5, scale: 1)]
        XCTAssertEqual(value(0.25, 0.25), 0.5, accuracy: step)
        XCTAssertEqual(value(0.25, 0.25, at: 600), 0, accuracy: step)
        XCTAssertEqual(value(0.75, 0.75, at: 600), 0.5, accuracy: step, "форма ушла за объектом")
        XCTAssertEqual(value(0.5, 0.5, at: 300), 0.5, accuracy: step, "между точками — плавно")
        node.mask.window = Window(shape: .gradient, height: 1)
        XCTAssertEqual(value(0.5, 0.01), 0.5, accuracy: 0.01, "градиент: верх полностью")
        XCTAssertEqual(value(0.5, 0.99), 0, accuracy: 0.01, "низ не тронут")
    }

    func testFrameTransform() {
        var clip = Clip(fileName: "a", sourceDuration: 600, inPoint: 0, outPoint: 600)
        clip.fill = false
        let source = CGSize(width: 1920, height: 1080), canvas = CGSize(width: 1080, height: 1920)
        func place(_ x: Double, _ y: Double) -> CGPoint {
            CGPoint(x: x, y: y).applying(clip.frameTransform(source: source, canvas: canvas, at: 0))
        }
        XCTAssertEqual(place(0.5, 0.5), CGPoint(x: 0.5, y: 0.5))
        XCTAssertEqual(place(0, 0).x, 0, accuracy: 1e-9)
        XCTAssertEqual(place(0, 0).y, 0.5 - 607.5 / 1920 / 2, accuracy: 1e-9, "вписано по ширине")
        clip.placement = Placement(scale: 0.5, x: 0.25, y: -0.25)
        XCTAssertEqual(place(0.5, 0.5).x, 0.75, accuracy: 1e-9)
        XCTAssertEqual(place(0.5, 0.5).y, 0.25, accuracy: 1e-9)
        XCTAssertEqual(place(1, 0.5).x, 1, accuracy: 1e-9)
    }

    func testScopes() throws {
        var created: CVPixelBuffer?
        CVPixelBufferCreate(nil, 480, 400, kCVPixelFormatType_32BGRA, nil, &created)
        let buffer = try XCTUnwrap(created)
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        // Левая половина серая 25%, правая красная 75%.
        for y in 0..<400 {
            for x in 0..<480 {
                let color: [UInt8] = x < 240 ? [64, 64, 64, 255] : [0, 0, 191, 255]
                for c in 0..<4 { base[y * CVPixelBufferGetBytesPerRow(buffer) + x * 4 + c] = color[c] }
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        func rows(_ kind: ScopeKind, column: Int, channel: Int) -> [Int] {
            let picture = ScopePicture(kind, buffer)
            return (0..<ScopePicture.height).filter { picture.counts[($0 * ScopePicture.width + column) * 3 + channel] > 0 }
        }
        XCTAssertEqual(rows(.waveform, column: 30, channel: 0), [119], "серый 25% на четверти высоты")
        XCTAssertEqual(rows(.waveform, column: 200, channel: 0), [134], "яркость красного 0.2126 * 0.75")
        XCTAssertEqual(rows(.parade, column: 70, channel: 0), [40], "красный канал справа в первой трети")
        XCTAssertEqual(rows(.parade, column: 150, channel: 1), [159], "зелёного в красном нет")
        let vector = ScopePicture(.vectorscope, buffer)
        let center = [79, 80].flatMap { row in [119, 120].map { vector.counts[(row * 240 + $0) * 3] } }
        XCTAssertGreaterThan(center.reduce(0, +), 1000, "серый в центре")
        XCTAssertFalse(rows(.vectorscope, column: 106, channel: 0).filter { $0 < 40 }.isEmpty, "красный вверху слева")
        let histogram = ScopePicture(.histogram, buffer)
        XCTAssertGreaterThan(histogram.counts[60 * 3 + 1], 1000)
        XCTAssertGreaterThan(histogram.counts[179 * 3], 1000)
        XCTAssertEqual(rows(.overlay, column: 200, channel: 0), [40], "в режиме RGB каналы не смешиваются")
        XCTAssertEqual(rows(.overlay, column: 200, channel: 1), [159])

        // CIE: серый в белой точке D65, чистый красный в вершине охвата Rec.709.
        let chroma = ScopePicture(.chromaticity, buffer)
        func hits(_ x: Double, _ y: Double) -> UInt32 {
            let place = ScopePicture.chromaPlace(x, y)
            let column = Int(place.across * Double(ScopePicture.width)), row = Int((1 - place.up) * Double(ScopePicture.height - 1) + 0.5)
            var sum: UInt32 = 0
            for r in row - 1...row + 1 { for c in column - 1...column + 1 { sum += chroma.counts[(r * ScopePicture.width + c) * 3] } }
            return sum
        }
        XCTAssertGreaterThan(hits(0.3127, 0.3290), 1000)
        XCTAssertGreaterThan(hits(0.64, 0.33), 1000)
        for kind in ScopeKind.allCases { XCTAssertNotNil(ScopePicture(kind, buffer).image(kind)) }
    }

    // MARK: - Копирование

    func testCopyAndPasteNodes() {
        let hlg = CST(input: Encoding(gamut: .rec2020, curve: .hlg)), log = CST(input: Encoding(gamut: .rec2020, curve: .appleLog))
        func clip(_ nodes: [ColorNode]) -> Clip {
            var clip = Clip(fileName: "a", sourceDuration: 1200, inPoint: 0, outPoint: 1200)
            clip.nodes = nodes
            return clip
        }
        var tracked = ColorNode(exposure: 1)
        tracked.mask.window = Window(track: [Window.Step(time: 0, dx: 0.1, dy: 0, scale: 1)])
        let source = clip([tracked, ColorNode(cst: hlg), ColorNode(contrast: 1.2), ColorNode(saturation: 0.5, join: .parallel)])
        var project = Project(clips: [source, clip([ColorNode()]), clip([ColorNode(), ColorNode(cst: log)]), clip([ColorNode(), ColorNode(cst: hlg)])])
        let ids = project.clips.map(\.id)

        // Одна нода: место и соединение остаются, слежение за чужим объектом не копируется.
        let one = CopiedNodes(node: tracked)
        XCTAssertEqual(project.paste(one, into: ids[1], at: 0), 0)
        XCTAssertEqual(project.clips[1].nodes[0].exposure, 1)
        XCTAssertEqual(project.clips[1].nodes[0].mask.window?.track, [])
        XCTAssertEqual(project.paste(one, into: ids[2], at: 1), 2, "вместо CST нода не вставляется, а встаёт следом")
        XCTAssertEqual(project.clips[2].nodes.map { $0.cst == nil }, [true, false, true])

        // Весь граф сразу во все клипы: перевод цвета у каждого свой.
        project.pasteEverywhere(CopiedNodes(graph: source.nodes), at: 0)
        XCTAssertEqual(project.clips[1].nodes.map(\.cst), [nil, nil, nil], "обычному видео чужая CST не нужна")
        XCTAssertEqual(project.clips[1].nodes.map(\.join), [.serial, .serial, .parallel])
        XCTAssertEqual(project.clips[2].nodes.map(\.cst), [nil, log, nil, nil])
        XCTAssertEqual(project.clips[3].nodes.map(\.cst), [nil, hlg, nil, nil])
        XCTAssertEqual(project.clips.map { $0.nodes.last?.saturation }, [0.5, 0.5, 0.5, 0.5])

        // С обычного видео на HDR: сначала перевод цвета, потом правки.
        project.paste(CopiedNodes(graph: [ColorNode(exposure: 0.5)]), into: ids[3], at: 0)
        XCTAssertEqual(project.clips[3].nodes.map(\.cst), [nil, hlg, nil])
        XCTAssertEqual(project.clips[3].nodes[2].exposure, 0.5)
        XCTAssertEqual(project.previousClip(ids[1])?.id, ids[0])
        XCTAssertNil(project.previousClip(ids[0]))
    }

    // MARK: - Граф

    func testGraphMixing() {
        let gray = Pixel(repeating: 0.4)
        func offset(_ level: Double, _ join: Join = .serial, strength: Double = 1) -> ColorNode {
            var node = ColorNode(join: join, strength: strength)
            node.wheels.offset.master = level   // сдвиг сигнала на половину уровня
            return node
        }
        func value(_ nodes: [ColorNode]) -> Double { run(nodes, .video, [gray])[0].x }
        XCTAssertEqual(value([ColorNode(), ColorNode(join: .parallel), ColorNode()]), 0.4, accuracy: 0.00001, "нейтральный граф")
        XCTAssertEqual(value([offset(0.2), offset(0.1)]), 0.55, accuracy: step, "по очереди")
        XCTAssertEqual(value([offset(0.2), offset(0.1, .parallel)]), 0.55, accuracy: step, "вклады складываются")
        XCTAssertEqual(value([offset(0.2), ColorNode(join: .parallel)]), 0.5, accuracy: step, "нейтральная ветка ничего не меняет")
        XCTAssertEqual(value([offset(0.2), offset(0.6, .layer)]), 0.7, accuracy: step, "непрозрачный слой закрывает нижнюю ноду")
        XCTAssertEqual(value([offset(0.2), offset(0.6, .layer, strength: 0.5)]), 0.6, accuracy: step, "полупрозрачный — смешивает")
        XCTAssertEqual(value([offset(0.2, strength: 0.5)]), 0.45, accuracy: step)
        var off = offset(0.2)
        off.enabled = false
        XCTAssertEqual(value([off]), 0.4, accuracy: 0.00001)
    }

    func testGraphEditing() throws {
        var nodes = [ColorNode()]
        XCTAssertEqual(nodes.insertNode(ColorNode(join: .parallel), after: 0), 1)
        XCTAssertEqual(nodes.insertNode(ColorNode(exposure: 1), after: 0), 2, "последовательная встаёт после всего столбца")
        XCTAssertEqual(nodes.insertNode(ColorNode(join: .layer), after: 2), 3)
        XCTAssertEqual(nodes.groups, [0..<2, 2..<4])
        nodes.removeNode(at: 2)
        XCTAssertEqual(nodes.map(\.join), [.serial, .parallel, .serial], "слой занял место удалённой ноды")
        nodes.removeNode(at: 0)
        XCTAssertEqual(nodes.count, 3, "первая нода остаётся")

        nodes[1].wheels.gain = Wheel(x: 0.1, y: 0.2, master: 0.3)
        nodes[2].cst = CST(input: Encoding(gamut: .rec2020, curve: .appleLog))
        let copy = try JSONDecoder().decode([ColorNode].self, from: JSONEncoder().encode(nodes))
        XCTAssertEqual(copy, nodes)
    }

    // MARK: - Помощники

    private func check(_ value: Pixel, _ expected: Pixel, _ text: String, _ accuracy: Double = 1.0 / 1023) {
        for i in 0..<3 { XCTAssertEqual(value[i], expected[i], accuracy: accuracy, "\(text): \(value) вместо \(expected)") }
    }

    private func convert(_ values: [Double], from: Curve, to: Curve) -> [Double] {
        let cst = CST(input: Encoding(gamut: .rec709, curve: from), output: Encoding(gamut: .rec709, curve: to),
                      toneMap: false, fitGamut: false)
        // HLG смешивает каналы через яркость Rec.2020, у серого она равна самому значению.
        return run([ColorNode(cst: cst)], cst.input, values.map { Pixel(repeating: $0) }).map(\.x)
    }

    private func run(_ nodes: [ColorNode], _ encoding: Encoding, _ colors: [Pixel]) -> [Pixel] {
        render(colors) { Grader.apply(nodes, to: $0, encoding: encoding).image }
    }

    private func apply(_ table: Lut.Table, _ colors: [Pixel]) -> [Pixel] {
        render(colors) { Lut.apply(table, to: $0) }
    }

    /// Прогоняет цвета через GPU во float, без перевода цвета.
    private func render(_ colors: [Pixel], _ change: (CIImage) -> CIImage) -> [Pixel] {
        colors.map { color in
            let area = CGRect(x: 0, y: 0, width: 1, height: 1)
            // Чёрный пиксель плюс смещение: точные числа без файлов и перевода цвета.
            let image = CIImage(color: .black).cropped(to: area).applyingFilter("CIColorMatrix", parameters: [
                "inputBiasVector": CIVector(x: color.x, y: color.y, z: color.z, w: 0)
            ])
            var output = [Float](repeating: -1, count: 4)
            context.render(change(image), toBitmap: &output, rowBytes: 16,
                           bounds: area, format: .RGBAf, colorSpace: nil)
            return Pixel(Double(output[0]), Double(output[1]), Double(output[2]))
        }
    }
}
