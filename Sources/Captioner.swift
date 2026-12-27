import AVFoundation
import Speech

/// Автосубтитры через системное распознавание речи.
enum Captioner {
    typealias Word = (text: String, start: Double, duration: Double)

    static func captions(for project: Project, locale: Locale) async throws -> [TextItem] {
        let status = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        guard status == .authorized else {
            throw EditorError.speech("нет разрешения. Включите распознавание речи в Настройках.")
        }
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            throw EditorError.speech("этот язык сейчас недоступен.")
        }
        let audio = try await speechAudio(project)
        defer { try? FileManager.default.removeItem(at: audio) }

        let request = SFSpeechURLRecognitionRequest(url: audio)
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition

        let words: [Word] = try await withCheckedThrowingContinuation { continuation in
            let state = Once()
            recognizer.recognitionTask(with: request) { result, error in
                if state.done { return }
                if let error {
                    state.done = true
                    continuation.resume(throwing: EditorError.speech(error.localizedDescription))
                } else if let result, result.isFinal {
                    state.done = true
                    continuation.resume(returning: result.bestTranscription.segments.map {
                        ($0.substring, $0.timestamp, $0.duration)
                    })
                }
            }
        }
        withExtendedLifetime(recognizer) {}
        return group(words, limit: project.duration)
    }

    private final class Once: @unchecked Sendable { var done = false }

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
               word.start + word.duration - first.start <= 2.5,
               word.start - (last.start + last.duration) < 0.6,
               !".!?…".contains(last.text.last ?? " ") {
                lines[lines.count - 1].append(word)
            } else {
                lines.append([word])
            }
        }
        var result: [TextItem] = []
        for (index, line) in lines.enumerated() {
            let start = ticks(line[0].start)
            let spoken = ticks(line[line.count - 1].start + line[line.count - 1].duration)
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
