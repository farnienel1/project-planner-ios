//
//  StoredFileLink.swift
//  Project Planner
//
//  How the app opens a stored file reference (health & safety RAMS and other documents, uploaded toolbox talks,
//  deadline attachments). Same behaviour as web `lib/healthSafety/storedFile.ts` / `openStoredFile.ts` (PR #227):
//
//  - `.url`: an https address that already carries its access token (or any non-Firebase https URL), only as
//    `safeExternalUrl` allows it (RULEBOOK 1.50.0: https, or http to localhost for the emulator).
//  - `.storage`: a Storage object path — from a `gs://` URL (what older iOS builds stored when `downloadURL()` failed
//    after an upload), a bare `organizations/...` path, a Firebase download URL without a token, or an old plain `http://`
//    address of one of the app's own files. The app asks Storage for a fresh https download URL (the signed-in member's
//    read rule) before opening it; nothing is ever opened over plain http.
//  - nil: nothing the app can open (blank, a `file://` path from another device, an unknown scheme, any other plain
//    `http://` address).
//
//  The answer is the rulebook's `storedFileTarget` (RULEBOOK §24, web `lib/canonical/storedFileTarget.ts`) through
//  `CanonicalBusinessEngine`; no business rule is decided here.
//

import Foundation
#if canImport(FirebaseStorage)
import FirebaseStorage
#endif

enum StoredFileTarget: Equatable {
    case url(URL)
    case storage(String)

    /// The target for a stored `fileURL`, or nil when nothing can be opened.
    nonisolated static func target(for fileRef: String?) -> StoredFileTarget? {
        guard let fileRef, let row = CanonicalBusinessEngine.callJSON("storedFileTarget", arguments: [fileRef]) as? [String: Any] else {
            return nil
        }
        switch row["kind"] as? String {
        case "url":
            guard let url = (row["url"] as? String).flatMap({ URL(string: $0) }) else { return nil }
            return .url(url)
        case "storage":
            guard let path = row["path"] as? String, !path.isEmpty else { return nil }
            return .storage(path)
        default:
            return nil
        }
    }

    /// True when the reference can be opened (a row with no openable file says "No file").
    nonisolated static func canOpen(_ fileRef: String?) -> Bool {
        target(for: fileRef) != nil
    }
}

enum StoredFileLink {
    struct Unopenable: LocalizedError {
        var errorDescription: String? { "This file could not be opened. Try again." }
    }

    /// An address the app can download: the URL itself, or a fresh Storage download URL for a Storage path.
    static func resolvedURL(for fileRef: String?) async throws -> URL {
        switch StoredFileTarget.target(for: fileRef) {
        case .url(let url):
            return url
        case .storage(let path):
            #if canImport(FirebaseStorage)
            let url = try await Storage.storage().reference(withPath: path).downloadURL()
            // RULEBOOK 1.50.0 §24: the download address is opened only when `safeExternalUrl` allows it.
            guard let safe = CanonicalBusinessEngine.safeExternalURL(url) else { throw Unopenable() }
            return safe
            #else
            throw Unopenable()
            #endif
        case nil:
            throw Unopenable()
        }
    }

    /// `resolvedURL(for:)` for a URL the app already parsed from a stored reference (`storedFileURL`).
    static func resolvedURL(_ url: URL) async throws -> URL {
        try await resolvedURL(for: url.absoluteString)
    }
}
