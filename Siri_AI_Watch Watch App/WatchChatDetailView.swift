import SwiftUI
import WatchKit

// WATCH app target only.

/// Full conversation scroll view mirroring the iPhone app:
/// - User messages in blue bubbles aligned trailing
/// - Model responses aligned leading with all UI cards (weather, map locations, web links),
///   Sources, and Quick Actions directly underneath each reply
/// - A miniature version of the main screen microphone orb pinned at the bottom
///   to trigger the keyboard / dictation and continue the conversation.
struct WatchChatDetailView: View {
    let chatID: UUID

    private let gemini = GeminiService()
    private let speech = SpeechService()
    private let maxHistoryTurns = 20

    @ObservedObject private var store = WatchChatStore.shared
    @AppStorage("speakReplies") private var speakReplies = true

    @State private var input = ""
    @State private var pendingPrompt: String?
    @State private var isSending = false
    @State private var errorMessage: String?
    @State private var requestTask: Task<Void, Never>?
    @State private var handoffURL: URL?
    @State private var showHandoffHelp = false
    @State private var scrollToBottomTrigger = 0
    @FocusState private var fieldFocused: Bool

    private var turns: [ChatTurn] {
        store.chat(withID: chatID)?.turns ?? []
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(Array(turns.enumerated()), id: \.offset) { index, turn in
                            VStack(alignment: .leading, spacing: 6) {
                                bubble(turn.text, isUser: turn.role == "user")

                                if turn.role != "user" {
                                    WatchResponseExtrasView(
                                        responseText: turn.text,
                                        chatID: chatID,
                                        turnIndex: index,
                                        weather: turn.weather,
                                        sources: turn.sources ?? [],
                                        toolInvocations: turn.toolInvocations ?? []
                                    ) { url in
                                        handoffURL = url
                                        showHandoffHelp = true
                                    }
                                }
                            }
                        }

                        if let pendingPrompt {
                            bubble(pendingPrompt, isUser: true)
                        }

                        if let errorMessage {
                            Text(errorMessage)
                                .font(.caption2)
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    Color.orange.opacity(0.15),
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                )
                        }

                        Color.clear
                            .frame(height: 56)
                            .id("bottom")
                    }
                    .padding(.horizontal, 8)
                    .padding(.top, 4)
                    .padding(.bottom, 4)
                }
                .onChange(of: scrollToBottomTrigger) { _, _ in
                    scrollToBottom(proxy)
                }
                .onChange(of: turns.count) { oldCount, newCount in
                    if newCount > oldCount {
                        scrollToBottom(proxy)
                    }
                }
                .onChange(of: errorMessage) { _, newValue in
                    if newValue != nil {
                        scrollToBottom(proxy)
                    }
                }
            }

            VStack(spacing: 0) {
                Spacer()
                miniMicrophoneButton
            }
            .ignoresSafeArea(edges: .bottom)
        }
        .navigationTitle("Chat")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: fieldFocused) { _, focused in
            if focused {
                scrollToBottomTrigger += 1
            }
        }
        .onDisappear {
            requestTask?.cancel()
            speech.stop()
        }
        .userActivity(WebLinkHandoff.activityType, isActive: handoffURL != nil) { activity in
            guard let handoffURL else { return }
            activity.title = "Open web link"
            activity.userInfo = ["url": handoffURL.absoluteString]
            activity.webpageURL = handoffURL
            activity.isEligibleForHandoff = true
        }
        .alert("Continue on iPhone", isPresented: $showHandoffHelp) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Tap the Siri AI Handoff icon on your iPhone to open this webpage.")
        }
    }

    // MARK: - Message Bubble (matching iPhone style)

    private func bubble(_ text: String, isUser: Bool) -> some View {
        HStack(alignment: .bottom, spacing: 0) {
            if isUser { Spacer(minLength: 18) }
            Text(verbatim: text)
                .font(.system(size: 14, weight: .regular, design: .rounded))
                .foregroundStyle(.white)
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .background(
                    isUser ? Color.blue : Color.white.opacity(0.15),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                )
            if !isUser { Spacer(minLength: 10) }
        }
    }

    // MARK: - Miniature Microphone Orb at Bottom

    private var miniMicrophoneButton: some View {
        let orbContainerSize: CGFloat = 78
        let circleDiameter = orbContainerSize * 0.56

        return ZStack {
            // Full-opacity TextField clipped strictly inside the solid white orb circle:
            // stays 100% tappable on watchOS while hiding the system squircle background.
            if !isSending {
                TextField("", text: $input)
                    .textFieldStyle(.plain)
                    .foregroundStyle(.clear)
                    .tint(.clear)
                    .submitLabel(.send)
                    .focused($fieldFocused)
                    .frame(width: circleDiameter * 0.9, height: circleDiameter * 0.9)
                    .clipShape(Circle())
                    .contentShape(Circle())
                    .onSubmit(submit)
            }

            OrbView(
                isThinking: isSending,
                size: orbContainerSize,
                tint: .white,
                showsMic: true,
                splitDuration: 1.0,
                blurFactor: 0.06,
                blobThicknessFactor: 0.18
            )
            .allowsHitTesting(false)

            // Double tap (Series 9+ / Ultra 2, watchOS 11+) opens the input sheet.
            Button { presentDictation() } label: { Color.clear }
                .buttonStyle(.plain)
                .frame(width: circleDiameter * 0.9, height: circleDiameter * 0.9)
                .allowsHitTesting(false)
                .handGestureShortcut(.primaryAction)
        }
        .frame(width: orbContainerSize, height: circleDiameter + 4)
        .padding(.bottom, 14)
        .accessibilityLabel("Continue conversation")
    }

    // MARK: - Helpers

    private func scrollToBottom(_ proxy: ScrollViewProxy, animated: Bool = true) {
        if animated {
            withAnimation(.easeOut(duration: 0.25)) {
                proxy.scrollTo("bottom", anchor: .bottom)
            }
        } else {
            proxy.scrollTo("bottom", anchor: .bottom)
        }
    }

    private func presentDictation() {
        guard !isSending else { return }
        scrollToBottomTrigger += 1

        guard let controller = WKApplication.shared().visibleInterfaceController else {
            fieldFocused = true
            return
        }

        controller.presentTextInputController(withSuggestions: nil, allowedInputMode: .plain) { results in
            guard let text = (results?.first as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return }
            DispatchQueue.main.async {
                input = text
                submit()
            }
        }
    }

    private func submit() {
        let question = input.trimmingCharacters(in: .whitespacesAndNewlines)
        input = ""
        fieldFocused = false
        guard !question.isEmpty, !isSending else { return }

        errorMessage = nil
        speech.stop()
        WKInterfaceDevice.current().play(.start)
        pendingPrompt = question
        isSending = true
        scrollToBottomTrigger += 1

        let priorHistory = Array(turns.suffix(maxHistoryTurns))

        requestTask?.cancel()
        requestTask = Task {
            do {
                let reply = try await gemini.generateResponse(history: priorHistory, prompt: question)
                guard !Task.isCancelled else { return }

                let voice: SpeechService.PreparedSpeech? = speakReplies ? await speech.prepare(reply) : nil
                guard !Task.isCancelled else { return }

                let newTurns = [
                    ChatTurn(role: "user", text: question),
                    ChatTurn(role: "model", text: reply, sources: gemini.sources, toolInvocations: gemini.toolInvocations)
                ]

                if store.chat(withID: chatID) != nil {
                    store.append(newTurns, toChat: chatID)
                } else {
                    store.saveAndSync(ChatSession(id: chatID, startedAt: Date(), turns: newTurns))
                }

                WKInterfaceDevice.current().play(.success)
                if let voice { speech.play(voice) }
            } catch is CancellationError {
                // Dismissed while thinking.
            } catch {
                guard !Task.isCancelled else { return }
                WKInterfaceDevice.current().play(.failure)
                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }

            pendingPrompt = nil
            isSending = false
        }
    }
}
