import SwiftUI

@main
struct CueCodeApp: App {
    @StateObject private var store = AppStore()
    @StateObject private var playback = PlaybackController()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        SystemDiagnostics.shared.start()
        DebugLog.shared.record("app", "launch", details: [
            "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
            "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            "systemVersion": UIDevice.current.systemVersion
        ])
    }

    var body: some Scene {
        WindowGroup {
            MainView()
                .environmentObject(store)
                .environmentObject(playback)
                .preferredColorScheme(.dark)
                .tint(CueTheme.accent)
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                    DebugLog.shared.record("system", "memoryWarning")
                }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            DebugLog.shared.record("app", "scenePhase", details: ["phase": String(describing: phase)])
        }
    }
}
