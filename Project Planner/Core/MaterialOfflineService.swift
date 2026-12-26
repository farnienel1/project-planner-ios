//
//  MaterialOfflineService.swift
//  Project Planner
//
//  Offline-aware save/delete/send for materials.
//

import Foundation

enum MaterialOfflineSaveResult {
    case syncedImmediately
    case queuedForSync
}

@MainActor
enum MaterialOfflineService {

    static func resolvedOrganizationId(firebaseBackend: FirebaseBackend) -> String? {
        firebaseBackend.resolvedOrganizationIdForOfflineWrites()
    }

    static func mergedMaterials(
        organizationId: String,
        projectId: UUID,
        remote: [MaterialItem]
    ) -> [MaterialItem] {
        OfflineMaterialLocalStore.shared.mergedMaterials(
            organizationId: organizationId,
            projectId: projectId,
            remote: remote
        )
    }

    /// RULEBOOK §2: material lines are not in `OFFLINE_ACTIONS`, so saving one is online only — offline it throws
    /// `OnlineOnlyActionError` and nothing is queued; a connection failure while online is reported, never queued.
    /// `opened` is the copy the user opened for an edit (nil for a new line): only their changes are written.
    static func saveMaterial(
        _ material: MaterialItem,
        organizationId: String,
        firebaseBackend: FirebaseBackend,
        isOnline: Bool,
        opened: MaterialItem? = nil
    ) async throws -> MaterialOfflineSaveResult {
        try OfflinePolicy.requireAvailable(.saveMaterialLine, isOnline: isOnline)
        try await firebaseBackend.saveMaterialItem(material, organizationId: organizationId, opened: opened)
        // Clears a pending copy an older build may have left for this line.
        OfflineMaterialLocalStore.shared.markSynced(materialId: material.id, projectId: material.projectId)
        return .syncedImmediately
    }

    /// RULEBOOK §2: online only (not in `OFFLINE_ACTIONS`); offline nothing is queued.
    static func deleteMaterial(
        _ materialId: UUID,
        projectId: UUID,
        organizationId: String,
        firebaseBackend: FirebaseBackend,
        isOnline: Bool
    ) async throws -> MaterialOfflineSaveResult {
        try OfflinePolicy.requireAvailable(.deleteMaterialLine, isOnline: isOnline)
        try await firebaseBackend.deleteMaterialItem(materialId, organizationId: organizationId)
        OfflineMaterialLocalStore.shared.markDeletedSynced(materialId: materialId)
        return .syncedImmediately
    }

    /// RULEBOOK §2: a quote or order email is online only (not in `OFFLINE_ACTIONS`): offline it throws and is never
    /// queued, so it can never go out hours later. A dropped connection or a timeout is retried straight away with the
    /// same `requestId` (`MaterialRequestSendRetry`); when that still fails the person is told and presses Send again
    /// (the same email reuses its request id, `MaterialRequestRetryIds`, so it is never sent twice).
    /// `refused` are the addresses the email service refused while others went: left out of the send record, for the
    /// sheet to name (owner, 26 Dec, point 2).
    static func sendMaterialRequest(
        _ request: MaterialOrderRequest,
        sendRecord: MaterialSendRecord?,
        organizationId: String,
        firebaseBackend: FirebaseBackend,
        isOnline: Bool
    ) async throws -> (result: MaterialOfflineSaveResult, refused: [String]) {
        try OfflinePolicy.requireAvailable(.sendMaterialRequest, isOnline: isOnline)

        // Only a request with an id is retried: without one the function cannot tell a retry from a new send.
        let canRetry = MaterialRequestEmailPayload.requestIdValue(request.requestId) != nil
        var lastError: Error?
        // A try that was not confirmed may have sent it, and the function answers the next try with "still sending" for some
        // minutes: nothing but a send that went says more than the first answer did.
        var mayHaveGone = false
        var refused: [String] = []
        let outcome: MaterialRequestSendRetry.Outcome
        do {
            outcome = try await MaterialRequestSendRetry.perform(isOnline: isOnline, canRetry: canRetry) {
                do {
                    refused = try await firebaseBackend.sendMaterialRequest(request, organizationId: organizationId)
                } catch {
                    lastError = error
                    if MaterialRequestSendRetry.isTimeout(error) { mayHaveGone = true }
                    throw error
                }
            }
        } catch where mayHaveGone && canRetry {
            // Review of #242: a timeout may have sent it — never "connect to the internet".
            throw MaterialSendUnconfirmedError()
        }
        switch outcome {
        case .sent:
            if let sendRecord = sendRecord?.leavingOut(refused: refused) {
                do {
                    try await firebaseBackend.saveMaterialSendRecord(sendRecord, organizationId: organizationId)
                } catch {
                    print("🔥🔥🔥 DEBUG: [materials/send] email sent; send-record write failed: \(error.localizedDescription)")
                }
            }
            return (.syncedImmediately, refused)
        case .queue:
            // Not queued any more (online only). After a try that was not confirmed: the words that say so. "Still sending"
            // on a first try keeps its own message; anything else is a connection problem the person retries when back online.
            throw notSentError(lastError, mayHaveGone: mayHaveGone && canRetry)
        }
    }

    /// What is said when the tries of one press ended without a send. `mayHaveGone`: one of them was not confirmed.
    static func notSentError(_ lastError: Error?, mayHaveGone: Bool) -> Error {
        if mayHaveGone { return MaterialSendUnconfirmedError() }
        if let lastError, (lastError as? MaterialRequestEmailError) == .stillSending { return lastError }
        return OnlineOnlyActionError(actionId: UnlistedOfflineAction.sendMaterialRequest.rawValue)
    }

    /// Shown only when the wholesaler email did not go. A permission failure after a successful send is not this path.
    static func sendFailureMessage(_ error: Error) -> String {
        CanonicalBusinessEngine.materialSendFailureMessage(error.localizedDescription)
    }
}

/// A material email whose send timed out or was not confirmed: it may have gone. The request id is kept for this
/// email (`MaterialRequestRetryIds`), so pressing Send again is answered from the first send and never emails the
/// wholesaler twice.
struct MaterialSendUnconfirmedError: LocalizedError {
    /// `MATERIAL_SEND_UNCONFIRMED_SAFE_MESSAGE` (this app keeps the request id).
    static let message = CanonicalBusinessEngine.constant("MATERIAL_SEND_UNCONFIRMED_SAFE_MESSAGE", as: String.self)
        ?? "The email service did not confirm this send, so it may already have been sent — check your sent items. Pressing Send again is safe: the same email is never sent twice."
    var errorDescription: String? { Self.message }
}

/// What to do when sending a material quote / order email fails while the phone thinks it is online.
///
/// Before, any error whose text mentioned "network", "offline" or "internet" queued the email at once, even with a
/// working connection, and it then waited for the next sync. Now a dropped connection or a timeout is retried
/// straight away (`materialSendRetryStep`: twice, a timeout once) with the same `requestId` — the `sendEmail` function never
/// sends one request id twice (web functions/email/requestDedupe.js), so a retry after a send that did go through is
/// answered from that send. Only then is it queued; a refusal (wrong job number, not allowed) still fails at once.
enum MaterialRequestSendRetry {
    enum Action: Equatable {
        case retry(after: TimeInterval)
        case queue
        case fail
    }

    enum Outcome: Equatable {
        case sent
        case queue
    }

    private static let transientURLCodes: Set<URLError.Code> = [
        .networkConnectionLost, .notConnectedToInternet, .timedOut, .cannotConnectToHost,
        .cannotFindHost, .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff,
    ]

    static func isTimeout(_ error: Error) -> Bool {
        // The function's own "not confirmed" (502 `unconfirmed`) is answered like a timeout: it may have gone.
        if let emailError = error as? MaterialRequestEmailError, emailError == .timedOut || emailError == .unconfirmed { return true }
        if let urlError = error as? URLError, urlError.code == .timedOut { return true }
        return false
    }

    /// A failure of the connection, not an answer from the function.
    static func isTransient(_ error: Error) -> Bool {
        if isTimeout(error) { return true }
        if error is MaterialRequestEmailError { return false }
        if let urlError = error as? URLError, transientURLCodes.contains(urlError.code) { return true }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain, transientURLCodes.contains(URLError.Code(rawValue: nsError.code)) { return true }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSURLErrorDomain,
           transientURLCodes.contains(URLError.Code(rawValue: underlying.code)) {
            return true
        }
        return OfflineWriteSupport.shouldQueue(error: error, isOnline: true)
    }

    /// `retriesSoFar` is how many quick retries have already been made for this press.
    /// `canRetry` is false for a request without a `requestId`: it is never sent again straight away (the old
    /// queue-or-fail answer applies), because the function could not tell the retry from a new send.
    ///
    /// RULEBOOK 1.147.0 §16 `materialSendRetryStep` decides from the kind of failure. `.queue` is the connection and the
    /// "still sending" answers (`MaterialOfflineService.sendMaterialRequest` says which); `.fail` is the error itself: a
    /// refusal, or a timeout, which may have been sent.
    static func action(after error: Error, isOnline: Bool, retriesSoFar: Int, canRetry: Bool = true) -> Action {
        let kind = failureKind(error)
        let step = CanonicalBusinessEngine.materialSendRetryStep(
            failure: kind, isOnline: isOnline, retriesSoFar: retriesSoFar, hasRequestId: canRetry
        )
        if let seconds = step?.afterSeconds { return .retry(after: seconds) }
        return kind == "connection" || kind == "stillSending" ? .queue : .fail
    }

    /// `MaterialSendFailure`: how the send failed, as the app read it.
    static func failureKind(_ error: Error) -> String {
        if (error as? MaterialRequestEmailError) == .stillSending { return "stillSending" }
        if isTimeout(error) { return "unconfirmed" }
        return isTransient(error) ? "connection" : "refused"
    }

    /// Runs `operation`, retrying it as `action` says. Throws the last error when the answer is `.fail`.
    static func perform(
        isOnline: Bool,
        canRetry: Bool = true,
        sleep: (TimeInterval) async -> Void = { seconds in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        },
        operation: () async throws -> Void
    ) async throws -> Outcome {
        var retries = 0
        while true {
            do {
                try await operation()
                return .sent
            } catch {
                switch action(after: error, isOnline: isOnline, retriesSoFar: retries, canRetry: canRetry) {
                case .retry(let delay):
                    print("⚠️ [materials/send] connection problem, retrying (\(retries + 1)): \(error.localizedDescription)")
                    retries += 1
                    await sleep(delay)
                case .queue:
                    return .queue
                case .fail:
                    throw error
                }
            }
        }
    }
}
