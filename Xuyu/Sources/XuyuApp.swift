import SwiftUI

@main
struct XuyuApp: App {
    @UIApplicationDelegateAdaptor(XuyuDownloadAppDelegate.self) private var downloadAppDelegate
    @State private var settings = SettingsStore()
    @State private var store = ChatStore()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(settings)
                .environment(store)
                .tint(Theme.accent)
                .preferredColorScheme(settings.appearanceMode.colorScheme)
                .task { FileDownloadManager.shared.activate() }
        }
    }
}
