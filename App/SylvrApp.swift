import SwiftUI

/// Entry point of the app: one window with the project list, the chat and the composer.
@main
struct SylvrApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model: AppModel
    @Environment(\.openWindow) private var openWindow

    init() {
        // D11 smoke check (`--spawn-smoke`): exits before any UI appears; no effect otherwise.
        SpawnSmoke.runIfRequested()
        // Agent control CLI (D17): `Sylvr ctl …` exits here, before the lock and the model are set up.
        ControlCommand.runIfRequested()
        _model = State(initialValue: AppModel(environment: AppEnvironment.current()))
    }

    var body: some Scene {
        WindowGroup("Sylvr", id: "main") {
            ContentView(model: model)
                .task { await model.start() }
                .onAppear {
                    appDelegate.model = model
                    appDelegate.openMainWindow = { openWindow(id: "main") }
                }
        }
        Settings {
            SettingsView(model: model)
        }
    }
}
