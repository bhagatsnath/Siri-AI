import Foundation

nonisolated enum WebLinkHandoff {
    static let activityType = "bhagat.Siri-AI.openWebLink"

    static func webURL(_ url: URL?) -> URL? {
        guard let url, ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }
}

/// A web source returned by a tool or by Gemini's grounding metadata.
nonisolated struct AnswerSource: Codable, Hashable, Identifiable, Sendable {
    enum Provider: String, Codable, Sendable {
        case tavily = "Tavily"
        case gemini = "Gemini"
    }

    let url: URL
    let title: String
    let provider: Provider
    var id: URL { url }
}

/// Tool activity associated with a single answer, in call order.
nonisolated struct ToolInvocation: Codable, Hashable, Identifiable, Sendable {
    let name: String
    let tavilyQuery: String?
    var id = UUID()
}

// Add this file to BOTH the watch app target and the iPhone app target.
// (`nonisolated` keeps these usable off the main actor when Xcode 26's
// default main-actor isolation is on; remove it if your Xcode rejects it.)

/// One message in a conversation. `role` is "user" or "model" (Gemini's naming).
nonisolated struct ChatTurn: Codable, Equatable, Hashable, Sendable {
    let role: String
    let text: String
    var weather: WeatherReport?
    var sources: [AnswerSource]?
    var toolInvocations: [ToolInvocation]?
    
    init(role: String, text: String, sources: [AnswerSource]? = nil, toolInvocations: [ToolInvocation]? = nil) {
        self.role = role
        self.text = text
        self.sources = sources
        self.toolInvocations = toolInvocations
        weather = role == "model" ? WeatherHandoff.take(for: text) : nil
    }
}

/// A whole conversation. The same `id` is reused for the life of a chat,
/// so the iPhone can update it in place as new turns arrive.
nonisolated struct ChatSession: Codable, Identifiable, Equatable, Hashable, Sendable {
    var id = UUID()
    var startedAt = Date()
    var turns: [ChatTurn] = []

    var title: String {
        let first = turns.first(where: { $0.role == "user" })?.text ?? "Chat"
        return String(first.prefix(60))
    }
}

// MARK: - Bidirectional Watch <-> iPhone Sync Protocol

nonisolated enum ChatSyncKeys {
    static let action = "syncAction"
    static let chat = "chat"
    static let chatID = "chatID"
    static let timestamp = "timestamp"
    static let fileKind = "kind"
    static let snapshotFileKind = "chats_snapshot"

    enum Action {
        static let upsertChat = "upsertChat"
        static let deleteChat = "deleteChat"
        static let clearAll = "clearAll"
        static let requestSync = "requestSync"
    }
}

/// Complete, tombstone-aware snapshot transferred via `WCSession.transferFile`
/// so large chat histories (including weather forecasts and sources) sync reliably
/// without hitting `applicationContext`'s small size limit.
nonisolated struct ChatSyncSnapshot: Codable, Sendable {
    var chats: [ChatSession]
    var updatedAt: Date
    var deletedIDs: [UUID: Date]
    var clearedAt: Date?
}

/// Pure, deterministic merge helpers shared by both iPhone and Apple Watch.
nonisolated enum ChatSyncMerge {
    static let tombstoneRetention: TimeInterval = 60 * 60 * 24 * 30 // 30 days

    static func pruneTombstones(_ tombstones: [UUID: Date], now: Date = Date()) -> [UUID: Date] {
        let cutoff = now.addingTimeInterval(-tombstoneRetention)
        return tombstones.filter { $0.value > cutoff }
    }

    /// Merges two versions of the same chat session.
    /// Returns the winning session, or `nil` if `existing` should be kept as-is.
    static func mergeChat(existing: ChatSession, incoming: ChatSession) -> ChatSession? {
        if existing.turns.starts(with: incoming.turns) {
            return nil
        }
        if incoming.turns.count >= existing.turns.count {
            return incoming
        }
        return nil
    }

    /// Merges an incoming snapshot into local state and returns the updated chats,
    /// tombstones, and clearedAt timestamp.
    static func mergeSnapshot(
        localChats: [ChatSession],
        localDeletedIDs: [UUID: Date],
        localClearedAt: Date?,
        incoming: ChatSyncSnapshot
    ) -> (chats: [ChatSession], deletedIDs: [UUID: Date], clearedAt: Date?) {
        var clearedAt: Date?
        switch (localClearedAt, incoming.clearedAt) {
        case let (a?, b?): clearedAt = max(a, b)
        case let (a?, nil): clearedAt = a
        case let (nil, b?): clearedAt = b
        case (nil, nil): clearedAt = nil
        }

        var deletedIDs = localDeletedIDs
        for (id, date) in incoming.deletedIDs {
            if let existing = deletedIDs[id] {
                deletedIDs[id] = max(existing, date)
            } else {
                deletedIDs[id] = date
            }
        }
        deletedIDs = pruneTombstones(deletedIDs)

        func isAllowed(_ chat: ChatSession) -> Bool {
            if let deletedDate = deletedIDs[chat.id], chat.startedAt <= deletedDate {
                return false
            }
            if let clearedAt, chat.startedAt <= clearedAt {
                return false
            }
            return true
        }

        var byID: [UUID: ChatSession] = [:]
        for chat in localChats where !chat.turns.isEmpty && isAllowed(chat) {
            byID[chat.id] = chat
        }

        for incomingChat in incoming.chats where !incomingChat.turns.isEmpty && isAllowed(incomingChat) {
            if let existing = byID[incomingChat.id] {
                if let merged = mergeChat(existing: existing, incoming: incomingChat) {
                    byID[incomingChat.id] = merged
                }
            } else {
                byID[incomingChat.id] = incomingChat
            }
        }

        let sorted = byID.values.sorted { $0.startedAt > $1.startedAt }
        return (sorted, deletedIDs, clearedAt)
    }
}
