//
//  Siri_AI_WatchApp.swift   (iPHONE app target)
//
//  Keep the struct name that your iPhone project already uses
//  (Xcode names it after the project, e.g. Siri_AI_WatchApp).
//

import SwiftUI

@main
struct Siri_AI_WatchApp: App {
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Start listening for chats sent from the watch.
        WatchReceiver.shared.start()
        AskSiriBridge.askAgain = { await AskSiriCoordinator.shared.askAgain() }
        AskSiriBridge.dismiss = { await AskSiriCoordinator.shared.dismiss() }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .onChange(of: scenePhase) { _, phase in
                    // Backup for the one-minute clean-up if iOS suspended the app before it ran.
                    if phase == .active {
                        Task { await AskSiriCoordinator.shared.removeStaleActivities() }
                    }
                }
        }
    }
}
