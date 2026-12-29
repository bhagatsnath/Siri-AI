import WatchConnectivity
import Combine

// WATCH app target only.

/// Hands the current chat to the iPhone app. If the iPhone isn't reachable,
/// nothing is sent and nothing is queued, so the chat is simply dropped.
/// It also receives chats the iPhone has continued, so both devices share one conversation.
final class PhoneSyncService: NSObject, ObservableObject, WCSessionDelegate {
    static let shared = PhoneSyncService()

    /// The latest chat pushed from the iPhone. ContentView adopts it if it matches the open chat.
    @Published var incomingChat: ChatSession?

    private override init() {
        super.init()
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    /// Sends a snapshot of the whole chat. Returns true if the iPhone was reachable.
    @discardableResult
    func send(_ chat: ChatSession) -> Bool {
        guard !chat.turns.isEmpty else { return false }

        let session = WCSession.default
        guard session.activationState == .activated,
              session.isReachable,
              let data = try? JSONEncoder().encode(chat) else { return false }

        session.sendMessage(["chat": data], replyHandler: nil, errorHandler: nil)
        return true
    }

    // MARK: - WCSessionDelegate
    nonisolated func session(_ session: WCSession,
                             activationDidCompleteWith activationState: WCSessionActivationState,
                             error: Error?) {
        // Pick up anything the iPhone pushed while this app wasn't running.
        handle(session.receivedApplicationContext)
    }

    nonisolated func session(_ session: WCSession,
                             didReceiveApplicationContext applicationContext: [String: Any]) {
        handle(applicationContext)
    }

    nonisolated private func handle(_ context: [String: Any]) {
        if let enabled = context[AppConfiguration.tavilySearchEnabledKey] as? Bool {
            UserDefaults.standard.set(enabled, forKey: AppConfiguration.tavilySearchEnabledKey)
        }
        guard let data = context["chat"] as? Data,
              let chat = try? JSONDecoder().decode(ChatSession.self, from: data) else { return }
        Task { @MainActor in PhoneSyncService.shared.incomingChat = chat }
    }
}
