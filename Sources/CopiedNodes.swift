import Foundation

/// Скопированный цвет: одна нода или весь граф клипа.
struct CopiedNodes: Equatable {
    var nodes: [ColorNode]
    var whole: Bool

    /// Слежение маски привязано ко времени чужого файла, поэтому форма копируется без него.
    init(node: ColorNode) {
        nodes = [Self.portable(node)]
        whole = false
    }

    init(graph: [ColorNode]) {
        nodes = graph.map(Self.portable)
        whole = true
    }

    private static func portable(_ node: ColorNode) -> ColorNode {
        var node = node
        node.mask.window?.track = []
        node.showsMask = false
        return node
    }

    var title: String { whole ? "все ноды (\(nodes.count))" : "нода" }
}

extension Array where Element == ColorNode {
    /// Вставка одной ноды: заменяет настройки указанной, а её место в графе остаётся.
    /// В ноду CST вставить нельзя, тогда новая встаёт следом за ней.
    mutating func pasteNode(_ node: ColorNode, at index: Int) -> Int {
        guard indices.contains(index) else {
            append(node.joined(.serial))
            return count - 1
        }
        if (self[index].cst == nil) == (node.cst == nil) {
            self[index] = node.joined(self[index].join)
            return index
        }
        return insertNode(node.joined(.serial), after: index)
    }

    /// Граф другого клипа поверх своего. Перевод цвета (CST) у каждого клипа остаётся собственный:
    /// он зависит от того, чем снят файл, и чужой испортил бы картинку.
    func replaced(with graph: [ColorNode]) -> [ColorNode] {
        let own = filter { $0.cst != nil }
        if own.map(\.cst) == graph.filter({ $0.cst != nil }).map(\.cst) { return graph }
        guard let place = graph.firstIndex(where: { $0.cst != nil }) else {
            // Скопировано с обычного видео: правки идут после перевода цвета этого клипа.
            return [ColorNode()] + own + graph.enumerated().map { $1.joined($0 == 0 ? .serial : $1.join) }
        }
        var result = graph
        result.removeAll { $0.cst != nil }
        // Свой перевод встаёт туда же, где был чужой.
        let before = graph[..<place].filter { $0.cst == nil }.count
        result.insert(contentsOf: own, at: before)
        if let first = result.indices.first, result[first].cst != nil { result.insert(ColorNode(), at: 0) }
        // После CST нода может идти только последовательно, первая тоже.
        for index in result.indices where index == 0 || result[index - 1].cst != nil || result[index].cst != nil {
            result[index].join = .serial
        }
        return result.isEmpty ? [ColorNode()] : result
    }
}

extension ColorNode {
    func joined(_ join: Join) -> ColorNode {
        var node = self
        node.join = join
        return node
    }
}

extension Project {
    var allClips: [Clip] { clips + overlays.map(\.clip) }

    /// Клип, который стоит в ленте перед указанным.
    func previousClip(_ id: Clip.ID) -> Clip? {
        guard let index = allClips.firstIndex(where: { $0.id == id }), index > 0 else { return nil }
        return allClips[index - 1]
    }

    /// Вставляет скопированное в один клип. Возвращает номер ноды, которую стоит показать.
    @discardableResult
    mutating func paste(_ copied: CopiedNodes, into id: Clip.ID, at index: Int) -> Int {
        var shown = index
        update(id) { clip in
            if copied.whole {
                clip.nodes = clip.nodes.replaced(with: copied.nodes)
                shown = Swift.min(index, clip.nodes.count - 1)
            } else if let node = copied.nodes.first {
                shown = clip.nodes.pasteNode(node, at: index)
            }
        }
        return shown
    }

    /// Во все клипы сразу. Одна нода встаёт на то же место, где её скопировали, или в конец, если нод меньше.
    mutating func pasteEverywhere(_ copied: CopiedNodes, at index: Int) {
        for clip in allClips { paste(copied, into: clip.id, at: index) }
    }
}
