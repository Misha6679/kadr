import AVFoundation
import CoreImage

/// Ход камеры между двумя соседними замерами. Единица длины — длинная сторона кадра, скорости в секунду.
struct CameraStep: Equatable {
    var time: Double                       // середина промежутка, секунды файла
    var x = 0.0, y = 0.0                   // вправо и вниз положительные
    var zoom = 0.0, roll = 0.0             // наезд и наклон, приведённые к сдвигу у края кадра
    var lost = false                       // кадры не совмещаются: рывок или смена плана
    var stir = 0.0                         // какая доля кадра движется сама, без камеры
    var soft = false                       // не в фокусе

    fileprivate var parts: [Double] { [x, y, zoom, roll] }
}

/// Рабочая часть плана: камера уже готова и ещё не опускается.
struct Take: Codable, Equatable {
    /// move — камера ведёт кадр, action — камера стоит, а в кадре что-то происходит, still — стоит спокойно,
    /// rough — чёткой части нет, отрезаны только края.
    enum Kind: String, Codable { case move, action, still, rough }

    var from: Double, to: Double
    var kind: Kind
    var x = 0.0, y = 0.0, zoom = 0.0, roll = 0.0   // средний ход камеры
    var shake = 0.0                                // дрожь рук

    var length: Double { to - from }

    /// Куда идёт камера, словами.
    var title: String {
        switch kind {
        case .still: return shake > 0.1 ? "снято с рук, камера на месте" : "камера стоит"
        case .action: return "камера стоит, движение в кадре"
        case .rough: return "снято с рук, камера гуляет"
        case .move:
            let ways: [(Double, String, String)] = [(x, "едет вправо", "едет влево"), (y, "идёт вниз", "идёт вверх"),
                                                    (zoom, "наезжает", "отъезжает"), (roll, "наклоняется", "наклоняется")]
            let top = ways.map { abs($0.0) }.max() ?? 0
            let words = ways.filter { abs($0.0) >= 0.5 * top && $0.0 != 0 }.map { $0.0 > 0 ? $0.1 : $0.2 }
            let speed = (x * x + y * y + zoom * zoom).squareRoot()
            return "камера " + (speed > 0.35 ? "быстро " : speed < 0.03 ? "медленно " : "") + words.joined(separator: " и ")
        }
    }
}

// MARK: - Совмещение кадров

/// Сдвиг, масштаб и наклон между двумя кадрами: сначала грубо по уменьшенным копиям, потом точнее.
/// Движение людей в кадре на результат почти не влияет: точки, которые не слушаются общего хода, получают малый вес.
enum Alignment {
    struct Result: Equatable {
        var x: Double, y: Double       // сдвиг картинки в долях длинной стороны
        var scale: Double, roll: Double
        var fit: Double                // 1 — совпало полностью
        var stir: Double
    }

    static func pyramid(_ frame: GrayFrame) -> [GrayFrame] {
        var levels = [frame]
        while levels.count < 4, min(levels[levels.count - 1].width, levels[levels.count - 1].height) >= 16 {
            levels.append(levels[levels.count - 1].halved)
        }
        return levels
    }

    static func between(_ first: [GrayFrame], _ second: [GrayFrame]) -> Result? {
        guard first.count == second.count, let small = first.last, let next = second.last else { return nil }
        let start = coarse(small, next), side = Double(max(small.width, small.height))
        var move = [Double(start.x) / side, Double(start.y) / side, 0, 0]
        var result: Result?
        for level in first.indices.reversed() {
            result = refine(first[level], second[level], &move, rounds: level == 0 ? 4 : 6)
            if result == nil { return nil }
        }
        return result
    }

    /// Перебор сдвигов на самой маленькой копии: ловит рывки до четверти кадра.
    private static func coarse(_ a: GrayFrame, _ b: GrayFrame) -> (x: Int, y: Int) {
        let reach = max(2, Int((Double(max(a.width, a.height)) * 0.25).rounded()))
        var best = (cost: Float.infinity, x: 0, y: 0)
        for dy in -reach...reach {
            for dx in -reach...reach {
                let rows = max(0, -dy)..<max(max(0, -dy), min(a.height, a.height - dy))
                let columns = max(0, -dx)..<max(max(0, -dx), min(a.width, a.width - dx))
                let count = rows.count * columns.count
                guard count * 2 >= a.width * a.height else { continue }
                var sum: Float = 0
                for y in rows {
                    for x in columns { sum += b.pixels[(y + dy) * b.width + x + dx] - a.pixels[y * a.width + x] }
                }
                let mean = sum / Float(count)
                var total: Float = 0
                for y in rows {
                    for x in columns { total += abs(b.pixels[(y + dy) * b.width + x + dx] - a.pixels[y * a.width + x] - mean) }
                }
                let cost = total / Float(count) * (1 + 0.02 * Float(abs(dx) + abs(dy)))
                if cost < best.cost { best = (cost, dx, dy) }
            }
        }
        return (best.x, best.y)
    }

    /// Метод Гаусса — Ньютона по всем точкам. Шесть неизвестных: сдвиг, масштаб, наклон, общая яркость и контраст.
    private static func refine(_ a: GrayFrame, _ b: GrayFrame, _ move: inout [Double], rounds: Int) -> Result? {
        let width = a.width, height = a.height, side = Float(max(width, height))
        let middleX = Float(width - 1) / 2, middleY = Float(height - 1) / 2
        let count = (width - 2) * (height - 2)
        let mean = a.light
        var gaps = [Float](repeating: 0, count: count)
        var slopes = [Float](repeating: 0, count: count * 2)
        var inside = [Bool](repeating: false, count: count)
        var scale: Float = 0.01

        /// Где точка первого кадра оказалась во втором, разница яркостей и наклоны.
        func compare() -> Int {
            let tx = Float(move[0]), ty = Float(move[1]), s = Float(move[2]), r = Float(move[3])
            var seen = 0
            a.pixels.withUnsafeBufferPointer { a in
                b.pixels.withUnsafeBufferPointer { b in
                    var place = 0
                    for row in 1..<height - 1 {
                        let v: Float = (Float(row) - middleY) / side
                        for column in 1..<width - 1 {
                            let u: Float = (Float(column) - middleX) / side
                            let px: Float = Float(column) + (tx + s * u - r * v) * side
                            let py: Float = Float(row) + (ty + r * u + s * v) * side
                            let ok = px >= 1 && py >= 1 && px <= Float(width) - 2.01 && py <= Float(height) - 2.01
                            inside[place] = ok
                            if ok {
                                let x = Int(px), y = Int(py), at = y * width + x
                                let fx: Float = px - Float(x), fy: Float = py - Float(y)
                                func value(_ i: Int) -> Float {
                                    let top: Float = b[i] + (b[i + 1] - b[i]) * fx
                                    let bottom: Float = b[i + width] + (b[i + width + 1] - b[i + width]) * fx
                                    return top + (bottom - top) * fy
                                }
                                gaps[place] = value(at) - a[row * width + column]
                                slopes[2 * place] = (value(at + 1) - value(at - 1)) * 0.5 * side
                                slopes[2 * place + 1] = (value(at + width) - value(at - width)) * 0.5 * side
                                seen += 1
                            }
                            place += 1
                        }
                    }
                }
            }
            return seen
        }

        var seen = 0
        for round in 0...rounds {
            seen = compare()
            guard seen * 10 >= count * 3 else { return nil }
            let middle = median(gaps, inside, seen, around: 0, signed: true)
            scale = max(0.004, 1.48 * median(gaps, inside, seen, around: middle, signed: false))
            if round == rounds { break }
            // Строка уравнения: наклоны по четырём движениям, яркость, контраст и сама разница.
            var rows = [SIMD8<Double>](repeating: .zero, count: 6)
            var place = 0
            for row in 1..<height - 1 {
                let v: Float = (Float(row) - middleY) / side
                for column in 1..<width - 1 {
                    defer { place += 1 }
                    guard inside[place] else { continue }
                    let u: Float = (Float(column) - middleX) / side
                    let gx = slopes[2 * place], gy = slopes[2 * place + 1], gap = gaps[place]
                    let far: Float = (gap - middle) / (2 * scale)
                    let grow: Float = gx * u + gy * v, turn: Float = gy * u - gx * v
                    let light: Float = a.pixels[row * width + column] - mean
                    let line = SIMD8<Double>(SIMD8<Float>(gx, gy, grow, turn, 1, light, gap, 0))
                    let heavy = line * Double(1 / (1 + far * far))
                    for index in 0..<6 { rows[index] += heavy * line[index] }
                }
            }
            let trace = (0..<6).reduce(0) { $0 + rows[$1][$1] }
            guard trace > 0 else { return nil }
            rows[2][2] += 0.001 * rows[0][0]
            rows[3][3] += 0.001 * rows[1][1]
            for index in 0..<6 { rows[index][index] += 1e-6 * trace }
            guard let step = solve(rows) else { return nil }
            var largest = 0.0
            for i in 0..<4 {
                move[i] -= step[i]
                largest = max(largest, abs(step[i]))
            }
            guard move.allSatisfy({ $0.isFinite && abs($0) < 0.6 }) else { return nil }
            // Последний проход только меряет остаток.
            if largest * Double(side) < 0.01 {
                seen = compare()
                guard seen * 10 >= count * 3 else { return nil }
                break
            }
        }

        // Насколько картинки совпали и какая часть кадра живёт своей жизнью.
        let middle = median(gaps, inside, seen, around: 0, signed: true)
        var spread: Double = 0, average: Double = 0
        var place = 0
        for row in 1..<height - 1 {
            for column in 1..<width - 1 {
                if inside[place] { average += Double(a.pixels[row * width + column]) }
                place += 1
            }
        }
        average /= Double(seen)
        place = 0
        for row in 1..<height - 1 {
            for column in 1..<width - 1 {
                if inside[place] {
                    let value = Double(a.pixels[row * width + column]) - average
                    spread += value * value
                }
                place += 1
            }
        }
        spread /= Double(seen)
        let edge = max(0.03, 0.25 * spread.squareRoot())
        var rest = 0.0, moving = 0
        for index in gaps.indices where inside[index] {
            let gap = Double(gaps[index] - middle)
            rest += min(gap * gap, 4 * spread)
            if abs(gap) > edge { moving += 1 }
        }
        let fit = 1 - rest / Double(seen) / max(2 * spread, 1e-5)
        return Result(x: move[0], y: move[1], scale: move[2], roll: move[3], fit: fit, stir: Double(moving) / Double(seen))
    }

    /// Медиана по гистограмме: сортировать тысячи точек на каждом шаге было бы долго.
    private static func median(_ values: [Float], _ inside: [Bool], _ count: Int, around center: Float, signed: Bool) -> Float {
        var bins = [Int](repeating: 0, count: 512)
        for index in values.indices where inside[index] {
            let value = values[index] - center
            let place = signed ? (value + 0.5) * 512 : abs(value) * 1024
            bins[max(0, min(511, Int(place)))] += 1
        }
        var passed = 0
        for (index, bin) in bins.enumerated() {
            if bin > 0, (passed + bin) * 2 >= count {
                let part = (Float(count) / 2 - Float(passed)) / Float(bin)
                let place = Float(index) + part
                return signed ? place / 512 - 0.5 : place / 1024
            }
            passed += bin
        }
        return 0
    }

    /// Шесть уравнений методом Гаусса, правая часть — седьмой столбец.
    private static func solve(_ rows: [SIMD8<Double>]) -> [Double]? {
        var rows = rows
        for i in 0..<6 {
            guard let pivot = (i..<6).max(by: { abs(rows[$0][i]) < abs(rows[$1][i]) }), abs(rows[pivot][i]) > 1e-12 else { return nil }
            rows.swapAt(i, pivot)
            for k in i + 1..<6 { rows[k] -= rows[i] * (rows[k][i] / rows[i][i]) }
        }
        var answer = [Double](repeating: 0, count: 6)
        for i in (0..<6).reversed() {
            var value = rows[i][6]
            for j in i + 1..<6 { value -= rows[i][j] * answer[j] }
            answer[i] = value / rows[i][i]
        }
        return answer
    }
}

// MARK: - Фазы плана

/// Делит план на «камера ещё не готова», рабочую часть и «камеру уже опускают».
enum Phases {
    private struct Move {
        var from: Int, to: Int
        var speed: Double          // обычная скорость вдоль направления
        var even: Double           // 1 — совсем ровно
        var mean: [Double]
    }

    /// steps — замеры одного плана по порядку, from и to — его границы.
    static func takes(_ steps: [CameraStep], from start: Double, to end: Double) -> [Take] {
        let edge = min(0.3, (end - start) / 10)
        func whole(_ kind: Take.Kind) -> [Take] { [Take(from: start + edge, to: end - edge, kind: kind)] }
        guard steps.count >= 8 else { return whole(steps.allSatisfy { !$0.lost && size($0.parts) < 0.1 } ? .still : .rough) }
        let count = steps.count
        let gaps = zip(steps, steps.dropFirst()).map { $1.time - $0.time }.sorted()
        let pace = max(0.01, gaps[gaps.count / 2])
        let (flow, tremor, lost) = smooth(steps, reach: max(1, Int((0.2 / pace).rounded())))

        let known = steps.indices.filter { !lost[$0] }
        guard !known.isEmpty else { return whole(.rough) }
        let shakes = tremor.map(size)
        let usual = middle(known.map { shakes[$0] })
        // Движение — это то, что заметно больше дрожи рук. У каждой составляющей дрожь своя: наезд слабый, но ровный.
        let limits = (0..<4).map { part in clamp(1.8 * middle(known.map { tremor[$0][part] }), 0.012, 0.12) }
        var wild = [Bool](repeating: false, count: count), moving = wild
        for index in 0..<count {
            let speed = size(flow[index])
            wild[index] = lost[index] || speed > 1 || shakes[index] > max(0.2, 4 * usual) || (steps[index].soft && speed < 0.15)
            moving[index] = !wild[index] && (0..<4).contains { abs(flow[index][$0]) > limits[$0] }
        }
        for index in 1..<count where moving[index] && moving[index - 1] && dot(flow[index], flow[index - 1]) < 0 { moving[index] = false }

        var moves = self.moves(flow, moving, wild, pace)
        // Руки покачиваются и без проводки: слабый ход, из которого она не сложилась, — это покой.
        let sway = min(0.12, max(0.06, 2.5 * usual))
        for index in 0..<count where moving[index] && size(flow[index]) < sway && !moves.contains(where: { $0.from <= index && index < $0.to }) {
            moving[index] = false
        }
        func length(_ move: Move) -> Double { Double(move.to - move.from) * pace }
        let main = moves.max { a, b in
            length(a) * a.even * (a.speed < 0.6 ? 1 : 0.3) < length(b) * b.even * (b.speed < 0.6 ? 1 : 0.3)
        }
        // Бросок телефона перед проводкой намного быстрее её самой.
        let found = moves
        if let main { moves = moves.filter { $0.speed < 2 * main.speed || ($0.speed < 0.35 && length($0) >= 1.5) } }

        var still: [Span] = []
        for run in runs(zip(wild, moving).map { !$0 && !$1 }) where run.value {
            let low = steps[run.from].time - pace / 2 + (run.from <= 1 ? 0.3 : 0.1)
            let high = steps[run.to - 1].time + pace / 2 - (run.to >= count - 1 ? 0.3 : 0.1)
            if high - low >= 0.8 { still.append(Span(from: low, to: high)) }
        }
        let rest = still.map { $0.to - $0.from }.max() ?? 0
        // Одно быстрое движение у края плана, а дальше долгий покой — это наводка на кадр.
        if moves.count == 1, moves[0].speed > 0.35, rest > 1.5 * length(moves[0]),
           Double(moves[0].from) * pace < 0.5 || Double(count - moves[0].to) * pace < 0.5 { moves = [] }

        var result = moves.map { move -> Take in
            let shake = middle(shakes[move.from..<move.to].map { $0 })
            return Take(from: steps[move.from].time - pace / 2, to: steps[move.to - 1].time + pace / 2, kind: .move,
                        x: move.mean[0], y: move.mean[1], zoom: move.mean[2], roll: move.mean[3], shake: shake)
        }
        // Короткий покой рядом с движением — ожидание, а не кадр.
        let least = moves.isEmpty ? 0.8 : clamp(moves.map(length).max() ?? 0, 2, 3)
        for span in still where span.to - span.from >= least {
            let inside = steps.indices.filter { steps[$0].time >= span.from && steps[$0].time <= span.to }
            var take = Take(from: span.from, to: span.to, kind: .still, shake: inside.isEmpty ? 0 : middle(inside.map { shakes[$0] }))
            if let busy = action(inside.map { steps[$0] }) {
                take.from = max(take.from, busy.from)
                take.to = min(take.to, busy.to)
                take.kind = .action
            }
            result.append(take)
        }
        // Ходьба и съёмка с рук без ровной проводки: сами по себе они годятся, и ожидание перед ними их не заменит.
        for run in runs(wild.map { !$0 }) where run.value {
            var from = run.from
            while from < run.to {
                func busy(_ index: Int) -> Bool {
                    let time = steps[index].time
                    if found.contains(where: { $0.from <= index && index < $0.to }) { return true }
                    return still.contains { time > $0.from - 0.3 && time < $0.to + 0.3 } || result.contains { time > $0.from - 0.3 && time < $0.to + 0.3 }
                }
                guard !busy(from) else { from += 1; continue }
                var to = from
                while to < run.to, !busy(to) { to += 1 }
                let span = Double(to - from) * pace
                if span >= 1.5, span > rest || middle(flow[from..<to].map(size)) < 0.35 {
                    result.append(Take(from: max(start + edge, steps[from].time + 0.1), to: min(end - edge, steps[to - 1].time - 0.1), kind: .rough, shake: middle(Array(shakes[from..<to]))))
                }
                from = to
            }
        }
        for index in result.indices {
            result[index].from = max(start, result[index].from)
            result[index].to = min(end, result[index].to)
        }
        result = result.filter { $0.length >= 0.6 }.sorted { $0.from < $1.from }
        return result.isEmpty ? whole(wild.contains(true) || moving.contains(true) ? .rough : .still) : result
    }

    /// Средний ход и дрожь вокруг каждого замера.
    private static func smooth(_ steps: [CameraStep], reach: Int) -> (flow: [[Double]], tremor: [[Double]], lost: [Bool]) {
        let zero = [0.0, 0, 0, 0]
        var flow = [[Double]](repeating: zero, count: steps.count), tremor = flow
        var lost = steps.map(\.lost)
        for index in steps.indices {
            let near = steps[max(0, index - reach)...min(steps.count - 1, index + reach)].filter { !$0.lost }
            guard near.count >= 2 else { lost[index] = true; continue }
            let size = Double(near.count), center = near.reduce(0) { $0 + $1.time } / size
            let spread = near.reduce(0) { $0 + ($1.time - center) * ($1.time - center) }
            for part in 0..<4 {
                let values = near.map { $0.parts[part] }
                let mean = values.reduce(0, +) / size
                // Разгон — не дрожь: наклон внутри окна вычитаем.
                var slope = 0.0
                for (step, value) in zip(near, values) { slope += (step.time - center) * value }
                slope /= max(1e-9, spread)
                var rest = 0.0
                for (step, value) in zip(near, values) {
                    let gap = value - mean - slope * (step.time - center)
                    rest += gap * gap
                }
                flow[index][part] = mean
                tremor[index][part] = (rest / size).squareRoot()
            }
        }
        return (flow, tremor, lost)
    }

    /// Ровные движения в одну сторону, без разгона, торможения и рывков по краям.
    private static func moves(_ flow: [[Double]], _ moving: [Bool], _ wild: [Bool], _ pace: Double) -> [Move] {
        // Суммы с начала: среднее любого отрезка сразу, даже если камера гуляла десять минут.
        var sums = [[0.0, 0, 0, 0]]
        for (index, step) in flow.enumerated() { sums.append((0..<4).map { sums[index][$0] + step[$0] }) }
        func mean(_ from: Int, _ to: Int) -> [Double] {
            (0..<4).map { (sums[to][$0] - sums[from][$0]) / Double(to - from) }
        }
        var parts = runs(moving)
        var index = 1
        while index < parts.count - 1 {
            let a = parts[index - 1], gap = parts[index], b = parts[index + 1]
            let short = Double(gap.to - gap.from) * pace < 0.35 && !wild[gap.from..<gap.to].contains(true)
            if !gap.value, short, dot(mean(a.from, a.to), mean(b.from, b.to)) > 0 {
                parts.replaceSubrange(index - 1...index + 1, with: [(from: a.from, to: b.to, value: true)])
                index = max(1, index - 1)
            } else {
                index += 1
            }
        }
        var result: [Move] = []
        /// Рывок внутри движения делит его: берём самую длинную ровную часть, остаток смотрим отдельно.
        func study(_ from: Int, _ to: Int) {
            let length = Double(to - from) * pace
            guard length >= 0.9 else { return }
            let way = mean(from, to), norm = size(way)
            guard norm > 1e-9 else { return }
            let along = flow[from..<to].map { dot($0, way) / norm }
            let usual = middle(along)
            guard usual > 0, let best = runs(along.map { $0 >= 0.5 * usual && $0 <= 2.2 * usual }).filter(\.value)
                .max(by: { $0.to - $0.from < $1.to - $1.from }) else { return }
            if best.to - best.from < to - from {
                study(from, from + best.from)
                study(from + best.from, from + best.to)
                study(from + best.to, to)
                return
            }
            let average = along.reduce(0, +) / Double(along.count)
            let wobble = (along.reduce(0) { $0 + ($1 - average) * ($1 - average) } / Double(along.count)).squareRoot()
            let total = flow[from..<to].reduce(0) { $0 + size($1) } / Double(to - from)
            let even = 1 - min(1, wobble / max(1e-9, average))
            // Камера без остановки сменила направление: вправо, а потом вверх. Это две проводки, делим там, где поворот.
            if norm <= 0.75 * total {
                let least = Int((0.9 / pace).rounded(.up))
                guard to - from >= 2 * least else { return }
                func path(_ turn: Int) -> Double { Double(turn - from) * size(mean(from, turn)) + Double(to - turn) * size(mean(turn, to)) }
                guard let turn = (from + least...to - least).max(by: { path($0) < path($1) }) else { return }
                study(from, turn)
                study(turn, to)
                return
            }
            // Кадр должен сместиться заметно: на 7 сотых своей длины.
            guard even > 0.35, length * usual >= 0.07 else { return }
            result.append(Move(from: from, to: to, speed: usual, even: even, mean: way))
        }
        for part in parts where part.value { study(part.from, part.to) }
        return result
    }

    /// Камера стоит, но действие в кадре начинается не сразу или кончается раньше.
    private static func action(_ steps: [CameraStep]) -> Span? {
        guard steps.count >= 24 else { return nil }
        let values = steps.indices.map { index -> Double in
            let near = steps[max(0, index - 2)...min(steps.count - 1, index + 2)]
            return near.reduce(0) { $0 + $1.stir } / Double(near.count)
        }
        let sorted = values.sorted()
        let quiet = sorted[sorted.count / 10], busy = sorted[sorted.count * 9 / 10]
        guard busy > 0.02, busy > 4 * quiet else { return nil }
        let level = quiet + 0.3 * (busy - quiet)
        guard let first = values.firstIndex(where: { $0 > level }), let last = values.lastIndex(where: { $0 > level }) else { return nil }
        let span = Span(from: steps[first].time - 0.2, to: steps[last].time + 0.3)
        let trimmed = span.from - steps[0].time > 0.6 || steps[steps.count - 1].time - span.to > 0.6
        return trimmed && span.to - span.from >= 1 ? span : nil
    }

    private static func runs(_ flags: [Bool]) -> [(from: Int, to: Int, value: Bool)] {
        var result: [(from: Int, to: Int, value: Bool)] = []
        for (index, flag) in flags.enumerated() {
            if let last = result.last, last.value == flag { result[result.count - 1].to = index + 1 } else { result.append((from: index, to: index + 1, value: flag)) }
        }
        return result
    }

    private static func middle(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }
    private static func dot(_ a: [Double], _ b: [Double]) -> Double { a[0] * b[0] + a[1] * b[1] + a[2] * b[2] + a[3] * b[3] }
    private static func size(_ a: [Double]) -> Double { dot(a, a).squareRoot() }
}

// MARK: - Чтение видео

/// Один проход по видео от начала до конца: ход камеры, смены планов и лица.
enum CameraReader {
    struct Shot {
        var from: Double, to: Double
        var steps: [CameraStep] = []
        var light: Float = 0       // средняя яркость
    }

    struct Seen {
        var time: Double
        var faces: [CGRect]        // в долях кадра, начало внизу слева
        var scores: [Double]?      // эмоция самого крупного лица
    }

    struct Report {
        var first: Double          // начало видеодорожки
        var width: Double, height: Double
        var shots: [Shot] = []
        var seen: [Seen] = []
    }

    private struct Frame {
        var time: Double
        var levels: [GrayFrame]
        var histogram: [Float]
        var sharpness: Float, light: Float
    }

    static let pace = 1.0 / 12

    /// look получает кадр как на экране, раз в every секунд. nil — лица не ищем.
    static func read(_ url: URL, _ part: Span, every: Double, look: ((CGImage) -> (faces: [CGRect], scores: [Double]?))?,
                     progress: (Double) async -> Void) async throws -> Report {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw EditorError.noVideo }
        let (range, size, transform) = try await track.load(.timeRange, .naturalSize, .preferredTransform)
        let turned = CGRect(origin: .zero, size: size).applying(transform)
        let first = max(0, range.start.seconds), begin = max(first, part.from), end = min(range.end.seconds, part.to)
        guard end - begin >= 0.2, size.width > 0, size.height > 0 else { throw EditorError.footage("кадры не читаются") }
        var report = Report(first: first, width: Double(abs(turned.width)), height: Double(abs(turned.height)))

        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: CMTime(seconds: begin, preferredTimescale: 6000), end: CMTime(seconds: end, preferredTimescale: 6000))
        // Уменьшает сам декодер: 4K целиком здесь не нужен.
        let scale = min(1, 640 / max(size.width, size.height))
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: max(16, Int(size.width * scale / 2) * 2),
            kCVPixelBufferHeightKey as String: max(16, Int(size.height * scale / 2) * 2)
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw EditorError.footage("кадры не читаются") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? EditorError.footage("кадры не читаются") }
        defer { reader.cancelReading() }

        let context = CIContext(options: [.cacheIntermediates: false])
        let way = orientation(transform)
        var last: Frame?
        var sharp: [[Float]] = []
        var lights: [Float] = []
        var next = begin, nextLook = begin, told = begin
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            guard time.isFinite, time >= next - 0.004, let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            next = max(next + pace, time + pace / 2)
            guard let small = GrayFrame(buffer, side: 160), let middle = GrayFrame(buffer, side: 320) else { continue }
            let frame = Frame(time: time, levels: Alignment.pyramid(small), histogram: small.histogram, sharpness: middle.sharpness, light: small.light)
            if let last {
                let (step, cut) = compare(last, frame, transform)
                if cut {
                    report.shots[report.shots.count - 1].to = last.time
                    report.shots.append(Shot(from: time, to: end))
                    sharp.append([])
                    lights.append(0)
                } else {
                    report.shots[report.shots.count - 1].steps.append(step)
                    sharp[sharp.count - 1].append(frame.sharpness)
                }
            } else {
                report.shots = [Shot(from: begin, to: end)]
                sharp = [[]]
                lights = [0]
            }
            lights[lights.count - 1] += frame.light
            last = frame
            if let look, time >= nextLook - 0.004 {
                nextLook = max(nextLook + every, time + every / 2)
                autoreleasepool {
                    let picture = CIImage(cvPixelBuffer: buffer).oriented(way)
                    guard let image = context.createCGImage(picture, from: picture.extent) else { return }
                    let found = look(image)
                    report.seen.append(Seen(time: time, faces: found.faces, scores: found.scores))
                }
            }
            if time - told >= 0.5 {
                told = time
                await progress((time - begin) / (end - begin))
            }
        }
        try Task.checkCancellation()
        // Приложение свернули или файл повреждён: обрывок за разбор не считаем.
        guard reader.status == .completed, let last, last.time > end - 1 else { throw reader.error ?? EditorError.footage("кадры не читаются") }
        for index in report.shots.indices {
            report.shots[index].light = lights[index] / Float(report.shots[index].steps.count + 1)
            let sorted = sharp[index].sorted()
            guard !sorted.isEmpty else { continue }
            let best = sorted[(sorted.count - 1) * 9 / 10]
            for place in sharp[index].indices where sharp[index][place] < 0.25 * best { report.shots[index].steps[place].soft = true }
        }
        return report
    }

    private static func compare(_ a: Frame, _ b: Frame, _ transform: CGAffineTransform) -> (CameraStep, Bool) {
        let gap = max(0.001, b.time - a.time)
        var step = CameraStep(time: (a.time + b.time) / 2)
        let found = gap < 0.5 ? Alignment.between(a.levels, b.levels) : nil
        let difference = zip(a.histogram, b.histogram).reduce(Float(0)) { $0 + abs($1.0 - $1.1) } / 2
        // Чужие кадры тоже можно как-то совместить, но плохо или немыслимо большим сдвигом.
        let size = found.map { max(abs($0.x), abs($0.y), abs($0.scale), abs($0.roll)) / gap } ?? 0
        let fit = found?.fit ?? 0
        let cut = difference >= 0.25 && (fit < 0.6 || (size > 3 && fit < 0.85))
        guard let found, fit >= 0.6, size <= 3 else {
            step.lost = true
            return (step, cut)
        }
        // Картинка едет навстречу камере. Поворот исходника переводит сдвиг в стороны экрана.
        let x = -found.x / gap, y = -found.y / gap
        step.x = x * Double(transform.a) + y * Double(transform.c)
        step.y = x * Double(transform.b) + y * Double(transform.d)
        step.zoom = 0.35 * found.scale / gap
        step.roll = 0.35 * found.roll / gap
        step.stir = found.stir
        return (step, false)
    }

    static func orientation(_ transform: CGAffineTransform) -> CGImagePropertyOrientation {
        let mirrored = transform.a * transform.d - transform.b * transform.c < 0   // фронтальная камера
        switch Int((atan2(transform.b, transform.a) * 2 / .pi).rounded()) {
        case 1: return mirrored ? .leftMirrored : .right
        case -1: return mirrored ? .rightMirrored : .left
        case 2, -2: return mirrored ? .upMirrored : .down
        default: return mirrored ? .downMirrored : .up
        }
    }

    /// Рабочие части всех планов. Резкий подъём телефона похож на смену плана, и пол перед ним выглядел бы отдельным коротким кадром:
    /// такие обрывки рядом с рывком отбрасываем, если есть из чего выбрать.
    static func takes(_ shots: [Shot]) -> [[Take]] {
        let all = shots.map { Phases.takes($0.steps, from: $0.from, to: $0.to) }
        func hurried(_ step: CameraStep?) -> Bool {
            guard let step else { return false }
            return step.lost || (step.x * step.x + step.y * step.y).squareRoot() > 0.7
        }
        let good = all.indices.map { index -> [Take] in
            let near = [index > 0 ? shots[index - 1].steps.last : nil, shots[index].steps.first, shots[index].steps.last,
                        index + 1 < shots.count ? shots[index + 1].steps.first : nil]
            let scrap = shots.count > 1 && shots[index].to - shots[index].from < 1.5 && near.contains(where: hurried)
            return scrap ? [] : all[index].filter { $0.length >= 0.4 }
        }
        return good.contains { !$0.isEmpty } ? good : all
    }
}
