import CoreMedia
import CoreGraphics
import Foundation

/// Все времена в проекте хранятся целыми тиками (600 в секунду), без накопления ошибок Double.
let ticksPerSecond: Int64 = 600

func seconds(_ ticks: Int64) -> Double { Double(ticks) / Double(ticksPerSecond) }
func ticks(_ seconds: Double) -> Int64 {
    guard seconds.isFinite else { return 0 }
    return Int64((seconds * Double(ticksPerSecond)).rounded())
}
func cmTime(_ ticks: Int64) -> CMTime { CMTime(value: ticks, timescale: CMTimeScale(ticksPerSecond)) }

enum Aspect: String, Codable, CaseIterable, Identifiable {
    case vertical = "9:16"
    case horizontal = "16:9"

    var id: String { rawValue }
    var renderSize: CGSize {
        self == .vertical ? CGSize(width: 1080, height: 1920) : CGSize(width: 1920, height: 1080)
    }
}

/// Нода цветокоррекции. Нода из Cut всегда первая в массиве; на этапе 3 она станет первой нодой графа.
struct ColorNode: Codable, Equatable {
    var exposure: Double = 0      // стопы, -2...2
    var contrast: Double = 1      // 0.5...1.5
    var saturation: Double = 1    // 0...2
    var temperature: Double = 0   // -1 холоднее ... 1 теплее

    var isNeutral: Bool { self == ColorNode() }
}

/// Маркер привязан ко времени исходного файла, поэтому переживает обрезку и перестановку.
struct Marker: Codable, Equatable, Identifiable {
    var id = UUID()
    var time: Int64
    var text: String
}

struct Clip: Codable, Equatable, Identifiable {
    var id = UUID()
    var fileName: String          // только имя: путь к контейнеру приложения может меняться
    var sourceDuration: Int64
    var inPoint: Int64
    var outPoint: Int64
    var fill = true               // true: заполнить кадр с обрезкой, false: вписать целиком
    var nodes: [ColorNode] = [ColorNode()]
    var markers: [Marker] = []

    var duration: Int64 { outPoint - inPoint }
    var url: URL { ProjectStore.mediaDirectory.appendingPathComponent(fileName) }
}

struct Project: Codable, Equatable {
    var schemaVersion = 1
    var aspect = Aspect.vertical
    var clips: [Clip] = []

    var duration: Int64 { clips.reduce(0) { $0 + $1.duration } }

    func start(of index: Int) -> Int64 { clips.prefix(index).reduce(0) { $0 + $1.duration } }

    /// Клип под позицией таймлайна и смещение внутри него.
    func locate(_ time: Int64) -> (index: Int, offset: Int64)? {
        var cursor: Int64 = 0
        for (index, clip) in clips.enumerated() {
            if time < cursor + clip.duration { return (index, max(0, time - cursor)) }
            cursor += clip.duration
        }
        guard let last = clips.indices.last else { return nil }
        return (last, clips[last].duration)
    }
}
