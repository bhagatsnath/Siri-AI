import WatchConnectivity
import Combine
import Foundation

// WATCH app target only.

/// Bidirectional Watch <-> iPhone sync service.
/// Uses `sendMessage` for instant updates while reachable, `transferUserInfo` for guaranteed
/// delivery of small mutations while offline, and `transferFile` for full chat list snapshots
/// so large histories (including weather reports and sources) never hit size limits.
final class PhoneSyncService: NSObject, ObservableObject, WCSessionDelegate {
    static let shared = PhoneSyncService()

    /// The latest single chat pushed from the iPhone. ContentView adopts it if it matches the open chat.
    @Published var incomingChat: ChatSession?

    private let maxInlineMessageBytes = 40_000

    private override init() {
        super.init()
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    /// Sends a snapshot of a single chat to the iPhone.
    /// Uses `sendMessage` when reachable, otherwise queues via `transferUserInfo`
    /// (or `transferFile` if the payload is large).
    @discardableResult
    func send(_ chat: ChatSession) -> Bool {
        guard !chat.turns.isEmpty, WCSession.isSupported() else { return false }

        let session = WCSession.default
        guard session.activationState == .activated,
              let data = try? JSONEncoder().encode(chat) else { return false }

        if data.count > maxInlineMessageBytes {
            Task { @MainActor in self.pushFullSnapshot() }
            return true
        }

        let payload: [String: Any] = [
            ChatSyncKeys.action: ChatSyncKeys.Action.upsertChat,
            ChatSyncKeys.chat: data
        ]
        if session.isReachable {
            session.sendMessage(payload, replyHandler: nil) { _ in
                session.transferUserInfo(payload)
            }
            return true
        } else {
            session.transferUserInfo(payload)
            return false
        }
    }

    /// Notifies the iPhone that a chat was deleted on the watch.
    func sendDelete(chatID: UUID, at timestamp: Date) {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated else { return }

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

    /// Notifies the iPhone that all chats were cleared on the watch.
    func sendClearAll(at timestamp: Date) {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated else { return }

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

    /// Asks the iPhone for its latest full chat snapshot.
    func requestSync() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated else { return }

        let payload: [String: Any] = [
            ChatSyncKeys.action: ChatSyncKeys.Action.requestSync
        ]
        if session.isReachable {
            session.sendMessage(payload, replyHandler: nil) { _ in
                session.transferUserInfo(payload)
            }
        } else {
            session.transferUserInfo(payload)
        }
    }

    /// Transfers the full local watch chat list snapshot via `transferFile`.
    @MainActor
    func pushFullSnapshot() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated else { return }

        let snapshot = WatchChatStore.shared.makeSnapshot()
        guard let data = try? JSONEncoder().encode(snapshot) else { return }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch_chats_sync_\(UUID().uuidString).json")
        do {
            try data.write(to: tempURL, options: .atomic)
            session.transferFile(tempURL, metadata: [ChatSyncKeys.fileKind: ChatSyncKeys.snapshotFileKind])
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
        }
    }

    // MARK: - WCSessionDelegate

    nonisolated func session(_ session: WCSession,
                             activationDidCompleteWith activationState: WCSessionActivationState,
                             error: Error?) {
        guard activationState == .activated else { return }
        // Pick up anything the iPhone pushed while this app wasn't running.
        handle(session.receivedApplicationContext)
        // Ask the iPhone for a fresh full snapshot so both devices stay in sync.
        requestSync()
    }

    nonisolated func session(_ session: WCSession,
                             didReceiveApplicationContext applicationContext: [String: Any]) {
        handle(applicationContext)
    }

    nonisolated func session(_ session: WCSession,
                             didReceiveMessage message: [String: Any]) {
        handle(message)
    }

    nonisolated func session(_ session: WCSession,
                             didReceiveUserInfo userInfo: [String: Any] = [:]) {
        handle(userInfo)
    }

    nonisolated func session(_ session: WCSession, didReceive file: WCSessionFile) {
        guard file.metadata?[ChatSyncKeys.fileKind] as? String == ChatSyncKeys.snapshotFileKind,
              let data = try? Data(contentsOf: file.fileURL),
              let snapshot = try? JSONDecoder().decode(ChatSyncSnapshot.self, from: data) else { return }
        Task { @MainActor in
            WatchChatStore.shared.applyRemoteSnapshot(snapshot)
        }
    }

    nonisolated private func handle(_ context: [String: Any]) {
        if let enabled = context[AppConfiguration.tavilySearchEnabledKey] as? Bool {
            UserDefaults.standard.set(enabled, forKey: AppConfiguration.tavilySearchEnabledKey)
        }

        if let action = context[ChatSyncKeys.action] as? String {
            switch action {
            case ChatSyncKeys.Action.upsertChat:
                guard let data = context[ChatSyncKeys.chat] as? Data,
                      let chat = try? JSONDecoder().decode(ChatSession.self, from: data) else { return }
                Task { @MainActor in
                    WatchChatStore.shared.applyRemoteUpsert(chat)
                    PhoneSyncService.shared.incomingChat = chat
                }

            case ChatSyncKeys.Action.deleteChat:
                guard let idString = context[ChatSyncKeys.chatID] as? String,
                      let id = UUID(uuidString: idString) else { return }
                let ts = (context[ChatSyncKeys.timestamp] as? TimeInterval) ?? Date().timeIntervalSince1970
                let date = Date(timeIntervalSince1970: ts)
                Task { @MainActor in
                    WatchChatStore.shared.applyRemoteDelete(chatID: id, at: date)
                }

            case ChatSyncKeys.Action.clearAll:
                let ts = (context[ChatSyncKeys.timestamp] as? TimeInterval) ?? Date().timeIntervalSince1970
                let date = Date(timeIntervalSince1970: ts)
                Task { @MainActor in
                    WatchChatStore.shared.applyRemoteClearAll(at: date)
                }

            case ChatSyncKeys.Action.requestSync:
                Task { @MainActor in
                    PhoneSyncService.shared.pushFullSnapshot()
                }

            default:
                break
            }
            return
        }

        // Legacy single-chat applicationContext compatibility.
        guard let data = context[ChatSyncKeys.chat] as? Data,
              let chat = try? JSONDecoder().decode(ChatSession.self, from: data) else { return }
        Task { @MainActor in
            WatchChatStore.shared.applyRemoteUpsert(chat)
            PhoneSyncService.shared.incomingChat = chat
        }
    }
}
