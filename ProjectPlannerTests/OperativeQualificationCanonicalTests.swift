import FirebaseFirestore
import XCTest
@testable import Project_Planner

@MainActor
final class OperativeQualificationCanonicalTests: XCTestCase {
    func testAssignedWriteKeepsTheOperativeFields() {
        let created = "2026-01-02T00:00:00.000Z"
        let write = CanonicalBusinessEngine.assignedQualificationWriteFields(
            CanonicalBusinessEngine.CanonicalAssignedQualificationRow(
                id: "EL-ECS-IE",
                name: "ECS Gold Card",
                hasEndDate: false,
                createdAtIso: created,
                updatedAtIso: created
            )
        )
        XCTAssertEqual(write?.id, "EL-ECS-IE")
        XCTAssertEqual(write?.name, "ECS Gold Card")
        XCTAssertEqual(write?.hasEndDate, false)
        XCTAssertEqual(write?.createdAtIso, created)
        XCTAssertEqual(write?.updatedAtIso, created)
        XCTAssertNil(write?.endDateIso)
        XCTAssertNil(
            CanonicalBusinessEngine.assignedQualificationWriteFields(
                CanonicalBusinessEngine.CanonicalAssignedQualificationRow(
                    id: "",
                    name: "CSCS",
                    hasEndDate: false,
                    createdAtIso: created,
                    updatedAtIso: created
                )
            )
        )
        XCTAssertNil(
            CanonicalBusinessEngine.assignedQualificationWriteFields(
                CanonicalBusinessEngine.CanonicalAssignedQualificationRow(
                    id: "Q1",
                    name: " ",
                    hasEndDate: false,
                    createdAtIso: created,
                    updatedAtIso: created
                )
            )
        )
    }

    func testMergeKeepsOtherQualificationsAndCertificateUrls() {
        let created = "2026-01-02T00:00:00.000Z"
        let merged = CanonicalBusinessEngine.mergeOperativeQualificationWrite(
            CanonicalBusinessEngine.CanonicalOperativeQualificationMergeInput(
                previous: CanonicalBusinessEngine.CanonicalOperativeQualificationMaps(
                    qualifications: [
                        CanonicalBusinessEngine.CanonicalAssignedQualificationRow(
                            id: "Q-OLD",
                            name: "CSCS",
                            hasEndDate: false,
                            createdAtIso: created,
                            updatedAtIso: created
                        ),
                    ],
                    qualificationExpiryDates: ["Q-OLD": "2026-09-01T00:00:00.000Z"],
                    qualificationCertificateURLs: ["Q-OLD": "https://files.example/cscs.pdf"]
                ),
                next: CanonicalBusinessEngine.CanonicalOperativeQualificationNext(
                    qualifications: [
                        CanonicalBusinessEngine.CanonicalAssignedQualificationRow(
                            id: "Q-NEW",
                            name: "First aid",
                            hasEndDate: false,
                            createdAtIso: created,
                            updatedAtIso: created
                        ),
                    ],
                    qualificationExpiryDates: ["Q-NEW": "2027-03-01T00:00:00.000Z"],
                    qualificationCertificateURLs: ["Q-NEW": "https://files.example/first-aid.pdf"],
                    removedCertificateIds: []
                )
            )
        )
        XCTAssertEqual(Set(merged?.qualifications.map(\.id) ?? []), ["Q-OLD", "Q-NEW"])
        XCTAssertEqual(merged?.qualifications.first { $0.id == "Q-OLD" }?.name, "CSCS")
        XCTAssertEqual(merged?.qualificationExpiryDates["Q-OLD"], "2026-09-01T00:00:00.000Z")
        XCTAssertEqual(merged?.qualificationExpiryDates["Q-NEW"], "2027-03-01T00:00:00.000Z")
        XCTAssertEqual(merged?.qualificationCertificateURLs["Q-OLD"], "https://files.example/cscs.pdf")
        XCTAssertEqual(merged?.qualificationCertificateURLs["Q-NEW"], "https://files.example/first-aid.pdf")
    }

    func testCertificateMergeKeepsPriorFilesAndDropsOnlyAClearedId() {
        XCTAssertEqual(
            CanonicalBusinessEngine.mergeQualificationCertificateUrls(
                existing: ["q1": "a", "q2": "b"],
                uploaded: ["q3": "c"]
            ),
            ["q1": "a", "q2": "b", "q3": "c"] as [String: String]?
        )
        XCTAssertEqual(
            CanonicalBusinessEngine.mergeQualificationCertificateUrls(
                existing: ["q1": "a", "q2": "b"],
                uploaded: [:],
                removedIds: ["q2"]
            ),
            ["q1": "a"] as [String: String]?
        )
        XCTAssertEqual(
            CanonicalBusinessEngine.qualificationCertificateUrl(
                urls: ["ABC-1": "https://files.example/old.pdf"],
                qualificationId: "abc-1"
            ),
            "https://files.example/old.pdf"
        )
        XCTAssertEqual(
            CanonicalBusinessEngine.removedQualificationCertificateIds(
                previousUrls: ["q1": "a", "q2": "b"],
                nextUrls: ["q1": "a"],
                assignedIds: ["q1", "q2"]
            ),
            ["q2"] as [String]?
        )
        XCTAssertEqual(
            CanonicalBusinessEngine.removedQualificationCertificateIds(
                previousUrls: ["q1": "a", "OTHER": "keep"],
                nextUrls: ["q1": "a"],
                assignedIds: ["q1"]
            ),
            [] as [String]?
        )
    }

    func testCertificateStoragePathUsesTheSharedPrefix() {
        XCTAssertEqual(
            CanonicalBusinessEngine.qualificationCertificateStoragePath(
                organizationId: "ORG1",
                operativeId: "OP1",
                qualificationId: "Q1",
                fileName: "uid_1_cscs.pdf"
            ),
            "organizations/ORG1/operatives/OP1/qualifications/Q1/certificates/uid_1_cscs.pdf"
        )
        XCTAssertNil(
            CanonicalBusinessEngine.qualificationCertificateStoragePath(
                organizationId: "",
                operativeId: "OP1",
                qualificationId: "Q1",
                fileName: "a.pdf"
            )
        )
    }

    func testEditorSaveKeepsAnUnloadedQualificationAndDropsOneItRemoved() {
        let created = Date(timeIntervalSince1970: 1_767_312_000)
        let old = Qualification(id: "Q-OLD", name: "CSCS", hasEndDate: false, createdAt: created, updatedAt: created)
        let hidden = Qualification(id: "Q-HIDDEN", name: "IPAF", hasEndDate: false, createdAt: created, updatedAt: created)
        let added = Qualification(id: "Q-NEW", name: "First aid", hasEndDate: false, createdAt: created, updatedAt: created)
        let merged = OperativeQualificationPatch.mergedWrite(
            stored: OperativeQualificationPatch.Maps(
                qualifications: [old, hidden],
                expiryDates: ["Q-OLD": created, "Q-HIDDEN": created],
                certificateURLs: [
                    "Q-OLD": "https://files.example/cscs.pdf",
                    "Q-HIDDEN": "https://files.example/ipaf.pdf",
                ]
            ),
            baselineIds: ["Q-OLD"],
            editor: OperativeQualificationPatch.Maps(
                qualifications: [added],
                expiryDates: ["Q-NEW": created],
                certificateURLs: ["Q-NEW": "https://files.example/first-aid.pdf"]
            )
        )
        XCTAssertEqual(Set(merged?.qualifications.map(\.id) ?? []), ["Q-HIDDEN", "Q-NEW"])
        XCTAssertEqual(merged?.qualificationCertificateURLs["Q-HIDDEN"], "https://files.example/ipaf.pdf")
        XCTAssertEqual(merged?.qualificationCertificateURLs["Q-NEW"], "https://files.example/first-aid.pdf")
        XCTAssertNil(merged?.qualificationCertificateURLs["Q-OLD"])
        XCTAssertNotNil(merged?.qualificationExpiryDates["Q-HIDDEN"])
        XCTAssertNil(merged?.qualificationExpiryDates["Q-OLD"])
    }

    private func qualification(_ id: String, _ name: String = "Card") -> Qualification {
        let created = Date(timeIntervalSince1970: 1_767_312_000)
        return Qualification(id: id, name: name, hasEndDate: false, createdAt: created, updatedAt: created)
    }

    /// A save that only changes a date or a certificate sends no list at all, so a save that waited for a signal does
    /// not undo what the office added or removed meanwhile.
    func testASaveThatDoesNotChangeTheListSendsNoList() {
        let list = OperativeQualificationPatch.listChanges(
            baselineIds: ["Q-CSCS"],
            editor: [qualification("Q-CSCS")],
            stored: [qualification("Q-CSCS"), qualification("Q-FIRST-AID")]
        )
        XCTAssertEqual(list, OperativeQualificationPatch.ListChanges())

        var changes = OperativeQualificationPatch.MapChanges()
        changes.setExpiry = ["Q-CSCS": Date(timeIntervalSince1970: 1_800_000_000)]
        let updates = FirebaseBackend.qualificationMapUpdateFields(removedRows: [], addedRows: [], changes: changes)
        XCTAssertEqual(updates.count, 1)
        XCTAssertNil(updates[0]["qualifications"])
        XCTAssertNotNil(updates[0]["updatedAt"])
        XCTAssertEqual(updates[0].count, 2)
    }

    /// The list goes as what the person added and removed; a save that does both is two writes, the maps in the last.
    func testAChangedListIsSentAsWhatWasAddedAndRemoved() {
        let list = OperativeQualificationPatch.listChanges(
            baselineIds: ["Q-CSCS", "Q-IPAF"],
            editor: [qualification("Q-IPAF"), qualification("Q-NEW")],
            stored: [qualification("Q-CSCS"), qualification("Q-IPAF"), qualification("Q-OFFICE")]
        )
        XCTAssertEqual(list.added.map(\.id), ["Q-NEW"])
        XCTAssertEqual(list.removedKeys, ["q-cscs"])

        var changes = OperativeQualificationPatch.MapChanges()
        changes.removeExpiry = ["Q-CSCS"]
        let both = FirebaseBackend.qualificationMapUpdateFields(
            removedRows: [["id": "Q-CSCS"]], addedRows: [["id": "Q-NEW"]], changes: changes
        )
        XCTAssertEqual(both.map(\.count), [2, 3])
        XCTAssertTrue(both.allSatisfy { $0["qualifications"] is FieldValue })
        let removed = FirebaseBackend.qualificationMapUpdateFields(
            removedRows: [["id": "Q-CSCS"]], addedRows: [], changes: changes
        )
        XCTAssertEqual(removed.map(\.count), [3])
        XCTAssertTrue(removed[0]["qualifications"] is FieldValue)
    }

    /// `arrayRemove` needs the row as it is stored, every field of it; ids compare without letter case.
    func testARemovedQualificationIsNamedByItsStoredRow() {
        let stored: [Any] = [
            ["id": "q-cscs", "name": "CSCS", "hasEndDate": true, "extra": 1] as [String: Any],
            ["id": "Q-IPAF", "name": "IPAF"] as [String: Any],
            "not a row",
        ]
        let rows = OperativeQualificationPatch.storedRows(stored, keys: ["q-cscs"])
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.count, 4)
        XCTAssertTrue(OperativeQualificationPatch.storedRows(stored, keys: []).isEmpty)
        XCTAssertTrue(OperativeQualificationPatch.storedRows(nil, keys: ["q-cscs"]).isEmpty)
    }

    /// Scan pass 2 (23 Nov): a qualifications save on an operative deleted elsewhere is refused with the rulebook's
    /// message, never re-created by a merge-set (RULEBOOK §1 `editOfMissingDocumentIsRefused`).
    func testQualificationSaveOnADeletedOperativeIsRefusedNotRecreated() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Project Planner/FirebaseBackend.swift")
        let backend = try String(contentsOf: root, encoding: .utf8)
        guard let start = backend.range(of: "func patchOperativeQualificationMaps("),
              let end = backend.range(of: "static func qualificationMapUpdateFields(", range: start.upperBound..<backend.endIndex) else {
            return XCTFail("patchOperativeQualificationMaps not found")
        }
        let body = String(backend[start.lowerBound..<end.lowerBound])
        XCTAssertFalse(body.contains("setData("), "never re-create a deleted operative")
        XCTAssertTrue(body.contains("editOfMissingDocumentMessage"))
        XCTAssertEqual(CanonicalBusinessEngine.editOfMissingDocumentIsRefused(isCreate: false, exists: false), true)
    }

    /// Qualifications need a signal (§2 `qualifications.save`): Save is refused while the phone knows it is offline, before
    /// anything on the screen changes, in the one editor behind Edit user and both My Qualifications screens.
    func testSavingQualificationsIsRefusedWithoutASignal() throws {
        XCTAssertFalse(OfflinePolicy.isEnabled(.saveQualification, isOnline: false))
        XCTAssertTrue(OfflinePolicy.isEnabled(.saveQualification, isOnline: true))
        XCTAssertEqual(
            OnlineOnlyActionError(actionId: OfflineAction.saveQualification.rawValue).localizedDescription,
            "Connect to the internet to change this"
        )
        let views = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Project Planner/Views")
        func source(_ name: String) throws -> String { try String(contentsOf: views.appendingPathComponent(name), encoding: .utf8) }
        let editor = try source("OperativeQualificationsEditorView.swift")
        let save = try XCTUnwrap(editor.range(of: "func saveChanges("))
        let refused = try XCTUnwrap(editor.range(of: "guard OfflinePolicy.isEnabled(.saveQualification, isOnline: smartCache.isOnline)", range: save.upperBound..<editor.endIndex))
        for change in ["selectedQualifications.formUnion(added)", "isSaving = true", "patchOperativeQualificationMaps(", "certificateUploadTargets = [:]"] {
            let place = try XCTUnwrap(editor.range(of: change, range: save.upperBound..<editor.endIndex), change)
            XCTAssertLessThan(refused.lowerBound, place.lowerBound, change)
        }
        for name in ["ManageUsersView.swift", "QualificationsManagementView.swift", "HomeView.swift"] {
            XCTAssertTrue(try source(name).contains("OperativeQualificationsEditorView("), name)
        }
    }
}
