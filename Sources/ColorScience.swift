import AVFoundation
import Foundation
import simd

/// Основные цвета пространства. У всех белая точка D65, поэтому хроматическая адаптация не нужна.
enum Gamut: String, Codable, CaseIterable, Identifiable {
    case rec709, p3, rec2020, sGamut3, sGamut3Cine, vGamut, arriWG3, arriWG4, canon, davinciWG

    var id: String { rawValue }
    var title: String {
        switch self {
        case .rec709: return "Rec.709 / sRGB"
        case .p3: return "Display P3"
        case .rec2020: return "Rec.2020"
        case .sGamut3: return "S-Gamut3"
        case .sGamut3Cine: return "S-Gamut3.Cine"
        case .vGamut: return "V-Gamut"
        case .arriWG3: return "ARRI Wide Gamut 3"
        case .arriWG4: return "ARRI Wide Gamut 4"
        case .canon: return "Canon Cinema Gamut"
        case .davinciWG: return "DaVinci Wide Gamut"
        }
    }

    /// Координаты xy красного, зелёного и синего по документам производителей и ITU.
    private var primaries: [(x: Double, y: Double)] {
        switch self {
        case .rec709: return [(0.64, 0.33), (0.30, 0.60), (0.15, 0.06)]
        case .p3: return [(0.68, 0.32), (0.265, 0.69), (0.15, 0.06)]
        case .rec2020: return [(0.708, 0.292), (0.170, 0.797), (0.131, 0.046)]
        case .sGamut3: return [(0.73, 0.28), (0.14, 0.855), (0.10, -0.05)]
        case .sGamut3Cine: return [(0.766, 0.275), (0.225, 0.80), (0.089, -0.087)]
        case .vGamut: return [(0.73, 0.28), (0.165, 0.84), (0.10, -0.03)]
        case .arriWG3: return [(0.684, 0.313), (0.221, 0.848), (0.0861, -0.102)]
        case .arriWG4: return [(0.7347, 0.2653), (0.1424, 0.8576), (0.0991, -0.0308)]
        case .canon: return [(0.74, 0.27), (0.17, 1.14), (0.08, -0.10)]
        case .davinciWG: return [(0.80, 0.313), (0.1682, 0.9877), (0.079, -0.1155)]
        }
    }

    /// Линейный RGB -> CIE XYZ.
    var toXYZ: double3x3 {
        func xyz(_ x: Double, _ y: Double) -> SIMD3<Double> { SIMD3(x / y, 1, (1 - x - y) / y) }
        let columns = primaries.map { xyz($0.x, $0.y) }
        let matrix = double3x3(columns: (columns[0], columns[1], columns[2]))
        let scale = matrix.inverse * xyz(0.3127, 0.3290)
        return matrix * double3x3(diagonal: scale)
    }
}

/// Передаточные функции. Линейная единица — белый 100%; для HLG и PQ это 203 нита (BT.2408).
enum Curve: String, Codable, CaseIterable, Identifiable {
    case gamma22, gamma24, gamma26, bt1886, srgb, rec709, linear, hlg, pq
    case appleLog, slog3, vlog, logC3, logC4, clog, clog2, clog3, davinci

    var id: String { rawValue }
    var title: String {
        switch self {
        case .gamma22: return "Гамма 2.2"
        case .gamma24: return "Гамма 2.4"
        case .gamma26: return "Гамма 2.6"
        case .bt1886: return "BT.1886"
        case .srgb: return "sRGB"
        case .rec709: return "Rec.709 (камера)"
        case .linear: return "Линейная"
        case .hlg: return "Rec.2100 HLG"
        case .pq: return "Rec.2100 PQ"
        case .appleLog: return "Apple Log"
        case .slog3: return "S-Log3"
        case .vlog: return "V-Log"
        case .logC3: return "ARRI LogC3"
        case .logC4: return "ARRI LogC4"
        case .clog: return "Canon Log"
        case .clog2: return "Canon Log 2"
        case .clog3: return "Canon Log 3"
        case .davinci: return "DaVinci Intermediate"
        }
    }

    /// Номер в Color.ci.metal. BT.1886 при нулевом чёрном совпадает с гаммой 2.4.
    var kernelID: Int {
        switch self {
        case .linear: return 0
        case .gamma22: return 1
        case .gamma24, .bt1886: return 2
        case .gamma26: return 3
        case .srgb: return 4
        case .rec709: return 5
        case .hlg: return 6
        case .pq: return 7
        case .appleLog: return 8
        case .slog3: return 9
        case .vlog: return 10
        case .logC3: return 11
        case .logC4: return 12
        case .clog: return 13
        case .clog2: return 14
        case .clog3: return 15
        case .davinci: return 16
        }
    }

    /// Сигнал серой карты 18%: вокруг него поворачивается контраст.
    var middleGray: Double {
        switch self {
        case .linear: return 0.18
        case .gamma22: return 0.458656
        case .gamma24, .bt1886: return 0.489437
        case .gamma26: return 0.517090
        case .srgb: return 0.461356
        case .rec709: return 0.409008
        case .hlg: return 0.436229
        case .pq: return 0.410897
        case .appleLog: return 0.488272
        case .slog3: return 0.410557
        case .vlog: return 0.423311
        case .logC3: return 0.391007
        case .logC4: return 0.278396
        case .clog: return 0.343390
        case .clog2: return 0.398255
        case .clog3: return 0.343389
        case .davinci: return 0.336043
        }
    }

    /// Линейный свет при сигнале 1.
    var peak: Double {
        switch self {
        case .hlg: return 4.9261
        case .pq: return 49.2611
        case .appleLog: return 12
        case .slog3: return 38.4209
        case .vlog: return 46.0855
        case .logC3: return 55.0796
        case .logC4: return 469.8
        case .clog: return 7.4663
        case .clog2: return 59.2345
        case .clog3: return 14.6683
        case .davinci: return 100
        default: return 1
        }
    }
}

/// Что означают числа сигнала: цвета пространства и кривая.
struct Encoding: Codable, Equatable {
    var gamut: Gamut
    var curve: Curve

    /// Обычное SDR-видео. Таким сигналом заканчивается граф.
    static let video = Encoding(gamut: .rec709, curve: .gamma24)
    static let hlg = Encoding(gamut: .rec2020, curve: .hlg)
    /// Рабочее пространство Core Image, в котором складываются слои.
    static let working = Encoding(gamut: .rec709, curve: .linear)

    /// Определяет кодировку дорожки по цветовым тегам файла.
    static func of(_ format: CMFormatDescription) -> Encoding {
        func tag(_ key: CFString) -> String? {
            CMFormatDescriptionGetExtension(format, extensionKey: key) as? String
        }
        let gamut: Gamut
        switch tag(kCMFormatDescriptionExtension_ColorPrimaries) {
        case String(kCMFormatDescriptionColorPrimaries_ITU_R_2020): gamut = .rec2020
        case String(kCMFormatDescriptionColorPrimaries_P3_D65): gamut = .p3
        default: gamut = .rec709
        }
        if #available(iOS 17.2, *),
           tag(kCMFormatDescriptionExtension_LogTransferFunction) == String(kCMFormatDescriptionLogTransferFunction_AppleLog) {
            return Encoding(gamut: .rec2020, curve: .appleLog)
        }
        switch tag(kCMFormatDescriptionExtension_TransferFunction) {
        case String(kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG): return Encoding(gamut: gamut, curve: .hlg)
        case String(kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ): return Encoding(gamut: gamut, curve: .pq)
        case String(kCMFormatDescriptionTransferFunction_Linear): return Encoding(gamut: gamut, curve: .linear)
        default: return Encoding(gamut: gamut, curve: .gamma24)
        }
    }

    static func of(_ url: URL) async throws -> Encoding {
        guard let track = try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first,
              let format = try await track.load(.formatDescriptions).first else { return .video }
        return of(format)
    }
}

/// В чём сохраняется готовое видео.
enum Output: String, Codable, CaseIterable, Identifiable {
    case sdr, hlg

    var id: String { rawValue }
    var title: String { self == .sdr ? "SDR, Rec.709" : "HDR, HLG 10 бит" }
    var encoding: Encoding { self == .sdr ? .video : .hlg }
}

/// Color Space Transform: вход -> линейный свет -> выход.
struct CST: Codable, Equatable {
    var input: Encoding
    var output = Encoding.video
    var toneMap = true
    var fitGamut = true

    var isIdentity: Bool { input == output }
    /// Линейный RGB входа -> линейный RGB выхода.
    var matrix: double3x3 { output.gamut.toXYZ.inverse * input.gamut.toXYZ }
    /// Во сколько раз вход ярче, чем умеет выход. 0 — сжимать нечего.
    var headroom: Double {
        toneMap && input.curve.peak > output.curve.peak ? input.curve.peak / output.curve.peak : 0
    }
}
