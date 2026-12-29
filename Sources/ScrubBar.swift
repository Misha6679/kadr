import SwiftUI

/// Тонкая шкала всего ролика: видно, где кончается один клип и начинается следующий.
struct ScrubBar: View {
    @EnvironmentObject private var store: ProjectStore
    @EnvironmentObject private var player: PlayerModel
    var selected: Clip.ID?

    private var project: Project { store.project }

    var body: some View {
        HStack(spacing: 8) {
            Text(timeLabel(player.time))
            bar
            Text(timeLabel(project.duration))
                .foregroundStyle(project.duration > 60 * ticksPerSecond ? Color.red : Color.primary)
        }
        .font(.caption.monospacedDigit())
        .frame(height: 26)
    }

    private var bar: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let length = max(1, project.duration)
            let place = width * CGFloat(clamp(Double(player.time) / Double(length), 0, 1))
            let starts = project.starts
            ZStack(alignment: .leading) {
                ForEach(Array(project.clips.enumerated()), id: \.element.id) { index, clip in
                    let from = width * CGFloat(Double(starts[index]) / Double(length))
                    let to = width * CGFloat(Double(starts[index] + clip.duration) / Double(length))
                    // Зазор между отрезками и есть место склейки.
                    RoundedRectangle(cornerRadius: 3)
                        .fill(clip.id == selected ? Color.yellow.opacity(0.75) : .white.opacity(index % 2 == 0 ? 0.38 : 0.24))
                        .frame(width: max(2, to - from - 3), height: 12)
                        .offset(x: from + 1.5)
                    ForEach(clip.markers) { marker in
                        if marker.time >= clip.inPoint, marker.time < clip.outPoint {
                            Circle().fill(.orange).frame(width: 5, height: 5)
                                .offset(x: from + width * CGFloat(Double(clip.offset(of: marker.time)) / Double(length)) - 2.5, y: -9)
                        }
                    }
                }
                Capsule()
                    .fill(.white)
                    .frame(width: 4, height: 24)
                    .shadow(color: .black, radius: 1)
                    .offset(x: place - 2)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        player.setScrubbing(true)
                        player.seek(Int64(clamp(Double(drag.location.x / max(1, width)), 0, 1) * Double(project.duration)))
                    }
                    .onEnded { _ in player.setScrubbing(false) }
            )
        }
        .accessibilityElement()
        .accessibilityLabel("Позиция")
        .accessibilityValue(timeLabel(player.time))
        .accessibilityIdentifier("scrubber")
        .accessibilityAdjustableAction { direction in
            let step = direction == .increment ? ticksPerSecond : -ticksPerSecond
            player.seek(clamp(player.time + step, 0, project.duration))
        }
    }
}

func timeLabel(_ time: Int64) -> String {
    let total = seconds(time)
    return String(format: "%d:%04.1f", Int(total) / 60, total.truncatingRemainder(dividingBy: 60))
}
