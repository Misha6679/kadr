import Combine
import Foundation

/// Проект на диске. Название лежит рядом с монтажом, а не внутри него: отмена правки не должна возвращать старое имя.
struct ProjectFile: Codable {
    var id: UUID
    var name: String
    var modified: Date
    var project: Project
}

/// Строка в списке проектов.
struct ProjectInfo: Identifiable, Equatable {
    let id: UUID
    var name: String
    var modified: Date
    var duration: Int64
    var cover: Clip?   // первый клип, его кадр — обложка

    init(_ file: ProjectFile) {
        id = file.id
        name = file.name
        modified = file.modified
        duration = file.project.duration
        cover = file.project.clips.first
    }
}

@MainActor
final class ProjectStore: ObservableObject {
    nonisolated static let minClip = ticksPerSecond / 10

    nonisolated static var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    nonisolated static var mediaDirectory: URL { folder("Media") }
    nonisolated static var projectsDirectory: URL { folder("Projects") }
    /// Единственный проект версии 0.1. Переносится в папку Projects при первом запуске.
    nonisolated static var legacyURL: URL { documents.appendingPathComponent("project.json") }
    private static let currentKey = "currentProject"

    nonisolated static func folder(_ name: String) -> URL {
        let url = documents.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Published private(set) var project = Project()
    @Published private(set) var projects: [ProjectInfo] = []   // сначала недавние
    @Published private(set) var currentID = UUID()
    @Published private(set) var canUndo = false
    @Published var errorMessage: String?
    /// Скопированные ноды, живут до закрытия приложения.
    @Published var copiedNodes: CopiedNodes?

    private var name = ""
    private var history: [Project] = []
    private var deleted: Set<UUID> = []

    init() {
        let old = adoptLegacyProject()
        var files: [ProjectFile] = []
        var broken: [String] = []
        for url in (try? FileManager.default.contentsOfDirectory(at: Self.projectsDirectory, includingPropertiesForKeys: nil)) ?? [] {
            guard url.pathExtension == "json" else { continue }
            do { files.append(try Self.read(url)) } catch { broken.append(url.lastPathComponent) }
        }
        files.sort { $0.modified > $1.modified }
        projects = files.map(ProjectInfo.init)

        let last = UserDefaults.standard.string(forKey: Self.currentKey).flatMap(UUID.init(uuidString:))
        if let file = files.first(where: { $0.id == old?.id }) ?? files.first(where: { $0.id == last }) ?? files.first {
            show(file)
        } else {
            createProject()
        }
        if broken.isEmpty {
            removeUnusedMedia(files.map(\.project))
        } else {
            errorMessage = "Не удалось прочитать проекты: \(broken.count). Их файлы и видео сохранены на телефоне."
        }
        if let old, old.version < 4 { Task { await addMissingCST() } }
    }

    // MARK: - Файлы

    private static func url(_ id: UUID) -> URL { projectsDirectory.appendingPathComponent("\(id.uuidString).json") }

    private static func read(_ url: URL) throws -> ProjectFile {
        try JSONDecoder().decode(ProjectFile.self, from: Data(contentsOf: url))
    }

    private static func write(_ file: ProjectFile) throws {
        try JSONEncoder().encode(file).write(to: url(file.id), options: .atomic)
    }

    /// Переносит проект версии 0.1. Старый файл убирается, только когда новый уже записан.
    private func adoptLegacyProject() -> (id: UUID, version: Int)? {
        guard let data = try? Data(contentsOf: Self.legacyURL) else { return nil }
        let stamp = Int(Date().timeIntervalSince1970)
        func setAside(as name: String) {
            try? FileManager.default.moveItem(at: Self.legacyURL, to: Self.documents.appendingPathComponent("\(name)-\(stamp).json"))
        }
        struct Version: Decodable { let schemaVersion: Int? }
        let project: Project
        let version: Int
        do {
            project = try JSONDecoder().decode(Project.self, from: data)
            version = try JSONDecoder().decode(Version.self, from: data).schemaVersion ?? 1
        } catch {
            setAside(as: "project-broken")
            errorMessage = "Не удалось открыть проект, его файл сохранён: \(error.localizedDescription)"
            return nil
        }
        let date = (try? FileManager.default.attributesOfItem(atPath: Self.legacyURL.path))?[.modificationDate] as? Date
        let file = ProjectFile(id: UUID(), name: "Мой проект", modified: date ?? Date(), project: project)
        do {
            try Self.write(file)
        } catch {
            errorMessage = "Проект не перенесён в новую версию: \(error.localizedDescription)"
            return nil
        }
        setAside(as: "project-old")
        return (file.id, version)
    }

    /// Файлы удаляются только при запуске, чтобы отмена удаления клипа всегда работала.
    /// Папка с видео общая, поэтому нужны все проекты сразу.
    private func removeUnusedMedia(_ all: [Project]) {
        // Пока есть непрочитанный или неперенесённый проект, медиафайлы могут быть нужны ему.
        guard let documents = try? FileManager.default.contentsOfDirectory(atPath: Self.documents.path) else { return }
        if documents.contains(where: { $0.hasPrefix("project-broken-") || $0 == Self.legacyURL.lastPathComponent }) { return }
        var used: Set<String> = []
        for project in all {
            let clips = project.clips + project.overlays.map(\.clip) + project.sources
            used.formUnion(clips.map(\.fileName))
            used.formUnion(clips.flatMap(\.nodes).compactMap { $0.lut?.fileName })
            used.formUnion(project.music.map(\.fileName))
        }
        let files = (try? FileManager.default.contentsOfDirectory(atPath: Self.mediaDirectory.path)) ?? []
        for file in files where !used.contains(file) {
            try? FileManager.default.removeItem(at: Self.mediaDirectory.appendingPathComponent(file))
            try? FileManager.default.removeItem(at: Library.url(file))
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
        store(ProjectFile(id: currentID, name: name, modified: Date(), project: project))
        UserDefaults.standard.set(currentID.uuidString, forKey: Self.currentKey)
    }

    private func store(_ file: ProjectFile) {
        do {
            try Self.write(file)
        } catch {
            errorMessage = "Проект не сохранён: \(error.localizedDescription)"
            return
        }
        let info = ProjectInfo(file)
        if projects.first?.id == info.id {
            projects[0] = info
        } else {
            projects.removeAll { $0.id == info.id }
            projects.append(info)
            projects.sort { $0.modified > $1.modified }
        }
    }

    // MARK: - Список проектов

    private func show(_ file: ProjectFile) {
        history = []
        canUndo = false
        name = file.name
        project = file.project
        currentID = file.id
        UserDefaults.standard.set(file.id.uuidString, forKey: Self.currentKey)
    }

    func open(_ id: UUID) {
        guard id != currentID else { return }
        do {
            show(try Self.read(Self.url(id)))
        } catch {
            errorMessage = "Проект не открылся: \(error.localizedDescription)"
        }
    }

    /// Пустой проект появится в списке после первой правки.
    func createProject() {
        history = []
        canUndo = false
        name = freeName()
        project = Project()
        currentID = UUID()
    }

    private func freeName() -> String {
        let taken = Set(projects.map(\.name))
        return (1...).lazy.map { "Проект \($0)" }.first { !taken.contains($0) } ?? "Проект"
    }

    func renameProject(_ id: UUID, to title: String) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        if id == currentID { name = title }
        change(id) { $0.name = title }
    }

    func duplicateProject(_ id: UUID) {
        guard var file = try? Self.read(Self.url(id)) else { return }
        file.id = UUID()
        file.name += " копия"
        file.modified = Date()
        store(file)
    }

    /// Отдельная копия прежнего монтажа: история отмены живёт только до закрытия проекта.
    func keepCopy(of project: Project, _ note: String) {
        let base = "\(name) (\(note)", taken = Set(projects.map(\.name))
        let title = taken.contains(base + ")") ? (2...).lazy.map { "\(base) \($0))" }.first { !taken.contains($0) } : nil
        store(ProjectFile(id: UUID(), name: title ?? base + ")", modified: Date(timeIntervalSinceNow: -1), project: project))
    }

    /// Видео удалённого проекта уйдут с телефона при следующем запуске, если не нужны другим проектам.
    func deleteProject(_ id: UUID) {
        deleted.insert(id)
        try? FileManager.default.removeItem(at: Self.url(id))
        projects.removeAll { $0.id == id }
        guard id == currentID else { return }
        if let next = projects.first, let file = try? Self.read(Self.url(next.id)) { show(file) } else { createProject() }
    }

    private func change(_ id: UUID, _ apply: (inout ProjectFile) -> Void) {
        guard var file = try? Self.read(Self.url(id)) else { return }
        apply(&file)
        store(file)
    }

    /// Правка по итогам долгой работы (импорт, субтитры). Если за это время открыли другой проект, меняется файл прежнего.
    func edit(in id: UUID, _ apply: (inout Project) -> Void) {
        if id == currentID { return edit(apply) }
        guard !deleted.contains(id) else { return }
        var file = (try? Self.read(Self.url(id))) ?? ProjectFile(id: id, name: freeName(), modified: Date(), project: Project())
        apply(&file.project)
        file.modified = Date()
        store(file)
    }

    // MARK: - Правки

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
        Montage.reframe(&project)
        save()
    }

    func setOutput(_ output: Output) {
        guard output != project.output else { return }
        checkpoint()
        project.setOutput(output)
        save()
    }

    func add(_ clips: [Clip]) { add(clips, to: currentID) }

    func add(_ clips: [Clip], to id: UUID) {
        guard !clips.isEmpty else { return }
        edit(in: id) { project in
            let ready = clips.map(project.matched)
            project.clips.append(contentsOf: ready)
        }
    }

    /// Любое изменение проекта. checkpoint: false — для шагов слайдера и перетаскивания.
    func edit(checkpoint needsCheckpoint: Bool = true, _ change: (inout Project) -> Void) {
        if needsCheckpoint { checkpoint() }
        change(&project)
        save()
    }

    /// Правка, которая может ничего не изменить: тогда история отмены и файл не трогаются.
    func editIfChanged(_ change: (inout Project) -> Void) {
        var changed = project
        change(&changed)
        guard changed != project else { return }
        checkpoint()
        project = changed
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
        guard let index = project.locate(time)?.index else { return }
        split(project.clips[index].id, at: time)
    }

    /// Режет клип или наложение. Если резать нечего, история отмены не меняется.
    func split(_ id: Clip.ID, at time: Int64) {
        editIfChanged { _ = $0.split(id, at: time) }
    }
}
