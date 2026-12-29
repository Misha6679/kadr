import Foundation

/// Плагин из текста шейдера. Понимает два открытых формата: GL Transitions (переходы) и ISF (эффекты и переходы).
/// Файл не зависит от остального приложения: им же на компьютере проверяется каталог (ci/catalog).
struct ShaderPlugin {
    enum Kind: String, Codable { case transition, effect }

    /// Настройка плагина. Значения — числа по порядку компонентов.
    struct Parameter: Equatable {
        enum Look: Equatable { case slider, toggle, color, choice([String]), plain }
        var name: String
        var title: String
        var type: String          // тип GLSL
        var look: Look
        var range: ClosedRange<Double>
        var initial: [Double]
        var values: [Double] = [] // для choice: число каждого варианта

        var size: Int { initial.count }
    }

    enum Failure: LocalizedError, Equatable {
        case unknown, extraImage, multipass, vertex, generator, sound, header
        var errorDescription: String? {
            switch self {
            case .unknown: return "Это не переход GL Transitions и не эффект ISF."
            case .extraImage: return "Плагину нужна дополнительная картинка, такие пока не поддерживаются."
            case .multipass: return "Плагин рисует в несколько проходов, такие пока не поддерживаются."
            case .vertex: return "Плагин состоит из двух файлов, такие пока не поддерживаются."
            case .generator: return "Плагин создаёт картинку сам, а не меняет видео."
            case .sound: return "Плагин управляется звуком, такие пока не поддерживаются."
            case .header: return "В плагине повреждено описание."
            }
        }
    }

    var kind = Kind.transition
    var author = ""
    var license = ""
    var about = ""
    var tags: [String] = []
    var parameters: [Parameter] = []
    /// Готовая программа на языке Metal.
    var metal = ""

    init(source: String) throws {
        let text = source.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        if let header = Self.isfHeader(text) {
            try readISF(text, header)
        } else if text.contains("transition"), Self.match(#"vec4\s+transition\s*\("#, text) != nil {
            try readTransition(text)
        } else {
            throw Failure.unknown
        }
    }

    // MARK: - GL Transitions

    private mutating func readTransition(_ text: String) throws {
        author = Self.note("Author", text)
        license = Self.note("License", text)
        about = Self.note("Description", text)
        tags = Self.note("Tags", text).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        var code = ""
        var hint = ""   // комментарий перед uniform: диапазон, подпись
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("//") {
                hint = trimmed
                continue
            }
            guard let parts = Self.match(#"^\s*uniform\s+(?:lowp\s+|mediump\s+|highp\s+)?(\w+)\s+(\w+)(.*)$"#, line) else {
                if !trimmed.isEmpty { hint = "" }
                code += line + "\n"
                continue
            }
            if parts[1].hasPrefix("sampler") { throw Failure.extraImage }
            parameters.append(try Self.parameter(type: parts[1], name: parts[2], tail: parts[3], hint: hint))
            hint = ""
            // Объявление заменяет поле структуры, остаток строки нам не нужен.
        }
        metal = Self.assemble(code, parameters, members: """
            float progress;
            float ratio;
            Picture kadrFrom;
            Picture kadrTo;
            float4 getFromColor(float2 uv) { return kadrRead(kadrFrom, uv); }
            float4 getToColor(float2 uv) { return kadrRead(kadrTo, uv); }
            """, main: """
            shader.progress = info.progress;
            shader.ratio = info.size.x / info.size.y;
            shader.kadrFrom = first;
            shader.kadrTo = second;
            float4 color = float4(shader.transition(uv).rgb, 1.0);
            """)
    }

    private static func note(_ name: String, _ text: String) -> String {
        match("(?im)^\\s*(?://|\\*)?\\s*\(name)\\s*:\\s*(.+)$", text)?[1].trimmingCharacters(in: .whitespaces) ?? ""
    }

    private static func parameter(type: String, name: String, tail: String, hint: String) throws -> Parameter {
        let sizes = ["float": 1, "int": 1, "bool": 1, "vec2": 2, "vec3": 3, "vec4": 4, "ivec2": 2, "ivec3": 3, "ivec4": 4]
        guard let size = sizes[type] else { throw Failure.header }
        // Значение по умолчанию записано в комментарии: «; // = 0.4» или «/* = vec2(1.0) */;».
        var initial = [Double](repeating: 0, count: size)
        if let place = tail.range(of: "=") {
            let numbers = self.numbers(String(tail[place.upperBound...]))
            if numbers.count == 1 { initial = [Double](repeating: numbers[0], count: size) }
            if numbers.count >= size { initial = Array(numbers.prefix(size)) }
        }
        let largest = initial.map(abs).max() ?? 0
        var range: ClosedRange<Double> = (initial.min() ?? 0) < 0 ? -max(1, largest * 2)...max(1, largest * 2) : 0...max(1, largest * 2)
        var title = hint.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        if let limits = match(#"@range\(\s*([-\d.eE]+)\s*,\s*([-\d.eE]+)\s*\)"#, hint),
           let low = Double(limits[1]), let high = Double(limits[2]), high > low {
            range = low...high
        }
        title = title.replacingOccurrences(of: #"@\w+(\([^)]*\))?"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        let colorful = size >= 3 && !type.hasPrefix("i") && (hint.contains("@color") || name.lowercased().contains("color"))
        let look: Parameter.Look = type == "bool" ? .toggle : colorful ? .color : .slider
        return Parameter(name: name, title: title.isEmpty ? readable(name) : title, type: type, look: look, range: range, initial: initial)
    }

    /// «blockSize» -> «block size».
    private static func readable(_ name: String) -> String {
        name.replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "([a-z0-9])([A-Z])", with: "$1 $2", options: .regularExpression).lowercased()
    }

    /// Числа из записи вида «vec2(0.0, 1.0) // пояснение».
    private static func numbers(_ text: String) -> [Double] {
        var body = text
        for stop in ["//", "*/", ";"] {
            if let place = body.range(of: stop) { body = String(body[..<place.lowerBound]) }
        }
        body = body.trimmingCharacters(in: .whitespaces)
        if body.hasPrefix("true") { return [1] }
        if body.hasPrefix("false") { return [0] }
        if let inner = match(#"^\w+\s*\((.*)\)"#, body) { body = inner[1] }
        return body.split(separator: ",").compactMap { item in
            let item = item.trimmingCharacters(in: .whitespaces)
            if let value = Double(item.hasSuffix(".") ? item + "0" : item) { return value }
            // Простое деление, например 1.0/3.0.
            let sides = item.split(separator: "/").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            if sides.count == 2, sides[1] != 0 { return sides[0] / sides[1] }
            return match(#"[-+]?\d*\.?\d+"#, item).flatMap { Double($0[0]) }
        }
    }

    // MARK: - ISF

    /// Описание ISF — JSON в первом комментарии файла.
    private static func isfHeader(_ text: String) -> (json: String, end: String.Index)? {
        guard let start = text.range(of: "/*"), let end = text.range(of: "*/", range: start.upperBound..<text.endIndex) else { return nil }
        let json = text[start.upperBound..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        guard json.hasPrefix("{"), json.hasSuffix("}") else { return nil }
        return (json, end.upperBound)
    }

    private mutating func readISF(_ text: String, _ header: (json: String, end: String.Index)) throws {
        guard let json = try? JSONSerialization.jsonObject(with: Data(header.json.utf8)) as? [String: Any] else { throw Failure.header }
        author = (json["CREDIT"] as? String ?? "").replacingOccurrences(of: "by ", with: "")
        about = json["DESCRIPTION"] as? String ?? ""
        tags = json["CATEGORIES"] as? [String] ?? []
        if let passes = json["PASSES"] as? [[String: Any]] {
            if passes.count > 1 || passes.contains(where: { $0["TARGET"] != nil || $0["PERSISTENT"] != nil }) { throw Failure.multipass }
        }
        if json["PERSISTENT_BUFFERS"] != nil { throw Failure.multipass }
        if let imported = json["IMPORTED"], (imported as? [Any])?.isEmpty != true, (imported as? [String: Any])?.isEmpty != true {
            throw Failure.extraImage
        }
        var images: Set<String> = []
        var hasProgress = false
        for input in json["INPUTS"] as? [[String: Any]] ?? [] {
            guard let name = input["NAME"] as? String, let type = input["TYPE"] as? String else { throw Failure.header }
            switch type {
            case "image": images.insert(name)
            case "audio", "audioFFT": throw Failure.sound
            case "event": parameters.append(Parameter(name: name, title: name, type: "bool", look: .plain, range: 0...1, initial: [0]))
            default:
                if name == "progress" { hasProgress = true; continue }
                parameters.append(try Self.isfParameter(input, name, type))
            }
        }
        let code = String(text[header.end...])
        if Self.match(#"(?m)^\s*(varying|in)\s+\w+\s+\w+"#, code) != nil { throw Failure.vertex }
        var pictures = "Picture inputImage;\nfloat progress;"
        var setup = "shader.inputImage = first;"
        if hasProgress, images == ["startImage", "endImage"] {
            kind = .transition
            pictures = "Picture startImage;\nPicture endImage;\nfloat progress;"
            setup = "shader.startImage = first;\nshader.endImage = second;"
        } else if images == ["inputImage"] {
            kind = .effect
        } else {
            throw images.isEmpty ? Failure.generator : Failure.extraImage
        }
        metal = Self.assemble(code.replacingOccurrences(of: #"\bvoid\s+main\s*\("#, with: "void kadrMain(", options: .regularExpression),
                              parameters, members: """
            \(pictures)
            float2 RENDERSIZE;
            float2 isf_FragNormCoord;
            float2 vv_FragNormCoord;
            float2 isf_FragCoord;
            float4 gl_FragCoord;
            float4 gl_FragColor;
            float4 DATE;
            float TIME;
            float TIMEDELTA;
            int FRAMEINDEX;
            int PASSINDEX;
            float4 IMG_NORM_PIXEL(Picture p, float2 uv) { return kadrRead(p, uv); }
            float4 IMG_PIXEL(Picture p, float2 place) { return kadrRead(p, place / p.size); }
            float4 IMG_THIS_NORM_PIXEL(Picture p) { return kadrRead(p, isf_FragNormCoord); }
            float4 IMG_THIS_PIXEL(Picture p) { return kadrRead(p, isf_FragNormCoord); }
            float2 IMG_SIZE(Picture p) { return p.size; }
            float4 texture2D(Picture p, float2 uv) { return kadrRead(p, uv); }
            float4 texture2DRect(Picture p, float2 place) { return kadrRead(p, place / p.size); }
            """, main: """
            \(setup)
            shader.progress = info.progress;
            shader.RENDERSIZE = info.size;
            shader.isf_FragNormCoord = uv;
            shader.vv_FragNormCoord = uv;
            shader.isf_FragCoord = uv * info.size;
            shader.gl_FragCoord = float4(uv * info.size, 0.0, 1.0);
            shader.gl_FragColor = float4(0.0, 0.0, 0.0, 1.0);
            shader.DATE = float4(2026.0, 1.0, 1.0, info.time);
            shader.TIME = info.time;
            shader.TIMEDELTA = 1.0 / 30.0;
            shader.FRAMEINDEX = int(info.time * 30.0);
            shader.PASSINDEX = 0;
            shader.kadrMain();
            float4 color = shader.gl_FragColor;
            """)
    }

    private static func isfParameter(_ input: [String: Any], _ name: String, _ type: String) throws -> Parameter {
        let title = input["LABEL"] as? String ?? readable(name)
        func number(_ key: String) -> Double? { (input[key] as? NSNumber)?.doubleValue }
        switch type {
        case "float":
            let low = number("MIN") ?? 0
            let high = max(number("MAX") ?? 1, low + 0.0001)
            return Parameter(name: name, title: title, type: "float", look: .slider, range: low...high, initial: [number("DEFAULT") ?? low])
        case "bool":
            return Parameter(name: name, title: title, type: "bool", look: .toggle, range: 0...1, initial: [number("DEFAULT") ?? 0])
        case "long":
            let values = (input["VALUES"] as? [NSNumber])?.map(\.doubleValue) ?? []
            let initial = [number("DEFAULT") ?? values.first ?? 0]
            guard !values.isEmpty else {
                let low = number("MIN") ?? 0, high = max(number("MAX") ?? 10, low + 1)
                return Parameter(name: name, title: title, type: "int", look: .slider, range: low...high, initial: initial)
            }
            let labels = (input["LABELS"] as? [Any])?.map { "\($0)" } ?? []
            let names = values.indices.map { $0 < labels.count ? labels[$0] : String(format: "%g", values[$0]) }
            return Parameter(name: name, title: title, type: "int", look: .choice(names), range: (values.min() ?? 0)...(values.max() ?? 0),
                             initial: initial, values: values)
        case "color":
            let initial = (input["DEFAULT"] as? [NSNumber])?.map(\.doubleValue) ?? []
            return Parameter(name: name, title: title, type: "vec4", look: .color, range: 0...1,
                             initial: initial.count >= 4 ? Array(initial.prefix(4)) : initial.count == 3 ? initial + [1] : [1, 1, 1, 1])
        case "point2D":
            func pair(_ key: String) -> [Double]? {
                guard let list = (input[key] as? [NSNumber])?.map(\.doubleValue), list.count >= 2 else { return nil }
                return Array(list.prefix(2))
            }
            let low = pair("MIN")?.min() ?? 0, high = max(pair("MAX")?.max() ?? 1, low + 0.0001)
            return Parameter(name: name, title: title, type: "vec2", look: .slider, range: low...high, initial: pair("DEFAULT") ?? [0.5, 0.5])
        default: throw Failure.header
        }
    }

    // MARK: - GLSL -> Metal

    /// Весь шейдер становится структурой: его глобальные переменные — полями, функции — методами.
    private static func assemble(_ code: String, _ parameters: [Parameter], members: String, main: String) -> String {
        var fields = "", values = ""
        var place = 0
        for item in parameters {
            let type = types[item.type] ?? item.type
            let name = safe(item.name)
            fields += "\(type) \(name);\n"
            let parts = (0..<item.size).map { "values[\(place + $0)]" }
            switch item.type {
            case "bool": values += "shader.\(name) = \(parts[0]) > 0.5;\n"
            case "int": values += "shader.\(name) = int(round(\(parts[0])));\n"
            default:
                let list = item.type.hasPrefix("i") ? parts.map { "int(round(\($0)))" } : parts
                values += "shader.\(name) = \(type)(\(list.joined(separator: ", ")));\n"
            }
            place += item.size
        }
        return """
        \(prelude)
        struct Shader {
        \(members)
        \(fields)
        \(translate(code))
        };

        kernel void kadrPlugin(texture2d<float, access::sample> one [[texture(0)]],
                               texture2d<float, access::sample> two [[texture(1)]],
                               texture2d<float, access::write> target [[texture(2)]],
                               constant KadrInfo& info [[buffer(0)]],
                               constant float* values [[buffer(1)]],
                               uint2 cell [[thread_position_in_grid]]) {
            if (cell.x >= target.get_width() || cell.y >= target.get_height()) { return; }
            float2 uv = (info.corner + (float2(cell) + 0.5) * float2(1.0, -1.0)) / info.size;
            Picture first = { one, info.size, info.one };
            Picture second = { two, info.size, info.two };
            Shader shader;
            \(values)
            \(main)
            color = clamp(color, 0.0, 1.0);
            float4 plain = kadrRead(first, uv);
            float3 mixed = mix(plain.rgb * plain.a, color.rgb * color.a, info.amount);
            target.write(float4(mixed, mix(plain.a, color.a, info.amount)), cell);
        }
        """
    }

    private static let types = ["vec2": "float2", "vec3": "float3", "vec4": "float4", "ivec2": "int2", "ivec3": "int3", "ivec4": "int4",
                                "bvec2": "bool2", "bvec3": "bool3", "bvec4": "bool4", "mat2": "float2x2", "mat3": "float3x3", "mat4": "float4x4"]

    /// Слова, которые в GLSL — обычные имена, а в Metal заняты.
    private static let reserved = [
        "half", "char", "short", "long", "double", "uchar", "ushort", "ulong", "size_t", "kernel", "vertex", "fragment", "constant", "device",
        "thread", "threadgroup", "class", "template", "typename", "this", "new", "delete", "operator", "private", "public", "protected",
        "friend", "virtual", "static", "extern", "using", "namespace", "union", "enum", "auto", "register", "volatile", "inline", "explicit",
        "mutable", "signed", "unsigned", "try", "catch", "throw", "goto", "asm", "and", "or", "xor", "bitand", "bitor", "compl", "and_eq",
        "or_eq", "xor_eq", "not_eq", "not", "decltype", "nullptr", "concept", "export", "typeid", "wchar_t", "sampler", "texture", "main",
        "visible", "metal", "Picture", "Shader", "level", "bias", "access", "coord", "filter", "address", "constexpr", "noexcept", "alignas"
    ]

    private static func safe(_ name: String) -> String { reserved.contains(name) ? name + "_" : name }

    private static func translate(_ source: String) -> String {
        var code = replace(source, #"(?s)/\*.*?\*/"#, " ")
        code = replace(code, #"//[^\n]*"#, "")
        code = replace(code, #"(?m)^\s*#\s*(version|extension|pragma|line)[^\n]*$"#, "")
        code = replace(code, #"\bprecision\s+\w+\s+\w+\s*;"#, "")
        code = replace(code, #"\b(lowp|mediump|highp)\s+"#, "")
        // Свои структуры: буквы .s .t .p в них могут быть полями, а создаются они фигурными скобками.
        let structures = matches(#"\bstruct\s+(\w+)"#, code).map { $0[1] }
        if structures.isEmpty { code = swizzles(code) }
        for name in structures { code = braces(code, name) }
        code = replace(code, "\\b(" + reserved.joined(separator: "|") + ")\\b", "$1_")
        // Параметры функций: out и inout — ссылки.
        code = replace(code, #"([(,]\s*)(?:const\s+)?in\s+(\w+\s+\w+)"#, "$1$2")
        code = replace(code, #"([(,]\s*)(?:inout|out)\s+(\w+)\s+(\w+)\s*(\[[^\]]*\])"#, "$1thread $2 (&$3)$4")
        code = replace(code, #"([(,]\s*)(?:inout|out)\s+(\w+)\s+(\w+)"#, "$1thread $2& $3")
        code = topLevel(code)
        code = selfReference(code)
        for (from, to) in types { code = replace(code, "\\b\(from)\\b", to) }
        return code
    }

    /// Правит только текст вне функций: объявления функций без тела убирает, числовые константы делает настоящими.
    private static func topLevel(_ code: String) -> String {
        var result = "", chunk = ""
        var depth = 0
        func flush() {
            var text = replace(chunk, #"\b(void|float|int|bool|\w*vec[234]|mat[234]|\w+)\s+\w+\s*\([^;{}()]*\)\s*;"#, "")
            // Размером массива может быть только константа времени сборки.
            text = replace(text, #"\bconst\s+(float|int)\s+(\w+)\s*=\s*([-+]?[\d.]+(?:[eE][-+]?\d+)?)\s*;"#, "static constexpr constant $1 $2 = $3;")
            result += text
            chunk = ""
        }
        for character in code {
            if character == "{" {
                if depth == 0 { flush() }
                depth += 1
                result.append(character)
            } else if character == "}" {
                depth -= 1
                result.append(character)
            } else if depth == 0 {
                chunk.append(character)
            } else {
                result.append(character)
            }
        }
        flush()
        return result
    }

    /// «float a = f(a);» в GLSL берёт справа внешнюю a, а в Metal — новую и ещё пустую. Разводим их по разным именам.
    private static func selfReference(_ code: String) -> String {
        guard let expression = try? NSRegularExpression(pattern: #"\b(float|int|bool|[ib]?vec[234]|mat[234])\s+(\w+)\s*=\s*([^;{}]*);"#) else { return code }
        var result = code
        for found in expression.matches(in: code, range: NSRange(code.startIndex..., in: code)).reversed() {
            guard let whole = Range(found.range, in: code), let type = Range(found.range(at: 1), in: code),
                  let name = Range(found.range(at: 2), in: code), let value = Range(found.range(at: 3), in: code) else { continue }
            let word = String(code[name]), text = String(code[value])
            guard match("(?<![\\w.])\(word)\\b", text) != nil, !hasTopLevelComma(text) else { continue }
            result.replaceSubrange(whole, with: "\(code[type]) kadr_\(word) = \(text); \(code[type]) \(word) = kadr_\(word);")
        }
        return result
    }

    private static func hasTopLevelComma(_ text: String) -> Bool {
        var depth = 0
        for character in text {
            if "([".contains(character) { depth += 1 }
            if ")]".contains(character) { depth -= 1 }
            if character == ",", depth == 0 { return true }
        }
        return false
    }

    /// Координаты текстуры .stpq Metal не знает.
    private static func swizzles(_ code: String) -> String {
        guard let expression = try? NSRegularExpression(pattern: #"(?<=[\w)\]])\.([stpq]{1,4})\b(?!\s*\()"#) else { return code }
        let letters: [Character: Character] = ["s": "x", "t": "y", "p": "z", "q": "w"]
        var result = code
        for found in expression.matches(in: code, range: NSRange(code.startIndex..., in: code)).reversed() {
            guard let place = Range(found.range(at: 1), in: code) else { continue }
            result.replaceSubrange(place, with: String(code[place].map { letters[$0] ?? $0 }))
        }
        return result
    }

    /// Name(a, b) -> Name{a, b}
    private static func braces(_ code: String, _ name: String) -> String {
        guard let expression = try? NSRegularExpression(pattern: "\\b\(name)\\s*\\(") else { return code }
        var result = code
        for found in expression.matches(in: code, range: NSRange(code.startIndex..., in: code)).reversed() {
            guard let place = Range(found.range, in: result) else { continue }
            var index = result.index(before: place.upperBound)
            let open = index
            var depth = 0
            while index < result.endIndex {
                if result[index] == "(" { depth += 1 }
                if result[index] == ")" { depth -= 1 }
                if depth == 0 { break }
                index = result.index(after: index)
            }
            guard index < result.endIndex else { continue }
            result.replaceSubrange(index...index, with: "}")
            result.replaceSubrange(open...open, with: "{")
        }
        return result
    }

    // MARK: - Поиск по тексту

    private static func replace(_ text: String, _ pattern: String, _ template: String) -> String {
        text.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
    }

    /// Первое совпадение: целиком и по группам.
    private static func match(_ pattern: String, _ text: String) -> [String]? { matches(pattern, text, limit: 1).first }

    private static func matches(_ pattern: String, _ text: String, limit: Int = .max) -> [[String]] {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
        return expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).prefix(limit).map { found in
            (0..<found.numberOfRanges).map { index in Range(found.range(at: index), in: text).map { String(text[$0]) } ?? "" }
        }
    }

    /// Функции и типы GLSL, которых нет в Metal. Картинки: начало координат внизу слева, как в GLSL.
    private static let prelude = """
    #include <metal_stdlib>
    using namespace metal;

    struct KadrInfo {
        float4 one;      // место первой текстуры в кадре: начало и размер
        float4 two;
        float2 size;     // размер кадра
        float2 corner;   // левый верхний угол того, что рисуется, от нижнего края кадра
        float progress;
        float time;
        float amount;
        float unused;
    };
    struct Picture {
        texture2d<float, access::sample> texture;
        float2 size;
        float4 place;
    };
    static float4 kadrRead(Picture p, float2 uv) {
        constexpr sampler smooth(filter::linear, address::clamp_to_edge, coord::normalized);
        float2 inside = (uv * p.size - p.place.xy) / p.place.zw;
        float4 color = p.texture.sample(smooth, float2(inside.x, 1.0 - inside.y), level(0.0));
        return color.a > 0.0 ? float4(color.rgb / color.a, color.a) : float4(0.0);
    }
    static float mod(float x, float y) { return x - y * floor(x / y); }
    static float2 mod(float2 x, float2 y) { return x - y * floor(x / y); }
    static float3 mod(float3 x, float3 y) { return x - y * floor(x / y); }
    static float4 mod(float4 x, float4 y) { return x - y * floor(x / y); }
    static float2 mod(float2 x, float y) { return x - y * floor(x / y); }
    static float3 mod(float3 x, float y) { return x - y * floor(x / y); }
    static float4 mod(float4 x, float y) { return x - y * floor(x / y); }
    static float atan(float y, float x) { return atan2(y, x); }
    static float2 atan(float2 y, float2 x) { return atan2(y, x); }
    static float3 atan(float3 y, float3 x) { return atan2(y, x); }
    template <typename T> static T radians(T v) { return v * 0.017453292519943295; }
    template <typename T> static T degrees(T v) { return v * 57.29577951308232; }
    template <typename T> static T inversesqrt(T v) { return rsqrt(v); }
    template <typename T> static vec<bool, 2> lessThan(vec<T, 2> a, vec<T, 2> b) { return a < b; }
    template <typename T> static vec<bool, 3> lessThan(vec<T, 3> a, vec<T, 3> b) { return a < b; }
    template <typename T> static vec<bool, 4> lessThan(vec<T, 4> a, vec<T, 4> b) { return a < b; }
    template <typename T> static vec<bool, 2> lessThanEqual(vec<T, 2> a, vec<T, 2> b) { return a <= b; }
    template <typename T> static vec<bool, 3> lessThanEqual(vec<T, 3> a, vec<T, 3> b) { return a <= b; }
    template <typename T> static vec<bool, 4> lessThanEqual(vec<T, 4> a, vec<T, 4> b) { return a <= b; }
    template <typename T> static vec<bool, 2> greaterThan(vec<T, 2> a, vec<T, 2> b) { return a > b; }
    template <typename T> static vec<bool, 3> greaterThan(vec<T, 3> a, vec<T, 3> b) { return a > b; }
    template <typename T> static vec<bool, 4> greaterThan(vec<T, 4> a, vec<T, 4> b) { return a > b; }
    template <typename T> static vec<bool, 2> greaterThanEqual(vec<T, 2> a, vec<T, 2> b) { return a >= b; }
    template <typename T> static vec<bool, 3> greaterThanEqual(vec<T, 3> a, vec<T, 3> b) { return a >= b; }
    template <typename T> static vec<bool, 4> greaterThanEqual(vec<T, 4> a, vec<T, 4> b) { return a >= b; }
    template <typename T, int N> static vec<bool, N> equal(vec<T, N> a, vec<T, N> b) { return a == b; }
    template <typename T, int N> static vec<bool, N> notEqual(vec<T, N> a, vec<T, N> b) { return a != b; }
    template <int N> static vec<bool, N> not_(vec<bool, N> v) { return !v; }
    static thread float2& operator*=(thread float2& v, float2x2 m) { v = v * m; return v; }
    static thread float3& operator*=(thread float3& v, float3x3 m) { v = v * m; return v; }
    """
}
