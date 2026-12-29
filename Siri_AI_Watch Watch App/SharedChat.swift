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
