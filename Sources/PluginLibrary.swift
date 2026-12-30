import Combine
import Foundation

/// Установленный плагин.
struct InstalledPlugin: Codable, Identifiable, Equatable {
    var id: String
    var title: String
    var kind: ShaderPlugin.Kind
    var author: String
    var license: String
    var about: String
}

/// Плагин из открытого каталога. Адрес ведёт на определённую версию файла: такой он и был проверен.
struct CatalogPlugin: Codable, Identifiable, Equatable {
    var kind: ShaderPlugin.Kind
    var name: String
    var author: String
    var about: String
    var tags: [String]
    var license: String
    var source: String

    var id: String { PluginLibrary.identifier(source.contains("gl-transitions") ? "gl" : "isf", name) }
    var url: URL? {
        let path = source.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? source
        return URL(string: "https://raw.githubusercontent.com/\(path)")
    }
}

/// Список плагинов: установка из каталога и из файла, удаление. Тексты лежат в папке Plugins.
@MainActor
final class PluginLibrary: ObservableObject {
    @Published private(set) var installed: [InstalledPlugin] = []
    @Published private(set) var loading: Set<String> = []
    @Published var errorMessage: String?

    private static var indexURL: URL { ShaderEngine.directory.appendingPathComponent("index.json") }

    /// Проверенный каталог лежит в приложении, сами плагины скачиваются по нажатию.
    static let catalog: [CatalogPlugin] = {
        guard let url = Bundle.main.url(forResource: "Catalog", withExtension: "json"), let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([CatalogPlugin].self, from: data)) ?? []
    }()

    init() {
        if let data = try? Data(contentsOf: Self.indexURL), let list = try? JSONDecoder().decode([InstalledPlugin].self, from: data) {
            installed = list
        }
        // Собираем заранее, чтобы первый показ не ждал.
        let ids = installed.map(\.id)
        Task.detached(priority: .utility) { for id in ids { _ = ShaderEngine.shared.program(id) } }
    }

    nonisolated static func identifier(_ prefix: String, _ name: String) -> String {
        let letters = name.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }
        return prefix + "-" + String(letters)
    }

    func plugins(_ kind: ShaderPlugin.Kind) -> [InstalledPlugin] { installed.filter { $0.kind == kind } }
    func has(_ id: String) -> Bool { installed.contains { $0.id == id } }

    /// Собирает плагин и только потом сохраняет: нерабочий в список не попадёт.
    @discardableResult
    func install(_ source: String, id: String, title: String, author: String = "", license: String = "") async throws -> InstalledPlugin {
        let program = try await Task.detached(priority: .userInitiated) { try ShaderEngine.shared.compile(source) }.value
        try source.write(to: ShaderEngine.url(id), atomically: true, encoding: .utf8)
        ShaderEngine.shared.keep(program, as: id)
        let plugin = program.plugin
        let entry = InstalledPlugin(id: id, title: title, kind: plugin.kind, author: author.isEmpty ? plugin.author : author,
                                    license: license.isEmpty ? plugin.license : license, about: plugin.about)
        installed.removeAll { $0.id == id }
        installed.append(entry)
        installed.sort { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        try JSONEncoder().encode(installed).write(to: Self.indexURL, options: .atomic)
        return entry
    }

    func install(_ item: CatalogPlugin) async {
        guard let url = item.url, !loading.contains(item.id) else { return }
        loading.insert(item.id)
        defer { loading.remove(item.id) }
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200, let source = String(data: data, encoding: .utf8) else {
                throw EditorError.plugin("каталог не ответил")
            }
            try await install(source, id: item.id, title: item.name, author: item.author, license: item.license)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func install(file: URL) async {
        let secured = file.startAccessingSecurityScopedResource()
        defer { if secured { file.stopAccessingSecurityScopedResource() } }
        do {
            // В фоне: файл из облака сначала скачивается.
            let source = try await Task.detached { try String(contentsOf: file, encoding: .utf8) }.value
            let name = file.deletingPathExtension().lastPathComponent
            try await install(source, id: Self.identifier("file", name), title: name)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Клипы с удалённым плагином показываются без него.
    func remove(_ id: String) {
        installed.removeAll { $0.id == id }
        try? FileManager.default.removeItem(at: ShaderEngine.url(id))
        try? JSONEncoder().encode(installed).write(to: Self.indexURL, options: .atomic)
        ShaderEngine.shared.forget(id)
    }
}
