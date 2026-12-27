//
//  ToolboxTalkPDF.swift
//  Project Planner
//
//  RULEBOOK 1.188.0 §39 (point 151; owner, 26 Dec: one talk PDF): the toolbox talk PDF is laid out by the rulebook
//  (`toolboxTalkPdfLayout`), a talk from the library and the signed one with its sign-off table alike. This file gives it
//  the talk and draws its steps with the site audit report's own drawing (`SiteAuditPDFBuilder.render`).
//

import UIKit

enum ToolboxTalkPDF {
    /// A talk from the library or the blank template: no job, and two empty rows to sign on paper.
    static func library(_ talk: HSToolboxTalk) -> URL? {
        make(talk: talk, issue: nil, signatures: [], users: [], jobNumber: nil)
    }

    /// The talk as it was sent on a job, with its sign-off table. `jobNumber`: the job, as the page prints it.
    static func signed(
        talk: HSToolboxTalk, issue: HSToolboxIssue, signatures: [HSToolboxSignature], users: [AppUser], jobNumber: String
    ) -> URL? {
        make(talk: talk, issue: issue, signatures: signatures, users: users, jobNumber: jobNumber)
    }

    private static func make(
        talk: HSToolboxTalk, issue: HSToolboxIssue?, signatures: [HSToolboxSignature], users: [AppUser], jobNumber: String?
    ) -> URL? {
        var pictures: [String: UIImage] = [:]
        for signature in signatures where signature.status == .signed {
            guard let stored = signature.signatureImageBase64, let data = Data(base64Encoded: stored),
                  let picture = UIImage(data: data) else { continue }
            pictures["signature:\(signature.id)"] = picture
        }
        let asked = input(
            talk: talk, issue: issue, signatures: signatures, users: users, jobNumber: jobNumber,
            pictureSizes: pictures.mapValues(\.size)
        )
        guard let layout = CanonicalBusinessEngine.callJSONUncached("toolboxTalkPdfLayout", arguments: [asked]) as? [String: Any]
        else { return nil }
        let name = talk.displayTitle.replacingOccurrences(of: " ", with: "_").replacingOccurrences(of: "/", with: "-")
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ToolboxTalk-\(name)-\(Int(Date().timeIntervalSince1970)).pdf")
        do {
            try SiteAuditPDFBuilder.render(layout: layout, images: pictures, to: url)
            return url
        } catch {
            return nil
        }
    }

    /// `ToolboxTalkPdfInput`. `pictureSizes`: each signature picture's size, under its `signature:{id}` name.
    static func input(
        talk: HSToolboxTalk, issue: HSToolboxIssue?, signatures: [HSToolboxSignature], users: [AppUser], jobNumber: String?,
        pictureSizes: [String: CGSize]
    ) -> [String: Any] {
        let signers = Set(signatures.map { $0.userId.lowercased() })
        return [
            "talk": [
                "id": talk.id, "title": talk.displayTitle, "isGeneral": talk.isGeneral, "trades": talk.trades,
                "purpose": talk.purpose, "keyPoints": talk.keyPoints, "status": talk.status.rawValue, "version": talk.version,
            ] as [String: Any],
            "issue": RulebookJSON.orNull(issue.map { ["weekCommencingMs": CanonicalBusinessEngine.epochMs($0.weekCommencing)] }),
            "signatures": signatures.map { signatureRow($0, size: pictureSizes["signature:\($0.id)"]) },
            "users": users.filter { signers.contains($0.id.lowercased()) }.map { user -> [String: Any] in
                [
                    "id": user.id, "firstName": user.firstName, "surname": user.surname, "email": user.email,
                    "tradeTypePreset": user.tradeTypePreset ?? "", "tradeTypeCustom": user.tradeTypeCustom ?? "",
                ]
            },
            "projectLabel": jobNumber ?? "",
            "timeZone": OrganizationRulebookContext.timeZoneIdentifier,
        ]
    }

    private static func signatureRow(_ signature: HSToolboxSignature, size: CGSize?) -> [String: Any] {
        var row: [String: Any] = ["id": signature.id, "userId": signature.userId, "status": signature.status.rawValue]
        if signature.status == .signed, let signedAt = signature.signedAt {
            row["signedAtMs"] = CanonicalBusinessEngine.epochMs(signedAt)
        }
        if let size { row["image"] = ["width": Double(size.width), "height": Double(size.height)] }
        return row
    }
}
