import AVFoundation
import SwiftUI

struct ClipTile: View {
    let clip: Clip
    let selected: Bool
    let width: CGFloat
    var height: CGFloat = 56
    @State private var thumbnail: UIImage?

    var body: some View {
        ZStack {
            Color.gray.opacity(0.3)
            if let thumbnail {
                Image(uiImage: thumbnail).resizable().scaledToFill()
            }
        }
        .frame(width: width, height: height)
        .overlay(alignment: .bottomLeading) {
            Text(String(format: "%.1f с", seconds(clip.duration)))
                .font(.caption2)
                .padding(2)
                .background(.black.opacity(0.6))
                .fixedSize()
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(selected ? Color.yellow : .clear, lineWidth: 3))
        .contentShape(Rectangle())
        .task(id: "\(clip.fileName):\(clip.inPoint)") {
            // Пауза, чтобы не генерировать кадры на каждом шаге слайдера обрезки.
            try? await Task.sleep(nanoseconds: 300_000_000)
            if Task.isCancelled { return }
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: clip.url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 240, height: 240)
            if let result = try? await generator.image(at: cmTime(clip.inPoint)) {
                thumbnail = UIImage(cgImage: result.image)
            }
        }
    }
}
