import UIKit

enum ImageFillMode {
    case fit   // 完整显示，可能有黑边/白边
    case fill  // 填满窗口，多余部分裁掉
}

/// Renders the picked image onto a fixed-aspect canvas. The rendered
/// image is what gets sent to Picture-in-Picture as video frames, so
/// opacity and background colour are baked in here (the PiP window
/// itself cannot be made transparent).
enum ImageRenderer {
    static func render(
        image: UIImage,
        aspectRatio: CGFloat?,          // width / height; nil = 原图比例
        fillMode: ImageFillMode,
        opacity: CGFloat,               // 0...1
        background: UIColor
    ) -> UIImage {
        let sourceAspect = image.size.width / max(image.size.height, 1)
        let aspect = min(max(aspectRatio ?? sourceAspect, 0.3), 3.5)

        // Even dimensions keep video encoders/layers happy.
        let width: CGFloat = 960
        var height = (width / aspect).rounded()
        height = min(max(height, 240), 1920)
        if Int(height) % 2 == 1 { height += 1 }
        let canvas = CGSize(width: width, height: height)

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: canvas, format: format)
        return renderer.image { context in
            background.setFill()
            context.fill(CGRect(origin: .zero, size: canvas))

            let scale: CGFloat
            switch fillMode {
            case .fit:
                scale = min(canvas.width / image.size.width,
                            canvas.height / image.size.height)
            case .fill:
                scale = max(canvas.width / image.size.width,
                            canvas.height / image.size.height)
            }
            let drawSize = CGSize(width: image.size.width * scale,
                                  height: image.size.height * scale)
            let drawRect = CGRect(
                x: (canvas.width - drawSize.width) / 2,
                y: (canvas.height - drawSize.height) / 2,
                width: drawSize.width,
                height: drawSize.height
            )
            image.draw(in: drawRect, blendMode: .normal, alpha: opacity)
        }
    }

    /// Placeholder shown before the user picks an image.
    static func placeholder() -> UIImage {
        let size = CGSize(width: 960, height: 540)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.darkGray.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            let text = "点下面「选择图片」" as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 56, weight: .semibold),
                .foregroundColor: UIColor.white
            ]
            let textSize = text.size(withAttributes: attrs)
            text.draw(
                at: CGPoint(x: (size.width - textSize.width) / 2,
                            y: (size.height - textSize.height) / 2),
                withAttributes: attrs
            )
        }
    }
}
