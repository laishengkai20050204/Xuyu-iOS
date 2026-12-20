import SwiftUI

@main
struct XuyuApp: App {
    @State private var settings = SettingsStore()
    @State private var store = ChatStore()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(settings)
                .environment(store)
                .tint(Theme.accent)
                .preferredColorScheme(settings.appAppearance.colorScheme)
                .preferredColorScheme(settings.appearanceMode.colorScheme)
        }
    }
}
