import SwiftUI

/// Live stream statistics: overall encoder metrics plus a card per outgoing
/// connection. Refreshes automatically via the controller's @Published state.
struct OptionsStatsTab: View {
    @EnvironmentObject private var broadcaster: BroadcastController

    var body: some View {
        if broadcaster.isStreaming {
            VStack(spacing: 20) {
                overallSection
                ForEach(broadcaster.connectionStatuses) { status in
                    ConnectionStatsCard(status: status)
                }
            }
        } else {
            Text("Not streaming — stats appear when you go live.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 60)
        }
    }

    private var overallSection: some View {
        OptionsSection(title: "Overall") {
            OptionsRow("State") {
                Text(broadcaster.isStreaming ? "Live" : "Idle")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(broadcaster.isStreaming ? Color.green : Color.secondary)
            }
            OptionsRowDivider()
            OptionsRow("Duration") {
                Text(Self.minutesSeconds(broadcaster.streamDuration))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            OptionsRowDivider()
            OptionsRow("Encoder FPS") {
                Text(String(format: "%.0f", broadcaster.measuredFPS))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            OptionsRowDivider()
            OptionsRow("Video Bitrate") {
                Text("\(broadcaster.currentVideoBitrate / 1000) kbps")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private static func minutesSeconds(_ interval: TimeInterval) -> String {
        let total = max(0, Int(interval))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}

// MARK: - Per-connection card

private struct ConnectionStatsCard: View {
    let status: ConnectionStatus

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(status.name)
                    .font(.headline)
                    .lineLimit(1)
                Text(schemeBadge)
                    .font(.caption2.weight(.bold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.25), in: Capsule())
                Spacer(minLength: 8)
                Text(status.stateLabel)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(stateColor)
                    .lineLimit(1)
            }
            Text(status.urlString)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            LazyVGrid(
                columns: [GridItem(.flexible(), alignment: .leading),
                          GridItem(.flexible(), alignment: .leading)],
                alignment: .leading,
                spacing: 10
            ) {
                metric("Sent", Self.byteFormatter.string(fromByteCount: Int64(status.stats.bytesSent)))
                metric("Rate", String(format: "%.1f Mbps", status.stats.currentBandwidthBps / 1_000_000))
                metric("Queued", Self.byteFormatter.string(fromByteCount: Int64(max(0, status.stats.queuedBytes))))
                metric("Dropped Frames", "\(status.stats.droppedVideoFrames)")
                metric("Video Frames", "\(status.stats.videoFramesSent)")
                metric("Audio Frames", "\(status.stats.audioFramesSent)")
                metric("Reconnects", "\(status.reconnectCount)")
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var schemeBadge: String {
        URL(string: status.urlString)?.scheme?.uppercased() ?? "URL"
    }

    private var stateColor: Color {
        switch status.state {
        case .streaming: return .green
        case .connecting: return .yellow
        case .connected: return .blue
        case .failed: return .red
        case .disconnected, .idle: return .gray
        }
    }

    private func metric(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.callout.monospacedDigit())
        }
    }
}
