import CoreGraphics
import CoreText
import Foundation

/// 译文绘制在冻结帧副本上，原图和已绘制的标注独立保留。
public enum InlineTranslation {
    public static func render(base: CGImage, cropRectPx: CGRect, blocks: [RecognizedTextBlock],
                              translations: [String]) async throws -> CGImage {
        guard !blocks.isEmpty, blocks.count == translations.count else {
            throw TranslationError.badResponse("译文与原文位置无法对齐")
        }
        try Task.checkCancellation()
        let frame = CGRect(x: 0, y: 0, width: base.width, height: base.height)
        let crop = cropRectPx.integral.intersection(frame)
        let space = base.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB()
        guard !crop.isEmpty, let ctx = CGContext(data: nil, width: base.width, height: base.height,
            bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else {
            throw TranslationError.unavailable("无法生成译图，请缩小选区后重试")
        }
        AnnotationRenderer.drawUpright(base, in: frame, ctx: ctx)
        // Vision 和绘图坐标都从左下起算，裁剪矩形则从整屏左上起算。
        let selection = CGRect(x: crop.minX, y: frame.height - crop.maxY, width: crop.width, height: crop.height)
        let rects = blocks.map { block in
            CGRect(x: selection.minX + block.bounds.minX * selection.width,
                   y: selection.minY + block.bounds.minY * selection.height,
                   width: block.bounds.width * selection.width,
                   height: block.bounds.height * selection.height).integral.intersection(selection)
        }
        ctx.clip(to: selection)
        ctx.textMatrix = .identity
        for (index, rect) in rects.enumerated() where !rect.isEmpty {
            try Task.checkCancellation()
            let text = translations[index].split(whereSeparator: { $0.isNewline }).joined(separator: " ")
            guard !text.isEmpty, text != blocks[index].text else { continue }
            let background = sampleBackground(in: rect, context: ctx)
            let foreground = CGColor(gray: background.light ? 0.08 : 0.98, alpha: 1)
            let layout = TextMetrics.multiline(text, fontSize: rect.height * 0.88, origin: .zero, foreground: foreground)
            guard let line = layout.lines.first?.line, layout.rect.width > 0 else { continue }
            // 长译文只向本行右侧的空白延伸，不能越过下一列或选区边界。
            var right = min(selection.maxX, rect.maxX + rect.width * 0.5)
            for neighbor in rects where neighbor.minX >= rect.maxX && neighbor.minX < right
                && neighbor.minY < rect.maxY && neighbor.maxY > rect.minY {
                right = max(rect.maxX, neighbor.minX - 2)
            }
            let width = min(right - rect.minX, max(rect.width, layout.rect.width))
            let factor = min(1, width / layout.rect.width, rect.height / layout.rect.height)
            let padding = min(2, rect.height * 0.07)
            let area = CGRect(x: rect.minX, y: rect.minY, width: width, height: rect.height)
            ctx.setFillColor(red: background.red, green: background.green, blue: background.blue, alpha: 1)
            ctx.fill(area.insetBy(dx: -padding, dy: -padding).integral)
            ctx.saveGState()
            ctx.translateBy(x: rect.minX, y: rect.midY - layout.rect.midY * factor)
            ctx.scaleBy(x: factor, y: factor)
            ctx.textPosition = .zero
            CTLineDraw(line, ctx)
            ctx.restoreGState()
        }
        guard let image = ctx.makeImage() else { throw TranslationError.unavailable("无法生成译图") }
        return image
    }

    /// 采样中位数，降低笔画与抗锯齿像素对背景色的影响。
    private static func sampleBackground(in rect: CGRect, context: CGContext) -> (red: CGFloat, green: CGFloat, blue: CGFloat, light: Bool) {
        guard let data = context.data else { return (1, 1, 1, true) }
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        var samples: [(red: CGFloat, green: CGFloat, blue: CGFloat, brightness: CGFloat)] = []
        for row in 0..<7 {
            let y = context.height - 1 - Int(rect.minY + (CGFloat(row) + 0.5) * rect.height / 7)
            for column in 0..<13 {
                let x = Int(rect.minX + (CGFloat(column) + 0.5) * rect.width / 13)
                let p = pixels.advanced(by: y * context.bytesPerRow + x * 4)
                let r = CGFloat(p[0]) / 255, g = CGFloat(p[1]) / 255, b = CGFloat(p[2]) / 255
                samples.append((r, g, b, r * 0.2126 + g * 0.7152 + b * 0.0722))
            }
        }
        samples.sort { $0.brightness < $1.brightness }
        let color = samples[samples.count / 2]
        return (color.red, color.green, color.blue, color.brightness > 0.5)
    }
}
