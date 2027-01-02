import Foundation
import Combine
import WatchConnectivity
import SwiftUI

// iPHONE app target only.

// MARK: - Storage
/// Saves chats as a JSON file in the app's Documents folder and keeps them synced
/// with the Apple Watch app via `WatchReceiver`.
@MainActor
final class ChatStore: ObservableObject {
    static let shared = ChatStore()

    @Published private(set) var chats: [ChatSession] = []
    /// Set by Shortcuts (e.g. OpenConversationIntent) so ContentView navigates straight to a chat.
    @Published var requestedChatID: UUID?
    @Published var requestedWebURL: URL?
    @Published var requestedWeatherChatID: UUID?

    private struct SyncMeta: Codable {
        var deletedIDs: [UUID: Date] = [:]
        var clearedAt: Date?
    }

    private var syncMeta = SyncMeta()

    private let fileURL = FileManager.default
        .urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("watch_chats.json")

    private let metaURL = FileManager.default
        .urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("watch_chats_sync_meta.json")

    private init() { load() }

    // MARK: - Local Mutations (sync out to Watch)

    /// Adds a chat or updates an existing copy with the same id.
    /// Does not push to the watch by itself; call `saveAndSync` or `applyRemoteUpsert` as appropriate.
    @discardableResult
    func upsert(_ incoming: ChatSession) -> Bool {
        guard !incoming.turns.isEmpty else { return false }

        if let deletedDate = syncMeta.deletedIDs[incoming.id], incoming.startedAt <= deletedDate {
            return false
        }
        if let clearedAt = syncMeta.clearedAt, incoming.startedAt <= clearedAt {
            return false
        }

        if let index = chats.firstIndex(where: { $0.id == incoming.id }) {
            let existing = chats[index]
            guard let merged = ChatSyncMerge.mergeChat(existing: existing, incoming: incoming) else {
                return false
            }
            chats[index] = merged
        } else {
            chats.append(incoming)
        }
        chats.sort { $0.startedAt > $1.startedAt }
        save()
        return true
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
        if upsert(session), let stored = chat(withID: session.id) {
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
        guard !deletedIDs.isEmpty else { return }
        let now = Date()
        chats.remove(atOffsets: offsets)
        for id in deletedIDs {
            syncMeta.deletedIDs[id] = now
            EntityExtractionStore.shared.removeExtractions(forChatID: id)
            ChatAttachmentStore.shared.removeAttachments(forChatID: id)
        }
        syncMeta.deletedIDs = ChatSyncMerge.pruneTombstones(syncMeta.deletedIDs, now: now)
        save()
        for id in deletedIDs {
            WatchReceiver.shared.pushDelete(chatID: id, at: now)
        }
    }

    func clearAll() {
        guard !chats.isEmpty else { return }
        let now = Date()
        let ids = chats.map(\.id)
        chats.removeAll()
        syncMeta.clearedAt = now
        syncMeta.deletedIDs.removeAll()
        save()
        for id in ids {
            EntityExtractionStore.shared.removeExtractions(forChatID: id)
            ChatAttachmentStore.shared.removeAttachments(forChatID: id)
        }
        WatchReceiver.shared.pushClearAll(at: now)
    }

    func chat(withID id: UUID) -> ChatSession? {
        chats.first { $0.id == id }
    }

    // MARK: - Remote Mutations (received from Watch; no echo back)

    func applyRemoteUpsert(_ incoming: ChatSession) {
        _ = upsert(incoming)
    }

    func applyRemoteDelete(chatID: UUID, at timestamp: Date) {
        if let existing = syncMeta.deletedIDs[chatID], existing >= timestamp {
            return
        }
        syncMeta.deletedIDs[chatID] = timestamp
        syncMeta.deletedIDs = ChatSyncMerge.pruneTombstones(syncMeta.deletedIDs)
        if let index = chats.firstIndex(where: { $0.id == chatID && $0.startedAt <= timestamp }) {
            chats.remove(at: index)
            EntityExtractionStore.shared.removeExtractions(forChatID: chatID)
            ChatAttachmentStore.shared.removeAttachments(forChatID: chatID)
        }
        save()
    }

    func applyRemoteClearAll(at timestamp: Date) {
        if let existing = syncMeta.clearedAt, existing >= timestamp {
            return
        }
        syncMeta.clearedAt = timestamp
        let removedIDs = chats.filter { $0.startedAt <= timestamp }.map(\.id)
        chats.removeAll { $0.startedAt <= timestamp }
        save()
        for id in removedIDs {
            EntityExtractionStore.shared.removeExtractions(forChatID: id)
            ChatAttachmentStore.shared.removeAttachments(forChatID: id)
        }
    }

    func applyRemoteSnapshot(_ snapshot: ChatSyncSnapshot) {
        let beforeIDs = Set(chats.map(\.id))
        let merged = ChatSyncMerge.mergeSnapshot(
            localChats: chats,
            localDeletedIDs: syncMeta.deletedIDs,
            localClearedAt: syncMeta.clearedAt,
            incoming: snapshot
        )
        chats = merged.chats
        syncMeta.deletedIDs = merged.deletedIDs
        syncMeta.clearedAt = merged.clearedAt
        save()
        let afterIDs = Set(chats.map(\.id))
        for removedID in beforeIDs.subtracting(afterIDs) {
            EntityExtractionStore.shared.removeExtractions(forChatID: removedID)
            ChatAttachmentStore.shared.removeAttachments(forChatID: removedID)
        }
    }

    func makeSnapshot() -> ChatSyncSnapshot {
        ChatSyncSnapshot(
            chats: chats,
            updatedAt: Date(),
            deletedIDs: ChatSyncMerge.pruneTombstones(syncMeta.deletedIDs),
            clearedAt: syncMeta.clearedAt
        )
    }

    // MARK: - Persistence

    private func load() {
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([ChatSession].self, from: data) {
            chats = decoded.sorted { $0.startedAt > $1.startedAt }
        }
        if let metaData = try? Data(contentsOf: metaURL),
           let decodedMeta = try? JSONDecoder().decode(SyncMeta.self, from: metaData) {
            syncMeta = decodedMeta
            syncMeta.deletedIDs = ChatSyncMerge.pruneTombstones(syncMeta.deletedIDs)
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(chats) {
            try? data.write(to: fileURL, options: .atomic)
        }
        if let metaData = try? JSONEncoder().encode(syncMeta) {
            try? metaData.write(to: metaURL, options: .atomic)
        }
    }
}

// MARK: - Talking to the watch
final class WatchReceiver: NSObject, WCSessionDelegate {
    static let shared = WatchReceiver()
    private override init() { super.init() }

    private let maxInlineMessageBytes = 40_000

    /// Call once at app launch.
    func start() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    /// Sends the latest copy of a single chat to the watch.
    func push(_ chat: ChatSession) {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated,
              session.isPaired, session.isWatchAppInstalled,
              let data = try? JSONEncoder().encode(chat) else { return }

        if data.count > maxInlineMessageBytes {
            Task { @MainActor in self.pushFullSnapshot() }
            return
        }

        let payload: [String: Any] = [
            ChatSyncKeys.action: ChatSyncKeys.Action.upsertChat,
            ChatSyncKeys.chat: data
        ]
        if session.isReachable {
            session.sendMessage(payload, replyHandler: nil) { _ in
                session.transferUserInfo(payload)
            }
        } else {
            session.transferUserInfo(payload)
        }
    }

    /// Notifies the watch that a chat was deleted on the iPhone.
    func pushDelete(chatID: UUID, at timestamp: Date) {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated,
              session.isPaired, session.isWatchAppInstalled else { return }

        let payload: [String: Any] = [
            ChatSyncKeys.action: ChatSyncKeys.Action.deleteChat,
            ChatSyncKeys.chatID: chatID.uuidString,
            ChatSyncKeys.timestamp: timestamp.timeIntervalSince1970
        ]
        if session.isReachable {
            session.sendMessage(payload, replyHandler: nil) { _ in
                session.transferUserInfo(payload)
            }
        } else {
            session.transferUserInfo(payload)
        }
    }

    /// Notifies the watch that all chats were cleared on the iPhone.
    func pushClearAll(at timestamp: Date) {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated,
              session.isPaired, session.isWatchAppInstalled else { return }

        let payload: [String: Any] = [
            ChatSyncKeys.action: ChatSyncKeys.Action.clearAll,
            ChatSyncKeys.timestamp: timestamp.timeIntervalSince1970
        ]
        if session.isReachable {
            session.sendMessage(payload, replyHandler: nil) { _ in
                session.transferUserInfo(payload)
            }
        } else {
            session.transferUserInfo(payload)
        }
    }

    /// Transfers the full chat list snapshot via `transferFile` so large histories never fail.
    @MainActor
    func pushFullSnapshot() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated,
              session.isPaired, session.isWatchAppInstalled else { return }

        let snapshot = ChatStore.shared.makeSnapshot()
        guard let data = try? JSONEncoder().encode(snapshot) else { return }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("chats_sync_\(UUID().uuidString).json")
        do {
            try data.write(to: tempURL, options: .atomic)
            session.transferFile(tempURL, metadata: [ChatSyncKeys.fileKind: ChatSyncKeys.snapshotFileKind])
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
        }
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

    nonisolated private func handlePayload(_ payload: [String: Any]) {
        if let action = payload[ChatSyncKeys.action] as? String {
            switch action {
            case ChatSyncKeys.Action.upsertChat:
                guard let data = payload[ChatSyncKeys.chat] as? Data,
                      let chat = try? JSONDecoder().decode(ChatSession.self, from: data) else { return }
                handleIncomingChat(chat)

            case ChatSyncKeys.Action.deleteChat:
                guard let idString = payload[ChatSyncKeys.chatID] as? String,
                      let id = UUID(uuidString: idString) else { return }
                let ts = (payload[ChatSyncKeys.timestamp] as? TimeInterval) ?? Date().timeIntervalSince1970
                let date = Date(timeIntervalSince1970: ts)
                Task { @MainActor in
                    ChatStore.shared.applyRemoteDelete(chatID: id, at: date)
                }

            case ChatSyncKeys.Action.clearAll:
                let ts = (payload[ChatSyncKeys.timestamp] as? TimeInterval) ?? Date().timeIntervalSince1970
                let date = Date(timeIntervalSince1970: ts)
                Task { @MainActor in
                    ChatStore.shared.applyRemoteClearAll(at: date)
                }

            case ChatSyncKeys.Action.requestSync:
                Task { @MainActor in
                    WatchReceiver.shared.pushFullSnapshot()
                }

            default:
                break
            }
            return
        }

        // Legacy single-chat payload compatibility.
        guard let data = payload[ChatSyncKeys.chat] as? Data,
              let chat = try? JSONDecoder().decode(ChatSession.self, from: data) else { return }
        handleIncomingChat(chat)
    }

    nonisolated private func handleIncomingChat(_ chat: ChatSession) {
        Task { @MainActor in
            ChatStore.shared.applyRemoteUpsert(chat)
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
                             didReceiveMessage message: [String: Any]) {
        handlePayload(message)
    }

    nonisolated func session(_ session: WCSession,
                             didReceiveUserInfo userInfo: [String: Any] = [:]) {
        handlePayload(userInfo)
    }

    nonisolated func session(_ session: WCSession, didReceive file: WCSessionFile) {
        guard file.metadata?[ChatSyncKeys.fileKind] as? String == ChatSyncKeys.snapshotFileKind,
              let data = try? Data(contentsOf: file.fileURL),
              let snapshot = try? JSONDecoder().decode(ChatSyncSnapshot.self, from: data) else { return }
        Task { @MainActor in
            ChatStore.shared.applyRemoteSnapshot(snapshot)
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
            WatchReceiver.shared.pushFullSnapshot()
        }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()   // required on iOS so the session survives watch switching
    }
}
