import Combine
import SwiftUI

enum EditSelection: Equatable {
    case clip(Clip.ID)
    case overlay(Overlay.ID)
    case text(TextItem.ID)
    case music(MusicItem.ID)
}

/// Дорожки текста, наложений, видео и музыки в общем масштабе времени.
struct TrackArea: View {
    @EnvironmentObject private var store: ProjectStore
    let player: PlayerModel          // без наблюдения: дорожки не перерисовываются на каждом кадре
    @Binding var selection: EditSelection?

    @State private var scale: Double = 40   // точек на секунду
    @State private var pinchBase: Double?
    @State private var dragBase: Int64?

    private let row: CGFloat = 34
    private let shortest = ticksPerSecond / 5

    private var project: Project { store.project }
    private var width: CGFloat { max(360, CGFloat(seconds(project.contentEnd) * scale) + 80) }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView([.horizontal, .vertical], showsIndicators: false) {
                ZStack(alignment: .topLeading) {
                    VStack(alignment: .leading, spacing: 5) {
                        ruler
                        textTrack
                        if !project.overlays.isEmpty { overlayTrack }
                        videoTrack
                        musicTrack
                    }
                    Playhead(player: player, scale: scale)
                }
                .frame(width: width, alignment: .topLeading)
                .frame(minHeight: 166, alignment: .top)
            }
            .onReceive(player.$time.throttle(for: .seconds(0.3), scheduler: RunLoop.main, latest: true)) { time in
                if player.isPlaying {
                    proxy.scrollTo("second\(Int(seconds(time)))", anchor: UnitPoint(x: 0.5, y: 0))
                }
            }
        }
        .simultaneousGesture(
            MagnifyGesture()
                .onChanged { value in
                    if pinchBase == nil { pinchBase = scale }
                    scale = clamp((pinchBase ?? scale) * value.magnification, 12, 200)
                }
                .onEnded { _ in pinchBase = nil }
        )
    }

    // MARK: - Линейка

    private var ruler: some View {
        let count = Int(width / CGFloat(scale))
        let step = scale < 24 ? 5 : 1
        return HStack(spacing: 0) {
            ForEach(0..<count, id: \.self) { second in
                Text(second % step == 0 ? "\(second)" : "")
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .frame(width: CGFloat(scale), height: 20, alignment: .leading)
                    .overlay(alignment: .bottomLeading) { Color.gray.frame(width: 1, height: 6) }
                    .id("second\(second)")
            }
        }
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    player.setScrubbing(true)
                    player.seek(clamp(ticks(Double(value.location.x) / scale), 0, project.duration))
                }
                .onEnded { _ in player.setScrubbing(false) }
        )
        .accessibilityIdentifier("ruler")
    }

    // MARK: - Дорожки

    private var textTrack: some View {
        let lanes = assignLanes(project.texts.map { ($0.start, $0.end) })
        return lane(count: (lanes.max() ?? 0) + 1) {
            ForEach(Array(project.texts.enumerated()), id: \.element.id) { index, item in
                textBlock(item).offset(x: x(item.start), y: CGFloat(lanes[index]) * (row + 2))
            }
        }
    }

    /// Верхний ряд рисуется поверх нижнего, как и в кадре.
    private var overlayTrack: some View {
        let lanes = project.overlayLanes
        let top = lanes.max() ?? 0
        return lane(count: top + 1) {
            ForEach(Array(project.overlays.enumerated()), id: \.element.id) { index, item in
                overlayBlock(item).offset(x: x(item.start), y: CGFloat(top - lanes[index]) * (row + 2))
            }
        }
    }

    private var videoTrack: some View {
        let starts = project.starts
        return lane(count: 1) {
            ForEach(Array(project.clips.enumerated()), id: \.element.id) { index, clip in
                clipBlock(clip).offset(x: x(starts[index]))
            }
            ForEach(Array(project.clips.enumerated()), id: \.element.id) { index, _ in
                if project.transitionLength(at: index) > 0 {
                    Image(systemName: "rectangle.righthalf.inset.filled")
                        .font(.caption2)
                        .padding(3)
                        .background(.black.opacity(0.7), in: Circle())
                        .offset(x: x(starts[index]), y: 7)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    private var musicTrack: some View {
        let lanes = assignLanes(project.music.map { ($0.start, $0.end) })
        return lane(count: (lanes.max() ?? 0) + 1) {
            ForEach(Array(project.music.enumerated()), id: \.element.id) { index, item in
                musicBlock(item).offset(x: x(item.start), y: CGFloat(lanes[index]) * (row + 2))
            }
        }
    }

    private func lane<Content: View>(count: Int, @ViewBuilder content: () -> Content) -> some View {
        ZStack(alignment: .topLeading) {
            Color.white.opacity(0.05)
                .onTapGesture { selection = nil }
            content()
        }
        .frame(width: width, height: CGFloat(count) * (row + 2), alignment: .topLeading)
    }

    // MARK: - Элементы

    /// Если курсор вне выбранного элемента, переводим его туда, чтобы правки были видны.
    private func select(_ item: EditSelection, _ start: Int64, _ end: Int64) {
        selection = item
        if !player.isPlaying, player.time < start || player.time >= end {
            // Чуть глубже начала: надписи в первые доли секунды ещё проявляются.
            player.seek(start + min(ticksPerSecond / 4, (end - start) / 2))
        }
    }

    private func textBlock(_ item: TextItem) -> some View {
        let selected = selection == .text(item.id)
        return block(item.text, item.isSubtitle ? .teal : .purple, length: item.duration, selected: selected)
            .accessibilityIdentifier("text")
            .onTapGesture { select(.text(item.id), item.start, item.end) }
            .highPriorityGesture(drag(from: item.start) { value in
                store.updateText(item.id) { $0.start = clamp(value, 0, max(0, project.duration - shortest)) }
            }, including: selected ? .all : .subviews)
            .overlay(alignment: .leading) {
                if selected {
                    handle(from: item.start) { value in
                        store.updateText(item.id) {
                            let end = $0.end
                            $0.start = clamp(value, 0, end - shortest)
                            $0.duration = end - $0.start
                        }
                    }
                }
            }
            .overlay(alignment: .trailing) {
                if selected {
                    handle(from: item.end) { value in
                        store.updateText(item.id) { $0.duration = max(shortest, value - $0.start) }
                    }
                }
            }
    }

    private func musicBlock(_ item: MusicItem) -> some View {
        let selected = selection == .music(item.id)
        return block("♪ " + item.title, .green, length: item.duration, selected: selected)
            .accessibilityIdentifier("music")
            .onTapGesture { selection = .music(item.id) }
            .highPriorityGesture(drag(from: item.start) { value in
                store.updateMusic(item.id) { $0.start = clamp(value, 0, max(0, project.duration - shortest)) }
            }, including: selected ? .all : .subviews)
            .overlay(alignment: .leading) {
                if selected {
                    handle(from: item.start) { value in
                        store.updateMusic(item.id) {
                            // Начало не раньше начала файла и не раньше нуля.
                            let earliest = max(0, $0.start - $0.inPoint)
                            let start = clamp(value, earliest, $0.end - shortest)
                            $0.inPoint += start - $0.start
                            $0.start = start
                        }
                    }
                }
            }
            .overlay(alignment: .trailing) {
                if selected {
                    handle(from: item.end) { value in
                        store.updateMusic(item.id) {
                            $0.outPoint = clamp($0.inPoint + value - $0.start, $0.inPoint + shortest, $0.sourceDuration)
                        }
                    }
                }
            }
    }

    private func overlayBlock(_ item: Overlay) -> some View {
        let selected = selection == .overlay(item.id)
        return ClipTile(clip: item.clip, selected: selected, width: length(item.clip.duration), height: row)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("overlay")
            .onTapGesture { select(.overlay(item.id), item.start, item.end) }
            .highPriorityGesture(drag(from: item.start) { value in
                store.updateOverlay(item.id) { $0.start = clamp(value, 0, max(0, project.duration - shortest)) }
            }, including: selected ? .all : .subviews)
            .overlay(alignment: .leading) {
                if selected {
                    handle(from: item.start) { value in
                        store.updateOverlay(item.id) { $0.trimStart(to: value) }
                    }
                }
            }
            .overlay(alignment: .trailing) {
                if selected {
                    handle(from: item.end) { value in
                        store.updateOverlay(item.id) { $0.trimEnd(to: value) }
                    }
                }
            }
    }

    private func clipBlock(_ clip: Clip) -> some View {
        let selected = selection == .clip(clip.id)
        return ClipTile(clip: clip, selected: selected, width: length(clip.duration), height: row)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("editclip")
            .onTapGesture {
                let start = project.start(of: project.clips.firstIndex { $0.id == clip.id } ?? 0)
                select(.clip(clip.id), start, start + clip.duration)
            }
            .overlay(alignment: .leading) {
                if selected {
                    handle(from: Int64(Double(clip.inPoint) / clip.speed)) { value in
                        store.update(clip.id) {
                            $0.inPoint = clamp(Int64(Double(value) * $0.speed), 0, $0.outPoint - ProjectStore.minClip)
                        }
                    }
                }
            }
            .overlay(alignment: .trailing) {
                if selected {
                    handle(from: Int64(Double(clip.outPoint) / clip.speed)) { value in
                        store.update(clip.id) {
                            $0.outPoint = clamp(Int64(Double(value) * $0.speed), $0.inPoint + ProjectStore.minClip, $0.sourceDuration)
                        }
                    }
                }
            }
    }

    private func block(_ title: String, _ color: Color, length ticks: Int64, selected: Bool) -> some View {
        Text(title)
            .font(.caption2)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .frame(width: length(ticks), height: row, alignment: .leading)
            .background(color.opacity(0.55), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(selected ? Color.yellow : .clear, lineWidth: 2))
            .contentShape(Rectangle())
    }

    private func handle(from base: Int64, _ apply: @escaping (Int64) -> Void) -> some View {
        Capsule()
            .fill(.yellow)
            .frame(width: 6, height: row - 8)
            .frame(width: 18, height: row)
            .contentShape(Rectangle())
            .highPriorityGesture(drag(from: base, apply))
    }

    private func drag(from base: Int64, _ apply: @escaping (Int64) -> Void) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .global)
            .onChanged { value in
                if dragBase == nil {
                    store.checkpoint()
                    player.player.pause()
                    dragBase = base
                }
                apply((dragBase ?? base) + ticks(Double(value.translation.width) / scale))
            }
            .onEnded { _ in dragBase = nil }
    }

    private func x(_ time: Int64) -> CGFloat { CGFloat(seconds(time) * scale) }
    private func length(_ time: Int64) -> CGFloat { max(14, CGFloat(seconds(time) * scale)) }
}

private struct Playhead: View {
    @ObservedObject var player: PlayerModel
    let scale: Double

    var body: some View {
        Rectangle()
            .fill(.red)
            .frame(width: 2)
            .frame(maxHeight: .infinity)
            .offset(x: CGFloat(seconds(player.time) * scale) - 1)
            .allowsHitTesting(false)
    }
}
