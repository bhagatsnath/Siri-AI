import SwiftUI
import Combine
import ActivityKit
import PhotosUI
import UniformTypeIdentifiers

// iPHONE app target only. Replace the contents of the iPhone's ContentView.swift with this.
// Also add AppConfiguration.swift, GeminiService.swift and Models.swift to the iPhone target
// (File inspector > Target Membership) so the iPhone can call Gemini itself.

private enum AppTab: Hashable {
    case history
    case newChat
    case settings
}

private struct WeatherPresentation: Identifiable {
    let id = UUID()
    let report: WeatherReport
}

struct ContentView: View {
    @StateObject private var store = ChatStore.shared
    @State private var selectedTab: AppTab = .history
    @State private var path = NavigationPath()
    @State private var newChatID = UUID()
    @State private var confirmingClear = false
    @State private var handedOffLink: ExtractedWebLink?
    @State private var presentedWeather: WeatherPresentation?

    var body: some View {
        TabView(selection: $selectedTab) {
            Tab("Chats", systemImage: "bubble.left.and.bubble.right", value: AppTab.history) {
                NavigationStack(path: $path) {
                    Group {
                        if store.chats.isEmpty {
                            ContentUnavailableView(
                                "No chats yet",
                                systemImage: "siri.gen2",
                                description: Text("Conversations from your devices will appear here.")
                            )
                        } else {
                            List {
                                ForEach(store.chats) { chat in
                                    NavigationLink(value: chat.id) {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(chat.title)
                                                .font(.headline)
                                                .lineLimit(2)
                                            Text(chat.startedAt.formatted(date: .abbreviated, time: .shortened))
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        .padding(.vertical, 2)
                                    }
                                }
                                .onDelete(perform: store.delete)
                            }
                            .modifier(SoftTopEdge())
                        }
                    }
                    .navigationTitle("Siri Chats")
                    .toolbar {
                        if !store.chats.isEmpty {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("Clear All", role: .destructive) { confirmingClear = true }
                            }
                        }
                    }
                    .alert("Clear all chats?", isPresented: $confirmingClear) {
                        Button("Clear All", role: .destructive) {
                            store.delete(at: IndexSet(store.chats.indices))
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("This deletes every chat saved on this iPhone and can't be undone.")
                    }
                    .navigationDestination(for: UUID.self) { id in
                        ChatDetailView(chatID: id)
                    }
                }
            }

            Tab("New Chat", systemImage: "square.and.pencil", value: AppTab.newChat) {
                NavigationStack {
                    ChatDetailView(
                        chatID: newChatID,
                        isNewChatTab: true,
                        onStartNewChat: { newChatID = UUID() }
                    )
                    .id(newChatID)
                }
            }

            Tab("Settings", systemImage: "gearshape", value: AppTab.settings) {
                SettingsView()
            }
        }
        // Tapping the Dynamic Island opens siriai://chat/<id>: jump straight to that answer.
        .onOpenURL { url in openChat(from: url) }
        .onContinueUserActivity(WebLinkHandoff.activityType) { activity in
            let rawURL = (activity.userInfo?["url"] as? String).flatMap(URL.init(string:))
            if let url = WebLinkHandoff.webURL(rawURL ?? activity.webpageURL) {
                handedOffLink = ExtractedWebLink(url: url)
            }
        }
        .onChange(of: store.requestedWebURL) { _, url in
            guard let url = WebLinkHandoff.webURL(url) else { return }
            handedOffLink = ExtractedWebLink(url: url)
            store.requestedWebURL = nil
        }
        .onAppear {
            if let url = WebLinkHandoff.webURL(store.requestedWebURL) {
                handedOffLink = ExtractedWebLink(url: url)
                store.requestedWebURL = nil
            }
            openRequestedWeather()
        }
        .onChange(of: store.requestedWeatherChatID) { _, _ in openRequestedWeather() }
        .sheet(item: $handedOffLink) { link in
            SafariWebPage(url: link.url).ignoresSafeArea()
        }
        .sheet(item: $presentedWeather) { weather in
            WeatherDetail(report: weather.report)
        }
        // Opening a conversation from Shortcuts / a snippet button.
        .onChange(of: store.requestedChatID) { _, id in
            guard let id else { return }
            navigate(to: id)
            store.clearRequestedChat()
        }
        .onAppear {
            if let id = store.requestedChatID {
                navigate(to: id)
                store.clearRequestedChat()
            }
        }
        // Asks for microphone + speech access the first time (needed by the "Ask Siri" action).
        .task { await VoicePermissions.request() }
    }

    private func openRequestedWeather() {
        guard let id = store.requestedWeatherChatID else { return }
        store.requestedWeatherChatID = nil
        if let report = store.chat(withID: id)?.turns.last(where: { $0.role == "model" })?.weather {
            presentedWeather = WeatherPresentation(report: report)
        }
    }

    private func openChat(from url: URL) {
        guard url.scheme == "siriai", url.host == "chat",
              let id = UUID(uuidString: url.lastPathComponent) else { return }
        navigate(to: id)
    }

    private func navigate(to id: UUID) {
        selectedTab = .history
        path = NavigationPath([id])
        AskSiriCoordinator.shared.stop()   // opening the app ends the voice conversation

        // The answer is on screen now, so the island can go away.
        Task {
            for activity in Activity<AskSiriAttributes>.activities {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
    }
}

// MARK: - Chat screen with the glass chat bar
struct ChatDetailView: View {
    let chatID: UUID
    var isNewChatTab: Bool = false
    var onStartNewChat: (() -> Void)? = nil

    @StateObject private var store = ChatStore.shared
    @StateObject private var entityStore = EntityExtractionStore.shared
    @StateObject private var attachmentStore = ChatAttachmentStore.shared
    @State private var draft = ""
    @State private var pendingText: String?
    @State private var pendingAttachments: [PendingAttachment] = []
    @State private var inFlightAttachments: [PendingAttachment] = []
    @State private var isSending = false
    @State private var isLoadingAttachments = false
    @State private var errorText: String?
    @State private var showPhotosPicker = false
    @State private var showFileImporter = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @FocusState private var fieldFocused: Bool
    @StateObject private var speaker = ReplySpeaker()
    @Environment(\.colorScheme) private var colorScheme

    private let gemini = GeminiService()
    private let maxHistoryTurns = 20

    private var turns: [ChatTurn] { store.chat(withID: chatID)?.turns ?? [] }
    private var canSend: Bool {
        let hasText = !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return (hasText || !pendingAttachments.isEmpty) && !isSending && !isLoadingAttachments
    }

    var body: some View {
        Group {
            if isNewChatTab && turns.isEmpty && pendingText == nil {
                ContentUnavailableView(
                    "New Chat",
                    systemImage: "sparkles",
                    description: Text("Send a message below to start a new conversation.")
                )
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 10) {
                            ForEach(Array(turns.enumerated()), id: \.offset) { index, turn in
                                VStack(alignment: .leading, spacing: 6) {
                                    if turn.role == "user" {
                                        let media = attachmentStore.attachments(forChatID: chatID, turnIndex: index)
                                        if !media.isEmpty {
                                            MessageAttachmentsPreview(attachments: media)
                                        }
                                    }
                                    bubble(turn.text,
                                           isUser: turn.role == "user",
                                           speakerIndex: turn.role == "user" ? nil : index)

                                    if turn.role != "user" {
                                        SourcesSection(sources: turn.sources ?? [],
                                                       toolInvocations: turn.toolInvocations ?? []) {
                                            QuickActionsMenu(responseText: turn.text)
                                        }
                                        if let weather = turn.weather { WeatherCard(report: weather) }
                                        ResponseAttachmentsView(chatID: chatID, turnIndex: index, responseText: turn.text)
                                    }
                                }
                            }

                            if let pendingText {
                                VStack(alignment: .leading, spacing: 6) {
                                    if !inFlightAttachments.isEmpty {
                                        PendingTimelineAttachmentsPreview(attachments: inFlightAttachments)
                                    }
                                    bubble(pendingText, isUser: true)
                                }
                                HStack {
                                    // The watch's metaball animation, scaled down, as the "waiting" indicator.
                                    OrbView(isThinking: true,
                                            size: 40,
                                            tint: colorScheme == .dark ? .white : .black,
                                            showsMic: false,
                                            splitDuration: 1.2,
                                            blurFactor: 0.07,
                                            blobThicknessFactor: 0.22)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(Color(.secondarySystemBackground),
                                                    in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                                    Spacer(minLength: 48)
                                }
                            }

                            Color.clear.frame(height: 1).id("bottom")
                        }
                        .padding()
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .modifier(SoftTopEdge())
                    .onChange(of: turns.count) { _, _ in scrollToBottom(proxy) }
                    .onChange(of: isSending) { _, _ in scrollToBottom(proxy) }
                    .onChange(of: entityStore.entries[EntityExtractionStore.storageKey(chatID: chatID, turnIndex: max(turns.count - 1, 0))]) { _, newValue in
                        if let newValue, !newValue.isEmpty {
                            scrollToBottom(proxy)
                        }
                    }
                    .onAppear { scrollToBottom(proxy, animated: false) }
                }
            }
        }
        .safeAreaInset(edge: .bottom) { chatBar }
        // Apple's Private Access Protocol picker: out-of-process, requires no Photo Library permission prompt.
        .photosPicker(
            isPresented: $showPhotosPicker,
            selection: $selectedPhotoItems,
            maxSelectionCount: max(1, MediaAttachmentProcessor.maxAttachmentsPerMessage - pendingAttachments.count),
            matching: .images
        )
        // Broad file importer; unsupported types (videos, audio, etc.) are caught and show an inline error.
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            handleFileImport(result)
        }
        .onChange(of: selectedPhotoItems) { _, items in
            guard !items.isEmpty else { return }
            handlePhotoSelection(items)
        }
        .navigationTitle(isNewChatTab ? "New Chat" : "Chat")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if isNewChatTab, !turns.isEmpty, !isSending, let onStartNewChat {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: {
                        speaker.stop()
                        onStartNewChat()
                    }) {
                        Image(systemName: "square.and.pencil")
                    }
                    .accessibilityLabel("Start another new chat")
                }
            }
        }
        .onDisappear { speaker.stop() }
    }

    // MARK: Chat bar
    private var chatBar: some View {
        VStack(spacing: 6) {
            if let message = errorText {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                    Text(message)
                        .font(.caption)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                    Button {
                        errorText = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2.weight(.semibold))
                    }
                    .accessibilityLabel("Dismiss error")
                }
                .foregroundStyle(.red)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(.horizontal, 16)
            }

            if !pendingAttachments.isEmpty {
                PendingAttachmentsBar(attachments: pendingAttachments) { id in
                    pendingAttachments.removeAll { $0.id == id }
                }
            }

            if isLoadingAttachments {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Preparing attachment…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 20)
            }

            HStack(alignment: .bottom, spacing: 10) {
                Menu {
                    Button {
                        if pendingAttachments.count >= MediaAttachmentProcessor.maxAttachmentsPerMessage {
                            errorText = MediaAttachmentError.tooManyAttachments(max: MediaAttachmentProcessor.maxAttachmentsPerMessage).localizedDescription
                        } else {
                            showPhotosPicker = true
                        }
                    } label: {
                        Label("Photos", systemImage: "photo.on.rectangle")
                    }

                    Button {
                        if pendingAttachments.count >= MediaAttachmentProcessor.maxAttachmentsPerMessage {
                            errorText = MediaAttachmentError.tooManyAttachments(max: MediaAttachmentProcessor.maxAttachmentsPerMessage).localizedDescription
                        } else {
                            showFileImporter = true
                        }
                    } label: {
                        Label("Files", systemImage: "doc")
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 46, height: 46)
                }
                .disabled(isSending || isLoadingAttachments)
                .modifier(GlassBackground(shape: Circle()))
                .accessibilityLabel("Add photo or file")

                HStack(alignment: .center, spacing: 6) {
                    TextField("Message", text: $draft, axis: .vertical)
                        .lineLimit(1...5)
                        .focused($fieldFocused)
                        .submitLabel(.send)
                        .onSubmit(send)

                    if !draft.isEmpty {
                        Button {
                            draft = ""
                            fieldFocused = false
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 18))
                                .foregroundStyle(.secondary)
                                .frame(width: 24, height: 24)
                        }
                        .buttonStyle(.plain)
                        .disabled(isSending)
                        .accessibilityLabel("Clear message and dismiss keyboard")
                        .transition(.scale.combined(with: .opacity))
                    }
                }
                .padding(.leading, 16)
                .padding(.trailing, draft.isEmpty ? 16 : 10)
                .padding(.vertical, 12)
                .animation(.easeOut(duration: 0.15), value: draft.isEmpty)
                .modifier(GlassBackground(shape: RoundedRectangle(cornerRadius: 24, style: .continuous)))

                Button(action: send) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 46, height: 46)
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .modifier(GlassBackground(shape: Circle(), tint: canSend ? .blue : .gray))
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
        }
    }

    // MARK: Pieces
    private func bubble(_ text: String, isUser: Bool, speakerIndex: Int? = nil) -> some View {
        HStack(alignment: .bottom, spacing: 6) {
            if isUser { Spacer(minLength: 48) }
            Text(text)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .foregroundStyle(isUser ? Color.white : Color.primary)
                .background(isUser ? Color.blue : Color(.secondarySystemBackground),
                            in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            if let speakerIndex {
                speakerButton(text: text, index: speakerIndex)
            }
            if !isUser { Spacer(minLength: 24) }
        }
    }

    /// Speaker next to a reply: tap to read it aloud, tap again to stop.
    private func speakerButton(text: String, index: Int) -> some View {
        let isLoading = speaker.state == .loading(index)
        let isPlaying = speaker.state == .playing(index)

        return Button {
            speaker.toggle(text: text, index: index)
        } label: {
            Group {
                if isLoading {
                    ProgressView()   // Apple's default loading spinner
                } else {
                    Image(systemName: isPlaying ? "speaker.wave.2.fill" : "speaker.wave.2")
                        .symbolEffect(.variableColor.iterative, isActive: isPlaying)
                }
            }
            .font(.system(size: 16))
            .frame(width: 30, height: 30)
        }
        .buttonStyle(.plain)
        .foregroundStyle(isPlaying ? Color.blue : Color.secondary)
        .accessibilityLabel(isPlaying ? "Stop reading" : "Read aloud")
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy, animated: Bool = true) {
        if animated {
            withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo("bottom", anchor: .bottom) }
        } else {
            proxy.scrollTo("bottom", anchor: .bottom)
        }
    }

    // MARK: Attachment handling
    private func handlePhotoSelection(_ items: [PhotosPickerItem]) {
        selectedPhotoItems = []
        errorText = nil
        isLoadingAttachments = true

        Task {
            var errors: [String] = []
            for item in items {
                guard pendingAttachments.count < MediaAttachmentProcessor.maxAttachmentsPerMessage else {
                    errors.append(MediaAttachmentError.tooManyAttachments(max: MediaAttachmentProcessor.maxAttachmentsPerMessage).localizedDescription)
                    break
                }
                do {
                    let contentType = item.supportedContentTypes.first
                    if let contentType,
                       contentType.conforms(to: .video) || contentType.conforms(to: .movie) {
                        throw MediaAttachmentError.videoNotSupported
                    }
                    if let contentType, contentType.conforms(to: .audio) {
                        throw MediaAttachmentError.audioNotSupported
                    }
                    guard let data = try await item.loadTransferable(type: Data.self) else {
                        throw MediaAttachmentError.unreadableFile("photo")
                    }
                    let ext = contentType?.preferredFilenameExtension ?? "jpg"
                    let filename = "photo_\(Int(Date().timeIntervalSince1970)).\(ext)"
                    let attachment = try await Task.detached(priority: .userInitiated) {
                        try MediaAttachmentProcessor.processData(data, filename: filename, contentType: contentType)
                    }.value
                    pendingAttachments.append(attachment)
                } catch {
                    errors.append((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
                }
            }
            if !errors.isEmpty {
                errorText = errors.joined(separator: "\n")
            }
            isLoadingAttachments = false
        }
    }

    private func handleFileImport(_ result: Result<[URL], Error>) {
        errorText = nil
        switch result {
        case .failure(let error):
            errorText = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        case .success(let urls):
            guard !urls.isEmpty else { return }
            isLoadingAttachments = true
            Task {
                var errors: [String] = []
                for url in urls {
                    guard pendingAttachments.count < MediaAttachmentProcessor.maxAttachmentsPerMessage else {
                        errors.append(MediaAttachmentError.tooManyAttachments(max: MediaAttachmentProcessor.maxAttachmentsPerMessage).localizedDescription)
                        break
                    }
                    do {
                        let attachment = try await Task.detached(priority: .userInitiated) {
                            try MediaAttachmentProcessor.processFileURL(url)
                        }.value
                        pendingAttachments.append(attachment)
                    } catch {
                        errors.append((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
                    }
                }
                if !errors.isEmpty {
                    errorText = errors.joined(separator: "\n")
                }
                isLoadingAttachments = false
            }
        }
    }

    // MARK: Sending
    private func send() {
        let typedText = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let staged = pendingAttachments
        guard (!typedText.isEmpty || !staged.isEmpty), !isSending, !isLoadingAttachments else { return }

        let promptText = typedText.isEmpty ? MediaAttachmentProcessor.defaultPrompt(for: staged) : typedText
        let allTurns = turns
        let history = Array(allTurns.suffix(maxHistoryTurns))
        let historyMedia = attachmentStore.historyMedia(
            forChatID: chatID,
            totalTurnCount: allTurns.count,
            historyCount: history.count
        )
        let geminiAttachments = staged.map(\.asGeminiMedia)

        draft = ""
        pendingAttachments = []
        errorText = nil
        pendingText = promptText
        inFlightAttachments = staged
        isSending = true

        Task {
            do {
                let reply = try await gemini.generateResponse(
                    history: history,
                    prompt: promptText,
                    attachments: geminiAttachments,
                    historyAttachments: historyMedia
                )
                let newTurns = [ChatTurn(role: "user", text: promptText),
                                ChatTurn(role: "model", text: reply, sources: gemini.sources, toolInvocations: gemini.toolInvocations)]
                let userTurnIndex = allTurns.count
                if !staged.isEmpty {
                    attachmentStore.savePending(staged, forChatID: chatID, turnIndex: userTurnIndex)
                }
                if store.chat(withID: chatID) == nil {
                    store.saveAndSync(ChatSession(id: chatID, startedAt: Date(), turns: newTurns))
                } else {
                    store.append(newTurns, toChat: chatID)
                }
                // Run a completely separate Gemini API call after the final response is shown
                // to extract dates and locations for Apple Calendar and MapKit UI.
                if let replyIndex = store.chat(withID: chatID)?.turns.indices.last {
                    Task {
                        await EntityExtractionStore.shared.extractAndStore(
                            for: reply,
                            chatID: chatID,
                            turnIndex: replyIndex
                        )
                    }
                }
            } catch {
                errorText = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                draft = typedText   // give the message & attachments back so nothing is lost
                pendingAttachments = staged
            }
            pendingText = nil
            inFlightAttachments = []
            isSending = false
        }
    }
}

// MARK: - Reads replies aloud with Google's Gemini TTS
@MainActor
final class ReplySpeaker: ObservableObject {
    enum State: Equatable {
        case idle
        case loading(Int)   // index of the reply being fetched
        case playing(Int)   // index of the reply being spoken
    }

    @Published private(set) var state: State = .idle

    private let speech = SpeechService()
    private var task: Task<Void, Never>?

    init() {
        speech.onFinished = { [weak self] in self?.state = .idle }
    }

    /// First tap: request the audio and play it. Tapping the same reply again stops it.
    func toggle(text: String, index: Int) {
        if state == .loading(index) || state == .playing(index) {
            stop()
            return
        }

        stop()
        state = .loading(index)
        task = Task {
            let prepared = await speech.prepare(text)   // the HTTP POST to Google TTS
            guard !Task.isCancelled else { return }
            state = .playing(index)
            speech.play(prepared)
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        speech.stop()
        state = .idle
    }
}

// MARK: - Settings screen
struct SettingsView: View {
    @AppStorage(AppConfiguration.tavilySearchEnabledKey) private var tavilySearchEnabled = true

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Tavily Search", isOn: $tavilySearchEnabled)
                        .disabled(!AppConfiguration.hasTavilyAPIKey)
                } footer: {
                    Text(AppConfiguration.hasTavilyAPIKey
                         ? "Enable or disable web search using Tavily."
                         : "Add a Tavily API key in AppConfiguration.swift to enable web search.")
                }
            }
            .modifier(SoftTopEdge())
            .navigationTitle("Settings")
            .onChange(of: tavilySearchEnabled) { _, enabled in
                WatchReceiver.shared.pushTavilySearchEnabled(enabled)
            }
        }
    }
}

// MARK: - Liquid Glass helper (falls back to a material before iOS 26)
private struct GlassBackground<S: Shape>: ViewModifier {
    let shape: S
    var tint: Color? = nil

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.tint(tint).interactive(), in: shape)
        } else {
            content.background(shape.fill(.ultraThinMaterial))
        }
    }
}

// MARK: - Soft (progressive) top edge instead of a hard blur line (iOS 26+)
private struct SoftTopEdge: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            content
        }
    }
}

#Preview {
    ContentView()
}
