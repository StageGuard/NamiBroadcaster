import SwiftUI
import AVFoundation

/// Full-screen camera preview backed by AVSampleBufferDisplayLayer, fed raw
/// capture buffers through the controller's PreviewFeed.
struct PreviewView: View {
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var broadcaster: BroadcastController

    var body: some View {
        SampleBufferPreview(
            previewFeed: broadcaster.previewFeed,
            previewMode: settings.settings.display.previewMode)
            .background(Color.black)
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
