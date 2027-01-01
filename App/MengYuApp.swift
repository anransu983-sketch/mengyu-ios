import SwiftUI

@main
struct MengYuApp: App {
    init() {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        AppLog.log("[启动] 梦屿 \(version) (\(build)) \(SharedState.appGroupDiagnostic)")
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .buttonStyle(PressBounceStyle())
                .mengyuTint()
        }
    }
}
