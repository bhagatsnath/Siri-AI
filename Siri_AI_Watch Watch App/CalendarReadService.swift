import EventKit
import Foundation

/// Read-only access to the calendars available on this device.
@MainActor
final class CalendarReadService {
    static let shared = CalendarReadService()

    enum CalendarReadError: LocalizedError {
        case accessDenied
        case invalidDate

        var errorDescription: String? {
            switch self {
            case .accessDenied:
                return "Calendar read access is denied. Allow full Calendar access in Settings."
            case .invalidDate:
                return "Provide a valid date range with the start before the end."
            }
        }
    }

    private let eventStore = EKEventStore()

    private init() {}

    /// Reading events requires full access, including when write-only access was granted earlier.
    func requestReadAccess() async throws -> Bool {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess:
            return true
        case .denied, .restricted:
            return false
        case .notDetermined, .writeOnly:
            return try await eventStore.requestFullAccessToEvents()
        @unknown default:
            return false
        }
    }

    /// Returns events overlapping the half-open interval [from, to) across all calendars.
    func readEvents(from: Date, to: Date) async throws -> [[String: Any]] {
        guard from < to else { throw CalendarReadError.invalidDate }
        guard try await requestReadAccess() else { throw CalendarReadError.accessDenied }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        var results: [[String: Any]] = []
        var cursor = from
        // EventKit limits event predicates to four years. Use smaller windows and
        // retain events in the window where they first overlap the requested range.
        while cursor < to {
            guard let nextYear = Calendar.current.date(byAdding: .year, value: 1, to: cursor),
                  nextYear > cursor else { throw CalendarReadError.invalidDate }
            let end = min(nextYear, to)
            let predicate = eventStore.predicateForEvents(withStart: cursor, end: end, calendars: nil)
            for event in eventStore.events(matching: predicate) {
                guard let start = event.startDate, let finish = event.endDate,
                      start < end, (finish > cursor || (finish == start && start >= cursor)),
                      cursor == from || start >= cursor else { continue }
                var item: [String: Any] = [
                    "title": event.title ?? "Untitled event",
                    "start": formatter.string(from: start),
                    "end": formatter.string(from: finish),
                    "all_day": event.isAllDay,
                    "calendar": event.calendar?.title ?? "Unknown calendar"
                ]
                if let location = event.location, !location.isEmpty { item["location"] = location }
                if let notes = event.notes, !notes.isEmpty { item["notes"] = notes }
                if let url = event.url { item["url"] = url.absoluteString }
                results.append(item)
            }
            cursor = end
        }
        return results
    }

}
