import AVFoundation
import CoreImage

/// Клип, подготовленный для отрисовки.
struct ClipLayer {
    let trackID: CMPersistentTrackID
    let transform: CGAffineTransform
    let encoding: Encoding
    let clip: Clip
    let start: Int64
}

/// Наложение поверх основного видео. Клипы одного ряда лежат на одной дорожке.
struct OverlayLayer {
    let layer: ClipLayer
    let lane: Int
    let end: Int64
    let fadeIn: Int64
    let fadeOut: Int64

    func visibility(at time: Int64) -> Double {
        let appear = fadeIn > 0 ? Double(time - layer.start) / Double(fadeIn) : 1
        let leave = fadeOut > 0 ? Double(end - time) / Double(fadeOut) : 1
        return clamp(min(appear, leave), 0, 1)
    }
}

struct TextLayer {
    let item: TextItem
    let image: CIImage
}

/// Участок таймлайна: один клип или переход между двумя, поверх — наложения и надписи.
final class RenderInstruction: NSObject, AVVideoCompositionInstructionProtocol {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = true
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID: CMPersistentTrackID = kCMPersistentTrackID_Invalid

    let start: Int64
    let end: Int64
    let layer: ClipLayer
    let next: ClipLayer?
    let overlays: [OverlayLayer]
    let texts: [TextLayer]
    let format: Output

    init(start: Int64, end: Int64, layer: ClipLayer, next: ClipLayer?, overlays: [OverlayLayer], texts: [TextLayer], format: Output) {
        self.start = start
        self.end = end
        self.layer = layer
        self.next = next
        self.format = format
        self.texts = texts.filter { $0.item.start < end && $0.item.end > start }
        timeRange = CMTimeRange(start: cmTime(start), end: cmTime(end))
        let visible = overlays.filter { $0.layer.start < end && $0.end > start }
        self.overlays = visible
        var tracks: Set<CMPersistentTrackID> = [layer.trackID]
        if let next { tracks.insert(next.trackID) }
        for overlay in visible { tracks.insert(overlay.layer.trackID) }
        requiredSourceTrackIDs = tracks.map { NSNumber(value: $0) }
    }
}

/// Один компоновщик для предпросмотра и экспорта, поэтому картинка в них совпадает.
class Compositor: NSObject, AVVideoCompositing {
    /// Общие на всё приложение: предпросмотр во время жеста меняет компоновку много раз в секунду.
    private static let context = CIContext(options: [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
        .workingFormat: CIFormat.RGBAh
    ])
    /// Пространство, в котором система сама читает видео с тегами Rec.709.
    /// CGColorSpace.itur_709 использует другую гамму, и картинка становилась светлее исходной.
    private static let outputSpace: CGColorSpace = {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, nil, &buffer)
        guard let buffer else { return CGColorSpace(name: CGColorSpace.itur_709)! }
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        return CIImage(cvPixelBuffer: buffer).colorSpace ?? CGColorSpace(name: CGColorSpace.itur_709)!
    }()

    /// 10 бит без перевода цвета: Log и HDR доходят до графа такими, как записаны в файле.
    var sourcePixelBufferAttributes: [String: any Sendable]? {
        [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)]
    }
    var supportsWideColorSourceFrames: Bool { true }
    var supportsHDRSourceFrames: Bool { true }
    var canConformColorOfSourceFrames: Bool { true }
    var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] {
        [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
    }

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        guard let instruction = request.videoCompositionInstruction as? RenderInstruction,
              let output = request.renderContext.newPixelBuffer() else {
            request.finish(with: EditorError.export("нет буфера кадра"))
            return
        }
        let canvas = CGRect(origin: .zero, size: request.renderContext.size)
        let time = ticks(request.compositionTime.seconds)

        var image = render(instruction.layer, at: time, request, canvas)
        if let next = instruction.next {
            let progress = Double(time - instruction.start) / Double(max(1, instruction.end - instruction.start))
            let incoming = render(next, at: time, request, canvas)
            let moment = clamp(progress, 0, 1)
            if let plugin = next.clip.transition?.plugin,
               let drawn = shade(plugin, [image, incoming], frame: canvas, progress: moment, time: 0, instruction.format) {
                image = drawn
            } else {
                image = transition(next.clip.transition?.kind ?? .dissolve, from: image, to: incoming, moment, canvas)
            }
        }
        for overlay in instruction.overlays where time >= overlay.layer.start && time < overlay.end {
            guard let frame = picture(overlay.layer, at: time, request) else { continue }
            let placed = arrange(frame, overlay.layer, at: time, canvas, crop: true)
            image = fade(placed, overlay.visibility(at: time)).composited(over: image)
        }
        for text in instruction.texts where time >= text.item.start && time < text.item.end {
            image = draw(text, at: time, canvas).composited(over: image)
        }

        image = image.cropped(to: canvas)
        if instruction.format == .hlg {
            // Кодируем в HLG сами. Перевод туда и обратно через одно пространство оставляет числа как есть.
            let signal = Grader.convert(image, CST(input: .working, output: .hlg, toneMap: false, fitGamut: false))
            image = signal.matchedToWorkingSpace(from: Self.outputSpace) ?? signal
            CVBufferSetAttachment(output, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
        }
        Self.context.render(image, to: output, bounds: canvas, colorSpace: Self.outputSpace)
        ScopeFeed.shared.submit(output)
        request.finish(withComposedVideoFrame: output)
    }

    // MARK: - Клип

    private func render(_ layer: ClipLayer, at time: Int64, _ request: AVAsynchronousVideoCompositionRequest,
                        _ canvas: CGRect) -> CIImage {
        let black = CIImage(color: .black).cropped(to: canvas)
        guard let image = picture(layer, at: time, request) else { return black }
        var background = black
        if layer.clip.blurredBackground {
            let cover = place(image, in: canvas, fill: true)
            background = blur(cover, sigma: canvas.width * 0.04)
                .applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: -0.8])
                .composited(over: black)
        }
        return arrange(image, layer, at: time, canvas).composited(over: background).cropped(to: canvas)
    }

    /// Кадр исходника с цветом и эффектами. nil, если кадра в этот момент нет.
    private func picture(_ layer: ClipLayer, at time: Int64, _ request: AVAsynchronousVideoCompositionRequest) -> CIImage? {
        guard let buffer = request.sourceFrame(byTrackID: layer.trackID) else { return nil }
        let effects = layer.clip.effects
        var nodes = layer.clip.nodes
        if effects.look != .none { nodes.append(ColorNode().mixed(with: effects.look.node, effects.lookAmount)) }
        // Граф работает с сигналом файла, поэтому Core Image не должен переводить цвет сам. Дальше — линейный свет.
        let signal = orient(CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()]), with: layer.transform)
        let graded = Grader.apply(nodes, to: signal, encoding: layer.encoding,
                                  time: layer.clip.sourceTime(at: time - layer.start))
        let format = instruction(request).format
        let plain = apply(effects, to: linear(graded.image, graded.encoding, format), time: time)
        return decorate(plain, layer, at: time, request.renderContext.size, format)
    }

    /// Установленные эффекты клипа по порядку.
    private func decorate(_ input: CIImage, _ layer: ClipLayer, at time: Int64, _ canvas: CGSize, _ format: Output) -> CIImage {
        let plugins = layer.clip.plugins.filter { $0.amount > 0 }
        if plugins.isEmpty { return input }
        // Большой исходник сначала уменьшаем до размера показа: эффект считается быстрее, а разницы не видно.
        var image = input
        let shown = max(canvas.width / image.extent.width, canvas.height / image.extent.height)
        let scale = min(1, shown * max(1, CGFloat(layer.clip.placement(at: layer.clip.sourceTime(at: time - layer.start)).scale)))
        if scale < 0.99 { image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) }
        let frame = CGRect(x: 0, y: 0, width: image.extent.width.rounded(.down), height: image.extent.height.rounded(.down))
        image = image.cropped(to: frame)
        for plugin in plugins {
            image = shade(plugin, [image], frame: frame, progress: 0, time: seconds(time - layer.start), format) ?? image
        }
        return image
    }

    /// Плагины рассчитаны на обычные числа 0...1, поэтому вокруг них — перевод из линейного света и обратно.
    private func shade(_ plugin: PluginUse, _ images: [CIImage], frame: CGRect, progress: Double, time: Double,
                       _ format: Output) -> CIImage? {
        let signal: Encoding = format == .hlg ? .hlg : .video
        let coded = images.map { Grader.convert($0, CST(input: .working, output: signal, toneMap: false, fitGamut: false)) }
        guard let drawn = ShaderEngine.shared.draw(plugin, coded, frame: frame, progress: progress, time: time) else { return nil }
        return Grader.convert(drawn, CST(input: signal, output: .working, toneMap: false, fitGamut: false))
    }

    private func instruction(_ request: AVAsynchronousVideoCompositionRequest) -> RenderInstruction {
        request.videoCompositionInstruction as! RenderInstruction   // проверено в startRequest
    }

    /// Сигнал после графа -> линейный свет для эффектов и сложения слоёв.
    private func linear(_ image: CIImage, _ encoding: Encoding, _ format: Output) -> CIImage {
        // В SDR числа графа попадают в файл без изменений, поэтому переводим их через пространство самого файла.
        if format == .sdr { return image.matchedToWorkingSpace(from: Self.outputSpace) ?? image }
        // Log без CST остаётся блёклым и в HDR, а не превращается в свет сам собой.
        let known = encoding.curve == .hlg || encoding.curve == .pq || encoding.curve == .linear
        return Grader.convert(image, CST(input: known ? encoding : .video, output: .working, toneMap: false, fitGamut: false))
    }

    /// Размер, место, поворот и видимость клипа в кадре. Вокруг картинки остаётся прозрачность.
    /// crop: наложение в режиме «заполнить» принимает форму кадра, а не вылезает за неё.
    private func arrange(_ image: CIImage, _ layer: ClipLayer, at time: Int64, _ canvas: CGRect,
                         crop: Bool = false) -> CIImage {
        let clip = layer.clip
        let placement = clip.placement(at: clip.sourceTime(at: time - layer.start))
        var placed = place(image, in: canvas, fill: clip.fill && !clip.blurredBackground)
        if crop { placed = placed.cropped(to: canvas) }
        if placement == Placement() { return placed }
        let scale = CGFloat(placement.scale)
        let angle = CGFloat(-placement.rotation * Double.pi / 180)
        let centerX = canvas.midX + CGFloat(placement.x) * canvas.width
        let centerY = canvas.midY - CGFloat(placement.y) * canvas.height
        let move = CGAffineTransform(translationX: -canvas.midX, y: -canvas.midY)
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(rotationAngle: angle))
            .concatenating(CGAffineTransform(translationX: centerX, y: centerY))
        return fade(placed.transformed(by: move), placement.opacity)
    }

    /// preferredTransform задан в координатах с началом сверху слева, Core Image — снизу слева.
    private func orient(_ image: CIImage, with transform: CGAffineTransform) -> CIImage {
        let flip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: image.extent.height)
        let turned = image
            .transformed(by: flip)
            .transformed(by: transform)
            .transformed(by: CGAffineTransform(scaleX: 1, y: -1))
        return turned.transformed(by: CGAffineTransform(translationX: -turned.extent.minX, y: -turned.extent.minY))
    }

    /// Вписать или заполнить. Края за кадром не обрезаются: они нужны при сдвиге и повороте.
    private func place(_ image: CIImage, in canvas: CGRect, fill: Bool) -> CIImage {
        let sx = canvas.width / image.extent.width
        let sy = canvas.height / image.extent.height
        let scale = fill ? max(sx, sy) : min(sx, sy)
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return scaled.transformed(by: CGAffineTransform(translationX: canvas.midX - scaled.extent.midX,
                                                        y: canvas.midY - scaled.extent.midY))
    }

    // MARK: - Эффекты

    private func apply(_ effects: Effects, to input: CIImage, time: Int64) -> CIImage {
        if effects == Effects() { return input }
        let extent = input.extent
        var image = input
        if effects.blur > 0 { image = blur(image, sigma: effects.blur * extent.width * 0.03) }
        if effects.sharpen > 0 {
            image = image.applyingFilter("CISharpenLuminance", parameters: [kCIInputSharpnessKey: effects.sharpen * 2])
        }
        if effects.vignette > 0 {
            image = image.applyingFilter("CIVignette", parameters: [
                kCIInputIntensityKey: effects.vignette * 2, kCIInputRadiusKey: 2
            ])
        }
        if effects.grain > 0, let noise = CIFilter(name: "CIRandomGenerator")?.outputImage {
            // Сдвиг шума по времени, чтобы зерно «жило».
            let step = CGFloat((time / 20) % 97)
            let gray = CIVector(x: 0, y: 1, z: 0, w: 0)
            let grain = noise
                .transformed(by: CGAffineTransform(translationX: -step * 41, y: -step * 67))
                .cropped(to: extent)
                .applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": gray, "inputGVector": gray, "inputBVector": gray,
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: effects.grain * 0.4)
                ])
            image = grain.applyingFilter("CISoftLightBlendMode", parameters: [kCIInputBackgroundImageKey: image])
        }
        return image.cropped(to: extent)
    }

    private func blur(_ image: CIImage, sigma: Double) -> CIImage {
        image.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: image.extent)
    }

    private func fade(_ image: CIImage, _ opacity: Double) -> CIImage {
        if opacity >= 1 { return image }
        return image.applyingFilter("CIColorMatrix", parameters: [
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: max(0, opacity))
        ])
    }

    // MARK: - Переходы

    private func transition(_ kind: TransitionKind, from: CIImage, to: CIImage, _ progress: Double,
                            _ canvas: CGRect) -> CIImage {
        let black = CIImage(color: .black).cropped(to: canvas)
        let eased = smooth(progress)
        switch kind {
        case .dissolve:
            return fade(to, progress).composited(over: from)
        case .black:
            return progress < 0.5
                ? fade(from, 1 - progress * 2).composited(over: black)
                : fade(to, progress * 2 - 1).composited(over: black)
        case .slide:
            return to.transformed(by: CGAffineTransform(translationX: (1 - eased) * canvas.width, y: 0))
                .composited(over: from.transformed(by: CGAffineTransform(translationX: -eased * canvas.width, y: 0)))
                .composited(over: black)
        case .wipe:
            let part = CGRect(x: 0, y: 0, width: eased * canvas.width, height: canvas.height)
            return to.cropped(to: part).composited(over: from)
        case .zoom:
            let scale = 1 + eased * 0.6
            let zoomed = from.transformed(by: CGAffineTransform(translationX: -canvas.midX, y: -canvas.midY)
                .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                .concatenating(CGAffineTransform(translationX: canvas.midX, y: canvas.midY)))
            return fade(zoomed, 1 - eased).composited(over: to)
        }
    }

    // MARK: - Текст

    private func draw(_ layer: TextLayer, at time: Int64, _ canvas: CGRect) -> CIImage {
        let item = layer.item
        // Появление и исчезновение по 0,25 с, у коротких надписей быстрее.
        let ramp = Double(max(1, min(ticksPerSecond / 4, item.duration / 3)))
        let appear = smooth(Double(time - item.start) / ramp)
        let leave = smooth(Double(item.end - time) / ramp)
        let visible = min(appear, leave)

        var scale = 1.0, lift = 0.0, opacity = 1.0
        switch item.animation {
        case .none: break
        case .fade: opacity = visible
        case .pop: scale = 0.6 + 0.4 * appear; opacity = visible
        case .rise: lift = (1 - appear) * Double(canvas.height) * 0.04; opacity = visible
        }
        let size = layer.image.extent.size
        let centerX = (CGFloat(item.x) * canvas.width).rounded()
        let centerY = (CGFloat(1 - item.y) * canvas.height - CGFloat(lift)).rounded()
        let move = CGAffineTransform(translationX: -size.width / 2, y: -size.height / 2)
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(translationX: centerX, y: centerY))
        return fade(layer.image.transformed(by: move), opacity)
    }
}

/// Тот же компоновщик с 10-битным выходом для HDR.
final class HDRCompositor: Compositor {
    override var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] {
        [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)]
    }
}
