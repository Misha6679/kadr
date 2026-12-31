import AVFoundation
import Speech

/// Автосубтитры через системное распознавание речи.
enum Captioner {
    typealias Recognizer = SFSpeechRecognizer
    private static let rate = 16000.0

    struct Word: Codable, Equatable {
        var text: String
        var start: Double
        var duration: Double
        var end: Double { start + duration }

        init(_ text: String, _ start: Double, _ duration: Double) {
            self.text = text
            self.start = start
            self.duration = duration
        }
    }

    static func captions(for project: Project, locale: Locale) async throws -> [TextItem] {
        let engine = try await recognizer(locale)
        let audio = try await speechAudio(project)
        defer { try? FileManager.default.removeItem(at: audio) }
        let sound = try await SoundFile.read(audio, from: 0, to: seconds(project.duration), rate: rate, channels: 1)[0]
        let loud = Loudness.active(sound, rate: rate)?.map { Span(from: $0.lowerBound, to: $0.upperBound) }
        let heard = try await words(in: sound, rate: rate, loud: loud, after: Footage.Heard(), with: engine) { _, _ in }
        // Неполные субтитры без предупреждения хуже, чем никаких: прежние при этом стёрлись бы.
        if !heard.missed.isEmpty {
            let places = heard.missed.map { "\(timeLabel(ticks($0.from)))-\(timeLabel(ticks($0.to)))" }.joined(separator: ", ")
            throw EditorError.speech("часть речи не распознана (\(places)). Попробуйте ещё раз.")
        }
        return group(heard.words, limit: project.duration)
    }

    static func recognizer(_ locale: Locale) async throws -> Recognizer {
        let status = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        guard status == .authorized else {
            throw EditorError.speech("нет разрешения. Включите распознавание речи в Настройках.")
        }
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            throw EditorError.speech("этот язык сейчас недоступен.")
        }
        return recognizer
    }

    // MARK: - Распознавание

    /// Слова со временем файла: start — с какой секунды начинается звук. Звук идёт частями между паузами: одним куском
    /// распознавание на устройстве теряет текст до длинной паузы, а на сервере задача ограничена минутой.
    /// after — готовое с прошлого раза, save получает каждый новый шаг и долю сделанного.
    static func words(in sound: [Float], rate: Double, start: Double = 0, loud: [Span]?, after ready: Footage.Heard,
                      with recognizer: Recognizer, save: (Footage.Heard, Double) async -> Void) async throws -> Footage.Heard {
        var result = ready
        let again = ready.missed   // прошлые неудачи пробуем заново
        result.missed = []
        result.done = false
        var trouble: Error?, row = 0
        let inside = loud?.map { Span(from: $0.from - start, to: $0.to - start) }
        let pieces = parts(of: sound, rate: rate, loud: inside)
        for (index, part) in pieces.enumerated() {
            try Task.checkCancellation()
            let from = start + Double(part.lowerBound) / rate, to = start + Double(part.upperBound) / rate
            guard to > ready.until + 0.01 || again.contains(where: { $0.from < to - 0.01 && $0.to > from + 0.01 }) else { continue }
            var found: [Word]?
            do {
                found = try await recognize(Array(sound[part]), rate: rate, with: recognizer)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Одна сбойная часть не должна стоить всей речи. А две подряд — это уже сеть или сам распознаватель:
                // останавливаемся, готовое сохранено, в следующий раз продолжим отсюда.
                do { found = try await recognize(Array(sound[part]), rate: rate, with: recognizer) } catch let second {
                    row += 1
                    if second is CancellationError || row >= 2 { throw second }
                    trouble = second
                    result.missed.append(Span(from: from, to: to))
                    continue
                }
            }
            row = 0
            result.words += (found ?? []).map { trimmed(Word($0.text, from + $0.start, $0.duration), loud) }
            result.until = max(result.until, to)
            var state = result
            state.missed += again.filter { $0.from >= to - 0.01 }
            await save(state, Double(index + 1) / Double(pieces.count))
        }
        if result.words.isEmpty, let trouble { throw trouble }
        result.words.sort { $0.start < $1.start }
        result.done = true
        return result
    }

    /// Последнему слову перед паузой распознаватель нередко приписывает и саму паузу.
    static func trimmed(_ word: Word, _ loud: [Span]?) -> Word {
        guard let span = loud?.last(where: { $0.from <= word.start + 0.1 }), word.start < span.to, word.end > span.to else { return word }
        return Word(word.text, word.start, max(0.05, span.to - word.start))
    }

    /// Части не длиннее 50 секунд, разделённые паузами от 0,7 секунды. Сплошной звук режется в самом тихом месте.
    static func parts(of sound: [Float], rate: Double, loud: [Span]?) -> [Range<Int>] {
        let end = Double(sound.count) / rate, longest = 50.0
        var spans: [Span] = []
        for span in loud ?? [Span(from: 0, to: end)] {
            if let last = spans.last, span.from - last.to < 0.7, span.to - last.from <= longest {
                spans[spans.count - 1].to = span.to
            } else {
                spans.append(span)
            }
        }
        var result: [Range<Int>] = []
        for (index, span) in spans.enumerated() {
            // Поля помогают распознать первое и последнее слово, но не заходят на соседнюю часть.
            let before = index > 0 ? (spans[index - 1].to + span.from) / 2 : 0
            let after = index + 1 < spans.count ? (span.to + spans[index + 1].from) / 2 : end
            var from = Int(max(before, span.from - 0.2) * rate)
            let to = min(sound.count, Int(min(after, span.to + 0.2) * rate))
            while Double(to - from) / rate > longest {
                let window: Range<Int> = from + Int((longest - 10) * rate)..<from + Int(longest * rate)
                let cut = quietest(sound, window, rate)
                result.append(from..<cut)
                from = cut
            }
            if to > from { result.append(from..<to) }
        }
        return result
    }

    private static func quietest(_ sound: [Float], _ range: Range<Int>, _ rate: Double) -> Int {
        let size = Int(rate * 0.1)
        let starts = stride(from: range.lowerBound, to: range.upperBound - size, by: size)
        var best = range.lowerBound, least = Float.infinity
        for start in starts {
            var energy: Float = 0
            for index in start..<start + size { energy += sound[index] * sound[index] }
            if energy < least { least = energy; best = start }
        }
        return best + size / 2
    }

    private static func recognize(_ sound: [Float], rate: Double, with recognizer: Recognizer) async throws -> [Word] {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sound.count)),
              let channel = buffer.floatChannelData?[0] else { throw EditorError.speech("не удалось подготовить звук.") }
        buffer.frameLength = AVAudioFrameCount(sound.count)
        sound.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: sound.count) }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        request.append(buffer)
        request.endAudio()

        let listener = Listener()
        // Система может не ответить вовсе: тогда ожидание не закончилось бы никогда.
        let limit = 30 + Double(sound.count) / rate
        let guardian = Task {
            try await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
            listener.stop(EditorError.speech("распознавание не ответило."))
        }
        defer { guardian.cancel() }
        return try await listener.run(request, recognizer)
    }

    /// Собирает все фразы запроса. Замыкание отдало бы только последнюю: после паузы текст начинается заново.
    private final class Listener: NSObject, SFSpeechRecognitionTaskDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var words: [Word] = []
        private var waiting: CheckedContinuation<[Word], Error>?
        private var task: SFSpeechRecognitionTask?
        private var stopped = false

        func run(_ request: SFSpeechRecognitionRequest, _ recognizer: Recognizer) async throws -> [Word] {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let late: Bool = lock.withLock {
                        if !stopped { waiting = continuation }
                        return stopped
                    }
                    if late { return continuation.resume(throwing: CancellationError()) }
                    let started = recognizer.recognitionTask(with: request, delegate: self)
                    let cancelled: Bool = lock.withLock {
                        task = started
                        return stopped
                    }
                    if cancelled { started.cancel() }
                }
            } onCancel: { stop(CancellationError()) }
        }

        func stop(_ error: Error) {
            let running: SFSpeechRecognitionTask? = lock.withLock {
                stopped = true
                return task
            }
            running?.cancel()
            finish(.failure(error))
        }

        private func finish(_ result: Result<[Word], Error>) {
            let target: CheckedContinuation<[Word], Error>? = lock.withLock {
                defer { waiting = nil }
                return waiting
            }
            target?.resume(with: result)
        }

        func speechRecognitionTask(_ task: SFSpeechRecognitionTask, didFinishRecognition result: SFSpeechRecognitionResult) {
            let found = result.bestTranscription.segments.map { Word($0.substring, $0.timestamp, $0.duration) }
            lock.withLock { words += found }
        }

        func speechRecognitionTask(_ task: SFSpeechRecognitionTask, didFinishSuccessfully successfully: Bool) {
            let error = task.error as NSError?
            // «Речь не найдена» — обычный ответ на шум моря, а не сбой.
            let silent = error?.domain == "kAFAssistantErrorDomain" && error?.code == 1110
            let found = lock.withLock { words }
            finish(successfully || silent ? .success(found)
                                          : .failure(EditorError.speech(error?.localizedDescription ?? "распознавание прервано.")))
        }

        func speechRecognitionTaskWasCancelled(_ task: SFSpeechRecognitionTask) { finish(.failure(CancellationError())) }
    }

    // MARK: - Субтитры

    /// Дорожка речи без музыки, чтобы она не мешала распознаванию.
    private static func speechAudio(_ project: Project) async throws -> URL {
        var voice = project
        voice.music = []
        let timeline = try await Timeline.build(voice)
        guard !timeline.composition.tracks(withMediaType: .audio).isEmpty else {
            throw EditorError.speech("в видео нет звука.")
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).m4a")
        guard let session = AVAssetExportSession(asset: timeline.composition, presetName: AVAssetExportPresetAppleM4A) else {
            throw EditorError.speech("не удалось подготовить звук.")
        }
        session.audioMix = timeline.audioMix
        session.outputURL = url
        session.outputFileType = .m4a
        await session.export()
        guard session.status == .completed else {
            throw EditorError.speech(session.error?.localizedDescription ?? "не удалось подготовить звук.")
        }
        return url
    }

    /// Короткие строки: до 4 слов и 2,5 секунд, новая строка после паузы или конца предложения.
    static func group(_ words: [Word], limit: Int64) -> [TextItem] {
        var lines: [[Word]] = []
        for word in words {
            if let line = lines.last, let first = line.first, let last = line.last,
               line.count < 4,
               word.end - first.start <= 2.5,
               word.start - last.end < 0.6,
               !".!?…".contains(last.text.last ?? " ") {
                lines[lines.count - 1].append(word)
            } else {
                lines.append([word])
            }
        }
        var result: [TextItem] = []
        for (index, line) in lines.enumerated() {
            let start = ticks(line[0].start)
            let spoken = ticks(line[line.count - 1].end)
            // Держим строку чуть дольше речи, но не заходим на следующую и за конец видео.
            var end = max(spoken + ticksPerSecond / 5, start + ticksPerSecond / 2)
            if index + 1 < lines.count { end = min(end, ticks(lines[index + 1][0].start)) }
            end = min(end, limit)
            guard end > start else { continue }
            result.append(TextItem(text: line.map(\.text).joined(separator: " "), start: start, duration: end - start,
                                   y: 0.72, size: 0.06, boxed: true, animation: .none, isSubtitle: true))
        }
        return result
    }
}
