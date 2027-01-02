import CoreGraphics
import CoreVideo

/// Кадр в серых тонах, 0...1.
struct GrayFrame: Equatable {
    let width: Int, height: Int
    var pixels: [Float]

    init?(_ image: CGImage, side: Int) {
        let scale = Double(side) / Double(max(image.width, image.height))
        width = max(8, Int((Double(image.width) * scale).rounded()))
        height = max(8, Int((Double(image.height) * scale).rounded()))
        var bytes = [UInt8](repeating: 0, count: width * height)
        let size = CGRect(x: 0, y: 0, width: width, height: height), row = width, rows = height
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: row, height: rows, bitsPerComponent: 8, bytesPerRow: row,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: size)
            return true
        }
        guard drawn else { return nil }
        pixels = bytes.map { Float($0) / 255 }
    }

    init(width: Int, height: Int, pixels: [Float]) {
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    /// Яркость прямо из кадра видео (420v), усреднённая по квадратам. nil, если формат другой.
    init?(_ buffer: CVPixelBuffer, side: Int) {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let full = (width: CVPixelBufferGetWidthOfPlane(buffer, 0), height: CVPixelBufferGetHeightOfPlane(buffer, 0))
        let row = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let box = max(1, Int((Double(max(full.width, full.height)) / Double(side)).rounded()))
        let columns = full.width / box, rows = full.height / box
        guard columns >= 8, rows >= 8 else { return nil }
        var result = [Float](repeating: 0, count: columns * rows)
        let scale = 1 / (219 * Float(box * box))
        for y in 0..<rows {
            for x in 0..<columns {
                var sum = 0
                for line in 0..<box {
                    let start = base + (y * box + line) * row + x * box
                    for place in 0..<box { sum += Int(start[place]) }
                }
                result[y * columns + x] = max(0, Float(sum - 16 * box * box) * scale)
            }
        }
        self.init(width: columns, height: rows, pixels: result)
    }

    /// Вдвое меньше по каждой стороне.
    var halved: GrayFrame {
        let columns = width / 2, rows = height / 2
        var result = [Float](repeating: 0, count: columns * rows)
        for y in 0..<rows {
            for x in 0..<columns {
                let i = 2 * y * width + 2 * x
                let sum: Float = pixels[i] + pixels[i + 1] + pixels[i + width] + pixels[i + width + 1]
                result[y * columns + x] = sum / 4
            }
        }
        return GrayFrame(width: columns, height: rows, pixels: result)
    }

    /// Мелкие детали относительно контраста кадра. Сравнивать можно только кадры одного плана.
    var sharpness: Float {
        var sum: Float = 0, squares: Float = 0
        for y in 1..<height - 1 {
            for x in 1..<width - 1 {
                let i = y * width + x
                let around: Float = pixels[i - 1] + pixels[i + 1] + pixels[i - width] + pixels[i + width]
                let value: Float = 4 * pixels[i] - around
                sum += value
                squares += value * value
            }
        }
        let count = Float((width - 2) * (height - 2))
        let mean = light
        var spread: Float = 0
        for value in pixels { spread += (value - mean) * (value - mean) }
        spread /= Float(pixels.count)
        let average: Float = sum / count
        let variance: Float = squares / count - average * average
        return variance / (spread + 0.0001)
    }
    var light: Float { pixels.reduce(0, +) / Float(pixels.count) }

    var histogram: [Float] {
        var bins = [Float](repeating: 0, count: 32)
        for value in pixels { bins[max(0, min(31, Int(value * 32)))] += 1 }
        return bins.map { $0 / Float(pixels.count) }
    }

    /// Средние по столбцам и по строкам.
    var profiles: (x: [Float], y: [Float]) {
        var x = [Float](repeating: 0, count: width), y = [Float](repeating: 0, count: height)
        for row in 0..<height {
            for column in 0..<width {
                let value = pixels[row * width + column]
                x[column] += value / Float(height)
                y[row] += value / Float(width)
            }
        }
        return (x, y)
    }

    /// Насколько съехал профиль b относительно a, в точках с долями.
    static func shift(_ a: [Float], _ b: [Float]) -> Float {
        let count = a.count, reach = max(2, count * 8 / 100)
        let costs = (-reach...reach).map { offset -> Float in
            let range = max(0, -offset)..<count - max(0, offset)
            let gaps = range.map { a[$0] - b[$0 + offset] }
            let mean = gaps.reduce(0, +) / Float(gaps.count)     // общая смена яркости — не движение
            var total: Float = 0
            for gap in gaps { total += abs(gap - mean) }
            return total / Float(gaps.count)
        }
        let best = costs.indices.min { costs[$0] < costs[$1] } ?? reach
        guard best > 0, best < 2 * reach else { return Float(best - reach) }
        let bend = costs[best - 1] - 2 * costs[best] + costs[best + 1]
        let part = bend > 0 ? clamp(0.5 * (costs[best - 1] - costs[best + 1]) / bend, -0.5, 0.5) : 0
        return Float(best - reach) + part
    }
}

/// Один замер: пара кадров через 1/15 с, раз в полсекунды.
struct Glance {
    var time: Double          // секунды файла, настоящее время первого кадра
    var gap: Double           // настоящий промежуток до второго кадра
    var sharpness: Float, light: Float
    var histogram: [Float]
    var speedX: Double, speedY: Double   // ход камеры, ширин кадра в секунду

    /// big — кадр 640 точек, first и second — та же пара по 160 точек. nil, если генератор вернул один и тот же кадр.
    init?(big: GrayFrame, first: GrayFrame, second: GrayFrame, time: Double, gap: Double) {
        guard gap > 0.01 else { return nil }
        self.time = time
        self.gap = gap
        sharpness = big.sharpness
        light = big.light
        histogram = first.histogram
        let a = first.profiles, b = second.profiles
        let width = Double(first.width) * gap
        speedX = Double(GrayFrame.shift(a.x, b.x)) / width
        speedY = Double(GrayFrame.shift(a.y, b.y)) / width
    }

    /// 0 — тот же план, 1 — ничего общего. От 0,25 считаем сменой плана.
    func difference(_ other: Glance) -> Float {
        zip(histogram, other.histogram).reduce(0) { $0 + abs($1.0 - $1.1) } / 2
    }
}

/// Кусок одного плана, около трёх секунд: из таких Claude выбирает кадры.
struct Piece: Codable, Equatable {
    var from: Double, to: Double
    var shot: Int             // номер плана: склейка не должна заходить на соседний
    var blurred: Bool
    var light: Float
    var pan: Double           // ровный ход камеры, ширин кадра в секунду
    var shake: Double?        // дрожание; nil — замеров мало
    // Дальше то, что видит Vision. Пусто, если он не сработал.
    var faces = 0
    var faceHeight = 0.0      // доля высоты кадра
    var focus: Double?        // куда смотрит глаз, 0...1 по ширине
    var labels: [String] = []
    var beauty: Double?       // -1...1
    var camera: String?       // что делает камера; nil — кусок из редких замеров, там есть только pan и shake
    var rough: Bool?          // ровной работы камеры в плане не нашлось
    var best: Double?         // самый живой момент куска, секунды файла
    var life: Double?         // сколько движения вокруг него, 0...1; nil — не измерено
    var print: PlacePrint?    // приметы фона: по ним узнаём кадры с одного места

    /// Одна оценка вместо россыпи чисел, 0...1: по ней Claude отбирает кадры без речи.
    var quality: Double {
        var value = beauty.map { ($0 + 1) / 2 } ?? 0.6
        if blurred { value -= 0.4 }
        if let shake, shake > 0.2 { value -= 0.25 }
        if light < 0.12 { value -= 0.2 }
        if rough == true { value -= 0.15 }
        // Красивый, но застывший кадр в ролике под музыку выглядит фотографией.
        if let life { value += life < 0.06 ? -0.15 : 0.2 * min(1, life / 0.4) }
        return clamp(value, 0, 1)
    }

    /// Рабочие части плана -> куски не длиннее трёх-четырёх секунд. Наводка и опускание камеры сюда не попадают.
    static func split(_ takes: [Take], in shot: CameraReader.Shot, number: Int, target: Double) -> [Piece] {
        takes.flatMap { take -> [Piece] in
            let count = max(1, Int((take.length / target).rounded()))
            let share = take.length / Double(count)
            return (0..<count).map { index in
                let from = take.from + share * Double(index), to = take.from + share * Double(index + 1)
                let steps = shot.steps.filter { $0.time >= from && $0.time < to }
                let soft = steps.filter(\.soft).count
                let peak = liveliest(steps, from, to)
                // Дрожь здесь измерена иначе, чем у редких замеров: 0,1 ширины кадра в секунду — уже заметная тряска.
                return Piece(from: from, to: to, shot: number, blurred: soft * 2 > steps.count, light: shot.light,
                             pan: (take.x * take.x + take.y * take.y).squareRoot(), shake: 2 * take.shake,
                             camera: take.title, rough: take.kind == .rough, best: peak?.time, life: peak?.life)
            }
        }
    }

    /// Где в куске больше всего происходит: ровный ход камеры и движение людей. Размытые места и рывки не считаются.
    /// Если кусок спокойный, берём середину.
    static func liveliest(_ steps: [CameraStep], _ from: Double, _ to: Double) -> (time: Double, life: Double)? {
        guard steps.count >= 3 else { return nil }
        let values = steps.map { step -> Double in
            if step.lost || step.soft { return -1 }
            let speed = (step.x * step.x + step.y * step.y + step.zoom * step.zoom).squareRoot()
            return min(1, 1.5 * min(speed, 0.5) + 2 * step.stir)
        }
        let middle = (from + to) / 2, half = max(0.1, (to - from) / 2)
        var best: (score: Double, time: Double, life: Double)?
        for index in steps.indices {
            let near = values[max(0, index - 3)...min(values.count - 1, index + 3)]
            let life = near.reduce(0, +) / Double(near.count)
            let score = life - 0.1 * abs(steps[index].time - middle) / half
            if best.map({ score > $0.score }) ?? true { best = (score, steps[index].time, life) }
        }
        return best.map { ($0.time, clamp($0.life, 0, 1)) }
    }

    /// Планы -> куски. target — желаемая длина, при длинном материале больше трёх секунд.
    static func split(_ looks: [Glance], from first: Double = 0, length: Double, target: Double = 3) -> [Piece] {
        guard !looks.isEmpty else { return [] }
        var shots: [[Glance]] = [[looks[0]]]
        for look in looks.dropFirst() {
            if let last = shots[shots.count - 1].last, last.difference(look) < 0.25 {
                shots[shots.count - 1].append(look)
            } else {
                shots.append([look])
            }
        }
        var result: [Piece] = []
        for (number, shot) in shots.enumerated() {
            // Смена плана где-то между двумя замерами: этот промежуток не отдаём никому.
            let from = number == 0 ? first : shot[0].time
            let to = number == shots.count - 1 ? length : shot[shot.count - 1].time
            guard to - from >= 0.4 else { continue }
            let sorted = shot.map(\.sharpness).sorted()
            let best = sorted[(sorted.count - 1) * 9 / 10]
            let count = max(1, Int(((to - from) / target).rounded()))
            for index in 0..<count {
                let share: Double = (to - from) / Double(count)
                let a: Double = from + share * Double(index), b: Double = from + share * Double(index + 1)
                let part = shot.filter { $0.time >= a && $0.time < b }
                guard !part.isEmpty else { continue }
                let soft = part.filter { $0.sharpness < 0.25 * best }.count
                var jolts: [Double] = []
                for i in part.indices.dropFirst().dropLast() {
                    let sideX: Double = part[i - 1].speedX + part[i + 1].speedX, sideY: Double = part[i - 1].speedY + part[i + 1].speedY
                    let dx: Double = part[i].speedX - sideX / 2, dy: Double = part[i].speedY - sideY / 2
                    jolts.append((dx * dx + dy * dy).squareRoot())
                }
                let panX = middle(part.map(\.speedX)), panY = middle(part.map(\.speedY))
                result.append(Piece(from: a, to: b, shot: number, blurred: soft * 2 > part.count,
                                    light: part.map(\.light).reduce(0, +) / Float(part.count),
                                    pan: (panX * panX + panY * panY).squareRoot(),
                                    shake: jolts.count >= 2 ? middle(jolts) : nil))
            }
        }
        return result
    }

    private static func middle(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }
}
