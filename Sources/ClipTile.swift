import AVFoundation
import SwiftUI

struct ClipTile: View {
    let clip: Clip
    let selected: Bool
    @State private var thumbnail: UIImage?

    private var width: CGFloat { min(240, max(52, seconds(clip.duration) * 24)) }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Color.gray.opacity(0.3)
            if let thumbnail {
                Image(uiImage: thumbnail).resizable().scaledToFill()
            }
            Text(String(format: "%.1f с", seconds(clip.duration)))
                .font(.caption2)
                .padding(2)
                .background(.black.opacity(0.6))
        }
        .frame(width: width, height: 56)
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
