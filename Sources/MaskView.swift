import AVFoundation
import SwiftUI

/// Контур формы поверх предпросмотра. Палец двигает её, два пальца меняют размер.
struct MaskOverlay: View {
    @EnvironmentObject private var store: ProjectStore
    @EnvironmentObject private var player: PlayerModel
    let clip: Clip
    let index: Int
    let window: Window
    let source: CGSize        // размер исходного кадра после поворота
    @State private var dragBase: (x: Double, y: Double)?
    @State private var pinchBase: (width: Double, height: Double)?
    @GestureState private var dragging = false
    @GestureState private var pinching = false

    var body: some View {
        GeometryReader { geometry in
            let canvas = store.project.aspect.renderSize
            let frame = AVMakeRect(aspectRatio: canvas, insideRect: CGRect(origin: .zero, size: geometry.size))
            let time = store.project.sourceTime(of: clip, at: player.time)
            // Доли исходника -> точки экрана.
            let place = clip.frameTransform(source: source, canvas: canvas, at: time)
                .concatenating(CGAffineTransform(scaleX: frame.width, y: frame.height))
                .concatenating(CGAffineTransform(translationX: frame.minX, y: frame.minY))
            outline(window.at(time), place)
                .stroke(.yellow, style: StrokeStyle(lineWidth: 1.5, dash: [6, 3]))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(move(place))
                .simultaneousGesture(resize)
                .onChange(of: dragging) { _, active in if !active { dragBase = nil } }
                .onChange(of: pinching) { _, active in if !active { pinchBase = nil } }
        }
        .accessibilityElement()
        .accessibilityLabel("Форма маски")
        .accessibilityValue(String(format: "%.2f, %.2f, %.2f", window.x, window.y, window.width))
    }

    private func outline(_ shape: Window, _ place: CGAffineTransform) -> Path {
        let angle = shape.rotation * Double.pi / 180
        // Точка формы (-1...1) в долях исходника. Поворот идёт в пикселях, как в ядре window.
        func point(_ x: Double, _ y: Double) -> CGPoint {
            let width = Double(source.width), height = Double(source.height)
            let px: Double = x * shape.width / 2 * width
            let py: Double = y * shape.height / 2 * height
            let rx: Double = (px * cos(angle) - py * sin(angle)) / width
            let ry: Double = (px * sin(angle) + py * cos(angle)) / height
            return CGPoint(x: shape.x + rx, y: shape.y + ry).applying(place)
        }
        return Path { path in
            switch shape.shape {
            case .ellipse:
                path.addLines((0...48).map { step in
                    let turn = Double(step) / 48 * 2 * Double.pi
                    return point(cos(turn), sin(turn))
                })
            case .rectangle:
                path.addLines([point(-1, -1), point(1, -1), point(1, 1), point(-1, 1), point(-1, -1)])
            case .gradient:
                // Верхняя линия — полная сила, нижняя — ноль.
                for y in [-1.0, 0, 1] { path.addLines([point(-1, y), point(1, y)]) }
                path.addLines([point(0, -1), point(0, 1)])
            }
        }
    }

    private func change(_ apply: (inout Window) -> Void) {
        store.update(clip.id) {
            guard $0.nodes.indices.contains(index), var window = $0.nodes[index].mask.window else { return }
            apply(&window)
            $0.nodes[index].mask.window = window
        }
    }

    private func begin() {
        guard dragBase == nil, pinchBase == nil else { return }
        player.player.pause()
        store.checkpoint()
    }

    private func move(_ place: CGAffineTransform) -> some Gesture {
        DragGesture(minimumDistance: 3)
            .updating($dragging) { _, active, _ in active = true }
            .onChanged { value in
                if dragBase == nil {
                    begin()
                    dragBase = (window.x, window.y)
                }
                guard let base = dragBase else { return }
                var linear = place
                linear.tx = 0
                linear.ty = 0
                let shift = CGPoint(x: value.translation.width, y: value.translation.height).applying(linear.inverted())
                change {
                    $0.x = clamp(base.x + Double(shift.x), -0.5, 1.5)
                    $0.y = clamp(base.y + Double(shift.y), -0.5, 1.5)
                }
            }
    }

    private var resize: some Gesture {
        MagnifyGesture()
            .updating($pinching) { _, active, _ in active = true }
            .onChanged { value in
                if pinchBase == nil {
                    begin()
                    pinchBase = (window.width, window.height)
                }
                guard let base = pinchBase else { return }
                change {
                    $0.width = clamp(base.width * Double(value.magnification), 0.02, 2)
                    $0.height = clamp(base.height * Double(value.magnification), 0.02, 2)
                }
            }
    }
}

/// Настройки маски ноды.
struct MaskEditor: View {
    @EnvironmentObject private var store: ProjectStore
    let player: PlayerModel   // без наблюдения: панель не перерисовывается на каждом кадре
    let clip: Clip
    let index: Int
    @Binding var picking: Bool
    @Binding var matte: Bool
    @State private var progress: Double?
    @State private var tracking: Task<Void, Never>?

    private var mask: Mask { clip.nodes[index].mask }

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Button { picking.toggle() } label: { Label("Пипетка", systemImage: "eyedropper") }
                    .tint(picking ? Color.yellow : nil)
                Button(matte ? "Скрыть маску" : "Показать маску") { matte.toggle() }
                    .disabled(mask.isEmpty)
                Spacer()
                Toggle("Наоборот", isOn: Binding(get: { mask.inverted }, set: { value in edit { $0.inverted = value } }))
                    .fixedSize()
            }
            .buttonStyle(.bordered)
            if picking { Text("Коснитесь цвета на картинке").foregroundStyle(.yellow) }
            Toggle("По цвету", isOn: Binding(get: { mask.qualifier != nil }, set: { on in
                edit { $0.qualifier = on ? Qualifier() : nil }
            }))
            if let value = mask.qualifier { colors(value) }
            Picker("Форма", selection: Binding(get: { mask.window?.shape }, set: { shape in
                edit { mask in
                    guard let shape else { mask.window = nil; return }
                    var window = mask.window ?? Window()
                    window.shape = shape
                    mask.window = window
                }
            })) {
                Text("Без формы").tag(Window.Shape?.none)
                ForEach(Window.Shape.allCases) { Text($0.title).tag(Window.Shape?.some($0)) }
            }
            if let value = mask.window { shape(value) }
        }
        .onDisappear { tracking?.cancel() }
    }

    private func change(_ apply: (inout Mask) -> Void) {
        store.update(clip.id) { if $0.nodes.indices.contains(index) { apply(&$0.nodes[index].mask) } }
    }

    private func edit(_ apply: (inout Mask) -> Void) {
        store.checkpoint()
        change(apply)
    }

    private func colors(_ value: Qualifier) -> some View {
        func row(_ title: String, _ key: WritableKeyPath<Qualifier, Double>) -> some View {
            SliderRow(title: title, value: value[keyPath: key], range: 0...1, begin: store.checkpoint) { new in
                change { $0.qualifier?[keyPath: key] = new }
            }
        }
        return VStack {
            row("Оттенок", \.hue)
            row("Ширина", \.hueWidth)
            row("Насыщ. от", \.saturationLow)
            row("Насыщ. до", \.saturationHigh)
            row("Яркость от", \.lumaLow)
            row("Яркость до", \.lumaHigh)
            row("Мягкость", \.softness)
            row("Размытие", \.blur)
        }
    }

    private func shape(_ value: Window) -> some View {
        func row(_ title: String, _ key: WritableKeyPath<Window, Double>, _ range: ClosedRange<Double>,
                 _ format: String = "%.2f") -> some View {
            SliderRow(title: title, value: value[keyPath: key], range: range, format: format, begin: store.checkpoint) { new in
                change { $0.window?[keyPath: key] = new }
            }
        }
        return VStack {
            row("Ширина", \.width, 0.02...2)
            row("Высота", \.height, 0.02...2)
            row("Поворот", \.rotation, -180...180, "%.0f°")
            row("Мягкость края", \.softness, 0...1)
            HStack {
                if let progress {
                    ProgressView(value: progress)
                    Button("Стоп") { tracking?.cancel() }
                } else {
                    Button("Следить за объектом") { follow(value) }
                        .disabled(value.shape == .gradient)
                    Spacer()
                    if !value.track.isEmpty {
                        Button("Убрать слежение", role: .destructive) { edit { $0.window?.track = [] } }
                    }
                }
            }
            .buttonStyle(.bordered)
        }
    }

    private func follow(_ value: Window) {
        player.player.pause()
        let time = store.project.sourceTime(of: clip, at: player.time)
        // Начинаем с формы, как она видна сейчас.
        var visible = value.at(time)
        visible.track = []
        let start = visible
        progress = 0
        tracking = Task {
            defer { progress = nil }
            do {
                let steps = try await Tracker.follow(start, in: clip, from: time) { progress = $0 }
                edit {
                    $0.window = start
                    $0.window?.track = steps
                }
            } catch is CancellationError {
            } catch {
                store.errorMessage = error.localizedDescription
            }
        }
    }
}
