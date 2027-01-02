import AVFoundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Что можно сделать с выбранным элементом. Нажатие поднимает панель поверх дорожек.
enum EditTool: String, Identifiable {
    case speed, volume, motion, transition, fades, plugins, frame, text, place, music

    var id: String { rawValue }
    var title: String {
        switch self {
        case .speed: return "Скорость"
        case .volume: return "Громкость"
        case .motion: return "Движение"
        case .transition: return "Переход"
        case .fades: return "Плавность"
        case .plugins: return "Плагины"
        case .frame: return "Кадр"
        case .text: return "Текст"
        case .place: return "Размер"
        case .music: return "Звук"
        }
    }
    var icon: String {
        switch self {
        case .speed: return "gauge.with.dots.needle.67percent"
        case .volume: return "speaker.wave.2"
        case .motion: return "move.3d"
        case .transition: return "rectangle.righthalf.inset.filled.arrow.right"
        case .fades: return "circle.lefthalf.filled"
        case .plugins: return "puzzlepiece.extension"
        case .frame: return "aspectratio"
        case .text: return "textformat"
        case .place: return "arrow.up.left.and.arrow.down.right"
        case .music: return "slider.horizontal.3"
        }
    }
}

struct EditView: View {
    @EnvironmentObject private var store: ProjectStore
    @EnvironmentObject private var player: PlayerModel
    @State private var selection: EditSelection?
    @State private var tool: EditTool?
    @State private var choosingMusic = false
    @State private var choosingVideo = false
    @State private var captioning = false
    @State private var showsGuides = false
    @State private var pickedVideo: PhotosPickerItem?
    @State private var importing = false
    @State private var dragBase: (x: Double, y: Double)?
    @State private var pinchBase: Double?
    @GestureState private var dragging = false
    @GestureState private var pinching = false
    @FocusState private var typing: Bool

    private var project: Project { store.project }

    /// Высота низа экрана: дорожки, отступ и ряд кнопок. Панель занимает ровно его, поэтому видео не меняет размер.
    private static let tracks: CGFloat = 206
    private static let bar: CGFloat = 54

    var body: some View {
        VStack(spacing: 8) {
            header
            preview
            transport
            ZStack(alignment: .bottom) {
                VStack(spacing: 8) {
                    TrackArea(player: player, selection: $selection, height: Self.tracks, add: add).frame(height: Self.tracks)
                    toolbar.frame(height: Self.bar)
                }
                if let tool, tools.contains(tool) {
                    panel(tool)
                        .frame(height: Self.tracks + Self.bar + 8)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .clipped()
        }
        .padding(.horizontal, 12)
        .padding(.bottom, PageMenu.inset)
        .animation(.snappy(duration: 0.25), value: tool)
        .fileImporter(isPresented: $choosingMusic, allowedContentTypes: [.audio]) { result in
            Task { await addMusic(result) }
        }
        .photosPicker(isPresented: $choosingVideo, selection: $pickedVideo, matching: .videos, preferredItemEncoding: .current)
        .onChange(of: pickedVideo) { _, item in
            if let item { Task { await addOverlay(item) } }
        }
        .onChange(of: selection) { _, _ in
            if let tool, !tools.contains(tool) { self.tool = nil }
        }
    }

    private func add(_ lane: TrackArea.Lane) {
        switch lane {
        case .overlay: choosingVideo = true
        case .text: addText()
        case .music: choosingMusic = true
        }
    }

    // MARK: - Верх

    private var header: some View {
        HStack(spacing: 14) {
            HomeButton()
            Menu {
                Picker("Формат", selection: Binding(get: { project.aspect }, set: { store.setAspect($0) })) {
                    Text("9:16, 1080×1920").tag(Aspect.vertical)
                    Text("16:9, 1920×1080").tag(Aspect.horizontal)
                }
                Picker("Частота", selection: Binding(get: { project.frameRate }, set: { rate in
                    store.edit { $0.frameRate = rate }
                })) {
                    ForEach([24, 30, 60], id: \.self) { Text("\($0) кадров/с").tag($0) }
                }
                Picker("Цвет готового видео", selection: Binding(get: { project.output }, set: { store.setOutput($0) })) {
                    ForEach(Output.allCases) { Text($0.title).tag($0) }
                }
                Toggle("Безопасная зона", isOn: $showsGuides)
            } label: {
                Label("\(project.aspect.rawValue) · \(project.frameRate)\(project.output == .hlg ? " · HDR" : "")", systemImage: "aspectratio")
            }
            .accessibilityIdentifier("format")
            Spacer()
            ExportButton()
        }
        .frame(height: 40)
    }

    private var preview: some View {
        GeometryReader { geometry in
            let frame = AVMakeRect(aspectRatio: project.aspect.renderSize, insideRect: CGRect(origin: .zero, size: geometry.size))
            ZStack(alignment: .topLeading) {
                PlayerSurface(player: player.player)
                if showsGuides {
                    // Места, которые в коротких видео обычно закрыты кнопками и подписью.
                    Rectangle()
                        .stroke(.white.opacity(0.7), style: StrokeStyle(lineWidth: 1, dash: [5]))
                        .frame(width: frame.width * 0.8, height: frame.height * 0.68)
                        .offset(x: frame.minX + frame.width * 0.05, y: frame.minY + frame.height * 0.12)
                }
            }
            .contentShape(Rectangle())
            .gesture(move(in: frame))
            .simultaneousGesture(pinch)
            // Система может прервать жест без onEnded, например вторым пальцем.
            .onChange(of: dragging) { _, active in if !active { dragBase = nil } }
            .onChange(of: pinching) { _, active in if !active { pinchBase = nil } }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement()
        .accessibilityIdentifier("canvas")
    }

    /// Выбранную надпись или наложение можно двигать пальцем прямо по кадру.
    private func move(in frame: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 3)
            .updating($dragging) { _, active, _ in active = true }
            .onChanged { value in
                guard frame.width > 0, frame.height > 0 else { return }
                let dx = Double(value.translation.width / frame.width)
                let dy = Double(value.translation.height / frame.height)
                if case .text(let id) = selection, let item = project.texts.first(where: { $0.id == id }) {
                    let base = startDrag(item.x, item.y)
                    store.updateText(id) {
                        $0.x = clamp(base.x + dx, 0, 1)
                        $0.y = clamp(base.y + dy, 0, 1)
                    }
                } else if let item = overlayUnderCursor {
                    let now = item.clip.placement(at: project.sourceTime(of: item.clip, at: player.time))
                    let base = startDrag(now.x, now.y)
                    place(item) {
                        $0.x = clamp(base.x + dx, -1, 1)
                        $0.y = clamp(base.y + dy, -1, 1)
                    }
                }
            }
    }

    /// Размер наложения меняется двумя пальцами.
    private var pinch: some Gesture {
        MagnifyGesture()
            .updating($pinching) { _, active, _ in active = true }
            .onChanged { value in
                guard let item = overlayUnderCursor else { return }
                let now = item.clip.placement(at: project.sourceTime(of: item.clip, at: player.time))
                if pinchBase == nil {
                    rememberBeforeGesture()
                    pinchBase = now.scale
                }
                let scale = (pinchBase ?? now.scale) * Double(value.magnification)
                place(item) { $0.scale = clamp(scale, 0.1, 4) }
            }
    }

    /// Выбранное наложение, если курсор стоит на нём: иначе правка не была бы видна.
    private var overlayUnderCursor: Overlay? {
        guard case .overlay(let id) = selection, let item = project.overlays.first(where: { $0.id == id }),
              player.time >= item.start, player.time < item.end else { return nil }
        return item
    }

    private func startDrag(_ x: Double, _ y: Double) -> (x: Double, y: Double) {
        if let dragBase { return dragBase }
        rememberBeforeGesture()
        dragBase = (x, y)
        return (x, y)
    }

    /// Сдвиг и масштаб двумя пальцами — одно действие для отмены.
    private func rememberBeforeGesture() {
        guard dragBase == nil, pinchBase == nil else { return }
        player.player.pause()
        store.checkpoint()
    }

    private func place(_ item: Overlay, _ change: (inout Placement) -> Void) {
        let time = project.sourceTime(of: item.clip, at: player.time)
        store.update(item.id) {
            var placement = $0.placement(at: time)
            change(&placement)
            $0.setPlacement(placement, at: time)
        }
    }

    private var transport: some View {
        HStack(spacing: 0) {
            Button { store.undo() } label: { key("arrow.uturn.backward") }
                .disabled(!store.canUndo)
                .accessibilityLabel("Отменить")
            Spacer()
            time(player.time)
            Button { player.togglePlay(duration: project.duration) } label: { key(player.isPlaying ? "pause.fill" : "play.fill") }
                .disabled(project.clips.isEmpty)
                .accessibilityLabel(player.isPlaying ? "Пауза" : "Играть")
            time(project.duration)
            Spacer()
            Button { split() } label: { key("scissors") }
                .disabled(project.clips.isEmpty)
                .accessibilityLabel("Разрезать")
            Button(role: .destructive) { deleteSelection() } label: { key("trash") }
                .disabled(selection == nil)
                .accessibilityLabel("Удалить")
        }
        .font(.callout)
    }

    private func key(_ icon: String) -> some View {
        Image(systemName: icon).frame(width: 44, height: 28).contentShape(Rectangle())
    }

    /// Мелко: главное здесь линейка под ним, по ней водят пальцем.
    private func time(_ value: Int64) -> some View {
        Text(timeLabel(value)).font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary)
    }

    /// Режется выбранное наложение, без него — основная дорожка.
    private func split() {
        if case .overlay(let id) = selection {
            store.split(id, at: player.time)
        } else {
            store.split(at: player.time)
        }
    }

    // MARK: - Кнопки снизу

    /// Инструменты выбранного элемента.
    private var tools: [EditTool] {
        switch selection {
        case .clip: return [.speed, .plugins, .transition, .motion, .volume, .frame]
        case .overlay: return [.speed, .plugins, .fades, .motion, .volume, .frame]
        case .text: return [.text, .place]
        case .music: return [.music]
        case nil: return []
        }
    }

    private var toolbar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                if selection == nil {
                    if importing { ProgressView().frame(width: 72) } else {
                        toolButton("Видео", "pip") { choosingVideo = true }
                    }
                    toolButton("Текст", "textformat") { addText() }
                    toolButton("Музыка", "music.note") { choosingMusic = true }
                    captions
                } else {
                    Button { selection = nil } label: {
                        Image(systemName: "chevron.left").frame(width: 34, height: Self.bar).contentShape(Rectangle())
                    }
                    .accessibilityLabel("Снять выделение")
                    ForEach(tools) { item in
                        toolButton(item.title, item.icon) { tool = item }
                    }
                }
            }
            .frame(minWidth: 372, alignment: selection == nil ? .center : .leading)
        }
        .disabled(project.clips.isEmpty)
    }

    private func toolButton(_ title: String, _ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { toolLabel(title, icon) }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
    }

    private func toolLabel(_ title: String, _ icon: String) -> some View {
        VStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: 20)).frame(height: 24)
            Text(title).font(.caption2).lineLimit(1).fixedSize()
        }
        .frame(minWidth: 72)
        .frame(height: Self.bar)
        .contentShape(Rectangle())
    }

    @ViewBuilder private var captions: some View {
        if captioning {
            ProgressView().frame(width: 72)
        } else {
            Menu {
                Button("Русский") { makeCaptions("ru-RU") }
                Button("English") { makeCaptions("en-US") }
                Button("Türkçe") { makeCaptions("tr-TR") }
            } label: { toolLabel("Субтитры", "captions.bubble") }
                .buttonStyle(.plain)
                .accessibilityLabel("Субтитры")
        }
    }

    // MARK: - Добавление

    private func addOverlay(_ item: PhotosPickerItem) async {
        importing = true
        defer { importing = false; pickedVideo = nil }
        let target = store.currentID
        do {
            guard let movie = try await item.loadTransferable(type: MovieFile.self) else { throw EditorError.noVideo }
            let clip = try await movie.makeClip()
            let place = player.time
            var added: Overlay?
            store.edit(in: target) { project in
                let overlay = project.makeOverlay(clip, at: target == store.currentID ? place : 0)
                project.overlays.append(overlay)
                added = overlay
            }
            guard let overlay = added, target == store.currentID else { return }
            selection = .overlay(overlay.id)
            if !player.isPlaying { player.seek(overlay.start) }
        } catch {
            store.errorMessage = "Видео не добавлено: \(error.localizedDescription)"
        }
    }

    private func addText() {
        let start = min(player.time, max(0, project.duration - ticksPerSecond))
        let item = TextItem(text: "Текст", start: start, duration: min(3 * ticksPerSecond, max(ticksPerSecond, project.duration - start)))
        store.edit { $0.texts.append(item) }
        selection = .text(item.id)
        tool = .text
        // Надпись проявляется плавно: ставим курсор туда, где она уже видна.
        if !player.isPlaying { player.seek(start + ticksPerSecond / 4) }
    }

    private func addMusic(_ result: Result<URL, Error>) async {
        let target = store.currentID
        do {
            var item = try await MusicItem.imported(from: result.get(), at: min(player.time, max(0, project.duration - ticksPerSecond)))
            store.edit(in: target) { project in
                // Песня обычно длиннее видео: сразу обрезаем её по концу.
                item.outPoint = min(item.outPoint, max(ticksPerSecond, project.duration - item.start))
                project.music.append(item)
            }
            if target == store.currentID { selection = .music(item.id) }
        } catch {
            store.errorMessage = "Музыка не добавлена: \(error.localizedDescription)"
        }
    }

    private func makeCaptions(_ language: String) {
        let snapshot = project
        let target = store.currentID
        captioning = true
        Task {
            defer { captioning = false }
            do {
                let lines = try await Captioner.captions(for: snapshot, locale: Locale(identifier: language))
                if lines.isEmpty { throw EditorError.speech("речь не найдена.") }
                store.edit(in: target) { project in
                    project.texts.removeAll(where: \.isSubtitle)
                    project.texts.append(contentsOf: lines)
                }
            } catch {
                store.errorMessage = error.localizedDescription
            }
        }
    }

    private func deleteSelection() {
        switch selection {
        case .clip(let id), .overlay(let id): store.delete(id)
        case .text(let id): store.edit { $0.texts.removeAll { $0.id == id } }
        case .music(let id): store.edit { $0.music.removeAll { $0.id == id } }
        case nil: return
        }
        selection = nil
        typing = false
    }

    // MARK: - Панель инструмента

    private func panel(_ tool: EditTool) -> some View {
        VStack(spacing: 8) {
            HStack {
                Text(tool.title).font(.subheadline.weight(.semibold))
                Spacer()
                Button {
                    typing = false
                    self.tool = nil
                } label: {
                    Image(systemName: "chevron.down.circle.fill").font(.title2).foregroundStyle(.secondary)
                }
                .accessibilityLabel("Закрыть панель")
            }
            controls(tool).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .background(Color(white: 0.11), in: UnevenRoundedRectangle(topLeadingRadius: 18, topTrailingRadius: 18))
        .background(.black)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("panel")
    }

    @ViewBuilder private func controls(_ tool: EditTool) -> some View {
        if case .clip(let id) = selection, let clip = project.clips.first(where: { $0.id == id }) {
            ClipPanel(tool: tool, clip: clip)
        } else if case .overlay(let id) = selection, let item = project.overlays.first(where: { $0.id == id }) {
            ClipPanel(tool: tool, clip: item.clip, overlay: item)
        } else if case .text(let id) = selection, let item = project.texts.first(where: { $0.id == id }) {
            TextPanel(tool: tool, item: item, typing: $typing)
        } else if case .music(let id) = selection, let item = project.music.first(where: { $0.id == id }) {
            MusicPanel(item: item)
        }
    }
}
