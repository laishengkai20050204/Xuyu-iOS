import SwiftUI

@main
struct XuyuApp: App {
    @StateObject private var settings = SettingsStore()
    @StateObject private var store = ChatStore()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(settings)
                .environmentObject(store)
                .tint(Theme.accent)
        }
    }
}
