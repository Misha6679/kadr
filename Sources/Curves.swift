import CoreImage
import Foundation

struct CurvePoint: Codable, Equatable {
    var x: Double
    var y: Double
}

/// Кривая по точкам, без волн между ними (монотонная кубическая интерполяция). За краями продолжается по прямой.
struct ToneCurve: Codable, Equatable {
    var points = [CurvePoint(x: 0, y: 0), CurvePoint(x: 1, y: 1)]

    var isNeutral: Bool { self == ToneCurve() }

    /// Готовая функция: наклоны считаются один раз.
    var function: (Double) -> Double {
        let p = points
        guard p.count > 1 else { return { $0 } }
        let slopes = zip(p, p.dropFirst()).map { ($1.y - $0.y) / max($1.x - $0.x, 0.0001) }
        var tangents = [slopes[0]]
        for (left, right) in zip(slopes, slopes.dropFirst()) {
            // Среднее гармоническое не даёт кривой выскочить за соседние точки.
            tangents.append(left * right <= 0 ? 0 : 2 * left * right / (left + right))
        }
        tangents.append(slopes[slopes.count - 1])
        return { x in
            if x <= p[0].x { return p[0].y + (x - p[0].x) * tangents[0] }
            if let end = p.last, let slope = tangents.last, x >= end.x { return end.y + (x - end.x) * slope }
            let i = (p.firstIndex { $0.x > x } ?? 1) - 1
            let width = p[i + 1].x - p[i].x
            let t = (x - p[i].x) / width
            // Эрмитов кубический отрезок между двумя точками.
            let back: Double = 1 - t
            let a: Double = (1 + 2 * t) * back * back
            let b: Double = t * back * back * width
            let c: Double = t * t * (3 - 2 * t)
            let d: Double = t * t * (t - 1) * width
            let left: Double = a * p[i].y + b * tangents[i]
            let right: Double = c * p[i + 1].y + d * tangents[i + 1]
            return left + right
        }
    }

    /// Добавляет точку и возвращает её номер.
    mutating func insert(x: Double, y: Double) -> Int {
        let place = points.firstIndex { $0.x > x } ?? points.count
        points.insert(CurvePoint(x: x, y: y), at: place)
        return place
    }

    /// Двигает точку, не давая ей обогнать соседей.
    mutating func move(_ index: Int, x: Double, y: Double) {
        let low = index > 0 ? points[index - 1].x + 0.01 : 0
        let high = index + 1 < points.count ? points[index + 1].x - 0.01 : 1
        points[index] = CurvePoint(x: clamp(x, low, max(low, high)), y: clamp(y, 0, 1))
    }

    /// Крайние точки остаются всегда.
    mutating func remove(_ index: Int) {
        if index > 0, index < points.count - 1 { points.remove(at: index) }
    }
}

struct Curves: Codable, Equatable {
    var master = ToneCurve()
    var red = ToneCurve()
    var green = ToneCurve()
    var blue = ToneCurve()

    private static let domain = (low: -0.25, high: 1.25)
    private static let count = 1024
    private static let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!

    /// Общая кривая, затем кривая канала.
    func apply(to image: CIImage) -> CIImage {
        let common = master.function
        let channels = [red.function, green.function, blue.function]
        var table: [Float] = []
        table.reserveCapacity(Self.count * 3)
        for index in 0..<Self.count {
            let x = mix(Self.domain.low, Self.domain.high, Double(index) / Double(Self.count - 1))
            for channel in channels { table.append(Float(channel(common(x)))) }
        }
        // Пространство фильтра равно рабочему, поэтому сигнал он не пересчитывает.
        return image.applyingFilter("CIColorCurves", parameters: [
            "inputCurvesData": table.withUnsafeBufferPointer { Data(buffer: $0) },
            "inputCurvesDomain": CIVector(x: Self.domain.low, y: Self.domain.high),
            "inputColorSpace": Self.space
        ])
    }
}
