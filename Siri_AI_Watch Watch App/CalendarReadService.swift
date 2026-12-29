import EventKit
import Foundation

/// Read-only access to the calendars available on this device.
@MainActor
final class CalendarReadService {
    static let shared = CalendarReadService()

    enum CalendarReadError: LocalizedError {
        case accessDenied
        case remindersAccessDenied
        case remindersUnavailable
        case invalidDate

        var errorDescription: String? {
            switch self {
            case .accessDenied:
                return "Calendar read access is denied. Allow full Calendar access in Settings."
            case .remindersAccessDenied:
                return "Reminders access is denied. Allow Reminders access in Settings."
            case .remindersUnavailable:
                return "Could not fetch reminders from EventKit."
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

    /// Reads reminders from all lists. A nil range returns all reminders, including undated ones.
    func readReminders(from: Date, to: Date, all: Bool) async throws -> [[String: Any]] {
        guard from < to else { throw CalendarReadError.invalidDate }
        let granted: Bool
        switch EKEventStore.authorizationStatus(for: .reminder) {
        case .fullAccess:
            granted = true
        case .notDetermined, .writeOnly:
            granted = try await eventStore.requestFullAccessToReminders()
        case .denied, .restricted:
            granted = false
        @unknown default:
            granted = false
        }
        guard granted else { throw CalendarReadError.remindersAccessDenied }

        // Fetch all statuses, then filter by due date. EventKit's completed
        // predicate filters by completion date, which can differ from the due date.
        let predicate = eventStore.predicateForReminders(in: nil)
        let fetched: [EKReminder]? = await withCheckedContinuation { continuation in
            _ = eventStore.fetchReminders(matching: predicate) { reminders in
                continuation.resume(returning: reminders)
            }
        }
        guard let fetched else { throw CalendarReadError.remindersUnavailable }
        let formatter = ISO8601DateFormatter()
        func date(from components: DateComponents) -> Date? {
            var calendar = components.calendar ?? Calendar.current
            if let zone = components.timeZone { calendar.timeZone = zone }
            return calendar.date(from: components)
        }
        func formatted(_ components: DateComponents) -> String? {
            guard let value = date(from: components) else { return nil }
            if components.hour == nil {
                var calendar = components.calendar ?? Calendar.current
                if let zone = components.timeZone { calendar.timeZone = zone }
                let parts = calendar.dateComponents([.year, .month, .day], from: value)
                return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
            }
            return formatter.string(from: value)
        }
        return fetched.compactMap { reminder in
            if !all {
                guard let components = reminder.dueDateComponents, let due = date(from: components),
                      due >= from, due < to else { return nil }
            }
            var item: [String: Any] = [
                "title": reminder.title ?? "Untitled reminder",
                "completed": reminder.isCompleted,
                "priority": reminder.priority,
                "list": reminder.calendar?.title ?? "Unknown list"
            ]
            if let due = reminder.dueDateComponents.flatMap(formatted) { item["due"] = due }
            if let start = reminder.startDateComponents.flatMap(formatted) { item["start"] = start }
            if let completed = reminder.completionDate { item["completed_at"] = formatter.string(from: completed) }
            if let notes = reminder.notes, !notes.isEmpty { item["notes"] = notes }
            if let url = reminder.url { item["url"] = url.absoluteString }
            return item
        }
    }

}
