import SwiftUI
import AVFoundation

/// Full-screen camera preview backed by AVSampleBufferDisplayLayer, fed raw
/// capture buffers through the controller's PreviewFeed.
struct PreviewView: View {
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var broadcaster: BroadcastController
    @State private var focusIndicator: FocusIndicator?

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                SampleBufferPreview(
                    previewFeed: broadcaster.previewFeed,
                    previewMode: settings.settings.display.previewMode)

                if let focusIndicator {
                    FocusReticle()
                        .id(focusIndicator.id)
                        .position(focusIndicator.location)
                        .transition(.opacity)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                SpatialTapGesture()
                    .onEnded { value in
                        handleTap(at: value.location, viewportSize: proxy.size)
                    }
            )
            .task(id: focusIndicator?.id) {
                guard let id = focusIndicator?.id else { return }
                do {
                    try await Task.sleep(nanoseconds: 1_100_000_000)
                } catch {
                    return
                }
                guard focusIndicator?.id == id else { return }
                withAnimation(.easeIn(duration: 0.2)) {
                    focusIndicator = nil
                }
            }
        }
        .background(Color.black)
    }

    private func handleTap(at location: CGPoint, viewportSize: CGSize) {
        let streamSize = settings.settings.streamSize
        let videoSize = CGSize(width: streamSize.width, height: streamSize.height)
        guard broadcaster.isPreviewRunning,
              let previewPoint = PreviewPointConverter.normalizedVideoPoint(
                from: location,
                viewportSize: viewportSize,
                videoSize: videoSize,
                mode: settings.settings.display.previewMode)
        else { return }

        broadcaster.focus(at: previewPoint)
        withAnimation(.easeOut(duration: 0.12)) {
            focusIndicator = FocusIndicator(location: location)
        }
    }
}

private struct FocusIndicator: Identifiable {
    let id = UUID()
    let location: CGPoint
}

private struct FocusReticle: View {
    @State private var scale: CGFloat = 1.24

    var body: some View {
        RoundedRectangle(cornerRadius: 5, style: .continuous)
            .stroke(Color.yellow, lineWidth: 1.5)
            .frame(width: 72, height: 72)
            .shadow(color: .black.opacity(0.55), radius: 1, y: 1)
            .scaleEffect(scale)
            .onAppear {
                withAnimation(.easeOut(duration: 0.18)) {
                    scale = 1
                }
            }
    }
}

private enum PreviewPointConverter {
    /// Maps a view point into the displayed video, respecting both aspect-fit
    /// letterboxing and aspect-fill cropping.
    static func normalizedVideoPoint(
        from point: CGPoint,
        viewportSize: CGSize,
        videoSize: CGSize,
        mode: PreviewMode
    ) -> CGPoint? {
        guard viewportSize.width > 0, viewportSize.height > 0,
              videoSize.width > 0, videoSize.height > 0 else { return nil }

        let widthScale = viewportSize.width / videoSize.width
        let heightScale = viewportSize.height / videoSize.height
        let scale = mode == .fill
            ? max(widthScale, heightScale)
            : min(widthScale, heightScale)
        let renderedSize = CGSize(width: videoSize.width * scale,
                                  height: videoSize.height * scale)
        let renderedRect = CGRect(
            x: (viewportSize.width - renderedSize.width) / 2,
            y: (viewportSize.height - renderedSize.height) / 2,
            width: renderedSize.width,
            height: renderedSize.height)

        // Letterboxed bars are not part of the camera image. Aspect-fill's
        // rendered rect extends beyond the viewport, so every visible point is
        // still accepted and mapped into the cropped source image.
        guard mode == .fill || renderedRect.contains(point) else { return nil }
        return CGPoint(
            x: max(0, min(1, (point.x - renderedRect.minX) / renderedRect.width)),
            y: max(0, min(1, (point.y - renderedRect.minY) / renderedRect.height)))
    }
}

private struct SampleBufferPreview: UIViewRepresentable {
    let previewFeed: PreviewFeed
    let previewMode: PreviewMode

    final class Coordinator {
        var feed: PreviewFeed?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> SampleBufferDisplayView {
        let view = SampleBufferDisplayView()
        view.backgroundColor = .black
        view.displayLayer.videoGravity = Self.gravity(for: previewMode)

        context.coordinator.feed = previewFeed
        // Capture the layer (not the view) weakly: enqueue is thread-safe and
        // the consumer fires on the capture queue, where touching UIView is not.
        let layer = view.displayLayer
        previewFeed.setConsumer { [weak layer] sampleBuffer in
            guard let layer else { return }
            // A failed layer (e.g. after a mid-stream format change) must be
            // flushed before it accepts buffers again.
            if layer.status == .failed { layer.flush() }
            layer.enqueue(sampleBuffer)
        }
        return view
    }

    func updateUIView(_ uiView: SampleBufferDisplayView, context: Context) {
        let gravity = Self.gravity(for: previewMode)
        if uiView.displayLayer.videoGravity != gravity {
            uiView.displayLayer.videoGravity = gravity
        }
    }

    static func dismantleUIView(_ uiView: SampleBufferDisplayView, coordinator: Coordinator) {
        coordinator.feed?.setConsumer(nil)
        uiView.displayLayer.flushAndRemoveImage()
    }

    private static func gravity(for mode: PreviewMode) -> AVLayerVideoGravity {
        mode == .fill ? .resizeAspectFill : .resizeAspect
    }
}

/// UIView whose backing layer is an AVSampleBufferDisplayLayer, so the layer
/// resizes with the view automatically.
final class SampleBufferDisplayView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var displayLayer: AVSampleBufferDisplayLayer {
        layer as! AVSampleBufferDisplayLayer
    }
}
