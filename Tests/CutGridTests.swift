import XCTest
@testable import Kadr

/// Удары песни, сетка склеек под них, поиск образца в песне и перенос его ритма на другую.
@MainActor
final class CutGridTests: XCTestCase {
    private let rate = 22050.0

    /// Повторяемый шум: тест не должен зависеть от случая.
    private struct Noise {
        var state: UInt64
        mutating func next(_ size: Double) -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return (Double(state >> 33) / Double(1 << 31) * 2 - 1) * size
        }
    }

    /// Бочка — низкий затухающий тон со щелчком, тарелка — короткое шипение.
    private func drum(_ sound: inout [Float], at time: Double, low: Bool, level: Float, _ noise: inout Noise) {
        let start = Int((time * rate).rounded())
        let length = low ? 4000 : 900
        var last: Float = 0
        for index in 0..<length where start + index < sound.count {
            let age = Float(index)
            let hiss = Float(noise.next(1))
            var value: Float = 0
            if low {
                let tone: Float = sinf(age * 0.0157) * expf(-age / 1300)
                let click: Float = 0.5 * hiss * expf(-age / 60)
                value = tone + click
            } else {
                value = (hiss - last) * expf(-age / 250)
            }
            last = hiss
            sound[start + index] += level * value
        }
    }

    /// Шестнадцать секунд, 120 ударов в минуту: четыре секунды тихих частых тарелок, потом бочка на каждый удар.
    private func song() -> (sound: [Float], quiet: [Double], loud: [Double]) {
        var noise = Noise(state: 7)
        var sound = [Float](repeating: 0, count: Int(16 * rate))
        for index in sound.indices { sound[index] = Float(noise.next(0.001)) }
        let quiet = (0..<16).map { 0.103 + Double($0) * 0.25 }
        let loud = (0..<23).map { 4.103 + Double($0) * 0.5 }
        for time in quiet { drum(&sound, at: time, low: false, level: 0.05, &noise) }
        for time in loud {
            drum(&sound, at: time, low: true, level: 0.8, &noise)
            drum(&sound, at: time + 0.25, low: false, level: 0.05, &noise)
        }
        return (sound, quiet, loud)
    }

    private func lengths(_ grid: [Double], from: Double = 0, to: Double = 1000) -> [Double] {
        zip(grid, grid.dropFirst()).filter { $0 >= from && $1 <= to }.map { $1 - $0 }
    }

    private func middle(_ values: [Double]) -> Double { values.isEmpty ? 0 : values.sorted()[values.count / 2] }

    /// Правила, которые не нарушаются ни на какой песне.
    private func check(_ grid: [Double], from: Double, to: Double, _ name: String) {
        XCTAssertEqual(grid.first ?? -1, from, name)
        XCTAssertEqual(grid.last ?? -1, to, name)
        for length in lengths(grid, from: from, to: to) {
            XCTAssertGreaterThan(length, 0.1499, name)
            XCTAssertLessThan(length, 2.5001, name)
        }
    }

    // MARK: - Удары

    func testListen() {
        let (sound, quiet, loud) = song()
        let heard = CutGrid.listen(sound, rate: rate)
        XCTAssertEqual(heard.pulse.count, 1600)
        for time in quiet + loud {
            let near = heard.hits.map { abs($0.time - time) }.min() ?? 1
            XCTAssertLessThan(near, 0.015, "удар \(time) найден не там")
        }
        let intro = heard.hits.filter { $0.time < 4 }.map(\.power)
        let main = heard.hits.filter { hit in loud.contains { abs($0 - hit.time) < 0.02 } }.map(\.power)
        XCTAssertGreaterThan(intro.min() ?? 0, 0.2, "тихое вступление слышно: \(intro)")
        XCTAssertLessThan(intro.max() ?? 1, 0.6, "но оно слабее основной части: \(intro)")
        XCTAssertGreaterThan(main.min() ?? 0, 0.7, "\(main)")

        XCTAssertTrue(CutGrid.listen([Float](repeating: 0, count: 50_000), rate: rate).pulse.isEmpty, "тишина")
        XCTAssertTrue(CutGrid.listen([], rate: rate).hits.isEmpty)
        XCTAssertTrue(CutGrid.listen([Float](repeating: 0.1, count: 1100), rate: rate).hits.isEmpty, "короче одного замера")
        let tone = (0..<44100).map { index -> Float in 0.3 * sinf(Float(index) * 0.0627) }
        XCTAssertTrue(CutGrid.listen(tone, rate: rate).hits.isEmpty, "у ровного тона ударов нет")
    }

    /// Шаг разбора чуть длиннее 10 мс: за сорок секунд ошибка была бы 0,09 с.
    func testClock() {
        var noise = Noise(state: 3)
        var sound = [Float](repeating: 0, count: Int(40 * rate))
        for time in [1.0, 20.0, 38.5] { drum(&sound, at: time, low: false, level: 0.5, &noise) }
        let heard = CutGrid.listen(sound, rate: rate)
        XCTAssertEqual(heard.pulse.count, 4000)
        XCTAssertEqual(heard.hits.last?.time ?? 0, 38.5, accuracy: 0.015)
        guard heard.pulse.count >= 3900 else { return }
        let part = Array(heard.pulse[3800..<3900])
        let top = part.firstIndex(of: part.max() ?? 0) ?? 0
        XCTAssertEqual(Double(3800 + top) / 100, 38.5, accuracy: 0.021)
    }

    // MARK: - Сетка

    /// Быстрое вступление — кадр в полудара, основная часть — кадр на удар, и всё на ударах.
    func testIntroIsFaster() throws {
        let (sound, quiet, loud) = song()
        let hits = CutGrid.listen(sound, rate: rate).hits
        let rhythm = try XCTUnwrap(BeatFinder.find(sound, rate: rate))
        let grid = CutGrid.plan(hits, rhythm: rhythm, from: 0, to: 16)
        check(grid, from: 0, to: 16, "песня")
        XCTAssertEqual(middle(lengths(grid, to: 4.15)), 0.25, accuracy: 0.03, "\(grid)")
        XCTAssertEqual(middle(lengths(grid, from: 4.05)), 0.5, accuracy: 0.03, "\(grid)")
        XCTAssertTrue(grid.contains { abs($0 - loud[0]) < 0.015 }, "первый сильный удар — всегда новый кадр")
        var all = quiet + loud
        for time in loud { all.append(time + 0.25) }
        for cut in grid.dropFirst().dropLast() { XCTAssertLessThan(all.map { abs($0 - cut) }.min() ?? 1, 0.015, "склейка \(cut) мимо удара") }

        // Ролик берёт песню с середины: там это не вступление.
        let later = CutGrid.plan(hits, rhythm: rhythm, from: 6.2, to: 13)
        check(later, from: 6.2, to: 13, "середина")
        XCTAssertEqual(middle(lengths(later)), 0.5, accuracy: 0.03, "\(later)")
    }

    private func beat(_ bpm: Double, _ count: Int) -> Rhythm {
        Rhythm(bpm: bpm, beats: (0..<count).map { 0.1 + Double($0) * 60 / bpm }, confidence: 1)
    }

    private func row(_ step: Double, _ count: Int, from: Double = 0.1, power: (Int) -> Double) -> [Hit] {
        (0..<count).map { Hit(time: from + Double($0) * step, power: power($0)) }
    }

    func testPace() {
        func usual(_ hits: [Hit], _ rhythm: Rhythm?, _ to: Double, _ name: String) -> Double {
            let grid = CutGrid.plan(hits, rhythm: rhythm, from: 0, to: to)
            check(grid, from: 0, to: to, name)
            return middle(lengths(grid))
        }
        XCTAssertEqual(usual(row(0.5, 40) { _ in 1 }, beat(120, 40), 20, "ровный"), 0.5, accuracy: 0.01)
        XCTAssertEqual(usual(row(0.25, 80) { _ in 1 }, beat(120, 40), 20, "восьмые"), 0.5, accuracy: 0.01, "равные удары чаще ритма не значат, что резать надо чаще")
        XCTAssertEqual(usual(row(60.0 / 170, 56) { _ in 1 }, beat(170, 56), 20, "170"), 120.0 / 170, accuracy: 0.01, "слишком быстрый счёт — через один")
        // Баллада 70 ударов в минуту: BeatFinder считает её вдвое чаще, а кадр всё равно меняется на настоящий удар.
        XCTAssertEqual(usual(row(30.0 / 70, 46) { $0 % 2 == 0 ? 0.9 : 0.15 }, beat(140, 46), 20, "баллада"), 60.0 / 70, accuracy: 0.01)
        // Провал: удары редкие или слабые.
        XCTAssertEqual(usual(row(1, 20) { _ in 0.5 }, beat(120, 40), 20, "редкие"), 1, accuracy: 0.01)
        let weak = usual(row(0.5, 40) { _ in 0.2 }, beat(120, 40), 20, "слабые")
        XCTAssertGreaterThanOrEqual(weak, 0.99)
        XCTAssertLessThanOrEqual(weak, 1.51)

        // Ритма нет: промежутки между сильными ударами.
        var noise = Noise(state: 11)
        var time = 0.4
        var uneven: [Hit] = []
        while time < 29.5 {
            uneven.append(Hit(time: time, power: 0.9))
            time += 0.85 + noise.next(0.6)
        }
        let wild = usual(uneven, nil, 30, "неровные удары")
        XCTAssertGreaterThan(wild, 0.6)
        XCTAssertLessThan(wild, 1.4)
    }

    /// Барабанная дробь после провала: сильных ударов нет, а потом они возвращаются.
    func testBuildup() {
        var hits = row(0.5, 16) { _ in 1 }
        hits += row(2, 4, from: 8.1) { _ in 0.4 }
        hits += row(0.25, 16, from: 16.1) { _ in 0.5 }
        hits += row(0.5, 16, from: 20.1) { _ in 1 }
        let grid = CutGrid.plan(hits, rhythm: beat(120, 56), from: 0, to: 28)
        check(grid, from: 0, to: 28, "разгон")
        XCTAssertEqual(middle(lengths(grid, to: 8)), 0.5, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(middle(lengths(grid, from: 9, to: 16)), 0.99, "\(grid)")
        XCTAssertEqual(middle(lengths(grid, from: 16, to: 20.2)), 0.25, accuracy: 0.01, "\(grid)")
        XCTAssertEqual(middle(lengths(grid, from: 20)), 0.5, accuracy: 0.01)
    }

    func testPlanEdges() {
        let none = CutGrid.plan([], rhythm: nil, from: 2, to: 6.4)
        XCTAssertEqual(none.count, 5)
        for length in lengths(none) { XCTAssertEqual(length, 1.1, accuracy: 0.001, "ударов нет — ровные куски") }
        let hits = row(0.5, 360) { _ in 1 }
        XCTAssertEqual(CutGrid.plan(hits, rhythm: nil, from: 1, to: 1.4), [1, 1.4])
        XCTAssertEqual(CutGrid.plan(hits, rhythm: nil, from: 3, to: 3), [3, 3])
        check(CutGrid.plan(hits, rhythm: beat(120, 360), from: 0, to: 180), from: 0, to: 180, "три минуты")
        // Песня кончилась раньше: дальше ровные куски, а не один длинный.
        check(CutGrid.plan(hits, rhythm: nil, from: 175, to: 190), from: 175, to: 190, "после конца")
        check(CutGrid.plan([Hit(time: 5, power: 1)], rhythm: nil, from: 0, to: 12), from: 0, to: 12, "один удар")
    }

    // MARK: - Образец

    /// Огибающая песни: одинаковый бит 120, а между ударами у каждой песни своё.
    private func pulse(_ seconds: Int, _ seed: UInt64) -> [UInt8] {
        let shape: [Double] = [0.6, 1, 0.7, 0.3]
        var noise = Noise(state: seed)
        var result: [Double] = []
        for _ in 0..<(seconds * 100) { result.append(20 + noise.next(15)) }
        for quarter in 0..<seconds * 8 {
            let strong = quarter % 4 == 0
            if !strong, noise.next(1) <= 0.2 { continue }
            let height: Double = strong ? 190 + noise.next(30) : 100 + noise.next(60)
            let place = Int(Double(quarter) * 12.5) + 5
            for step in 0..<4 where place + step < result.count { result[place + step] += height * shape[step] }
        }
        return result.map { value -> UInt8 in UInt8(clamp(value, 0, 255)) }
    }

    /// Другая громкость и шум поверх.
    private func worse(_ pulse: ArraySlice<UInt8>, _ size: Double) -> [UInt8] {
        var noise = Noise(state: 99)
        return pulse.map { value -> UInt8 in
            let changed: Double = Double(value) * 0.8 + 20 + noise.next(size)
            return UInt8(clamp(changed, 0, 255))
        }
    }

    func testOffset() throws {
        let song = pulse(60, 1)
        func place(_ sample: [UInt8], _ song: [UInt8]) throws -> Double { try XCTUnwrap(CutGrid.offset(of: sample, in: song)) }
        XCTAssertEqual(try place(song, song), 0)
        XCTAssertEqual(try place(Array(song[2345..<3545]), song), 23.45, accuracy: 0.011)
        XCTAssertEqual(try place(Array(song[4100..<4600]), song), 41, accuracy: 0.011, "пять секунд")
        XCTAssertEqual(try place(worse(song[2345..<3545], 25), song), 23.45, accuracy: 0.011, "тише и с шумом")
        XCTAssertEqual(try place(Array(song[0..<1500]), Array(song[400...])), -4, accuracy: 0.011, "песня начинается позже образца")
        XCTAssertEqual(try place(song, Array(song[1000..<2500])), -10, accuracy: 0.011, "образец длиннее песни")

        XCTAssertNil(CutGrid.offset(of: Array(song[2345..<3545]), in: pulse(60, 2)), "тот же темп, другая песня")
        XCTAssertNil(CutGrid.offset(of: Array(song[2345..<3545]), in: pulse(60, 3)))
        XCTAssertNil(CutGrid.offset(of: Array(song[0..<300]), in: song), "слишком короткий образец")
        XCTAssertNil(CutGrid.offset(of: [UInt8](repeating: 0, count: 1000), in: song), "тишина")
        XCTAssertNil(CutGrid.offset(of: [], in: []))
    }

    /// Та же запись по звуку: образец обрезан посреди шага, тише и с шумом площадки.
    func testOffsetBySound() {
        var noise = Noise(state: 21)
        var sound = [Float](repeating: 0, count: Int(20 * rate))
        for index in 0..<80 {
            let time = 0.1 + Double(index) * 0.25
            if index % 2 == 0 {
                let level = Float(0.6 + noise.next(0.3))
                drum(&sound, at: time, low: true, level: level, &noise)
            }
            if noise.next(1) > -0.2 {
                let level = Float(0.2 + noise.next(0.15))
                drum(&sound, at: time + 0.125, low: false, level: level, &noise)
            }
        }
        var sample = Array(sound[110_333..<264_683])      // с 5,004 с, семь секунд
        for index in sample.indices {
            let hiss = Float(noise.next(0.001))
            sample[index] = 0.2 * sample[index] + hiss
        }
        let found = CutGrid.offset(of: CutGrid.listen(sample, rate: rate).pulse, in: CutGrid.listen(sound, rate: rate).pulse)
        XCTAssertEqual(found ?? -100, 110_333 / rate, accuracy: 0.016)
    }

    // MARK: - Перенос ритма

    func testTransfer() {
        let cuts = [0.3, 0.8, 1.3, 2.3, 2.8]
        let hits = row(0.5, 60, from: 0.05) { _ in 1 }
        // Образец 3,2 с: кадры 0,3, 0,5, 0,5, 1, 0,5 и 0,4. Ударов нет — длины те же.
        let same = CutGrid.transfer(cuts, length: 3.2, onto: [], from: 10, to: 13.2)
        for (value, right) in zip(same, [10, 10.3, 10.8, 11.3, 12.3, 12.8, 13.2]) { XCTAssertEqual(value, right, accuracy: 0.001) }
        XCTAssertEqual(same.count, 7)
        let edged: [Double] = [0, 0.3, 0.8, 1.3, 2.3, 2.8, 3.2]
        XCTAssertEqual(CutGrid.transfer(edged, length: 3.2, onto: [], from: 10, to: 13.2), same, "края образца склейками не считаются")

        // Удар в 0,05 с от склейки притягивает её, в 0,2 с — нет.
        let pulled = CutGrid.transfer([1, 2], length: 3, onto: [Hit(time: 1.05, power: 1), Hit(time: 2.25, power: 1)], from: 0, to: 3)
        for (value, right) in zip(pulled, [0, 1.05, 2.05, 3]) { XCTAssertEqual(value, right, accuracy: 0.001) }
        // У короткого кадра допуск — треть его длины.
        let short = CutGrid.transfer([1, 1.15], length: 2, onto: [Hit(time: 1.08, power: 1)], from: 0, to: 2)
        XCTAssertEqual(short[1], 1, accuracy: 0.001)
        let weak = CutGrid.transfer([1, 2], length: 3, onto: [Hit(time: 1.05, power: 0.12)], from: 0, to: 3)
        XCTAssertEqual(weak[1], 1, accuracy: 0.001, "шорох — не удар")

        // Новая часть длиннее: повторяется середина, без первого и последнего кадра.
        let long = lengths(CutGrid.transfer(cuts, length: 3.2, onto: [], from: 0, to: 9))
        for (value, right) in zip(long, [0.3, 0.5, 0.5, 1, 0.5, 0.5, 0.5, 1, 0.5, 0.5, 0.5, 1, 0.5]) { XCTAssertEqual(value, right, accuracy: 0.001, "\(long)") }
        XCTAssertGreaterThan(long.last ?? 0, 0.2999)
        // Короче: обрезано, без огрызка в конце.
        let cropped = CutGrid.transfer(cuts, length: 3.2, onto: [], from: 0, to: 1.5)
        for (value, right) in zip(cropped, [0, 0.3, 0.8, 1.5]) { XCTAssertEqual(value, right, accuracy: 0.001) }
        XCTAssertEqual(cropped.count, 4)

        // На любой длине: по возрастанию, не чаще 0,13 с, хвост не короче 0,3 с.
        let dense = [0.05, 0.1, 0.4, 0.55, 0.7, 1.9, 2.0]
        for step in 1...40 {
            let to = 0.7 + Double(step) * 0.37
            let grid = CutGrid.transfer(dense, length: 2.1, onto: hits, from: 0.7, to: to)
            XCTAssertEqual(grid.first, 0.7)
            XCTAssertEqual(grid.last, to)
            XCTAssertGreaterThan(lengths(grid).min() ?? 0, 0.1299, "\(grid)")
            if grid.count > 2 { XCTAssertGreaterThan(lengths(grid).last ?? 0, 0.2999, "\(grid)") }
        }
        XCTAssertEqual(CutGrid.transfer([], length: 5, onto: [], from: 1, to: 4), [1, 4], "в образце один кадр")
        XCTAssertEqual(CutGrid.transfer(cuts, length: 0, onto: hits, from: 1, to: 4), [1, 4])
    }
}
