import SwiftUI
import UniformTypeIdentifiers

// MARK: - Переход

/// Переход к выбранному клипу: встроенные и установленные в одном ряду.
struct TransitionPanel: View {
    @EnvironmentObject private var store: ProjectStore
    @EnvironmentObject private var player: PlayerModel
    @EnvironmentObject private var library: PluginLibrary
    let clip: Clip
    let index: Int
    @State private var browsing = false

    private var length: Int64 { clip.transition?.duration ?? ticksPerSecond / 2 }

    var body: some View {
        if index == 0 {
            Text("Переход ставится между клипами. Выберите второй или следующий клип.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            VStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        MoreButton(title: "Каталог") { browsing = true }
                        Chip(title: "Нет", chosen: clip.transition == nil) { set(nil) }
                        ForEach(TransitionKind.allCases) { kind in
                            Chip(title: kind.title, chosen: clip.transition?.plugin == nil && clip.transition?.kind == kind) {
                                set(Transition(kind: kind, duration: length))
                            }
                        }
                        ForEach(library.plugins(.transition)) { item in
                            Chip(title: item.title, icon: "puzzlepiece.extension", chosen: clip.transition?.plugin?.plugin == item.id) {
                                set(Transition(duration: length, plugin: PluginUse(plugin: item.id, title: item.title)))
                            }
                        }
                    }
                }
                ScrollView {
                    VStack {
                        if let current = clip.transition { settings(current) }
                    }
                }
                .contentMargins(.horizontal, 3, for: .scrollContent)
            }
            .sheet(isPresented: $browsing) { PluginsView(kind: .transition) }
        }
    }

    @ViewBuilder private func settings(_ current: Transition) -> some View {
        SliderRow(title: "Длина, с", value: seconds(current.duration), range: 0.1...2, begin: store.checkpoint) { value in
            store.update(clip.id) { $0.transition?.duration = ticks(value) }
        }
        if store.project.transitionLength(at: index) < current.duration {
            Text("Короткий клип: переход сокращён до половины его длины.").font(.caption2).foregroundStyle(.secondary)
        }
        if let plugin = current.plugin {
            if library.has(plugin.plugin) {
                PluginSettings(use: plugin) { change in
                    store.update(clip.id) { clip in
                        if var use = clip.transition?.plugin {
                            change(&use)
                            clip.transition?.plugin = use
                        }
                    }
                }
            } else {
                MissingPlugin(title: plugin.title)
            }
        }
    }

    /// Сразу показывает середину перехода: иначе на паузе выбор был бы не виден.
    private func set(_ transition: Transition?) {
        store.checkpoint()
        store.update(clip.id) { $0.transition = transition }
        if transition != nil, !player.isPlaying {
            player.seek(store.project.start(of: index) + store.project.transitionLength(at: index) / 2)
        }
    }
}

// MARK: - Эффекты

/// Установленные эффекты клипа.
struct EffectPanel: View {
    @EnvironmentObject private var store: ProjectStore
    @EnvironmentObject private var library: PluginLibrary
    let clip: Clip
    @State private var browsing = false
    @State private var opened: PluginUse.ID?

    var body: some View {
        VStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    MoreButton(title: "Каталог") { browsing = true }
                    ForEach(library.plugins(.effect)) { item in
                        Chip(title: item.title, icon: "plus", chosen: false) {
                            let use = PluginUse(plugin: item.id, title: item.title)
                            store.checkpoint()
                            store.update(clip.id) { $0.plugins.append(use) }
                            opened = use.id
                        }
                    }
                }
            }
            ScrollView {
                VStack(spacing: 8) {
                    if clip.plugins.isEmpty {
                        Text(library.plugins(.effect).isEmpty
                             ? "Эффектов пока нет. Откройте каталог, установите нужный, и он появится здесь."
                             : "Нажмите на эффект, чтобы добавить его к клипу.")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(clip.plugins) { row($0) }
                    if clip.effects != Effects() {
                        HStack {
                            Text("Фильтры из прошлой версии").foregroundStyle(.secondary)
                            Spacer()
                            Button("Убрать") {
                                store.checkpoint()
                                store.update(clip.id) { $0.effects = Effects() }
                            }
                        }
                    }
                }
                .font(.caption)
            }
            .contentMargins(.horizontal, 3, for: .scrollContent)
        }
        .sheet(isPresented: $browsing) { PluginsView(kind: .effect) }
    }

    @ViewBuilder private func row(_ use: PluginUse) -> some View {
        let open = opened == use.id || clip.plugins.count == 1
        VStack(spacing: 6) {
            HStack {
                Button { opened = open ? nil : use.id } label: {
                    HStack {
                        Text(use.title).font(.caption.weight(.semibold))
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Button(role: .destructive) {
                    store.checkpoint()
                    store.update(clip.id) { $0.plugins.removeAll { $0.id == use.id } }
                } label: { Image(systemName: "trash") }
                    .accessibilityLabel("Убрать эффект")
            }
            if !library.has(use.plugin) {
                MissingPlugin(title: use.title)
            } else if open {
                PluginSettings(use: use) { change in
                    store.update(clip.id) { clip in
                        if let index = clip.plugins.firstIndex(where: { $0.id == use.id }) { change(&clip.plugins[index]) }
                    }
                }
            }
        }
        .padding(8)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
    }
}

// MARK: - Общее

private struct Chip: View {
    let title: String
    var icon: String?
    let chosen: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let icon { Image(systemName: icon).font(.caption2) }
                Text(title).lineLimit(1)
            }
            .font(.caption)
            .padding(.horizontal, 11)
            .frame(height: 32)
            .background(chosen ? Color.yellow.opacity(0.3) : .white.opacity(0.1), in: Capsule())
            .overlay(Capsule().stroke(chosen ? Color.yellow : .clear, lineWidth: 1.5))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

private struct MoreButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: "square.and.arrow.down").font(.caption.weight(.semibold)).padding(.horizontal, 4)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
    }
}

private struct MissingPlugin: View {
    let title: String
    var body: some View {
        Text("Плагин «\(title)» удалён, клип показан без него.").font(.caption2).foregroundStyle(.orange)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Ползунки плагина. Их набор задаёт сам плагин.
private struct PluginSettings: View {
    @EnvironmentObject private var store: ProjectStore
    let use: PluginUse
    let change: @MainActor ((inout PluginUse) -> Void) -> Void

    private var parameters: [ShaderPlugin.Parameter] { ShaderEngine.shared.program(use.plugin)?.plugin.parameters ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if ShaderEngine.shared.program(use.plugin)?.plugin.kind == .effect {
                SliderRow(title: "Сила", value: use.amount, range: 0...1, begin: store.checkpoint) { value in change { $0.amount = value } }
            }
            ForEach(parameters.filter { $0.look != .plain }, id: \.name) { control($0) }
            if !use.values.isEmpty {
                Button("Вернуть исходные настройки") {
                    store.checkpoint()
                    change { $0.values = [:] }
                }
                .font(.caption)
            }
        }
    }

    private func current(_ item: ShaderPlugin.Parameter) -> [Double] {
        let changed = use.values[item.name] ?? []
        return changed.count == item.size ? changed : item.initial
    }

    private func set(_ item: ShaderPlugin.Parameter, _ index: Int, _ value: Double) {
        var values = current(item)
        values[index] = item.type.contains("int") || item.type.hasPrefix("ivec") ? value.rounded() : value
        change { $0.values[item.name] = values }
    }

    @ViewBuilder private func control(_ item: ShaderPlugin.Parameter) -> some View {
        let values = current(item)
        switch item.look {
        case .plain: EmptyView()
        case .toggle:
            Toggle(item.title, isOn: Binding(get: { values[0] > 0.5 }, set: { value in
                store.checkpoint()
                set(item, 0, value ? 1 : 0)
            }))
            .font(.caption)
        case .choice(let names):
            HStack {
                Text(item.title).font(.caption)
                Spacer()
                Picker(item.title, selection: Binding(get: { item.values.firstIndex(of: values[0]) ?? 0 }, set: { index in
                    store.checkpoint()
                    set(item, 0, item.values[index])
                })) {
                    ForEach(names.indices, id: \.self) { Text(names[$0]).tag($0) }
                }
                .labelsHidden()
            }
        case .color:
            ColorPicker(item.title, selection: Binding(get: {
                Color(red: values[0], green: values[1], blue: values[2])
            }, set: { color in
                let parts = color.resolve(in: EnvironmentValues())
                var new = values
                new[0] = Double(parts.red)
                new[1] = Double(parts.green)
                new[2] = Double(parts.blue)
                if use.values[item.name] == nil { store.checkpoint() }
                change { $0.values[item.name] = new }
            }), supportsOpacity: false)
            .font(.caption)
        case .slider:
            Text(item.title).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
            ForEach(0..<item.size, id: \.self) { index in
                SliderRow(title: item.size > 1 ? ["X", "Y", "Z", "W"][index] : "Значение", value: values[index], range: item.range,
                          begin: store.checkpoint) { value in set(item, index, value) }
            }
        }
    }
}

// MARK: - Каталог

/// Установка и удаление плагинов.
struct PluginsView: View {
    private enum Source: String, CaseIterable { case catalog = "Каталог", installed = "Установленные" }

    @EnvironmentObject private var library: PluginLibrary
    @Environment(\.dismiss) private var dismiss
    @State var kind: ShaderPlugin.Kind
    @State private var source = Source.catalog
    @State private var search = ""
    @State private var topic: String?
    @State private var choosing = false

    /// Подборки каталога: метка в файле и её русское название.
    private var topics: [(tag: String, title: String)] {
        kind == .transition
            ? [("zoom", "Наезд"), ("blur", "Размытие"), ("glitch", "Глитч"), ("light", "Свет"), ("slide", "Сдвиг"), ("wipe", "Шторка"),
               ("rotate", "Вращение"), ("3d", "Объём"), ("dissolve", "Растворение"), ("distort", "Искажение"), ("liquid", "Жидкость"),
               ("retro", "Ретро"), ("paper", "Бумага"), ("grid", "Плитки"), ("organic", "Природа")]
            : [("Color Effect", "Цвет"), ("Color Adjustment", "Коррекция"), ("Stylize", "Стиль"), ("Distortion Effect", "Искажение"),
               ("Glitch", "Глитч"), ("Retro", "Ретро"), ("Film", "Плёнка"), ("Tile Effect", "Плитки"), ("Halftone Effect", "Растр"),
               ("Blur", "Размытие"), ("Geometry Adjustment", "Геометрия"), ("Kaleidoscope", "Калейдоскоп")]
    }

    private var found: [CatalogPlugin] {
        let query = search.trimmingCharacters(in: .whitespaces)
        return PluginLibrary.catalog.filter { item in
            guard item.kind == kind, topic == nil || item.tags.contains(topic ?? "") else { return false }
            if query.isEmpty { return true }
            return item.name.localizedCaseInsensitiveContains(query) || item.about.localizedCaseInsensitiveContains(query)
                || item.tags.contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Вид", selection: $kind) {
                        Text("Переходы").tag(ShaderPlugin.Kind.transition)
                        Text("Эффекты").tag(ShaderPlugin.Kind.effect)
                    }
                    .pickerStyle(.segmented)
                    Picker("Откуда", selection: $source) {
                        ForEach(Source.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    if source == .catalog {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                Chip(title: "Все", chosen: topic == nil) { topic = nil }
                                ForEach(topics, id: \.tag) { item in
                                    Chip(title: item.title, chosen: topic == item.tag) { topic = item.tag }
                                }
                            }
                        }
                    }
                }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                if source == .catalog { catalog } else { installed }
            }
            .listSectionSpacing(.compact)
            .contentMargins(.top, 4, for: .scrollContent)
            .onChange(of: kind) { _, _ in topic = nil }
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Поиск на английском: blur, glitch…")
            .navigationTitle("Плагины")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Из файла") { choosing = true } }
                ToolbarItem(placement: .topBarTrailing) { Button("Готово") { dismiss() } }
            }
            .fileImporter(isPresented: $choosing, allowedContentTypes: [.data, .text, .sourceCode]) { result in
                if case .success(let url) = result {
                    Task {
                        await library.install(file: url)
                        source = .installed
                    }
                }
            }
            .alert("Плагин", isPresented: Binding(get: { library.errorMessage != nil }, set: { if !$0 { library.errorMessage = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(library.errorMessage ?? "") }
        }
        .preferredColorScheme(.dark)
    }

    private var catalog: some View {
        Section {
            ForEach(found) { item in
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name).font(.subheadline.weight(.semibold))
                        if !item.about.isEmpty { Text(item.about).font(.caption).foregroundStyle(.secondary).lineLimit(3) }
                        Text(item.author.isEmpty ? item.license : "\(item.author) · \(item.license)").font(.caption2).foregroundStyle(.tertiary)
                    }
                    Spacer(minLength: 8)
                    if library.has(item.id) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("Установлен")
                    } else if library.loading.contains(item.id) {
                        ProgressView()
                    } else {
                        Button { Task { await library.install(item) } } label: { Image(systemName: "arrow.down.circle").font(.title2) }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Установить \(item.name)")
                    }
                }
            }
        } footer: {
            Text("Открытые плагины с GitHub: \(kind == .transition ? "GL Transitions" : "ISF, Vidvox"). Нужен интернет только на время установки.")
        }
    }

    @ViewBuilder private var installed: some View {
        let list = library.plugins(kind)
        Section {
            ForEach(list) { item in
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title).font(.subheadline.weight(.semibold))
                    if !item.author.isEmpty { Text(item.author).font(.caption2).foregroundStyle(.secondary) }
                }
            }
            .onDelete { places in for id in places.map({ list[$0].id }) { library.remove(id) } }
            if list.isEmpty { Text("Пока ничего не установлено").foregroundStyle(.secondary) }
        } footer: {
            Text("Удалить: смахните строку влево. «Из файла» принимает переходы GL Transitions (.glsl) и эффекты ISF (.fs). Плагины CapCut, After Effects и DaVinci Resolve на iPhone не запускаются: это закрытые программы для других систем.")
        }
    }
}
