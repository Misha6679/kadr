import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

struct ColorView: View {
    @EnvironmentObject private var store: ProjectStore
    @EnvironmentObject private var player: PlayerModel
    @State private var selection: Clip.ID?
    @State private var node = 0
    @State private var scopes = false
    @State private var section = NodeSection.basic
    @State private var picking = false
    @State private var matte = false
    @State private var sourceSize = CGSize.zero
    @State private var source = Encoding.video   // кодировка файла выбранного клипа
    @State private var note: String?             // что скопировано или вставлено
    @GestureState private var comparing = false

    private var project: Project { store.project }
    private var clips: [Clip] { project.allClips }
    private var clip: Clip? { clips.first { $0.id == selection } }

    var body: some View {
        VStack(spacing: 8) {
            header
            preview
            scrubber
            strip
            if let clip {
                HStack(spacing: 6) {
                    copyMenu(clip)
                    NodeGraph(nodes: clip.nodes, selection: $node, add: { add($0, to: clip) }, copy: copy)
                }
                NodeEditor(player: player, clip: clip, index: min(node, clip.nodes.count - 1), section: $section,
                           picking: $picking, matte: $matte, select: { node = $0 })
                    .frame(height: 206)
            } else {
                Text("Сначала добавьте видео на странице Cut")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(height: 280)
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, PageMenu.inset)
        .overlay(alignment: .top) {
            if let note {
                Text(note).font(.footnote.weight(.semibold)).padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.top, 50)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: note)
        .task(id: note) {
            guard note != nil else { return }
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            if !Task.isCancelled { note = nil }
        }
        .onAppear { if clip == nil { selectUnderCursor() } }
        .onChange(of: clips.map(\.id)) { _, _ in if clip == nil { selectUnderCursor() } }
        .task(id: clip?.fileName) {
            guard let clip else { return }
            source = (try? await Encoding.of(clip.url)) ?? .video
            guard let track = try? await AVURLAsset(url: clip.url).loadTracks(withMediaType: .video).first,
                  let (size, transform) = try? await track.load(.naturalSize, .preferredTransform) else { return }
            let turned = CGRect(origin: .zero, size: size).applying(transform)
            sourceSize = CGSize(width: abs(turned.width), height: abs(turned.height))
        }
        .onChange(of: "\(node) \(section.rawValue) \(selection?.uuidString ?? "")") { _, _ in
            picking = false
            matte = false
        }
        .onChange(of: [comparing, picking, matte]) { _, _ in refresh() }
        .onDisappear {
            guard player.adjust != nil else { return }
            picking = false
            matte = false
            player.adjust = nil
            player.load(project) { store.errorMessage = $0 }
        }
    }

    private func selectUnderCursor() {
        node = 0
        selection = project.locate(player.time).map { project.clips[$0.index].id }
    }

    // MARK: - Верх

    private var header: some View {
        HStack {
            HomeButton().padding(.trailing, 12)
            Button { store.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                .disabled(!store.canUndo)
                .accessibilityLabel("Отменить")
            Button {
                scopes.toggle()
                // Скоп считает по кадрам предпросмотра: на паузе просим нарисовать кадр ещё раз.
                if scopes { refresh() }
            } label: { Image(systemName: "waveform.path.ecg.rectangle") }
                .foregroundStyle(scopes ? Color.yellow : .accentColor)
                .accessibilityLabel("Скопы")
                .padding(.leading, 12)
            Spacer()
            Text(comparing ? "До" : "Без коррекции")
                .font(.footnote.weight(.semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(comparing ? Color.yellow.opacity(0.35) : .white.opacity(0.1), in: Capsule())
                .contentShape(Capsule())
                .gesture(DragGesture(minimumDistance: 0).updating($comparing) { _, active, _ in active = true })
                .accessibilityAddTraits(.isButton)
                .accessibilityHint("Удерживайте, чтобы увидеть клип без коррекции")
            Spacer()
            ExportButton()
        }
        .frame(height: 40)
    }

    private var preview: some View {
        let layout = project.aspect == .vertical ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(spacing: 8))
        return layout {
            PlayerSurface(player: player.player)
                .overlay { tools }
            if scopes { ScopeView(vertical: project.aspect == .vertical) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Форма маски или пипетка поверх картинки.
    @ViewBuilder private var tools: some View {
        if let clip, section == .mask, node < clip.nodes.count {
            if picking {
                GeometryReader { geometry in
                    let frame = AVMakeRect(aspectRatio: project.aspect.renderSize, insideRect: CGRect(origin: .zero, size: geometry.size))
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { place in
                            pick(Double((place.x - frame.minX) / frame.width), Double((place.y - frame.minY) / frame.height), clip)
                        }
                }
                .accessibilityElement()
                .accessibilityLabel("Выбор цвета")
            } else if let window = clip.nodes[node].mask.window, sourceSize != .zero {
                MaskOverlay(clip: clip, index: node, window: window, source: sourceSize)
            }
        }
    }

    private func pick(_ x: Double, _ y: Double, _ clip: Clip) {
        guard (0...1).contains(x), (0...1).contains(y), let color = ScopeFeed.shared.color(x: x, y: y) else { return }
        store.checkpoint()
        store.update(clip.id) { $0.nodes[node].mask.qualifier = .around(red: color.x, green: color.y, blue: color.z) }
        picking = false
        matte = true   // сразу видно, что выбралось
    }

    /// Показывает клип «до» (коррекции выключены, перевод цвета остаётся), вход ноды для пипетки или её маску.
    private func refresh() {
        ScopeFeed.shared.keepFrames(picking)
        if let selection, comparing || picking || matte {
            let before = comparing, input = picking, chosen = node
            player.adjust = { project in
                var shown = project
                // Пипетке и маске нужны сами числа ноды, без перевода в HDR.
                if !before { shown.output = .sdr }
                shown.update(selection) { clip in
                    if before {
                        for index in clip.nodes.indices where clip.nodes[index].cst == nil { clip.nodes[index].enabled = false }
                    } else if input {
                        for index in clip.nodes.indices where index >= chosen { clip.nodes[index].enabled = false }
                        clip.effects = Effects()
                    } else if clip.nodes.indices.contains(chosen) {
                        clip.nodes[chosen].showsMask = true
                    }
                }
                return shown
            }
        } else {
            player.adjust = nil
        }
        player.load(project) { store.errorMessage = $0 }
    }

    private var scrubber: some View {
        HStack {
            Button { player.togglePlay(duration: project.duration) } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
            }
            .disabled(project.clips.isEmpty)
            .accessibilityLabel(player.isPlaying ? "Пауза" : "Играть")
            ScrubBar(selected: selection)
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
                        .contextMenu {
                            Button("Скопировать цвет", systemImage: "doc.on.doc") { copyGraph(of: item) }
                            if let copied = store.copiedNodes {
                                Button("Вставить сюда: \(copied.title)", systemImage: "doc.on.clipboard") {
                                    choose(item)
                                    paste(copied, into: item)
                                }
                            }
                        }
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

    // MARK: - Копирование

    private func copyMenu(_ clip: Clip) -> some View {
        Menu {
            Section("Скопировать") {
                Button("Ноду \(shownNode(clip) + 1)", systemImage: "doc.on.doc") { copy(shownNode(clip)) }
                Button("Все ноды клипа", systemImage: "square.on.square") { copyGraph(of: clip) }
            }
            if let copied = store.copiedNodes {
                Section("Вставить: \(copied.title)") {
                    Button(copied.whole ? "В этот клип" : "В ноду \(shownNode(clip) + 1)", systemImage: "doc.on.clipboard") {
                        paste(copied, into: clip)
                    }
                    Button("Во все клипы сразу", systemImage: "square.stack.3d.down.right") { pasteEverywhere(copied, clip) }
                }
            }
            if let previous = project.previousClip(clip.id) {
                Section {
                    Button("Взять цвет предыдущего клипа", systemImage: "arrow.left.to.line") {
                        paste(CopiedNodes(graph: previous.nodes), into: clip)
                    }
                }
            }
        } label: {
            Image(systemName: "doc.on.doc").font(.title3).frame(width: 34, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel("Копировать и вставить цвет")
    }

    private func shownNode(_ clip: Clip) -> Int { min(node, clip.nodes.count - 1) }

    private func copy(_ index: Int) {
        guard let clip, clip.nodes.indices.contains(index) else { return }
        store.copiedNodes = CopiedNodes(node: clip.nodes[index])
        note = "Нода \(index + 1) скопирована"
    }

    private func copyGraph(of clip: Clip) {
        store.copiedNodes = CopiedNodes(graph: clip.nodes)
        note = clip.nodes.count == 1 ? "Цвет клипа скопирован" : "Скопированы все ноды: \(clip.nodes.count)"
    }

    private func paste(_ copied: CopiedNodes, into clip: Clip) {
        let place = clip.id == selection ? shownNode(clip) : 0
        var shown = place
        store.editIfChanged { shown = $0.paste(copied, into: clip.id, at: place) }
        node = shown
        note = "Вставлено"
    }

    private func pasteEverywhere(_ copied: CopiedNodes, _ clip: Clip) {
        let place = shownNode(clip)
        store.editIfChanged { $0.pasteEverywhere(copied, at: place) }
        if let count = self.clip?.nodes.count { node = min(node, count - 1) }
        note = "Вставлено во все клипы: \(clips.count)"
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
            new.cst = CST(input: source, output: source.curve.peak > 1 ? project.output.encoding : .video)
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
    let copy: (Int) -> Void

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
            .frame(minHeight: 78)
        }
        .frame(height: 78)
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
        .padding(group.count > 1 ? 4 : 0)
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
        .contextMenu { Button("Скопировать ноду", systemImage: "doc.on.doc") { copy(index) } }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("node")
    }

    private func title(_ index: Int) -> String {
        nodes[index].cst == nil ? "\(index + 1)" : "\(index + 1) CST"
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

enum NodeSection: String, CaseIterable, Identifiable {
    case basic = "Основа", wheels = "Круги", curves = "Кривые", lut = "LUT", mask = "Маска", node = "Нода"
    var id: String { rawValue }
}

struct NodeEditor: View {
    private enum Channel: String, CaseIterable, Identifiable {
        case master = "Общая", red = "Красный", green = "Зелёный", blue = "Синий"
        var id: String { rawValue }
        var path: WritableKeyPath<Curves, ToneCurve> {
            switch self {
            case .master: return \.master
            case .red: return \.red
            case .green: return \.green
            case .blue: return \.blue
            }
        }
        var color: Color {
            switch self {
            case .master: return .white
            case .red: return .red
            case .green: return .green
            case .blue: return .blue
            }
        }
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
    let player: PlayerModel   // без наблюдения
    let clip: Clip
    let index: Int
    @Binding var section: NodeSection
    @Binding var picking: Bool
    @Binding var matte: Bool
    let select: (Int) -> Void
    @State private var zone = Zone.lift
    @State private var channel = Channel.master
    @State private var choosingLut = false
    @State private var loadingLut = false

    private var node: ColorNode { clip.nodes[index] }

    var body: some View {
        VStack(spacing: 8) {
            if let cst = node.cst {
                ScrollView { transform(cst) }
            } else {
                Picker("Раздел", selection: $section) {
                    ForEach(NodeSection.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                switch section {
                case .basic: ScrollView { basic }.contentMargins(.horizontal, 3, for: .scrollContent)
                case .wheels: wheels
                case .curves: curves
                case .lut: lut
                case .mask:
                    ScrollView {
                        MaskEditor(player: player, clip: clip, index: index, picking: $picking, matte: $matte)
                    }
                    .contentMargins(.horizontal, 3, for: .scrollContent)
                case .node: ScrollView { settings }.contentMargins(.horizontal, 3, for: .scrollContent)
                }
            }
        }
        .font(.caption)
        .frame(maxHeight: .infinity, alignment: .top)
        .fileImporter(isPresented: $choosingLut, allowedContentTypes: [UTType(filenameExtension: "cube") ?? .data, .data]) { result in
            loadingLut = true
            Task {
                defer { loadingLut = false }
                do {
                    let lut = try await Lut.imported(from: result.get())
                    edit { $0.lut = lut }
                } catch {
                    store.errorMessage = error.localizedDescription
                }
            }
        }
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

    // MARK: Кривые

    private var curves: some View {
        let path = channel.path
        let value = node.curves[keyPath: path]
        return HStack(spacing: 14) {
            CurvePad(curve: value, color: channel.color, begin: store.checkpoint) { new in
                change { $0.curves[keyPath: path] = new }
            }
            .id(channel)
            VStack(alignment: .leading, spacing: 8) {
                Picker("Канал", selection: $channel) { ForEach(Channel.allCases) { Text($0.rawValue).tag($0) } }
                    .labelsHidden()
                Text("Касание ставит точку. Уведите её за край, чтобы убрать.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Button("Сбросить кривую") { edit { $0.curves[keyPath: path] = ToneCurve() } }
                    .disabled(value.isNeutral)
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: LUT

    private var lut: some View {
        VStack(alignment: .leading, spacing: 12) {
            if loadingLut {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Загружаю LUT. Файл из облака сначала скачивается.").foregroundStyle(.secondary)
                }
            } else if let current = node.lut {
                Text(current.title).font(.footnote.weight(.semibold)).lineLimit(1)
                row("Сила", \.strength, 0...1)
                HStack {
                    Button("Заменить") { choosingLut = true }
                    Spacer()
                    Button("Убрать LUT", role: .destructive) { edit { $0.lut = nil } }
                }
            } else {
                Text("Таблица .cube применяется после остальных правок ноды. Для LUT под Log ставьте ноду до CST или вместо неё.")
                    .foregroundStyle(.secondary)
                Button("Выбрать файл .cube") { choosingLut = true }.buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 3)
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

/// Поле кривой: касание ставит точку, палец её двигает.
private struct CurvePad: View {
    let curve: ToneCurve
    let color: Color
    let begin: @MainActor () -> Void
    let change: @MainActor (ToneCurve) -> Void
    @State private var held: Int?
    @GestureState private var dragging = false

    private let size: CGFloat = 158

    var body: some View {
        let function = curve.function
        ZStack {
            Rectangle().fill(.white.opacity(0.06))
            Path { path in
                for step in 1..<4 {
                    let place = size * CGFloat(step) / 4
                    path.move(to: CGPoint(x: place, y: 0)); path.addLine(to: CGPoint(x: place, y: size))
                    path.move(to: CGPoint(x: 0, y: place)); path.addLine(to: CGPoint(x: size, y: place))
                }
                path.move(to: CGPoint(x: 0, y: size)); path.addLine(to: CGPoint(x: size, y: 0))
            }
            .stroke(.white.opacity(0.15), lineWidth: 1)
            Path { path in
                for step in 0...80 {
                    let x = Double(step) / 80
                    let point = spot(x, clamp(function(x), 0, 1))
                    if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
            }
            .stroke(color, lineWidth: 2)
            ForEach(curve.points.indices, id: \.self) { index in
                Circle()
                    .fill(index == held ? Color.yellow : color)
                    .frame(width: 11, height: 11)
                    .position(spot(curve.points[index].x, curve.points[index].y))
            }
        }
        .frame(width: size, height: size)
        .contentShape(Rectangle().inset(by: -10))
        .gesture(
            DragGesture(minimumDistance: 0)
                .updating($dragging) { _, active, _ in active = true }
                .onChanged { drag in move(drag) }
                .onEnded { drag in finish(drag.location) }
        )
        .onChange(of: dragging) { _, active in if !active { held = nil } }
        .accessibilityElement()
        .accessibilityLabel("Кривая")
        .accessibilityValue("Точек: \(curve.points.count)")
    }

    private func spot(_ x: Double, _ y: Double) -> CGPoint {
        let side = Double(size)
        return CGPoint(x: x * side, y: (1 - y) * side)
    }

    private func move(_ drag: DragGesture.Value) {
        var new = curve
        let index: Int
        if let held {
            index = held
        } else {
            begin()
            let start = drag.startLocation
            let near = curve.points.indices.min { distance(start, $0) < distance(start, $1) }
            if let near, distance(start, near) < 22 {
                index = near
            } else {
                index = new.insert(x: clamp(Double(start.x / size), 0, 1), y: clamp(Double(1 - start.y / size), 0, 1))
            }
            held = index
        }
        guard new.points.indices.contains(index) else { return }
        new.move(index, x: Double(drag.location.x / size), y: Double(1 - drag.location.y / size))
        change(new)
    }

    private func finish(_ place: CGPoint) {
        guard let held, !CGRect(x: 0, y: 0, width: size, height: size).insetBy(dx: -28, dy: -28).contains(place) else { return }
        var new = curve
        new.remove(held)
        change(new)
    }

    private func distance(_ place: CGPoint, _ index: Int) -> CGFloat {
        let point = spot(curve.points[index].x, curve.points[index].y)
        return hypot(point.x - place.x, point.y - place.y)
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
                    var x: Double = base.x + Double(drag.translation.width / radius) / 2
                    var y: Double = base.y - Double(drag.translation.height / radius) / 2
                    let length: Double = max(1, hypot(x, y))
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
