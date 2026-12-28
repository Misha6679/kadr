import CoreImage
import CoreVideo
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
        if CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA { return buffer }
        let source = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()])
        let small = source.transformed(by: CGAffineTransform(scaleX: 0.25, y: 0.25))
        var created: CVPixelBuffer?
        CVPixelBufferCreate(nil, Int(small.extent.width), Int(small.extent.height), kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary, &created)
        guard let created else { return buffer }
        context.render(small, to: created, bounds: small.extent, colorSpace: nil)
        return created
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
            let image = ScopePicture(kind, Self.readable(buffer)).image(kind)
            DispatchQueue.main.async { publish(image) }
            usleep(50_000)
        }
    }
}

enum ScopeKind: String, CaseIterable, Identifiable {
    case waveform, parade, vectorscope, histogram

    var id: String { rawValue }
    var title: String {
        switch self {
        case .waveform: return "Waveform"
        case .parade: return "Parade"
        case .vectorscope: return "Вектороскоп"
        case .histogram: return "Гистограмма"
        }
    }
}

/// Картинка скопа: яркость точки показывает, сколько пикселей кадра туда попало.
struct ScopePicture {
    static let width = 240
    static let height = 160
    /// Количество пикселей: строка сверху вниз, столбец, канал (красный, зелёный, синий).
    private(set) var counts = [UInt32](repeating: 0, count: 240 * 160 * 3)
    private(set) var samples = 0

    init(_ kind: ScopeKind, _ buffer: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return }
        let columns = CVPixelBufferGetWidth(buffer), rows = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        // Примерно 240 на 200 точек кадра: для скопа достаточно и не мешает воспроизведению.
        let stepX = max(1, columns / Self.width), stepY = max(1, rows / 200)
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
                case .parade:
                    add(place / 3, r, 0)
                    add((place + 1) / 3, g, 1)
                    add((place + 2) / 3, b, 2)
                case .vectorscope:
                    let luma = Self.luma(r, g, b)
                    // Круг вписан по высоте: Cb вправо, Cr вверх.
                    let cb = (b - luma) / 1.8556, cr = (r - luma) / 1.5748
                    let across = 0.5 + cb * Double(Self.height) / Double(Self.width)
                    let color = [r, g, b]
                    for channel in 0..<3 where color[channel] >= max(r, g, b) * 0.5 { add(across, 0.5 + cr, channel) }
                case .histogram:
                    add(r, nil, 0)
                    add(g, nil, 1)
                    add(b, nil, 2)
                }
            }
        }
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

/// Окно скопа. Касание переключает вид.
struct ScopeView: View {
    @AppStorage("scope") private var kind = ScopeKind.waveform
    @State private var image: CGImage?

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black
            if kind == .vectorscope {
                // Круг не должен превращаться в овал.
                picture.aspectRatio(CGFloat(ScopePicture.width) / CGFloat(ScopePicture.height), contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                picture
            }
            Menu {
                Picker("Скоп", selection: $kind) { ForEach(ScopeKind.allCases) { Text($0.title).tag($0) } }
            } label: {
                Text(kind.title).font(.caption2).padding(4).background(.black.opacity(0.6), in: Capsule())
            }
            .padding(3)
        }
        .overlay(Rectangle().stroke(.white.opacity(0.25), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("scope")
        .onChange(of: kind, initial: true) { _, kind in ScopeFeed.shared.start(kind) { image = $0 } }
        .onDisappear { ScopeFeed.shared.stop() }
    }

    private var picture: some View {
        ZStack {
            if let image { Image(decorative: image, scale: 1).resizable() }
            grid
        }
    }

    /// Линии 0, 25, 50, 75 и 100% сигнала. У вектороскопа — круг, центр и линия оттенка кожи.
    private var grid: some View {
        GeometryReader { geometry in
            let size = geometry.size
            Path { path in
                switch kind {
                case .waveform, .parade:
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
                case .vectorscope:
                    let center = CGPoint(x: size.width / 2, y: size.height / 2), radius = size.height / 2
                    path.addEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
                    path.move(to: CGPoint(x: center.x - radius, y: center.y))
                    path.addLine(to: CGPoint(x: center.x + radius, y: center.y))
                    path.move(to: CGPoint(x: center.x, y: center.y - radius))
                    path.addLine(to: CGPoint(x: center.x, y: center.y + radius))
                    // Кожа любого тона лежит около 123 градусов от оси Cb.
                    let angle = 123 * CGFloat.pi / 180
                    path.move(to: center)
                    path.addLine(to: CGPoint(x: center.x + cos(angle) * radius, y: center.y - sin(angle) * radius))
                }
            }
            .stroke(.white.opacity(0.28), lineWidth: 0.7)
        }
        .allowsHitTesting(false)
    }
}
