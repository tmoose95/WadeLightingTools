import SwiftUI

@main
struct CueCodeApp: App {
    @StateObject private var store = AppStore()
    @StateObject private var playback = PlaybackController()

    var body: some Scene {
        WindowGroup {
            MainView()
                .environmentObject(store)
                .environmentObject(playback)
                .preferredColorScheme(.dark)
                .tint(CueTheme.accent)
        }
    }
}
