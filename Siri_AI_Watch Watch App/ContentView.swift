import SwiftUI
import WatchKit

struct ContentView: View {
    private let gemini = GeminiService()
    private let speech = SpeechService()
    @ObservedObject private var phone = PhoneSyncService.shared
    @ObservedObject private var chatStore = WatchChatStore.shared

    /// Maximum number of messages kept (user + model). 20 = the last 10 exchanges.
    private let maxHistoryTurns = 20

    @State private var appState: AssistantState = .idle
    @State private var selectedPage = 0
    @State private var path = NavigationPath()
    @State private var input = ""
    @State private var requestTask: Task<Void, Never>?
    @State private var chat = ChatSession()
    @State private var confirmingClear = false
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("speakReplies") private var speakReplies = true
    @FocusState private var fieldFocused: Bool

    var body: some View {
        NavigationStack(path: $path) {
            GeometryReader { geometry in
                let size = min(geometry.size.width, geometry.size.height)

                ZStack {
                    Color.black.ignoresSafeArea()

                    switch appState {
                    case .idle:
                        idlePager(size: size)
                            .transition(.opacity)
                    case .thinking:
                        orbStage(size: size, isIdle: false)
                            .transition(.opacity)
                    case .response(let text):
                        ResponseView(responseText: text,
                                     chatID: chat.id,
                                     turnIndex: chat.turns.lastIndex { $0.text == text } ?? 0,
                                     weather: chat.turns.last { $0.text == text }?.weather,
                                     sources: chat.turns.last { $0.text == text }?.sources ?? [],
                                     toolInvocations: chat.turns.last { $0.text == text }?.toolInvocations ?? [],
                                     onDismiss: openCurrentChat,
                                     onBack: resetToIdle)
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                    case .error(let error):
                        errorStage(error: error)
                            .transition(.opacity)
                    }
                }
                .animation(.easeInOut(duration: 0.32), value: appState)
                .navigationDestination(for: UUID.self) { id in
                    WatchChatDetailView(chatID: id)
                }
            }
        }
        .alert("Clear all chats?", isPresented: $confirmingClear) {
            Button("Clear All", role: .destructive) {
                chatStore.clearAll()
                if !chat.turns.isEmpty {
                    chat = ChatSession()
                }
                WKInterfaceDevice.current().play(.click)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes every chat on your Apple Watch and iPhone and can't be undone.")
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                phone.requestSync()
            } else if phase == .background {
                if !chat.turns.isEmpty {
                    chatStore.saveAndSync(chat)
                }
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

    // MARK: - Stages

    private func idlePager(size: CGFloat) -> some View {
        TabView(selection: $selectedPage) {
            orbStage(size: size, isIdle: true)
                .tag(0)
                .containerBackground(.black, for: .tabView)

            chatsPage
                .tag(1)
                .containerBackground(.black, for: .tabView)
        }
        .tabViewStyle(.verticalPage)
        .ignoresSafeArea(edges: .top)
    }

    private var chatsPage: some View {
        ScrollView(.vertical, showsIndicators: true) {
            chatsSection
                .padding(.horizontal, 8)
                .padding(.top, 8)
                .padding(.bottom, 20)
        }
    }

    private var chatsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center) {
                Text("Chats")
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)

                Spacer()

                if !chatStore.chats.isEmpty {
                    Button(role: .destructive) {
                        confirmingClear = true
                    } label: {
                        Text("Clear All")
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                            .foregroundStyle(.red)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 2)

            if chatStore.chats.isEmpty {
                VStack(spacing: 4) {
                    Text("No chats yet")
                        .font(.system(size: 13, weight: .medium, design: .rounded))
                        .foregroundStyle(Color.white.opacity(0.65))
                    Text("Conversations from your iPhone and Watch will appear here.")
                        .font(.system(size: 11, design: .rounded))
                        .foregroundStyle(Color.white.opacity(0.4))
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .padding(.horizontal, 8)
                .background(
                    Color.white.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
            } else {
                VStack(spacing: 6) {
                    ForEach(chatStore.chats) { item in
                        NavigationLink(value: item.id) {
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title)
                                        .font(.system(size: 13, weight: .medium, design: .rounded))
                                        .foregroundStyle(.white)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)

                                    Text(item.startedAt.formatted(date: .abbreviated, time: .shortened))
                                        .font(.system(size: 10, design: .rounded))
                                        .foregroundStyle(Color.white.opacity(0.5))
                                }

                                Spacer(minLength: 4)

                                Image(systemName: "chevron.right")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(Color.white.opacity(0.35))
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 9)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                Color.white.opacity(0.11),
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func orbStage(size: CGFloat, isIdle: Bool) -> some View {
        let diameter = size * 0.56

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
        // Always start a brand-new conversation from the main view.
        chat = ChatSession()
        appState = .thinking

        requestTask?.cancel()
        requestTask = Task {
            do {
                let reply = try await gemini.generateResponse(history: [], prompt: question)
                guard !Task.isCancelled else { return }
                guard !Task.isCancelled else { return }

                // Generate the voice while the thinking animation is still showing,
                // so text and audio are both ready when the answer appears.
                let voice: SpeechService.PreparedSpeech? = speakReplies ? await speech.prepare(reply) : nil
                guard !Task.isCancelled else { return }

                // Commit the pair only after success so user/model turns always alternate.
                chat.turns.append(ChatTurn(role: "user", text: question))
                chat.turns.append(ChatTurn(role: "model", text: reply, sources: gemini.sources, toolInvocations: gemini.toolInvocations))

                // Persist locally in the Watch chat list and sync to the iPhone.
                chatStore.saveAndSync(chat)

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

    /// Opens the conversation view for the chat just started from the main view.
    private func openCurrentChat() {
        let chatID = chat.id
        speech.stop()
        requestTask?.cancel()
        input = ""
        fieldFocused = false
        appState = .idle
        chat = ChatSession()
        path.append(chatID)
    }

    /// Returns to the orb screen.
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
}
