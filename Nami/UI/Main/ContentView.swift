import SwiftUI

/// Main broadcasting screen: full-screen preview with floating controls
/// over dark chrome.
struct ContentView: View {
    private let launchOptions: LaunchOptions

    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var broadcaster: BroadcastController

    @State private var showOptions = false
    @State private var optionsTab: OptionsTab = .camera
    @State private var showSettings = false
    @State private var settingsDestination: String?
    @State private var didHandleLaunchScreen = false

    init(launchOptions: LaunchOptions) {
        self.launchOptions = launchOptions
    }

    var body: some View {
        ZStack {
            PreviewView()
                .ignoresSafeArea()

            if settings.settings.display.showGrid {
                GridOverlay()
                    .ignoresSafeArea()
            }
            if settings.settings.display.showHorizonLevel {
                HorizonLevelView()
            }
            if settings.settings.display.showVUMeter {
                VUMeterView(level: broadcaster.audioLevel, isEnabled: broadcaster.isAudioEnabled)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .padding(.leading, 12)
            }

            topStatusArea

            controlColumn

            GoLiveButton(isStreaming: broadcaster.isStreaming) {
                broadcaster.toggleStreaming()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .padding(.bottom, 12)

            if showOptions {
                AdaptiveOptionsOverlay(
                    isPresented: $showOptions,
                    initialTab: optionsTab)
                    .id(optionsTab)
                    .zIndex(10)
                    .transition(.opacity)
            }
        }
        .background(Color.black)
        .animation(.easeInOut(duration: 0.2), value: showOptions)
        .fullScreenCover(isPresented: $showSettings) {
            SettingsView(initialDestination: settingsDestination)
                .id(settingsDestination)
        }
        .onAppear {
            broadcaster.startPreview()
            OrientationLock.apply(settings.settings.camera.orientation)
            handleLaunchScreenOnce()
        }
        .onChange(of: settings.settings.camera.orientation) { _, newValue in
            // Stream orientation drives the app orientation, but never mid-stream.
            guard !broadcaster.isStreaming else { return }
            OrientationLock.apply(newValue)
        }
        .onChange(of: broadcaster.isStreaming) { _, streaming in
            // Pick up an orientation changed in Settings while we were live.
            if !streaming { OrientationLock.apply(settings.settings.camera.orientation) }
        }
    }

    // MARK: - Top status pill + error toast

    private var topStatusArea: some View {
        VStack(spacing: 10) {
            StatusPill(
                isStreaming: broadcaster.isStreaming,
                duration: broadcaster.streamDuration,
                bitrateBps: broadcaster.currentVideoBitrate,
                fps: broadcaster.measuredFPS,
                worstConnectionColor: worstConnectionColor)

            if let message = broadcaster.lastError {
                ErrorToast(message: message) { broadcaster.lastError = nil }
                    // Auto-dismiss 4s after the (latest) error appeared.
                    .task(id: message) {
                        try? await Task.sleep(nanoseconds: 4_000_000_000)
                        guard !Task.isCancelled else { return }
                        if broadcaster.lastError == message {
                            broadcaster.lastError = nil
                        }
                    }
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: broadcaster.lastError)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(.top, 8)
    }

    private var worstConnectionColor: Color {
        let states = broadcaster.connectionStatuses.map(\.state)
        guard let worst = states.max(by: { Self.severity($0) < Self.severity($1) }) else {
            return .gray
        }
        return Self.color(for: worst)
    }

    private static func severity(_ state: TransportState) -> Int {
        switch state {
        case .streaming: return 0
        case .connected: return 1
        case .idle: return 2
        case .connecting: return 3
        case .disconnected: return 4
        case .failed: return 5
        }
    }

    private static func color(for state: TransportState) -> Color {
        switch state {
        case .streaming: return .green
        case .connected: return .yellow
        case .connecting: return .orange
        case .idle: return .gray
        case .disconnected, .failed: return .red
        }
    }

    // MARK: - Right-edge control column

    private var controlColumn: some View {
        VStack(spacing: 16) {
            controlButton("arrow.triangle.2.circlepath.camera", id: "btn-rotate") {
                broadcaster.switchCamera()
            }
            controlButton(
                broadcaster.isAudioEnabled ? "mic.fill" : "mic.slash.fill",
                tint: broadcaster.isAudioEnabled ? .white : .red,
                id: "btn-audio"
            ) {
                broadcaster.toggleAudio()
            }
            controlButton("slider.horizontal.3", id: "btn-options") {
                optionsTab = .camera
                showOptions = true
            }
            controlButton("gearshape.fill", id: "btn-settings") {
                settingsDestination = nil
                showSettings = true
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
        .padding(.trailing, 12)
    }

    private func controlButton(
        _ systemName: String,
        tint: Color = .white,
        id: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 44, height: 44)
                .background(.ultraThinMaterial, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    // MARK: - Debug launch-screen hook

    private func handleLaunchScreenOnce() {
        guard !didHandleLaunchScreen else { return }
        didHandleLaunchScreen = true
        guard let screen = launchOptions.uiScreen else { return }
        // Let first layout / capture spin-up settle before presenting.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            openScreen(screen)
        }
    }

    @MainActor
    private func openScreen(_ screen: String) {
        if screen.hasPrefix("options-"),
           let tab = OptionsTab(rawValue: String(screen.dropFirst("options-".count))) {
            optionsTab = tab
            showOptions = true
        } else if screen == "settings" {
            settingsDestination = nil
            showSettings = true
        } else if screen.hasPrefix("settings-") {
            settingsDestination = String(screen.dropFirst("settings-".count))
            showSettings = true
        }
    }
}
