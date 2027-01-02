import Foundation
import Combine

// WATCH app target only.

/// Persists conversations locally on Apple Watch and keeps them synced with the iPhone app.
@MainActor
final class WatchChatStore: ObservableObject {
    static let shared = WatchChatStore()

    @Published private(set) var chats: [ChatSession] = []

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

    // MARK: - Local Mutations (sync out to iPhone)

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

    /// Saves a chat locally and syncs it to the iPhone.
    func saveAndSync(_ chat: ChatSession) {
        guard !chat.turns.isEmpty else { return }
        if upsert(chat), let stored = self.chat(withID: chat.id) {
            PhoneSyncService.shared.send(stored)
        }
    }

    /// Appends new turns to an existing chat on Watch and syncs to the iPhone.
    func append(_ turns: [ChatTurn], toChat id: UUID) {
        guard let index = chats.firstIndex(where: { $0.id == id }) else { return }
        chats[index].turns.append(contentsOf: turns)
        save()
        PhoneSyncService.shared.send(chats[index])
    }

    /// Deletes a single chat locally and notifies the iPhone.
    func delete(chatID: UUID) {
        guard let index = chats.firstIndex(where: { $0.id == chatID }) else { return }
        let now = Date()
        chats.remove(at: index)
        syncMeta.deletedIDs[chatID] = now
        syncMeta.deletedIDs = ChatSyncMerge.pruneTombstones(syncMeta.deletedIDs, now: now)
        EntityExtractionStore.shared.removeExtractions(forChatID: chatID)
        save()
        PhoneSyncService.shared.sendDelete(chatID: chatID, at: now)
    }

    /// Clears all chats locally and notifies the iPhone.
    func clearAll() {
        let now = Date()
        let ids = chats.map(\.id)
        chats.removeAll()
        syncMeta.clearedAt = now
        syncMeta.deletedIDs.removeAll()
        save()
        for id in ids {
            EntityExtractionStore.shared.removeExtractions(forChatID: id)
        }
        PhoneSyncService.shared.sendClearAll(at: now)
    }

    func chat(withID id: UUID) -> ChatSession? {
        chats.first { $0.id == id }
    }

    // MARK: - Remote Mutations (received from iPhone; no echo back)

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
