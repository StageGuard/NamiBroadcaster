import SwiftUI
import CoreMotion
import UIKit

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

/// Camera horizon projected from gravity into the current interface coordinate
/// system. Roll rotates the line; pitching the screen down/up moves it down/up.
struct HorizonLevelView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var motion = HorizonLevelModel()

    private var isLevel: Bool {
        abs(motion.angle) < 2.5 * .pi / 180
            && abs(motion.pitch) < 2.5 * .pi / 180
    }

    var body: some View {
        GeometryReader { proxy in
            let verticalOffset = max(
                -proxy.size.height * 0.60,
                min(proxy.size.height * 0.60,
                    CGFloat(0.5 * tan(motion.pitch)) * proxy.size.height))

            HStack {
                tick
                Spacer()
                tick
            }
            .frame(width: 168)
            .position(
                x: proxy.size.width / 2,
                y: proxy.size.height / 2)

            Rectangle()
                .fill(isLevel ? Color.green : Color.white)
                .frame(width: 120, height: 2)
                .rotationEffect(.radians(motion.angle))
                .position(
                    x: proxy.size.width / 2,
                    y: proxy.size.height / 2 + verticalOffset)
                .animation(.linear(duration: 0.08), value: motion.angle)
                .animation(.linear(duration: 0.08), value: motion.pitch)
        }
        .clipped()
        .allowsHitTesting(false)
        .onAppear { motion.start() }
        .onDisappear { motion.stop() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                motion.start()
            } else {
                motion.stop()
            }
        }
    }

    private var tick: some View {
        Rectangle()
            .fill(Color.white.opacity(0.7))
            .frame(width: 16, height: 2)
    }
}

@MainActor
final class HorizonLevelModel: ObservableObject {
    @Published private(set) var angle: Double = 0
    @Published private(set) var pitch: Double = 0

    private let manager = CMMotionManager()
    private var hasReading = false

    private struct Reading {
        let angle: Double
        let pitch: Double
    }

    func start() {
        // Simulator has no motion hardware — leave the line static and centered.
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        manager.deviceMotionUpdateInterval = 1.0 / 30.0
        manager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            guard let self, let motion else { return }
            let reading = Self.reading(
                gravity: motion.gravity,
                interfaceOrientation: Self.interfaceOrientation)
            self.apply(reading)
        }
    }

    func stop() {
        manager.stopDeviceMotionUpdates()
        hasReading = false
    }

    /// Converts Core Motion's portrait-native device axes to the axes currently
    /// shown by UIKit. Z remains the screen normal for every orientation.
    private static func reading(
        gravity: CMAcceleration,
        interfaceOrientation: UIInterfaceOrientation
    ) -> Reading {
        let screenX: Double
        let screenY: Double
        switch interfaceOrientation {
        case .portraitUpsideDown:
            screenX = -gravity.x
            screenY = -gravity.y
        case .landscapeLeft:
            screenX = gravity.y
            screenY = -gravity.x
        case .landscapeRight:
            screenX = -gravity.y
            screenY = gravity.x
        case .portrait, .unknown:
            screenX = gravity.x
            screenY = gravity.y
        @unknown default:
            screenX = gravity.x
            screenY = gravity.y
        }

        // A line is directionless, so normalize to +/- 90 degrees to avoid a
        // 180-degree animation jump when the device crosses an axis boundary.
        var angle = atan2(-screenX, -screenY)
        if angle > .pi / 2 { angle -= .pi }
        if angle < -.pi / 2 { angle += .pi }

        let screenPlaneGravity = hypot(screenX, screenY)
        let pitch = atan2(gravity.z, screenPlaneGravity)
        return Reading(angle: angle, pitch: pitch)
    }

    private func apply(_ reading: Reading) {
        guard hasReading else {
            angle = reading.angle
            pitch = reading.pitch
            hasReading = true
            return
        }

        // Low-pass both axes. Angle deltas are also normalized modulo pi
        // because the two ends of a horizon line are interchangeable.
        var angleDelta = reading.angle - angle
        if angleDelta > .pi / 2 { angleDelta -= .pi }
        if angleDelta < -.pi / 2 { angleDelta += .pi }
        let smoothing = 0.22
        angle += angleDelta * smoothing
        pitch += (reading.pitch - pitch) * smoothing
    }

    private static var interfaceOrientation: UIInterfaceOrientation {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })?
            .interfaceOrientation ?? .portrait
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
