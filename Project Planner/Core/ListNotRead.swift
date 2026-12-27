import Foundation

/// The words of a list with no rows. A list that could not be read never says that there is nothing in it (which reads as
/// "somebody deleted it"), and one whose rows a search hides never says "Add your first …".
enum ListNotRead {
    /// No rows, and only from this phone's own copy: without a signal that means "not read yet", not "none".
    nonisolated static func notRead(rows: Int, fromServer: Bool) -> Bool {
        rows == 0 && !fromServer
    }

    nonisolated static func title(_ none: String, list: String, notRead: Bool, hidden: Bool = false) -> String {
        if hidden { return "No \(list) match your search." }
        return notRead ? "Couldn\u{2019}t load \(list)" : none
    }

    nonisolated static func message(_ none: String, notRead: Bool, hidden: Bool = false) -> String {
        if hidden { return "Try another word." }
        return notRead ? "Check your connection and try again." : none
    }
}
