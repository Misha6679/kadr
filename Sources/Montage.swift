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
/// целые слова, паузы, длина переходов, удары музыки, лицо в кадре.
enum Montage {
    struct Segment {
        var file: String
        var from: Double, to: Double   // секунды исходника
        var speed = 1.0
        var transition: TransitionKind?
        var text: String?
        var cover: (file: String, from: Double)?
    }

    static let shortest = ticksPerSecond * 2 / 5   // 0,4 с на экране

    static func build(_ segments: [Segment], in project: Project, _ library: Library) throws -> (project: Project, note: String) {
        let samples = Dictionary(project.footageClips.map { ($0.fileName, $0) }, uniquingKeysWith: { first, _ in first })
        let words = samples.mapValues { Guarded(library.footage[$0.fileName], language: library.language) }
        let kept = samples.mapValues { project.kept($0.fileName) }
        var result = project
        result.clips = []
        result.overlays = []
        result.texts = []
        result.sources = project.stock

        // Клипы каждого куска: их несколько, если внутри были паузы или место, вырезанное пользователем.
        var groups: [(segment: Segment, clips: Range<Int>)] = []
        for segment in segments {
            guard let sample = samples[segment.file], let guarded = words[segment.file] else { continue }
            let first = Int64(((library.footage[segment.file]?.first ?? 0) * Double(ticksPerSecond)).rounded(.up))
            let from = ticks(min(segment.from, segment.to)), to = ticks(max(segment.from, segment.to))
            let place = result.clips.count
            for part in kept[segment.file] ?? [] {
                var clip = fresh(sample)
                clip.speed = segment.speed
                clip.inPoint = max(from, part.lowerBound, first)
                clip.outPoint = min(to, part.upperBound)
                guard clip.outPoint - clip.inPoint >= ticksPerSecond * 3 / 10 else { continue }
                tidy(&clip, guarded, low: max(part.lowerBound, first), high: part.upperBound)
                if result.clips.count == place { clip.transition = segment.transition.map { Transition(kind: $0, duration: ticksPerSecond * 3 / 10) } }
                result.clips += speaks(clip, library) ? withoutPauses(clip, library.footage[segment.file]?.loud, guarded) : [clip]
            }
            if result.clips.count > place { groups.append((segment, place..<result.clips.count)) }
        }
        guard !result.clips.isEmpty else { throw ChatError.message("No usable segments: each needs at least 0.3 seconds inside the kept parts of the source") }
        var note = "Автомонтаж: кусков \(groups.count), длина "
        var remarks: [String] = []
        if groups.count < segments.count { remarks.append("негодных кусков пропущено: \(segments.count - groups.count)") }
        fitTransitions(&result.clips, words)

        // Песню могли поставить на место, до которого новый ролик не дотягивается: он вышел бы немым.
        if let start = result.music.map(\.start).min(), start >= result.duration {
            for index in result.music.indices { result.music[index].start -= start }
            remarks.append("музыка сдвинута к началу")
        }
        let beats = result.music.flatMap { item in library.tunes[item.fileName]?.rhythm.map { Self.beats($0, in: item) } ?? [] }.sorted()
        let moved = snap(&result, to: beats, kept, words, library)
        if moved > 0 { remarks.insert("в ритм попало склеек: \(moved)", at: 0) }

        let starts = result.starts
        for index in result.clips.indices {
            let clip = result.clips[index], start = starts[index], end = start + clip.duration
            result.clips[index].markers = clip.markers.filter { $0.time >= clip.inPoint && $0.time < clip.outPoint }
            // Под музыкой шум ветра и обрывки голосов только мешают. Но глушим, лишь когда она здесь и правда звучит.
            let covered = result.music.contains { $0.volume > 0 && $0.start <= start + 60 && $0.end >= end - 60 }
            if covered, library.footage[clip.fileName]?.isSilent(seconds(clip.inPoint), seconds(clip.outPoint), library.language) == true {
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
                clip.inPoint = clamp(wanted, part.lowerBound, max(part.lowerBound, part.upperBound - need))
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
        library.words(clip.fileName).contains { word in
            let middle = ticks(word.start + word.duration / 2)
            return middle >= clip.inPoint && middle < clip.outPoint
        }
    }

    // MARK: - Границы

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
