import SwiftUI

/// Скорость клипа: одна на весь клип или кривая, которая меняется по ходу.
struct SpeedPanel: View {
    @EnvironmentObject private var store: ProjectStore
    @EnvironmentObject private var player: PlayerModel
    let clip: Clip

    var body: some View {
        VStack(spacing: 8) {
            Picker("Режим", selection: Binding(get: { clip.hasRamp }, set: { setMode(ramp: $0) })) {
                Text("Ровная").tag(false)
                Text("Кривая").tag(true)
            }
            .pickerStyle(.segmented)
            if clip.hasRamp { ramp } else { plain }
        }
        .font(.caption)
    }

    private func setMode(ramp: Bool) {
        guard ramp != clip.hasRamp else { return }
        store.checkpoint()
        store.update(clip.id) {
            $0.ramp = ramp ? [SpeedPoint(time: $0.inPoint, speed: $0.speed), SpeedPoint(time: $0.outPoint, speed: $0.speed)] : []
        }
    }

    // MARK: - Ровная

    private var plain: some View {
        VStack(spacing: 14) {
            HStack {
                Text("Скорость").frame(width: 70, alignment: .leading)
                // Шкала логарифмическая: замедление и ускорение занимают поровну места.
                Slider(value: Binding(get: { log10(clip.speed) }, set: { value in
                    store.update(clip.id) { $0.speed = snapped(pow(10, value)) }
                }), in: -1...1, onEditingChanged: { if $0 { store.checkpoint() } })
                .accessibilityIdentifier("Скорость")
                Text(speedLabel(clip.speed)).monospacedDigit().frame(width: 50, alignment: .trailing)
            }
            HStack {
                ForEach([0.25, 0.5, 1.0, 1.5, 2.0, 4.0], id: \.self) { value in
                    Button(String(format: "%g×", value)) {
                        store.checkpoint()
                        store.update(clip.id) { $0.speed = value }
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            length
        }
        .padding(.top, 6)
    }

    /// Обычная скорость «прилипает», чтобы в неё было легко попасть.
    private func snapped(_ speed: Double) -> Double {
        abs(speed - 1) < 0.04 ? 1 : (speed * 100).rounded() / 100
    }

    private var length: some View {
        Text("Было \(String(format: "%.1f", seconds(clip.outPoint - clip.inPoint))) с, стало \(String(format: "%.1f", seconds(clip.duration))) с")
            .foregroundStyle(.secondary)
            .monospacedDigit()
    }

    // MARK: - Кривая

    private var ramp: some View {
        VStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(RampPreset.allCases) { preset in
                        Button(preset.title) {
                            store.checkpoint()
                            store.update(clip.id) { $0.ramp = preset.points(for: $0) }
                        }
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            RampPad(clip: clip, playhead: playhead, begin: {
                player.player.pause()
                store.checkpoint()
            }, change: { points in
                store.update(clip.id) { $0.ramp = points }
            })
            HStack {
                length
                Spacer()
                Text("Касание ставит точку, увод вверх или вниз за край убирает").foregroundStyle(.secondary).lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .font(.caption2)
        }
    }

    /// Место курсора внутри клипа по времени исходника. nil, если курсор на другом клипе.
    private var playhead: Int64? {
        let start = store.project.start(of: clip.id)
        guard player.time >= start, player.time <= start + clip.duration else { return nil }
        return clip.sourceTime(at: player.time - start)
    }
}

func speedLabel(_ speed: Double) -> String { String(format: speed < 10 ? "%.2f×" : "%.0f×", speed) }

/// Поле кривой скорости. По ширине — клип от начала до конца, по высоте — скорость от 0,1× до 10×.
private struct RampPad: View {
    let clip: Clip
    let playhead: Int64?
    let begin: @MainActor () -> Void
    let change: @MainActor ([SpeedPoint]) -> Void
    @State private var held: Int64?       // время точки под пальцем
    @GestureState private var dragging = false

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            ZStack(alignment: .topLeading) {
                Rectangle().fill(.white.opacity(0.06))
                ForEach([0.1, 0.5, 1.0, 2.0, 5.0], id: \.self) { speed in
                    let y = height(speed, size)
                    Path { path in
                        path.move(to: CGPoint(x: 0, y: y))
                        path.addLine(to: CGPoint(x: size.width, y: y))
                    }
                    .stroke(.white.opacity(speed == 1 ? 0.4 : 0.12), lineWidth: 1)
                    if speed != 0.1 {
                        Text(String(format: "%g×", speed)).font(.system(size: 9)).foregroundStyle(.secondary)
                            .position(x: 12, y: y - 6)
                    }
                }
                curve(size).stroke(.yellow, lineWidth: 2)
                if let playhead {
                    Rectangle().fill(.red).frame(width: 1.5, height: size.height).offset(x: across(playhead, size))
                }
                ForEach(clip.ramp, id: \.time) { point in
                    if visible(point) {
                        Circle()
                            .fill(point.time == held ? Color.yellow : .white)
                            .frame(width: 14, height: 14)
                            .position(x: across(point.time, size), y: height(point.speed, size))
                        if point.time == held {
                            Text(speedLabel(point.speed)).font(.caption2.monospacedDigit()).padding(3)
                                .background(.black.opacity(0.7), in: Capsule())
                                .position(x: clamp(across(point.time, size), 26, size.width - 26), y: max(12, height(point.speed, size) - 22))
                        }
                    }
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($dragging) { _, active, _ in active = true }
                    .onChanged { move($0, size) }
                    .onEnded { finish($0.location, size) }
            )
            .onChange(of: dragging) { _, active in if !active { held = nil } }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityElement()
        .accessibilityLabel("Кривая скорости")
        .accessibilityValue("Точек: \(clip.ramp.count)")
    }

    private var span: Double { Double(max(1, clip.outPoint - clip.inPoint)) }

    private func visible(_ point: SpeedPoint) -> Bool { point.time >= clip.inPoint && point.time <= clip.outPoint }

    private func across(_ time: Int64, _ size: CGSize) -> CGFloat { CGFloat(Double(time - clip.inPoint) / span) * size.width }

    private func height(_ speed: Double, _ size: CGSize) -> CGFloat { CGFloat((1 - log10(speed)) / 2) * size.height }

    private func curve(_ size: CGSize) -> Path {
        let map = SpeedMap(clip.ramp, length: clip.sourceDuration)
        return Path { path in
            for step in 0...80 {
                let time = Double(clip.inPoint) + span * Double(step) / 80
                let speed = map.speed(at: Int64(time))
                let point = CGPoint(x: CGFloat(step) / 80 * size.width, y: height(speed, size))
                if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
        }
    }

    private func move(_ drag: DragGesture.Value, _ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        var points = clip.ramp
        let index: Int
        if let held, let found = points.firstIndex(where: { $0.time == held }) {
            index = found
        } else {
            guard held == nil else { return }
            begin()
            let start = drag.startLocation
            func distance(_ i: Int) -> CGFloat {
                hypot(across(points[i].time, size) - start.x, height(points[i].speed, size) - start.y)
            }
            let near = points.indices.filter { visible(points[$0]) }.min { distance($0) < distance($1) }
            if let near, distance(near) < 24 {
                index = near
            } else {
                points.append(SpeedPoint(time: time(start.x, size), speed: speed(start.y, size)))
                points.sort { $0.time < $1.time }
                index = points.firstIndex { $0.time == time(start.x, size) } ?? 0
            }
        }
        // Точка не перескакивает через соседние.
        let gap: Int64 = 12
        let low = index > 0 ? points[index - 1].time + gap : 0
        let high = index < points.count - 1 ? points[index + 1].time - gap : clip.sourceDuration
        let wanted = clamp(time(drag.location.x, size), clip.inPoint, clip.outPoint)
        if low <= high { points[index].time = clamp(wanted, low, high) }
        points[index].speed = speed(drag.location.y, size)
        held = points[index].time
        change(points)
    }

    private func finish(_ place: CGPoint, _ size: CGSize) {
        defer { held = nil }
        guard let held, clip.ramp.count > 2, place.y < -30 || place.y > size.height + 30 else { return }
        change(clip.ramp.filter { $0.time != held })
    }

    private func time(_ x: CGFloat, _ size: CGSize) -> Int64 {
        clip.inPoint + Int64(clamp(Double(x / size.width), 0, 1) * span)
    }

    private func speed(_ y: CGFloat, _ size: CGSize) -> Double {
        let value = pow(10, 1 - 2 * clamp(Double(y / size.height), 0, 1))
        return abs(value - 1) < 0.06 ? 1 : value
    }
}
