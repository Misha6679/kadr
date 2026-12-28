import AVFoundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct EditView: View {
    @EnvironmentObject private var store: ProjectStore
    @EnvironmentObject private var player: PlayerModel
    @State private var selection: EditSelection?
    @State private var choosingMusic = false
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

    var body: some View {
        VStack(spacing: 8) {
            header
            preview
            transport
            if !typing {
                TrackArea(player: player, selection: $selection)
                    .frame(height: project.overlays.isEmpty ? 168 : 188)
            }
            addRow
            inspector.frame(height: 176)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .fileImporter(isPresented: $choosingMusic, allowedContentTypes: [.audio]) { result in
            Task { await addMusic(result) }
        }
        .onChange(of: pickedVideo) { _, item in
            if let item { Task { await addOverlay(item) } }
        }
    }

    // MARK: - Верх

    private var header: some View {
        HStack {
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
        HStack {
            Button { store.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                .disabled(!store.canUndo)
                .accessibilityLabel("Отменить")
            Spacer()
            Text(timeLabel(player.time)).font(.caption.monospacedDigit())
            Button { player.togglePlay(duration: project.duration) } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
            }
            .disabled(project.clips.isEmpty)
            .accessibilityLabel(player.isPlaying ? "Пауза" : "Играть")
            Text(timeLabel(project.duration)).font(.caption.monospacedDigit())
            Spacer()
            Button { split() } label: { Image(systemName: "scissors") }
                .disabled(project.clips.isEmpty)
                .accessibilityLabel("Разрезать")
            Button(role: .destructive) { deleteSelection() } label: { Image(systemName: "trash") }
                .disabled(selection == nil)
                .accessibilityLabel("Удалить")
                .padding(.leading, 12)
        }
        .font(.title3)
    }

    /// Режется выбранное наложение, без него — основная дорожка.
    private func split() {
        if case .overlay(let id) = selection {
            store.splitOverlay(id, at: player.time)
        } else {
            store.split(at: player.time)
        }
    }

    // MARK: - Добавление

    private var addRow: some View {
        HStack(spacing: 6) {
            PhotosPicker(selection: $pickedVideo, matching: .videos, preferredItemEncoding: .current) {
                if importing { ProgressView() } else { addLabel("Видео", "pip") }
            }
            .disabled(importing)
            .accessibilityLabel("Видео поверх видео")
            Button { addText() } label: { addLabel("Текст", "textformat") }
            Button { choosingMusic = true } label: { addLabel("Музыка", "music.note") }
            if captioning {
                ProgressView().padding(.horizontal)
            } else {
                Menu {
                    Button("Русский") { makeCaptions("ru-RU") }
                    Button("English") { makeCaptions("en-US") }
                    Button("Türkçe") { makeCaptions("tr-TR") }
                } label: { addLabel("Субтитры", "captions.bubble") }
            }
        }
        .font(.caption)
        .buttonStyle(.bordered)
        .disabled(project.clips.isEmpty)
    }

    /// Плотнее обычного Label, чтобы четыре кнопки помещались в строку.
    private func addLabel(_ title: String, _ icon: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).accessibilityHidden(true)
            Text(title).lineLimit(1).minimumScaleFactor(0.8)
        }
    }

    private func addOverlay(_ item: PhotosPickerItem) async {
        importing = true
        defer { importing = false; pickedVideo = nil }
        do {
            guard let movie = try await item.loadTransferable(type: MovieFile.self) else { throw EditorError.noVideo }
            let overlay = project.makeOverlay(try await movie.makeClip(), at: player.time)
            store.edit { $0.overlays.append(overlay) }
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
        // Надпись проявляется плавно: ставим курсор туда, где она уже видна.
        if !player.isPlaying { player.seek(start + ticksPerSecond / 4) }
    }

    private func addMusic(_ result: Result<URL, Error>) async {
        do {
            var item = try await MusicItem.imported(from: result.get(), at: min(player.time, max(0, project.duration - ticksPerSecond)))
            // Песня обычно длиннее видео: сразу обрезаем её по концу.
            item.outPoint = min(item.outPoint, max(ticksPerSecond, project.duration - item.start))
            store.edit { $0.music.append(item) }
            selection = .music(item.id)
        } catch {
            store.errorMessage = "Музыка не добавлена: \(error.localizedDescription)"
        }
    }

    private func makeCaptions(_ language: String) {
        let snapshot = project
        captioning = true
        Task {
            defer { captioning = false }
            do {
                let lines = try await Captioner.captions(for: snapshot, locale: Locale(identifier: language))
                if lines.isEmpty { throw EditorError.speech("речь не найдена.") }
                store.edit { project in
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

    // MARK: - Инспектор

    @ViewBuilder private var inspector: some View {
        if case .clip(let id) = selection, let clip = project.clips.first(where: { $0.id == id }) {
            ClipInspector(clip: clip)
        } else if case .overlay(let id) = selection, let item = project.overlays.first(where: { $0.id == id }) {
            ClipInspector(clip: item.clip, overlay: item)
        } else if case .text(let id) = selection, let item = project.texts.first(where: { $0.id == id }) {
            TextInspector(item: item, typing: $typing)
        } else if case .music(let id) = selection, let item = project.music.first(where: { $0.id == id }) {
            MusicInspector(item: item)
        } else {
            Text(project.clips.isEmpty ? "Сначала добавьте видео на странице Cut" : "Выберите клип, наложение, текст или музыку на дорожке")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
