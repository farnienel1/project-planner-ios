//
//  LostAnswer.swift
//  Project Planner
//
//  RULEBOOK 1.186.0 §1 (35, 36): a save whose answer was lost. Firestore sends a write again when only its answer was
//  lost, and where the security rules let a document be added but never changed the second one is refused although the
//  first was saved. So a refusal alone never reads "failed": the server's copy is looked at, and the packed script says
//  what that copy means (`newRecordSaveOutcome`, `userDeleteStepOutcome`). Web `lib/firebase/newRecordWrite.ts`.
//

import Foundation
import FirebaseAuth
import FirebaseFirestore

/// One document as the SERVER has it (`ServerCopy`), never this phone's own copy.
struct ServerCopy {
    enum State: String {
        case found, missing
        /// The server does not show it to this person.
        case refused
        /// No answer: no signal, or a time-out.
        case unreached
    }

    var state: State
    /// The stored fields, with `found`.
    var fields: [String: Any] = [:]
    /// This phone still holds a write of its own to it.
    var unsent = false

    var json: [String: Any] {
        ["state": state.rawValue, "fields": Self.jsonFields(fields), "unsent": unsent]
    }

    /// Stored fields as the script can take them. A time, a list or a reference is only "there": those are not compared.
    static func jsonFields(_ fields: [String: Any]) -> [String: Any] {
        fields.mapValues { value in
            if let text = value as? String { return text }
            if let map = value as? [String: Any] { return jsonFields(map) }
            if let number = value as? NSNumber, number.doubleValue.isFinite { return number }
            return NSNull()
        }
    }

    /// What a read of the server gives. `read` answers nil when the document is not in what was read.
    static func of(seconds: Double = FirestoreWriteAck.defaultTimeoutSeconds, _ read: @escaping () async throws -> DocumentSnapshot?) async -> ServerCopy {
        do {
            let snapshot = try await BoundedWait.run(seconds: seconds, read)
            let unsent = snapshot?.metadata.hasPendingWrites ?? false
            guard let snapshot, snapshot.exists else { return ServerCopy(state: .missing, unsent: unsent) }
            return ServerCopy(state: .found, fields: snapshot.data() ?? [:], unsent: unsent)
        } catch {
            return ServerCopy(state: FirebaseBackend.isPermissionDenied(error) ? .refused : .unreached)
        }
    }
}

/// `NewRecordOutcome`.
nonisolated enum NewRecordOutcome: String, Sendable {
    case saved
    /// An earlier press was saved, with what the form held then.
    case otherSaved
    case notSaved
    /// Nobody can say yet; never worded as a failure.
    case unknown
}

extension CanonicalBusinessEngine {
    /// `newRecordSaveOutcome({ sent, read })`. `unknown` when the script did not answer.
    @MainActor static func newRecordSaveOutcome(sent: [String: Any], read: ServerCopy) -> NewRecordOutcome {
        let answer = callJSON("newRecordSaveOutcome", arguments: [["sent": ServerCopy.jsonFields(sent), "read": read.json]]) as? String
        return answer.flatMap(NewRecordOutcome.init(rawValue:)) ?? .unknown
    }

    /// `annualLeaveAdjustmentSaveMessage`: what the leave adjustment form says, nil when it is simply saved.
    nonisolated static func annualLeaveAdjustmentSaveMessage(
        outcome: NewRecordOutcome,
        storedDays: Double?,
        kept: Bool,
        typedSince: Bool
    ) -> String? {
        callJSON("annualLeaveAdjustmentSaveMessage", arguments: [[
            "outcome": outcome.rawValue, "storedDays": storedDays ?? NSNull(), "kept": kept, "typedSince": typedSince,
        ] as [String: Any]]) as? String
    }

    nonisolated static var claimReportNotSavedMessage: String {
        constant("CLAIM_REPORT_NOT_SAVED_MESSAGE", as: String.self) ?? "The report could not be made."
    }

    nonisolated static var claimReportUnknownMessage: String {
        constant("CLAIM_REPORT_UNKNOWN_MESSAGE", as: String.self)
            ?? "It is not known yet whether this report was saved. Check your connection, then generate it again: the same report is never saved twice."
    }

    nonisolated static var fileReportNotSentMessage: String {
        constant("FILE_REPORT_NOT_SENT_MESSAGE", as: String.self) ?? "The report could not be sent. Try again."
    }

    nonisolated static var fileReportUnknownMessage: String {
        constant("FILE_REPORT_UNKNOWN_MESSAGE", as: String.self)
            ?? "It is not known whether your report was sent. You can send it again: the same report is never made twice."
    }
}

/// Saves a NEW document the security rules let an app add but never change. Its id is made once for a form and kept until
/// the answer was seen, so a second press writes the same document. An answer that came after the wait and nobody saw is
/// kept with the id: the next press gets it and writes nothing. In memory: the app opened again starts with a new id.
enum NewRecordSave {
    struct Result {
        var outcome: NewRecordOutcome
        var id: String
        /// The fields the server has, when they were read.
        var stored: [String: Any]?
        /// The late answer to an earlier press: this press wrote nothing.
        var kept = false
    }

    struct IO {
        var write: (_ id: String) async throws -> Void
        var look: (_ id: String) async -> ServerCopy
    }

    private final class OpenForm {
        let id = UUID().uuidString
        var late: [String: Any]?
    }

    private static var openForms: [String: OpenForm] = [:]

    /// Who is signed in, for the key of a form: another person on this phone never gets this one's document.
    static func formKey(_ parts: String...) -> String {
        ([Auth.auth().currentUser?.uid ?? ""] + parts).joined(separator: "|")
    }

    /// `sent`: the fields written (the server's times and write metadata are not compared). `onLater`: called once when the
    /// answer came after the wait; true when the person was shown it.
    static func save(
        form: String,
        sent: [String: Any],
        seconds: Double = FirestoreWriteAck.defaultTimeoutSeconds,
        io: IO,
        onLater: ((Result) -> Bool)? = nil
    ) async -> Result {
        let entry = openForms[form] ?? OpenForm()
        openForms[form] = entry
        let id = entry.id
        func shown() {
            if openForms[form] === entry { openForms[form] = nil }
        }
        func told(_ result: Result) -> Result {
            var answer = result
            if result.outcome == .unknown, let late = entry.late {
                let outcome = CanonicalBusinessEngine.newRecordSaveOutcome(sent: sent, read: ServerCopy(state: .found, fields: late))
                answer = Result(outcome: outcome, id: id, stored: late, kept: true)
            }
            if answer.outcome != .unknown { shown() }
            return answer
        }
        let notKnown = Result(outcome: .unknown, id: id, stored: nil)
        if entry.late != nil { return told(notKnown) }
        let settled = Task { () -> Result in
            do {
                try await io.write(id)
                return Result(outcome: .saved, id: id, stored: nil)
            } catch {
                let read = await io.look(id)
                let outcome = CanonicalBusinessEngine.newRecordSaveOutcome(sent: sent, read: read)
                return Result(outcome: outcome, id: id, stored: read.state == .found ? read.fields : nil)
            }
        }
        do {
            return told(try await BoundedWait.run(seconds: seconds) { await settled.value })
        } catch {
            Task {
                let result = await settled.value
                guard result.outcome != .unknown else { return }
                if result.outcome == .notSaved { shown() } else { entry.late = result.stored ?? sent }
                if onLater?(result) == true { shown() }
            }
            return told(notKnown)
        }
    }
}

/// A saved report that was not made, or of which that is not known yet, in the rulebook's words.
nonisolated struct NewRecordNotSaved: LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }
}

extension NewRecordSave.IO {
    /// A new document of `collection`. `ownerField`: the rules show these documents only to a query on the person they are
    /// about, not one that is missing by its id.
    static func server(
        _ collection: CollectionReference,
        fields: [String: Any],
        ownerField: (field: String, value: String)?
    ) -> NewRecordSave.IO {
        NewRecordSave.IO(
            write: { id in try await collection.document(id).setData(fields) },
            look: { id in
                await ServerCopy.of {
                    guard let ownerField else { return try await collection.document(id).getDocument(source: .server) }
                    return try await collection.whereField(ownerField.field, isEqualTo: ownerField.value)
                        .getDocuments(source: .server).documents.first { $0.documentID == id }
                }
            }
        )
    }
}

extension NewRecordSave {
    /// The same content is the same form: pressed again before its answer was seen it is the same document.
    static func contentKey(_ fields: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(fields),
              let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else { return UUID().uuidString }
        return String(decoding: data, as: UTF8.self)
    }

    /// Somebody's own report, the frozen copy that is written once and read by its `userId` (web `saveOwnReport`). Gives its
    /// id, or throws the words to show.
    static func ownReport(
        _ collection: CollectionReference,
        snapshot: [String: Any],
        fields: [String: Any],
        userId: String
    ) async throws -> String {
        let result = await save(
            form: formKey(collection.path, contentKey(snapshot)),
            sent: snapshot,
            io: .server(collection, fields: fields, ownerField: (field: "userId", value: userId))
        )
        switch result.outcome {
        case .saved, .otherSaved: return result.id
        case .notSaved: throw NewRecordNotSaved(message: CanonicalBusinessEngine.claimReportNotSavedMessage)
        case .unknown: throw NewRecordNotSaved(message: CanonicalBusinessEngine.claimReportUnknownMessage)
        }
    }
}
