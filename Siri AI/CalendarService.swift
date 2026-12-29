import EventKit
import EventKitUI
import Foundation
import SwiftUI
import UIKit

// iPHONE app target only.

// MARK: - Apple Calendar integration via EventKit
@MainActor
final class CalendarService {
    static let shared = CalendarService()

    enum CalendarError: LocalizedError {
        case accessDenied
        case invalidDate
        case noDefaultCalendar
        case saveFailed(String)

        var errorDescription: String? {
            switch self {
            case .accessDenied:
                return "Calendar access is denied. Allow Calendar access in Settings to add events."
            case .invalidDate:
                return "Could not read a valid date for this event."
            case .noDefaultCalendar:
                return "No writable Apple Calendar is configured on this device."
            case .saveFailed(let detail):
                return "Could not save event: \(detail)"
            }
        }
    }

    let eventStore = EKEventStore()

    private init() {}

    /// Requests write-only Calendar access (iOS 17+) without asking for read access to existing events.
    func requestWriteAccess() async throws -> Bool {
        let status = EKEventStore.authorizationStatus(for: .event)
        switch status {
        case .fullAccess, .writeOnly:
            return true
        case .denied, .restricted:
            return false
        case .notDetermined:
            return try await eventStore.requestWriteOnlyAccessToEvents()
        @unknown default:
            return false
        }
    }

    /// Builds an unsaved `EKEvent` populated from an extracted date/event.
    func makeEvent(from extracted: ExtractedDateEvent, in store: EKEventStore) throws -> EKEvent {
        guard let start = extracted.startDate else { throw CalendarError.invalidDate }
        let end = extracted.endDate ?? (extracted.isAllDay ? start : start.addingTimeInterval(3600))

        let event = EKEvent(eventStore: store)
        event.title = extracted.title
        event.startDate = start
        event.endDate = end
        event.isAllDay = extracted.isAllDay
        if let location = extracted.location, !location.isEmpty {
            event.location = location
        }
        if let notes = extracted.notes, !notes.isEmpty {
            event.notes = notes
        }
        event.calendar = store.defaultCalendarForNewEvents
        return event
    }

    /// Saves a single extracted date/event directly to the user's default Apple Calendar.
    func addEvent(_ extracted: ExtractedDateEvent) async throws {
        let granted = try await requestWriteAccess()
        guard granted else { throw CalendarError.accessDenied }
        guard eventStore.defaultCalendarForNewEvents != nil else {
            throw CalendarError.noDefaultCalendar
        }

        let event = try makeEvent(from: extracted, in: eventStore)
        do {
            try eventStore.save(event, span: .thisEvent, commit: true)
        } catch {
            throw CalendarError.saveFailed(error.localizedDescription)
        }
    }

    /// Saves multiple extracted dates/events to the user's default Apple Calendar in one commit.
    func addEvents(_ events: [ExtractedDateEvent]) async throws -> Int {
        guard !events.isEmpty else { return 0 }
        let granted = try await requestWriteAccess()
        guard granted else { throw CalendarError.accessDenied }
        guard eventStore.defaultCalendarForNewEvents != nil else {
            throw CalendarError.noDefaultCalendar
        }

        var savedCount = 0
        for extracted in events {
            let event = try makeEvent(from: extracted, in: eventStore)
            do {
                try eventStore.save(event, span: .thisEvent, commit: false)
                savedCount += 1
            } catch {
                throw CalendarError.saveFailed(error.localizedDescription)
            }
        }

        do {
            try eventStore.commit()
        } catch {
            throw CalendarError.saveFailed(error.localizedDescription)
        }
        return savedCount
    }
}

// MARK: - Native Apple Calendar Event Editor Sheet
struct EventEditorSheet: UIViewControllerRepresentable {
    let extracted: ExtractedDateEvent
    let onComplete: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onComplete: onComplete)
    }

    func makeUIViewController(context: Context) -> EKEventEditViewController {
        let store = CalendarService.shared.eventStore
        let controller = EKEventEditViewController()
        controller.eventStore = store
        controller.event = try? CalendarService.shared.makeEvent(from: extracted, in: store)
        controller.editViewDelegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: EKEventEditViewController, context: Context) {}

    final class Coordinator: NSObject, EKEventEditViewDelegate {
        let onComplete: (Bool) -> Void

        init(onComplete: @escaping (Bool) -> Void) {
            self.onComplete = onComplete
        }

        func eventEditViewController(
            _ controller: EKEventEditViewController,
            didCompleteWith action: EKEventEditViewAction
        ) {
            controller.dismiss(animated: true) { [onComplete] in
                onComplete(action == .saved)
            }
        }
    }
}
