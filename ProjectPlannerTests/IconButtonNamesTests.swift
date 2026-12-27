import XCTest

/// A button that shows only a picture has a name for VoiceOver, on the line above its identifier.
final class IconButtonNamesTests: XCTestCase {
    func testTheseIconButtonsHaveAName() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let buttons: [(file: String, identifier: String, name: String)] = [
            ("HSComponents", #""hsNavBar.button""#, #"backSymbol == "xmark" ? "Close" : "Back""#),
            ("HolidayView", #""leave.back2""#, #""Previous month""#),
            ("HolidayView", #""leave.chevronRight""#, #""Next month""#),
            ("HolidayView", #""leave.back3""#, #""Previous month""#),
            ("HolidayView", #""leave.chevronRight2""#, #""Next month""#),
            ("OperativeAnnualLeaveViews", #""operativeAnnualLeaveCalendar.back""#, #""Previous month""#),
            ("OperativeAnnualLeaveViews", #""operativeAnnualLeaveCalendar.chevronRight""#, #""Next month""#),
            ("DailyOverviewView", #""dailyOverview.back""#, #""Previous day""#),
            ("DailyOverviewView", #""dailyOverview.chevronRight""#, #""Next day""#),
            ("MaterialsProjectListUI", #""materialsWeekNavigator.back""#, #""Previous week""#),
            ("MaterialsProjectListUI", #""materialsWeekNavigator.chevronRight""#, #""Next week""#),
            ("ProjectsView", #""projects.all""#, #""Filter""#),
            ("SmallWorksView", #""smallWorks.all""#, #""Filter""#),
            ("ProjectDetailView", #""taskPeoplePicker.clear2""#, #""Clear search""#),
            ("ProjectDetailView", #""addProjectTask.row.\(index).clear""#, #""Remove photo""#),
            ("ProjectDetailView", #""taskCompletionPopup.row.\(captured.id).close""#, #""Remove photo""#),
            ("ManageUsersView", #""editUser.cameraFill""#, #""Change profile photo""#),
        ]
        for button in buttons {
            let screen = try String(contentsOf: root.appendingPathComponent("Project Planner/Views/\(button.file).swift"), encoding: .utf8)
            let lines = screen.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            let at = try XCTUnwrap(lines.firstIndex(of: ".accessibilityIdentifier(\(button.identifier))"), button.identifier)
            XCTAssertEqual(lines[at - 1], ".accessibilityLabel(\(button.name))", button.identifier)
        }
        // The tick beside a material says which material, and whether it is ticked.
        let send = try String(contentsOf: root.appendingPathComponent("Project Planner/Views/MaterialsSendListSheet.swift"), encoding: .utf8)
        XCTAssertTrue(send.contains(".accessibilityLabel(item.material)\n                            .accessibilityAddTraits(isSelected ? .isSelected : [])"))
    }
}
