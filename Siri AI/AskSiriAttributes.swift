import ActivityKit
import AppIntents
import Foundation

// Add this file to BOTH the iPhone app target and the Live Activity widget extension target.

nonisolated struct AskSiriAttributes: ActivityAttributes {
    nonisolated struct ContentState: Codable, Hashable {
        enum Phase: String, Codable, Hashable {
            case listening, thinking, speaking, ready, error
        }

        var phase: Phase
        /// What the user said (shown while listening / thinking).
        var transcript: String = ""
        /// Error text (error phase).
        var message: String = ""
        /// Increases by one on each update while thinking; every step turns the blobs a quarter turn.
        var spin: Int = 0
        /// The saved chat to open when the island is tapped.
        var chatID: String? = nil
        /// True during the typing Shortcuts experience so the island hides the mic icon and shows "Siri AI".
        var isTyping: Bool = false

        init(
            phase: Phase,
            transcript: String = "",
            message: String = "",
            spin: Int = 0,
            chatID: String? = nil,
            isTyping: Bool = false
        ) {
            self.phase = phase
            self.transcript = transcript
            self.message = message
            self.spin = spin
            self.chatID = chatID
            self.isTyping = isTyping
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            phase = try container.decode(Phase.self, forKey: .phase)
            transcript = try container.decodeIfPresent(String.self, forKey: .transcript) ?? ""
            message = try container.decodeIfPresent(String.self, forKey: .message) ?? ""
            spin = try container.decodeIfPresent(Int.self, forKey: .spin) ?? 0
            chatID = try container.decodeIfPresent(String.self, forKey: .chatID)
            isTyping = try container.decodeIfPresent(Bool.self, forKey: .isTyping) ?? false
        }
    }
}

/// The island's microphone button. The system runs it inside the iPhone app.
/// The microphone only turns on when this button is pressed.
struct AskAgainIntent: AudioRecordingIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Ask Again"
    static let isDiscoverable = false

    @MainActor
    func perform() async throws -> some IntentResult {
        await AskSiriBridge.askAgain?()
        return .result()
    }
}

/// Dismisses the active Live Activity and stops listening (shown during the Listening phase only).
struct DismissLiveActivityIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Dismiss Siri Conversation"
    static let isDiscoverable = false

    @MainActor
    func perform() async throws -> some IntentResult {
        if let dismiss = AskSiriBridge.dismiss {
            await dismiss()
        } else {
            for activity in Activity<AskSiriAttributes>.activities {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
        return .result()
    }
}

/// Set by the iPhone app at launch, so the widget target needn't know the app's code.
@MainActor
enum AskSiriBridge {
    static var askAgain: (() async -> Void)?
    static var dismiss: (() async -> Void)?
}
