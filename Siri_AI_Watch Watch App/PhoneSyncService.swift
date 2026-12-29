import WatchConnectivity

// WATCH app target only.

/// Hands the current chat to the iPhone app. If the iPhone isn't reachable,
/// nothing is sent and nothing is queued, so the chat is simply dropped.
final class PhoneSyncService: NSObject, WCSessionDelegate {
    static let shared = PhoneSyncService()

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

    nonisolated func session(_ session: WCSession,
                             activationDidCompleteWith activationState: WCSessionActivationState,
                             error: Error?) {}
}
