import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

struct EditView: View {
    @EnvironmentObject private var store: ProjectStore
    @EnvironmentObject private var player: PlayerModel
    @State private var selection: EditSelection?
    @State private var choosingMusic = false
    @State private var captioning = false
    @State private var showsGuides = false
    @State private var textDrag: CGPoint?
    @FocusState private var typing: Bool

    private var project: Project { store.project }

    var body: some View {
        VStack(spacing: 8) {
            header
            preview
            transport
            if !typing {
                TrackArea(player: player, selection: $selection).frame(height: 168)
            }
            addRow
            inspector.frame(height: 176)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .fileImporter(isPresented: $choosingMusic, allowedContentTypes: [.audio]) { result in
            Task { await addMusic(result) }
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
                Toggle("Безопасная зона", isOn: $showsGuides)
            } label: {
                Label("\(project.aspect.rawValue) · \(project.frameRate)", systemImage: "aspectratio")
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
            .gesture(dragText(in: frame))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Выбранную надпись можно двигать пальцем прямо по кадру.
    private func dragText(in frame: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 3)
            .onChanged { value in
                guard case .text(let id) = selection, let item = project.texts.first(where: { $0.id == id }),
                      frame.width > 0, frame.height > 0 else { return }
                if textDrag == nil {
                    store.checkpoint()
                    textDrag = CGPoint(x: item.x, y: item.y)
                }
                guard let base = textDrag else { return }
                store.updateText(id) {
                    $0.x = clamp(base.x + value.translation.width / frame.width, 0, 1)
                    $0.y = clamp(base.y + value.translation.height / frame.height, 0, 1)
                }
            }
            .onEnded { _ in textDrag = nil }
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
            Button { store.split(at: player.time) } label: { Image(systemName: "scissors") }
                .disabled(project.clips.isEmpty)
                .accessibilityLabel("Разрезать")
            Button(role: .destructive) { deleteSelection() } label: { Image(systemName: "trash") }
                .disabled(selection == nil)
                .accessibilityLabel("Удалить")
                .padding(.leading, 12)
        }
        .font(.title3)
    }

    // MARK: - Добавление

    private var addRow: some View {
        HStack {
            Button { addText() } label: { Label("Текст", systemImage: "textformat") }
            Button { choosingMusic = true } label: { Label("Музыка", systemImage: "music.note") }
            if captioning {
                ProgressView().padding(.horizontal)
            } else {
                Menu {
                    Button("Русский") { makeCaptions("ru-RU") }
                    Button("English") { makeCaptions("en-US") }
                    Button("Türkçe") { makeCaptions("tr-TR") }
                } label: { Label("Субтитры", systemImage: "captions.bubble") }
            }
        }
        .font(.caption)
        .buttonStyle(.bordered)
        .disabled(project.clips.isEmpty)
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
        case .clip(let id): store.delete(id)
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
        } else if case .text(let id) = selection, let item = project.texts.first(where: { $0.id == id }) {
            TextInspector(item: item, typing: $typing)
        } else if case .music(let id) = selection, let item = project.music.first(where: { $0.id == id }) {
            MusicInspector(item: item)
        } else {
            Text(project.clips.isEmpty ? "Сначала добавьте видео на странице Cut" : "Выберите клип, текст или музыку на дорожке")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
