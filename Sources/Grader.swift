import CoreImage

/// Считает граф нод на GPU. Картинка на входе и выходе — сигнал, а не линейный свет.
enum Grader {
    private static let library: Data = {
        // Файл собирает Xcode из Color.ci.metal. Без него приложение собрано неправильно.
        guard let url = Bundle.main.url(forResource: "default", withExtension: "metallib"),
              let data = try? Data(contentsOf: url) else { fatalError("Нет библиотеки цветовых ядер") }
        return data
    }()
    private static let cst = kernel("cst")
    private static let balance = kernel("balance")
    private static let primary = kernel("primary")
    private static let contribute = kernel("contribute")
    private static let contributeMasked = kernel("contributeMasked")
    private static let qualify = kernel("qualify")
    private static let window = kernel("window")
    private static let both = kernel("both")
    private static let invert = kernel("invert")

    private static func kernel(_ name: String) -> CIColorKernel {
        do {
            return try CIColorKernel(functionName: name, fromMetalLibraryData: library)
        } catch {
            fatalError("Ядро \(name): \(error)")
        }
    }

    /// time — время исходного файла, нужно маскам со слежением.
    /// Возвращает картинку и то, что теперь означают её числа.
    static func apply(_ nodes: [ColorNode], to source: CIImage, encoding start: Encoding,
                      time: Int64 = 0) -> (image: CIImage, encoding: Encoding) {
        var image = source
        var encoding = start
        for group in nodes.groups {
            let input = image
            let inputEncoding = encoding
            for index in group where nodes[index].enabled {
                let node = nodes[index]
                let first = index == group.lowerBound
                // Нейтральный слой пропускать нельзя: он закрывает собой то, что под ним.
                if node.isNeutral && (first || node.join == .parallel) { continue }
                let mask = node.cst == nil ? self.mask(node.mask, input, time) : nil
                if node.showsMask, let mask { return (mask, .video) }
                let output = render(node, input, inputEncoding)
                if let cst = node.cst, first {
                    image = output
                    encoding = cst.output
                } else {
                    let reference = !first && node.join == .layer ? image : input
                    image = add(output, over: image, reference: reference, mask: mask, strength: node.strength)
                }
            }
        }
        return (image, encoding)
    }

    private static func add(_ node: CIImage, over sum: CIImage, reference: CIImage, mask: CIImage?, strength: Double) -> CIImage {
        if let mask {
            return contributeMasked.apply(extent: sum.extent, arguments: [sum, node, reference, mask, strength]) ?? sum
        }
        return contribute.apply(extent: sum.extent, arguments: [sum, node, reference, strength]) ?? sum
    }

    /// Маска ноды по её входу. nil — нода действует на весь кадр.
    private static func mask(_ mask: Mask, _ input: CIImage, _ time: Int64) -> CIImage? {
        if mask.isEmpty { return nil }
        let extent = input.extent
        var result: CIImage?
        if let q = mask.qualifier {
            result = qualify.apply(extent: extent, arguments: [
                input, CIVector(x: q.hue, y: q.hueWidth / 2), CIVector(x: q.saturationLow, y: q.saturationHigh),
                CIVector(x: q.lumaLow, y: q.lumaHigh), q.softness
            ])
            if q.blur > 0 {
                result = result?.clampedToExtent().applyingGaussianBlur(sigma: q.blur * extent.width * 0.01).cropped(to: extent)
            }
        }
        if let shape = mask.window?.at(time) {
            let angle = -shape.rotation * Double.pi / 180
            let kinds: [Window.Shape: Double] = [.ellipse: 0, .rectangle: 1, .gradient: 2]
            let width = Double(extent.width), height = Double(extent.height)
            let center = CIVector(x: Double(extent.minX) + shape.x * width, y: Double(extent.minY) + (1 - shape.y) * height)
            let radius = CIVector(x: max(0.001, shape.width / 2) * width, y: max(0.001, shape.height / 2) * height)
            let axis = CIVector(x: cos(angle), y: sin(angle))
            let drawn = window.apply(extent: extent, arguments: [center, radius, axis, shape.softness, kinds[shape.shape] ?? 0])
            if let colors = result, let drawn {
                result = both.apply(extent: extent, arguments: [colors, drawn])
            } else {
                result = drawn
            }
        }
        if mask.inverted, let ready = result { result = invert.apply(extent: extent, arguments: [ready]) }
        return result
    }

    private static func render(_ node: ColorNode, _ input: CIImage, _ encoding: Encoding) -> CIImage {
        if let cst = node.cst { return convert(input, cst) }
        var image = input
        if node.exposure != 0 || node.temperature != 0 || node.tint != 0 {
            image = balance.apply(extent: image.extent, arguments: [
                image, encoding.curve.kernelID, vector(gain(node))
            ]) ?? image
        }
        if node.wheels != Wheels() || node.contrast != 1 || node.saturation != 1 {
            let wheels = node.wheels
            let exponent = wheels.gamma.channels(tint: -0.6, level: -1.5)
            let gain = wheels.gain.channels(tint: 0.6, level: 1.5)
            image = primary.apply(extent: image.extent, arguments: [
                image,
                vector(wheels.lift.channels(tint: 0.2, level: 0.5)),
                vector(SIMD3(exp2(exponent.x), exp2(exponent.y), exp2(exponent.z))),
                vector(SIMD3(exp2(gain.x), exp2(gain.y), exp2(gain.z))),
                vector(wheels.offset.channels(tint: 0.2, level: 0.5)),
                node.contrast, encoding.curve.middleGray, node.saturation
            ]) ?? image
        }
        if node.curves != Curves() { image = node.curves.apply(to: image) }
        if let lut = node.lut { image = lut.apply(to: image) }
        return image
    }

    static func convert(_ input: CIImage, _ cst: CST) -> CIImage {
        if cst.isIdentity { return input }
        let matrix = cst.matrix
        return self.cst.apply(extent: input.extent, arguments: [
            input, cst.input.curve.kernelID, cst.output.curve.kernelID,
            vector(matrix.columns.0), vector(matrix.columns.1), vector(matrix.columns.2),
            cst.headroom, cst.output.curve.peak,
            cst.fitGamut && cst.input.gamut != cst.output.gamut ? 1.0 : 0.0
        ]) ?? input
    }

    /// Экспозиция в стопах и баланс белого, который не меняет яркость серого.
    private static func gain(_ node: ColorNode) -> SIMD3<Double> {
        let red: Double = exp2(0.35 * node.temperature + 0.12 * node.tint)
        let green: Double = exp2(-0.24 * node.tint)
        let blue: Double = exp2(-0.35 * node.temperature + 0.12 * node.tint)
        let balance = SIMD3<Double>(red, green, blue)
        let brightness: Double = 0.2126 * red + 0.7152 * green + 0.0722 * blue
        return balance * (exp2(node.exposure) / brightness)
    }

    private static func vector(_ v: SIMD3<Double>) -> CIVector { CIVector(x: v.x, y: v.y, z: v.z) }
}
