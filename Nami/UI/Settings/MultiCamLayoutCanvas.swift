import SwiftUI

/// Interactive editor for the custom multi-cam layout: drag the PiP rectangle
/// to move it, drag the corner handle to resize. All values are normalized
/// (0...1) and written straight back into settings.
struct MultiCamLayoutCanvas: View {
    @EnvironmentObject private var settingsStore: SettingsStore

    /// Rect values at the moment the current gesture started (nil = no gesture).
    @State private var moveOrigin: NormRect?
    @State private var resizeOrigin: NormRect?

    private let handleSize: CGFloat = 28
    private let minNorm: Double = 0.15
    private let maxNorm: Double = 0.7

    private var rect: NormRect {
        settingsStore.settings.camera.multiCamLayout.secondaryRect
    }

    private var canvasAspect: CGFloat {
        let size = settingsStore.settings.streamSize
        return CGFloat(size.width) / CGFloat(max(1, size.height))
    }

    var body: some View {
        VStack(spacing: 14) {
            canvas
                .aspectRatio(canvasAspect, contentMode: .fit)
                .frame(maxWidth: .infinity)
                .padding(.horizontal)

            Text(String(format: "x %.2f · y %.2f · w %.2f", rect.x, rect.y, rect.width))
                .font(.footnote.monospacedDigit())
                .foregroundStyle(.secondary)

            Text("This layout is used when Multi-Cam mode is set to Custom. Picture in Picture mode uses the default corner placement.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            Spacer(minLength: 0)
        }
        .padding(.top, 12)
        .navigationTitle("Multi-Cam Layout")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Reset") {
                    settingsStore.settings.camera.multiCamLayout = MultiCamLayout()
                }
            }
        }
    }

    // MARK: - Canvas

    private var canvas: some View {
        GeometryReader { geometry in
            let size = geometry.size
            ZStack {
                checkerboard
                Text("Main camera")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.4))
                secondaryOverlay(in: size)
            }
        }
    }

    private var checkerboard: some View {
        Canvas { context, size in
            let cell: CGFloat = 18
            let rows = Int(ceil(size.height / cell))
            let cols = Int(ceil(size.width / cell))
            for row in 0..<rows {
                for col in 0..<cols where (row + col).isMultiple(of: 2) {
                    let square = CGRect(x: CGFloat(col) * cell, y: CGFloat(row) * cell,
                                        width: cell, height: cell)
                    context.fill(Path(square), with: .color(.white.opacity(0.05)))
                }
            }
        }
        .background(Color(white: 0.12))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.white.opacity(0.15)))
    }

    private func secondaryOverlay(in size: CGSize) -> some View {
        let width = CGFloat(rect.width) * size.width
        let height = CGFloat(rect.height) * size.height
        return RoundedRectangle(cornerRadius: 8)
            .fill(Color.blue.opacity(0.45))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.blue, lineWidth: 2))
            .overlay(
                Text("PiP camera")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.white)
            )
            .overlay(alignment: .bottomTrailing) {
                resizeHandle(in: size)
            }
            .frame(width: width, height: height)
            .position(x: CGFloat(rect.x + rect.width / 2) * size.width,
                      y: CGFloat(rect.y + rect.height / 2) * size.height)
            .gesture(moveGesture(in: size))
    }

    private func resizeHandle(in size: CGSize) -> some View {
        Image(systemName: "arrow.up.left.and.arrow.down.right")
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: handleSize, height: handleSize)
            .background(Circle().fill(Color.blue))
            .gesture(resizeGesture(in: size))
    }

    // MARK: - Gestures

    private func moveGesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { value in
                let origin = moveOrigin ?? rect
                if moveOrigin == nil { moveOrigin = origin }
                var updated = origin
                updated.x = clamp(origin.x + Double(value.translation.width / max(size.width, 1)),
                                  0, 1 - origin.width)
                updated.y = clamp(origin.y + Double(value.translation.height / max(size.height, 1)),
                                  0, 1 - origin.height)
                settingsStore.settings.camera.multiCamLayout.secondaryRect = updated
            }
            .onEnded { _ in moveOrigin = nil }
    }

    private func resizeGesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { value in
                let origin = resizeOrigin ?? rect
                if resizeOrigin == nil { resizeOrigin = origin }
                var updated = origin
                // Aspect is free; each dimension clamps to 0.15...0.7 and inside the canvas.
                updated.width = clamp(origin.width + Double(value.translation.width / max(size.width, 1)),
                                      minNorm, min(maxNorm, 1 - origin.x))
                updated.height = clamp(origin.height + Double(value.translation.height / max(size.height, 1)),
                                       minNorm, min(maxNorm, 1 - origin.y))
                settingsStore.settings.camera.multiCamLayout.secondaryRect = updated
            }
            .onEnded { _ in resizeOrigin = nil }
    }

    private func clamp(_ value: Double, _ low: Double, _ high: Double) -> Double {
        min(max(value, low), max(low, high))
    }
}
