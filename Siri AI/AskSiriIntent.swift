import AppIntents
import ActivityKit
import UIKit
import AVFoundation
import SwiftUI

// iPHONE app target only.

// MARK: - The Shortcuts action
/// "Siri Conversation": appears in the Shortcuts app (and can be put on the Action Button).
/// Because it is an AudioRecordingIntent, iOS lets it use the microphone without opening
/// the app, as long as a Live Activity (the Dynamic Island) is showing. Because it is also a
/// LiveActivityIntent, it is allowed to start that Live Activity from the background.
struct AskSiriIntent: AudioRecordingIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Siri Conversation"
    static let description = IntentDescription("Speak a question and hear Gemini's answer read aloud.")

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ShowsSnippetIntent {
        let outcome = await AskSiriCoordinator.shared.run(continuing: ChatSession())
        if let alertMessage = outcome.alertMessage {
            return .result(
                value: outcome.reply,
                snippetIntent: AlertSnippetIntent(title: "Siri Conversation", message: alertMessage)
            )
        }
        // No reply (cancelled or nothing heard) means no sheet.
        guard !outcome.reply.isEmpty else {
            return .result(value: outcome.reply, snippetIntent: EmptySnippetIntent())
        }
        ReplySheet.chatID = outcome.chatID
        ReplySheet.text = outcome.reply
        ReplySheet.isCollapsing = false
        return .result(value: outcome.reply, snippetIntent: ReplySnippetIntent(conversationID: outcome.chatID.uuidString))
    }
}

struct AskSiriShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: AskSiriIntent(),
            phrases: ["Ask \(.applicationName)", "Ask \(.applicationName) a question"],
            shortTitle: "Siri Conversation",
            systemImageName: "mic.fill"
        )
        AppShortcut(
            intent: AskChatIntent(),
            phrases: [
                "Chat with \(.applicationName)",
                "Message \(.applicationName)",
                "Start a chat in \(.applicationName)"
            ],
            shortTitle: "Ask Siri AI",
            systemImageName: "bubble.left.and.text.bubble.right.fill"
        )
        AppShortcut(
            intent: ContinueConversationIntent(),
            phrases: [
                "Continue chat in \(.applicationName)",
                "Follow up in \(.applicationName)"
            ],
            shortTitle: "Continue Chat",
            systemImageName: "arrow.turn.up.right"
        )
        AppShortcut(
            intent: AskFileIntent(),
            phrases: [
                "Ask \(.applicationName) about a file",
                "Analyze a file in \(.applicationName)"
            ],
            shortTitle: "Ask Siri about File",
            systemImageName: "doc.viewfinder"
        )
    }
}

// MARK: - Reply sheet
/// The latest spoken answer, shown in the sheet.
@MainActor
enum ReplySheet {
    static var text = ""
    static var chatID = UUID()
    /// True when the card on screen is this sheet, not the Shortcuts result card.
    static var isShowing = false
    /// True while a follow-up is listening/thinking so the previous reply collapses.
    static var isCollapsing = false

    /// Redraws whichever card is on screen after a button tap.
    static func reloadCard() {
        if isShowing { ReplySnippetIntent.reload() } else { ChatResponseSnippetIntent.reload() }
    }
}

// MARK: - Errors
enum AskSiriError: LocalizedError {
    case liveActivitiesOff
    case permissionsMissing

    var errorDescription: String? {
        switch self {
        case .liveActivitiesOff:
            return "Turn on Live Activities for this app in Settings."
        case .permissionsMissing:
            return "Open the app once to allow the microphone and speech recognition."
        }
    }
}

/// Lets the live transcript update the island at most every so often.
nonisolated final class UpdateThrottle: @unchecked Sendable {
    private var last = Date.distantPast
    private let lock = NSLock()

    func shouldFire(every interval: TimeInterval) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        guard now.timeIntervalSince(last) >= interval else { return false }
        last = now
        return true
    }
}

// MARK: - The whole flow
@MainActor
final class AskSiriCoordinator {
    static let shared = AskSiriCoordinator()
    typealias State = AskSiriAttributes.ContentState
    typealias Island = Activity<AskSiriAttributes>

    // MARK: Tuning
    private let minimumThinkingSeconds = 2.2
    /// With nothing being said or heard for this long, every Live Activity is removed.
    private let idleRemovalSeconds = 60.0
    private static let lastActivityKey = "askSiriLastActivity"

    private var chat = ChatSession()
    private let speaker = SpeechService()
    private var isSpeaking = false
    private var activeActivity: Island?
    private var capture: SpeechCapture?
    private var idleTask: Task<Void, Never>?
    private var stateObserver: Task<Void, Never>?
    private var backgroundID: UIBackgroundTaskIdentifier = .invalid
    private var thinkingPlayer: AVAudioPlayer?
    /// Goes up whenever a conversation is replaced or stopped, so old work gives up.
    private var generation = 0

    private init() {
        speaker.keepsSessionActive = true
        speaker.onFinished = { [weak self] in self?.finishSpeaking() }
    }

    /// The island's button: ask one more question in the same conversation.
    func askAgain() async {
        // Collapse the old answer while listening and thinking.
        let previous = ReplySheet.text
        ReplySheet.text = ""
        ReplySheet.isCollapsing = true
        if !previous.isEmpty { ReplySnippetIntent.reload() }

        let expected = generation + 1   // run() bumps it once
        let outcome = await run(continuing: chat)
        // Stopped or replaced (e.g. the app was opened): don't pop a sheet up.
        guard generation == expected else { return }

        // Bring in the new answer, or the old one again if the follow-up failed.
        ReplySheet.chatID = outcome.chatID
        ReplySheet.text = outcome.reply.isEmpty ? previous : outcome.reply
        ReplySheet.isCollapsing = false
        if !ReplySheet.text.isEmpty { ReplySnippetIntent.reload() }
    }

    /// The island's dismiss button (Listening state only): stops listening and ends the Live Activity.
    func dismiss() async {
        stop()
        await Self.removeAllActivities()
    }

    /// Stops everything: listening, speaking and the pending clean-up.
    func stop() {
        generation += 1
        capture?.cancel()
        capture = nil
        idleTask?.cancel()
        stateObserver?.cancel()
        speaker.stop()
        isSpeaking = false
        activeActivity = nil
        SpeechCapture.endSession()
        releaseBackground()
        thinkingPlayer?.stop()
    }

    struct Outcome {
        let reply: String
        let chatID: UUID
        /// Non-nil when an alert should be shown as a sheet instead of a Shortcuts notification.
        let alertMessage: String?
    }

    /// Listens for one question, answers it, reads the answer aloud, then goes idle.
    /// The microphone is not used again unless "Ask Again" is pressed.
    /// Never throws, so Shortcuts never displays a system error/cancellation notification banner.
    func run(continuing previous: ChatSession) async -> Outcome {
        stop()
        let id = generation
        chat = previous
        keepAwake()
        await removeStaleActivities()

        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            releaseBackground()
            return Outcome(reply: "", chatID: chat.id, alertMessage: AskSiriError.liveActivitiesOff.localizedDescription)
        }

        // The Live Activity must exist BEFORE the microphone opens.
        let listening = State(phase: .listening)
        let activity: Island
        if let current = Island.activities.first(where: { $0.activityState == .active }) {
            activity = current
        } else {
            do {
                activity = try Island.request(attributes: AskSiriAttributes(),
                                              content: ActivityContent(state: listening, staleDate: nil),
                                              pushType: nil)
            } catch {
                releaseBackground()
                return Outcome(reply: "", chatID: chat.id, alertMessage: String(error.localizedDescription.prefix(200)))
            }
        }
        activeActivity = activity
        observeDismissal(of: activity, id: id)
        await show(listening, on: activity)

        do {
            guard VoicePermissions.isGranted else { throw AskSiriError.permissionsMissing }
            let question = try await listen(on: activity, showing: listening)
            // The voice is ready before the island switches to speaking.
            let voice = try await answer(question, on: activity, id: id)

            // Start playback shortly after returning so the reply sheet can appear first.
            keepAwake()
            markActivity()
            isSpeaking = true
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(900))
                guard let self, id == self.generation, self.isSpeaking else { return }
                self.speaker.play(voice)
            }
            return Outcome(reply: chat.turns.last?.text ?? "", chatID: chat.id, alertMessage: nil)
        } catch {
            // Cancelled or superseded runs end silently (no notification banner, no error sheet).
            if Self.isCancellation(error) || id != generation {
                return Outcome(reply: "", chatID: chat.id, alertMessage: nil)
            }
            await fail(activity, error)
            // "I didn't catch that." is only shown in the island, never passed to Shortcuts.
            if Self.isNothingHeard(error) {
                return Outcome(reply: "", chatID: chat.id, alertMessage: nil)
            }
            let message = String(error.localizedDescription.prefix(200))
            return Outcome(reply: "", chatID: chat.id, alertMessage: message)
        }
    }

    private static func isNothingHeard(_ error: Error) -> Bool {
        if case SpeechCapture.CaptureError.nothingHeard = error { return true }
        return false
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let ns = error as NSError
        return (ns.domain == NSCocoaErrorDomain && ns.code == NSUserCancelledError)
            || (ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled)
    }

    private func finishSpeaking() {
        guard isSpeaking else { return }
        isSpeaking = false
        let id = generation
        let chatID = chat.id
        SpeechCapture.endSession()
        Task { await finishUp(id: id, chatID: chatID) }
    }

    private func finishUp(id: Int, chatID: UUID) async {
        guard id == generation else { return }
        if let activity = activeActivity {
            await show(State(phase: .ready, chatID: chatID.uuidString), on: activity)
        }
        guard id == generation else { return }
        scheduleIdleRemoval()
    }

    private func listen(on activity: Island, showing base: State) async throws -> String {
        let throttle = UpdateThrottle()
        let capture = SpeechCapture()
        self.capture = capture
        defer { self.capture = nil }
        return try await capture.capture { partial in
            guard throttle.shouldFire(every: 1.2) else { return }
            var state = base
            state.transcript = partial
            let content = ActivityContent(state: state, staleDate: nil)
            Task { await activity.update(content) }
        }
    }

    private func answer(_ question: String, on activity: Island, id: Int) async throws -> SpeechService.PreparedSpeech {
        let loop = Bundle.main.url(forResource: "Intelligence_Tone_2", withExtension: "m4a")
            .flatMap { try? AVAudioPlayer(contentsOf: $0) }
        loop?.numberOfLoops = 0
        loop?.volume = 0.5
        loop?.play()
        thinkingPlayer = loop
        defer { loop?.stop() }
        let start = Date()
        await show(State(phase: .thinking, transcript: question), on: activity)

        let spinner = Task {
            var spin = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                if Task.isCancelled { break }
                spin += 1
                await show(State(phase: .thinking, transcript: question, spin: spin), on: activity)
            }
        }
        let reply: String
        let voice: SpeechService.PreparedSpeech
        let gemini = GeminiService()
        do {
            reply = try await gemini.generateResponse(
                history: Array(chat.turns.suffix(20)), prompt: question)
            // Turn the answer into speech (the Google TTS request) while the thinking
            // animation is still playing, so speech starts without a gap.
            voice = await speaker.prepare(reply)
            try Task.checkCancellation()
        } catch {
            spinner.cancel()
            await spinner.value
            throw error
        }
        spinner.cancel()
        await spinner.value

        let wait = minimumThinkingSeconds - Date().timeIntervalSince(start)
        if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
        guard id == generation else { throw CancellationError() }

        chat.turns += [ChatTurn(role: "user", text: question),
                       ChatTurn(role: "model", text: reply, sources: gemini.sources, toolInvocations: gemini.toolInvocations)]
        ChatStore.shared.upsert(chat)

        // Find places and dates without delaying the voice, then add their cards.
        let chatID = chat.id, replyIndex = chat.turns.count - 1
        ReplySheet.chatID = chatID
        Task {
            await EntityExtractionStore.shared.extractAndStore(for: reply, chatID: chatID, turnIndex: replyIndex)
            if ReplySheet.chatID == chatID, !ReplySheet.text.isEmpty { ReplySnippetIntent.reload() }
        }

        // The answer is only spoken; the island never shows its text.
        await show(State(phase: .speaking, chatID: chat.id.uuidString), on: activity)
        return voice
    }

    // MARK: Live Activity helpers
    private func show(_ state: State, on activity: Island) async {
        markActivity()
        await activity.update(ActivityContent(state: state, staleDate: nil),
                              alertConfiguration: nil)
    }

    private func fail(_ activity: Island, _ error: Error) async {
        SpeechCapture.endSession()
        let message = String(error.localizedDescription.prefix(200))
        let state = State(phase: .error, message: message,
                          chatID: chat.turns.isEmpty ? nil : chat.id.uuidString)
        await show(state, on: activity)
        scheduleIdleRemoval()
    }

    /// When the Live Activity is dismissed or ends (swiped away, timed out, app opened),
    /// speech stops straight away.
    private func observeDismissal(of activity: Island, id: Int) {
        stateObserver?.cancel()
        stateObserver = Task { [weak self] in
            for await state in activity.activityStateUpdates {
                guard let self, id == self.generation else { return }
                if state == .dismissed || state == .ended {
                    self.stop()
                    return
                }
            }
        }
    }

    // MARK: Idle clean-up
    /// Starts the countdown after which every Live Activity is removed.
    private func scheduleIdleRemoval() {
        idleTask?.cancel()
        keepAwake()   // asks iOS for as much background time as it will give
        let seconds = idleRemovalSeconds
        idleTask = Task {
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            await Self.removeAllActivities()
            releaseBackground()
        }
    }

    /// iOS may suspend the app before the countdown ends. This is the backup: it runs when
    /// the app is opened or the shortcut runs again, and removes activities that have been
    /// idle for too long.
    func removeStaleActivities() async {
        guard capture == nil, !isSpeaking else { return }
        let last = UserDefaults.standard.double(forKey: Self.lastActivityKey)
        guard last > 0, Date().timeIntervalSince1970 - last > idleRemovalSeconds else { return }
        await Self.removeAllActivities()
    }

    private static func removeAllActivities() async {
        for activity in Island.activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    private func markActivity() {
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastActivityKey)
    }

    // MARK: Background time
    private func keepAwake() {
        releaseBackground()
        backgroundID = UIApplication.shared.beginBackgroundTask(withName: "AskSiri") { [weak self] in
            MainActor.assumeIsolated { self?.releaseBackground() }
        }
    }

    private func releaseBackground() {
        guard backgroundID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundID)
        backgroundID = .invalid
    }
}
