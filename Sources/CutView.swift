import AVFoundation
import PhotosUI
import SwiftUI

/// Быстрый монтаж: большое видео, под ним лента клипов с обрезкой за края.
struct CutView: View {
    @EnvironmentObject private var store: ProjectStore
    @EnvironmentObject private var player: PlayerModel
    @State private var picked: [PhotosPickerItem] = []
    @State private var selection: EditSelection?
    @State private var importing = false
    @State private var showsMarkers = false

    private var selected: Clip? {
        guard case .clip(let id) = selection else { return nil }
        return store.project.clips.first { $0.id == id }
    }

    var body: some View {
        VStack(spacing: 8) {
            header
            preview
            ScrubBar(selected: selected?.id)
            TrackArea(player: player, selection: $selection, videoOnly: true).frame(height: 52)
            actions
        }
        .padding(.horizontal, 12)
        .padding(.bottom, PageMenu.inset)
        .onChange(of: picked) { _, items in
            if !items.isEmpty { Task { await importItems(items) } }
        }
        .sheet(isPresented: $showsMarkers) { MarkerSheet().presentationDetents([.medium, .large]) }
    }

    private func importItems(_ items: [PhotosPickerItem]) async {
        importing = true
        defer { importing = false; picked = [] }
        let target = store.currentID
        var clips: [Clip] = []
        for item in items {
            do {
                guard let movie = try await item.loadTransferable(type: MovieFile.self) else { continue }
                clips.append(try await movie.makeClip())
            } catch {
                store.errorMessage = "Не удалось импортировать: \(error.localizedDescription)"
            }
        }
        store.add(clips, to: target)
    }

    // MARK: - Верх

    private var header: some View {
        HStack(spacing: 14) {
            HomeButton()
            Picker("Формат", selection: Binding(get: { store.project.aspect }, set: { store.setAspect($0) })) {
                ForEach(Aspect.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .frame(width: 130)
            Spacer()
            ExportButton()
        }
        .frame(height: 40)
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
        let source = clip.sourceTime(at: offset)
        return clip.markers.filter { source >= $0.time && source < $0.time + 2 * ticksPerSecond }
    }

    // MARK: - Нижняя панель (для управления одной рукой)

    private var actions: some View {
        HStack(spacing: 0) {
            PhotosPicker(selection: $picked, selectionBehavior: .ordered, matching: .videos,
                         preferredItemEncoding: .current) {
                if importing { ProgressView() } else { Image(systemName: "plus.circle.fill") }
            }
            .disabled(importing)
            .accessibilityLabel("Добавить видео")
            .frame(maxWidth: .infinity)
            button("Отменить", "arrow.uturn.backward") { store.undo() }
                .disabled(!store.canUndo)
            button("Маркеры", "bookmark") {
                player.player.pause()
                showsMarkers = true
            }
            .disabled(store.project.clips.isEmpty)
            button(player.isPlaying ? "Пауза" : "Играть", player.isPlaying ? "pause.fill" : "play.fill") {
                player.togglePlay(duration: store.project.duration)
            }
            .disabled(store.project.clips.isEmpty)
            button("Разрезать", "scissors") { store.split(at: player.time) }
                .disabled(store.project.clips.isEmpty)
            button(selected?.fill == false ? "Заполнить кадр" : "Вписать в кадр",
                   selected?.fill == false ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left") {
                guard let selected else { return }
                store.checkpoint()
                store.update(selected.id) { $0.fill.toggle(); $0.blurredBackground = false }
            }
            .disabled(selected == nil)
            button("Удалить клип", "trash") {
                if let selected { store.delete(selected.id) }
                selection = nil
            }
            .tint(.red)
            .disabled(selected == nil)
        }
        .font(.title2)
        .frame(height: 44)
    }

    private func button(_ title: String, _ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
        }
        .accessibilityLabel(title)
    }
}

/// Маркеры клипа под курсором: добавить в текущей позиции, перейти, удалить.
private struct MarkerSheet: View {
    @EnvironmentObject private var store: ProjectStore
    @EnvironmentObject private var player: PlayerModel
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @FocusState private var typing: Bool

    private var entries: [(clip: Clip, marker: Marker, place: Int64)] {
        store.project.clips.flatMap { clip in
            clip.markers.map { (clip, $0, store.project.start(of: clip.id) + clip.offset(of: $0.time)) }
        }.sorted { $0.place < $1.place }
    }

    var body: some View {
        NavigationStack {
            List {
                HStack {
                    TextField("Комментарий на \(timeLabel(player.time))", text: $text)
                        .focused($typing)
                        .submitLabel(.done)
                        .onSubmit(add)
                    Button("Добавить", action: add)
                        .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                ForEach(entries, id: \.marker.id) { entry in
                    Button {
                        player.seek(entry.place)
                        dismiss()
                    } label: {
                        HStack {
                            Text(timeLabel(entry.place)).monospacedDigit().foregroundStyle(.secondary)
                            Text(entry.marker.text).foregroundStyle(.primary)
                        }
                    }
                    .swipeActions {
                        Button("Удалить", role: .destructive) {
                            store.checkpoint()
                            store.update(entry.clip.id) { $0.markers.removeAll { $0.id == entry.marker.id } }
                        }
                    }
                }
            }
            .navigationTitle("Маркеры")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Готово") { dismiss() } }
        }
        .preferredColorScheme(.dark)
    }

    private func add() {
        let title = text.trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty, let (index, offset) = store.project.locate(player.time) else { return }
        let clip = store.project.clips[index]
        store.checkpoint()
        store.update(clip.id) { $0.markers.append(Marker(time: clip.sourceTime(at: offset), text: title)) }
        text = ""
        typing = false
    }
}
