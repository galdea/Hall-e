import Foundation
import GRDB

/// A calendar belonging to a connected account (from calendarList.list).
/// `isSelected` drives which calendars are synced/shown.
struct CalendarSource: Codable, Identifiable, Hashable, FetchableRecord, PersistableRecord {
    var accountEmail: String
    var calendarId: String
    var summary: String
    var colorHex: String?
    var isPrimary: Bool
    var accessRole: String
    var isSelected: Bool

    /// Composite identity for SwiftUI lists.
    var id: String { "\(accountEmail)\u{1F}\(calendarId)" }

    static let databaseTableName = "calendar_source"

    enum Columns {
        static let accountEmail = Column(CodingKeys.accountEmail)
        static let calendarId = Column(CodingKeys.calendarId)
        static let isSelected = Column(CodingKeys.isSelected)
    }
}


extension CalendarSource {
    /// Refresh display metadata and ACLs while preserving each account's local visibility choices.
    static func updateGoogleList(_ entries: [CalendarListEntry], accountEmail: String,
                                 selectNewPrimary: Bool, in db: Database) throws {
        for entry in entries {
            let isPrimary = entry.primary == true
            let key = ["accountEmail": accountEmail, "calendarId": entry.id]
            let previous = try fetchOne(db, key: key)
            let source = CalendarSource(accountEmail: accountEmail, calendarId: entry.id,
                summary: entry.summaryOverride ?? entry.summary ?? entry.id, colorHex: entry.backgroundColor,
                isPrimary: isPrimary, accessRole: entry.accessRole ?? "reader",
                isSelected: previous?.isSelected ?? (selectNewPrimary && isPrimary))
            try source.save(db)
        }
    }
}
