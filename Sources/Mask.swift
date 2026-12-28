import AVFoundation
import CoreImage
import Vision

/// Где действует нода: по цвету, по форме или там, где совпало и то и другое.
struct Mask: Codable, Equatable {
    var qualifier: Qualifier?
    var window: Window?
    var inverted = false

    var isEmpty: Bool { qualifier == nil && window == nil }
}

/// Выбор по оттенку, насыщенности и яркости. Все значения 0...1.
struct Qualifier: Codable, Equatable {
    var hue: Double = 0            // середина: 0 красный, 1/3 зелёный, 2/3 синий
    var hueWidth: Double = 1       // 1 — любой оттенок
    var saturationLow: Double = 0
    var saturationHigh: Double = 1
    var lumaLow: Double = 0
    var lumaHigh: Double = 1
    var softness: Double = 0.1
    var blur: Double = 0

    /// Диапазон вокруг цвета, взятого пипеткой.
    static func around(red: Double, green: Double, blue: Double) -> Qualifier {
        let high = max(red, green, blue), low = min(red, green, blue), range = high - low
        let luma: Double = 0.2126 * red + 0.7152 * green + 0.0722 * blue
        let saturation: Double = high > 0 ? range / high : 0
        var result = Qualifier()
        result.lumaLow = max(0, luma - 0.25)
        result.lumaHigh = min(1, luma + 0.25)
        // У серого оттенка нет: выбираем только по яркости и малой насыщенности.
        guard saturation > 0.08 else {
            result.saturationHigh = 0.12
            return result
        }
        let sector: Double
        if high == red {
            sector = (green - blue) / range
        } else if high == green {
            sector = 2 + (blue - red) / range
        } else {
            sector = 4 + (red - green) / range
        }
        result.hue = (sector / 6 + 1).truncatingRemainder(dividingBy: 1)
        result.hueWidth = 0.12
        result.saturationLow = max(0.05, saturation - 0.3)
        return result
    }
}

/// Форма в долях исходного кадра, от левого верхнего угла.
struct Window: Codable, Equatable {
    enum Shape: String, Codable, CaseIterable, Identifiable {
        case ellipse, rectangle, gradient
        var id: String { rawValue }
        var title: String {
            switch self {
            case .ellipse: return "Овал"
            case .rectangle: return "Прямоугольник"
            case .gradient: return "Градиент"
            }
        }
    }

    /// Сдвиг и размер формы относительно момента, с которого началось слежение.
    struct Step: Codable, Equatable {
        var time: Int64   // время исходного файла
        var dx: Double
        var dy: Double
        var scale: Double
    }

    var shape = Shape.ellipse
    var x: Double = 0.5
    var y: Double = 0.5
    var width: Double = 0.4
    var height: Double = 0.4
    var rotation: Double = 0   // градусы по часовой стрелке
    var softness: Double = 0.25
    var track: [Step] = []

    /// Форма в указанный момент исходника с учётом слежения.
    func at(_ time: Int64) -> Window {
        guard let first = track.first, let last = track.last else { return self }
        let step: Step
        if time <= first.time {
            step = first
        } else if time >= last.time {
            step = last
        } else {
            let next = track.firstIndex { $0.time > time } ?? track.count - 1
            let a = track[next - 1], b = track[next]
            let t = Double(time - a.time) / Double(max(1, b.time - a.time))
            step = Step(time: time, dx: mix(a.dx, b.dx, t), dy: mix(a.dy, b.dy, t), scale: mix(a.scale, b.scale, t))
        }
        var result = self
        result.x += step.dx
        result.y += step.dy
        result.width *= step.scale
        result.height *= step.scale
        return result
    }
}

extension Clip {
    /// Переводит точку исходника в точку кадра проекта. Обе — в долях, от левого верхнего угла.
    /// Повторяет размещение из Compositor.arrange.
    func frameTransform(source: CGSize, canvas: CGSize, at time: Int64) -> CGAffineTransform {
        guard source.width > 0, source.height > 0 else { return .identity }
        let sx = canvas.width / source.width, sy = canvas.height / source.height
        let fit = fill && !blurredBackground ? max(sx, sy) : min(sx, sy)
        let placement = placement(at: time)
        let scale = fit * CGFloat(placement.scale)
        return CGAffineTransform(translationX: -0.5, y: -0.5)
            .concatenating(CGAffineTransform(scaleX: source.width * scale, y: source.height * scale))
            .concatenating(CGAffineTransform(rotationAngle: CGFloat(placement.rotation * Double.pi / 180)))
            .concatenating(CGAffineTransform(scaleX: 1 / canvas.width, y: 1 / canvas.height))
            .concatenating(CGAffineTransform(translationX: 0.5 + CGFloat(placement.x), y: 0.5 + CGFloat(placement.y)))
    }
}

// MARK: - Слежение

/// Ведёт форму за объектом в обе стороны от текущего кадра.
enum Tracker {
    static let interval = ticksPerSecond / 15

    static func follow(_ window: Window, in clip: Clip, from time: Int64,
                       progress: @escaping @MainActor (Double) -> Void) async throws -> [Window.Step] {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: clip.url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 640)
        generator.requestedTimeToleranceBefore = cmTime(interval / 2)
        generator.requestedTimeToleranceAfter = cmTime(interval / 2)

        let start = clamp(time, clip.inPoint, clip.outPoint)
        let forward = Array(stride(from: start, to: clip.outPoint, by: Int(interval)))
        let backward = Array(stride(from: start, through: clip.inPoint, by: -Int(interval)))
        let total = Double(max(1, forward.count + backward.count))
        var steps: [Window.Step] = []
        var done = 0.0
        for times in [forward, backward] {
            let handler = VNSequenceRequestHandler()
            // У Vision начало координат слева снизу.
            let box = CGRect(x: window.x - window.width / 2, y: 1 - window.y - window.height / 2,
                             width: window.width, height: window.height).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            guard box.width > 0.01, box.height > 0.01 else { throw EditorError.track("форма за пределами кадра") }
            var current = VNDetectedObjectObservation(boundingBox: box)
            for (index, moment) in times.enumerated() {
                try Task.checkCancellation()
                let image = try await generator.image(at: cmTime(moment)).image
                if index > 0 {
                    let request = VNTrackObjectRequest(detectedObjectObservation: current)
                    request.trackingLevel = .accurate
                    try handler.perform([request], on: image)
                    // Объект потерян: дальше форма стоит на последнем месте.
                    guard let found = request.results?.first as? VNDetectedObjectObservation, found.confidence > 0.3 else { break }
                    current = found
                } else {
                    let request = VNTrackObjectRequest(detectedObjectObservation: current)
                    request.trackingLevel = .accurate
                    try handler.perform([request], on: image)
                }
                let rect = current.boundingBox
                let growth: CGFloat = (rect.width * rect.height) / (box.width * box.height)
                steps.append(Window.Step(time: moment, dx: Double(rect.midX - box.midX), dy: Double(box.midY - rect.midY),
                                         scale: Double(growth.squareRoot())))
                done += 1
                await progress(done / total)
            }
        }
        // Начальный кадр попал в оба прохода.
        var seen = Set<Int64>()
        return steps.filter { seen.insert($0.time).inserted }.sorted { $0.time < $1.time }
    }
}
