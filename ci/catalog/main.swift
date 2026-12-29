// Проверка каталога плагинов на компьютере: переводит шейдеры в Metal и складывает рядом .metal и описание.
// Собирается вместе с Sources/Shader.swift. Запуск: catalog <папка с шейдерами> <папка результата> <gl|isf>
import Foundation

let folder = URL(fileURLWithPath: CommandLine.arguments[1])
let output = URL(fileURLWithPath: CommandLine.arguments[2])
let prefix = CommandLine.arguments[3]
var entries: [[String: Any]] = []
var failures: [String: Int] = [:]
for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).sorted(by: { $0.path < $1.path }) {
    guard ["glsl", "fs"].contains(file.pathExtension) else { continue }
    let name = file.deletingPathExtension().lastPathComponent
    do {
        if FileManager.default.fileExists(atPath: file.deletingPathExtension().appendingPathExtension("vs").path) { throw ShaderPlugin.Failure.vertex }
        let plugin = try ShaderPlugin(source: String(contentsOf: file, encoding: .utf8))
        let id = "\(prefix)-\(entries.count)"
        try plugin.metal.write(to: output.appendingPathComponent("\(id).metal"), atomically: true, encoding: .utf8)
        entries.append(["id": id, "name": name, "kind": plugin.kind.rawValue, "author": plugin.author, "license": plugin.license,
                        "about": plugin.about, "tags": plugin.tags, "parameters": plugin.parameters.count])
    } catch {
        failures["\(error)", default: 0] += 1
        print("SKIP \(prefix) \(name): \(error)")
    }
}
print("\(prefix): переведено \(entries.count), пропущено \(failures)")
try JSONSerialization.data(withJSONObject: entries, options: [.prettyPrinted, .sortedKeys]).write(to: output.appendingPathComponent("\(prefix).json"))
