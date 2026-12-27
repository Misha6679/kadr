import CoreImage
import UIKit

/// Рисует надпись в картинку для компоновщика. Только системные шрифты.
enum TextRenderer {
    private static let cache = NSCache<NSString, CIImage>()

    static func image(_ item: TextItem, canvas: CGSize) -> CIImage? {
        let side = min(canvas.width, canvas.height)
        let key = "\(item.text)|\(item.size)|\(item.font.rawValue)|\(item.color.rawValue)|\(item.boxed)|\(canvas)" as NSString
        if let cached = cache.object(forKey: key) { return cached }

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let fontSize = side * item.size
        let (r, g, b) = item.color.rgb
        var attributes: [NSAttributedString.Key: Any] = [
            .font: font(item.font, size: fontSize),
            .foregroundColor: UIColor(red: r, green: g, blue: b, alpha: 1),
            .paragraphStyle: paragraph
        ]
        if !item.boxed {
            let shadow = NSShadow()
            shadow.shadowColor = UIColor.black.withAlphaComponent(0.7)
            shadow.shadowBlurRadius = fontSize * 0.12
            shadow.shadowOffset = CGSize(width: 0, height: fontSize * 0.04)
            attributes[.shadow] = shadow
        }
        let string = NSAttributedString(string: item.text, attributes: attributes)
        let limit = CGSize(width: canvas.width * 0.88, height: canvas.height)
        let options: NSStringDrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        let bounds = string.boundingRect(with: limit, options: options, context: nil)
        let pad = fontSize * 0.35
        let size = CGSize(width: ceil(bounds.width + pad * 2), height: ceil(bounds.height + pad * 1.4))

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        format.preferredRange = .standard
        let picture = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            if item.boxed {
                let back = item.color == .black
                    ? UIColor.white.withAlphaComponent(0.85) : UIColor.black.withAlphaComponent(0.65)
                back.setFill()
                UIBezierPath(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: fontSize * 0.25).fill()
            }
            string.draw(with: CGRect(x: pad, y: pad * 0.7, width: ceil(bounds.width), height: ceil(bounds.height)),
                        options: options, context: nil)
        }
        guard let cgImage = picture.cgImage else { return nil }
        let result = CIImage(cgImage: cgImage)
        cache.setObject(result, forKey: key)
        return result
    }

    private static func font(_ kind: TextFont, size: CGFloat) -> UIFont {
        let base = UIFont.systemFont(ofSize: size, weight: .bold)
        let design: UIFontDescriptor.SystemDesign
        switch kind {
        case .plain: return base
        case .rounded: design = .rounded
        case .serif: design = .serif
        case .mono: design = .monospaced
        }
        guard let descriptor = base.fontDescriptor.withDesign(design) else { return base }
        return UIFont(descriptor: descriptor, size: size)
    }
}
