//
//  FirebaseBackend+FileReports.swift
//  Project Planner
//

import Foundation
import FirebaseAuth
@preconcurrency import FirebaseFirestore

/// Where a reported file is shown and what it belongs to. The surface code and the file reference
/// go to the rulebook unchanged; it refuses anything it does not recognise.
struct FileReportTarget: Identifiable, Equatable {
    let id = UUID()
    /// One of `FILE_REPORT_SURFACES` in the rulebook.
    let surface: String
    /// Audit, task, H&S document or talk, deadline, variation, or operative id.
    let parentId: String
    /// Download URL, gs:// URL or Storage path. `fileReportStoragePath` turns it into the path.
    let fileRef: String
    var fileName: String = ""
}

enum FileReportError: Error {
    case noOrganization
    case notSignedIn
    case notAFile
    case refused(String)
    case scriptUnavailable
}

extension FirebaseBackend {
    /// Writes one `organizations/{orgId}/fileReports/{UUID}` document built by `fileReportWriteFields`.
    /// The same report pressed again before its answer was seen is the same document (RULEBOOK 1.186.0 §1). `unknown`: no
    /// answer yet, or none this person may see (only admins read these reports).
    func submitFileReport(_ target: FileReportTarget, reason: String, details: String) async throws -> NewRecordOutcome {
        guard let organizationId = currentOrganization.map({ normalizedOrganizationId($0.firestoreDocumentId) }),
              !organizationId.isEmpty else {
            throw FileReportError.noOrganization
        }
        guard let uid = currentUser?.uid ?? Auth.auth().currentUser?.uid else {
            throw FileReportError.notSignedIn
        }
        guard let storagePath = CanonicalBusinessEngine.fileReportStoragePath(target.fileRef) else {
            throw FileReportError.notAFile
        }
        let input = CanonicalBusinessEngine.CanonicalFileReportInput(
            organizationId: organizationId,
            storagePath: storagePath,
            surface: target.surface,
            parentId: target.parentId,
            fileName: target.fileName,
            reason: reason,
            details: details,
            reportedByUserId: uid
        )
        guard let write = CanonicalBusinessEngine.fileReportWriteFields(input),
              let collectionPath = CanonicalBusinessEngine.fileReportCollectionPath(organizationId: organizationId) else {
            throw FileReportError.scriptUnavailable
        }
        switch write {
        case .refused(let error):
            throw FileReportError.refused(error)
        case .fields(let sent):
            var fields = sent
            fields["createdAt"] = FieldValue.serverTimestamp()
            return await NewRecordSave.save(
                form: NewRecordSave.formKey(collectionPath, NewRecordSave.contentKey(sent)), sent: sent,
                io: .server(db.collection(collectionPath), fields: fields, ownerField: nil)
            ).outcome
        }
    }
}
