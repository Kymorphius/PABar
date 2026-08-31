import SwiftUI

@main
struct PABarApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            SettingsView(
                store: appDelegate.store,
                updateChecker: appDelegate.updateChecker,
                applyMenuBarLayout: appDelegate.applyMenuBarLayout,
                refreshSystemItems: appDelegate.refreshSystemItems
            )
            .frame(width: 760, height: 650)
            .onAppear {
                appDelegate.settingsSceneDidAppear()
            }
            .onDisappear {
                appDelegate.settingsSceneDidDisappear()
            }
        }
    }
}
