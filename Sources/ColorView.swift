import SwiftUI

struct ColorView: View {
    @EnvironmentObject private var store: ProjectStore
    @EnvironmentObject private var player: PlayerModel
    @State private var selection: Clip.ID?
    @State private var node = 0
    @State private var source = Encoding.video   // кодировка файла выбранного клипа
    @GestureState private var comparing = false

    private var project: Project { store.project }
    private var clips: [Clip] { project.clips + project.overlays.map(\.clip) }
    private var clip: Clip? { clips.first { $0.id == selection } }

    var body: some View {
        VStack(spacing: 8) {
            header
            PlayerSurface(player: player.player).frame(maxWidth: .infinity, maxHeight: .infinity)
            scrubber
            strip
            if let clip {
                NodeGraph(nodes: clip.nodes, selection: $node, add: { add($0, to: clip) })
                NodeEditor(clip: clip, index: min(node, clip.nodes.count - 1), select: { node = $0 })
                    .frame(height: 206)
            } else {
                Text("Сначала добавьте видео на странице Cut")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(height: 280)
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .onAppear { if clip == nil { selectUnderCursor() } }
        .onChange(of: clips.map(\.id)) { _, _ in if clip == nil { selectUnderCursor() } }
        .task(id: clip?.fileName) {
            guard let clip else { return }
            source = (try? await Encoding.of(clip.url)) ?? .video
        }
    }

    private func selectUnderCursor() {
        node = 0
        selection = project.locate(player.time).map { project.clips[$0.index].id }
    }

    // MARK: - Верх

    private var header: some View {
        HStack {
            Button { store.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                .disabled(!store.canUndo)
                .accessibilityLabel("Отменить")
            Spacer()
            Text(comparing ? "До" : "Без коррекции")
                .font(.footnote.weight(.semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(comparing ? Color.yellow.opacity(0.35) : .white.opacity(0.1), in: Capsule())
                .contentShape(Capsule())
                .gesture(DragGesture(minimumDistance: 0).updating($comparing) { _, active, _ in active = true })
                .onChange(of: comparing) { _, active in compare(active) }
                .accessibilityAddTraits(.isButton)
                .accessibilityHint("Удерживайте, чтобы увидеть клип без коррекции")
            Spacer()
            ExportButton()
        }
    }

    /// Пока палец держит кнопку, коррекции выбранного клипа выключены. Перевод цвета (CST) остаётся.
    private func compare(_ active: Bool) {
        var shown = project
        if active, let selection {
            func plain(_ clip: inout Clip) {
                for index in clip.nodes.indices where clip.nodes[index].cst == nil { clip.nodes[index].enabled = false }
            }
            if let index = shown.clips.firstIndex(where: { $0.id == selection }) { plain(&shown.clips[index]) }
            if let index = shown.overlays.firstIndex(where: { $0.id == selection }) { plain(&shown.overlays[index].clip) }
        }
        player.load(shown) { store.errorMessage = $0 }
    }

    private var scrubber: some View {
        HStack {
            Button { player.togglePlay(duration: project.duration) } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
            }
            .disabled(project.clips.isEmpty)
            .accessibilityLabel(player.isPlaying ? "Пауза" : "Играть")
            Slider(value: Binding(get: { seconds(player.time) }, set: { player.seek(ticks($0)) }),
                   in: 0...max(seconds(project.duration), 0.1), onEditingChanged: { player.setScrubbing($0) })
            Text(timeLabel(player.time)).font(.caption.monospacedDigit())
        }
    }

    private var strip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(clips) { item in
                    ClipTile(clip: item, selected: item.id == selection, width: 64, height: 40)
                        .overlay(alignment: .topTrailing) {
                            if project.overlays.contains(where: { $0.id == item.id }) {
                                Image(systemName: "pip").font(.caption2).padding(2).background(.black.opacity(0.6))
                            }
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("colorclip")
                        .onTapGesture { choose(item) }
                }
            }
        }
        .frame(height: 42)
    }

    private func choose(_ clip: Clip) {
        selection = clip.id
        node = 0
        let start = project.start(of: clip.id)
        if !player.isPlaying, player.time < start || player.time >= start + clip.duration {
            player.seek(start + min(ticksPerSecond / 4, clip.duration / 2))
        }
    }

    // MARK: - Граф

    private func add(_ kind: NodeGraph.Kind, to clip: Clip) {
        var new = ColorNode()
        switch kind {
        case .corrector(let join):
            new.join = join
            // Непрозрачный слой закрыл бы то, что под ним, целиком.
            if join == .layer { new.strength = 0.5 }
        case .cst:
            new.cst = CST(input: source)
        }
        let after = min(node, clip.nodes.count - 1)
        store.checkpoint()
        store.update(clip.id) { node = $0.nodes.insertNode(new, after: after) }
    }
}

// MARK: - Граф нод

struct NodeGraph: View {
    enum Kind { case corrector(Join), cst }

    let nodes: [ColorNode]
    @Binding var selection: Int
    let add: (Kind) -> Void

    private var current: ColorNode { nodes[min(selection, nodes.count - 1)] }

    var body: some View {
        ScrollView([.horizontal, .vertical], showsIndicators: false) {
            HStack(spacing: 0) {
                port("Вход")
                ForEach(nodes.groups, id: \.lowerBound) { group in
                    wire
                    column(group)
                }
                wire
                port("Выход")
                menu.padding(.leading, 10)
            }
            .padding(.vertical, 2)
            .frame(minHeight: 74)
        }
        .frame(height: 74)
        .scrollBounceBehavior(.basedOnSize)
    }

    private var wire: some View { Color.gray.frame(width: 12, height: 1.5) }

    private func port(_ title: String) -> some View {
        Text(title).font(.caption2).foregroundStyle(.secondary)
    }

    private func column(_ group: Range<Int>) -> some View {
        VStack(spacing: 4) {
            ForEach(Array(group), id: \.self) { chip($0) }
        }
        .padding(.horizontal, group.count > 1 ? 5 : 0)
        .overlay {
            if group.count > 1 { RoundedRectangle(cornerRadius: 8).stroke(.gray, lineWidth: 1.5) }
        }
    }

    private func chip(_ index: Int) -> some View {
        let node = nodes[index]
        let chosen = index == min(selection, nodes.count - 1)
        return HStack(spacing: 3) {
            if node.join == .parallel { Image(systemName: "plus") }
            if node.join == .layer { Image(systemName: "square.2.layers.3d") }
            Text(title(index)).lineLimit(1)
            if !node.enabled { Image(systemName: "eye.slash") }
        }
        .font(.caption)
        .padding(.horizontal, 9)
        .frame(height: 30)
        .background(node.cst == nil ? Color.white.opacity(0.13) : .blue.opacity(0.35), in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(chosen ? Color.yellow : .clear, lineWidth: 2))
        .opacity(node.enabled ? 1 : 0.5)
        .contentShape(Rectangle())
        .onTapGesture { selection = index }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("node")
    }

    private func title(_ index: Int) -> String {
        if index == 0 { return "1 Cut" }
        return nodes[index].cst == nil ? "\(index + 1)" : "\(index + 1) CST"
    }

    private var menu: some View {
        Menu {
            Button("Последовательная", systemImage: "arrow.right") { add(.corrector(.serial)) }
            // Рядом с CST параллельная нода получила бы цвет в другой кодировке.
            if current.cst == nil {
                Button("Параллельная", systemImage: "plus") { add(.corrector(.parallel)) }
                Button("Слой", systemImage: "square.2.layers.3d") { add(.corrector(.layer)) }
            }
            Button("CST", systemImage: "arrow.triangle.swap") { add(.cst) }
        } label: {
            Image(systemName: "plus.circle.fill").font(.title2)
        }
        .accessibilityLabel("Добавить ноду")
    }
}

// MARK: - Настройки ноды

struct NodeEditor: View {
    private enum Section: String, CaseIterable, Identifiable {
        case basic = "Основа", wheels = "Круги", node = "Нода"
        var id: String { rawValue }
    }
    private enum Zone: String, CaseIterable, Identifiable {
        case lift = "Lift", gamma = "Gamma", gain = "Gain", offset = "Offset"
        var id: String { rawValue }
        var path: WritableKeyPath<Wheels, Wheel> {
            switch self {
            case .lift: return \.lift
            case .gamma: return \.gamma
            case .gain: return \.gain
            case .offset: return \.offset
            }
        }
    }

    @EnvironmentObject private var store: ProjectStore
    let clip: Clip
    let index: Int
    let select: (Int) -> Void
    @State private var section = Section.basic
    @State private var zone = Zone.lift

    private var node: ColorNode { clip.nodes[index] }

    var body: some View {
        VStack(spacing: 8) {
            if let cst = node.cst {
                ScrollView { transform(cst) }
            } else {
                Picker("Раздел", selection: $section) {
                    ForEach(Section.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                switch section {
                case .basic: ScrollView { basic }.contentMargins(.horizontal, 3, for: .scrollContent)
                case .wheels: wheels
                case .node: ScrollView { settings }.contentMargins(.horizontal, 3, for: .scrollContent)
                }
            }
        }
        .font(.caption)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func change(_ apply: (inout ColorNode) -> Void) {
        store.update(clip.id) { if $0.nodes.indices.contains(index) { apply(&$0.nodes[index]) } }
    }

    private func edit(_ apply: (inout ColorNode) -> Void) {
        store.checkpoint()
        change(apply)
    }

    private func row(_ title: String, _ key: WritableKeyPath<ColorNode, Double>, _ range: ClosedRange<Double>) -> some View {
        SliderRow(title: title, value: node[keyPath: key], range: range, begin: store.checkpoint) { value in
            change { $0[keyPath: key] = value }
        }
    }

    // MARK: Основа

    private var basic: some View {
        VStack {
            row("Экспозиция", \.exposure, -4...4)
            row("Контраст", \.contrast, 0.5...2)
            row("Насыщенность", \.saturation, 0...2)
            row("Температура", \.temperature, -1...1)
            row("Оттенок", \.tint, -1...1)
        }
    }

    // MARK: Круги

    private var wheels: some View {
        let path = zone.path
        let value = node.wheels[keyPath: path]
        return VStack(spacing: 8) {
            Picker("Зона", selection: $zone) {
                ForEach(Zone.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            HStack(spacing: 14) {
                WheelPad(value: value, begin: store.checkpoint) { x, y in
                    change { $0.wheels[keyPath: path].x = x; $0.wheels[keyPath: path].y = y }
                }
                .id(zone)
                VStack(alignment: .leading) {
                    Text("Уровень \(String(format: "%+.2f", value.master))").monospacedDigit()
                    Slider(value: Binding(get: { value.master }, set: { new in
                        change { $0.wheels[keyPath: path].master = new }
                    }), in: -1...1, onEditingChanged: { if $0 { store.checkpoint() } })
                    .accessibilityIdentifier("Уровень")
                    Button("Сбросить \(zone.rawValue)") { edit { $0.wheels[keyPath: path] = Wheel() } }
                        .disabled(value == Wheel())
                }
            }
        }
    }

    // MARK: Нода

    private var settings: some View {
        VStack(spacing: 10) {
            Toggle("Включена", isOn: Binding(get: { node.enabled }, set: { value in edit { $0.enabled = value } }))
            row("Сила", \.strength, 0...1)
            if index > 0 {
                Picker("Соединение", selection: Binding(get: { node.join }, set: { value in edit { $0.join = value } })) {
                    ForEach(Join.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
            }
            HStack {
                Button("Сбросить цвет") {
                    edit { $0 = ColorNode(join: $0.join, enabled: $0.enabled, strength: $0.strength) }
                }
                Spacer()
                if index > 0 { deleteButton }
            }
        }
    }

    private var deleteButton: some View {
        Button("Удалить ноду", role: .destructive) {
            store.checkpoint()
            select(index - 1)
            store.update(clip.id) { $0.nodes.removeNode(at: index) }
        }
    }

    // MARK: CST

    private func transform(_ cst: CST) -> some View {
        VStack(spacing: 6) {
            encodingRow("Вход", cst.input) { value in edit { $0.cst?.input = value } }
            encodingRow("Выход", cst.output) { value in edit { $0.cst?.output = value } }
            Toggle("Сжимать яркие места", isOn: Binding(get: { cst.toneMap }, set: { value in edit { $0.cst?.toneMap = value } }))
            Toggle("Вписывать цвета в охват", isOn: Binding(get: { cst.fitGamut }, set: { value in edit { $0.cst?.fitGamut = value } }))
            HStack {
                Toggle("Включена", isOn: Binding(get: { node.enabled }, set: { value in edit { $0.enabled = value } }))
                    .fixedSize()
                Spacer()
                deleteButton
            }
        }
        .padding(.horizontal, 3)
    }

    private func encodingRow(_ title: String, _ value: Encoding, _ apply: @escaping (Encoding) -> Void) -> some View {
        HStack(spacing: 4) {
            Text(title).frame(width: 44, alignment: .leading)
            Picker("\(title): пространство", selection: Binding(get: { value.gamut }, set: { apply(Encoding(gamut: $0, curve: value.curve)) })) {
                ForEach(Gamut.allCases) { Text($0.title).tag($0) }
            }
            .frame(maxWidth: .infinity)
            Picker("\(title): гамма", selection: Binding(get: { value.curve }, set: { apply(Encoding(gamut: value.gamut, curve: $0)) })) {
                ForEach(Curve.allCases) { Text($0.title).tag($0) }
            }
            .frame(maxWidth: .infinity)
        }
    }
}

/// Цветовой круг. Палец двигает точку от её текущего места вдвое медленнее, чтобы попадать точнее.
private struct WheelPad: View {
    let value: Wheel
    let begin: @MainActor () -> Void
    let change: @MainActor (Double, Double) -> Void
    @State private var base: (x: Double, y: Double)?
    @GestureState private var dragging = false

    private let size: CGFloat = 112

    var body: some View {
        ZStack {
            Circle().stroke(ring, lineWidth: 6)
            Circle().fill(.white.opacity(0.06)).padding(6)
            Path { path in
                path.move(to: CGPoint(x: size / 2, y: 12)); path.addLine(to: CGPoint(x: size / 2, y: size - 12))
                path.move(to: CGPoint(x: 12, y: size / 2)); path.addLine(to: CGPoint(x: size - 12, y: size / 2))
            }
            .stroke(.white.opacity(0.15), lineWidth: 1)
            Circle()
                .fill(.white)
                .frame(width: 14, height: 14)
                .offset(x: CGFloat(value.x) * radius, y: CGFloat(-value.y) * radius)
        }
        .frame(width: size, height: size)
        .contentShape(Circle())
        .gesture(
            DragGesture(minimumDistance: 1)
                .updating($dragging) { _, active, _ in active = true }
                .onChanged { drag in
                    if base == nil {
                        begin()
                        base = (value.x, value.y)
                    }
                    guard let base else { return }
                    var x = base.x + Double(drag.translation.width / radius) / 2
                    var y = base.y - Double(drag.translation.height / radius) / 2
                    let length = max(1, (x * x + y * y).squareRoot())
                    x /= length
                    y /= length
                    change(x, y)
                }
        )
        .onChange(of: dragging) { _, active in if !active { base = nil } }
        .accessibilityElement()
        .accessibilityLabel("Цветовой круг")
        .accessibilityValue(String(format: "%.2f, %.2f", value.x, value.y))
    }

    private var radius: CGFloat { size / 2 - 10 }

    /// Красный вверху, зелёный слева внизу, синий справа внизу — как в Wheel.channels.
    private var ring: AngularGradient {
        let colors = stride(from: 0, through: 360, by: 30).map { angle in
            Color(hue: Double((630 - angle) % 360) / 360, saturation: 0.85, brightness: 0.9)
        }
        return AngularGradient(colors: colors, center: .center)
    }
}
