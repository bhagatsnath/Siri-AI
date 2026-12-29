import SwiftUI
import WatchKit

struct ContentView: View {
    private let gemini = GeminiService()
    private let speech = SpeechService()
    @ObservedObject private var phone = PhoneSyncService.shared

    /// Maximum number of messages kept (user + model). 20 = the last 10 exchanges.
    private let maxHistoryTurns = 20

    @State private var appState: AssistantState = .idle
    @State private var input = ""
    @State private var requestTask: Task<Void, Never>?
    /// The current chat lives in memory only. It is handed to the iPhone while the
    /// phone is reachable; otherwise it is discarded on New Chat or when the app is terminated.
    @State private var chat = ChatSession()
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("speakReplies") private var speakReplies = true
    @FocusState private var fieldFocused: Bool

    var body: some View {
        GeometryReader { geometry in
            let size = min(geometry.size.width, geometry.size.height)

            ZStack {
                Color.black.ignoresSafeArea()

                switch appState {
                case .idle, .thinking:
                    // One shared branch, so the circle that was tapped is the same view
                    // that breaks apart into the metaballs.
                    orbStage(size: size)
                        .transition(.opacity)
                case .response(let text):
                    ResponseView(responseText: text,
                                 chatID: chat.id,
                                 turnIndex: chat.turns.lastIndex { $0.text == text } ?? 0,
                                 weather: chat.turns.last { $0.text == text }?.weather,
                                 sources: chat.turns.last { $0.text == text }?.sources ?? [],
                                 toolInvocations: chat.turns.last { $0.text == text }?.toolInvocations ?? [],
                                 onDismiss: resetToIdle)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                case .error(let error):
                    errorStage(error: error)
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.32), value: appState)
            .onChange(of: scenePhase) { _, phase in
                if phase == .background {
                    phone.send(chat)   // last chance to hand the chat over before suspension
                    speech.stop()      // don't keep talking after the app has been left
                }
            }
            .onChange(of: phone.incomingChat) { _, incoming in
                // The iPhone continued this same chat: adopt its longer version.
                guard let incoming,
                      incoming.id == chat.id,
                      incoming.turns.count > chat.turns.count else { return }
                chat = incoming
            }
        }
    }

    // MARK: - Stages
    @ViewBuilder
    private func orbStage(size: CGFloat) -> some View {
        let diameter = size * 0.56
        let isIdle = (appState == .idle)

        ZStack {
            // Centred on the display itself (ignores the safe area), so the metaballs
            // revolve around the true centre of the screen.
            ZStack {
                // Text field sits UNDER the orb: tapping it opens the system input
                // sheet (dictation / scribble / keyboard). It is removed while thinking,
                // because watchOS draws a dark grey box behind a text field that would
                // otherwise show through the empty centre of the metaballs.
                if isIdle {
                    TextField("", text: $input)
                        .textFieldStyle(.plain)
                        .foregroundStyle(.clear)
                        .tint(.clear)
                        .submitLabel(.send)
                        .focused($fieldFocused)
                        .frame(width: diameter * 0.9, height: diameter * 0.9)
                        .clipShape(Circle())
                        .contentShape(Circle())
                        .onSubmit(submit)
                }

                // The orb on top; taps pass through to the field underneath.
                OrbView(isThinking: !isIdle, size: size)
                    .allowsHitTesting(false)

                // Double tap (Series 9+ / Ultra 2, watchOS 11+) opens the input sheet.
                Button { presentDictation() } label: { Color.clear }
                    .buttonStyle(.plain)
                    .frame(width: diameter * 0.9, height: diameter * 0.9)
                    .allowsHitTesting(false)
                    .handGestureShortcut(.primaryAction)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea()

            // Small controls along the bottom, only while idle.
            VStack {
                Spacer()
                controlsRow
            }
            .opacity(isIdle ? 1 : 0)
            .allowsHitTesting(isIdle)
        }
    }

    private var controlsRow: some View {
        HStack(spacing: 8) {
            // Turns spoken replies on or off (saved between launches).
            Button(action: toggleSpeech) {
                Image(systemName: speakReplies ? "speaker.wave.2.fill" : "speaker.slash.fill")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.white.opacity(speakReplies ? 0.5 : 0.3))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
            }
            .buttonStyle(.plain)

            // Only shown once there is a conversation to clear.
            if !chat.turns.isEmpty {
                Button(action: startNewChat) {
                    Text("New Chat")
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .foregroundStyle(Color.white.opacity(0.5))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.bottom, 4)
    }

    @ViewBuilder
    private func errorStage(error: AssistantError) -> some View {
        ScrollView {
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.circle")
                    .font(.system(size: 26, weight: .light))
                    .foregroundStyle(Color.orange.opacity(0.9))

                Text(error.localizedDescription)
                    .font(.system(size: 13, weight: .regular, design: .rounded))
                    .foregroundStyle(Color.white.opacity(0.85))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)

                Button(action: resetToIdle) {
                    Text("Try Again")
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(Color.white.opacity(0.16)))
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 8)
        }
    }

    // MARK: - Actions
    /// Called when the user confirms the dictated text in the system sheet.
    private func submit() {
        let question = input.trimmingCharacters(in: .whitespacesAndNewlines)
        input = ""
        fieldFocused = false
        guard !question.isEmpty else { return }

        speech.stop()
        WKInterfaceDevice.current().play(.start)
        appState = .thinking

        // Snapshot the recent turns now so the request uses a consistent conversation.
        let priorHistory = Array(chat.turns.suffix(maxHistoryTurns))

        requestTask?.cancel()
        requestTask = Task {
            do {
                let reply = try await gemini.generateResponse(history: priorHistory, prompt: question)
                guard !Task.isCancelled else { return }
                guard !Task.isCancelled else { return }

                // Generate the voice while the thinking animation is still showing,
                // so text and audio are both ready when the answer appears.
                let voice: SpeechService.PreparedSpeech? = speakReplies ? await speech.prepare(reply) : nil
                guard !Task.isCancelled else { return }

                // Commit the pair only after success so user/model turns always alternate.
                chat.turns.append(ChatTurn(role: "user", text: question))
                chat.turns.append(ChatTurn(role: "model", text: reply, sources: gemini.sources, toolInvocations: gemini.toolInvocations))

                // Send a snapshot to the iPhone (silently skipped if it isn't reachable).
                phone.send(chat)

                WKInterfaceDevice.current().play(.success)
                appState = .response(reply)
                if let voice { speech.play(voice) }
            } catch is CancellationError {
                // User dismissed; state already reset.
            } catch let error as AssistantError {
                guard !Task.isCancelled else { return }
                fail(with: error)
            } catch {
                guard !Task.isCancelled else { return }
                fail(with: .networkFailure(error.localizedDescription))
            }
        }
    }

    /// Opens the system dictation / Scribble sheet directly. Setting `fieldFocused`
    /// in code doesn't reliably present the sheet on watchOS; only a real tap does.
    private func presentDictation() {
        guard case .idle = appState else { return }

        guard let controller = WKApplication.shared().visibleInterfaceController else {
            fieldFocused = true   // fallback; may not open the sheet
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

    private func fail(with error: AssistantError) {
        WKInterfaceDevice.current().play(.failure)
        appState = .error(error)
    }

    /// Returns to the orb screen. The conversation history is intentionally kept.
    private func resetToIdle() {
        speech.stop()
        requestTask?.cancel()
        input = ""
        fieldFocused = false
        appState = .idle
    }

    private func toggleSpeech() {
        speakReplies.toggle()
        if !speakReplies { speech.stop() }
        WKInterfaceDevice.current().play(.click)
    }

    /// Ends the current chat and starts a new one. The old chat is offered to the
    /// iPhone one last time and is discarded if the phone isn't reachable.
    private func startNewChat() {
        phone.send(chat)
        EntityExtractionStore.shared.removeExtractions(forChatID: chat.id)
        chat = ChatSession()
        WKInterfaceDevice.current().play(.click)
    }
}
