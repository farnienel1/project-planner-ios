import XCTest
@testable import Project_Planner

/// UTR and VAT number rules from web `lib/canonical/sensitiveProfile.ts`, through `CanonicalBusinessEngine`.
@MainActor
final class SensitiveProfileCanonicalTests: XCTestCase {
    private typealias Engine = CanonicalBusinessEngine

    private func role(
        superAdmin: Bool = false,
        admin: Bool = false,
        manager: Bool = false,
        operativeMode: Bool = false
    ) -> Engine.CanonicalStaffAccountRole {
        Engine.CanonicalStaffAccountRole(
            isSuperAdmin: superAdmin,
            isAdmin: admin,
            isManager: manager,
            isOperativeMode: operativeMode
        )
    }

    func testMaskKeepsLastFour() {
        XCTAssertEqual(Engine.maskSensitiveValue("1234567890"), "•••• 7890")
        XCTAssertEqual(Engine.maskSensitiveValue("1234"), "••••")
        XCTAssertEqual(Engine.maskSensitiveValue("   "), "")
        XCTAssertEqual(Engine.maskSensitiveValue(nil), "")
    }

    func testResolvePrefersPrivateDocEvenWhenBlank() throws {
        let resolved = try XCTUnwrap(Engine.resolveSensitiveProfile(
            privateDoc: ["utrNumber": "", "vatNumber": ""],
            legacyUser: ["utrNumber": "1111111111", "vatNumber": "GB999"]
        ))
        XCTAssertEqual(resolved.source, "private")
        XCTAssertEqual(resolved.utrNumber, "")
        XCTAssertEqual(resolved.vatNumber, "")
    }

    func testResolveFallsBackToLegacyUntilMigrated() throws {
        let resolved = try XCTUnwrap(Engine.resolveSensitiveProfile(
            privateDoc: nil,
            legacyUser: ["utrNumber": " 1111111111 "]
        ))
        XCTAssertEqual(resolved.source, "legacy")
        XCTAssertEqual(resolved.utrNumber, "1111111111")
        XCTAssertEqual(try XCTUnwrap(Engine.resolveSensitiveProfile(privateDoc: nil, legacyUser: nil)).source, "none")
    }

    func testOnlySelfAndAdminsCanView() {
        XCTAssertFalse(Engine.canViewSensitiveProfile(viewerRole: role(manager: true), viewerUserId: "m1", subjectUserId: "o1"))
        XCTAssertFalse(Engine.canViewSensitiveProfile(viewerRole: role(operativeMode: true), viewerUserId: "o2", subjectUserId: "o1"))
        XCTAssertTrue(Engine.canViewSensitiveProfile(viewerRole: role(operativeMode: true), viewerUserId: "o1", subjectUserId: "o1"))
        XCTAssertTrue(Engine.canViewSensitiveProfile(viewerRole: role(admin: true), viewerUserId: "a1", subjectUserId: "o1"))
        XCTAssertTrue(Engine.canViewSensitiveProfile(viewerRole: role(superAdmin: true), viewerUserId: "s1", subjectUserId: "o1"))
        XCTAssertFalse(Engine.canViewSensitiveProfile(viewerRole: role(admin: true, operativeMode: true), viewerUserId: "a1", subjectUserId: "o1"))
    }

    func testExportNeedsRequestAndPermission() {
        XCTAssertFalse(Engine.exportIncludesSensitiveFields(requested: false, canView: true))
        XCTAssertFalse(Engine.exportIncludesSensitiveFields(requested: true, canView: false))
        XCTAssertTrue(Engine.exportIncludesSensitiveFields(requested: true, canView: true))
    }

    func testWriteFieldsTrimAndCap() throws {
        let write = try XCTUnwrap(Engine.sensitiveProfileWriteFields(utrNumber: " 1234567890 ", vatNumber: nil, updatedByUserId: "a1"))
        XCTAssertTrue(write.ok)
        XCTAssertEqual(write.fields?.utrNumber, "1234567890")
        XCTAssertEqual(write.fields?.vatNumber, "")
        XCTAssertEqual(write.fields?.updatedByUserId, "a1")

        let tooLong = try XCTUnwrap(Engine.sensitiveProfileWriteFields(
            utrNumber: String(repeating: "9", count: 21),
            vatNumber: "",
            updatedByUserId: "a1"
        ))
        XCTAssertFalse(tooLong.ok)
        XCTAssertEqual(tooLong.error, "too_long")
    }

    /// RULEBOOK 1.190.0 §12: Ann types the VAT number while Bo has just saved the UTR. Hers wrote the UTR back as her page had read it.
    func testOnlyTheNumberTypedIsSent() throws {
        var vat = SensitiveFieldDraft(), utr = SensitiveFieldDraft()
        vat.reset(saved: "")
        utr.reset(saved: "1111111111")
        vat.typed = "GB2"
        XCTAssertNil(utr.changedValue, "not touched")
        func saving(over stored: [String: Any]?, legacy: [String: Any]? = nil) throws -> [String: String] {
            let write = try XCTUnwrap(TaxIdsSave.fields(
                privateDoc: stored, legacyUser: legacy, utrNumber: utr.changedValue, vatNumber: vat.changedValue, updatedByUserId: "a1"
            ))
            XCTAssertTrue(write.ok)
            return write.fields
        }
        XCTAssertEqual(try saving(over: ["utrNumber": "2222222222", "vatNumber": ""]), ["utrNumber": "2222222222", "vatNumber": "GB2", "updatedByUserId": "a1"])
        XCTAssertEqual(try saving(over: nil, legacy: ["utrNumber": "3333333333"])["utrNumber"], "3333333333", "still on the users document")
        // Removed is a change: it is taken off.
        utr.removed = true
        XCTAssertEqual(try saving(over: ["utrNumber": "2222222222"])["utrNumber"], "")
        vat.typed = String(repeating: "9", count: 21)
        XCTAssertEqual(TaxIdsSave.fields(privateDoc: nil, legacyUser: nil, utrNumber: nil, vatNumber: vat.changedValue, updatedByUserId: "a1")?.ok, false)
    }

    func testConstantsAndPath() {
        XCTAssertEqual(Engine.sensitiveProfileDocId, "taxIds")
        XCTAssertEqual(Engine.sensitiveHeldByAdminCopy, "Held by admin")
        XCTAssertEqual(Engine.sensitiveExportOptionLabel, "Include UTR and VAT number")
        XCTAssertEqual(Engine.sensitiveValueMax, 20)
        XCTAssertEqual(Engine.sensitiveProfileDocPath(userId: "u1"), "users/u1/private/taxIds")
    }

    /// Fault 126 (owner 24 Dec): a read that failed showed two empty boxes, and typing the VAT number then saved an empty
    /// UTR over the stored one. The website's words are shown instead and nothing is saved.
    func testNumbersThatCouldNotBeReadAreNeverShownEmptyOrWiped() throws {
        XCTAssertEqual(TaxIdsRead.notLoadedMessage, "Billing details could not be loaded. Try again later.")
        var vat = SensitiveFieldDraft(), utr = SensitiveFieldDraft(), read = TaxIdsRead.loading
        vat.typed = "GB1"
        read.finish(nil, vat: &vat, utr: &utr)
        XCTAssertEqual(read, .failed)
        XCTAssertFalse(vat.isDirty || utr.isDirty, "nothing to save")

        // Nothing stored is an answer: both boxes, empty, as before.
        read.finish(.init(utrNumber: "", vatNumber: "", source: "none"), vat: &vat, utr: &utr)
        XCTAssertEqual(read, .ready)
        XCTAssertFalse(vat.isDirty || utr.isDirty)

        // Text typed before the numbers came in goes over them: the other one is kept.
        vat = SensitiveFieldDraft(); utr = SensitiveFieldDraft(); read = .loading
        vat.typed = "GB2"
        read.finish(.init(utrNumber: "1234567890", vatNumber: "GB1", source: "private"), vat: &vat, utr: &utr)
        XCTAssertEqual([vat.valueToSave, utr.valueToSave], ["GB2", "1234567890"])

        // A later read never takes typed text away.
        read.finish(nil, vat: &vat, utr: &utr)
        XCTAssertEqual(read, .ready)
        XCTAssertEqual([vat.valueToSave, utr.valueToSave], ["GB2", "1234567890"])

        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let profile = try String(contentsOf: root.appendingPathComponent("Project Planner/Views/SettingsHubSupportViews.swift"), encoding: .utf8)
        XCTAssertTrue(profile.contains("guard let userId = userStore.currentUser?.id, taxIdsRead == .ready else { return }"))
        XCTAssertTrue(profile.contains("} else if taxIdsRead == .failed {\n                            Text(TaxIdsRead.notLoadedMessage)"))
        let editUser = try String(contentsOf: root.appendingPathComponent("Project Planner/Views/ManageUsersView.swift"), encoding: .utf8)
        XCTAssertTrue(editUser.contains("if canViewTaxIds && taxIdsRead == .ready && (vatDraft.isDirty || utrDraft.isDirty) {"))
        XCTAssertTrue(editUser.contains("if canViewTaxIds && !isLoadingTaxIds && taxIdsRead == .failed {\n                    Text(TaxIdsRead.notLoadedMessage)"))
    }

    func testDraftKeepsReplacesAndRemoves() {
        var draft = SensitiveFieldDraft()
        draft.reset(saved: "1234567890")
        XCTAssertFalse(draft.isDirty)
        XCTAssertEqual(draft.valueToSave, "1234567890")
        draft.typed = "  555  "
        XCTAssertEqual(draft.valueToSave, "555")
        draft.typed = ""
        draft.removed = true
        XCTAssertTrue(draft.isDirty)
        XCTAssertEqual(draft.valueToSave, "")
    }
}
