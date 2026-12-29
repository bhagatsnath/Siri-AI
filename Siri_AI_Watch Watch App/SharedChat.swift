import Foundation

// Add this file to BOTH the watch app target and the iPhone app target.
// (`nonisolated` keeps these usable off the main actor when Xcode 26's
// default main-actor isolation is on; remove it if your Xcode rejects it.)

/// One message in a conversation. `role` is "user" or "model" (Gemini's naming).
nonisolated struct ChatTurn: Codable, Equatable, Hashable, Sendable {
    let role: String
    let text: String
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
