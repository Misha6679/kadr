import CoreGraphics
import Foundation

/// Места исходника, которые нельзя резать: слова или, если речь не распознана, громкие участки. Тики исходника.
struct Guarded {
    let spans: [Range<Int64>]
    private let middles: [Int64]   // середины самих слов, без запаса

    /// Запас 0,08 с до слова и 0,12 с после; если пауза короче, соседи делят её пополам.
    /// Участок длиннее 6 секунд — не слово, а сплошной звук: он ничего не запрещает.
    init(_ words: [Range<Int64>], before margin: Int64 = 48, after tail: Int64 = 72) {
        let words = words.filter { !$0.isEmpty }.sorted { $0.lowerBound < $1.lowerBound }
        var result: [Range<Int64>] = [], centers: [Int64] = []
        for (index, word) in words.enumerated() where word.upperBound - word.lowerBound <= 6 * ticksPerSecond {
            let before = index > 0 ? max(0, word.lowerBound - words[index - 1].upperBound) / 2 : margin
            let after = index + 1 < words.count ? max(0, words[index + 1].lowerBound - word.upperBound) / 2 : tail
            let from = max(0, word.lowerBound - min(margin, before)), to = word.upperBound + min(tail, after)
            guard to > from else { continue }
            result.append(from..<to)
            centers.append((word.lowerBound + word.upperBound) / 2)
        }
        spans = result
        middles = centers
    }

    init(_ footage: Footage?, language: String) {
        func ranges(_ spans: [Span]) -> [Range<Int64>] { spans.map { ticks($0.from)..<max(ticks($0.from), ticks($0.to)) } }
        if let footage, let heard = footage.speech[language], heard.done {
            // Там, где распознаватель сбоил, бережём громкие участки.
            var spans = heard.words.map { Span(from: $0.start, to: $0.end) }
            for gap in heard.missed {
                for span in footage.loud ?? [gap] where span.from < gap.to && span.to > gap.from {
                    spans.append(Span(from: max(span.from, gap.from), to: min(span.to, gap.to)))
                }
            }
            self.init(ranges(spans))
        } else {
            // У громких участков запас уже есть, второй закрыл бы настоящую паузу.
            self.init(ranges(footage?.loud ?? []), before: 0, after: 0)
        }
    }

    /// Слово, которое резала бы эта точка, целиком уходит в одну сторону. Сторону решает середина самого слова:
    /// по расстоянию до краёв с запасом короткое «я» или «не» на краю фразы выпадало бы.
    /// Запас, который не помещается между low и high, отбрасывается, а не выталкивает слово из куска.
    func nearest(_ time: Int64, low: Int64 = 0, high: Int64 = .max, _ fits: (Int64) -> Bool) -> Int64 {
        guard let index = spans.firstIndex(where: { $0.lowerBound < time && time < $0.upperBound }) else { return time }
        let from = clamp(spans[index].lowerBound, low, high), to = clamp(spans[index].upperBound, low, high)
        let sides = time <= middles[index] ? [from, to] : [to, from]
        return sides.first { abs($0 - time) <= 360 && fits($0) } ?? time
    }

    /// Начало ближайшего слова после этого места.
    func next(after time: Int64) -> Int64? { spans.first { $0.upperBound > time }.map { max(time, $0.lowerBound) } }
}

/// Сборка ролика из кусков исходников. Что взять и в каком порядке, решает Claude, а точную подгонку делает Kadr:
/// целые слова, паузы, длина переходов, удары музыки, лицо в кадре. Под музыку без речи Kadr сам решает и когда менять кадр.
enum Montage {
    struct Segment {
        var file: String
        var from: Double, to: Double   // секунды исходника
        var speed = 1.0
        var transition: TransitionKind?
        var text: String?
        var cover: (file: String, from: Double)?
        var moment: Double?            // кадр с листа: он должен попасть в ролик
        var slots = 1                  // сколько мест сетки занимает

        var middle: Double { moment ?? (from + to) / 2 }
    }

    /// Места для кадров под музыку: когда менять кадр, известно до того, как выбраны сами кадры.
    struct Grid: Equatable {
        var edges: [Int64]             // границы кадров, тики ролика, первая 0
        var start = 0.0                // с какой секунды песни она посчитана
        var sampled = 0                // сколько первых мест повторяют образец; 0 — образца нет
        var same = false               // в образце та же песня

        var count: Int { edges.count - 1 }
        var length: Int64 { edges.last ?? 0 }
    }

    static let shortest = ticksPerSecond * 2 / 5   // 0,4 с на экране

    static func build(_ list: [Segment], grid: Grid? = nil, in project: Project, _ library: Library) throws -> (project: Project, note: String) {
        let samples = Dictionary(project.footageClips.map { ($0.fileName, $0) }, uniquingKeysWith: { first, _ in first })
        let kept = samples.mapValues { project.kept($0.fileName) }
        if let grid { return try fill(list, grid, in: project, library, samples, kept) }
        let words = samples.mapValues { Guarded(library.footage[$0.fileName], language: library.language) }
        // Порядок фраз — это смысл, его не трогаем. А немые кадры с одного места подряд не ставим.
        // Если речь не распознана, тишиной это не считаем.
        let silent = list.allSatisfy { piece in
            library.footage[piece.file]?.isSilent(min(piece.from, piece.to), max(piece.from, piece.to), library.language) == true
        }
        let segments = silent ? apart(list, library) : list
        var result = project
        result.clips = []
        result.overlays = []
        result.texts = []
        result.sources = project.stock

        // Клипы каждого куска: их несколько, если внутри были паузы или место, вырезанное пользователем.
        var groups: [(segment: Segment, clips: Range<Int>)] = []
        var used: [String: [Range<Int64>]] = [:]
        var settled = 0
        for (number, segment) in segments.enumerated() {
            guard let sample = samples[segment.file], let guarded = words[segment.file] else { continue }
            let first = Int64(((library.footage[segment.file]?.first ?? 0) * Double(ticksPerSecond)).rounded(.up))
            var from = ticks(min(segment.from, segment.to)), to = ticks(max(segment.from, segment.to))
            var room: Range<Int64>?
            // Речь важнее камеры: кусок со словами остаётся на месте.
            if to > from, !speaks(from..<to, segment.file, library) {
                // Чужие места: уже занятые и те, что Claude просит дальше.
                let later = segments[(number + 1)...].filter { $0.file == segment.file && $0.from != $0.to }
                    .map { ticks(min($0.from, $0.to))..<max(ticks(min($0.from, $0.to)), ticks(max($0.from, $0.to))) }
                let (range, place) = settle(from..<to, library.footage[segment.file], kept[segment.file] ?? [], (used[segment.file] ?? []) + later,
                                            sample.markers, speed: segment.speed) { speaks($0, segment.file, library) }
                if abs(range.lowerBound - from) > 60 || abs(range.upperBound - to) > 60 { settled += 1 }
                (from, to, room) = (range.lowerBound, range.upperBound, place)
            }
            let place = result.clips.count
            for part in kept[segment.file] ?? [] {
                var clip = fresh(sample)
                clip.speed = segment.speed
                clip.inPoint = max(from, part.lowerBound, first)
                clip.outPoint = min(to, part.upperBound)
                guard clip.outPoint - clip.inPoint >= ticksPerSecond * 3 / 10 else { continue }
                let low = max(part.lowerBound, first, room?.lowerBound ?? 0), high = min(part.upperBound, room?.upperBound ?? .max)
                guard high - low >= ProjectStore.minClip else { continue }
                tidy(&clip, guarded, low: low, high: high)
                used[segment.file, default: []].append(clip.inPoint..<clip.outPoint)
                if result.clips.count == place { clip.transition = segment.transition.map { Transition(kind: $0, duration: ticksPerSecond * 3 / 10) } }
                result.clips += speaks(clip, library) ? withoutPauses(clip, library.footage[segment.file]?.loud, guarded) : [clip]
            }
            if result.clips.count > place { groups.append((segment, place..<result.clips.count)) }
        }
        guard !result.clips.isEmpty else { throw ChatError.message("No usable segments: each needs at least 0.3 seconds inside the kept parts of the source") }
        var note = "Автомонтаж: кусков \(groups.count), длина "
        var remarks: [String] = []
        if groups.count < segments.count { remarks.append("негодных кусков пропущено: \(segments.count - groups.count)") }
        if settled > 0 { remarks.append("начало и конец кадра уточнены: \(settled)") }
        fitTransitions(&result.clips, words)

        // Песню могли поставить на место, до которого новый ролик не дотягивается: он вышел бы немым.
        if let start = result.music.map(\.start).min(), start >= result.duration {
            for index in result.music.indices { result.music[index].start -= start }
            remarks.append("музыка сдвинута к началу")
        }
        // Песню подрезали под прежний ролик: новому она может быть нужна длиннее.
        if let item = leading(result), item.end < result.duration, silent || abs(item.end - project.duration) <= 60 {
            stretch(&result.music, item, to: result.duration)
        }
        let beats = result.music.flatMap { item in library.tunes[item.fileName]?.rhythm.map { Self.beats($0, in: item) } ?? [] }.sorted()
        let moved = snap(&result, to: beats, kept, words, library)
        if moved > 0 { remarks.insert("в ритм попало склеек: \(moved)", at: 0) }
        // Дальше конца песни немой ролик шёл бы в тишине.
        if silent, let end = result.music.filter({ $0.volume > 0 }).map(\.end).max(), end < result.duration, end >= 3 * ticksPerSecond {
            while result.clips.count > 1, let start = result.starts.last, start > end - shortest, let last = groups.last {
                result.clips.removeLast()
                groups.removeLast()
                if last.clips.count > 1 { groups.append((last.segment, last.clips.lowerBound..<last.clips.upperBound - 1)) }
            }
            if let last = result.clips.indices.last {
                result.clips[last].outPoint -= Int64(Double(max(0, result.duration - end)) * result.clips[last].speed)
            }
            remarks.append("конец подрезан по музыке")
        }

        let starts = result.starts
        for index in result.clips.indices {
            let clip = result.clips[index], start = starts[index], end = start + clip.duration
            result.clips[index].markers = clip.markers.filter { $0.time >= clip.inPoint && $0.time < clip.outPoint }
            // Под музыкой шум ветра и обрывки голосов только мешают. Но глушим, лишь когда она здесь и правда звучит.
            let covered = result.music.contains { $0.volume > 0 && $0.start <= start + 60 && $0.end >= end - 60 }
            // Смех и аплодисменты под музыкой оставляем: ради них этот кадр и взяли.
            if covered, let footage = library.footage[clip.fileName], footage.isSilent(seconds(clip.inPoint), seconds(clip.outPoint), library.language),
               !footage.reacts(seconds(clip.inPoint), seconds(clip.outPoint)) {
                result.clips[index].volume = 0
            }
            // Склейка внутри одного плана дёргает картинку: небольшой наезд превращает рывок в смену крупности.
            if index > 0, clip.fill, !clip.blurredBackground, clip.transition == nil, speaks(clip, library) {
                let last = result.clips[index - 1]
                if last.fileName == clip.fileName, last.outPoint != clip.inPoint, last.placement.scale == 1 { result.clips[index].placement.scale = 1.1 }
            }
            frame(&result.clips[index], library.footage[clip.fileName], result.aspect.renderSize)
        }

        for (segment, clips) in groups {
            let start = starts[clips.lowerBound], end = starts[clips.upperBound - 1] + result.clips[clips.upperBound - 1].duration
            if let text = segment.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                result.texts.append(TextItem(text: text, start: start, duration: min(end - start, 3 * ticksPerSecond), y: 0.22, size: 0.085))
            }
            if let cover = segment.cover, let sample = samples[cover.file] {
                // У конца файла перебивка начинается раньше, чтобы закрыть весь кусок.
                let wanted = ticks(cover.from), need = end - start
                let parts = kept[cover.file] ?? []
                guard let part = parts.first(where: { $0.contains(wanted) }) ?? parts.max(by: { $0.count < $1.count }) else { continue }
                var clip = fresh(sample)
                let ready = settle(wanted..<wanted + need, library.footage[cover.file], [part], [], sample.markers) { _ in false }.range
                clip.inPoint = clamp(ready.lowerBound, part.lowerBound, max(part.lowerBound, part.upperBound - need))
                clip.outPoint = min(part.upperBound, clip.inPoint + need)
                guard clip.outPoint - clip.inPoint >= ticksPerSecond / 2 else {
                    remarks.append("перебивка не поместилась")
                    continue
                }
                if clip.outPoint - clip.inPoint < need { remarks.append("перебивка короче куска") }
                clip.volume = 0
                clip.markers = []
                clip.fill = true
                clip.blurredBackground = false
                // Кадр по центру: наложение обрезается до сдвига, и сбоку выглянуло бы основное видео.
                result.overlays.append(Overlay(clip: clip, start: start))
            }
        }

        note += timeLabel(result.duration)
        if let end = result.music.map(\.end).max(), end < result.duration { remarks.append("музыка короче ролика") }
        return (result, ([note] + remarks).joined(separator: ", "))
    }

    // MARK: - Под музыку

    /// Сетка склеек. nil — нет ни разобранной музыки, ни образца.
    static func grid(_ project: Project, _ library: Library) -> Grid? {
        let sample = project.template.flatMap { $0.cuts.isEmpty ? nil : $0 }
        guard let item = leading(project), let tune = library.tunes[item.fileName] else {
            // Музыки нет, но образец есть: повторяем длину его кадров.
            guard let sample else { return nil }
            return grid(CutGrid.transfer(sample.cuts, length: sample.length, onto: [], from: 0, to: min(sample.length, 60)), from: 0, sampled: sample.length, project)
        }
        // Конец песни в проекте подрезан под прежний ролик, а этот собирается заново. Но на следующую песню не заходим.
        var from = seconds(item.inPoint)
        let room = min(seconds(item.sourceDuration), from + seconds(span(item, in: project.music)))
        guard let sample else {
            let to = min(room, from + 60)
            guard to - from >= 1 else { return nil }
            return grid(CutGrid.plan(tune.hits, rhythm: tune.rhythm, from: from, to: to), from: from, sampled: nil, project)
        }
        if let shift = CutGrid.offset(of: [UInt8](sample.pulse), in: [UInt8](tune.pulse)), shift < room - 1, shift + sample.length > from + 1 {
            // Песня та же: кадр меняется ровно там же, где в образце. Если он начинается с середины песни, начинаем оттуда же.
            if shift > from + 1 { from = shift }
            let to = min(room, from + 60), begin = max(from, shift), end = min(to, shift + sample.length)
            var edges = begin - from > 0.3 ? CutGrid.plan(tune.hits, rhythm: tune.rhythm, from: from, to: begin) : [from]
            let low: Double = begin + 0.1, high: Double = end - 0.1
            for cut in sample.cuts where cut + shift > low && cut + shift < high { edges.append(cut + shift) }
            edges.append(end)
            if to - end > 0.5 { edges += CutGrid.plan(tune.hits, rhythm: tune.rhythm, from: end, to: to).dropFirst() }
            var result = grid(edges, from: from, sampled: end, project)
            result?.same = true
            return result
        }
        let to = min(room, from + 60)
        guard to - from >= 1 else { return nil }
        // Сначала образец целиком, дальше, если песня длиннее, его ритм повторяется.
        let end = to - from > sample.length + 0.5 ? from + sample.length : to
        var edges = CutGrid.transfer(sample.cuts, length: sample.length, onto: tune.hits, from: from, to: end)
        if end < to { edges += CutGrid.transfer(sample.cuts, length: sample.length, onto: tune.hits, from: end, to: to).dropFirst() }
        return grid(edges, from: from, sampled: end, project)
    }

    /// Секунды песни -> кадры ролика. sampled — до какой секунды песни тянется образец.
    private static func grid(_ edges: [Double], from: Double, sampled: Double?, _ project: Project) -> Grid? {
        // Новый кадр должен быть виден вместе с ударом или на кадр раньше: опоздание глаз замечает сразу.
        let frame = ticksPerSecond / Int64(project.frameRate), rate = Double(project.frameRate)
        var places: [Int64] = [0]
        var count = 0
        for edge in edges.dropFirst() {
            let place = Int64(((edge - from) * rate + 0.15).rounded(.down)) * frame
            guard place - (places.last ?? 0) >= max(ProjectStore.minClip, 3 * frame) else { continue }
            places.append(place)
            if let sampled, edge <= sampled + 0.05 { count = places.count - 1 }
        }
        guard places.count > 1 else { return nil }
        return Grid(edges: places, start: from, sampled: count)
    }

    /// Песня, под которую собирается ролик: первая, а короткие звуковые эффекты не в счёт.
    private static func leading(_ project: Project) -> MusicItem? {
        let heard = project.music.filter { $0.volume > 0 }
        return heard.filter { $0.sourceDuration >= 5 * ticksPerSecond }.min { $0.start < $1.start } ?? heard.max { $0.sourceDuration < $1.sourceDuration }
    }

    /// Сколько песня может звучать до начала следующей.
    private static func span(_ item: MusicItem, in music: [MusicItem]) -> Int64 {
        let next = music.filter { $0.volume > 0 && $0.id != item.id && $0.sourceDuration >= 5 * ticksPerSecond && $0.start > item.start }.map(\.start).min()
        return next.map { $0 - item.start } ?? Int64.max / 4
    }

    private static func stretch(_ music: inout [MusicItem], _ item: MusicItem, to end: Int64) {
        guard let index = music.firstIndex(where: { $0.id == item.id }) else { return }
        let length = min(item.sourceDuration - item.inPoint, span(item, in: music), end - item.start)
        music[index].outPoint = max(item.outPoint, item.inPoint + length)
    }

    /// Длину и место каждого кадра задаёт сетка, куски её только заполняют.
    private static func fill(_ segments: [Segment], _ grid: Grid, in project: Project, _ library: Library, _ samples: [String: Clip],
                             _ kept: [String: [Range<Int64>]]) throws -> (project: Project, note: String) {
        let numbers = library.numbers()
        func place(_ pick: Segment) -> Int? { library.place(pick.file, at: pick.middle, numbers) }
        var waiting = apart(segments.filter { samples[$0.file] != nil }, library)
        var result = project
        result.clips = []
        result.overlays = []
        result.texts = []
        result.sources = project.stock
        var used: [String: [Range<Int64>]] = [:]
        var rooms: [Range<Int64>] = [], chosen: [Segment] = []
        var slot = 0
        var cursor: Int64 = 0
        /// Закрывает ли кадр это место. На несколько мест материала может не хватить, тогда он занимает меньше.
        func fitting(_ pick: Segment) -> (spot: Spot, last: Int)? {
            var last = min(slot + clamp(pick.slots, 1, 8), grid.count)
            while last > slot {
                if let spot = window(pick, grid.edges[last] - cursor, library.footage[pick.file], kept[pick.file] ?? [], used[pick.file] ?? []) { return (spot, last) }
                last -= 1
            }
            return nil
        }
        while slot < grid.count, !waiting.isEmpty {
            // Первый по порядку, который помещается и снят не там же, где предыдущий. Остальные ждут своего места.
            let before = chosen.last.flatMap(place)
            var taken: (index: Int, spot: Spot, last: Int)?
            for (index, pick) in waiting.enumerated() {
                let alike = before != nil && place(pick) == before
                if alike, taken != nil { continue }
                guard let found = fitting(pick) else { continue }
                taken = (index, found.spot, found.last)
                if !alike { break }
            }
            if taken == nil {
                // Целиком место не закрывает никто: берём самый длинный остаток, остальное дозаполнит следующий кадр.
                let rest = grid.edges[slot + 1] - cursor
                for (index, pick) in waiting.enumerated() {
                    guard let spot = scrap(pick, rest, library.footage[pick.file], kept[pick.file] ?? [], used[pick.file] ?? []) else { continue }
                    if let best = taken, best.spot.range.count >= spot.range.count { continue }
                    taken = (index, spot, rest - Int64(spot.range.count) < ticksPerSecond * 15 / 100 ? slot + 1 : slot)
                }
            }
            guard let found = taken, let sample = samples[waiting[found.index].file] else { break }
            let pick = waiting.remove(at: found.index)
            var clip = fresh(sample)
            clip.speed = found.spot.speed
            clip.inPoint = found.spot.range.lowerBound
            clip.outPoint = found.spot.range.upperBound
            used[pick.file, default: []].append(found.spot.range)
            rooms.append(found.spot.room)
            chosen.append(pick)
            result.clips.append(clip)
            cursor += clip.duration
            slot = found.last
        }
        guard !result.clips.isEmpty else { throw ChatError.message("No usable segments: none of the chosen moments has free material") }

        blend(&result.clips, chosen, rooms)
        let places = chosen.map(place), song = leading(project)
        var alike = 0
        for index in result.clips.indices {
            let clip = result.clips[index], footage = library.footage[clip.fileName]
            result.clips[index].markers = clip.markers.filter { $0.time >= clip.inPoint && $0.time < clip.outPoint }
            // Голоса и шум съёмки под музыкой мешают, а смех и аплодисменты оживляют.
            if song != nil, footage?.reacts(seconds(clip.inPoint), seconds(clip.outPoint)) != true { result.clips[index].volume = 0 }
            // Других ракурсов не нашлось: хотя бы меняем крупность, чтобы кадр не казался тем же.
            if index > 0, let place = places[index], places[index - 1] == place {
                alike += 1
                if clip.fill, !clip.blurredBackground, result.clips[index - 1].placement.scale == 1 { result.clips[index].placement.scale = 1.3 }
            }
            frame(&result.clips[index], footage, result.aspect.renderSize)
        }
        let starts = result.starts
        var next = result.duration
        for (index, pick) in chosen.enumerated().reversed() {
            guard let text = pick.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { continue }
            // В быстром ритме надпись держится дольше своего кадра: за полсекунды её не прочесть. Но следующую не закрывает.
            let length = min(max(result.clips[index].duration, 2 * ticksPerSecond), 3 * ticksPerSecond, next - starts[index])
            result.texts.insert(TextItem(text: text, start: starts[index], duration: length, y: 0.22, size: 0.085), at: 0)
            next = starts[index]
        }
        if let song, let index = result.music.firstIndex(where: { $0.id == song.id }) {
            result.music[index].start = 0
            result.music[index].inPoint = ticks(grid.start)
            result.music[index].outPoint = min(song.sourceDuration, ticks(grid.start) + result.duration)
            result.music[index].fadeOut = min(song.fadeOut, result.duration / 3)
        }

        var remarks = ["Автомонтаж \(song == nil ? "по образцу" : "под музыку"): кадров \(result.clips.count), длина \(timeLabel(result.duration))"]
        if grid.sampled > 0 { remarks.append(grid.same ? "склейки там же, где в образце" : "длина кадров как в образце") }
        if alike > 0 { remarks.append("рядом остались похожие кадры: \(alike), не хватило разных ракурсов") }
        // Лишние кадры, когда все места заняты, — не потеря.
        let lost = segments.count - chosen.count
        if lost > 0, slot < grid.count { remarks.append("не подошло кадров: \(lost)") }
        return (result, remarks.joined(separator: ", "))
    }

    private struct Spot {
        var range: Range<Int64>, room: Range<Int64>
        var speed: Double
    }

    /// Рабочая часть плана вокруг выбранного кадра; без замеров камеры — сам план.
    private static func room(_ pick: Segment, _ footage: Footage?, _ kept: [Range<Int64>]) -> Range<Int64>? {
        let moment = ticks(pick.middle), first = Int64(((footage?.first ?? 0) * Double(ticksPerSecond)).rounded(.up))
        func far(_ range: Range<Int64>) -> Int64 { max(0, range.lowerBound - moment, moment - range.upperBound) }
        let parts = kept.map { max($0.lowerBound, first)..<max($0.lowerBound, first, $0.upperBound) }
        guard let part = parts.min(by: { far($0) < far($1) }), !part.isEmpty else { return nil }
        var spans = footage?.takes?.map { Span(from: $0.from, to: $0.to) } ?? []
        if let footage, footage.takes == nil {
            var shot: Int?
            for piece in footage.pieces {
                if shot == piece.shot { spans[spans.count - 1].to = piece.to } else { spans.append(Span(from: piece.from, to: piece.to)) }
                shot = piece.shot
            }
        }
        let ready = spans.map { span -> Range<Int64> in
            let low = max(part.lowerBound, Int64((span.from * Double(ticksPerSecond)).rounded(.up)))
            return low..<max(low, min(part.upperBound, ticks(span.to)))
        }.filter { !$0.isEmpty }
        // Обрывок рабочей части хуже того, что оставил пользователь.
        guard let near = ready.min(by: { far($0) < far($1) }), far(near) <= ticksPerSecond / 2,
              Int64(near.count) >= min(ticksPerSecond * 6 / 10, Int64(part.count)) else { return part }
        return near
    }

    /// Отрезок исходника вокруг выбранного кадра, который ещё не показывали. nil — столько материала рядом нет.
    private static func window(_ pick: Segment, _ length: Int64, _ footage: Footage?, _ kept: [Range<Int64>], _ used: [Range<Int64>]) -> Spot? {
        guard length > 0, let room = Self.room(pick, footage, kept) else { return nil }
        let moment = ticks(pick.middle)
        func free(_ need: Int64) -> Range<Int64>? {
            guard need >= ProjectStore.minClip, need <= Int64(room.count) else { return nil }
            func fitted(_ start: Int64) -> Int64 { clamp(start, room.lowerBound, room.upperBound - need) }
            func shown(_ start: Int64) -> Int64 {
                used.map { min($0.upperBound, start + need) - max($0.lowerBound, start) }.max() ?? 0
            }
            // Выбранный кадр чуть ближе к началу: за первые доли секунды глаз только находит, куда смотреть.
            let anchor = fitted(moment - need * 2 / 5)
            let starts = [anchor] + used.flatMap { [fitted($0.upperBound), fitted($0.lowerBound - need)] }
            return starts.filter { shown($0) <= need / 10 }.min { abs($0 - anchor) < abs($1 - anchor) }.map { $0..<$0 + need }
        }
        if let range = free(Int64((Double(length) * pick.speed).rounded())) { return Spot(range: range, room: room, speed: pick.speed) }
        // Материала чуть меньше, чем нужно: лёгкое замедление незаметно.
        let slow = Double(room.count) / Double(length)
        if slow >= 0.6, slow < pick.speed, let range = free(Int64(room.count)) { return Spot(range: range, room: room, speed: slow) }
        return nil
    }

    /// Самый длинный ещё не показанный кусок рабочей части, не длиннее length и не короче 0,3 с.
    private static func scrap(_ pick: Segment, _ length: Int64, _ footage: Footage?, _ kept: [Range<Int64>], _ used: [Range<Int64>]) -> Spot? {
        guard let room = Self.room(pick, footage, kept) else { return nil }
        var best: Range<Int64>?
        var from = room.lowerBound
        for busy in used.filter({ $0.overlaps(room) }).sorted(by: { $0.lowerBound < $1.lowerBound }) + [room.upperBound..<room.upperBound] {
            let gap = from..<max(from, min(busy.lowerBound, room.upperBound))
            if gap.count > best?.count ?? 0 { best = gap }
            from = max(from, busy.upperBound)
        }
        guard let found = best, length > 0, Int64(found.count) >= ticksPerSecond * 3 / 10 else { return nil }
        return Spot(range: found.lowerBound..<min(found.upperBound, found.lowerBound + length), room: room, speed: 1)
    }

    /// Переходы на длинных кадрах: оба соседа чуть длиннее, а середина перехода остаётся на ударе.
    private static func blend(_ clips: inout [Clip], _ chosen: [Segment], _ rooms: [Range<Int64>]) {
        let half: Int64 = 60
        for index in clips.indices.dropFirst() {
            guard let kind = chosen[index].transition else { continue }
            let a = clips[index - 1], b = clips[index]
            guard a.speed == 1, b.speed == 1, min(a.duration, b.duration) >= ticksPerSecond * 6 / 10,
                  a.outPoint + half <= rooms[index - 1].upperBound, b.inPoint - half >= rooms[index].lowerBound else { continue }
            clips[index - 1].outPoint += half
            clips[index].inPoint -= half
            clips[index].transition = Transition(kind: kind, duration: 2 * half)
        }
    }

    /// Разводит куски с одного места съёмки.
    private static func apart(_ segments: [Segment], _ library: Library) -> [Segment] {
        let numbers = library.numbers()
        return spread(segments.map { library.place($0.file, at: $0.middle, numbers) }).map { segments[$0] }
    }

    /// Порядок, в котором рядом не стоят кадры с одного места: они выглядят как один кадр с рывком.
    /// Меняет как можно меньше, последний кадр трогает только в крайнем случае.
    static func spread(_ places: [Int?]) -> [Int] {
        var order = Array(places.indices)
        func clash(_ a: Int, _ b: Int) -> Bool { places[a] != nil && places[a] == places[b] }
        guard order.count > 2 else { return order }
        for index in 1..<order.count where clash(order[index - 1], order[index]) {
            let before = order[index - 1]
            let later = (index + 1..<order.count).filter { !clash(before, order[$0]) }
            let inside = later.filter { $0 < order.count - 1 }
            // Ближайший, который не повторяет и предпоследний кадр.
            let fresh = index > 1 ? inside.first { !clash(order[index - 2], order[$0]) } : inside.first
            if let spot = fresh ?? inside.first ?? later.first {
                let piece = order.remove(at: spot)
                order.insert(piece, at: index)
                continue
            }
            // Дальше только то же место: переносим этот кадр назад, где соседи другие.
            let piece = order[index]
            if let spot = (1..<index).last(where: { !clash(order[$0 - 1], piece) && !clash(order[$0], piece) }) {
                order.remove(at: index)
                order.insert(piece, at: spot)
            }
        }
        return order
    }

    /// Чистый клип того же файла: цвет, эффекты и громкость остаются, прежний монтаж — нет.
    private static func fresh(_ sample: Clip) -> Clip {
        var clip = sample
        clip.id = UUID()
        clip.speed = 1
        clip.ramp = []
        clip.placement = Placement()
        clip.keyframes = []
        clip.transition = nil
        return clip
    }

    private static func speaks(_ clip: Clip, _ library: Library) -> Bool {
        clip.outPoint > clip.inPoint && speaks(clip.inPoint..<clip.outPoint, clip.fileName, library)
    }

    private static func speaks(_ range: Range<Int64>, _ file: String, _ library: Library) -> Bool {
        library.words(file).contains { range.contains(ticks($0.start + $0.duration / 2)) }
    }

    // MARK: - Границы

    /// Переносит кусок без речи туда, где камера уже готова и ещё не опускается. Длина по возможности та же.
    /// taken — места этого файла в других кусках: показывать одно и то же дважды нельзя. speaks — есть ли в промежутке слова.
    /// room — рабочая часть, за которую этот кусок выходить не должен; nil — переносить некуда или незачем.
    static func settle(_ wanted: Range<Int64>, _ footage: Footage?, _ kept: [Range<Int64>], _ taken: [Range<Int64>], _ markers: [Marker],
                       speed: Double = 1, speaks: (Range<Int64>) -> Bool) -> (range: Range<Int64>, room: Range<Int64>?) {
        // Обрывок рабочей части короче 0,8 с хуже куска, который просили.
        let least = min(Int64(wanted.count), Int64(0.8 * Double(ticksPerSecond) * speed))
        var rooms: [Range<Int64>] = []
        for take in footage?.takes ?? [] {
            for part in kept {
                let low = max(part.lowerBound, Int64((take.from * Double(ticksPerSecond)).rounded(.up))), high = min(part.upperBound, ticks(take.to))
                if high - low >= max(shortest, least) { rooms.append(low..<high) }
            }
        }
        // Меньше нуля — расстояние между промежутками.
        func common(_ a: Range<Int64>, _ b: Range<Int64>) -> Int64 { min(a.upperBound, b.upperBound) - max(a.lowerBound, b.lowerBound) }
        guard let room = rooms.max(by: { common($0, wanted) < common($1, wanted) }) else { return (wanted, nil) }
        // Автор сам отметил место вне рабочей части: значит, оно ему нужно.
        if markers.contains(where: { wanted.contains($0.time) && !room.contains($0.time) }) { return (wanted, nil) }

        var range = wanted
        if !(room.lowerBound <= wanted.lowerBound && wanted.upperBound <= room.upperBound) {
            let length = Int64(min(wanted.count, room.count))
            func fitted(_ start: Int64) -> Range<Int64> {
                let from = clamp(start, room.lowerBound, room.upperBound - length)
                return from..<from + length
            }
            let allowed = max(60, taken.map { common($0, wanted) }.max() ?? 0)   // столько повтора просил сам Claude
            func free(_ range: Range<Int64>) -> Bool { !speaks(range) && !taken.contains { common($0, range) > allowed } }
            let places = [fitted(wanted.lowerBound)] + taken.flatMap { [fitted($0.upperBound), fitted($0.lowerBound - length)] }
            let inside = max(room.lowerBound, wanted.lowerBound)..<max(room.lowerBound, wanted.lowerBound, min(room.upperBound, wanted.upperBound))
            if let place = places.filter(free).min(by: { abs($0.lowerBound - wanted.lowerBound) < abs($1.lowerBound - wanted.lowerBound) }) {
                range = place
            } else if Int64(inside.count) >= least / 2, Int64(inside.count) >= shortest {
                range = inside            // свободного места нет: оставляем ту часть куска, где камера готова
            } else {
                return (wanted, nil)
            }
        }
        // Улыбку или смех не обрываем на самом сильном месте, но и соседний кусок не повторяем.
        let peaks = (footage?.feelings(seconds(range.lowerBound), seconds(range.upperBound)) ?? []).map { ticks($0.peak) }
        if let peak = peaks.first(where: { $0 > range.upperBound - 150 && $0 <= range.upperBound }) {
            let next = taken.map(\.lowerBound).filter { $0 >= range.upperBound }.min() ?? .max
            range = range.lowerBound..<max(range.upperBound, min(room.upperBound, next, peak + 240))
        }
        if let peak = peaks.first(where: { $0 >= range.lowerBound && $0 < range.lowerBound + 60 }) {
            let last = taken.map(\.upperBound).filter { $0 <= range.lowerBound }.max() ?? 0
            range = min(range.lowerBound, max(room.lowerBound, last, peak - 180))..<range.upperBound
        }
        return (range, room)
    }

    /// Минимум и целые слова.
    static func tidy(_ clip: inout Clip, _ words: Guarded, low: Int64, high: Int64) {
        let need = min(max(ProjectStore.minClip, Int64((Double(shortest) * clip.speed).rounded(.up))), high - low)
        let start = clamp(clip.inPoint, low, high - need)
        let end = clamp(clip.outPoint, start + need, high)
        let begin = words.nearest(start, low: low, high: high) { end - $0 >= need }
        clip.inPoint = begin
        clip.outPoint = words.nearest(end, low: low, high: high) { $0 - begin >= need }
    }

    /// Вырезает паузы внутри речи. Громкие участки взяты с запасом, поэтому короткий вдох между фразами остаётся.
    static func withoutPauses(_ clip: Clip, _ loud: [Span]?, _ words: Guarded) -> [Clip] {
        guard let loud else { return [clip] }
        let need = Int64((Double(shortest) * clip.speed).rounded(.up))
        var parts: [Range<Int64>] = []
        for span in loud {
            let from = max(clip.inPoint, ticks(span.from)), to = min(clip.outPoint, ticks(span.to))
            guard to > from else { continue }
            if let last = parts.last {
                let gap = last.upperBound..<from
                // Тихое слово внутри паузы распознаватель мог и услышать.
                let quietWord = words.spans.contains { $0.upperBound > gap.lowerBound + 120 && $0.lowerBound + 120 < gap.upperBound }
                if gap.count < 300 || quietWord || last.count < need || to - from < need {
                    parts[parts.count - 1] = last.lowerBound..<to
                    continue
                }
            }
            parts.append(from..<to)
        }
        guard let first = parts.first, let last = parts.last, parts.count > 1 || Int64(first.count) >= need else { return [clip] }
        // Тихое слово на краю куска распознаватель тоже слышал: «не надо так» нельзя превратить в «надо так».
        let opening = words.spans.first { $0.upperBound > clip.inPoint && $0.lowerBound + 120 < first.lowerBound }?.lowerBound ?? first.lowerBound
        let ending = words.spans.last { $0.lowerBound < clip.outPoint && $0.upperBound > last.upperBound + 120 }?.upperBound ?? last.upperBound
        parts[0] = max(clip.inPoint, min(opening, first.lowerBound))..<parts[0].upperBound
        parts[parts.count - 1] = parts[parts.count - 1].lowerBound..<min(clip.outPoint, max(ending, last.upperBound))
        return parts.enumerated().map { index, part in
            var piece = clip
            piece.inPoint = part.lowerBound
            piece.outPoint = part.upperBound
            if index > 0 {
                piece.id = UUID()
                piece.transition = nil
            }
            return piece
        }
    }

    /// Переход той длины, которую Project не сократит и которая не глушит слова.
    static func fitTransitions(_ clips: inout [Clip], _ words: [String: Guarded]) {
        for index in clips.indices {
            guard var transition = clips[index].transition else { continue }
            clips[index].transition = nil
            guard index > 0 else { continue }
            let a = clips[index - 1], b = clips[index]
            var length = min(transition.duration, a.duration / 2, b.duration / 2)
            let spoken = words[a.fileName]?.spans.filter { $0.overlaps(a.inPoint..<a.outPoint) } ?? []
            if let last = spoken.map(\.upperBound).max() {
                length = min(length, 2 * Int64(Double(max(0, a.outPoint - last)) / a.speed))
            }
            let next = words[b.fileName]?.spans.filter { $0.overlaps(b.inPoint..<b.outPoint) } ?? []
            if let first = next.map(\.lowerBound).min() {
                length = min(length, 2 * Int64(Double(max(0, first - b.inPoint)) / b.speed))
            }
            guard length >= ticksPerSecond / 10 else { continue }   // короче 0,1 с — просто склейка
            transition.duration = length
            clips[index].transition = transition
        }
    }

    // MARK: - Ритм

    /// Удары музыки на таймлайне.
    static func beats(_ rhythm: Rhythm, in music: MusicItem) -> [Int64] {
        rhythm.beats.map { music.start + ticks($0) - music.inPoint }.filter { $0 > music.start && $0 < music.end }
    }

    /// Двигает концы клипов без речи так, чтобы видимая склейка (середина перехода) попала на удар.
    /// Идёт слева направо: начало клипа уже окончательное. Возвращает число попавших склеек.
    static func snap(_ project: inout Project, to beats: [Int64], _ kept: [String: [Range<Int64>]],
                     _ words: [String: Guarded], _ library: Library) -> Int {
        guard !beats.isEmpty else { return 0 }
        let frame = ticksPerSecond / Int64(project.frameRate)
        var moved = 0
        for index in project.clips.indices.dropFirst() {
            let clip = project.clips[index - 1], next = project.clips[index]
            if speaks(clip, library) { continue }
            let start = project.start(of: index - 1)
            let own = project.transitionLength(at: index - 1), overlap = project.transitionLength(at: index)
            let cut = start + clip.duration - overlap + overlap / 2
            let room = min(ticksPerSecond * 35 / 100, clip.duration * 3 / 10)
            let least = max(shortest, 2 * own, 2 * overlap)
            // Не заходим на соседний план, на начало речи, на вырезанное пользователем и на то, что покажет следующий клип.
            var last = kept[clip.fileName]?.first { $0.lowerBound <= clip.inPoint && $0.upperBound >= clip.outPoint }?.upperBound ?? clip.outPoint
            if let footage = library.footage[clip.fileName] {
                last = min(last, max(clip.outPoint, ticks(footage.shotEnd(at: seconds(clip.outPoint - 1)))))
            }
            if let speech = words[clip.fileName]?.next(after: clip.outPoint) { last = min(last, speech) }
            if next.fileName == clip.fileName, next.inPoint >= clip.outPoint { last = min(last, next.inPoint) }
            var best: (cost: Int64, end: Int64)?
            for beat in beats where abs(beat - cut) <= room {
                let place = (beat + frame / 2) / frame * frame
                let length = place - overlap / 2 + overlap - start
                let end = clip.inPoint + Int64(Double(length) * clip.speed)
                guard length >= least, end <= last, words[clip.fileName]?.nearest(end, { _ in true }) ?? end == end, end - clip.inPoint >= ProjectStore.minClip else { continue }
                if best.map({ abs(place - cut) < $0.cost }) ?? true { best = (abs(place - cut), end) }
            }
            guard let best else { continue }
            project.clips[index - 1].outPoint = best.end
            moved += 1
        }
        return moved
    }

    // MARK: - Кадр

    /// Сдвигает обрезанный кадр к лицу. Без разбора или запаса по ширине ставит его по центру.
    private static func frame(_ clip: inout Clip, _ footage: Footage?, _ canvas: CGSize) {
        guard clip.fill, !clip.blurredBackground, clip.keyframes.isEmpty else { return }
        clip.placement.x = 0
        guard let footage, let focus = footage.focus(seconds(clip.inPoint), seconds(clip.outPoint)) else { return }
        let x = shift(toward: focus, source: CGSize(width: footage.width, height: footage.height), canvas: canvas, scale: clip.placement.scale)
        if abs(x) >= 0.03 { clip.placement.x = x }
    }

    /// Смена формата: сдвиги, посчитанные под прежний кадр, в новом открыли бы чёрную полосу.
    static func reframe(_ project: inout Project) {
        guard !project.sources.isEmpty else { return }
        for index in project.clips.indices where project.clips[index].placement.scale >= 1 {
            frame(&project.clips[index], Library.read(Footage.self, project.clips[index].fileName), project.aspect.renderSize)
        }
    }

    /// Сдвиг клипа, при котором точка u (0...1 по ширине повёрнутого исходника) встаёт в середину кадра.
    static func shift(toward u: Double, source: CGSize, canvas: CGSize, scale: Double = 1) -> Double {
        guard source.width > 0, source.height > 0 else { return 0 }
        let fit = max(canvas.width / source.width, canvas.height / source.height)
        let width = Double(source.width * fit / canvas.width) * scale   // ширина картинки в ширинах кадра
        let limit = clamp((width - 1) / 2, 0, 1)                        // 1 — предел x в командах чата
        return clamp((0.5 - u) * width, -limit, limit)
    }

    // MARK: - Субтитры

    /// Строки субтитров из уже распознанных слов. nil, если для звучащих клипов слов ещё нет: тогда нужно распознавание.
    static func captions(_ project: Project, _ library: Library) -> [TextItem]? {
        // Голос в наложении слышен, а слов оттуда здесь нет.
        guard project.overlays.allSatisfy({ $0.clip.volume == 0 }) else { return nil }
        for clip in project.clips where clip.volume > 0 {
            guard let footage = library.footage[clip.fileName], footage.listened else { return nil }
            guard footage.hasSound else { continue }
            guard let heard = footage.speech[library.language], heard.done else { return nil }
            let from = seconds(clip.inPoint), to = seconds(clip.outPoint)
            if heard.missed.contains(where: { $0.from < to && $0.to > from }) { return nil }
        }
        let starts = project.starts
        var result: [TextItem] = []
        for (index, clip) in project.clips.enumerated() where clip.volume > 0 {
            let into = project.transitionLength(at: index), out = project.transitionLength(at: index + 1)
            let from = starts[index] + into / 2, to = starts[index] + clip.duration - (out - out / 2)
            var heard: [Captioner.Word] = []
            for word in library.words(clip.fileName) {
                let a = ticks(word.start), b = ticks(word.end), middle = (a + b) / 2
                // Сначала отбор, потом перевод времени: offset(of:) прижимает чужие слова к краю клипа.
                guard middle >= clip.inPoint, middle < clip.outPoint else { continue }
                let place = starts[index] + clip.offset(of: middle)
                guard place >= from, place < to else { continue }
                let begin = max(from, starts[index] + clip.offset(of: a)), end = min(to, starts[index] + clip.offset(of: b))
                heard.append(Captioner.Word(word.text, seconds(begin), seconds(end - begin)))
            }
            // По клипу отдельно: строка не должна склеивать слова из разных кусков.
            result += Captioner.group(heard, limit: to)
        }
        return result
    }
}
