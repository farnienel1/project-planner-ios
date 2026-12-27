import XCTest

/// The saves whose answers are tested elsewhere (`EditBookingUnchangedSaveTests`, `SubcontractorBookingEditTests`,
/// `ClashClusterDismissTests`) reach a screen or Firestore, so what they are given is checked in the source: without
/// these an answer could stop being used with every other test still passing.
final class BookingSaveCallSiteTests: XCTestCase {
    private func source(_ rel: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Project Planner")
        return try String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)
    }

    /// The function starting at `marker`, up to its closing brace.
    private func function(_ marker: String, in text: String) throws -> String {
        let start = try XCTUnwrap(text.range(of: marker), marker)
        let end = try XCTUnwrap(text.range(of: "\n    }\n", range: start.upperBound..<text.endIndex), marker)
        return String(text[start.lowerBound..<end.lowerBound])
    }

    private func count(_ needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    /// RULEBOOK 1.124.0 §5 `warningDismissWrites`: an approved pair stays approved when its card is dismissed.
    func testDismissWritesWhatTheRulebookAnswersForTheStoredApprovals() throws {
        let dismiss = try function("func dismiss(_ warning: Warning", in: source("Core/WarningResolutionStore.swift"))
        let read = try XCTUnwrap(dismiss.range(of: #"let resolvedKeys = decisions()["resolvedKeys"] as? [String] ?? []"#))
        let marked = try XCTUnwrap(dismiss.range(of: "dismissedResolutionKeys.formUnion(keys)"))
        XCTAssertLessThan(read.lowerBound, marked.lowerBound, "the approvals are read before this phone marks the keys")
        XCTAssertTrue(dismiss.contains(
            "let writes = CanonicalBusinessEngine.warningDismissWrites(keys: keys, resolvedKeys: resolvedKeys, dismissedByUserId: uid)"
        ))
        XCTAssertTrue(dismiss.contains("for write in writes "))
        XCTAssertFalse(dismiss.contains("warningResolutionWriteFields("), "never a write per key of its own")
    }

    /// RULEBOOK 1.160.0 §4.3: untouched hours stay as stored.
    func testTheSubcontractorSheetSavesThroughTheSharedHours() throws {
        let sheet = try source("Views/SubcontractorBookingEditSheet.swift")
        let save = try function("private func saveBooking(", in: sheet)
        XCTAssertTrue(save.contains("SubcontractorBookingHoursEdit.edited(booking, start: start, end: end, openedTimes: openedTimes)"))
        XCTAssertFalse(save.contains(".timeSlot ="), "the slot is decided there only")
        // The working hours of the booking's own day, on the sheet and at Save; both took today's.
        XCTAssertEqual(sheet.components(separatedBy: "referenceDay: booking.date,").count - 1, 2)
        XCTAssertFalse(sheet.contains("referenceDay: Date()"))
    }

    /// RULEBOOK 1.160.0 §1, §4.3: neither unchanged hours nor unchanged people are written.
    func testTheSubcontractorStoreWritesOnlyWhatChanged() throws {
        let save = try function("func saveBooking(\n        _ booking: SubcontractorBooking,", in: source("Core/SubcontractorStore.swift"))
        XCTAssertTrue(save.contains("let writesHours = !isEdit || loaded?.hasSameHours(as: booking) != true"))
        XCTAssertTrue(save.contains("let operativeNames = CanonicalBusinessEngine.subcontractorBookingPeopleNames("))
        XCTAssertTrue(save.contains("operativeNames: operativeNames,\n                        writesHours: writesHours\n"))
        let write = try function("func saveSubcontractorBooking(", in: source("FirebaseBackend.swift"))
        XCTAssertTrue(write.contains("if writesHours {"))
        XCTAssertTrue(write.contains("if let operativeNames {"))
        // The firm, job, day and status only when the edit changed them.
        XCTAssertTrue(save.contains("editedFrom: loaded,"))
        XCTAssertTrue(write.contains("if base?.storedProjectId != booking.storedProjectId { next[\"projectId\"]"))
        XCTAssertTrue(write.contains("if base?.status != booking.status { next[\"status\"]"))
    }

    /// RULEBOOK 1.160.0 §4.3: the save can only tell untouched wheels from the times they opened on.
    func testMyScheduleAndDailyOverviewPassTheTimesTheWheelsOpenedOn() throws {
        let mySchedule = try source("Views/MyScheduleView.swift")
        XCTAssertEqual(count("let opened = ScheduleBookingEditSave.openedTimes(", in: mySchedule), 2)
        XCTAssertEqual(count("openedTimes: opened)", in: mySchedule) + count("openedTimes: opened\n", in: mySchedule), 2)
        for marker in ["func saveManagerBookingEdit(", "func saveLabourBookingEdit("] {
            XCTAssertTrue(try function(marker, in: mySchedule).contains("openedTimes: openedTimes\n"), marker)
        }
        let overview = try source("Views/DailyOverviewView.swift")
        XCTAssertEqual(count("openedTimes: labourOpened", in: overview), 1)
        XCTAssertEqual(count("openedTimes: managerOpened", in: overview), 1)
        for marker in ["func saveOperativeBookingEdit(", "func saveManagerBookingEdit("] {
            XCTAssertTrue(try function(marker, in: overview).contains("openedTimes: openedTimes\n"), marker)
        }
    }
}
