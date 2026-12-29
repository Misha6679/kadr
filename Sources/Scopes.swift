import CoreImage
import CoreVideo
import simd
import SwiftUI

/// Считает скоп по кадрам, которые компоновщик уже отдал на экран. Работает только пока скоп открыт.
final class ScopeFeed: @unchecked Sendable {
    static let shared = ScopeFeed()
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "scopes", qos: .userInitiated)
    private var kind: ScopeKind?
    private var publish: ((CGImage?) -> Void)?
    private var pending: CVPixelBuffer?
    private var last: CVPixelBuffer?
    private var busy = false
    private var keeps = false

    /// Пипетке нужен последний кадр, даже если скоп закрыт.
    func keepFrames(_ value: Bool) {
        lock.withLock {
            keeps = value
            if !value, kind == nil { last = nil }
        }
    }

    /// Средний цвет вокруг точки последнего кадра. Координаты в долях, от левого верхнего угла.
    func color(x: Double, y: Double) -> SIMD3<Double>? {
        guard let buffer = lock.withLock({ last }) else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        var sum = SIMD3<Double>.zero
        for dy in -4...4 {
            for dx in -4...4 {
                let column = min(width - 1, max(0, Int(x * Double(width)) + dx))
                let row = min(height - 1, max(0, Int(y * Double(height)) + dy))
                let pixel = base + row * stride + column * 4
                sum += SIMD3(Double(pixel[2]), Double(pixel[1]), Double(pixel[0]))
            }
        }
        return sum / (81 * 255)
    }

    func start(_ kind: ScopeKind, publish: @escaping (CGImage?) -> Void) {
        lock.withLock {
            self.kind = kind
            self.publish = publish
            pending = pending ?? last   // на паузе новых кадров нет, показываем прежний в новом виде
        }
        wake()
    }

    func stop() {
        lock.withLock {
            kind = nil
            publish = nil
            pending = nil
            if !keeps { last = nil }
        }
    }

    func submit(_ buffer: CVPixelBuffer) {
        let open: Bool = lock.withLock {
            if keeps { last = buffer }
            if kind != nil { pending = buffer }
            return kind != nil
        }
        if open { wake() }
    }

    private static let context = CIContext(options: [.workingColorSpace: NSNull()])

    /// Кадр HDR приходит в 10 битах YCbCr: для скопа переписываем его уменьшенным в обычный RGB, числа сигнала те же.
    private static func readable(_ buffer: CVPixelBuffer) -> CVPixelBuffer {
        if !isHDR(buffer) { return buffer }
        let source = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()])
        let small = source.transformed(by: CGAffineTransform(scaleX: 0.25, y: 0.25))
        var created: CVPixelBuffer?
        CVPixelBufferCreate(nil, Int(small.extent.width), Int(small.extent.height), kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary, &created)
        guard let created else { return buffer }
        context.render(small, to: created, bounds: small.extent, colorSpace: nil)
        return created
    }

    /// В 10 битах компоновщик отдаёт только HDR.
    private static func isHDR(_ buffer: CVPixelBuffer) -> Bool {
        CVPixelBufferGetPixelFormatType(buffer) != kCVPixelFormatType_32BGRA
    }

    private func wake() {
        let idle: Bool = lock.withLock {
            if busy || pending == nil { return false }
            busy = true
            return true
        }
        if idle { queue.async { self.run() } }
    }

    /// Берёт самый свежий кадр, пропуская те, что пришли за время расчёта: скоп не должен тормозить видео.
    private func run() {
        while true {
            let next: (CVPixelBuffer, ScopeKind, (CGImage?) -> Void)? = lock.withLock {
                guard let buffer = pending, let kind, let publish else {
                    busy = false
                    return nil
                }
                pending = nil
                last = buffer
                return (buffer, kind, publish)
            }
            guard let (buffer, kind, publish) = next else { return }
            let signal: Encoding = Self.isHDR(buffer) ? .hlg : .video
            let image = ScopePicture(kind, Self.readable(buffer), signal: signal).image(kind)
            DispatchQueue.main.async { publish(image) }
            usleep(50_000)
        }
    }
}

enum ScopeKind: String, CaseIterable, Identifiable {
    case waveform, overlay, parade, vectorscope, skin, histogram, chromaticity

    var id: String { rawValue }
    var title: String {
        switch self {
        case .waveform: return "Waveform"
        case .overlay: return "RGB"
        case .parade: return "Parade"
        case .vectorscope: return "Вектор"
        case .skin: return "Кожа"
        case .histogram: return "Гистограмма"
        case .chromaticity: return "CIE"
        }
    }
    /// Круглые и координатные скопы нельзя растягивать.
    var keepsShape: Bool { self == .vectorscope || self == .skin || self == .chromaticity }
}

/// Картинка скопа: яркость точки показывает, сколько пикселей кадра туда попало.
struct ScopePicture {
    static let width = 240
    static let height = 160
    /// Количество пикселей: строка сверху вниз, столбец, канал (красный, зелёный, синий).
    private(set) var counts = [UInt32](repeating: 0, count: 240 * 160 * 3)
    private(set) var samples = 0

    /// Поле CIE: x по ширине 0...0,8 и y по высоте 0...0,9, в одном масштабе.
    static func chromaPlace(_ x: Double, _ y: Double) -> (across: Double, up: Double) {
        let scale = Double(height) / 0.9
        let left = (Double(width) - 0.8 * scale) / 2
        return ((left + x * scale) / Double(width), y / 0.9)
    }

    init(_ kind: ScopeKind, _ buffer: CVPixelBuffer, signal: Encoding = .video) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return }
        let columns = CVPixelBufferGetWidth(buffer), rows = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        // Примерно 240 на 200 точек кадра: для скопа достаточно и не мешает воспроизведению.
        let stepX = max(1, columns / Self.width), stepY = max(1, rows / 200)
        let toXYZ = signal.gamut.toXYZ
        // Для CIE нужен линейный свет; таблица дешевле степени на каждой точке.
        let linear: [Double] = kind == .chromaticity ? (0...255).map { Self.light(Double($0) / 255, signal.curve) } : []
        for y in Swift.stride(from: 0, to: rows, by: stepY) {
            for x in Swift.stride(from: 0, to: columns, by: stepX) {
                let pixel = base + y * stride + x * 4
                let b = Double(pixel[0]) / 255, g = Double(pixel[1]) / 255, r = Double(pixel[2]) / 255
                samples += 1
                let place = Double(x) / Double(columns)
                switch kind {
                case .waveform:
                    let luma = Self.luma(r, g, b)
                    for channel in 0..<3 { add(place, luma, channel) }
                case .overlay:
                    add(place, r, 0)
                    add(place, g, 1)
                    add(place, b, 2)
                case .parade:
                    add(place / 3, r, 0)
                    add((place + 1) / 3, g, 1)
                    add((place + 2) / 3, b, 2)
                case .vectorscope, .skin:
                    let luma = Self.luma(r, g, b)
                    // Круг вписан по высоте: Cb вправо, Cr вверх. Для кожи увеличен вдвое: её цвета близко к центру.
                    let zoom: Double = kind == .skin ? 2 : 1
                    let cb = (b - luma) / 1.8556 * zoom, cr = (r - luma) / 1.5748 * zoom
                    if max(abs(cb), abs(cr)) > 0.5 { continue }
                    let across = 0.5 + cb * Double(Self.height) / Double(Self.width)
                    let color = [r, g, b]
                    for channel in 0..<3 where color[channel] >= max(r, g, b) * 0.5 { add(across, 0.5 + cr, channel) }
                case .chromaticity:
                    let light = toXYZ * SIMD3(linear[Int(pixel[2])], linear[Int(pixel[1])], linear[Int(pixel[0])])
                    let sum = light.x + light.y + light.z
                    // У почти чёрного цвет — это шум.
                    if light.y < 0.002 || sum <= 0 { continue }
                    let spot = Self.chromaPlace(light.x / sum, light.y / sum)
                    let color = [r, g, b]
                    for channel in 0..<3 where color[channel] >= max(r, g, b) * 0.5 { add(spot.across, spot.up, channel) }
                case .histogram:
                    add(r, nil, 0)
                    add(g, nil, 1)
                    add(b, nil, 2)
                }
            }
        }
    }

    /// Свет по сигналу. Общая яркость на координаты цвета не влияет, поэтому у HLG хватает обратной кривой камеры.
    private static func light(_ v: Double, _ curve: Curve) -> Double {
        guard curve == .hlg else { return pow(v, 2.4) }
        return v <= 0.5 ? v * v / 3 : (exp((v - 0.55991073) / 0.17883277) + 0.28466892) / 12
    }

    private static func luma(_ r: Double, _ g: Double, _ b: Double) -> Double {
        let red: Double = 0.2126 * r
        let green: Double = 0.7152 * g
        let blue: Double = 0.0722 * b
        return red + green + blue
    }

    /// Точка с координатами 0...1, ноль внизу. Без высоты считается столбец гистограммы.
    private mutating func add(_ x: Double, _ y: Double?, _ channel: Int) {
        let column = clamp(Int(x * Double(Self.width)), 0, Self.width - 1)
        var row = 0
        if let y {
            let place: Double = (1 - y) * Double(Self.height - 1) + 0.5
            row = clamp(Int(place), 0, Self.height - 1)
        }
        let index = (row * Self.width + column) * 3 + channel
        counts[index] += 1
    }

    func image(_ kind: ScopeKind) -> CGImage? {
        var pixels = [UInt8](repeating: 0, count: Self.width * Self.height * 4)
        if kind == .histogram {
            let top = Double(counts.max() ?? 0)
            guard top > 0 else { return nil }
            for column in 0..<Self.width {
                for channel in 0..<3 {
                    let share: Double = Double(counts[column * 3 + channel]) / top
                    let bar = Int(share.squareRoot() * Double(Self.height))
                    for row in (Self.height - bar)..<Self.height {
                        let index = (row * Self.width + column) * 4 + channel
                        pixels[index] = 200
                    }
                }
            }
        } else {
            // Ровный фон из одинаковых пикселей не должен гасить редкие.
            let gain: Double = 1530 * Double(Self.width) / Double(max(samples, 1))
            for index in 0..<(Self.width * Self.height) {
                for channel in 0..<3 {
                    let count = Double(counts[index * 3 + channel])
                    let level: Double = min(255, 50 + count * gain)
                    if count > 0 { pixels[index * 4 + channel] = UInt8(level) }
                }
            }
        }
        for index in 0..<(Self.width * Self.height) { pixels[index * 4 + 3] = 255 }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: Self.width, height: Self.height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: Self.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

/// Скоп и выбор его вида.
struct ScopeView: View {
    @AppStorage("scope") private var kind = ScopeKind.waveform
    /// Рядом с вертикальным видео кнопки стоят столбиками, под горизонтальным — строкой.
    let vertical: Bool
    @State private var image: CGImage?

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                Color.black
                if kind.keepsShape {
                    picture.aspectRatio(CGFloat(ScopePicture.width) / CGFloat(ScopePicture.height), contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    picture
                }
            }
            .overlay(Rectangle().stroke(.white.opacity(0.25), lineWidth: 1))
            .accessibilityElement()
            .accessibilityLabel(kind.title)
            .accessibilityIdentifier("scope")
            if vertical {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 66), spacing: 4)], spacing: 4) { choices }
            } else {
                ScrollView(.horizontal, showsIndicators: false) { HStack(spacing: 4) { choices } }.frame(height: 28)
            }
        }
        .onChange(of: kind, initial: true) { _, kind in ScopeFeed.shared.start(kind) { image = $0 } }
        .onDisappear { ScopeFeed.shared.stop() }
    }

    private var choices: some View {
        ForEach(ScopeKind.allCases) { item in
            Button { kind = item } label: {
                Text(item.title)
                    .font(.system(size: 11, weight: item == kind ? .semibold : .regular))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .padding(.horizontal, 6)
                    .frame(maxWidth: .infinity)
                    .frame(height: 26)
                    .background(item == kind ? Color.yellow.opacity(0.3) : .white.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(item == kind ? .isSelected : [])
        }
    }

    private var picture: some View {
        ZStack {
            if let image { Image(decorative: image, scale: 1).resizable() }
            grid
            if kind == .skin { SkinLine().stroke(.orange, lineWidth: 1.5) }
        }
        .allowsHitTesting(false)
    }

    /// Линии 0, 25, 50, 75 и 100% сигнала. У вектороскопа — круг, центр и линия оттенка кожи, у CIE — видимые цвета и охваты.
    private var grid: some View {
        GeometryReader { geometry in
            let size = geometry.size
            Path { path in
                switch kind {
                case .waveform, .overlay, .parade:
                    for level in 0...4 {
                        let y = size.height * CGFloat(level) / 4
                        path.move(to: CGPoint(x: 0, y: y))
                        path.addLine(to: CGPoint(x: size.width, y: y))
                    }
                case .histogram:
                    for level in 0...4 {
                        let x = size.width * CGFloat(level) / 4
                        path.move(to: CGPoint(x: x, y: 0))
                        path.addLine(to: CGPoint(x: x, y: size.height))
                    }
                case .vectorscope, .skin:
                    let center = CGPoint(x: size.width / 2, y: size.height / 2), radius = size.height / 2
                    for share in kind == .skin ? [1.0, 0.5] : [1.0] {
                        let r = radius * share
                        path.addEllipse(in: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
                    }
                    path.move(to: CGPoint(x: center.x - radius, y: center.y))
                    path.addLine(to: CGPoint(x: center.x + radius, y: center.y))
                    path.move(to: CGPoint(x: center.x, y: center.y - radius))
                    path.addLine(to: CGPoint(x: center.x, y: center.y + radius))
                    path.addPath(SkinLine().path(in: CGRect(origin: .zero, size: size)))
                case .chromaticity:
                    func spot(_ x: Double, _ y: Double) -> CGPoint {
                        let place = ScopePicture.chromaPlace(x, y)
                        return CGPoint(x: size.width * place.across, y: size.height * (1 - place.up))
                    }
                    path.addLines(Self.locus.map { spot($0.0, $0.1) })
                    path.closeSubpath()
                    path.addLines([spot(0.64, 0.33), spot(0.30, 0.60), spot(0.15, 0.06)])   // Rec.709
                    path.closeSubpath()
                    path.addLines([spot(0.708, 0.292), spot(0.170, 0.797), spot(0.131, 0.046)])   // Rec.2020
                    path.closeSubpath()
                    let white = spot(0.3127, 0.3290)
                    path.addEllipse(in: CGRect(x: white.x - 3, y: white.y - 3, width: 6, height: 6))
                }
            }
            .stroke(.white.opacity(kind == .chromaticity ? 0.5 : 0.28), lineWidth: 0.7)
        }
    }

    /// Граница видимых цветов: монохроматический свет 380–700 нм, CIE 1931.
    private static let locus: [(Double, Double)] = [
        (0.1741, 0.0050), (0.1714, 0.0051), (0.1644, 0.0109), (0.1566, 0.0177), (0.1440, 0.0297), (0.1241, 0.0578), (0.1096, 0.0868),
        (0.0913, 0.1327), (0.0687, 0.2007), (0.0454, 0.2950), (0.0235, 0.4127), (0.0082, 0.5384), (0.0039, 0.6548), (0.0139, 0.7502),
        (0.0389, 0.8120), (0.0743, 0.8338), (0.1142, 0.8262), (0.1547, 0.8059), (0.2296, 0.7543), (0.3016, 0.6923), (0.3731, 0.6245),
        (0.4441, 0.5547), (0.5125, 0.4866), (0.5752, 0.4242), (0.6270, 0.3725), (0.6658, 0.3340), (0.6915, 0.3083), (0.7190, 0.2809),
        (0.7347, 0.2653)
    ]
}

/// Кожа любого тона лежит около 123 градусов от оси Cb.
private struct SkinLine: Shape {
    func path(in rect: CGRect) -> Path {
        let angle = 123 * CGFloat.pi / 180, radius = rect.height / 2
        return Path { path in
            path.move(to: CGPoint(x: rect.midX, y: rect.midY))
            path.addLine(to: CGPoint(x: rect.midX + cos(angle) * radius, y: rect.midY - sin(angle) * radius))
        }
    }
}
