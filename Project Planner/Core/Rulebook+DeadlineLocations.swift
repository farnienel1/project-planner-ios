import Foundation

// RULEBOOK 1.92.0 §1 "A deadline on several floors": `deadlineLocationWriteFields(locations)`. `parseDeadlineItem` (read
// through `parseDeadlineDocument`) returns `locations`; `deadlineList` reads them for the Location filter.
extension CanonicalBusinessEngine {
    /// `deadlineLocationWriteFields(locations)` → `{ location: first floor or "", locations: the list }`. Nil when the
    /// script did not answer.
    nonisolated static func deadlineLocationWriteFields(_ locations: [String]) -> (location: String, locations: [String])? {
        guard let row = callJSON("deadlineLocationWriteFields", arguments: [locations]) as? [String: Any] else { return nil }
        let list = (row["locations"] as? [Any])?.compactMap { $0 as? String } ?? []
        return (row["location"] as? String ?? "", list)
    }
}
