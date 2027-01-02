import ActivityKit
import AppIntents
import AVFoundation
import Foundation
import LinkPresentation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// iPHONE app target only.

// MARK: - Conversation entity (exposes saved ChatSessions to Shortcuts)
nonisolated struct ConversationEntity: AppEntity, Identifiable, Hashable, Sendable {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Conversation")
    static let defaultQuery = ConversationQuery()

    let id: UUID
    let title: String
    let subtitle: String
    let exchangeCount: Int
    let startedAt: Date

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(title)",
            subtitle: "\(subtitle)",
            image: .init(systemName: "bubble.left.and.text.bubble.right.fill")
        )
    }

    init(session: ChatSession) {
        self.id = session.id
        self.title = session.title
        self.startedAt = session.startedAt
        let pairs = max(session.turns.count / 2, session.turns.isEmpty ? 0 : 1)
        self.exchangeCount = pairs
        if let lastReply = session.turns.last(where: { $0.role == "model" })?.text {
            self.subtitle = String(lastReply.prefix(80))
        } else {
            self.subtitle = "\(pairs) \(pairs == 1 ? "turn" : "turns")"
        }
    }
}

struct ConversationQuery: EntityStringQuery {
    @MainActor
    func entities(for identifiers: [ConversationEntity.ID]) async throws -> [ConversationEntity] {
        identifiers.compactMap { id in
            ChatStore.shared.chat(withID: id).map(ConversationEntity.init(session:))
        }
    }

    @MainActor
    func entities(matching string: String) async throws -> [ConversationEntity] {
        let query = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return try await suggestedEntities() }
        return ChatStore.shared.chats
            .filter { session in
                session.title.lowercased().contains(query)
                    || session.turns.contains { $0.text.lowercased().contains(query) }
            }
            .map(ConversationEntity.init(session:))
    }

    @MainActor
    func suggestedEntities() async throws -> [ConversationEntity] {
        ChatStore.shared.chats.prefix(10).map(ConversationEntity.init(session:))
    }
}

// MARK: - Shared conversation engine (reuses GeminiService, ChatStore, and SpeechService)
@MainActor
final class ShortcutConversationEngine {
    static let shared = ShortcutConversationEngine()

    static let maxHistoryTurns = 20
    static let maxContinuousTurns = 20
    /// Compact budget for `requestValue` dialogs where the keyboard, text field,
    /// and Cancel/Done buttons share the same floating Shortcuts card.
    nonisolated static let maxPromptCharacters = 350
    nonisolated static let maxPromptLines = 10
    nonisolated static let estimatedCharsPerLine = 32
    /// Larger budget when no keyboard/text field is shown (e.g. non-continuous final result).
    nonisolated static let maxDialogCharacters = 900

    private let speaker = SpeechService()
    private var speechDone: CheckedContinuation<Void, Never>?
    private var speechGeneration = 0
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private(set) var activeSpeakingChatID: UUID?
    private var reloadSnippetOnFinish = false
    private var isPreparingSpeech = false
    private var speechTask: Task<Void, Never>?

    private init() {
        speaker.onFinished = { [weak self] in self?.finishSpeaking() }
    }

    /// Sends one prompt (with optional media attachments) using the existing conversation history,
    /// saves to ChatStore and ChatAttachmentStore, and syncs text turns to Watch.
    func sendTurn(
        prompt: String,
        attachments: [PendingAttachment] = [],
        in session: inout ChatSession
    ) async throws -> String {
        let allTurns = session.turns
        let history = Array(allTurns.suffix(Self.maxHistoryTurns))
        let historyMedia = ChatAttachmentStore.shared.historyMedia(
            forChatID: session.id,
            totalTurnCount: allTurns.count,
            historyCount: history.count
        )
        let spinnerHandle = ThinkingSnippet.start(prompt: prompt)
        let gemini = GeminiService()
        let reply: String
        do {
            reply = try await gemini.generateResponse(
                history: history,
                prompt: prompt,
                attachments: attachments.map(\.asGeminiMedia),
                historyAttachments: historyMedia
            )
            await spinnerHandle.stop()
        } catch {
            await spinnerHandle.stop()
            throw error
        }
        let userTurnIndex = allTurns.count
        if !attachments.isEmpty {
            ChatAttachmentStore.shared.savePending(attachments, forChatID: session.id, turnIndex: userTurnIndex)
        }
        session.turns.append(contentsOf: [
            ChatTurn(role: "user", text: prompt),
            ChatTurn(role: "model", text: reply, sources: gemini.sources, toolInvocations: gemini.toolInvocations)
        ])
        ChatStore.shared.saveAndSync(session)
        return reply
    }

    func isSpeaking(chatID: UUID) -> Bool {
        activeSpeakingChatID == chatID
    }

    func isPreparing(chatID: UUID) -> Bool {
        isPreparingSpeech && activeSpeakingChatID == chatID
    }

    /// Toggles reading aloud from the Shortcuts snippet button.
    /// Returns straight away so the snippet can redraw with a spinner while the audio
    /// is fetched. Tapping again during loading or playback stops it.
    func toggleSpeaking(_ text: String, chatID: UUID) {
        if activeSpeakingChatID == chatID {
            stopSpeaking()
            return
        }

        stopSpeaking()
        speechGeneration += 1
        let token = speechGeneration
        activeSpeakingChatID = chatID
        isPreparingSpeech = true
        reloadSnippetOnFinish = true
        beginBackgroundTask()

        // Claim the audio session while the button's intent is still running:
        // iOS may refuse to activate it from the background afterwards.
        let audioSession = AVAudioSession.sharedInstance()
        try? audioSession.setCategory(.playback, mode: .spokenAudio)
        try? audioSession.setActive(true)

        speechTask = Task {
            let prepared = await speaker.prepare(text)
            guard token == speechGeneration, !Task.isCancelled else { return }
            isPreparingSpeech = false
            speaker.play(prepared)
            ChatResponseSnippetIntent.reload()   // spinner -> Stop
        }
    }

    /// Speaks a reply using the existing SpeechService and waits until playback completes or stops.
    func speakAndWait(_ text: String) async {
        stopSpeaking()
        speechGeneration += 1
        let token = speechGeneration
        reloadSnippetOnFinish = false
        beginBackgroundTask()

        let prepared = await speaker.prepare(text)
        guard token == speechGeneration, !Task.isCancelled else {
            if token == speechGeneration {
                finishSpeaking()
            }
            return
        }

        await withCheckedContinuation { continuation in
            speechDone = continuation
            speaker.play(prepared)
        }
    }

    func stopSpeaking() {
        speechGeneration += 1
        speechTask?.cancel()
        speechTask = nil
        speaker.stop()
        finishSpeaking()
    }

    private func finishSpeaking() {
        let shouldReload = reloadSnippetOnFinish
        reloadSnippetOnFinish = false
        activeSpeakingChatID = nil
        if isPreparingSpeech {
            // Cancelled while loading: nothing played, so release the session here.
            isPreparingSpeech = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        speechDone?.resume()
        speechDone = nil
        endBackgroundTask()
        if shouldReload {
            ChatResponseSnippetIntent.reload()
        }
    }

    private func beginBackgroundTask() {
        endBackgroundTask()
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "ShortcutTTS") { [weak self] in
            MainActor.assumeIsolated {
                self?.endBackgroundTask()
            }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTaskID)
        backgroundTaskID = .invalid
    }

    /// Truncates replies to fit inside the native Shortcuts/Siri dialog while preserving full text in storage and output.
    /// Counts both explicit newlines and estimated wrapped lines so tall replies cannot push the text field off-screen.
    static func dialogPreview(
        _ text: String,
        limit: Int = maxDialogCharacters,
        maxLines: Int? = nil,
        suffix: String = "…"
    ) -> String {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return "" }

        let contentLimit = max(limit - suffix.count, 1)
        var result = ""
        var usedLines = 0
        var truncated = false

        let lines = normalized.components(separatedBy: "\n")
        for (index, rawLine) in lines.enumerated() {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            let separator = result.isEmpty ? "" : "\n"
            let remainingChars = contentLimit - result.count - separator.count
            if remainingChars <= 0 {
                truncated = true
                break
            }

            if let maxLines {
                let lineCost = max(1, Int(ceil(Double(max(line.count, 1)) / Double(estimatedCharsPerLine))))
                if usedLines >= maxLines {
                    truncated = true
                    break
                }
                if usedLines + lineCost > maxLines {
                    let allowedLines = maxLines - usedLines
                    let maxLineChars = min(remainingChars, allowedLines * estimatedCharsPerLine)
                    if maxLineChars > 0 {
                        let clipped = trimAtWordBoundary(line, maxLength: maxLineChars)
                        if !clipped.isEmpty {
                            result += separator + clipped
                        }
                    }
                    truncated = true
                    break
                }
                if line.count > remainingChars {
                    if remainingChars > 0 {
                        let clipped = trimAtWordBoundary(line, maxLength: remainingChars)
                        if !clipped.isEmpty {
                            result += separator + clipped
                        }
                    }
                    truncated = true
                    break
                }
                result += separator + line
                usedLines += lineCost
            } else {
                if line.count > remainingChars {
                    if remainingChars > 0 {
                        let clipped = trimAtWordBoundary(line, maxLength: remainingChars)
                        if !clipped.isEmpty {
                            result += separator + clipped
                        }
                    }
                    truncated = true
                    break
                }
                result += separator + line
            }

            if index < lines.count - 1 && result.count >= contentLimit {
                truncated = true
                break
            }
        }

        guard truncated else { return normalized }
        return result.trimmingCharacters(in: .whitespacesAndNewlines) + suffix
    }

    private static func trimAtWordBoundary(_ text: String, maxLength: Int) -> String {
        guard text.count > maxLength else { return text }
        let cutoff = text.index(text.startIndex, offsetBy: maxLength)
        let prefix = text[..<cutoff]
        if let lastSpace = prefix.lastIndex(of: " "),
           text.distance(from: text.startIndex, to: lastSpace) > maxLength / 2 {
            return String(text[..<lastSpace])
        }
        return String(prefix)
    }

    /// Keyboard-safe dialog for follow-up `requestValue` prompts so text never overlaps the input field or buttons.
    static func makePromptDialog(_ text: String) -> IntentDialog {
        let preview = dialogPreview(
            text,
            limit: maxPromptCharacters,
            maxLines: maxPromptLines,
            suffix: "… (full in app)"
        )
        return IntentDialog(full: "\(preview)", supporting: "\(preview)")
    }

    static func makeDialog(_ text: String) -> IntentDialog {
        let preview = dialogPreview(text)
        return IntentDialog(full: "\(preview)", supporting: "\(preview)")
    }

    static func runConversationLoop(
        initialPrompt: String,
        initialAttachments: [PendingAttachment] = [],
        session: inout ChatSession,
        continuousChat: Bool,
        speakResponse: Bool,
        requestNextPrompt: (IntentDialog) async throws -> String
    ) async throws -> (reply: String, turnsTaken: Int) {
        var currentPrompt = initialPrompt
        var currentAttachments = initialAttachments
        var latestReply = ""
        var turnsTaken = 0

        while true {
            let reply = try await shared.sendTurn(
                prompt: currentPrompt,
                attachments: currentAttachments,
                in: &session
            )
            currentAttachments = []
            latestReply = reply
            turnsTaken += 1

            if speakResponse {
                await shared.speakAndWait(reply)
            }

            guard continuousChat, turnsTaken < maxContinuousTurns else { break }

            let nextPrompt: String
            do {
                nextPrompt = try await requestNextPrompt(makePromptDialog(reply))
            } catch {
                // Dismissing or canceling the follow-up prompt ends the conversation gracefully
                // so the Shortcut still receives the latest answer and saved chat.
                break
            }

            let trimmed = nextPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { break }
            currentPrompt = trimmed
        }

        return (latestReply, turnsTaken)
    }

    static func completionDialog(latestReply: String, turnsTaken: Int, continuousChat: Bool) -> IntentDialog {
        if turnsTaken > 1 {
            return IntentDialog("Conversation saved (\(turnsTaken) exchanges).")
        }
        return IntentDialog("Conversation saved.")
    }

    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError || Task.isCancelled { return true }
        let ns = error as NSError
        return (ns.domain == NSCocoaErrorDomain && ns.code == NSUserCancelledError)
            || (ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled)
    }

    static func alertMessage(for error: Error) -> String {
        let raw = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        return String(raw.prefix(240))
    }
}

// MARK: - Orb snippet card for typed Shortcuts queries
/// Snippets can't run a continuous animation. They animate between reloads,
/// so the app changes this state and reloads the card about once a second.
@MainActor
private final class ThinkingSnippet {
    static var prompt = ""
    static var split = false
    static var spin = 0

    private var task: Task<Void, Never>?

    static func start(prompt: String) -> ThinkingSnippet {
        Self.prompt = prompt
        split = false
        spin = 0
        ThinkingSnippetIntent.reload()   // shows the card if it isn't on screen

        let handle = ThinkingSnippet()
        handle.task = Task {
            try? await Task.sleep(for: .milliseconds(350))
            while !Task.isCancelled {
                split = true
                spin += 1
                ThinkingSnippetIntent.reload()
                try? await Task.sleep(for: .seconds(1))
            }
        }
        return handle
    }

    /// Merges the blobs back into one circle.
    func stop() async {
        task?.cancel()
        await task?.value
        Self.split = false
        ThinkingSnippetIntent.reload()
    }
}

struct ThinkingSnippetIntent: SnippetIntent {
    static let title: LocalizedStringResource = "Thinking"
    static let isDiscoverable = false

    @MainActor
    func perform() async throws -> some IntentResult & ShowsSnippetView {
        .result(view: ThinkingSnippetView(prompt: ThinkingSnippet.prompt,
                                          split: ThinkingSnippet.split,
                                          spin: ThinkingSnippet.spin))
    }
}

private struct ThinkingSnippetView: View {
    let prompt: String
    let split: Bool
    let spin: Int

    var body: some View {
        VStack(spacing: 10) {
            SnippetOrb(split: split, spin: spin)
                .frame(width: 110, height: 110)
                .background(Color.black)
                .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
            Text(prompt)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(16)
    }
}

/// Same metaballs as the Live Activity's BlobsView (that one lives in the widget target).
private struct SnippetOrb: View {
    let split: Bool
    let spin: Int
    private let side: CGFloat = 110

    var body: some View {
        let circle = side * 0.62
        ZStack {
            Color.black
            ZStack {
                ForEach(0..<4, id: \.self) { index in
                    Ellipse()
                        .fill(Color.white)
                        .frame(width: split ? side * 0.17 : circle,
                               height: split ? side * 0.36 : circle)
                        .offset(x: split ? side * 0.28 : 0)
                        .rotationEffect(.degrees(Double(index) * 90))
                }
            }
            .rotationEffect(.degrees(Double(spin) * 90))
        }
        .frame(width: side, height: side)
        .blur(radius: side * 0.05)
        .contrast(18)   // blur + contrast = the gooey look
        .animation(.linear(duration: 1), value: spin)
        .animation(.easeInOut(duration: 0.8), value: split)
    }
}

// MARK: - Primary Shortcut action: "Ask Siri AI"
/// Mirrors ChatGPT's "Ask ChatGPT" action with a "Continuous Chat" toggle.
/// Prompts for text input, queries Gemini with full conversation history, saves to ChatStore,
/// keeps showing a follow-up text field in Shortcuts while Continuous Chat is on,
/// and finishes with an interactive conversation snippet card + String output.
struct AskChatIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Ask Siri AI"
    static let description = IntentDescription(
        "Send a prompt to Gemini, receive the response, and keep the conversation going with a follow-up text field inside Shortcuts."
    )

    @Parameter(
        title: "Prompt",
        description: "Your question or message. Leave blank to be prompted when run.",
        inputConnectionBehavior: .connectToPreviousIntentResult
    )
    var prompt: String?

    @Parameter(
        title: "Continuous Chat",
        description: "Show a follow-up text field after each reply instead of going straight to the result card.",
        default: false
    )
    var continuousChat: Bool

    @Parameter(
        title: "Conversation",
        description: "Optional saved conversation to continue. Leave empty to start a new chat."
    )
    var conversation: ConversationEntity?

    @Parameter(
        title: "Speak Response",
        description: "Read Gemini's replies aloud.",
        default: false
    )
    var speakResponse: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Ask \(\.$prompt)") {
            \.$continuousChat
            \.$conversation
            \.$speakResponse
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog & ShowsSnippetIntent {
        let initial: String
        if let provided = prompt?.trimmingCharacters(in: .whitespacesAndNewlines), !provided.isEmpty {
            initial = provided
        } else {
            do {
                let asked = try await $prompt.requestValue("What would you like to ask?")
                initial = asked.trimmingCharacters(in: .whitespacesAndNewlines)
            } catch {
                if ShortcutConversationEngine.isCancellation(error) {
                    return .result(value: "", dialog: "", snippetIntent: EmptySnippetIntent())
                }
                return .result(
                    value: "",
                    dialog: "",
                    snippetIntent: AlertSnippetIntent(
                        title: "Siri AI",
                        message: ShortcutConversationEngine.alertMessage(for: error)
                    )
                )
            }
        }

        guard !initial.isEmpty else {
            return .result(
                value: "",
                dialog: "",
                snippetIntent: AlertSnippetIntent(title: "Siri AI", message: "No prompt entered.")
            )
        }

        var session: ChatSession
        if let target = conversation, let existing = ChatStore.shared.chat(withID: target.id) {
            session = existing
        } else {
            session = ChatSession()
        }

        let outcome: (reply: String, turnsTaken: Int)
        do {
            outcome = try await ShortcutConversationEngine.runConversationLoop(
                initialPrompt: initial,
                session: &session,
                continuousChat: continuousChat,
                speakResponse: speakResponse
            ) { followUpDialog in
                // Clear the previous prompt value before asking for the next turn.
                prompt = ""
                return try await $prompt.requestValue(followUpDialog)
            }
        } catch {
            if ShortcutConversationEngine.isCancellation(error) {
                return .result(value: "", dialog: "", snippetIntent: EmptySnippetIntent())
            }
            return .result(
                value: "",
                dialog: "",
                snippetIntent: AlertSnippetIntent(
                    title: "Siri AI",
                    message: ShortcutConversationEngine.alertMessage(for: error)
                )
            )
        }

        // Separate Gemini API call to extract dates & locations from the final response.
        if let finalIndex = session.turns.lastIndex(where: { $0.role == "model" }) {
            await EntityExtractionStore.shared.extractAndStore(
                for: outcome.reply,
                chatID: session.id,
                turnIndex: finalIndex
            )
        }

        return .result(
            value: outcome.reply,
            dialog: ShortcutConversationEngine.completionDialog(
                latestReply: outcome.reply,
                turnsTaken: outcome.turnsTaken,
                continuousChat: continuousChat
            ),
            snippetIntent: ChatResponseSnippetIntent(conversationID: session.id.uuidString)
        )
    }
}

// MARK: - Multimodal Shortcut action: "Ask Siri about [File]"
/// Accepts any photo or document supported by the app, sends it to Gemini,
/// saves the attachment on top of the user turn inside the conversation timeline,
/// and optionally continues the conversation with follow-up text prompts.
struct AskFileIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Ask Siri about File"
    static let description = IntentDescription(
        "Send a photo or supported document to Gemini and ask questions about it."
    )

    @Parameter(
        title: "File",
        description: "A photo or supported document (PDF, DOCX, XLSX, PPTX, RTF, TXT, Markdown, CSV, JSON, XML, HTML, or code).",
        supportedContentTypes: MediaAttachmentProcessor.supportedContentTypes,
        inputConnectionBehavior: .connectToPreviousIntentResult
    )
    var file: IntentFile

    @Parameter(
        title: "Prompt",
        description: "What would you like to know about this file? Leave blank to be prompted when run."
    )
    var prompt: String?

    @Parameter(
        title: "Continuous Chat",
        description: "Show a follow-up text field after each reply instead of going straight to the result card.",
        default: false
    )
    var continuousChat: Bool

    @Parameter(
        title: "Conversation",
        description: "Optional saved conversation to attach the file to. Leave empty to start a new chat."
    )
    var conversation: ConversationEntity?

    @Parameter(
        title: "Speak Response",
        description: "Read Gemini's replies aloud.",
        default: false
    )
    var speakResponse: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Ask Siri about \(\.$file)") {
            \.$prompt
            \.$continuousChat
            \.$conversation
            \.$speakResponse
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog & ShowsSnippetIntent {
        let filename = file.filename.isEmpty ? (file.fileURL?.lastPathComponent ?? "file") : file.filename
        let contentType = file.type ?? file.fileURL.flatMap { UTType(filenameExtension: $0.pathExtension) }

        let attachment: PendingAttachment
        do {
            if let fileURL = file.fileURL, FileManager.default.fileExists(atPath: fileURL.path) {
                do {
                    attachment = try MediaAttachmentProcessor.processFileURL(fileURL)
                } catch let error as MediaAttachmentError {
                    throw error
                } catch {
                    attachment = try MediaAttachmentProcessor.processData(
                        file.data,
                        filename: filename,
                        contentType: contentType
                    )
                }
            } else {
                attachment = try MediaAttachmentProcessor.processData(
                    file.data,
                    filename: filename,
                    contentType: contentType
                )
            }
        } catch {
            if ShortcutConversationEngine.isCancellation(error) {
                return .result(value: "", dialog: "", snippetIntent: EmptySnippetIntent())
            }
            return .result(
                value: "",
                dialog: "",
                snippetIntent: AlertSnippetIntent(
                    title: "Ask Siri about File",
                    message: ShortcutConversationEngine.alertMessage(for: error)
                )
            )
        }

        let initial: String
        if let provided = prompt?.trimmingCharacters(in: .whitespacesAndNewlines), !provided.isEmpty {
            initial = provided
        } else {
            do {
                let asked = try await $prompt.requestValue("What would you like to know about \(attachment.filename)?")
                let trimmed = asked.trimmingCharacters(in: .whitespacesAndNewlines)
                initial = trimmed.isEmpty ? MediaAttachmentProcessor.defaultPrompt(for: [attachment]) : trimmed
            } catch {
                initial = MediaAttachmentProcessor.defaultPrompt(for: [attachment])
            }
        }

        var session: ChatSession
        if let target = conversation, let existing = ChatStore.shared.chat(withID: target.id) {
            session = existing
        } else {
            session = ChatSession()
        }

        let outcome: (reply: String, turnsTaken: Int)
        do {
            outcome = try await ShortcutConversationEngine.runConversationLoop(
                initialPrompt: initial,
                initialAttachments: [attachment],
                session: &session,
                continuousChat: continuousChat,
                speakResponse: speakResponse
            ) { followUpDialog in
                prompt = nil
                return try await $prompt.requestValue(followUpDialog)
            }
        } catch {
            if ShortcutConversationEngine.isCancellation(error) {
                return .result(value: "", dialog: "", snippetIntent: EmptySnippetIntent())
            }
            return .result(
                value: "",
                dialog: "",
                snippetIntent: AlertSnippetIntent(
                    title: "Ask Siri about File",
                    message: ShortcutConversationEngine.alertMessage(for: error)
                )
            )
        }

        if let finalIndex = session.turns.lastIndex(where: { $0.role == "model" }) {
            await EntityExtractionStore.shared.extractAndStore(
                for: outcome.reply,
                chatID: session.id,
                turnIndex: finalIndex
            )
        }

        return .result(
            value: outcome.reply,
            dialog: ShortcutConversationEngine.completionDialog(
                latestReply: outcome.reply,
                turnsTaken: outcome.turnsTaken,
                continuousChat: continuousChat
            ),
            snippetIntent: ChatResponseSnippetIntent(conversationID: session.id.uuidString)
        )
    }
}

// MARK: - Follow-up Shortcut action: "Continue Conversation"
/// Continues an existing (or the most recent) saved conversation, both as a standalone
/// Shortcuts action and from the "Continue" button on the conversation snippet card.
struct ContinueConversationIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Continue Conversation"
    static let description = IntentDescription(
        "Send a follow-up message to an existing Siri AI conversation (or the most recent one) and optionally keep chatting."
    )

    @Parameter(
        title: "Conversation",
        description: "The conversation to continue. Leave empty to use your most recent chat."
    )
    var conversation: ConversationEntity?

    @Parameter(
        title: "Follow-up",
        description: "Your next message. Leave blank to be prompted with the previous reply.",
        inputConnectionBehavior: .connectToPreviousIntentResult
    )
    var prompt: String?

    @Parameter(
        title: "Continuous Chat",
        description: "Keep prompting for follow-up messages instead of going straight to the result card.",
        default: false
    )
    var continuousChat: Bool

    @Parameter(
        title: "Speak Response",
        description: "Read Gemini's replies aloud.",
        default: false
    )
    var speakResponse: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Continue \(\.$conversation) with \(\.$prompt)") {
            \.$continuousChat
            \.$speakResponse
        }
    }

    init() {}

    init(conversation: ConversationEntity?, continuousChat: Bool = false, speakResponse: Bool = false) {
        self.conversation = conversation
        self.continuousChat = continuousChat
        self.speakResponse = speakResponse
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog & ShowsSnippetIntent {
        var session: ChatSession
        if let target = conversation, let existing = ChatStore.shared.chat(withID: target.id) {
            session = existing
        } else if let latest = ChatStore.shared.chats.first {
            session = latest
        } else {
            session = ChatSession()
        }

        let initial: String
        if let provided = prompt?.trimmingCharacters(in: .whitespacesAndNewlines), !provided.isEmpty {
            initial = provided
        } else {
            let contextDialog: IntentDialog
            if let previousReply = session.turns.last(where: { $0.role == "model" })?.text {
                contextDialog = ShortcutConversationEngine.makePromptDialog(previousReply)
            } else {
                contextDialog = "What would you like to ask?"
            }
            do {
                let asked = try await $prompt.requestValue(contextDialog)
                initial = asked.trimmingCharacters(in: .whitespacesAndNewlines)
            } catch {
                if ShortcutConversationEngine.isCancellation(error) {
                    return .result(value: "", dialog: "", snippetIntent: EmptySnippetIntent())
                }
                return .result(
                    value: "",
                    dialog: "",
                    snippetIntent: AlertSnippetIntent(
                        title: "Continue Chat",
                        message: ShortcutConversationEngine.alertMessage(for: error)
                    )
                )
            }
        }

        guard !initial.isEmpty else {
            return .result(
                value: "",
                dialog: "",
                snippetIntent: AlertSnippetIntent(title: "Continue Chat", message: "No message entered.")
            )
        }

        let outcome: (reply: String, turnsTaken: Int)
        do {
            outcome = try await ShortcutConversationEngine.runConversationLoop(
                initialPrompt: initial,
                session: &session,
                continuousChat: continuousChat,
                speakResponse: speakResponse
            ) { followUpDialog in
                // Clear the previous prompt value before asking for the next turn.
                prompt = nil
                return try await $prompt.requestValue(followUpDialog)
            }
        } catch {
            if ShortcutConversationEngine.isCancellation(error) {
                return .result(value: "", dialog: "", snippetIntent: EmptySnippetIntent())
            }
            return .result(
                value: "",
                dialog: "",
                snippetIntent: AlertSnippetIntent(
                    title: "Continue Chat",
                    message: ShortcutConversationEngine.alertMessage(for: error)
                )
            )
        }

        // Separate Gemini API call to extract dates & locations from the final response.
        if let finalIndex = session.turns.lastIndex(where: { $0.role == "model" }) {
            await EntityExtractionStore.shared.extractAndStore(
                for: outcome.reply,
                chatID: session.id,
                turnIndex: finalIndex
            )
        }

        ChatResponseSnippetIntent.reload()

        return .result(
            value: outcome.reply,
            dialog: ShortcutConversationEngine.completionDialog(
                latestReply: outcome.reply,
                turnsTaken: outcome.turnsTaken,
                continuousChat: continuousChat
            ),
            snippetIntent: ChatResponseSnippetIntent(conversationID: session.id.uuidString)
        )
    }
}

// MARK: - Open saved conversation in the app
struct OpenConversationIntent: OpenIntent {
    static let title: LocalizedStringResource = "Open Conversation"
    static let description = IntentDescription("Opens a saved conversation in Siri AI.")
    static let openAppWhenRun = true

    @Parameter(title: "Conversation")
    var target: ConversationEntity

    init() {}

    init(target: ConversationEntity) {
        self.target = target
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        ChatStore.shared.requestOpenChat(target.id)
        return .result()
    }
}

// MARK: - Snippet helper intent: read latest reply aloud
/// Conforms to `AudioPlaybackIntent` so iOS runs it in the main app process with
/// audio playback authorization and background execution privileges.
struct SpeakLastReplyIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Read Latest Reply"
    static let isDiscoverable = false

    @Parameter(title: "Conversation ID")
    var conversationID: String

    init() {}

    init(conversationID: String) {
        self.conversationID = conversationID
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let uuid = UUID(uuidString: conversationID),
              let session = ChatStore.shared.chat(withID: uuid),
              let lastReply = session.turns.last(where: { $0.role == "model" })?.text else {
            return .result()
        }
        ShortcutConversationEngine.shared.toggleSpeaking(lastReply, chatID: uuid)
        return .result()
    }
}

// MARK: - Snippet helper intents: add extracted dates to Apple Calendar
struct AddExtractedDateToCalendarIntent: AppIntent {
    static let title: LocalizedStringResource = "Add Date to Calendar"
    static let isDiscoverable = false

    @Parameter(title: "Conversation ID")
    var conversationID: String

    @Parameter(title: "Turn Index")
    var turnIndex: Int

    @Parameter(title: "Event ID")
    var eventID: String

    init() {}

    init(conversationID: String, turnIndex: Int, eventID: String) {
        self.conversationID = conversationID
        self.turnIndex = turnIndex
        self.eventID = eventID
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let uuid = UUID(uuidString: conversationID),
              let entities = EntityExtractionStore.shared.entities(forChatID: uuid, turnIndex: turnIndex),
              let event = entities.dates.first(where: { $0.id == eventID }) else {
            return .result()
        }
        try await CalendarService.shared.addEvent(event)
        EntityExtractionStore.shared.markEventAdded(chatID: uuid, turnIndex: turnIndex, eventID: event.id)
        ReplySheet.reloadCard()
        return .result()
    }
}

struct AddAllExtractedDatesToCalendarIntent: AppIntent {
    static let title: LocalizedStringResource = "Add All Dates to Calendar"
    static let isDiscoverable = false

    @Parameter(title: "Conversation ID")
    var conversationID: String

    @Parameter(title: "Turn Index")
    var turnIndex: Int

    init() {}

    init(conversationID: String, turnIndex: Int) {
        self.conversationID = conversationID
        self.turnIndex = turnIndex
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let uuid = UUID(uuidString: conversationID),
              let entities = EntityExtractionStore.shared.entities(forChatID: uuid, turnIndex: turnIndex) else {
            return .result()
        }
        let unadded = entities.dates.filter {
            !EntityExtractionStore.shared.isEventAdded(chatID: uuid, turnIndex: turnIndex, eventID: $0.id)
        }
        guard !unadded.isEmpty else { return .result() }
        _ = try await CalendarService.shared.addEvents(unadded)
        for event in unadded {
            EntityExtractionStore.shared.markEventAdded(chatID: uuid, turnIndex: turnIndex, eventID: event.id)
        }
        ReplySheet.reloadCard()
        return .result()
    }
}

// MARK: - Alert sheet snippet (replaces Shortcuts system notifications/error banners)
struct AlertSnippetIntent: SnippetIntent {
    static let title: LocalizedStringResource = "Alert"
    static let isDiscoverable = false

    @Parameter(title: "Title")
    var title: String

    @Parameter(title: "Message")
    var message: String

    init() {}

    init(title: String, message: String) {
        self.title = title
        self.message = message
    }

    @MainActor
    func perform() async throws -> some IntentResult & ShowsSnippetView {
        return .result(view: AlertSnippetView(title: title, message: message))
    }
}

private struct AlertSnippetView: View {
    let title: String
    let message: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.title3)
                .foregroundStyle(.orange)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(.primary)
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
    }
}

// MARK: - Interactive Shortcuts Snippet UI
struct OpenSnippetWeatherIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Weather Forecast"
    static let isDiscoverable = false
    static let openAppWhenRun = true

    @Parameter(title: "Conversation ID")
    var conversationID: String

    init() {}
    init(conversationID: String) { self.conversationID = conversationID }

    @MainActor
    func perform() async throws -> some IntentResult {
        ChatStore.shared.requestedWeatherChatID = UUID(uuidString: conversationID)
        return .result()
    }
}

struct OpenSnippetWebLinkIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Web Link"
    static let isDiscoverable = false
    static let openAppWhenRun = true

    @Parameter(title: "URL")
    var url: URL

    init() {}
    init(url: URL) { self.url = url }

    @MainActor
    func perform() async throws -> some IntentResult {
        if let url = WebLinkHandoff.webURL(url) {
            ChatStore.shared.requestedWebURL = url
        }
        return .result()
    }
}

struct ToggleSnippetSourcesIntent: AppIntent {
    static let title: LocalizedStringResource = "Show Sources"
    static let isDiscoverable = false

    @Parameter(title: "Conversation ID")
    var conversationID: String

    init() {}
    init(conversationID: String) { self.conversationID = conversationID }

    static func expanded(_ id: String) -> Bool {
        UserDefaults.standard.bool(forKey: "snippetSourcesExpanded.\(id)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        UserDefaults.standard.set(!Self.expanded(conversationID), forKey: "snippetSourcesExpanded.\(conversationID)")
        ReplySheet.reloadCard()
        return .result()
    }
}

private struct SnippetWebPreview: Identifiable, Sendable {
    let url: URL
    let title: String
    var id: URL { url }

    static func fetch(_ url: URL) async -> Self {
        let provider = LPMetadataProvider()
        provider.timeout = 5
        let metadata = try? await provider.startFetchingMetadata(for: url)
        return Self(url: url, title: metadata?.title ?? url.host ?? "Webpage")
    }
}

private struct SnippetWebLinkCard: View {
    let preview: SnippetWebPreview

    var body: some View {
        Button(intent: OpenSnippetWebLinkIntent(url: preview.url)) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "globe").foregroundStyle(.blue)
                    Text(preview.url.host ?? "").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Image(systemName: "arrow.up.right").font(.caption).foregroundStyle(.secondary)
                }
                Text(preview.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(3)
            }
            .frame(maxWidth: .infinity, minHeight: 90, alignment: .leading)
            .padding(12)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
    }
}

struct ChatResponseSnippetIntent: SnippetIntent {
    static let title: LocalizedStringResource = "Conversation Preview"
    static let isDiscoverable = false

    @Parameter(title: "Conversation ID")
    var conversationID: String

    init() {}

    init(conversationID: String) {
        self.conversationID = conversationID
    }

    /// Keeps map images so a button tap redraws the card without waiting on MapKit again.
    @MainActor private static var mapCache: [[ExtractedLocation]: UIImage] = [:]

    @MainActor
    func perform() async throws -> some IntentResult & ShowsSnippetView {
        ReplySheet.isShowing = false
        let session = UUID(uuidString: conversationID).flatMap { ChatStore.shared.chat(withID: $0) }
        return .result(view: await Self.card(for: session, replyOnly: false))
    }

    @MainActor
    fileprivate static func card(for session: ChatSession?, replyOnly: Bool) async -> ChatResponseSnippetView {
        var turnIndex: Int?
        var entities: ExtractedEntities?
        var addedEventIDs: Set<String> = []
        var mapSnapshot: UIImage?
        var lastUserAttachments: [ChatAttachment] = []
        var webPreviews: [SnippetWebPreview] = []

        if let session {
            if let userIdx = session.turns.lastIndex(where: { $0.role == "user" }) {
                lastUserAttachments = ChatAttachmentStore.shared.attachments(forChatID: session.id, turnIndex: userIdx)
            }
            if let idx = session.turns.lastIndex(where: { $0.role == "model" }) {
                turnIndex = idx
                let links = ExtractedWebLink.scan(session.turns[idx].text)
                webPreviews = await withTaskGroup(of: (Int, SnippetWebPreview).self) { group in
                    for (index, link) in links.enumerated() {
                        group.addTask { (index, await SnippetWebPreview.fetch(link.url)) }
                    }
                    var results: [(Int, SnippetWebPreview)] = []
                    for await result in group { results.append(result) }
                    return results.sorted { $0.0 < $1.0 }.map { $0.1 }
                }
                entities = EntityExtractionStore.shared.entities(forChatID: session.id, turnIndex: idx)
                if let entities {
                    for event in entities.dates {
                        if EntityExtractionStore.shared.isEventAdded(chatID: session.id, turnIndex: idx, eventID: event.id) {
                            addedEventIDs.insert(event.id)
                        }
                    }
                    if !entities.locations.isEmpty {
                        if let cached = Self.mapCache[entities.locations] {
                            mapSnapshot = cached
                        } else {
                            mapSnapshot = await MapSnapshotHelper.snapshot(for: entities.locations)
                            Self.mapCache[entities.locations] = mapSnapshot
                        }
                    }
                }
            }
        }

        let isReading = session.map { ShortcutConversationEngine.shared.isSpeaking(chatID: $0.id) } ?? false

        let isLoadingSpeech = session.map { ShortcutConversationEngine.shared.isPreparing(chatID: $0.id) } ?? false

        return ChatResponseSnippetView(
            session: session,
            turnIndex: turnIndex,
            entities: entities,
            addedEventIDs: addedEventIDs,
            mapSnapshot: mapSnapshot,
            webPreviews: webPreviews,
            lastUserAttachments: lastUserAttachments,
            isReading: isReading,
            isLoadingSpeech: isLoadingSpeech,
            replyOnly: replyOnly
        )
    }
}

private struct ChatResponseSnippetView: View {
    let session: ChatSession?
    let turnIndex: Int?
    let entities: ExtractedEntities?
    let addedEventIDs: Set<String>
    let mapSnapshot: UIImage?
    let webPreviews: [SnippetWebPreview]
    let lastUserAttachments: [ChatAttachment]
    let isReading: Bool
    let isLoadingSpeech: Bool
    /// The voice sheet: reply, its cards and Follow Up only.
    let replyOnly: Bool

    private var lastUserText: String? {
        session?.turns.last(where: { $0.role == "user" })?.text
    }

    private var lastModelText: String? {
        session?.turns.last(where: { $0.role == "model" })?.text
    }

    private var exchangeCount: Int {
        guard let turns = session?.turns, !turns.isEmpty else { return 0 }
        return max(turns.count / 2, 1)
    }

    var body: some View {
        if let session, lastUserText != nil || lastModelText != nil {
            let entity = ConversationEntity(session: session)
            VStack(alignment: .leading, spacing: 10) {
                if !replyOnly {
                    HStack(spacing: 6) {
                        Image(systemName: "sparkles")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.blue)
                        Text("Siri AI")
                            .font(.footnote.weight(.semibold))
                        Spacer()
                        Text("\(exchangeCount) \(exchangeCount == 1 ? "turn" : "turns")")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                    }
                }

                if !replyOnly, !lastUserAttachments.isEmpty {
                    MessageAttachmentsPreview(attachments: lastUserAttachments, interactive: false, compact: true)
                }

                if !replyOnly, let userText = lastUserText {
                    HStack {
                        Spacer(minLength: 32)
                        Text(userText)
                            .font(.subheadline)
                            .foregroundStyle(.white)
                            .lineLimit(3)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Color.blue, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                }

                if replyOnly, let modelText = lastModelText {
                    Text(modelText)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if let modelText = lastModelText {
                    HStack {
                        Text(modelText)
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)   // full reply, no "…"
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(
                                Color(.secondarySystemBackground),
                                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                            )
                        Spacer(minLength: 16)
                    }
                }

                let lastAnswer = session.turns.last(where: { $0.role == "model" })
                let sources = lastAnswer?.sources ?? []
                let toolInvocations = lastAnswer?.toolInvocations ?? []
                if !sources.isEmpty || !toolInvocations.isEmpty {
                    let expanded = ToggleSnippetSourcesIntent.expanded(session.id.uuidString)
                    Button(intent: ToggleSnippetSourcesIntent(conversationID: session.id.uuidString)) {
                        Label("Sources", systemImage: "doc.text.magnifyingglass")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    if expanded {
                        ForEach(toolInvocations) { invocation in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(invocation.name).font(.caption.weight(.medium))
                                if let query = invocation.tavilyQuery {
                                    Text("Tavily query: " + query)
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                        }
                        ForEach(sources) { source in
                            Button(intent: OpenSnippetWebLinkIntent(url: source.url)) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(source.title).font(.caption.weight(.medium))
                                    Text("\(source.url.host ?? "") · \(source.provider.rawValue)")
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                if let weather = session.turns.last(where: { $0.role == "model" })?.weather {
                    Button(intent: OpenSnippetWeatherIntent(conversationID: session.id.uuidString)) {
                        WeatherCardContent(report: weather)
                    }
                    .buttonStyle(.plain)
                }

                ForEach(webPreviews) { preview in
                    SnippetWebLinkCard(preview: preview)
                }

                if let entities, !entities.isEmpty, let turnIndex {
                    if !entities.locations.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 5) {
                                Image(systemName: "map.fill")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.blue)
                                Text(entities.locations.count == 1 ? "Location" : "\(entities.locations.count) Locations")
                                    .font(.caption.weight(.semibold))
                            }

                            if let mapSnapshot {
                                Image(uiImage: mapSnapshot)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 110)
                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }

                            Text(entities.locations.map(\.name).joined(separator: " · "))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        .padding(10)
                        .background(
                            Color(.secondarySystemBackground),
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                        )
                    }

                    if !entities.dates.isEmpty {
                        let unaddedCount = entities.dates.filter { !addedEventIDs.contains($0.id) }.count
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 5) {
                                Image(systemName: "calendar")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.red)
                                Text(entities.dates.count == 1 ? "Date Found" : "\(entities.dates.count) Dates Found")
                                    .font(.caption.weight(.semibold))
                                Spacer()
                                if entities.dates.count > 1 && unaddedCount > 0 {
                                    Button(intent: AddAllExtractedDatesToCalendarIntent(
                                        conversationID: session.id.uuidString,
                                        turnIndex: turnIndex
                                    )) {
                                        Text("Add All")
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 4)
                                            .foregroundStyle(.white)
                                            .background(Color.red, in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }

                            ForEach(entities.dates.prefix(4)) { event in
                                let isAdded = addedEventIDs.contains(event.id)
                                HStack(spacing: 8) {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(event.title)
                                            .font(.caption.weight(.medium))
                                            .lineLimit(1)
                                        Text(event.formattedRange)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength: 4)
                                    Button(intent: AddExtractedDateToCalendarIntent(
                                        conversationID: session.id.uuidString,
                                        turnIndex: turnIndex,
                                        eventID: event.id
                                    )) {
                                        if isAdded {
                                            Label("Added", systemImage: "checkmark")
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(.green)
                                                .padding(.horizontal, 8)
                                                .padding(.vertical, 4)
                                                .background(Color.green.opacity(0.14), in: Capsule())
                                        } else {
                                            Text("Add")
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(.red)
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 4)
                                                .background(Color.red.opacity(0.14), in: Capsule())
                                        }
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(isAdded)
                                }
                            }
                        }
                        .padding(10)
                        .background(
                            Color(.secondarySystemBackground),
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                        )
                    }
                }

                if replyOnly {
                    Button(intent: AskAgainIntent()) {
                        Label("Follow Up", systemImage: "mic.fill")
                            .font(.footnote.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                    }
                    .buttonStyle(.plain)
                } else {
                    HStack(spacing: 8) {
                        Button(intent: ContinueConversationIntent(conversation: entity, continuousChat: false)) {
                            Label("Continue", systemImage: "text.bubble.fill")
                                .font(.footnote.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .foregroundStyle(.white)
                                .background(Color.blue, in: Capsule())
                        }
                        .buttonStyle(.plain)

                        Button(intent: SpeakLastReplyIntent(conversationID: session.id.uuidString)) {
                            Label(isReading ? "Stop" : "Read", systemImage: isReading ? "stop.fill" : "speaker.wave.2")
                                .font(.footnote.weight(.semibold))
                                // Hidden, not removed, so the button keeps its width while loading.
                                .opacity(isLoadingSpeech ? 0 : 1)
                                .overlay {
                                    if isLoadingSpeech {
                                        ProgressView()
                                            .controlSize(.small)
                                    }
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .foregroundStyle(isReading && !isLoadingSpeech ? .white : .primary)
                                .background(isReading && !isLoadingSpeech ? Color.blue : Color(.tertiarySystemFill), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(isLoadingSpeech ? "Loading audio" : (isReading ? "Stop" : "Read"))

                        Button(intent: OpenConversationIntent(target: entity)) {
                            Label("Open", systemImage: "arrow.up.forward.app")
                                .font(.footnote.weight(.semibold))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .foregroundStyle(.primary)
                                .background(Color(.tertiarySystemFill), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.top, 2)
                }
            }
            .padding(14)
        } else {
            HStack(spacing: 8) {
                Image(systemName: "bubble.left.and.text.bubble.right")
                    .foregroundStyle(.secondary)
                Text("No conversation yet.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(14)
        }
    }
}

// MARK: - "Siri Conversation" reply sheet
struct ReplySnippetIntent: SnippetIntent {
    static let title: LocalizedStringResource = "Siri Reply"
    static let isDiscoverable = false

    @Parameter(title: "Conversation ID")
    var conversationID: String

    init() {}

    init(conversationID: String) {
        self.conversationID = conversationID
    }

    @MainActor
    func perform() async throws -> some IntentResult & ShowsSnippetView {
        ReplySheet.isShowing = true
        let id = UUID(uuidString: conversationID) ?? ReplySheet.chatID
        if ReplySheet.isCollapsing && id == ReplySheet.chatID {
            return .result(view: EmptyView())
        }
        let session = ChatStore.shared.chat(withID: id)
        let card = await ChatResponseSnippetIntent.card(for: session, replyOnly: true)
        return .result(view: card)
    }
}
