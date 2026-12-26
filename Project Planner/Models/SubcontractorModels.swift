import Foundation

enum SubcontractorContactPosition: String, CaseIterable, Codable, Identifiable {
    case finance = "Finance"
    case contractManager = "Contract Manager"
    case projectManager = "Project Manager"
    case siteManager = "Site Manager"
    case supervisor = "Supervisor"
    case installer = "Installer"
    
    var id: String { rawValue }
}

struct SubcontractorContact: Identifiable, Codable, Hashable {
    let id: UUID
    var name: String
    var email: String
    var contactNumber: String
    var position: SubcontractorContactPosition
    /// Display trade. Custom values are stored here and override the role picker.
    var tradeType: String
    var createdAt: Date
    
    init(
        id: UUID = UUID(),
        name: String,
        email: String,
        contactNumber: String,
        position: SubcontractorContactPosition,
        tradeType: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.email = email
        self.contactNumber = contactNumber
        self.position = position
        let trimmed = tradeType?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.tradeType = trimmed.isEmpty ? position.rawValue : trimmed
        self.createdAt = createdAt
    }

    var displayTrade: String {
        let trimmed = tradeType.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? position.rawValue : trimmed
    }
}

struct Subcontractor: Identifiable, Codable, Hashable {
    let id: UUID
    var name: String
    var subcontractorType: String
    var website: String?
    var address: String?
    var contacts: [SubcontractorContact]
    var createdAt: Date
    var updatedAt: Date
    /// `organizations/{org}/subcontractors/{id}` as stored (RULEBOOK 1.6.0 §1: stored case, a non-UUID id is kept).
    /// Nil on a firm made in this app before it was saved: its id is `id.uuidString`. Use `documentId`.
    var firestoreDocumentId: String? = nil
    /// RULEBOOK 1.80.0 §30: insurance and RAMS documents (`parseSubcontractorDocuments`). Never written by a firm save.
    var documents: RulebookSubcontractorDocuments? = nil

    /// The Firestore document id every write and lookup addresses.
    var documentId: String {
        let stored = firestoreDocumentId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return stored.isEmpty ? id.uuidString : stored
    }
    
    init(
        id: UUID = UUID(),
        name: String,
        subcontractorType: String,
        website: String? = nil,
        address: String? = nil,
        contacts: [SubcontractorContact] = [],
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        firestoreDocumentId: String? = nil,
        documents: RulebookSubcontractorDocuments? = nil
    ) {
        self.id = id
        self.name = name
        self.subcontractorType = subcontractorType
        self.website = website
        self.address = address
        self.contacts = contacts
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.firestoreDocumentId = firestoreDocumentId
        self.documents = documents
    }
}

struct SubcontractorBooking: Identifiable, Codable, Hashable {
    let id: UUID
    var subcontractorId: UUID
    var projectId: UUID
    var date: Date
    var timeSlot: TimeSlot
    var workStartTime: String?
    var workEndTime: String?
    var isBreakRemoved: Bool
    var bookedBy: String
    var status: BookingStatus
    /// Specific subcontractor contacts (operatives) on site; empty = firm-wide / general attendance.
    var bookedContactIds: [UUID]
    var createdAt: Date
    var updatedAt: Date
    /// `subcontractorBookings/{id}` as stored (RULEBOOK 1.7.0 §1: stored case, a non-UUID id is kept). Nil on a
    /// booking made in this app and not saved yet: it is then created at `id.uuidString`.
    var firestoreDocumentId: String? = nil
    /// `subcontractorId` and `projectId` exactly as stored (web may write lower-case or non-UUID ids).
    var subcontractorKey: String? = nil
    var projectKey: String? = nil
    /// `bookedContactIds` exactly as stored.
    var bookedContactKeys: [String] = []
    /// `bookedOperativeNames` as stored (web writes them; empty = general attendance).
    var storedOperativeNames: [String] = []

    /// The Firestore document id every write and delete addresses.
    var documentId: String {
        let stored = firestoreDocumentId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return stored.isEmpty ? id.uuidString : stored
    }

    var storedSubcontractorId: String { WorkDocumentKeys.storedId(for: subcontractorId, key: subcontractorKey) }
    var storedProjectId: String { WorkDocumentKeys.storedId(for: projectId, key: projectKey) }
    var storedContactIds: [String] {
        bookedContactIds.map { contactId in
            WorkDocumentKeys.storedId(
                for: contactId,
                key: bookedContactKeys.first { Manager.stableId(forFirestoreDocumentId: $0) == contactId }
            )
        }
    }
    
    init(
        id: UUID = UUID(),
        subcontractorId: UUID,
        projectId: UUID,
        date: Date,
        timeSlot: TimeSlot,
        workStartTime: String? = nil,
        workEndTime: String? = nil,
        isBreakRemoved: Bool = false,
        bookedBy: String,
        status: BookingStatus = .confirmed,
        bookedContactIds: [UUID] = [],
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.subcontractorId = subcontractorId
        self.projectId = projectId
        self.date = date
        self.timeSlot = timeSlot
        self.workStartTime = workStartTime
        self.workEndTime = workEndTime
        self.isBreakRemoved = isBreakRemoved
        self.bookedBy = bookedBy
        self.status = status
        self.bookedContactIds = bookedContactIds
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

extension SubcontractorBooking {
    /// The same slot, start, finish and "No unpaid break" (the four hour fields of the document).
    func hasSameHours(as other: SubcontractorBooking) -> Bool {
        timeSlot == other.timeSlot
            && workStartTime == other.workStartTime
            && workEndTime == other.workEndTime
            && isBreakRemoved == other.isBreakRemoved
    }

    /// What Edit booking changed (`opened` → this booking), laid on the booking this phone holds now: a colleague's change
    /// that arrived while the sheet was open stays (RULEBOOK §1 "Never re-save what you didn't change"). The sheet edits
    /// the hours and the people; each goes as one. Nothing arrived meanwhile, or not an edit: this booking.
    func editLaid(over live: SubcontractorBooking?, openedAs opened: SubcontractorBooking?) -> SubcontractorBooking {
        guard let live, let opened else { return self }
        var merged = live
        if !hasSameHours(as: opened) {
            merged.timeSlot = timeSlot
            merged.workStartTime = workStartTime
            merged.workEndTime = workEndTime
            merged.isBreakRemoved = isBreakRemoved
        }
        if Set(bookedContactIds) != Set(opened.bookedContactIds) { merged.bookedContactIds = bookedContactIds }
        merged.updatedAt = updatedAt
        return merged
    }

    func bookedOperativeNames(subcontractor: Subcontractor?) -> [String] {
        guard let subcontractor, !bookedContactIds.isEmpty else { return [] }
        return bookedContactIds.compactMap { id in
            subcontractor.contacts.first(where: { $0.id == id })?.name
        }
    }
}

extension Subcontractor {
    /// Firms by name without regard to capitals, as the website's `localeCompare`: "acme" stands with the A's, not after Z.
    static func byName(_ a: Subcontractor, _ b: Subcontractor) -> Bool {
        a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
    }
}

extension SubcontractorBooking {
    /// Mirror as an operative-style `Booking` so scheduling helpers (hours, subtitles) stay consistent.
    func payrollMirrorBooking() -> Booking {
        Booking(
            id: id,
            operativeId: subcontractorId,
            projectId: projectId,
            date: date,
            timeSlot: timeSlot,
            bookedBy: bookedBy,
            status: status,
            workStartTime: workStartTime,
            workEndTime: workEndTime,
            isBreakRemoved: isBreakRemoved,
        )
    }
}
