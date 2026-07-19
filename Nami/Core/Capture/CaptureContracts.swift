import Foundation
import CoreMedia
import CoreGraphics

// MARK: - Runtime camera state (drives the options popup Camera tab)

struct CameraRuntimeState: Equatable {
    var position: CameraPosition = .back

    var hasTorch = false
    var isTorchOn = false

    var minExposureBias: Float = -2
    var maxExposureBias: Float = 2
    var exposureBias: Float = 0

    var availableLenses: [CameraLens] = [.wide]
    var currentLens: CameraLens = .wide

    var minZoom: CGFloat = 1
    var maxZoom: CGFloat = 1
    var zoomFactor: CGFloat = 1

    var whiteBalanceMode: WhiteBalanceSetting = .auto
    /// Kelvin; only meaningful when whiteBalanceMode == .fixed.
    var wbTemperature: Float = 5000
    var minWBTemperature: Float = 2500
    var maxWBTemperature: Float = 8000

    var stabilization: StabilizationSetting = .off
    var supportedStabilizationModes: [StabilizationSetting] = [.off]
}

// MARK: - Camera controls

/// Implemented by CameraCaptureService (real controls) and SyntheticCaptureSource
/// (stored fake state so the UI stays fully exercisable on the simulator).
/// All setters are safe to call from the main thread; heavy work hops to the
/// session queue internally. State changes are reported via `onStateChange`
/// (arbitrary queue — the observer hops to main).
protocol CameraControlling: AnyObject {
    var runtimeState: CameraRuntimeState { get }
    var onStateChange: ((CameraRuntimeState) -> Void)? { get set }

    func switchCamera()
    /// Focuses the visible camera at a normalized point in the final preview
    /// image (top-left origin, each axis in 0...1).
    func focus(at previewPoint: CGPoint)
    func setTorch(_ on: Bool)
    func setExposureBias(_ ev: Float)
    func selectLens(_ lens: CameraLens)
    func setZoom(_ factor: CGFloat, ramped: Bool)
    func setWhiteBalance(_ mode: WhiteBalanceSetting, temperature: Float)
    func setStabilization(_ mode: StabilizationSetting)
}

// MARK: - Capture service

protocol CaptureServiceDelegate: AnyObject {
    /// Raw (unencoded) video sample buffer, already composited (multi-cam) and
    /// oriented per settings. Fired on the capture queue.
    func captureService(_ service: CaptureService, didOutputVideo sampleBuffer: CMSampleBuffer)
    /// Raw PCM audio sample buffer. Fired on the capture queue.
    func captureService(_ service: CaptureService, didOutputAudio sampleBuffer: CMSampleBuffer)
    func captureService(_ service: CaptureService, didFail message: String)
}

/// Owns capture inputs/outputs. Video pts/dts must be on the host clock
/// (CACurrentMediaTime-compatible) so the controller can rebase consistently.
protocol CaptureService: AnyObject {
    var delegate: CaptureServiceDelegate? { get set }
    /// nil until start() completes.
    var cameraControls: CameraControlling? { get }
    /// Requests permissions, configures the session, and begins delivering buffers.
    /// Completion fires on the main queue; error is a user-displayable message.
    func start(completion: @escaping (String?) -> Void)
    func stop()
}

// MARK: - Audio input option (used by AudioSessionManager + Options audio tab)

struct AudioInputOption: Identifiable, Equatable {
    /// AVAudioSessionPortDescription.uid
    let uid: String
    let name: String
    /// e.g. "Built-in Microphone", "Bluetooth HFP"
    let portTypeLabel: String
}
