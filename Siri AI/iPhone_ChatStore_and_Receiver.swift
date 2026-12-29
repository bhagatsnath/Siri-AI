import Foundation
import Combine
import WatchConnectivity
import SwiftUI

// iPHONE app target only.

// MARK: - Storage
/// Saves chats as a JSON file in the app's Documents folder.
@MainActor
final class ChatStore: ObservableObject {
    static let shared = ChatStore()

    @Published private(set) var chats: [ChatSession] = []
    /// Set by Shortcuts (e.g. OpenConversationIntent) so ContentView navigates straight to a chat.
    @Published var requestedChatID: UUID?
    @Published var requestedWebURL: URL?
    @Published var requestedWeatherChatID: UUID?

    private let fileURL = FileManager.default
        .urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("watch_chats.json")

    private init() { load() }

    /// Adds a chat sent by the watch, or updates the existing copy with the same id.
    func upsert(_ incoming: ChatSession) {
        guard !incoming.turns.isEmpty else { return }

        if let index = chats.firstIndex(where: { $0.id == incoming.id }) {
            let existing = chats[index]
            // The iPhone already has everything in this snapshot (or more): it's stale, ignore it.
            if existing.turns.starts(with: incoming.turns) { return }
            // Otherwise the watch is ahead (or the two diverged): keep the longer conversation.
            if incoming.turns.count >= existing.turns.count { chats[index] = incoming }
        } else {
            chats.append(incoming)
        }
        chats.sort { $0.startedAt > $1.startedAt }
        save()
    }

    /// Adds new messages to a chat from the iPhone and pushes the result back to the watch.
    func append(_ turns: [ChatTurn], toChat id: UUID) {
        guard let index = chats.firstIndex(where: { $0.id == id }) else { return }
        chats[index].turns.append(contentsOf: turns)
        save()
        WatchReceiver.shared.push(chats[index])
    }

    /// Saves a conversation created or updated on the iPhone (e.g. from Shortcuts) and syncs it to the watch.
    func saveAndSync(_ session: ChatSession) {
        guard !session.turns.isEmpty else { return }
        upsert(session)
        if let stored = chat(withID: session.id) {
            WatchReceiver.shared.push(stored)
        }
    }

    /// Requests the UI to navigate straight to a saved chat.
    func requestOpenChat(_ id: UUID) {
        requestedChatID = id
    }

    func clearRequestedChat() {
        requestedChatID = nil
    }

    func delete(at offsets: IndexSet) {
        let deletedIDs = offsets.compactMap { chats.indices.contains($0) ? chats[$0].id : nil }
        chats.remove(atOffsets: offsets)
        save()
        for id in deletedIDs {
            EntityExtractionStore.shared.removeExtractions(forChatID: id)
            ChatAttachmentStore.shared.removeAttachments(forChatID: id)
        }
    }

    func chat(withID id: UUID) -> ChatSession? {
        chats.first { $0.id == id }
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([ChatSession].self, from: data) else { return }
        chats = decoded
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(chats) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}

// MARK: - Talking to the watch
final class WatchReceiver: NSObject, WCSessionDelegate {
    static let shared = WatchReceiver()
    private override init() { super.init() }

    /// Call once at app launch.
    func start() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    /// Sends the latest copy of a chat to the watch. The watch adopts it only if it
    /// still has that same chat open. Delivered whenever the watch app next runs.
    func push(_ chat: ChatSession) {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated,
              session.isPaired, session.isWatchAppInstalled,
              let data = try? JSONEncoder().encode(chat) else { return }
        var context = session.applicationContext
        context["chat"] = data
        try? session.updateApplicationContext(context)
    }

    /// Syncs the Tavily Search toggle to the watch while preserving other context keys.
    func pushTavilySearchEnabled(_ enabled: Bool) {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated,
              session.isPaired, session.isWatchAppInstalled else { return }
        var context = session.applicationContext
        context[AppConfiguration.tavilySearchEnabledKey] = enabled
        try? session.updateApplicationContext(context)
    }

    nonisolated func session(_ session: WCSession,
                             didReceiveMessage message: [String: Any]) {
        guard let data = message["chat"] as? Data,
              let chat = try? JSONDecoder().decode(ChatSession.self, from: data) else { return }
        Task { @MainActor in
            ChatStore.shared.upsert(chat)
            // Extract dates & locations for watch replies arriving on iPhone
            // (Siri Conversation stays excluded since it never goes through WatchReceiver).
            if let stored = ChatStore.shared.chat(withID: chat.id),
               let lastIndex = stored.turns.lastIndex(where: { $0.role == "model" }) {
                let reply = stored.turns[lastIndex].text
                await EntityExtractionStore.shared.extractAndStore(
                    for: reply,
                    chatID: stored.id,
                    turnIndex: lastIndex
                )
            }
        }
    }

    nonisolated func session(_ session: WCSession,
                             activationDidCompleteWith activationState: WCSessionActivationState,
                             error: Error?) {
        guard activationState == .activated else { return }
        Task { @MainActor in
            let enabled = AppConfiguration.isTavilySearchToggleEnabled
            if session.applicationContext[AppConfiguration.tavilySearchEnabledKey] as? Bool != enabled {
                WatchReceiver.shared.pushTavilySearchEnabled(enabled)
            }
        }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()   // required on iOS so the session survives watch switching
    }
}
