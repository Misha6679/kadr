import Accelerate
import Foundation

/// Удар в песне. power — сила относительно соседних секунд, 0...1.
struct Hit: Codable, Equatable {
    var time: Double
    var power: Double
}

/// Где под эту песню менять кадр: удары -> желаемая длина кадра в каждом месте -> расстановка динамическим программированием.
enum CutGrid {
    private static let shortest = 0.15, longest = 2.5

    /// Удары и огибающая атак: 100 значений в секунду, 0...255. Пусто, если звука нет.
    static func listen(_ samples: [Float], rate: Double) -> (hits: [Hit], pulse: [UInt8]) {
        guard rate >= 4000 else { return ([], []) }
        let size = 1 << Int(log2(rate * 0.046).rounded())
        let hop = Int((rate / 100).rounded())
        guard samples.count > size else { return ([], []) }
        let count = (samples.count - size) / hop + 1
        guard count >= 8, let flux = BeatFinder.attacks(samples, rate, size, hop, count) else { return ([], []) }
        // Шаг не ровно 10 мс: при 22050 Гц за пять минут набежало бы 0,7 с. Время считаем по отсчётам, место удара — середина окна.
        let step = Double(hop) / rate, lead = Double(size / 2) / rate
        let length = Int(Double(samples.count) / rate * 100)
        return (pick(flux, step, lead), curve(flux, step, lead, length))
    }

    /// Огибающая ровно по сотым долям секунды. Корень: тихие удары видны рядом с громкими.
    private static func curve(_ flux: [Float], _ step: Double, _ lead: Double, _ length: Int) -> [UInt8] {
        var result = [UInt8](repeating: 0, count: length)
        for index in 0..<length {
            let place: Double = (Double(index) / 100 - lead) / step
            let low = Int(place.rounded(.down))
            let part = Float(place - Double(low))
            let a: Float = low >= 0 && low < flux.count ? flux[low] : 0
            let b: Float = low + 1 >= 0 && low + 1 < flux.count ? flux[low + 1] : 0
            let value: Float = a + (b - a) * part
            let level: Float = 255 * (max(0, value) / 2).squareRoot()
            result[index] = UInt8(min(255, level))
        }
        return result
    }

    /// Вершины огибающей. Сила — наполовину относительно соседей, наполовину относительно сильных ударов песни:
    /// тихое вступление видно, но первый настоящий удар после него сильнее.
    private static func pick(_ flux: [Float], _ step: Double, _ lead: Double) -> [Hit] {
        let count = flux.count
        let reach = Int((1.25 / step).rounded())
        let short = reach / 3
        // Суммы с начала: средняя атака и средняя впадина между атаками для любого отрезка сразу.
        var sums = [Double](repeating: 0, count: count + 1)
        var lows = [Double](repeating: 0, count: count + 1)
        var peaks: [Int] = []
        flux.withUnsafeBufferPointer { f in
            for index in 0..<count {
                var low = f[index]
                for near in max(0, index - 4)..<min(count, index + 5) { low = min(low, f[near]) }
                sums[index + 1] = sums[index] + Double(f[index])
                lows[index + 1] = lows[index] + Double(low)
                guard index >= 3, index < count - 3, f[index] > 0.02 else { continue }
                var top = true
                for near in (index - 3)...(index + 3) where f[near] > f[index] { top = false }
                if top { peaks.append(index) }
            }
        }

        /// Секунда с четвертью до места и после него. У края песни обе стороны — одна и та же.
        func sides(_ index: Int) -> (left: Range<Int>, right: Range<Int>) {
            let left = max(0, index - reach)..<(index + 1)
            let right = index..<min(count, index + reach + 1)
            if index < short { return (right, right) }
            if count - index <= short { return (left, left) }
            return (left, right)
        }
        func mean(_ values: [Double], _ range: Range<Int>) -> Double {
            (values[range.upperBound] - values[range.lowerBound]) / Double(range.count)
        }

        // Сравниваем с более тихой стороной: иначе громкая часть прячет последние удары вступления.
        let rises = peaks.map { index -> Double in
            let near = sides(index)
            return Double(flux[index]) - min(mean(sums, near.left), mean(sums, near.right))
        }
        guard !rises.isEmpty else { return [] }
        var loudest = [Double](repeating: 0, count: Int(Double(count - 1) * step) + 1)
        for (index, rise) in zip(peaks, rises) {
            let second = Int(Double(index) * step)
            loudest[second] = max(loudest[second], rise)
        }
        loudest.sort()
        let song = max(0.15, loudest[(loudest.count - 1) * 8 / 10])
        let usual = min(0.3, song)

        var result: [Hit] = []
        for (place, index) in peaks.enumerated() {
            let rise = rises[place], near = sides(index)
            guard rise > 0 else { continue }
            func top(_ range: Range<Int>) -> Double {
                var best = rise, look = place
                while look > 0, peaks[look - 1] >= range.lowerBound {
                    look -= 1
                    best = max(best, rises[look])
                }
                look = place
                while look + 1 < peaks.count, peaks[look + 1] < range.upperBound {
                    look += 1
                    best = max(best, rises[look])
                }
                return best
            }
            // Шум тоже состоит из мелких атак, но впадин между ними нет. Чистый тихий звук судим мягче.
            let noise: Double = 20 * mean(lows, near.left.lowerBound..<near.right.upperBound)
            let least: Double = max(0.08, min(usual, noise))
            let around: Double = min(top(near.left), top(near.right))
            let local: Double = min(1, rise / max(least, around))
            let whole: Double = min(1, rise / song)
            let power: Double = local * (1 + whole) / 2
            guard power >= 0.1 else { continue }
            let hit = Hit(time: Double(index) * step + lead, power: power)
            if let last = result.last, hit.time - last.time < 0.07 {
                if hit.power > last.power { result[result.count - 1] = hit }
            } else {
                result.append(hit)
            }
        }
        return result
    }

    // MARK: - Сетка

    /// Границы кадров в секундах песни: первая равна from, последняя to, по возрастанию.
    static func plan(_ hits: [Hit], rhythm: Rhythm?, from: Double, to: Double) -> [Double] {
        guard to - from >= 0.5 else { return [from, to] }
        let early = from + shortest, late = to - shortest
        let inside = hits.filter { $0.time >= early && $0.time <= late }
        if inside.isEmpty {
            let count = max(1, Int((to - from).rounded()))
            let share: Double = (to - from) / Double(count)
            var even = (0..<count).map { index -> Double in from + share * Double(index) }
            even.append(to)
            return even
        }
        let wanted = lengths(hits, rhythm, from, to)

        // Места склеек: удары, а где их нет — счёт ритма, а где нет и его — ровные доли.
        var marks = inside
        if let rhythm {
            var near = 0
            for time in rhythm.beats where time >= early && time <= late {
                while near + 1 < inside.count, inside[near + 1].time <= time { near += 1 }
                let next = min(near + 1, inside.count - 1)
                let free = min(abs(inside[near].time - time), abs(inside[next].time - time))
                if free > 0.12 { marks.append(Hit(time: time, power: 0)) }
            }
            marks.sort { $0.time < $1.time }
        }
        marks.append(Hit(time: to, power: 0.5))
        var spots = [Hit(time: from, power: 0)]
        for mark in marks {
            let last = spots[spots.count - 1].time
            let gap: Double = mark.time - last
            if gap > 1.25 {
                let parts = max(2, Int(gap.rounded()))
                let share: Double = gap / Double(parts)
                for part in 1..<parts { spots.append(Hit(time: last + share * Double(part), power: 0)) }
            }
            spots.append(mark)
        }

        // Сила удара и отклонение от желаемой длины взвешены длиной кадра: иначе выгодно резать чаще, чем нужно.
        var best = [Double](repeating: -Double.infinity, count: spots.count)
        var back = [Int](repeating: 0, count: spots.count)
        best[0] = 0
        var first = 0
        for index in 1..<spots.count {
            let time = spots[index].time
            while time - spots[first].time > longest { first += 1 }
            for previous in first..<index {
                let length: Double = time - spots[previous].time
                if length < shortest { break }
                let middle: Double = spots[previous].time + length / 2 - from
                let want: Double = wanted[min(wanted.count - 1, Int(middle * 10))]
                let octaves: Double = log2(length / want)
                let value: Double = best[previous] + length * (spots[index].power - octaves * octaves)
                if value > best[index] {
                    best[index] = value
                    back[index] = previous
                }
            }
        }
        var result = [to]
        var place = back[spots.count - 1]
        while place > 0 {
            result.append(spots[place].time)
            place = back[place]
        }
        result.append(from)
        return result.reversed()
    }

    /// Желаемая длина кадра каждые 0,1 с: удар ритма; где ударов мало или они слабые — до двух с половиной; в разгоне — половина.
    private static func lengths(_ hits: [Hit], _ rhythm: Rhythm?, _ from: Double, _ to: Double) -> [Double] {
        let beat = pace(hits, rhythm)
        let fast: [Span] = rhythm == nil ? [] : buildups(hits, beat)
        let start = min(0, from), end = max(to, hits.last?.time ?? to)
        let weights = hits.map { hit -> Double in clamp((hit.power - 0.2) / 0.3, 0, 1) }
        var result: [Double] = []
        var low = 0, high = 0
        var sum = 0.0
        for index in 0...Int((to - from) * 10) {
            let time: Double = from + (Double(index) + 0.5) / 10
            let left = max(start, time - 1.5), right = min(end, time + 1.5)
            while high < hits.count, hits[high].time <= right {
                sum += weights[high]
                high += 1
            }
            while low < high, hits[low].time < left {
                sum -= weights[low]
                low += 1
            }
            // Сколько заметных ударов приходится на один удар ритма.
            let share: Double = sum * beat / (right - left)
            if fast.contains(where: { $0.from <= time && time < $0.to }) {
                result.append(beat / 2)
            } else {
                let stretch: Double = 1 / max(0.01, share)
                result.append(beat * clamp(stretch, 1, 2.5))
            }
        }
        return result
    }

    /// Длина удара, 0,36...0,8 с: быстрее 165 ударов в минуту считаем через один, медленнее 75 — вдвое чаще, дальше решает густота ударов.
    private static func pace(_ hits: [Hit], _ rhythm: Rhythm?) -> Double {
        var beat = 0.5
        if let bpm = rhythm?.bpm, bpm >= 30, bpm <= 400 {
            beat = 60 / bpm
        } else {
            let strong = hits.filter { $0.power >= 0.5 }
            let gaps = zip(strong, strong.dropFirst()).map { $1.time - $0.time }.sorted()
            if gaps.count >= 3 { beat = clamp(gaps[gaps.count / 2], 0.1, 10) }
        }
        while beat < 0.36 { beat *= 2 }
        while beat > 0.8 { beat /= 2 }
        return beat
    }

    /// Вступления и разгоны: сильных ударов не было шесть ударов ритма или с начала песни, перед сильным подряд идут частые
    /// (три промежутка за два удара ритма), а после него сильные повторяются. Не больше четырёх тактов: мелькать дольше незачем.
    private static func buildups(_ hits: [Hit], _ beat: Double) -> [Span] {
        let mild = hits.filter { $0.power >= 0.15 }
        var result: [Span] = []
        var last = -Double.infinity
        for (index, drop) in mild.enumerated() where drop.power >= 0.8 {
            let quiet = drop.time - last >= 6 * beat
            last = drop.time
            guard quiet else { continue }
            var first = index
            while first > 0, mild[first - 1].power < 0.8,
                  mild[min(first + 2, index)].time - mild[first - 1].time <= 2.2 * beat { first -= 1 }
            var loud = 0, look = index
            while look < mild.count, mild[look].time < drop.time + 7.5 * beat {
                if mild[look].power >= 0.7 { loud += 1 }
                look += 1
            }
            guard loud >= 3, drop.time - mild[first].time >= 2.5 * beat else { continue }
            let start: Double = first == 0 ? 0 : mild[first].time
            result.append(Span(from: max(start, drop.time - 16 * beat), to: drop.time))
        }
        return result
    }

    // MARK: - Образец

    /// Где в песне звучит образец: секунда песни, которой соответствует начало образца. nil — песни разные.
    /// Повторяющийся ритм вычитаем: у чужих песен с тем же темпом он совпал бы почти полностью.
    /// Вторая проверка — целые огибающие: у одной и той же записи обе указывают на одно место, у разных почти никогда.
    static func offset(of sample: [UInt8], in song: [UInt8]) -> Double? {
        let short = min(sample.count, song.count)
        guard short >= 400 else { return nil }
        let period = echo(sample)
        let a = fresh(sample, period), b = fresh(song, period)
        // Общая часть не короче половины: меньше совпадать может и случайно.
        let wanted: Int = max(400, short / 2) - period
        let least: Int = max(150, min(wanted, min(a.count, b.count)))
        let found = match(a, b, least)
        guard found.top >= 0.25, found.top - found.second >= 0.2 else { return nil }
        let sampleWhole = sample.map { value -> Float in Float(value) / 255 }
        let songWhole = song.map { value -> Float in Float(value) / 255 }
        guard abs(match(sampleWhole, songWhole, least).shift - found.shift) <= 2 else { return nil }
        return Double(found.shift) / 100
    }

    /// Сдвиг с лучшим сходством (корреляция Пирсона на общей части не короче least) и сходство второго по силе места.
    private static func match(_ a: [Float], _ b: [Float], _ least: Int) -> (shift: Int, top: Double, second: Double) {
        let sumsA = sums(a), sumsB = sums(b)
        let first = least - a.count
        var scores = [Double](repeating: 0, count: b.count - least - first + 1)
        a.withUnsafeBufferPointer { a in
            b.withUnsafeBufferPointer { b in
                guard let baseA = a.baseAddress, let baseB = b.baseAddress else { return }
                for index in 0..<scores.count {
                    let shift = first + index
                    let from = max(0, -shift), to = min(a.count, b.count - shift)
                    var product: Float = 0
                    vDSP_dotpr(baseA + from, 1, baseB + (from + shift), 1, &product, vDSP_Length(to - from))
                    let size = Double(to - from)
                    let x: Double = sumsA.plain[to] - sumsA.plain[from]
                    let y: Double = sumsB.plain[to + shift] - sumsB.plain[from + shift]
                    let squareA: Double = sumsA.square[to] - sumsA.square[from]
                    let squareB: Double = sumsB.square[to + shift] - sumsB.square[from + shift]
                    let spreadA: Double = squareA - x * x / size
                    let spreadB: Double = squareB - y * y / size
                    guard spreadA > 0.001, spreadB > 0.001 else { continue }
                    let common: Double = Double(product) - x * y / size
                    scores[index] = common / (spreadA * spreadB).squareRoot()
                }
            }
        }
        var best = 0
        for index in 0..<scores.count where scores[index] > scores[best] { best = index }
        var second = 0.0
        for index in 0..<scores.count where abs(index - best) > 12 { second = max(second, scores[index]) }
        return (first + best, scores[best], second)
    }

    /// Через сколько шагов образец больше всего похож на себя, от 0,3 до 2,5 с.
    private static func echo(_ pulse: [UInt8]) -> Int {
        var total = 0
        for value in pulse { total += Int(value) }
        let mean = Float(total) / Float(pulse.count)
        let values = pulse.map { value -> Float in (Float(value) - mean) / 255 }
        var result = 30
        var best = -Float.infinity
        values.withUnsafeBufferPointer { values in
            guard let base = values.baseAddress else { return }
            for lag in 30...min(250, values.count / 3) {
                let length = values.count - lag
                var sum: Float = 0
                vDSP_dotpr(base, 1, base + lag, 1, &sum, vDSP_Length(length))
                sum /= Float(length)
                if sum > best {
                    best = sum
                    result = lag
                }
            }
        }
        return result
    }

    /// Чем огибающая отличается от самой себя период назад.
    private static func fresh(_ pulse: [UInt8], _ period: Int) -> [Float] {
        (period..<pulse.count).map { index -> Float in (Float(pulse[index]) - Float(pulse[index - period])) / 255 }
    }

    /// Суммы с начала: среднее и разброс любого отрезка сразу.
    private static func sums(_ values: [Float]) -> (plain: [Double], square: [Double]) {
        var plain = [Double](repeating: 0, count: values.count + 1), square = plain
        for index in 0..<values.count {
            let value = Double(values[index])
            plain[index + 1] = plain[index] + value
            square[index + 1] = square[index] + value * value
        }
        return (plain, square)
    }

    /// Склейки образца под другую песню: длины кадров те же, каждая склейка притянута к ближайшему удару.
    /// cuts — секунды образца, length — его длина. Ответ устроен как у plan: границы кадров, первая from, последняя to.
    static func transfer(_ cuts: [Double], length: Double, onto hits: [Hit], from: Double, to: Double) -> [Double] {
        guard length > 0, to > from else { return [from, to] }
        var edges = [0.0]
        edges += cuts.filter { $0 > 0 && $0 < length }.sorted()
        edges.append(length)
        let sizes = zip(edges, edges.dropFirst()).map { $1 - $0 }
        // Первый и последний кадры примыкают к краям образца, повторять их в середине нельзя.
        let middle = sizes.count > 2 ? Array(sizes[1..<(sizes.count - 1)]) : sizes
        let last = sizes.count - 1
        func size(_ index: Int) -> Double { index < last ? sizes[index] : middle[(index - last) % middle.count] }
        let beats = hits.filter { $0.power >= 0.2 }.map(\.time)

        var result = [from]
        var index = 0, near = 0
        while true {
            let previous = result[result.count - 1]
            if index == last, to - previous <= sizes[last] + 0.3 { break }
            // Длину откладываем от уже притянутой склейки: при другом темпе отдельные места разошлись бы с ударами.
            let want: Double = previous + max(0.13, size(index))
            if want > to - 0.3 { break }
            let shorter: Double = min(size(index), size(index + 1), to - want)
            let reach: Double = min(0.12, shorter / 3)
            while near < beats.count, beats[near] < want - reach { near += 1 }
            var spot = want
            var gap = Double.infinity
            var look = near
            while look < beats.count, beats[look] <= want + reach {
                let beat = beats[look]
                let distance = abs(beat - want)
                if beat >= previous + 0.13, beat <= to - 0.3, distance < gap {
                    gap = distance
                    spot = beat
                }
                look += 1
            }
            result.append(spot)
            index += 1
        }
        result.append(to)
        return result
    }
}
