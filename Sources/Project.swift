import CoreGraphics
import CoreMedia
import Foundation

/// Все времена в проекте хранятся целыми тиками (600 в секунду), без накопления ошибок Double.
let ticksPerSecond: Int64 = 600

func seconds(_ ticks: Int64) -> Double { Double(ticks) / Double(ticksPerSecond) }
func ticks(_ seconds: Double) -> Int64 {
    guard seconds.isFinite else { return 0 }
    return Int64((seconds * Double(ticksPerSecond)).rounded())
}
func cmTime(_ ticks: Int64) -> CMTime { CMTime(value: ticks, timescale: CMTimeScale(ticksPerSecond)) }

func clamp<T: Comparable>(_ value: T, _ low: T, _ high: T) -> T { max(low, min(value, high)) }
func mix(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }
func smooth(_ t: Double) -> Double { let x = clamp(t, 0, 1); return x * x * (3 - 2 * x) }

enum Aspect: String, Codable, CaseIterable, Identifiable {
    case vertical = "9:16"
    case horizontal = "16:9"

    var id: String { rawValue }
    var renderSize: CGSize {
        self == .vertical ? CGSize(width: 1080, height: 1920) : CGSize(width: 1920, height: 1080)
    }
}

/// Цветовой круг: сдвиг оттенка (x вправо, y вверх, не дальше 1 от центра) и общий уровень.
struct Wheel: Codable, Equatable {
    var x: Double = 0
    var y: Double = 0
    var master: Double = 0   // -1...1

    /// Значения для красного, зелёного и синего. Красный вверху круга, зелёный слева внизу, синий справа внизу.
    func channels(tint: Double, level: Double) -> SIMD3<Double> {
        let side: Double = 3.0.squareRoot() / 2
        let green: Double = -side * x - 0.5 * y
        let blue: Double = side * x - 0.5 * y
        let base: Double = master * level
        return SIMD3<Double>(base + y * tint, base + green * tint, base + blue * tint)
    }
}

struct Wheels: Codable, Equatable {
    var lift = Wheel()
    var gamma = Wheel()
    var gain = Wheel()
    var offset = Wheel()
}

/// Как нода соединена с предыдущей.
enum Join: String, Codable, CaseIterable, Identifiable {
    case serial, parallel, layer

    var id: String { rawValue }
    var title: String {
        switch self {
        case .serial: return "Последовательно"
        case .parallel: return "Параллельно"
        case .layer: return "Слоем"
        }
    }
}

/// Нода цветокоррекции. Массив nodes клипа — это граф: первая нода есть всегда, каждая следующая
/// берёт выход предыдущей (serial) или тот же вход, что и она (parallel, layer).
struct ColorNode: Codable, Equatable {
    var exposure: Double = 0      // стопы, -2...2
    var contrast: Double = 1      // 0.5...1.5
    var saturation: Double = 1    // 0...2
    var temperature: Double = 0   // -1 холоднее ... 1 теплее
    // Этап 3
    var tint: Double = 0          // -1 зеленее ... 1 пурпурнее
    var wheels = Wheels()
    var curves = Curves()
    var lut: Lut?
    var mask = Mask()
    var cst: CST?                 // если задан, нода только переводит цвет, остальное в ней не действует
    var join = Join.serial
    var enabled = true
    var strength: Double = 1      // доля вклада ноды
    var showsMask = false         // только для предпросмотра, в проект не пишется

    /// Не меняет свой вход.
    var isNeutral: Bool {
        if let cst { return cst.isIdentity }
        var plain = self
        plain.join = .serial
        plain.enabled = true
        plain.strength = 1
        return plain == ColorNode()
    }

    enum CodingKeys: String, CodingKey {
        case exposure, contrast, saturation, temperature, tint, wheels, curves, lut, mask, cst, join, enabled, strength
    }

    func mixed(with other: ColorNode, _ t: Double) -> ColorNode {
        ColorNode(exposure: mix(exposure, other.exposure, t), contrast: mix(contrast, other.contrast, t),
                  saturation: mix(saturation, other.saturation, t), temperature: mix(temperature, other.temperature, t))
    }
}

/// Проекты прошлых версий хранят в ноде только четыре первых значения.
extension ColorNode {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        exposure = try c.decodeIfPresent(Double.self, forKey: .exposure) ?? exposure
        contrast = try c.decodeIfPresent(Double.self, forKey: .contrast) ?? contrast
        saturation = try c.decodeIfPresent(Double.self, forKey: .saturation) ?? saturation
        temperature = try c.decodeIfPresent(Double.self, forKey: .temperature) ?? temperature
        tint = try c.decodeIfPresent(Double.self, forKey: .tint) ?? tint
        wheels = try c.decodeIfPresent(Wheels.self, forKey: .wheels) ?? wheels
        curves = try c.decodeIfPresent(Curves.self, forKey: .curves) ?? curves
        lut = try c.decodeIfPresent(Lut.self, forKey: .lut)
        mask = try c.decodeIfPresent(Mask.self, forKey: .mask) ?? mask
        cst = try c.decodeIfPresent(CST.self, forKey: .cst)
        join = try c.decodeIfPresent(Join.self, forKey: .join) ?? join
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? enabled
        strength = try c.decodeIfPresent(Double.self, forKey: .strength) ?? strength
    }
}

extension Array where Element == ColorNode {
    /// Столбцы графа: нода и все соединённые с ней параллельно или слоем.
    var groups: [Range<Int>] {
        var result: [Range<Int>] = []
        for index in indices {
            if self[index].join == .serial || result.isEmpty {
                result.append(index..<index + 1)
            } else {
                result[result.count - 1] = result[result.count - 1].lowerBound..<index + 1
            }
        }
        return result
    }

    /// Последовательная нода встаёт после всего столбца, параллельная и слой — внутрь него. Возвращает место.
    mutating func insertNode(_ node: ColorNode, after index: Int) -> Int {
        let column = groups.first { $0.contains(index) }
        let place = node.join == .serial ? column?.upperBound ?? count : Swift.min(index + 1, count)
        insert(node, at: place)
        return place
    }

    /// Первая нода не удаляется. Если уходит первая в столбце, её место занимает следующая.
    mutating func removeNode(at index: Int) {
        guard index > 0, index < count else { return }
        let wasFirst = self[index].join == .serial
        remove(at: index)
        if wasFirst, index < count, self[index].join != .serial { self[index].join = .serial }
    }
}

/// Маркер привязан ко времени исходного файла, поэтому переживает обрезку и перестановку.
struct Marker: Codable, Equatable, Identifiable {
    var id = UUID()
    var time: Int64
    var text: String
}

// MARK: - Движение

struct Placement: Codable, Equatable {
    var scale: Double = 1
    var x: Double = 0          // сдвиг в долях ширины кадра
    var y: Double = 0          // сдвиг в долях высоты кадра, вниз положительный
    var rotation: Double = 0   // градусы
    var opacity: Double = 1

    func mixed(with other: Placement, _ t: Double) -> Placement {
        Placement(scale: mix(scale, other.scale, t), x: mix(x, other.x, t), y: mix(y, other.y, t),
                  rotation: mix(rotation, other.rotation, t), opacity: mix(opacity, other.opacity, t))
    }
}

struct Keyframe: Codable, Equatable {
    var time: Int64            // время исходного файла
    var placement: Placement
}

// MARK: - Переходы и эффекты

enum TransitionKind: String, Codable, CaseIterable, Identifiable {
    case dissolve, black, slide, wipe, zoom

    var id: String { rawValue }
    var title: String {
        switch self {
        case .dissolve: return "Растворение"
        case .black: return "Через чёрный"
        case .slide: return "Сдвиг"
        case .wipe: return "Шторка"
        case .zoom: return "Наезд"
        }
    }
}

struct Transition: Codable, Equatable {
    var kind = TransitionKind.dissolve
    var duration: Int64 = ticksPerSecond / 2
    /// Установленный переход вместо встроенного. Если его удалили, остаётся kind.
    var plugin: PluginUse?
}

/// Плагин с настройками. Сам текст плагина лежит в папке Plugins.
struct PluginUse: Codable, Equatable, Identifiable {
    var id = UUID()
    var plugin: String
    var title: String
    var values: [String: [Double]] = [:]   // только изменённые настройки
    var amount: Double = 1
}

enum Look: String, Codable, CaseIterable, Identifiable {
    case none, vivid, warm, cool, faded, mono, noir

    var id: String { rawValue }
    var title: String {
        switch self {
        case .none: return "Без фильтра"
        case .vivid: return "Сочный"
        case .warm: return "Тёплый"
        case .cool: return "Холодный"
        case .faded: return "Выцветший"
        case .mono: return "Чёрно-белый"
        case .noir: return "Нуар"
        }
    }
    var node: ColorNode {
        switch self {
        case .none: return ColorNode()
        case .vivid: return ColorNode(contrast: 1.1, saturation: 1.4)
        case .warm: return ColorNode(saturation: 1.1, temperature: 0.45)
        case .cool: return ColorNode(saturation: 0.95, temperature: -0.45)
        case .faded: return ColorNode(exposure: 0.15, contrast: 0.78, saturation: 0.75)
        case .mono: return ColorNode(saturation: 0)
        case .noir: return ColorNode(exposure: -0.2, contrast: 1.35, saturation: 0)
        }
    }
}

struct Effects: Codable, Equatable {
    var look = Look.none
    var lookAmount: Double = 1
    var blur: Double = 0
    var sharpen: Double = 0
    var vignette: Double = 0
    var grain: Double = 0
}

// MARK: - Клип

struct Clip: Codable, Equatable, Identifiable {
    var id = UUID()
    var fileName: String          // только имя: путь к контейнеру приложения может меняться
    var sourceDuration: Int64
    var inPoint: Int64
    var outPoint: Int64
    var fill = true               // true: заполнить кадр с обрезкой, false: вписать целиком
    var nodes: [ColorNode] = [ColorNode()]
    var markers: [Marker] = []
    // Этап 2
    var blurredBackground = false // размытая копия вместо чёрных полей
    var speed: Double = 1
    var volume: Double = 1
    var placement = Placement()
    var keyframes: [Keyframe] = []   // если не пусто, заменяют placement
    var transition: Transition?      // переход от предыдущего клипа к этому
    var effects = Effects()          // фильтры прошлых версий, новых уже не добавить
    var ramp: [SpeedPoint] = []      // если не пусто, заменяет speed
    var plugins: [PluginUse] = []    // установленные эффекты по порядку

    /// Длина на таймлайне с учётом скорости.
    var duration: Int64 {
        guard hasRamp else { return max(1, Int64((Double(outPoint - inPoint) / speed).rounded())) }
        let map = SpeedMap(ramp, length: sourceDuration)
        return max(1, Int64((map.played(at: outPoint) - map.played(at: inPoint)).rounded()))
    }
    var url: URL { ProjectStore.mediaDirectory.appendingPathComponent(fileName) }

    /// Время исходника для смещения от начала клипа на таймлайне.
    func sourceTime(at offset: Int64) -> Int64 {
        hasRamp ? source(played: played(at: inPoint) + Double(offset)) : inPoint + Int64((Double(offset) * speed).rounded())
    }

    func placement(at source: Int64) -> Placement {
        guard let first = keyframes.first, let last = keyframes.last else { return placement }
        if source <= first.time { return first.placement }
        if source >= last.time { return last.placement }
        let next = keyframes.firstIndex { $0.time > source } ?? keyframes.count - 1
        let a = keyframes[next - 1], b = keyframes[next]
        return a.placement.mixed(with: b.placement, smooth(Double(source - a.time) / Double(b.time - a.time)))
    }

    /// Ключ рядом с указанным временем (в пределах кадра).
    func keyframeIndex(near source: Int64) -> Int? {
        let tolerance = Int64(Double(ticksPerSecond / 30) * max(1, speed(at: source)))
        return keyframes.firstIndex { abs($0.time - source) <= tolerance }
    }

    /// Без ключей меняет общее положение, с ключами — ключ в этой точке (создаёт, если его нет).
    mutating func setPlacement(_ value: Placement, at source: Int64) {
        if keyframes.isEmpty {
            placement = value
        } else if let index = keyframeIndex(near: source) {
            keyframes[index].placement = value
        } else {
            addKeyframe(at: source, value)
        }
    }

    mutating func addKeyframe(at source: Int64, _ value: Placement) {
        keyframes.append(Keyframe(time: source, placement: value))
        keyframes.sort { $0.time < $1.time }
    }

    /// Две части клипа по обе стороны разреза. nil, если одна из них вышла бы короче минимума.
    func halves(at offset: Int64) -> (Clip, Clip)? {
        let cut = sourceTime(at: offset)
        guard cut - inPoint >= ProjectStore.minClip, outPoint - cut >= ProjectStore.minClip else { return nil }
        var left = self
        left.outPoint = cut
        left.markers = markers.filter { $0.time < cut }
        var right = self
        right.id = UUID()
        right.inPoint = cut
        right.transition = nil
        right.markers = markers.filter { $0.time >= cut }
        return (left, right)
    }

    enum CodingKeys: String, CodingKey {
        case id, fileName, sourceDuration, inPoint, outPoint, fill, nodes, markers
        case blurredBackground, speed, volume, placement, keyframes, transition, effects, ramp, plugins
    }
}

/// Проекты прошлых версий не содержат новых полей, для них берутся значения по умолчанию.
extension Clip {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(fileName: try c.decode(String.self, forKey: .fileName),
                  sourceDuration: try c.decode(Int64.self, forKey: .sourceDuration),
                  inPoint: try c.decode(Int64.self, forKey: .inPoint),
                  outPoint: try c.decode(Int64.self, forKey: .outPoint))
        id = try c.decode(UUID.self, forKey: .id)
        fill = try c.decodeIfPresent(Bool.self, forKey: .fill) ?? fill
        nodes = try c.decodeIfPresent([ColorNode].self, forKey: .nodes) ?? nodes
        markers = try c.decodeIfPresent([Marker].self, forKey: .markers) ?? markers
        blurredBackground = try c.decodeIfPresent(Bool.self, forKey: .blurredBackground) ?? blurredBackground
        speed = try c.decodeIfPresent(Double.self, forKey: .speed) ?? speed
        volume = try c.decodeIfPresent(Double.self, forKey: .volume) ?? volume
        placement = try c.decodeIfPresent(Placement.self, forKey: .placement) ?? placement
        keyframes = try c.decodeIfPresent([Keyframe].self, forKey: .keyframes) ?? keyframes
        transition = try c.decodeIfPresent(Transition.self, forKey: .transition)
        effects = try c.decodeIfPresent(Effects.self, forKey: .effects) ?? effects
        ramp = try c.decodeIfPresent([SpeedPoint].self, forKey: .ramp) ?? ramp
        plugins = try c.decodeIfPresent([PluginUse].self, forKey: .plugins) ?? plugins
    }
}

// MARK: - Наложение

/// Видео поверх основной дорожки. Начало задаётся на таймлайне проекта, остальное — как у обычного клипа.
struct Overlay: Codable, Equatable, Identifiable {
    var clip: Clip
    var start: Int64
    var fadeIn: Int64 = 0
    var fadeOut: Int64 = 0

    var id: Clip.ID { clip.id }
    var end: Int64 { start + clip.duration }

    /// Сдвигает начало, конец остаётся на месте.
    mutating func trimStart(to value: Int64) {
        let fixedEnd = end
        let earliest = max(0, start - Int64(clip.played(at: clip.inPoint)))
        let wanted = clamp(value, earliest, fixedEnd)
        let place = clip.source(played: clip.played(at: clip.outPoint) - Double(fixedEnd - wanted))
        clip.inPoint = clamp(place, 0, clip.outPoint - ProjectStore.minClip)
        start = max(0, fixedEnd - clip.duration)
    }

    mutating func trimEnd(to value: Int64) {
        let place = clip.source(played: clip.played(at: clip.inPoint) + Double(value - start))
        clip.outPoint = clamp(place, clip.inPoint + ProjectStore.minClip, clip.sourceDuration)
    }
}

// MARK: - Текст и музыка

enum TextFont: String, Codable, CaseIterable, Identifiable {
    case plain, rounded, serif, mono
    var id: String { rawValue }
    var title: String {
        switch self {
        case .plain: return "Обычный"
        case .rounded: return "Круглый"
        case .serif: return "С засечками"
        case .mono: return "Моно"
        }
    }
}

enum TextColor: String, Codable, CaseIterable, Identifiable {
    case white, black, yellow, red, green, blue
    var id: String { rawValue }
    var rgb: (Double, Double, Double) {
        switch self {
        case .white: return (1, 1, 1)
        case .black: return (0, 0, 0)
        case .yellow: return (1, 0.85, 0.1)
        case .red: return (0.95, 0.25, 0.2)
        case .green: return (0.3, 0.85, 0.4)
        case .blue: return (0.25, 0.55, 1)
        }
    }
}

enum TextAnimation: String, Codable, CaseIterable, Identifiable {
    case none, fade, pop, rise
    var id: String { rawValue }
    var title: String {
        switch self {
        case .none: return "Нет"
        case .fade: return "Плавно"
        case .pop: return "Рывок"
        case .rise: return "Снизу"
        }
    }
}

struct TextItem: Codable, Equatable, Identifiable {
    var id = UUID()
    var text: String
    var start: Int64
    var duration: Int64
    var x: Double = 0.5            // центр в долях кадра, от левого верхнего угла
    var y: Double = 0.5
    var size: Double = 0.075       // доля меньшей стороны кадра
    var font = TextFont.plain
    var color = TextColor.white
    var boxed = false
    var animation = TextAnimation.fade
    var isSubtitle = false

    var end: Int64 { start + duration }
}

struct MusicItem: Codable, Equatable, Identifiable {
    var id = UUID()
    var fileName: String
    var title: String
    var sourceDuration: Int64
    var start: Int64
    var inPoint: Int64 = 0
    var outPoint: Int64
    var volume: Double = 0.7
    var fadeIn: Int64 = 0
    var fadeOut: Int64 = ticksPerSecond

    var duration: Int64 { outPoint - inPoint }
    var end: Int64 { start + duration }
    var url: URL { ProjectStore.mediaDirectory.appendingPathComponent(fileName) }
}

/// Ритм чужого ролика, по которому собирается свой. Самого видео здесь нет: только длины кадров и удары звука.
struct Template: Codable, Equatable {
    var length: Double         // секунды
    var cuts: [Double] = []    // когда в нём меняется кадр
    var pulse = Data()         // огибающая атак, 100 значений в секунду: по ней узнаём ту же песню

    var shots: Int { cuts.count + 1 }
}

// MARK: - Проект

struct Project: Codable, Equatable {
    var schemaVersion = 5
    var aspect = Aspect.vertical
    var clips: [Clip] = []
    var overlays: [Overlay] = []
    var texts: [TextItem] = []
    var music: [MusicItem] = []
    var frameRate = 30
    var output = Output.sdr
    /// Все исходники автомонтажа, по образцу на файл: и те, что в ролик не вошли. Из них чат собирает новый вариант.
    var sources: [Clip] = []
    var template: Template?

    /// Длина перехода перед клипом: не больше половины каждого из соседей.
    func transitionLength(at index: Int) -> Int64 {
        guard index > 0, index < clips.count, let transition = clips[index].transition else { return 0 }
        return max(0, min(transition.duration, clips[index].duration / 2, clips[index - 1].duration / 2))
    }

    /// Начала клипов. Во время перехода соседние клипы перекрываются.
    var starts: [Int64] {
        var result: [Int64] = []
        var cursor: Int64 = 0
        for index in clips.indices {
            cursor -= transitionLength(at: index)
            result.append(cursor)
            cursor += clips[index].duration
        }
        return result
    }

    var duration: Int64 {
        guard let last = clips.last, let start = starts.last else { return 0 }
        return start + last.duration
    }

    func start(of index: Int) -> Int64 {
        let all = starts
        return all.indices.contains(index) ? all[index] : 0
    }

    /// Клип под позицией таймлайна и смещение внутри него. В переходе — новый клип.
    func locate(_ time: Int64) -> (index: Int, offset: Int64)? {
        guard !clips.isEmpty else { return nil }
        let all = starts
        let index = all.lastIndex { $0 <= time } ?? 0
        return (index, clamp(time - all[index], 0, clips[index].duration))
    }

    /// Меняет клип основной дорожки или клип наложения.
    mutating func update(_ id: Clip.ID, _ change: (inout Clip) -> Void) {
        if let index = clips.firstIndex(where: { $0.id == id }) {
            change(&clips[index])
        } else if let index = overlays.firstIndex(where: { $0.id == id }) {
            change(&overlays[index].clip)
        }
    }

    /// Режет клип или наложение в точке таймлайна. Возвращает номер новой, правой части.
    mutating func split(_ id: Clip.ID, at time: Int64) -> Clip.ID? {
        if let index = clips.firstIndex(where: { $0.id == id }) {
            guard let (left, right) = clips[index].halves(at: time - start(of: index)) else { return nil }
            clips.replaceSubrange(index...index, with: [left, right])
            return right.id
        }
        guard let index = overlays.firstIndex(where: { $0.id == id }), time > overlays[index].start, time < overlays[index].end,
              let (left, right) = overlays[index].clip.halves(at: time - overlays[index].start) else { return nil }
        var first = overlays[index], second = overlays[index]
        first.clip = left
        first.fadeOut = 0
        second.clip = right
        second.start = first.end
        second.fadeIn = 0
        overlays.replaceSubrange(index...index, with: [first, second])
        return right.id
    }

    mutating func setOutput(_ value: Output) {
        output = value
        clips = clips.map(matched)
        for index in overlays.indices { overlays[index].clip = matched(overlays[index].clip) }
        sources = sources.map(matched)
    }

    /// Переводит ноды CST клипа с ярким источником (HDR, Log) на формат готового видео.
    /// Настройки, которые пользователь направил в другое пространство, не трогает.
    func matched(_ clip: Clip) -> Clip {
        var result = clip
        for index in clip.nodes.indices {
            guard let cst = clip.nodes[index].cst, cst.input.curve.peak > 1,
                  Output.allCases.contains(where: { $0.encoding == cst.output }) else { continue }
            result.nodes[index].cst?.output = output.encoding
        }
        return result
    }

    // MARK: Наложения

    /// Ряды наложений: пересекающиеся по времени лежат на разных, верхний ряд рисуется поверх.
    var overlayLanes: [Int] { assignLanes(overlays.map { ($0.start, $0.end) }) }

    /// Конец последнего элемента на любой дорожке. Может быть дальше конца видео.
    var contentEnd: Int64 {
        let ends = overlays.map(\.end) + texts.map(\.end) + music.map(\.end)
        return max(duration, ends.max() ?? 0)
    }

    /// Начало клипа или наложения на таймлайне.
    func start(of id: Clip.ID) -> Int64 {
        if let overlay = overlays.first(where: { $0.id == id }) { return overlay.start }
        return start(of: clips.firstIndex { $0.id == id } ?? 0)
    }

    /// Время исходника под позицией таймлайна для клипа или наложения.
    func sourceTime(of clip: Clip, at time: Int64) -> Int64 {
        clip.sourceTime(at: clamp(time - start(of: clip.id), 0, clip.duration))
    }

    /// Новое наложение: уменьшено, справа сверху, не дальше конца видео.
    func makeOverlay(_ source: Clip, at time: Int64) -> Overlay {
        let start = clamp(time, 0, max(0, duration - ticksPerSecond))
        var clip = matched(source)
        clip.outPoint = min(clip.outPoint, clip.inPoint + max(ticksPerSecond, duration - start))
        clip.fill = false
        clip.placement = Placement(scale: 0.5, x: 0.2, y: -0.2)
        return Overlay(clip: clip, start: start)
    }

    enum CodingKeys: String, CodingKey { case schemaVersion, aspect, clips, overlays, texts, music, frameRate, output, sources, template }
}

extension Project {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        aspect = try c.decode(Aspect.self, forKey: .aspect)
        clips = try c.decode([Clip].self, forKey: .clips)
        overlays = try c.decodeIfPresent([Overlay].self, forKey: .overlays) ?? []
        texts = try c.decodeIfPresent([TextItem].self, forKey: .texts) ?? []
        music = try c.decodeIfPresent([MusicItem].self, forKey: .music) ?? []
        frameRate = try c.decodeIfPresent(Int.self, forKey: .frameRate) ?? 30
        output = try c.decodeIfPresent(Output.self, forKey: .output) ?? .sdr
        sources = try c.decodeIfPresent([Clip].self, forKey: .sources) ?? []
        template = try c.decodeIfPresent(Template.self, forKey: .template)
    }
}

/// Раскладка перекрывающихся элементов по дорожкам: номер дорожки для каждого.
func assignLanes(_ ranges: [(start: Int64, end: Int64)]) -> [Int] {
    var ends: [Int64] = []
    var result = [Int](repeating: 0, count: ranges.count)
    for index in ranges.indices.sorted(by: { ranges[$0].start < ranges[$1].start }) {
        if let lane = ends.firstIndex(where: { $0 <= ranges[index].start }) {
            ends[lane] = ranges[index].end
            result[index] = lane
        } else {
            result[index] = ends.count
            ends.append(ranges[index].end)
        }
    }
    return result
}
