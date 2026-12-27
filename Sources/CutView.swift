import AVFoundation
import PhotosUI
import SwiftUI

private enum Panel: String, CaseIterable, Identifiable {
    case trim = "Обрезка"
    case color = "Цвет"
    case markers = "Маркеры"
    var id: String { rawValue }
}

struct CutView: View {
    @EnvironmentObject private var store: ProjectStore
    @StateObject private var player = PlayerModel()
    @StateObject private var exporter = Exporter()
    @State private var picked: [PhotosPickerItem] = []
    @State private var selection: Clip.ID?
    @State private var panel = Panel.trim
    @State private var importing = false
    @State private var newMarker = ""

    private var selected: Clip? { store.project.clips.first { $0.id == selection } }

    var body: some View {
        VStack(spacing: 8) {
            header
            preview
            scrubber
            timeline
            editor.frame(height: 190)
            actions
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .onAppear {
            if selection == nil { selection = store.project.clips.first?.id }
            reload()
        }
        .onChange(of: store.project) { _, _ in reload() }
        .onChange(of: picked) { _, items in
            if !items.isEmpty { Task { await importItems(items) } }
        }
        .alert("Kadr", isPresented: Binding(
            get: { store.errorMessage != nil || exporter.message != nil },
            set: { if !$0 { store.errorMessage = nil; exporter.message = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(store.errorMessage ?? exporter.message ?? "")
        }
    }

    private func reload() {
        player.load(store.project) { store.errorMessage = $0 }
    }

    private func importItems(_ items: [PhotosPickerItem]) async {
        importing = true
        defer { importing = false; picked = [] }
        var clips: [Clip] = []
        for item in items {
            do {
                guard let movie = try await item.loadTransferable(type: MovieFile.self) else { continue }
                clips.append(try await movie.makeClip())
            } catch {
                store.errorMessage = "Не удалось импортировать: \(error.localizedDescription)"
            }
        }
        store.add(clips)
        if selection == nil { selection = clips.first?.id }
    }

    // MARK: - Верх

    private var header: some View {
        HStack {
            Picker("Формат", selection: Binding(get: { store.project.aspect }, set: { store.setAspect($0) })) {
                ForEach(Aspect.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .frame(width: 130)
            Spacer()
            if let progress = exporter.progress {
                ProgressView(value: progress).frame(width: 90)
            } else {
                Button("Экспорт") {
                    player.player.pause()
                    let project = store.project
                    Task { await exporter.export(project) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(store.project.clips.isEmpty)
            }
        }
    }

    private var preview: some View {
        ZStack(alignment: .top) {
            PlayerSurface(player: player.player)
            VStack(spacing: 4) {
                ForEach(activeMarkers) { marker in
                    Text(marker.text)
                        .font(.footnote.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.yellow, in: Capsule())
                        .foregroundStyle(.black)
                }
            }
            .padding(.top, 8)
            if store.project.clips.isEmpty {
                Text("Нажмите «+», чтобы добавить видео")
                    .foregroundStyle(.secondary)
                    .frame(maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Маркер виден две секунды начиная со своего времени.
    private var activeMarkers: [Marker] {
        guard let (index, offset) = store.project.locate(player.time) else { return [] }
        let clip = store.project.clips[index]
        let source = clip.inPoint + offset
        return clip.markers.filter { source >= $0.time && source < $0.time + 2 * ticksPerSecond }
    }

    private var scrubber: some View {
        HStack {
            Text(label(player.time))
            Slider(
                value: Binding(get: { seconds(player.time) }, set: { player.seek(ticks($0)) }),
                in: 0...max(seconds(store.project.duration), 0.1),
                onEditingChanged: { player.setScrubbing($0) })
                .accessibilityIdentifier("scrubber")
            Text(label(store.project.duration))
                .foregroundStyle(store.project.duration > 60 * ticksPerSecond ? Color.red : Color.primary)
        }
        .font(.caption.monospacedDigit())
    }

    // MARK: - Таймлайн

    private var timeline: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 3) {
                ForEach(store.project.clips) { clip in
                    ClipTile(clip: clip, selected: clip.id == selection)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("clip")
                        .onTapGesture {
                            selection = clip.id
                            if let index = store.project.clips.firstIndex(of: clip) {
                                player.seek(store.project.start(of: index))
                            }
                        }
                        .draggable(clip.id.uuidString)
                        .dropDestination(for: String.self) { ids, _ in
                            guard let id = ids.first.flatMap(UUID.init(uuidString:)) else { return false }
                            store.move(id, to: clip.id)
                            return true
                        }
                }
            }
        }
        .frame(height: 60)
    }

    // MARK: - Панели

    private var editor: some View {
        VStack(spacing: 8) {
            Picker("Панель", selection: $panel) {
                ForEach(Panel.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            if let clip = selected {
                ScrollView {
                    switch panel {
                    case .trim: trimPanel(clip)
                    case .color: colorPanel(clip)
                    case .markers: markerPanel(clip)
                    }
                }
            } else {
                Text("Выберите клип на таймлайне")
                    .foregroundStyle(.secondary)
                    .frame(maxHeight: .infinity)
            }
        }
    }

    private func trimPanel(_ clip: Clip) -> some View {
        VStack {
            trimSlider("Начало", clip: clip, isStart: true)
            trimSlider("Конец", clip: clip, isStart: false)
            Toggle("Заполнить кадр (обрезать края)", isOn: Binding(
                get: { clip.fill },
                set: { value in
                    store.checkpoint()
                    store.update(clip.id) { $0.fill = value }
                }))
        }
        .font(.caption)
    }

    private func trimSlider(_ title: String, clip: Clip, isStart: Bool) -> some View {
        let value = isStart ? clip.inPoint : clip.outPoint
        return HStack {
            Text(title).frame(width: 56, alignment: .leading)
            Slider(
                value: Binding(
                    get: { seconds(value) },
                    set: { newValue in
                        store.update(clip.id) {
                            if isStart {
                                $0.inPoint = max(0, min(ticks(newValue), $0.outPoint - ProjectStore.minClip))
                            } else {
                                $0.outPoint = min($0.sourceDuration, max(ticks(newValue), $0.inPoint + ProjectStore.minClip))
                            }
                        }
                    }),
                in: 0...max(seconds(clip.sourceDuration), 0.1),
                onEditingChanged: { editing in
                    if editing {
                        store.checkpoint()
                        player.player.pause()
                    } else if let index = store.project.clips.firstIndex(where: { $0.id == clip.id }) {
                        // Показать новую границу клипа.
                        let start = store.project.start(of: index)
                        let length = store.project.clips[index].duration
                        player.seek(isStart ? start : start + length - ticksPerSecond / 30)
                    }
                })
            Text(label(value)).monospacedDigit().frame(width: 52, alignment: .trailing)
        }
    }

    private func colorPanel(_ clip: Clip) -> some View {
        VStack {
            colorSlider("Экспозиция", clip, \.exposure, -2...2)
            colorSlider("Контраст", clip, \.contrast, 0.5...1.5)
            colorSlider("Насыщенность", clip, \.saturation, 0...2)
            colorSlider("Температура", clip, \.temperature, -1...1)
            Button("Сбросить цвет") {
                store.checkpoint()
                store.update(clip.id) { $0.nodes[0] = ColorNode() }
            }
        }
        .font(.caption)
    }

    private func colorSlider(_ title: String, _ clip: Clip, _ key: WritableKeyPath<ColorNode, Double>,
                             _ range: ClosedRange<Double>) -> some View {
        HStack {
            Text(title).frame(width: 92, alignment: .leading)
            Slider(
                value: Binding(
                    get: { clip.nodes.first?[keyPath: key] ?? ColorNode()[keyPath: key] },
                    set: { value in store.update(clip.id) { $0.nodes[0][keyPath: key] = value } }),
                in: range,
                onEditingChanged: { if $0 { store.checkpoint() } })
        }
    }

    private func markerPanel(_ clip: Clip) -> some View {
        VStack(alignment: .leading) {
            HStack {
                TextField("Комментарий в позиции курсора", text: $newMarker)
                    .textFieldStyle(.roundedBorder)
                Button("Добавить") { addMarker() }
                    .disabled(newMarker.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            ForEach(clip.markers.sorted { $0.time < $1.time }) { marker in
                HStack {
                    Text(label(marker.time)).monospacedDigit().foregroundStyle(.secondary)
                    Text(marker.text)
                    Spacer()
                    Button(role: .destructive) {
                        store.checkpoint()
                        store.update(clip.id) { $0.markers.removeAll { $0.id == marker.id } }
                    } label: { Image(systemName: "trash") }
                }
            }
        }
        .font(.caption)
    }

    private func addMarker() {
        guard let (index, offset) = store.project.locate(player.time) else { return }
        let clip = store.project.clips[index]
        let marker = Marker(time: clip.inPoint + offset, text: newMarker)
        store.checkpoint()
        store.update(clip.id) { $0.markers.append(marker) }
        selection = clip.id
        newMarker = ""
    }

    // MARK: - Нижняя панель (для управления одной рукой)

    private var actions: some View {
        HStack {
            PhotosPicker(selection: $picked, selectionBehavior: .ordered, matching: .videos,
                         preferredItemEncoding: .current) {
                if importing { ProgressView() } else { Image(systemName: "plus.circle.fill") }
            }
            .disabled(importing)
            .accessibilityLabel("Добавить видео")
            Spacer()
            Button { store.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                .disabled(!store.canUndo)
                .accessibilityLabel("Отменить")
            Spacer()
            Button { player.togglePlay(duration: store.project.duration) } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
            }
            .disabled(store.project.clips.isEmpty)
            .accessibilityLabel(player.isPlaying ? "Пауза" : "Играть")
            Spacer()
            Button { store.split(at: player.time) } label: { Image(systemName: "scissors") }
                .disabled(store.project.clips.isEmpty)
                .accessibilityLabel("Разрезать")
            Spacer()
            Button(role: .destructive) {
                if let id = selection { store.delete(id); selection = nil }
            } label: { Image(systemName: "trash") }
                .disabled(selected == nil)
                .accessibilityLabel("Удалить клип")
        }
        .font(.title)
        .padding(.horizontal, 8)
    }

    private func label(_ time: Int64) -> String {
        let total = seconds(time)
        return String(format: "%d:%04.1f", Int(total) / 60, total.truncatingRemainder(dividingBy: 60))
    }
}
