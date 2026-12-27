//
//  SiteAuditMediaProcessor.swift
//  Project Planner
//
//  Downscales and watermarks site-audit photos off the main thread so lists,
//  uploads, and PDF generation stay responsive with many images.
//

import ImageIO
import UIKit

enum SiteAuditMediaProcessor {
    /// RULEBOOK 1.187.0 §22 (point 165): one size for a job's and a personal audit's photo, `SITE_AUDIT_PHOTO_SPEC`, and one
    /// for a photo inside either PDF, `SITE_AUDIT_PDF_PHOTO_SPEC`.
    nonisolated static let stored = CanonicalBusinessEngine.photoSpec("SITE_AUDIT_PHOTO_SPEC", maxLongEdge: 1280, quality: 0.72)
    nonisolated static let inPDF = CanonicalBusinessEngine.photoSpec("SITE_AUDIT_PDF_PHOTO_SPEC", maxLongEdge: 1280, quality: 0.85)

    /// On screen and in Storage: the camera's picture is drawn once, at the size it is stored in.
    nonisolated static let displayMaxPixelDimension: CGFloat = CGFloat(stored.maxLongEdge)

    nonisolated static func normalizedForDisplay(_ image: UIImage, maxPixelDimension: CGFloat = displayMaxPixelDimension) -> UIImage {
        resized(image, maxPixelDimension: maxPixelDimension)
    }

    nonisolated static func preparedForUpload(_ image: UIImage) -> UIImage {
        resized(image, maxPixelDimension: CGFloat(stored.maxLongEdge))
    }

    nonisolated static func preparedForPDF(_ image: UIImage) -> UIImage {
        let photo = resized(image, maxPixelDimension: CGFloat(inPDF.maxLongEdge))
        return jpegBackedImage(photo, quality: CGFloat(inPDF.quality)) ?? photo
    }

    nonisolated static func draftImage(from data: Data, capturedAt: Date = Date()) -> UIImage? {
        guard let source = displayImage(from: data) else { return nil }
        return addTimestampWatermark(to: source, at: capturedAt)
    }

    /// Decodes photo data straight to at most `displayMaxPixelDimension` with ImageIO, so a 48 MP camera
    /// original is never decoded at full size in memory (Multi-add loads several at once). Orientation is
    /// applied. Falls back to a full decode and resize if ImageIO cannot read the data.
    nonisolated static func displayImage(from data: Data) -> UIImage? {
        if let thumbnail = downsampledImage(from: data, maxPixelDimension: displayMaxPixelDimension) {
            return thumbnail
        }
        return UIImage(data: data).map { normalizedForDisplay($0) }
    }

    nonisolated static func downsampledImage(from data: Data, maxPixelDimension: CGFloat) -> UIImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else { return nil }
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(maxPixelDimension)
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    /// RULEBOOK 1.181.0 `siteAuditPhotoStampText`: the company's time zone, "21 Dec 2026, 14:05". The phone's own words
    /// only when the rulebook did not answer.
    nonisolated static func timestampText(for date: Date) -> String {
        if let text = CanonicalBusinessEngine.siteAuditPhotoStampText(takenAt: date), !text.isEmpty { return text }
        let formatter = DateFormatter()
        formatter.timeZone = OrganizationRulebookContext.timeZone
        formatter.dateFormat = "dd MMM yyyy HH:mm:ss"
        return formatter.string(from: date)
    }

    nonisolated static func addTimestampWatermark(to image: UIImage, at date: Date) -> UIImage {
        let base = resized(image, maxPixelDimension: displayMaxPixelDimension)
        // One pixel a point: drawn at the phone's own scale the picture was three times as large as it is stored.
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: base.size, format: format)
        let text = timestampText(for: date)
        let fontSize = max(16, min(28, base.size.width / 36))
        let attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.boldSystemFont(ofSize: fontSize),
            .foregroundColor: UIColor.white
        ]
        let textSize = text.size(withAttributes: attributes)
        return renderer.image { _ in
            base.draw(in: CGRect(origin: .zero, size: base.size))
            let box = CGRect(
                x: 16,
                y: base.size.height - textSize.height - 24,
                width: textSize.width + 16,
                height: textSize.height + 8
            )
            UIColor.black.withAlphaComponent(0.25).setFill()
            UIBezierPath(roundedRect: box, cornerRadius: 8).fill()
            text.draw(at: CGPoint(x: 24, y: base.size.height - textSize.height - 20), withAttributes: attributes)
        }
    }

    // MARK: - Private

    nonisolated private static func resized(_ image: UIImage, maxPixelDimension: CGFloat) -> UIImage {
        let width = image.size.width * image.scale
        let height = image.size.height * image.scale
        let longest = max(width, height)
        guard longest > maxPixelDimension, longest > 0 else { return image }
        let scale = maxPixelDimension / longest
        let newSize = CGSize(width: width * scale, height: height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: newSize, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: newSize))
        }
    }

    nonisolated private static func jpegBackedImage(_ image: UIImage, quality: CGFloat) -> UIImage? {
        guard let data = image.jpegData(compressionQuality: quality) else { return nil }
        return UIImage(data: data)
    }
}
