import AVFoundation
import SwiftUI

/// Маленькие кадры для лент и обложек. Готовые хранятся в памяти.
@MainActor
final class Thumbnails {
    static let shared = Thumbnails()
    /// Кадры берутся с шагом полсекунды: при обрезке и масштабе лента не перерисовывается целиком.
    static let step = ticksPerSecond / 2

    private let images = NSCache<NSString, UIImage>()
    private var generators: [String: AVAssetImageGenerator] = [:]

    private init() { images.countLimit = 600 }

    static func rounded(_ time: Int64) -> Int64 { max(0, time / step * step) }

    private func key(_ file: String, _ time: Int64) -> NSString { "\(file):\(time)" as NSString }

    func ready(_ file: String, _ time: Int64) -> UIImage? { images.object(forKey: key(file, time)) }

    func load(_ file: String, _ time: Int64) async -> UIImage? {
        if let image = ready(file, time) { return image }
        let generator = generator(for: file)
        guard let result = try? await generator.image(at: cmTime(time)) else { return nil }
        let image = UIImage(cgImage: result.image)
        images.setObject(image, forKey: key(file, time))
        return image
    }

    private func generator(for file: String) -> AVAssetImageGenerator {
        if let known = generators[file] { return known }
        if generators.count > 24 { generators = [:] }
        let url = ProjectStore.mediaDirectory.appendingPathComponent(file)
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 200, height: 200)
        generator.requestedTimeToleranceBefore = cmTime(Self.step / 2)
        generator.requestedTimeToleranceAfter = cmTime(Self.step / 2)
        generators[file] = generator
        return generator
    }
}

/// Один кадр исходника.
struct SourceFrame: View {
    let file: String
    let time: Int64
    @State private var image: UIImage?

    var body: some View {
        let moment = Thumbnails.rounded(time)
        Color.gray.opacity(0.25)
            .overlay {
                if let image = Thumbnails.shared.ready(file, moment) ?? image {
                    Image(uiImage: image).resizable().scaledToFill()
                }
            }
            .clipped()
            .task(id: "\(file):\(moment)") {
                if Thumbnails.shared.ready(file, moment) != nil { return }
                // Пауза, чтобы не готовить кадры на каждом шаге обрезки.
                try? await Task.sleep(nanoseconds: 150_000_000)
                if Task.isCancelled { return }
                image = await Thumbnails.shared.load(file, moment)
            }
    }
}

/// Клип в ленте: кадры по всей длине, а не один на весь клип.
struct ClipTile: View {
    let clip: Clip
    let selected: Bool
    let width: CGFloat
    var height: CGFloat = 56

    private var count: Int { Int(clamp((width / (height * 0.8)).rounded(), 1, 60)) }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(0..<count, id: \.self) { index in
                let place = (Double(index) + (count == 1 ? 0 : 0.5)) / Double(count)
                SourceFrame(file: clip.fileName, time: clip.sourceTime(at: Int64(place * Double(clip.duration))))
            }
        }
        .frame(width: width, height: height)
        .overlay(alignment: .bottomLeading) {
            HStack(spacing: 2) {
                if clip.hasRamp { Image(systemName: "gauge.with.dots.needle.67percent") }
                Text(String(format: "%.1f с", seconds(clip.duration)))
            }
            .font(.system(size: 10).monospacedDigit())
            .padding(.horizontal, 3)
            .background(.black.opacity(0.6))
            .fixedSize()
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(selected ? Color.yellow : .black.opacity(0.6), lineWidth: selected ? 3 : 1))
        .contentShape(Rectangle())
    }
}
