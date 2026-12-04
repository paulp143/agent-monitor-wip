import SwiftUI

/// Entry point of the app: one window with the session overview.
@main
struct AgentMonitorWhipApp: App {
    init() {
        // D11 smoke check (`--spawn-smoke`): exits before any UI appears; no effect otherwise.
        SpawnSmoke.runIfRequested()
    }

    var body: some Scene {
        WindowGroup("agent-monitor-whip") {
            ContentView()
        }
    }
}
