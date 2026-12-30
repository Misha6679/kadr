import CoreImage
import Foundation

/// Таблица цвета, выбранная для ноды. Файл лежит в медиатеке проекта уже разобранным.
struct Lut: Codable, Equatable {
    var fileName: String
    var title: String

    private static let cache = NSCache<NSString, Table>()

    /// Размер, границы входа и значения RGBA. Красный меняется быстрее всех, как в .cube и в Core Image.
    final class Table {
        let size: Int
        let low: SIMD3<Float>
        let high: SIMD3<Float>
        let values: Data

        init(size: Int, low: SIMD3<Float>, high: SIMD3<Float>, values: Data) {
            self.size = size
            self.low = low
            self.high = high
            self.values = values
        }
    }

    // MARK: - Импорт

    /// Работает в фоне: файл из облака сначала скачивается, и экран не должен этого ждать.
    static func imported(from source: URL) async throws -> Lut {
        let secured = source.startAccessingSecurityScopedResource()
        defer { if secured { source.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: source)
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw EditorError.lut("не текстовый файл")
        }
        let table = try parse(text)
        let name = "\(UUID().uuidString).lut"
        try store(table).write(to: ProjectStore.mediaDirectory.appendingPathComponent(name), options: .atomic)
        return Lut(fileName: name, title: source.deletingPathExtension().lastPathComponent)
    }

    /// Разбирает .cube: трёхмерную таблицу целиком, одномерную — превращая в трёхмерную.
    static func parse(_ text: String) throws -> Table {
        var size = 0, isCube = true
        var low = SIMD3<Float>(repeating: 0), high = SIMD3<Float>(repeating: 1)
        var rows: [SIMD3<Float>] = []
        // По байтам, а не по символам: в обычной таблице 65x65x65 больше 270 тысяч строк.
        for bytes in text.utf8.split(whereSeparator: { $0 == 10 || $0 == 13 }) {
            let line = Substring(bytes)
            let parts = bytes.split(whereSeparator: { $0 == 32 || $0 == 9 }).map { Substring($0) }
            guard let first = parts.first, !first.hasPrefix("#") else { continue }
            let numbers = parts.compactMap { Float($0) }
            if numbers.count == parts.count {
                guard numbers.count == 3 else { throw EditorError.lut("строка «\(line)»") }
                rows.append(SIMD3(numbers[0], numbers[1], numbers[2]))
                continue
            }
            switch first {
            case "LUT_3D_SIZE", "LUT_1D_SIZE":
                guard size == 0, let value = numbers.first else { throw EditorError.lut("две таблицы в одном файле") }
                size = Int(value)
                isCube = first == "LUT_3D_SIZE"
            case "DOMAIN_MIN" where numbers.count == 3: low = SIMD3(numbers[0], numbers[1], numbers[2])
            case "DOMAIN_MAX" where numbers.count == 3: high = SIMD3(numbers[0], numbers[1], numbers[2])
            case "LUT_3D_INPUT_RANGE" where numbers.count == 2, "LUT_1D_INPUT_RANGE" where numbers.count == 2:
                low = SIMD3(repeating: numbers[0])
                high = SIMD3(repeating: numbers[1])
            default: continue   // TITLE и прочие подписи
            }
        }
        guard size > 1, low.x < high.x, low.y < high.y, low.z < high.z,
              rows.count == (isCube ? size * size * size : size), !isCube || size <= 128 else {
            throw EditorError.lut("размер \(size), строк \(rows.count)")
        }
        if !isCube {
            let line = rows
            func value(_ t: Float, _ channel: Int) -> Float {
                let place = t * Float(line.count - 1)
                let index = min(Int(place), line.count - 2)
                return line[index][channel] + (line[index + 1][channel] - line[index][channel]) * (place - Float(index))
            }
            size = 64
            let steps = (0..<size).map { Float($0) / Float(size - 1) }
            rows = []
            rows.reserveCapacity(size * size * size)
            for blue in steps { for green in steps { for red in steps {
                rows.append(SIMD3(value(red, 0), value(green, 1), value(blue, 2)))
            } } }
        }
        var values: [Float] = []
        values.reserveCapacity(rows.count * 4)
        for row in rows { values.append(contentsOf: [row.x, row.y, row.z, 1]) }
        return Table(size: size, low: low, high: high, values: values.withUnsafeBufferPointer { Data(buffer: $0) })
    }

    // MARK: - Хранение

    /// Восемь чисел заголовка (размер, границы, запас) и таблица.
    private static func store(_ table: Table) -> Data {
        let header: [Float] = [Float(table.size), table.low.x, table.low.y, table.low.z, table.high.x, table.high.y, table.high.z, 0]
        return header.withUnsafeBufferPointer { Data(buffer: $0) } + table.values
    }

    private var table: Table? {
        if let ready = Self.cache.object(forKey: fileName as NSString) { return ready }
        guard let data = try? Data(contentsOf: ProjectStore.mediaDirectory.appendingPathComponent(fileName)), data.count > 32 else {
            return nil
        }
        let header = data.prefix(32).withUnsafeBytes { raw in (0..<8).map { raw.loadUnaligned(fromByteOffset: $0 * 4, as: Float.self) } }
        let table = Table(size: Int(header[0]), low: SIMD3(header[1], header[2], header[3]),
                          high: SIMD3(header[4], header[5], header[6]), values: Data(data.dropFirst(32)))
        guard table.values.count == table.size * table.size * table.size * 16 else { return nil }
        Self.cache.setObject(table, forKey: fileName as NSString)
        return table
    }

    // MARK: - Применение

    func apply(to image: CIImage) -> CIImage {
        guard let table else { return image }
        return Self.apply(table, to: image)
    }

    static func apply(_ table: Table, to image: CIImage) -> CIImage {
        var input = image
        if table.low != SIMD3(repeating: 0) || table.high != SIMD3(repeating: 1) {
            let range: SIMD3<Float> = table.high - table.low
            let scale = SIMD3<Float>(1 / range.x, 1 / range.y, 1 / range.z)
            let shift = SIMD3<Float>(-table.low.x * scale.x, -table.low.y * scale.y, -table.low.z * scale.z)
            input = image.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: CGFloat(scale.x), y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: CGFloat(scale.y), z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: CGFloat(scale.z), w: 0),
                "inputBiasVector": CIVector(x: CGFloat(shift.x), y: CGFloat(shift.y), z: CGFloat(shift.z), w: 0)
            ])
        }
        return input.applyingFilter("CIColorCube", parameters: [
            "inputCubeDimension": table.size, "inputCubeData": table.values
        ])
    }
}
