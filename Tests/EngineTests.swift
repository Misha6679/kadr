import AVFoundation
import XCTest
@testable import Kadr

@MainActor
final class EngineTests: XCTestCase {
    typealias RGB = (r: Double, g: Double, b: Double)

    // MARK: - Картинка

    /// Наш компоновщик должен повернуть кадр так же, как это делает сама iOS, и не менять цвет.
    func testOrientationAndNeutralColorMatchSystem() async throws {
        let w = 640.0, h = 360.0
        let cases: [(String, CGAffineTransform, Aspect)] = [
            ("0", .identity, .horizontal),
            ("90", CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: h, ty: 0), .vertical),
            ("180", CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: w, ty: h), .horizontal),
            ("270", CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: w), .vertical)
        ]
        for (name, transform, aspect) in cases {
            let url = try await makeVideo(transform: transform, seconds: 1)
            let clip = try await MovieFile(url: url).makeClip()
            let system = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            system.appliesPreferredTrackTransform = true
            let expected = try await system.image(at: cmTime(300)).image
            let actual = try await frame(Project(aspect: aspect, clips: [clip]), at: 300)
            XCTAssertEqual(CGSize(width: actual.width, height: actual.height), aspect.renderSize)
            for (x, y) in [(0.25, 0.25), (0.75, 0.25), (0.25, 0.75), (0.75, 0.75)] {
                let a = sample(actual, x, y), e = sample(expected, x, y)
                let text = "поворот \(name), точка \(x),\(y): \(a) вместо \(e)"
                XCTAssertEqual(a.r, e.r, accuracy: 8, text)
                XCTAssertEqual(a.g, e.g, accuracy: 8, text)
                XCTAssertEqual(a.b, e.b, accuracy: 8, text)
            }
        }
    }

    func testColorControls() async throws {
        let url = try await makeVideo(seconds: 1)
        var clip = try await MovieFile(url: url).makeClip()
        func gray(_ change: (inout ColorNode) -> Void) async throws -> (gray: RGB, red: RGB) {
            clip.nodes = [ColorNode()]
            change(&clip.nodes[0])
            let image = try await frame(Project(aspect: .horizontal, clips: [clip]), at: 300)
            return (sample(image, 0.75, 0.75), sample(image, 0.25, 0.25))
        }
        let base = try await gray { _ in }
        let tiny = try await gray { $0.exposure = 0.0001 }
        XCTAssertEqual(tiny.gray.g, base.gray.g, accuracy: 4, "почти нулевая правка не должна менять картинку")
        XCTAssertEqual(tiny.red.r, base.red.r, accuracy: 4)
        XCTAssertEqual(tiny.red.b, base.red.b, accuracy: 4)

        let warm = try await gray { $0.temperature = 1 }.gray
        XCTAssertGreaterThan(warm.r - warm.b, base.gray.r - base.gray.b + 8, "вправо должно быть теплее: \(warm)")
        let cold = try await gray { $0.temperature = -1 }.gray
        XCTAssertLessThan(cold.r - cold.b, base.gray.r - base.gray.b - 8, "влево должно быть холоднее: \(cold)")
        let bright = try await gray { $0.exposure = 1 }.gray
        XCTAssertGreaterThan(bright.g, base.gray.g + 20)
        let mono = try await gray { $0.saturation = 0 }.red
        XCTAssertEqual(mono.r, mono.b, accuracy: 4, "насыщенность 0 даёт серый")
    }

    /// Горизонтальный клип в 9:16: «вписать» даёт чёрные поля, «заполнить» — нет.
    func testFitAndFill() async throws {
        let url = try await makeVideo(seconds: 1)
        var clip = try await MovieFile(url: url).makeClip()
        clip.fill = false
        let fit = sample(try await frame(Project(clips: [clip]), at: 300), 0.25, 0.05)
        XCTAssertLessThan(fit.r + fit.g + fit.b, 12)
        clip.fill = true
        let fill = sample(try await frame(Project(clips: [clip]), at: 300), 0.25, 0.05)
        XCTAssertGreaterThan(fill.r, 100)
    }

    // MARK: - Монтаж и экспорт

    func testExportMixedClips() async throws {
        let silent = try await makeVideo(seconds: 1)
        let loud = try await addTone(to: try await makeVideo(
            transform: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 360, ty: 0), seconds: 2))
        var second = try await MovieFile(url: loud).makeClip()
        second.inPoint = 300
        second.outPoint = 900
        let project = Project(clips: [try await MovieFile(url: silent).makeClip(), second])

        let timeline = try await Timeline.build(project)
        let audio = try XCTUnwrap(timeline.composition.tracks(withMediaType: .audio).first)
        XCTAssertTrue(audio.segments[0].isEmpty, "звук второго клипа не должен сдвинуться на первый")
        XCTAssertEqual(audio.segments[0].timeMapping.target.duration.seconds, 1, accuracy: 0.05)

        let asset = AVURLAsset(url: try await Exporter().render(project))
        let duration = try await asset.load(.duration).seconds
        XCTAssertEqual(duration, 2, accuracy: 0.1)
        let track = try await asset.loadTracks(withMediaType: .video)[0]
        let (size, formats) = try await track.load(.naturalSize, .formatDescriptions)
        XCTAssertEqual(size, CGSize(width: 1080, height: 1920))
        XCTAssertEqual(formats[0].mediaSubType, .hevc)
        let tags = formats[0].extensions
        XCTAssertEqual(tags[.colorPrimaries], .colorPrimaries(.itu_R_709_2))
        XCTAssertEqual(tags[.transferFunction], .transferFunction(.itu_R_709_2))
    }

    func testStoreEditing() async throws {
        let url = try await makeVideo(seconds: 2)
        let clip = try await MovieFile(url: url).makeClip()
        XCTAssertEqual(clip.duration, 1200, accuracy: 20)
        let store = ProjectStore()
        while store.canUndo { store.undo() }
        for old in store.project.clips { store.delete(old.id) }
        var marked = clip
        marked.markers = [Marker(time: 100, text: "a"), Marker(time: 700, text: "b")]
        store.add([marked])
        store.split(at: 600)
        XCTAssertEqual(store.project.clips.map(\.duration), [600, clip.duration - 600])
        XCTAssertEqual(store.project.clips.map { $0.markers.map(\.text) }, [["a"], ["b"]])
        store.split(at: 605)
        XCTAssertEqual(store.project.clips.count, 2, "слишком короткий кусок не отрезается")

        let ids = store.project.clips.map(\.id)
        store.move(ids[0], to: ids[1])
        XCTAssertEqual(store.project.clips.map(\.id), [ids[1], ids[0]])
        store.undo()
        XCTAssertEqual(store.project.clips.map(\.id), ids)

        let reopened = ProjectStore()
        XCTAssertEqual(reopened.project, store.project, "проект должен пережить перезапуск")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    /// Последним: готовит проект, который откроет UI-тест.
    func testZPrepareDemoProject() async throws {
        let vertical = try await addTone(to: try await makeVideo(
            transform: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 360, ty: 0), seconds: 3))
        let horizontal = try await makeVideo(seconds: 5)
        var first = try await MovieFile(url: vertical).makeClip()
        first.markers = [Marker(time: 0, text: "Проверка маркера")]
        let project = Project(clips: [first, try await MovieFile(url: horizontal).makeClip()])
        try JSONEncoder().encode(project).write(to: ProjectStore.documents.appendingPathComponent("project.json"))
    }

    // MARK: - Помощники

    private func frame(_ project: Project, at time: Int64) async throws -> CGImage {
        let timeline = try await Timeline.build(project)
        let generator = AVAssetImageGenerator(asset: timeline.composition)
        generator.videoComposition = timeline.videoComposition
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return try await generator.image(at: cmTime(time)).image
    }

    /// Цвет точки, координаты 0...1 от левого верхнего угла.
    private func sample(_ image: CGImage, _ x: Double, _ y: Double) -> RGB {
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let w = Double(image.width), h = Double(image.height)
        context.draw(image, in: CGRect(x: -x * w, y: -(1 - y) * h, width: w, height: h))
        return (Double(pixel[0]), Double(pixel[1]), Double(pixel[2]))
    }

    /// Четыре цветных квадрата: красный, зелёный / синий, серый.
    private func makeVideo(transform: CGAffineTransform = .identity, seconds: Int) async throws -> URL {
        let width = 640, height = 360
        let url = ProjectStore.mediaDirectory.appendingPathComponent("\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        ])
        input.transform = transform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        var created: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &created)
        let buffer = try XCTUnwrap(created)
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let colors: [[UInt8]] = [[40, 40, 200, 255], [40, 180, 40, 255], [200, 60, 40, 255], [128, 128, 128, 255]]
        for y in 0..<height {
            for x in 0..<width {
                let color = colors[(y < height / 2 ? 0 : 2) + (x < width / 2 ? 0 : 1)]
                for c in 0..<4 { base[y * stride + x * 4 + c] = color[c] }
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])

        for index in 0..<(seconds * 30) {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 5_000_000) }
            XCTAssertTrue(adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: 30)))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(seconds), timescale: 1))
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, "\(String(describing: writer.error))")
        return url
    }

    private func addTone(to video: URL) async throws -> URL {
        let source = AVURLAsset(url: video)
        let duration = try await source.load(.duration)
        let wav = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        try writeTone(to: wav, seconds: duration.seconds)

        let composition = AVMutableComposition()
        let range = CMTimeRange(start: .zero, duration: duration)
        let videoTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!
        let sourceVideo = try await source.loadTracks(withMediaType: .video)[0]
        try videoTrack.insertTimeRange(range, of: sourceVideo, at: .zero)
        videoTrack.preferredTransform = try await sourceVideo.load(.preferredTransform)
        let audioTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!
        let tone = AVURLAsset(url: wav)
        try audioTrack.insertTimeRange(range, of: try await tone.loadTracks(withMediaType: .audio)[0], at: .zero)

        let url = ProjectStore.mediaDirectory.appendingPathComponent("\(UUID().uuidString).mov")
        let session = try XCTUnwrap(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough))
        session.outputURL = url
        session.outputFileType = .mov
        await session.export()
        XCTAssertEqual(session.status, .completed, "\(String(describing: session.error))")
        return url
    }

    private func writeTone(to url: URL, seconds: Double) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
        let frames = AVAudioFrameCount(seconds * 44100)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for i in 0..<Int(frames) { buffer.floatChannelData![0][i] = 0.3 * sin(Float(i) * 0.0627) }
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false
        ])
        try file.write(from: buffer)
    }
}
