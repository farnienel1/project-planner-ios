import CoreGraphics
import Foundation

/// RULEBOOK 1.198.0 §1 (`healthSafetySignatureImageSpec`): the picture of a toolbox talk or RAMS signature. All signatures
/// of a job are in one document of at most 1 MiB, so a picture is small: the ink alone in one colour on a clear
/// background, in a few even strengths. A timesheet signature is not made here.
nonisolated enum HealthSafetySignatureImage {
    nonisolated struct Spec: Sendable, Equatable {
        let maxWidth: Int
        let maxHeight: Int
        let levels: Int
        let maxBase64Length: Int
    }

    /// The size in pixels of a drawing `width` x `height` points: its shape kept, one pixel a point at most.
    static func pixelSize(width: Double, height: Double, spec: Spec, shrink: Double = 1) -> (width: Int, height: Int) {
        let scale = min(1, Double(spec.maxWidth) / width, Double(spec.maxHeight) / height) * shrink
        return (max(1, Int((width * scale).rounded())), max(1, Int((height * scale).rounded())))
    }

    /// `strength` (0 clear, 255 full) as the nearest of `levels` even steps.
    static func step(_ strength: UInt8, levels: Int) -> UInt8 {
        let steps = Double(max(levels, 2) - 1)
        return UInt8(((Double(strength) / 255 * steps).rounded() / steps * 255).rounded())
    }

    /// `drawing` (on a clear background, `points` its size) as a PNG by `encode`. Nil when it cannot be drawn.
    static func png(
        of drawing: CGImage,
        points: CGSize,
        ink: (red: UInt8, green: UInt8, blue: UInt8),
        spec: Spec,
        encode: (CGImage) -> Data?
    ) -> Data? {
        guard points.width > 0, points.height > 0 else { return nil }
        var png: Data?
        var shrink = 1.0
        for _ in 0..<8 {
            let size = pixelSize(width: points.width, height: points.height, spec: spec, shrink: shrink)
            guard let image = inkOnly(drawing, width: size.width, height: size.height, ink: ink, levels: spec.levels),
                  let data = encode(image) else { return png }
            png = data
            if (data.count + 2) / 3 * 4 <= spec.maxBase64Length { break }
            shrink *= 0.85
        }
        return png
    }

    private static func inkOnly(
        _ drawing: CGImage, width: Int, height: Int, ink: (red: UInt8, green: UInt8, blue: UInt8), levels: Int
    ) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        context.interpolationQuality = .high
        context.draw(drawing, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = context.data else { return nil }
        let pixels = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        for at in stride(from: 0, to: width * height * 4, by: 4) {
            let strength = step(pixels[at + 3], levels: levels)
            func premultiplied(_ value: UInt8) -> UInt8 { UInt8((Int(value) * Int(strength) + 127) / 255) }
            pixels[at] = premultiplied(ink.red)
            pixels[at + 1] = premultiplied(ink.green)
            pixels[at + 2] = premultiplied(ink.blue)
            pixels[at + 3] = strength
        }
        return context.makeImage()
    }
}
