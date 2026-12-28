import Combine
import Foundation

@MainActor
final class ProjectStore: ObservableObject {
    nonisolated static let minClip = ticksPerSecond / 10

    nonisolated static var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    nonisolated static var mediaDirectory: URL {
        let url = documents.appendingPathComponent("Media", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private static var projectURL: URL { documents.appendingPathComponent("project.json") }

    @Published private(set) var project = Project()
    @Published private(set) var canUndo = false
    @Published var errorMessage: String?

    private var history: [Project] = []

    init() {
        guard let data = try? Data(contentsOf: Self.projectURL) else { return }
        do {
            project = try JSONDecoder().decode(Project.self, from: data)
            removeUnusedMedia()
            struct Version: Decodable { let schemaVersion: Int }
            if let version = try? JSONDecoder().decode(Version.self, from: data), version.schemaVersion < 4 {
                Task { await addMissingCST() }
            }
        } catch {
            // Не затираем непрочитанный проект и не трогаем медиафайлы.
            let backup = Self.documents.appendingPathComponent("project-broken-\(Int(Date().timeIntervalSince1970)).json")
            try? FileManager.default.copyItem(at: Self.projectURL, to: backup)
            errorMessage = "Не удалось открыть проект, сохранена копия: \(error.localizedDescription)"
        }
    }

    /// Файлы удаляются только при запуске, чтобы отмена удаления клипа всегда работала.
    private func removeUnusedMedia() {
        // Пока есть копия непрочитанного проекта, медиафайлы могут быть нужны ей.
        let documents = (try? FileManager.default.contentsOfDirectory(atPath: Self.documents.path)) ?? []
        if documents.contains(where: { $0.hasPrefix("project-broken-") }) { return }
        let clips = project.clips + project.overlays.map(\.clip)
        let tables = clips.flatMap(\.nodes).compactMap { $0.lut?.fileName }
        let used = Set(clips.map(\.fileName) + tables + project.music.map(\.fileName))
        let files = (try? FileManager.default.contentsOfDirectory(atPath: Self.mediaDirectory.path)) ?? []
        for file in files where !used.contains(file) {
            try? FileManager.default.removeItem(at: Self.mediaDirectory.appendingPathComponent(file))
        }
    }

    /// До версии 4 систему HDR в SDR переводила незаметно. Теперь это видимая нода, добавляем её в старые проекты.
    private func addMissingCST() async {
        for clip in project.clips + project.overlays.map(\.clip) {
            guard let encoding = try? await Encoding.of(clip.url), encoding != .video else { continue }
            update(clip.id) {
                if !$0.nodes.contains(where: { $0.cst != nil }) { $0.nodes.append(ColorNode(cst: CST(input: encoding))) }
            }
        }
    }

    private func save() {
        do {
            try JSONEncoder().encode(project).write(to: Self.projectURL, options: .atomic)
        } catch {
            errorMessage = "Проект не сохранён: \(error.localizedDescription)"
        }
    }

    /// Запомнить состояние перед изменением (для слайдеров вызывается один раз в начале жеста).
    func checkpoint() {
        history.append(project)
        if history.count > 50 { history.removeFirst() }
        canUndo = true
    }

    func undo() {
        guard let previous = history.popLast() else { return }
        project = previous
        canUndo = !history.isEmpty
        save()
    }

    func setAspect(_ aspect: Aspect) {
        guard aspect != project.aspect else { return }
        checkpoint()
        project.aspect = aspect
        save()
    }

    func setOutput(_ output: Output) {
        guard output != project.output else { return }
        checkpoint()
        project.output = output
        project.clips = project.clips.map(project.matched)
        for index in project.overlays.indices { project.overlays[index].clip = project.matched(project.overlays[index].clip) }
        save()
    }

    func add(_ clips: [Clip]) {
        guard !clips.isEmpty else { return }
        checkpoint()
        project.clips.append(contentsOf: clips.map(project.matched))
        save()
    }

    /// Любое изменение проекта. checkpoint: false — для шагов слайдера и перетаскивания.
    func edit(checkpoint needsCheckpoint: Bool = true, _ change: (inout Project) -> Void) {
        if needsCheckpoint { checkpoint() }
        change(&project)
        save()
    }

    func updateText(_ id: TextItem.ID, _ change: (inout TextItem) -> Void) {
        guard let index = project.texts.firstIndex(where: { $0.id == id }) else { return }
        change(&project.texts[index])
        save()
    }

    func updateMusic(_ id: MusicItem.ID, _ change: (inout MusicItem) -> Void) {
        guard let index = project.music.firstIndex(where: { $0.id == id }) else { return }
        change(&project.music[index])
        save()
    }

    func updateOverlay(_ id: Overlay.ID, _ change: (inout Overlay) -> Void) {
        guard let index = project.overlays.firstIndex(where: { $0.id == id }) else { return }
        change(&project.overlays[index])
        save()
    }

    /// Изменить клип или клип наложения без записи в историю (историю пишет checkpoint).
    func update(_ id: Clip.ID, _ change: (inout Clip) -> Void) {
        project.update(id, change)
        save()
    }

    func delete(_ id: Clip.ID) {
        checkpoint()
        project.clips.removeAll { $0.id == id }
        project.overlays.removeAll { $0.id == id }
        save()
    }

    func move(_ id: Clip.ID, to target: Clip.ID) {
        guard id != target,
              let from = project.clips.firstIndex(where: { $0.id == id }),
              let to = project.clips.firstIndex(where: { $0.id == target }) else { return }
        checkpoint()
        let clip = project.clips.remove(at: from)
        project.clips.insert(clip, at: to)
        save()
    }

    func split(at time: Int64) {
        guard let (index, offset) = project.locate(time),
              let (left, right) = halves(of: project.clips[index], at: offset) else { return }
        checkpoint()
        project.clips.replaceSubrange(index...index, with: [left, right])
        save()
    }

    func splitOverlay(_ id: Overlay.ID, at time: Int64) {
        guard let index = project.overlays.firstIndex(where: { $0.id == id }) else { return }
        let item = project.overlays[index]
        guard time > item.start, time < item.end,
              let (left, right) = halves(of: item.clip, at: time - item.start) else { return }
        checkpoint()
        var first = item, second = item
        first.clip = left
        first.fadeOut = 0
        second.clip = right
        second.start = first.end
        second.fadeIn = 0
        project.overlays.replaceSubrange(index...index, with: [first, second])
        save()
    }

    private func halves(of clip: Clip, at offset: Int64) -> (Clip, Clip)? {
        let cut = clip.sourceTime(at: offset)
        guard cut - clip.inPoint >= Self.minClip, clip.outPoint - cut >= Self.minClip else { return nil }
        var left = clip
        left.outPoint = cut
        left.markers = clip.markers.filter { $0.time < cut }
        var right = clip
        right.id = UUID()
        right.inPoint = cut
        right.transition = nil
        right.markers = clip.markers.filter { $0.time >= cut }
        return (left, right)
    }
}
