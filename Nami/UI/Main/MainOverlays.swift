import SwiftUI
import CoreMotion

// MARK: - Rule-of-thirds grid

struct GridOverlay: View {
    var body: some View {
        Canvas { context, size in
            var path = Path()
            for i in 1...2 {
                let x = size.width * CGFloat(i) / 3
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
                let y = size.height * CGFloat(i) / 3
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: size.width, y: y))
            }
            context.stroke(path, with: .color(.white.opacity(0.25)), lineWidth: 1)
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Horizon level

/// Centered spirit-level: a line that counter-rotates with device roll,
/// flanked by fixed ticks. Green when within 2.5 degrees of level.
struct HorizonLevelView: View {
    @StateObject private var motion = HorizonLevelModel()

    private var isLevel: Bool { abs(motion.roll) < 2.5 * .pi / 180 }

    var body: some View {
        ZStack {
            HStack {
                tick
                Spacer()
                tick
            }
            .frame(width: 168)

            Rectangle()
                .fill(isLevel ? Color.green : Color.white)
                .frame(width: 120, height: 2)
                .rotationEffect(.radians(-motion.roll))
                .animation(.linear(duration: 0.1), value: motion.roll)
        }
        .allowsHitTesting(false)
        .onAppear { motion.start() }
        .onDisappear { motion.stop() }
    }

    private var tick: some View {
        Rectangle()
            .fill(Color.white.opacity(0.7))
            .frame(width: 16, height: 2)
    }
}

final class HorizonLevelModel: ObservableObject {
    @Published private(set) var roll: Double = 0
    private let manager = CMMotionManager()

    func start() {
        // Simulator has no motion hardware — leave the line static and level.
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        manager.deviceMotionUpdateInterval = 1.0 / 30.0
        manager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            guard let motion else { return }
            self?.roll = motion.attitude.roll
        }
    }

    func stop() {
        manager.stopDeviceMotionUpdates()
    }
}

// MARK: - VU meter

/// Vertical mic-level bar. Input is linear RMS 0...1; displayed on a dBFS
/// scale floored at -50 dB.
struct VUMeterView: View {
    let level: Float
    let isEnabled: Bool

    private static let barWidth: CGFloat = 8
    private static let barHeight: CGFloat = 160

    private var normalized: CGFloat {
        guard isEnabled, level > 0 else { return 0 }
        let db = max(-50.0, 20.0 * log10(Double(level)))
        return CGFloat((db + 50.0) / 50.0)
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Capsule()
                .fill(Color.gray.opacity(0.35))
            Capsule()
                .fill(gradient)
                .mask(alignment: .bottom) {
                    Rectangle()
                        .frame(height: max(0, Self.barHeight * normalized))
                }
        }
        .frame(width: Self.barWidth, height: Self.barHeight)
        .opacity(isEnabled ? 1 : 0.45)
        .animation(.linear(duration: 0.1), value: normalized)
        .allowsHitTesting(false)
    }

    private var gradient: LinearGradient {
        isEnabled
            ? LinearGradient(
                stops: [
                    .init(color: .green, location: 0),
                    .init(color: .green, location: 0.6),
                    .init(color: .yellow, location: 0.8),
                    .init(color: .red, location: 1),
                ],
                startPoint: .bottom, endPoint: .top)
            : LinearGradient(colors: [.gray], startPoint: .bottom, endPoint: .top)
    }
}

// MARK: - Status pill

struct StatusPill: View {
    let isStreaming: Bool
    let duration: TimeInterval
    let bitrateBps: Int
    let fps: Double
    let worstConnectionColor: Color

    var body: some View {
        HStack(spacing: 8) {
            if isStreaming {
                Circle().fill(Color.red).frame(width: 8, height: 8)
                Text(Self.format(duration))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                Text("\(bitrateBps / 1000) kbps")
                    .foregroundStyle(.white.opacity(0.85))
                Text("\(Int(fps.rounded())) fps")
                    .foregroundStyle(.white.opacity(0.85))
                Circle().fill(worstConnectionColor).frame(width: 8, height: 8)
            } else {
                Text("READY")
                    .foregroundStyle(.gray)
            }
        }
        .font(.caption.weight(.semibold))
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(.ultraThinMaterial, in: Capsule())
        .accessibilityIdentifier("status-pill")
    }

    static func format(_ duration: TimeInterval) -> String {
        let total = max(0, Int(duration))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}

// MARK: - Error toast

struct ErrorToast: View {
    let message: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
            Text(message)
                .font(.footnote)
                .foregroundStyle(.white)
                .multilineTextAlignment(.leading)
                .lineLimit(3)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.red.opacity(0.6), lineWidth: 1)
        )
        .padding(.horizontal, 24)
        .onTapGesture(perform: onDismiss)
        .accessibilityIdentifier("error-toast")
    }
}
