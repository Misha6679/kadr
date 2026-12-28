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
        XCTAssertEqual(nodes.count, 3, "нода из Cut остаётся")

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

    /// Прогоняет цвета через граф на GPU во float, без перевода цвета.
    private func run(_ nodes: [ColorNode], _ encoding: Encoding, _ colors: [Pixel]) -> [Pixel] {
        let floats = colors.flatMap { [Float($0.x), Float($0.y), Float($0.z), 1] }
        let row = colors.count * 16
        let size = CGSize(width: colors.count, height: 1)
        let image = CIImage(bitmapData: floats.withUnsafeBytes { Data($0) }, bytesPerRow: row, size: size,
                            format: .RGBAf, colorSpace: nil)
        var output = [Float](repeating: 0, count: colors.count * 4)
        context.render(Grader.apply(nodes, to: image, encoding: encoding), toBitmap: &output, rowBytes: row,
                       bounds: CGRect(origin: .zero, size: size), format: .RGBAf, colorSpace: nil)
        return colors.indices.map { Pixel(Double(output[$0 * 4]), Double(output[$0 * 4 + 1]), Double(output[$0 * 4 + 2])) }
    }
}
