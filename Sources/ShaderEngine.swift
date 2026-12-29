import CoreImage
import Metal

/// Хранит собранные плагины и рисует ими. Вызывается из потоков отрисовки, поэтому всё под замком.
final class ShaderEngine: @unchecked Sendable {
    static let shared = ShaderEngine()

    final class Program: @unchecked Sendable {
        let plugin: ShaderPlugin
        let pipeline: MTLComputePipelineState
        init(plugin: ShaderPlugin, pipeline: MTLComputePipelineState) {
            self.plugin = plugin
            self.pipeline = pipeline
        }
    }

    static var directory: URL { ProjectStore.folder("Plugins") }
    static func url(_ id: String) -> URL { directory.appendingPathComponent("\(id).shader") }

    let device = MTLCreateSystemDefaultDevice()
    private let lock = NSLock()
    private var ready: [String: Program] = [:]
    private var broken: Set<String> = []

    /// Собирает плагин из текста. Ошибка — если формат не подходит или Metal его не принял.
    func compile(_ source: String) throws -> Program {
        let plugin = try ShaderPlugin(source: source)
        guard let device else { throw EditorError.plugin("на этом устройстве нет Metal") }
        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: plugin.metal, options: nil)
        } catch {
            let reason = error.localizedDescription.components(separatedBy: "\n").first { $0.contains("error:") }
            throw EditorError.plugin("в нём есть команды, которых нет на iPhone. \(reason?.components(separatedBy: "error: ").last ?? "")")
        }
        guard let function = library.makeFunction(name: "kadrPlugin") else { throw EditorError.plugin("нет точки входа") }
        return Program(plugin: plugin, pipeline: try device.makeComputePipelineState(function: function))
    }

    /// Установленный плагин. nil, если его удалили или он не собирается.
    func program(_ id: String) -> Program? {
        lock.lock()
        defer { lock.unlock() }
        if let program = ready[id] { return program }
        if broken.contains(id) { return nil }
        guard let source = try? String(contentsOf: Self.url(id), encoding: .utf8), let program = try? compile(source) else {
            broken.insert(id)
            return nil
        }
        ready[id] = program
        return program
    }

    func keep(_ program: Program, as id: String) {
        lock.withLock {
            ready[id] = program
            broken.remove(id)
        }
    }

    func forget(_ id: String) {
        lock.withLock {
            ready[id] = nil
            broken.remove(id)
        }
    }

    /// Рисует плагином. Картинки — сигнал 0...1, а не линейный свет. nil, если плагина нет: тогда всё остаётся как без него.
    func draw(_ use: PluginUse, _ images: [CIImage], frame: CGRect, progress: Double, time: Double) -> CIImage? {
        guard let program = program(use.plugin), images.count == (program.plugin.kind == .transition ? 2 : 1) else { return nil }
        let values = program.plugin.parameters.flatMap { item -> [Double] in
            let changed = use.values[item.name] ?? []
            return changed.count == item.size ? changed : item.initial
        }
        return try? ShaderKernel.apply(withExtent: frame, inputs: images, arguments: [
            "plugin": use.plugin,
            "frame": CIVector(cgRect: frame),
            "values": values.isEmpty ? [0.0] : values,
            "state": [progress, time, use.amount]
        ])
    }
}

/// Запуск программы плагина внутри Core Image.
final class ShaderKernel: CIImageProcessorKernel {
    private struct Info {
        var one = SIMD4<Float>()
        var two = SIMD4<Float>()
        var size = SIMD2<Float>()
        var corner = SIMD2<Float>()
        var progress: Float = 0
        var time: Float = 0
        var amount: Float = 1
        var unused: Float = 0
    }

    override class var outputFormat: CIFormat { .RGBAh }
    override class func formatForInput(at input: Int32) -> CIFormat { .RGBAh }

    /// Плагин может брать любые точки кадра, поэтому каждому куску нужен весь кадр.
    override class func roi(forInput input: Int32, arguments: [String: Any]?, outputRect: CGRect) -> CGRect {
        (arguments?["frame"] as? CIVector)?.cgRectValue ?? outputRect
    }

    override class func process(with inputs: [any CIImageProcessorInput]?, arguments: [String: Any]?, output: any CIImageProcessorOutput) throws {
        guard let inputs, let first = inputs.first, let one = first.metalTexture, let target = output.metalTexture,
              let buffer = output.metalCommandBuffer, let id = arguments?["plugin"] as? String,
              let frame = (arguments?["frame"] as? CIVector)?.cgRectValue, let state = arguments?["state"] as? [Double],
              let values = arguments?["values"] as? [Double], let program = ShaderEngine.shared.program(id),
              let encoder = buffer.makeComputeCommandEncoder() else { throw EditorError.plugin("нет буфера кадра") }
        let second = inputs.count > 1 ? inputs[1] : first
        func place(_ region: CGRect) -> SIMD4<Float> {
            SIMD4(Float(region.minX - frame.minX), Float(region.minY - frame.minY), Float(region.width), Float(region.height))
        }
        var info = Info()
        info.one = place(first.region)
        info.two = place(second.region)
        info.size = SIMD2(Float(frame.width), Float(frame.height))
        info.corner = SIMD2(Float(output.region.minX - frame.minX), Float(output.region.maxY - frame.minY))
        info.progress = Float(state[0])
        info.time = Float(state[1])
        info.amount = Float(state[2])
        let numbers = values.map(Float.init)

        encoder.setComputePipelineState(program.pipeline)
        encoder.setTexture(one, index: 0)
        encoder.setTexture(second.metalTexture ?? one, index: 1)
        encoder.setTexture(target, index: 2)
        encoder.setBytes(&info, length: MemoryLayout<Info>.stride, index: 0)
        encoder.setBytes(numbers, length: MemoryLayout<Float>.stride * numbers.count, index: 1)
        let width = program.pipeline.threadExecutionWidth
        let height = max(1, program.pipeline.maxTotalThreadsPerThreadgroup / width)
        let groups = MTLSize(width: (target.width + width - 1) / width, height: (target.height + height - 1) / height, depth: 1)
        encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: MTLSize(width: width, height: height, depth: 1))
        encoder.endEncoding()
    }
}
