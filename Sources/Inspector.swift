import SwiftUI

// MARK: - Клип

struct ClipInspector: View {
    private enum Section: String, CaseIterable, Identifiable {
        case motion = "Движение", tempo = "Темп", transition = "Переход", effects = "Эффекты", frame = "Кадр"
        var id: String { rawValue }
    }

    @EnvironmentObject private var store: ProjectStore
    @EnvironmentObject private var player: PlayerModel
    let clip: Clip
    var overlay: Overlay?   // задано, если клип лежит на дорожке наложений
    @State private var section = Section.motion

    private var index: Int { store.project.clips.firstIndex { $0.id == clip.id } ?? 0 }
    /// Время исходника под курсором.
    private var source: Int64 { store.project.sourceTime(of: clip, at: player.time) }

    var body: some View {
        VStack(spacing: 8) {
            Picker("Раздел", selection: $section) {
                ForEach(Section.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            ScrollView {
                switch section {
                case .motion: motion
                case .tempo: tempo
                case .transition:
                    if overlay == nil { transitionPanel } else { fades }
                case .effects: effects
                case .frame: framing
                }
            }
            .contentMargins(.horizontal, 3, for: .scrollContent)
        }
    }

    private var motion: some View {
        VStack {
            keyframeRow
            placementRow("Масштаб", \.scale, 0.1...4)
            placementRow("Вправо", \.x, -1...1)
            placementRow("Вниз", \.y, -1...1)
            placementRow("Поворот", \.rotation, -180...180, format: "%.0f°")
            placementRow("Видимость", \.opacity, 0...1)
            Button("Сбросить движение") {
                store.checkpoint()
                store.update(clip.id) { $0.keyframes = []; $0.placement = Placement() }
            }
            .font(.caption)
        }
    }

    private var keyframeRow: some View {
        let near = clip.keyframeIndex(near: source)
        return HStack {
            Button { jump(to: clip.keyframes.last { $0.time < source - 20 }) } label: { Image(systemName: "chevron.left") }
                .accessibilityLabel("Предыдущий ключ")
            Button(near == nil ? "Добавить ключ" : "Убрать ключ") {
                let time = source
                store.checkpoint()
                store.update(clip.id) {
                    if let near { _ = $0.keyframes.remove(at: near) } else { $0.addKeyframe(at: time, $0.placement(at: time)) }
                }
            }
            Button { jump(to: clip.keyframes.first { $0.time > source + 20 }) } label: { Image(systemName: "chevron.right") }
                .accessibilityLabel("Следующий ключ")
            Spacer()
            Text(clip.keyframes.isEmpty ? "Без анимации" : "Ключей: \(clip.keyframes.count)")
                .foregroundStyle(.secondary)
        }
        .font(.caption)
        .buttonStyle(.bordered)
    }

    private func jump(to key: Keyframe?) {
        guard let key else { return }
        let offset = Int64(Double(key.time - clip.inPoint) / clip.speed)
        player.player.pause()
        player.seek(store.project.start(of: clip.id) + clamp(offset, 0, clip.duration))
    }

    private func placementRow(_ title: String, _ key: WritableKeyPath<Placement, Double>, _ range: ClosedRange<Double>,
                              format: String = "%.2f") -> some View {
        let time = source
        return SliderRow(title: title, value: clip.placement(at: time)[keyPath: key], range: range, format: format, begin: {
            player.player.pause()
            store.checkpoint()
        }, change: { value in
            store.update(clip.id) {
                var placement = $0.placement(at: time)
                placement[keyPath: key] = value
                $0.setPlacement(placement, at: time)
            }
        })
    }

    private var tempo: some View {
        VStack {
            row("Скорость", \.speed, 0.25...4, format: "%.2f×")
            HStack {
                ForEach([0.5, 1.0, 1.5, 2.0], id: \.self) { value in
                    Button(String(format: "%g×", value)) {
                        store.checkpoint()
                        store.update(clip.id) { $0.speed = value }
                    }
                }
            }
            .buttonStyle(.bordered)
            .font(.caption)
            row("Громкость", \.volume, 0...1)
        }
    }

    @ViewBuilder private var transitionPanel: some View {
        if index == 0 {
            Text("Переход ставится между клипами. Выберите второй или следующий клип.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            VStack {
                Picker("Вид", selection: Binding(get: { clip.transition?.kind }, set: { kind in
                    store.checkpoint()
                    store.update(clip.id) {
                        $0.transition = kind.map { Transition(kind: $0, duration: clip.transition?.duration ?? ticksPerSecond / 2) }
                    }
                })) {
                    Text("Нет").tag(TransitionKind?.none)
                    ForEach(TransitionKind.allCases) { Text($0.title).tag(TransitionKind?.some($0)) }
                }
                if let current = clip.transition {
                    SliderRow(title: "Длина, с", value: seconds(current.duration), range: 0.1...2, begin: store.checkpoint) { value in
                        store.update(clip.id) { $0.transition?.duration = ticks(value) }
                    }
                    if store.project.transitionLength(at: index) < current.duration {
                        Text("Короткий клип: переход сокращён до половины его длины.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    /// У наложения нет соседа, вместо перехода — плавное появление и уход вместе со звуком.
    private var fades: some View {
        VStack {
            fadeRow("Появление, с", \.fadeIn)
            fadeRow("Уход, с", \.fadeOut)
        }
    }

    private func fadeRow(_ title: String, _ key: WritableKeyPath<Overlay, Int64>) -> some View {
        let current = overlay.map { seconds($0[keyPath: key]) } ?? 0
        return SliderRow(title: title, value: current, range: 0...2, begin: store.checkpoint) { value in
            store.updateOverlay(clip.id) { $0[keyPath: key] = ticks(value) }
        }
    }

    private var effects: some View {
        VStack {
            Picker("Фильтр", selection: Binding(get: { clip.effects.look }, set: { look in
                store.checkpoint()
                store.update(clip.id) { $0.effects.look = look }
            })) {
                ForEach(Look.allCases) { Text($0.title).tag($0) }
            }
            if clip.effects.look != .none { row("Сила фильтра", \.effects.lookAmount, 0...1) }
            row("Размытие", \.effects.blur, 0...1)
            row("Резкость", \.effects.sharpen, 0...1)
            row("Виньетка", \.effects.vignette, 0...1)
            row("Зерно", \.effects.grain, 0...1)
        }
    }

    private var framing: some View {
        Picker("Кадр", selection: Binding(
            get: { clip.blurredBackground ? 2 : clip.fill ? 0 : 1 },
            set: { mode in
                store.checkpoint()
                store.update(clip.id) { $0.fill = mode == 0; $0.blurredBackground = mode == 2 }
            })) {
            Text("Заполнить").tag(0)
            Text("Вписать").tag(1)
            if overlay == nil { Text("Размытый фон").tag(2) }
        }
        .pickerStyle(.segmented)
    }

    private func row(_ title: String, _ key: WritableKeyPath<Clip, Double>, _ range: ClosedRange<Double>,
                     format: String = "%.2f") -> some View {
        SliderRow(title: title, value: clip[keyPath: key], range: range, format: format, begin: store.checkpoint) { value in
            store.update(clip.id) { $0[keyPath: key] = value }
        }
    }
}

// MARK: - Текст

struct TextInspector: View {
    @EnvironmentObject private var store: ProjectStore
    let item: TextItem
    @FocusState.Binding var typing: Bool

    var body: some View {
        ScrollView {
            VStack {
                HStack {
                    TextField("Текст", text: Binding(get: { item.text }, set: { value in
                        store.updateText(item.id) { $0.text = value }
                    }), axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...3)
                    .focused($typing)
                    .onChange(of: typing) { _, now in if now { store.checkpoint() } }
                    if typing { Button("Готово") { typing = false } }
                }
                HStack {
                    ForEach(TextColor.allCases) { color in
                        let (r, g, b) = color.rgb
                        Circle()
                            .fill(Color(red: r, green: g, blue: b))
                            .overlay(Circle().stroke(item.color == color ? Color.yellow : .gray, lineWidth: item.color == color ? 3 : 1))
                            .frame(width: 26, height: 26)
                            .onTapGesture { change { $0.color = color } }
                    }
                    Spacer()
                    Toggle("Плашка", isOn: Binding(get: { item.boxed }, set: { value in change { $0.boxed = value } }))
                        .fixedSize()
                }
                HStack {
                    Picker("Шрифт", selection: Binding(get: { item.font }, set: { value in change { $0.font = value } })) {
                        ForEach(TextFont.allCases) { Text($0.title).tag($0) }
                    }
                    Picker("Появление", selection: Binding(get: { item.animation }, set: { value in change { $0.animation = value } })) {
                        ForEach(TextAnimation.allCases) { Text($0.title).tag($0) }
                    }
                }
                row("Размер", \.size, 0.03...0.25, format: "%.3f")
                row("По ширине", \.x, 0...1)
                row("По высоте", \.y, 0...1)
                if item.isSubtitle {
                    Button("Применить вид ко всем субтитрам") {
                        store.edit { project in
                            for index in project.texts.indices where project.texts[index].isSubtitle {
                                project.texts[index].size = item.size
                                project.texts[index].x = item.x
                                project.texts[index].y = item.y
                                project.texts[index].font = item.font
                                project.texts[index].color = item.color
                                project.texts[index].boxed = item.boxed
                                project.texts[index].animation = item.animation
                            }
                        }
                    }
                }
            }
            .font(.caption)
        }
        .contentMargins(.horizontal, 3, for: .scrollContent)
    }

    private func change(_ apply: (inout TextItem) -> Void) {
        store.checkpoint()
        store.updateText(item.id, apply)
    }

    private func row(_ title: String, _ key: WritableKeyPath<TextItem, Double>, _ range: ClosedRange<Double>,
                     format: String = "%.2f") -> some View {
        SliderRow(title: title, value: item[keyPath: key], range: range, format: format, begin: store.checkpoint) { value in
            store.updateText(item.id) { $0[keyPath: key] = value }
        }
    }
}

// MARK: - Музыка

struct MusicInspector: View {
    @EnvironmentObject private var store: ProjectStore
    let item: MusicItem

    var body: some View {
        VStack {
            Text(item.title).font(.caption).lineLimit(1)
            SliderRow(title: "Громкость", value: item.volume, range: 0...1, begin: store.checkpoint) { value in
                store.updateMusic(item.id) { $0.volume = value }
            }
            SliderRow(title: "Нарастание", value: seconds(item.fadeIn), range: 0...5, begin: store.checkpoint) { value in
                store.updateMusic(item.id) { $0.fadeIn = ticks(value) }
            }
            SliderRow(title: "Затухание", value: seconds(item.fadeOut), range: 0...5, begin: store.checkpoint) { value in
                store.updateMusic(item.id) { $0.fadeOut = ticks(value) }
            }
            // Какой кусок песни звучит, не сдвигая её на таймлайне.
            SliderRow(title: "Начать с", value: seconds(item.inPoint),
                      range: 0...max(0.1, seconds(item.sourceDuration - item.duration)), format: "%.1f",
                      begin: store.checkpoint) { value in
                store.updateMusic(item.id) {
                    let length = $0.duration
                    $0.inPoint = clamp(ticks(value), 0, $0.sourceDuration - length)
                    $0.outPoint = $0.inPoint + length
                }
            }
            Spacer(minLength: 0)
        }
    }
}
