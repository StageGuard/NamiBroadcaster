import SwiftUI

@main
struct NamiApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var settingsStore: SettingsStore
    @StateObject private var broadcaster: BroadcastController
    private let launchOptions: LaunchOptions

    init() {
        let options = LaunchOptions.parse()
        let store = SettingsStore()

        // Debug/test hook: inject auto-test connections from launch arguments.
        if !options.autoConnectURLs.isEmpty {
            var connections = store.connections
                .filter { !$0.name.hasPrefix("AutoTest") }
                .map { config in
                    // Only the AutoTest connections should stream during automated runs.
                    var config = config
                    config.enabled = false
                    return config
                }
            for (index, urlString) in options.autoConnectURLs.enumerated() {
                connections.append(ConnectionConfig(
                    name: "AutoTest-\(index + 1)", urlString: urlString, enabled: true))
            }
            store.connections = connections
        }
        if let codec = options.videoCodecOverride {
            store.settings.video.codec = codec
        }
        if let orientation = options.orientationOverride {
            store.settings.camera.orientation = orientation
        }

        let controller = BroadcastController(settings: store)
        controller.launchOptions = options
        launchOptions = options
        _settingsStore = StateObject(wrappedValue: store)
        _broadcaster = StateObject(wrappedValue: controller)
    }

    var body: some Scene {
        WindowGroup {
            ContentView(launchOptions: launchOptions)
                .environmentObject(settingsStore)
                .environmentObject(broadcaster)
                .preferredColorScheme(.dark)
                .statusBarHidden()
        }
    }
}
