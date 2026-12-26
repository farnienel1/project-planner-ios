import UIKit
import XCTest
@testable import Project_Planner

/// RULEBOOK 1.198.0 §1: the picture of a toolbox talk or RAMS signature is stored once and small, and one in a document of
/// its own (no app writes one yet) is never read as a signature without a picture.
@MainActor
final class HealthSafetySignaturePictureTests: XCTestCase {
    private let pictureId = "healthSafety_projects_JOB1_signature_i1__u1_1000"
    private let spec = HealthSafetySignatureImage.Spec(maxWidth: 280, maxHeight: 90, levels: 4, maxBase64Length: 6000)

    private func signature(_ status: HSToolboxSignatureStatus = .signed, image: String? = nil, id: String? = nil) -> HSToolboxSignature {
        HSToolboxSignature(
            id: "S1", issueId: "I1", userId: "U1", status: status, readConfirmed: status == .signed,
            signatureImageBase64: image, signatureImageId: id, signedAt: status == .signed ? Date(timeIntervalSince1970: 1) : nil,
            reminderSentAt: nil
        )
    }

    // MARK: The picture as it is sent

    func testTheLimitsAreTheRulebooks() {
        XCTAssertEqual(CanonicalBusinessEngine.healthSafetySignatureImageSpec(), spec)
    }

    func testAPictureKeepsItsShapeAndIsNeverMadeLarger() {
        func size(_ width: Double, _ height: Double) -> [Int] {
            let size = HealthSafetySignatureImage.pixelSize(width: width, height: height, spec: spec)
            return [size.width, size.height]
        }
        XCTAssertEqual(size(140, 45), [140, 45])
        XCTAssertEqual(size(560, 100), [280, 50])
        XCTAssertEqual(size(200, 180), [100, 90])
        XCTAssertEqual(size(300, 0.2), [280, 1])
    }

    func testTheInkHasFourStrengths() {
        XCTAssertEqual([0, 30, 85, 130, 200, 255].map { HealthSafetySignatureImage.step($0, levels: 4) }, [0, 0, 85, 170, 170, 255])
    }

    func testABusySignatureIsSmallAndStillInkOnAClearBackground() throws {
        let points = CGSize(width: 330, height: 140)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        let drawn = UIGraphicsImageRenderer(size: points, format: format).image { context in
            UIColor(red: 0.086, green: 0.125, blue: 0.18, alpha: 1).setStroke()
            let path = UIBezierPath()
            path.lineWidth = 3
            path.move(to: CGPoint(x: 4, y: 70))
            for x in stride(from: 4.0, to: 326, by: 1) { path.addLine(to: CGPoint(x: x, y: 70 + 60 * sin(x / 7))) }
            path.stroke()
        }
        let drawing = try XCTUnwrap(drawn.cgImage)
        let png = try XCTUnwrap(HealthSafetySignatureImage.png(of: drawing, points: points, ink: (22, 32, 46), spec: spec) {
            UIImage(cgImage: $0).pngData()
        })
        XCTAssertLessThanOrEqual(png.base64EncodedString().count, spec.maxBase64Length)
        let stored = try XCTUnwrap(UIImage(data: png)?.cgImage)
        XCTAssertLessThanOrEqual(stored.width, spec.maxWidth)
        XCTAssertLessThanOrEqual(stored.height, spec.maxHeight)
        XCTAssertGreaterThan(stored.width, 100)

        var pixels = [UInt8](repeating: 0, count: stored.width * stored.height * 4)
        let context = try XCTUnwrap(CGContext(
            data: &pixels, width: stored.width, height: stored.height, bitsPerComponent: 8, bytesPerRow: stored.width * 4,
            space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(stored, in: CGRect(x: 0, y: 0, width: stored.width, height: stored.height))
        let strengths = Set(stride(from: 3, to: pixels.count, by: 4).map { pixels[$0] })
        XCTAssertTrue(strengths.isSubset(of: [0, 85, 170, 255]), "\(strengths)")
        XCTAssertTrue(strengths.isSuperset(of: [0, 255]))
    }

    /// The row for older builds is without the picture; the signer's own entry has it.
    func testThePictureIsWrittenOnce() throws {
        let write = try XCTUnwrap(CanonicalBusinessEngine.healthSafetySignatureWriteFields(
            issueId: "I1", userId: "U1", signatureId: "S1", status: "signed", readConfirmed: true,
            signatureImageBase64: "INK", signedAt: Date(timeIntervalSince1970: 1), reminderSentAt: nil
        ))
        XCTAssertEqual(write.value["signatureImageBase64"] as? String, "INK")
        XCTAssertNil(write.arrayRow["signatureImageBase64"])
        XCTAssertEqual(write.arrayRow["status"] as? String, "signed")
    }

    // MARK: A picture in a document of its own

    func testAPictureElsewhereIsLoadedAndNeverReadAsNotSigned() {
        let elsewhere = signature(id: pictureId)
        XCTAssertTrue(elsewhere.isSigned)
        XCTAssertEqual(elsewhere.pictureToLoad, "settings/\(pictureId)")
        XCTAssertNil(signature(image: "INK", id: pictureId).pictureToLoad, "it is here")
        XCTAssertNil(signature().pictureToLoad, "signed without a picture")
        XCTAssertNil(signature(.pending, id: pictureId).pictureToLoad)
        XCTAssertNil(signature(id: "healthSafety_projects_JOB1").pictureToLoad, "never the job's own document")
        XCTAssertFalse(signature(.pending).isSigned)
    }

    func testTheReaderKeepsTheId() throws {
        let data = try XCTUnwrap(FirebaseBackend.healthSafetyData(
            fromStored: ["signatureRecords": ["i1__u1": [
                "id": "S1", "issueId": "I1", "userId": "U1", "status": "signed", "readConfirmed": true, "signedAt": 1000, "signatureImageId": pictureId,
            ] as [String: Any]]],
            jobId: "JOB1", fallbackProjectId: UUID()
        ))
        XCTAssertEqual(data.signatures.map(\.signatureImageId), [pictureId])
    }

    /// A signature waiting for a signal that an earlier version of the app kept has no such field.
    func testAWaitingSignatureOfAnEarlierVersionIsStillRead() throws {
        var kept = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(signature(image: "INK"))) as? [String: Any])
        kept.removeValue(forKey: "signatureImageId")
        let read = try JSONDecoder().decode(HSToolboxSignature.self, from: JSONSerialization.data(withJSONObject: kept))
        XCTAssertEqual(read, signature(image: "INK"))
    }

    func testRemovingATalkTakesItsPictureDocuments() throws {
        let entry: [String: Any] = ["issueId": "I1", "userId": "U1", "status": "signed", "signatureImageId": pictureId]
        let stored: [String: Any] = ["issues": [["id": "I1"], ["id": "I2"]], "signatureRecords": ["i1__u1": entry]]
        let write = try XCTUnwrap(CanonicalBusinessEngine.healthSafetyListWrite(.removeIssue(issueId: "I1"), stored: stored))
        XCTAssertEqual(write.deletePaths, ["settings/\(pictureId)"])
        XCTAssertEqual(write.removeFieldPaths, [["signatureRecords", "i1__u1"]])
        let other = try XCTUnwrap(CanonicalBusinessEngine.healthSafetyListWrite(.removeIssue(issueId: "I2"), stored: stored))
        XCTAssertTrue(other.deletePaths.isEmpty)
    }

    /// Both screens and both PDFs with a signature on them get the picture first.
    func testEveryPlaceThatShowsAPictureLoadsIt() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let screen = try String(contentsOf: root.appendingPathComponent("Project Planner/Views/ProjectHealthSafetyView.swift"), encoding: .utf8)
        let custom = try String(contentsOf: root.appendingPathComponent("Project Planner/Views/HSHealthSafetyDocuments.swift"), encoding: .utf8)
        for (name, source) in [("the signed talk", screen), ("a custom talk", custom)] {
            XCTAssertTrue(source.contains("HSSignaturePicture(signature: signature)"), name)
            XCTAssertTrue(source.contains("firebaseBackend.signaturesWithPictures("), name)
        }
    }
}
