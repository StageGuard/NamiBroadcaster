import SwiftUI

// MARK: - Navigation destinations

enum SettingsDestination: String, Hashable, CaseIterable {
    case connections, camera, video, audio
}

// MARK: - Root settings screen

struct SettingsView: View {
    @EnvironmentObject private var settingsStore: SettingsStore
    @EnvironmentObject private var broadcaster: BroadcastController
    @Environment(\.dismiss) private var dismiss

    @State private var path: [SettingsDestination] = []
    @State private var didApplyInitialDestination = false

    private let initialDestination: String?

    init(initialDestination: String? = nil) {
        self.initialDestination = initialDestination
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if broadcaster.isStreaming {
                    liveBanner
                }

                Section {
                    row(.connections,
                        icon: "antenna.radiowaves.left.and.right",
                        tint: .green,
                        title: "Connections",
                        caption: "Live servers & stream keys")
                    row(.camera,
                        icon: "camera.fill",
                        tint: .blue,
                        title: "Camera",
                        caption: cameraSummary)
                    row(.video,
                        icon: "video.fill",
                        tint: .purple,
                        title: "Video Encoding",
                        caption: videoSummary)
                    row(.audio,
                        icon: "waveform",
                        tint: .orange,
                        title: "Audio",
                        caption: audioSummary)
                }

                Section("Open Source & Support") {
                    externalLink(
                        title: "Privacy Policy",
                        icon: "hand.raised.fill",
                        destination: "https://github.com/StageGuard/NamiBroadcaster/blob/main/PRIVACY.md")
                    externalLink(
                        title: "Support",
                        icon: "questionmark.circle.fill",
                        destination: "https://github.com/StageGuard/NamiBroadcaster/blob/main/SUPPORT.md")
                    externalLink(
                        title: "Source Code",
                        icon: "chevron.left.forwardslash.chevron.right",
                        destination: "https://github.com/StageGuard/NamiBroadcaster")
                }

                Section {
                    EmptyView()
                } footer: {
                    VStack(spacing: 4) {
                        Text("Nami 1.0")
                            .font(.footnote.weight(.medium))
                        Text("Changes apply to the next stream")
                            .font(.caption2)
                    }
                    .frame(maxWidth: .infinity)
                    .multilineTextAlignment(.center)
                    .padding(.top, 8)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: {
                        Image(systemName: "chevron.left")
                    }
                    .accessibilityLabel("Back")
                }
            }
            .navigationDestination(for: SettingsDestination.self) { destination in
                switch destination {
                case .connections: ConnectionsSettingsView()
                case .camera: CameraSettingsView()
                case .video: VideoEncodingSettingsView()
                case .audio: AudioSettingsView()
                }
            }
        }
        .onAppear {
            // Only on first appearance — the root list re-appears on every pop.
            guard !didApplyInitialDestination else { return }
            didApplyInitialDestination = true
            if let initialDestination,
               let destination = SettingsDestination(rawValue: initialDestination) {
                path.append(destination)
            }
        }
    }

    // MARK: - Rows

    private func row(_ destination: SettingsDestination,
                     icon: String,
                     tint: Color,
                     title: String,
                     caption: String) -> some View {
        NavigationLink(value: destination) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(RoundedRectangle(cornerRadius: 7).fill(tint))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    Text(caption)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.vertical, 2)
        }
    }

    @ViewBuilder
    private func externalLink(title: String, icon: String, destination: String) -> some View {
        if let url = URL(string: destination) {
            Link(destination: url) {
                Label(title, systemImage: icon)
            }
        }
    }

    private var liveBanner: some View {
        Section {
            Label("Streaming is live — changes apply after restart",
                  systemImage: "dot.radiowaves.left.and.right")
                .font(.footnote.weight(.medium))
                .foregroundStyle(.yellow)
        }
        .listRowBackground(Color.yellow.opacity(0.16))
    }

    // MARK: - Row captions

    private var cameraSummary: String {
        let camera = settingsStore.settings.camera
        // "r720p" → "720p"
        let resolution = String(camera.resolution.rawValue.dropFirst())
        return "\(camera.initialCamera.label) · \(resolution) · \(camera.frameRate.rawValue)fps"
    }

    private var videoSummary: String {
        let settings = settingsStore.settings
        let bps = settings.video.resolvedBitrate(
            resolution: settings.camera.resolution,
            fps: settings.camera.frameRate.rawValue)
        let mbps = String(format: "%.1f", Double(bps) / 1_000_000)
        return "\(settings.video.codec.label) · \(mbps) Mbps"
    }

    private var audioSummary: String {
        let audio = settingsStore.settings.audio
        return "\(audio.channels.label) · \(audio.bitrate.label) · \(audio.sampleRate.label)"
    }
}
