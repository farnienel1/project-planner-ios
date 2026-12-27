//
//  OrganizationSettingsSave.swift
//  Project Planner
//
//  RULEBOOK 1.190.0 §1 (web `lib/settings/organizationSettings.ts`): a settings page saves only what was changed on it.
//  `CanonicalBusinessEngine.settingsWithMyChanges` lays that over the settings as they are stored now, so what a colleague
//  saved while the page was open stays. `opened` is what the page showed when the person began to change it: a page moves its
//  draft and its opened value together, and only while nothing is changed on it (`OpenedSettings`).
//

import FirebaseAuth
import FirebaseFirestore
import Foundation

extension CanonicalBusinessEngine {
    /// `settingsWithMyChanges({ opened, stored, draft, sets })`. `sets`: the lists where only what each side added and took
    /// off counts. `opened` nil: not known, so the draft as it is. Nil when the script did not answer.
    nonisolated static func settingsWithMyChanges<Settings: Codable>(
        opened: Settings?,
        stored: Settings,
        draft: Settings,
        sets: [String] = []
    ) -> Settings? {
        guard let opened else { return draft }
        func json(_ settings: Settings) -> Any? {
            (try? JSONEncoder().encode(settings)).flatMap { try? JSONSerialization.jsonObject(with: $0) }
        }
        guard let before = json(opened), let now = json(stored), let mine = json(draft),
              let laid = callJSON("settingsWithMyChanges", arguments: [["opened": before, "stored": now, "draft": mine, "sets": sets]]),
              JSONSerialization.isValidJSONObject(laid),
              let bytes = try? JSONSerialization.data(withJSONObject: laid) else { return nil }
        return try? JSONDecoder().decode(Settings.self, from: bytes)
    }
}

/// The value a settings page shows and the one it opened with.
nonisolated enum OpenedSettings {
    /// Whether the page takes newer settings from the server: only while nothing is changed on it, and then as its draft AND
    /// as its opened value. Were the opened value moved alone, an item a colleague added meanwhile would read as taken off
    /// here, and Save would remove it.
    static func takesNewer<Settings: Equatable>(draft: Settings, opened: Settings, saving: Bool) -> Bool {
        !saving && draft == opened
    }
}

/// What the Company details form showed, and what it sends (`updateOrganizationCompanyDetails`).
nonisolated struct CompanyDetailsForm: Codable, Equatable, Sendable {
    /// The fields each compared on their own.
    nonisolated struct Fields: Codable, Equatable, Sendable {
        var name: String
        var hasOfficeAddress: Bool
        var documentAbbreviation: String
        var officeAddressLine1: String
        var officeAddressLine2: String
        var officeCity: String
        var officeCounty: String
        var officePostcode: String

        /// Any part of the office address, or whether there is one, differs.
        func addressDiffers(from other: Fields) -> Bool {
            var mine = self
            mine.name = other.name
            mine.documentAbbreviation = other.documentAbbreviation
            return mine != other
        }
    }

    var fields: Fields
    var countryCode: String
    /// The bank-holiday region chosen; nil when the country lists none.
    var bankHolidayRegionId: String?

    /// `parseCompanyDetails` of the document as it is stored.
    init?(stored data: [String: Any]) {
        guard let raw = FirebaseBackend.firestoreJSON(data) as? [String: Any],
              let details = CanonicalBusinessEngine.parseCompanyDetails(orgDocument: raw) else { return nil }
        func text(_ key: String) -> String { details[key] as? String ?? "" }
        fields = Fields(
            name: text("name"), hasOfficeAddress: details["hasOfficeAddress"] as? Bool ?? false,
            documentAbbreviation: text("documentAbbreviation"),
            officeAddressLine1: text("officeAddressLine1"), officeAddressLine2: text("officeAddressLine2"),
            officeCity: text("officeCity"), officeCounty: text("officeCounty"), officePostcode: text("officePostcode")
        )
        countryCode = text("countryCode")
        bankHolidayRegionId = text("bankHolidayRegionId")
    }

    init(fields: Fields, countryCode: String, bankHolidayRegionId: String?) {
        self.fields = fields
        self.countryCode = countryCode
        self.bankHolidayRegionId = bankHolidayRegionId
    }

    /// What is saved: what this page changed over the company as stored now (web `companyDetailsWithMyChanges`). The country
    /// and its region are one answer. Nil when the script did not answer.
    func laid(over stored: CompanyDetailsForm, opened: CompanyDetailsForm) -> (form: CompanyDetailsForm, addressChanged: Bool, placeChanged: Bool)? {
        guard var merged = CanonicalBusinessEngine.settingsWithMyChanges(
            opened: opened.fields, stored: stored.fields, draft: fields
        ) else { return nil }
        let addressChanged = fields.addressDiffers(from: opened.fields)
        let placeChanged = countryCode != opened.countryCode || bankHolidayRegionId != opened.bankHolidayRegionId
        if stored.fields.name.isEmpty { merged.name = fields.name }
        // An address edited here is there also when somebody else has just taken the address off.
        if addressChanged { merged.hasOfficeAddress = fields.hasOfficeAddress }
        return (
            CompanyDetailsForm(
                fields: merged,
                countryCode: placeChanged ? countryCode : stored.countryCode,
                bankHolidayRegionId: placeChanged ? bankHolidayRegionId : nil
            ),
            addressChanged, placeChanged
        )
    }
}

extension FirebaseBackend {
    /// Nothing is written when the rule did not answer: the page's older values would go over a colleague's.
    static var settingsNotWorkedOutError: NSError {
        NSError(domain: "FirebaseBackend", code: 500, userInfo: [NSLocalizedDescriptionKey: "The settings rules did not load. Nothing was saved. Try again."])
    }

    /// One settings page's fields, worked out by `build` from the organisation as it is stored, and written only while that
    /// is still what is stored (else worked out again). `build` runs on the main actor, which a transaction never waits for:
    /// the first turn only reads, as `stampTimesheetExport` does.
    func saveOrganizationFields(organizationId: String, build: (_ stored: [String: Any]) throws -> [String: Any]) async throws {
        let ref = db.collection("organizations").document(organizationId)
        var made: (stored: RulebookJSONBox, fields: RulebookJSONBox)?
        for _ in 0...5 {
            guard let stored = try await Self.writeOrganizationFields(
                db: db, ref: ref, made: made, userId: Auth.auth().currentUser?.uid
            ) else { return }
            made = (stored: stored, fields: RulebookJSONBox(object: try build(stored.object)))
        }
        throw NSError(
            domain: "FirebaseBackend", code: 409,
            userInfo: [NSLocalizedDescriptionKey: "The settings changed while they were being saved. Try again."]
        )
    }

    /// The transaction of `saveOrganizationFields`: nil once `made.fields` are written, else the organisation as stored.
    /// `nonisolated` so the block never runs on the main actor.
    nonisolated private static func writeOrganizationFields(
        db: Firestore,
        ref: DocumentReference,
        made: (stored: RulebookJSONBox, fields: RulebookJSONBox)?,
        userId: String?
    ) async throws -> RulebookJSONBox? {
        let answer = try await db.runTransaction { transaction, errorPointer -> Any? in
            let snapshot: DocumentSnapshot
            do {
                snapshot = try transaction.getDocument(ref)
            } catch {
                errorPointer?.pointee = error as NSError
                return nil
            }
            guard let stored = snapshot.data() else {
                errorPointer?.pointee = NSError(domain: "FirebaseBackend", code: 404, userInfo: [NSLocalizedDescriptionKey: "Organisation not found."])
                return nil
            }
            guard let made, (stored as NSDictionary).isEqual(to: made.stored.object) else { return ["stored": stored] }
            transaction.updateData(WriteMetadata.stamped(made.fields.object, userId: userId), forDocument: ref)
            return "saved"
        }
        return ((answer as? [String: Any])?["stored"] as? [String: Any]).map { RulebookJSONBox(object: $0) }
    }

    /// The cut-off as stored, or the one the page shows when none is.
    static func storedMaterialCutOff(_ data: [String: Any]) -> OrgMaterialCutOff? {
        let stored = organizationSettingsFromOrgDocument(data).materialCutOff
        return OrgMaterialCutOff.resolve(stored: stored, organizationLoaded: true).map(OrgMaterialCutOff.init(clock:))
    }
}

extension OrgMaterialCutOff {
    nonisolated init(clock: CanonicalBusinessEngine.CanonicalMaterialCutOffClock) {
        self.init(
            materialOrderCutOff: clock.materialOrderCutOff,
            materialCutOffHour: clock.materialCutOffHour,
            materialCutOffMinute: clock.materialCutOffMinute,
            materialCutOffOnSaturday: clock.materialCutOffOnSaturday,
            materialCutOffOnSunday: clock.materialCutOffOnSunday
        )
    }
}
