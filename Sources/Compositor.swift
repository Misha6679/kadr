import AVFoundation
import CoreImage

final class ClipInstruction: NSObject, AVVideoCompositionInstructionProtocol {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = false
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID: CMPersistentTrackID = kCMPersistentTrackID_Invalid

    let trackID: CMPersistentTrackID
    let transform: CGAffineTransform
    let fill: Bool
    let nodes: [ColorNode]

    init(timeRange: CMTimeRange, trackID: CMPersistentTrackID, transform: CGAffineTransform, fill: Bool, nodes: [ColorNode]) {
        self.timeRange = timeRange
        self.trackID = trackID
        self.transform = transform
        self.fill = fill
        self.nodes = nodes
        self.requiredSourceTrackIDs = [NSNumber(value: trackID)]
    }
}

/// Один компоновщик для предпросмотра и экспорта, поэтому картинка в них совпадает.
final class Compositor: NSObject, AVVideoCompositing {
    private let context = CIContext(options: [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    ])
    private let outputSpace = CGColorSpace(name: CGColorSpace.itur_709)!

    var sourcePixelBufferAttributes: [String: any Sendable]? {
        [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
    }
    var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] {
        [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
    }

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        guard let instruction = request.videoCompositionInstruction as? ClipInstruction,
              let output = request.renderContext.newPixelBuffer() else {
            request.finish(with: EditorError.export("нет буфера кадра"))
            return
        }
        let canvas = CGRect(origin: .zero, size: request.renderContext.size)
        var result = CIImage(color: .black).cropped(to: canvas)

        if let source = request.sourceFrame(byTrackID: instruction.trackID) {
            var image = orient(CIImage(cvPixelBuffer: source), with: instruction.transform)
            for node in instruction.nodes { image = grade(image, node) }
            result = place(image, in: canvas, fill: instruction.fill).composited(over: result)
        }

        context.render(result, to: output, bounds: canvas, colorSpace: outputSpace)
        request.finish(withComposedVideoFrame: output)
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

    private func place(_ image: CIImage, in canvas: CGRect, fill: Bool) -> CIImage {
        let sx = canvas.width / image.extent.width
        let sy = canvas.height / image.extent.height
        let scale = fill ? max(sx, sy) : min(sx, sy)
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return scaled
            .transformed(by: CGAffineTransform(translationX: canvas.midX - scaled.extent.midX,
                                               y: canvas.midY - scaled.extent.midY))
            .cropped(to: canvas)
    }

    private func grade(_ input: CIImage, _ node: ColorNode) -> CIImage {
        if node.isNeutral { return input }
        var image = input.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: node.exposure])
        image = image.applyingFilter("CITemperatureAndTint", parameters: [
            "inputNeutral": CIVector(x: 6500 + node.temperature * 3000, y: 0),
            "inputTargetNeutral": CIVector(x: 6500, y: 0)
        ])
        // Контраст и насыщенность — в гамма-пространстве, чтобы средняя точка была на середине серого.
        return image
            .applyingFilter("CILinearToSRGBToneCurve")
            .applyingFilter("CIColorControls", parameters: [
                kCIInputContrastKey: node.contrast,
                kCIInputSaturationKey: node.saturation
            ])
            .applyingFilter("CISRGBToneCurveToLinear")
    }
}
