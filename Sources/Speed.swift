import Foundation

/// Точка кривой скорости. Привязана ко времени исходного файла, поэтому переживает обрезку и разрезание.
struct SpeedPoint: Codable, Equatable {
    var time: Int64
    var speed: Double
}

/// Переводит время исходника в «проигранное» время и обратно. Кривая разбита на короткие участки
/// с постоянной скоростью: по ним же режется дорожка, поэтому расчёт и видео совпадают до тика.
struct SpeedMap {
    static let range: ClosedRange<Double> = 0.1...10

    /// Границы участков в исходнике и сколько времени проиграно к каждой границе.
    private(set) var source: [Int64] = [0]
    private(set) var played: [Double] = [0]

    init(_ points: [SpeedPoint], length: Int64) {
        let points = points.sorted { $0.time < $1.time }
        guard let first = points.first, let last = points.last else {
            add(length, 1)
            return
        }
        add(first.time, first.speed)
        for (a, b) in zip(points, points.dropFirst()) where b.time > a.time {
            let from = log2(Self.limited(a.speed)), to = log2(Self.limited(b.speed))
            let span = b.time - a.time
            // Участок не короче 1/15 секунды: чаще скорость на глаз не меняется, а дорожка дробится.
            let steps = abs(from - to) < 0.001 ? 1 : Int(clamp(span / 40, 1, 24))
            for step in 1...steps {
                let middle = (Double(step) - 0.5) / Double(steps)
                add(a.time + span * Int64(step) / Int64(steps), exp2(mix(from, to, smooth(middle))))
            }
        }
        add(length, last.speed)
    }

    /// Скорость на плавной кривой между точками, без разбивки на участки.
    static func shape(_ points: [SpeedPoint], at time: Int64) -> Double {
        let points = points.sorted { $0.time < $1.time }
        guard let after = points.firstIndex(where: { $0.time >= time }) else { return points.last?.speed ?? 1 }
        guard after > 0 else { return points[0].speed }
        let a = points[after - 1], b = points[after]
        return exp2(mix(log2(limited(a.speed)), log2(limited(b.speed)), smooth(Double(time - a.time) / Double(b.time - a.time))))
    }

    private static func limited(_ speed: Double) -> Double { clamp(speed, range.lowerBound, range.upperBound) }

    private mutating func add(_ bound: Int64, _ speed: Double) {
        let start = source[source.count - 1]
        guard bound > start else { return }
        source.append(bound)
        played.append(played[played.count - 1] + Double(bound - start) / Self.limited(speed))
    }

    func played(at time: Int64) -> Double {
        guard source.count > 1 else { return Double(time) }
        let index = segment { source[$0] <= time }
        let share = Double(time - source[index]) / Double(source[index + 1] - source[index])
        return mix(played[index], played[index + 1], share)
    }

    func source(at time: Double) -> Double {
        guard source.count > 1 else { return time }
        let index = segment { played[$0] <= time }
        let share = (time - played[index]) / (played[index + 1] - played[index])
        return mix(Double(source[index]), Double(source[index + 1]), share)
    }

    /// Скорость на участке, в который попадает время исходника.
    func speed(at time: Int64) -> Double {
        guard source.count > 1 else { return 1 }
        let index = segment { source[$0] <= time }
        return Double(source[index + 1] - source[index]) / (played[index + 1] - played[index])
    }

    /// Последний участок, начало которого подходит. За краями продолжается крайний участок.
    private func segment(_ fits: (Int) -> Bool) -> Int {
        var low = 0, high = source.count - 2
        while low < high {
            let middle = (low + high + 1) / 2
            if fits(middle) { low = middle } else { high = middle - 1 }
        }
        return low
    }
}

/// Кусок клипа с постоянной скоростью: что взять из исходника и сколько это длится на таймлайне.
struct SpeedPiece: Equatable {
    var source: Range<Int64>
    var offset: Range<Int64>
}

extension Clip {
    var hasRamp: Bool { !ramp.isEmpty }

    /// Сколько тиков прошло бы от начала файла до этого места.
    func played(at source: Int64) -> Double {
        hasRamp ? SpeedMap(ramp, length: sourceDuration).played(at: source) : Double(source) / speed
    }

    /// Обратное к played(at:).
    func source(played time: Double) -> Int64 {
        let value = hasRamp ? SpeedMap(ramp, length: sourceDuration).source(at: time) : time * speed
        return value.isFinite ? Int64(value.rounded()) : 0
    }

    /// Место на таймлайне относительно начала клипа для времени исходника.
    func offset(of source: Int64) -> Int64 {
        clamp(Int64((played(at: source) - played(at: inPoint)).rounded()), 0, duration)
    }

    /// Куски для дорожки до указанной точки исходника. Их длины в сумме дают длину клипа.
    func pieces(until end: Int64) -> [SpeedPiece] {
        guard end > inPoint else { return [] }
        guard hasRamp else {
            let length = max(1, Int64((Double(end - inPoint) / speed).rounded()))
            return [SpeedPiece(source: inPoint..<end, offset: 0..<length)]
        }
        let map = SpeedMap(ramp, length: sourceDuration)
        let base = map.played(at: inPoint)
        var result: [SpeedPiece] = []
        var from = inPoint
        var place: Int64 = 0
        for bound in map.source.filter({ $0 > inPoint && $0 < end }) + [end] {
            let next = max(bound == end ? 1 : 0, Int64((map.played(at: bound) - base).rounded()))
            // Участок короче тика прибавляется к следующему.
            guard next > place, bound > from else { continue }
            result.append(SpeedPiece(source: from..<bound, offset: place..<next))
            from = bound
            place = next
        }
        // Последний участок мог оказаться короче тика: дотягиваем предыдущий до конца.
        if from < end, let last = result.indices.last { result[last].source = result[last].source.lowerBound..<end }
        return result
    }

    /// Скорость в точке исходника.
    func speed(at source: Int64) -> Double {
        hasRamp ? SpeedMap(ramp, length: sourceDuration).speed(at: source) : speed
    }
}

/// Готовые формы кривой. Точки: место в клипе 0...1 и скорость.
enum RampPreset: String, CaseIterable, Identifiable {
    case accelerate, brake, slowMiddle, fastMiddle, pulse, arrive

    var id: String { rawValue }
    var title: String {
        switch self {
        case .accelerate: return "Разгон"
        case .brake: return "Торможение"
        case .slowMiddle: return "Замедлить середину"
        case .fastMiddle: return "Ускорить середину"
        case .pulse: return "Рывки"
        case .arrive: return "Влёт"
        }
    }
    private var shape: [(Double, Double)] {
        switch self {
        case .accelerate: return [(0, 0.5), (0.45, 0.7), (0.75, 3), (1, 5)]
        case .brake: return [(0, 5), (0.25, 3), (0.55, 0.7), (1, 0.5)]
        case .slowMiddle: return [(0, 3), (0.3, 3), (0.42, 0.4), (0.6, 0.4), (0.72, 3), (1, 3)]
        case .fastMiddle: return [(0, 0.7), (0.3, 0.7), (0.45, 5), (0.55, 5), (0.7, 0.7), (1, 0.7)]
        case .pulse: return [(0, 0.6), (0.18, 4), (0.36, 0.6), (0.54, 4), (0.72, 0.6), (0.88, 4), (1, 0.6)]
        case .arrive: return [(0, 8), (0.35, 6), (0.5, 0.5), (1, 1)]
        }
    }

    func points(for clip: Clip) -> [SpeedPoint] {
        let length = Double(clip.outPoint - clip.inPoint)
        return shape.map { SpeedPoint(time: clip.inPoint + Int64(($0.0 * length).rounded()), speed: $0.1) }
    }
}
