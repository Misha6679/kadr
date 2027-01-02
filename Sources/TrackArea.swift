import Combine
import SwiftUI

enum EditSelection: Equatable {
    case clip(Clip.ID)
    case overlay(Overlay.ID)
    case text(TextItem.ID)
    case music(MusicItem.ID)
}

/// Дорожки текста, наложений, видео и музыки в общем масштабе времени.
/// На странице Cut показана одна видеодорожка, управление на ней такое же.
struct TrackArea: View {
    enum Lane { case text, overlay, music }

    @EnvironmentObject private var store: ProjectStore
    let player: PlayerModel          // без наблюдения: дорожки не перерисовываются на каждом кадре
    @Binding var selection: EditSelection?
    var videoOnly = false
    /// Сколько места отвела страница: от этого зависит, нужно ли листать дорожки вверх и вниз.
    var height: CGFloat = 52
    /// Нажатие на пустую дорожку.
    var add: (Lane) -> Void = { _ in }

    @State private var scale: Double = 40   // точек на секунду
    @State private var pinchBase: Double?
    @State private var dragBase: Int64?
    @GestureState private var touching = false

    private let row: CGFloat = 30
    private let videoRow: CGFloat = 48
    private let rulerRow: CGFloat = 38   // по ней водят пальцем: ниже в неё трудно попасть
    private let gap: CGFloat = 4
    private let shortest = ticksPerSecond / 5

    private var project: Project { store.project }
    private var width: CGFloat { max(380, CGFloat(seconds(project.contentEnd) * scale) + 80) }

    var body: some View {
        ScrollViewReader { proxy in
            // Вбок едет всё вместе, вверх и вниз — только дорожки под линейкой. Одна лента на обе стороны ехала бы наискосок.
            ScrollView(.horizontal, showsIndicators: false) {
                ZStack(alignment: .topLeading) {
                    if videoOnly {
                        VStack(alignment: .leading, spacing: 0) {
                            anchors
                            videoTrack
                        }
                    } else {
                        VStack(alignment: .leading, spacing: gap) {
                            ruler
                            ScrollView(.vertical, showsIndicators: false) { lanes }
                                .scrollDisabled(lanesHeight <= height - rulerRow - gap)
                        }
                    }
                    Playhead(player: player, scale: scale, knob: !videoOnly)
                }
                .frame(width: width, alignment: .topLeading)
            }
            .contentMargins(.horizontal, videoOnly ? 0 : 8, for: .scrollContent)   // в начале ролика головка курсора видна целиком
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
        // Система может прервать жест без onEnded, например вторым пальцем: курсор бы замер, а следующая правка началась бы не оттуда.
        .onChange(of: touching) { _, active in
            guard !active else { return }
            dragBase = nil
            player.setScrubbing(false)
        }
    }

    private var lanes: some View {
        VStack(alignment: .leading, spacing: gap) {
            if project.overlays.isEmpty { emptyLane(.overlay, "Видео поверх видео", "pip") } else { overlayTrack }
            videoTrack
            if project.texts.isEmpty { emptyLane(.text, "Текст", "textformat") } else { textTrack }
            if project.music.isEmpty { emptyLane(.music, "Музыка", "music.note") } else { musicTrack }
        }
        .padding(.vertical, 2)   // иначе срезалась бы рамка выбранного клипа
    }

    private var lanesHeight: CGFloat {
        func rows(_ ranges: [(start: Int64, end: Int64)]) -> Int { (assignLanes(ranges).max() ?? 0) + 1 }
        let count = rows(project.overlays.map { ($0.start, $0.end) }) + rows(project.texts.map { ($0.start, $0.end) })
            + rows(project.music.map { ($0.start, $0.end) })
        return CGFloat(count) * (row + 2) + videoRow + 2 + 3 * gap + 4
    }

    /// Пустая дорожка — кнопка, а не просто место.
    private func emptyLane(_ lane: Lane, _ title: String, _ icon: String) -> some View {
        Button { add(lane) } label: {
            HStack(spacing: 5) {
                Image(systemName: "plus")
                Image(systemName: icon)
                Text(title)
                Spacer(minLength: 0)
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .frame(width: width, height: row + 2)
            .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(project.clips.isEmpty)
        .accessibilityLabel("Добавить на дорожку: \(title)")
    }

    // MARK: - Линейка

    /// Невидимые отметки секунд: по ним лента едет за воспроизведением.
    private var anchors: some View {
        HStack(spacing: 0) {
            ForEach(0..<max(1, Int(width / CGFloat(scale))), id: \.self) { second in
                Color.clear.frame(width: CGFloat(scale), height: 1).id("second\(second)")
            }
        }
    }

    private var ruler: some View {
        let count = Int(width / CGFloat(scale))
        let step = scale < 24 ? 5 : 1
        return HStack(spacing: 0) {
            ForEach(0..<count, id: \.self) { second in
                Text(second % step == 0 ? "\(second)" : "")
                    .font(.system(size: 14, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .padding(.leading, 4)
                    .padding(.bottom, 8)
                    .frame(width: CGFloat(scale), height: rulerRow, alignment: .leading)
                    .overlay(alignment: .bottomLeading) { Color.gray.frame(width: 1.5, height: 12) }
                    .overlay(alignment: .bottomLeading) {
                        if scale >= 36 { Color.gray.opacity(0.6).frame(width: 1, height: 6).offset(x: CGFloat(scale) / 2) }
                    }
                    .id("second\(second)")
            }
        }
        .frame(width: width, alignment: .leading)
        .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .updating($touching) { _, active, _ in active = true }
                .onChanged { value in
                    player.setScrubbing(true)
                    player.seek(clamp(ticks(Double(value.location.x) / scale), 0, project.duration))
                }
                .onEnded { _ in player.setScrubbing(false) }
        )
        .accessibilityElement()
        .accessibilityLabel("Линейка времени")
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
        return lane(count: 1, height: videoRow) {
            ForEach(Array(project.clips.enumerated()), id: \.element.id) { index, clip in
                // Выбранный сверху: у короткого клипа соседний закрыл бы ручку обрезки.
                clipBlock(clip).offset(x: x(starts[index])).zIndex(selection == .clip(clip.id) ? 1 : 0)
            }
            ForEach(Array(project.clips.enumerated()), id: \.element.id) { index, _ in
                if project.transitionLength(at: index) > 0 {
                    Image(systemName: "rectangle.righthalf.inset.filled")
                        .font(.caption2)
                        .padding(3)
                        .background(.black.opacity(0.7), in: Circle())
                        .offset(x: x(starts[index]), y: 14)
                        .allowsHitTesting(false)
                        .zIndex(2)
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

    private func lane<Content: View>(count: Int, height: CGFloat? = nil, @ViewBuilder content: () -> Content) -> some View {
        ZStack(alignment: .topLeading) {
            Color.white.opacity(0.05)
                .onTapGesture { selection = nil }
            content()
        }
        .frame(width: width, height: CGFloat(count) * ((height ?? row) + 2), alignment: .topLeading)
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
                    handle(from: item.start, tile: length(item.duration)) { value in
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
                    handle(from: item.end, tile: length(item.duration)) { value in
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
                    handle(from: item.start, tile: length(item.duration)) { value in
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
                    handle(from: item.end, tile: length(item.duration)) { value in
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
                    handle(from: item.start, tile: length(item.clip.duration)) { value in
                        store.updateOverlay(item.id) { $0.trimStart(to: value) }
                    }
                }
            }
            .overlay(alignment: .trailing) {
                if selected {
                    handle(from: item.end, tile: length(item.clip.duration)) { value in
                        store.updateOverlay(item.id) { $0.trimEnd(to: value) }
                    }
                }
            }
    }

    private func clipBlock(_ clip: Clip) -> some View {
        let selected = selection == .clip(clip.id)
        return ClipTile(clip: clip, selected: selected, width: length(clip.duration), height: videoRow)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(videoOnly ? "clip" : "editclip")
            .onTapGesture {
                let start = project.start(of: clip.id)
                select(.clip(clip.id), start, start + clip.duration)
            }
            // Перестановка: долгое нажатие и перетаскивание на другой клип.
            .draggable(clip.id.uuidString)
            .dropDestination(for: String.self) { ids, _ in
                guard let id = ids.first.flatMap(UUID.init(uuidString:)) else { return false }
                store.move(id, to: clip.id)
                return true
            }
            .overlay(alignment: .leading) {
                if selected {
                    handle(from: Int64(clip.played(at: clip.inPoint)), tile: length(clip.duration), height: videoRow, ended: { showEdge(clip.id, start: true) }) { value in
                        store.update(clip.id) {
                            $0.inPoint = clamp($0.source(played: Double(value)), 0, $0.outPoint - ProjectStore.minClip)
                        }
                    }
                    .accessibilityIdentifier("trimstart")
                }
            }
            .overlay(alignment: .trailing) {
                if selected {
                    handle(from: Int64(clip.played(at: clip.outPoint)), tile: length(clip.duration), height: videoRow, ended: { showEdge(clip.id, start: false) }) { value in
                        store.update(clip.id) {
                            $0.outPoint = clamp($0.source(played: Double(value)), $0.inPoint + ProjectStore.minClip, $0.sourceDuration)
                        }
                    }
                    .accessibilityIdentifier("trimend")
                }
            }
    }

    /// После обрезки показывает новый край клипа.
    private func showEdge(_ id: Clip.ID, start: Bool) {
        guard let clip = project.clips.first(where: { $0.id == id }) else { return }
        let from = project.start(of: id)
        player.seek(start ? from : from + clip.duration - ticksPerSecond / 30)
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

    /// tile — ширина самого элемента: у короткого две ручки по 20 точек легли бы друг на друга, и начало было бы не обрезать.
    private func handle(from base: Int64, tile: CGFloat, height: CGFloat? = nil, ended: @escaping () -> Void = {},
                        _ apply: @escaping (Int64) -> Void) -> some View {
        Capsule()
            .fill(.yellow)
            .frame(width: min(5, tile / 4), height: (height ?? row) - 12)
            .frame(width: min(20, tile / 2), height: height ?? row)
            .contentShape(Rectangle())
            .highPriorityGesture(drag(from: base, ended: ended, apply))
            .accessibilityElement()
            .accessibilityLabel("Край")
    }

    private func drag(from base: Int64, ended: @escaping () -> Void = {}, _ apply: @escaping (Int64) -> Void) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .global)
            .updating($touching) { _, active, _ in active = true }
            .onChanged { value in
                if dragBase == nil {
                    store.checkpoint()
                    player.player.pause()
                    dragBase = base
                }
                apply((dragBase ?? base) + ticks(Double(value.translation.width) / scale))
            }
            .onEnded { _ in
                dragBase = nil
                ended()
            }
    }

    private func x(_ time: Int64) -> CGFloat { CGFloat(seconds(time) * scale) }
    private func length(_ time: Int64) -> CGFloat { max(14, CGFloat(seconds(time) * scale)) }
}

private struct Playhead: View {
    @ObservedObject var player: PlayerModel
    let scale: Double
    /// Головка на линейке: видно, за что вести.
    let knob: Bool

    var body: some View {
        Rectangle()
            .fill(.red)
            .frame(width: 2)
            .frame(maxHeight: .infinity)
            .overlay(alignment: .top) {
                if knob { RoundedRectangle(cornerRadius: 4).fill(.red).frame(width: 12, height: 16) }
            }
            .offset(x: CGFloat(seconds(player.time) * scale) - 1)
            .allowsHitTesting(false)
    }
}
