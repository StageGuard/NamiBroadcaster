import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import CoreGraphics

/// Real-device capture: camera(s) + mic via AVCaptureSession, with optional
/// picture-in-picture multi-cam compositing. Never instantiated on the
/// simulator (see CaptureServiceFactory), but compiles for both SDKs.
final class CameraCaptureService: NSObject, CaptureService, CameraControlling {

    weak var delegate: CaptureServiceDelegate?
    var cameraControls: CameraControlling? { started ? self : nil }

    private let settings: AppSettings
    private let sessionQueue = DispatchQueue(label: "me.stageguard.nami.capture.session")

    // sessionQueue-only unless noted.
    private var session: AVCaptureSession?
    private var multiCamEnabled = false
    private var primaryInput: AVCaptureDeviceInput?
    private var secondaryInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    private let videoOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    private var secondaryVideoOutput: AVCaptureVideoDataOutput?
    private var primaryConnection: AVCaptureConnection?     // multi-cam explicit connection
    private var secondaryConnection: AVCaptureConnection?
    private var latestSecondaryPixelBuffer: CVPixelBuffer?  // capture-callback cache
    private lazy var compositor = MultiCamCompositor()
    private var runtimeErrorObserver: NSObjectProtocol?

    private var started = false  // main thread

    private let stateLock = NSLock()
    private var _state: CameraRuntimeState
    private var _onStateChange: ((CameraRuntimeState) -> Void)?

    var runtimeState: CameraRuntimeState {
        stateLock.lock(); defer { stateLock.unlock() }
        return _state
    }

    var onStateChange: ((CameraRuntimeState) -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onStateChange }
        set { stateLock.lock(); _onStateChange = newValue; stateLock.unlock() }
    }

    init(settings: AppSettings) {
        self.settings = settings
        var s = CameraRuntimeState()
        s.position = settings.camera.initialCamera
        s.stabilization = settings.camera.stabilization
        _state = s
        super.init()
    }

    deinit {
        if let runtimeErrorObserver { NotificationCenter.default.removeObserver(runtimeErrorObserver) }
    }

    // MARK: - CaptureService

    func start(completion: @escaping (String?) -> Void) {
        AVCaptureDevice.requestAccess(for: .video) { [weak self] videoGranted in
            guard let self else { return }
            guard videoGranted else {
                DispatchQueue.main.async { completion("Camera access denied — enable it in Settings") }
                return
            }
            // Mic denial is non-fatal: the controller falls back to video-only.
            AVCaptureDevice.requestAccess(for: .audio) { audioGranted in
                self.sessionQueue.async { [weak self] in
                    guard let self else { return }
                    if let errorMessage = self.configureSession(audioGranted: audioGranted) {
                        DispatchQueue.main.async { completion(errorMessage) }
                        return
                    }
                    self.session?.startRunning()
                    DispatchQueue.main.async {
                        self.started = true
                        completion(nil)
                    }
                }
            }
        }
    }

    func stop() {
        started = false
        sessionQueue.sync {
            if let runtimeErrorObserver {
                NotificationCenter.default.removeObserver(runtimeErrorObserver)
                self.runtimeErrorObserver = nil
            }
            session?.stopRunning()
            session = nil
            primaryInput = nil
            secondaryInput = nil
            audioInput = nil
            primaryConnection = nil
            secondaryConnection = nil
            secondaryVideoOutput = nil
            latestSecondaryPixelBuffer = nil
        }
    }

    // MARK: - Session construction (sessionQueue)

    private func configureSession(audioGranted: Bool) -> String? {
        AudioSessionManager.shared.activate(settings: settings.audio)

        let wantsMultiCam = settings.camera.multiCamMode != .off
        let multiCamSupported = AVCaptureMultiCamSession.isMultiCamSupported
        if wantsMultiCam && !multiCamSupported {
            NSLog("[Capture] Multi-cam requested but unsupported here — using single camera")
        }
        multiCamEnabled = wantsMultiCam && multiCamSupported
        let session: AVCaptureSession = multiCamEnabled ? AVCaptureMultiCamSession() : AVCaptureSession()
        self.session = session

        let position = settings.camera.initialCamera
        guard let device = pickDevice(position: Self.avPosition(position),
                                      lens: configuredLens(for: position)) else {
            return "No camera available on this device."
        }

        session.beginConfiguration()
        var configError: String?
        do {
            try attachPrimary(device: device, to: session)
            if audioGranted { attachAudio(to: session) }
            if multiCamEnabled { attachSecondary(to: session, oppositeOf: Self.avPosition(position)) }
        } catch {
            configError = "Camera configuration failed: \(error.localizedDescription)"
        }
        session.commitConfiguration()
        if let configError { return configError }

        runtimeErrorObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification,
            object: session,
            queue: nil) { [weak self] note in
                guard let self else { return }
                let message = (note.userInfo?[AVCaptureSessionErrorKey] as? NSError)?
                    .localizedDescription ?? "unknown error"
                self.delegate?.captureService(self, didFail: "Capture session error: \(message)")
            }

        refreshRuntimeState(position: position,
                            lens: Self.lens(for: device.deviceType) ?? .wide,
                            device: device)
        return nil
    }

    /// Adds (or replaces) the primary camera input. Caller wraps in
    /// begin/commitConfiguration.
    private func attachPrimary(device: AVCaptureDevice, to session: AVCaptureSession) throws {
        if let connection = primaryConnection {
            session.removeConnection(connection)
            primaryConnection = nil
        }
        if let old = primaryInput {
            session.removeInput(old)
            primaryInput = nil
        }

        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else { throw CaptureError.cannotAddInput }
        if multiCamEnabled {
            session.addInputWithNoConnections(input)
        } else {
            session.addInput(input)
        }
        primaryInput = input

        if !session.outputs.contains(videoOutput) {
            videoOutput.alwaysDiscardsLateVideoFrames = true
            videoOutput.setSampleBufferDelegate(self, queue: sessionQueue)
            guard session.canAddOutput(videoOutput) else { throw CaptureError.cannotAddOutput }
            if multiCamEnabled {
                session.addOutputWithNoConnections(videoOutput)
            } else {
                session.addOutput(videoOutput)
            }
        }
        if multiCamEnabled {
            let ports = input.ports(for: .video,
                                    sourceDeviceType: device.deviceType,
                                    sourceDevicePosition: device.position)
            let connection = AVCaptureConnection(inputPorts: ports, output: videoOutput)
            guard session.canAddConnection(connection) else { throw CaptureError.cannotAddConnection }
            session.addConnection(connection)
            primaryConnection = connection
        }

        applyFormat(to: device, target: settings.camera.resolution.size)
        applyOutputPixelFormat(videoOutput, device: device)
        configureVideoConnection(videoOutput.connection(with: .video),
                                 cameraPosition: device.position,
                                 stabilization: currentStabilization())
    }

    private func attachAudio(to session: AVCaptureSession) {
        guard let mic = AVCaptureDevice.default(for: .audio) else { return }
        do {
            let input = try AVCaptureDeviceInput(device: mic)
            guard session.canAddInput(input) else { return }
            session.addInput(input)
            audioInput = input
            audioOutput.setSampleBufferDelegate(self, queue: sessionQueue)
            if session.canAddOutput(audioOutput) { session.addOutput(audioOutput) }
        } catch {
            NSLog("[Capture] Audio input unavailable: %@", "\(error)")
        }
    }

    private func attachSecondary(to session: AVCaptureSession, oppositeOf primaryPosition: AVCaptureDevice.Position) {
        let position: AVCaptureDevice.Position = primaryPosition == .back ? .front : .back
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position) else {
            NSLog("[Capture] No secondary camera found — multi-cam overlay disabled")
            return
        }
        do {
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input) else { return }
            session.addInputWithNoConnections(input)
            secondaryInput = input

            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: sessionQueue)
            guard session.canAddOutput(output) else { return }
            session.addOutputWithNoConnections(output)
            secondaryVideoOutput = output

            let ports = input.ports(for: .video,
                                    sourceDeviceType: device.deviceType,
                                    sourceDevicePosition: device.position)
            let connection = AVCaptureConnection(inputPorts: ports, output: output)
            guard session.canAddConnection(connection) else { return }
            session.addConnection(connection)
            secondaryConnection = connection

            // Modest fixed ceiling keeps the overlay camera cheap.
            let size = settings.camera.resolution.size
            applyFormat(to: device, target: (width: min(1280, size.width), height: min(720, size.height)))
            applyOutputPixelFormat(output, device: device, forceSDR: true)
            configureVideoConnection(output.connection(with: .video),
                                     cameraPosition: device.position,
                                     stabilization: .off)
        } catch {
            NSLog("[Capture] Secondary camera setup failed: %@", "\(error)")
        }
    }

    private func detachSecondary(from session: AVCaptureSession) {
        if let connection = secondaryConnection {
            session.removeConnection(connection)
            secondaryConnection = nil
        }
        if let output = secondaryVideoOutput {
            session.removeOutput(output)
            secondaryVideoOutput = nil
        }
        if let input = secondaryInput {
            session.removeInput(input)
            secondaryInput = nil
        }
        latestSecondaryPixelBuffer = nil
    }

    // MARK: - Format / connection configuration (sessionQueue)

    /// Picks the device format matching the target dimensions + fps (10-bit
    /// 'x420' preferred when HDR is on), falling back to the closest smaller
    /// format, and locks the frame duration to the configured fps.
    private func applyFormat(to device: AVCaptureDevice, target: (width: Int, height: Int)) {
        let fps = Double(settings.camera.frameRate.rawValue)
        let preferredSubtype: FourCharCode = settings.video.hdrVideo
            ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange   // 'x420'
            : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange     // '420f'

        func dims(_ format: AVCaptureDevice.Format) -> CMVideoDimensions {
            CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        }
        func subtype(_ format: AVCaptureDevice.Format) -> FourCharCode {
            CMFormatDescriptionGetMediaSubType(format.formatDescription)
        }

        let usable = device.formats.filter { format in
            if multiCamEnabled && !format.isMultiCamSupported { return false }
            return format.videoSupportedFrameRateRanges.contains {
                $0.minFrameRate - 0.01 <= fps && fps <= $0.maxFrameRate + 0.01
            }
        }
        func pick(from candidates: [AVCaptureDevice.Format]) -> AVCaptureDevice.Format? {
            candidates.first { subtype($0) == preferredSubtype }
                ?? candidates.first { subtype($0) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange }
                ?? candidates.first
        }

        let exact = usable.filter {
            let d = dims($0)
            return Int(d.width) == target.width && Int(d.height) == target.height
        }
        var chosen = pick(from: exact)
        if chosen == nil {
            let smaller = usable
                .filter {
                    let d = dims($0)
                    return Int(d.width) <= target.width && Int(d.height) <= target.height
                }
                .sorted {
                    let a = dims($0), b = dims($1)
                    return Int(a.width) * Int(a.height) > Int(b.width) * Int(b.height)
                }
            if let best = smaller.first {
                let bestDims = dims(best)
                let sameDims = smaller.filter {
                    let d = dims($0)
                    return d.width == bestDims.width && d.height == bestDims.height
                }
                chosen = pick(from: sameDims) ?? best
            }
        }
        guard let format = chosen else {
            NSLog("[Capture] No matching format for %dx%d@%.0f — keeping device default",
                  target.width, target.height, fps)
            return
        }
        do {
            try device.lockForConfiguration()
            device.activeFormat = format
            let maxRate = format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? fps
            let applied = min(fps, maxRate)
            let duration = CMTime(value: 1, timescale: CMTimeScale(applied.rounded()))
            device.activeVideoMinFrameDuration = duration
            device.activeVideoMaxFrameDuration = duration
            device.unlockForConfiguration()
        } catch {
            NSLog("[Capture] lockForConfiguration failed: %@", "\(error)")
        }
    }

    private func applyOutputPixelFormat(_ output: AVCaptureVideoDataOutput,
                                        device: AVCaptureDevice,
                                        forceSDR: Bool = false) {
        let activeSubtype = CMFormatDescriptionGetMediaSubType(device.activeFormat.formatDescription)
        let wants10Bit = settings.video.hdrVideo && !forceSDR
            && activeSubtype == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        let desired: OSType = wants10Bit
            ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let available = output.availableVideoPixelFormatTypes
        let chosen: OSType
        if available.contains(desired) {
            chosen = desired
        } else if available.contains(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) {
            chosen = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        } else {
            chosen = available.first ?? desired
        }
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: chosen]
    }

    private func configureVideoConnection(_ connection: AVCaptureConnection?,
                                          cameraPosition: AVCaptureDevice.Position,
                                          stabilization: StabilizationSetting) {
        guard let connection else { return }
        // Portrait capture is a quarter-turn from the sensors' native landscape
        // orientation. Front and rear sensors require opposite directions; in
        // landscape neither buffer should be rotated, which also preserves the
        // configured output dimensions.
        let angle: CGFloat
        if settings.camera.orientation == .portrait {
            angle = cameraPosition == .front ? 270 : 90
        } else {
            angle = 0
        }
        if connection.isVideoRotationAngleSupported(angle) {
            connection.videoRotationAngle = angle
        } else {
            NSLog("[Capture] Unsupported %@ camera rotation angle: %.0f",
                  cameraPosition == .front ? "front" : "back", angle)
        }
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = false
        }
        if connection.isVideoStabilizationSupported {
            connection.preferredVideoStabilizationMode = Self.avStabilization(stabilization)
        }
    }

    // MARK: - CameraControlling (main-callable; hops to sessionQueue)

    func switchCamera() {
        sessionQueue.async { [weak self] in
            guard let self, let session = self.session else { return }
            let newPosition: CameraPosition = self.currentPosition() == .back ? .front : .back
            let lens = self.configuredLens(for: newPosition)
            guard let device = self.pickDevice(position: Self.avPosition(newPosition), lens: lens) else { return }
            let previousDevice = self.primaryInput?.device
            session.beginConfiguration()
            var attached = false
            do {
                // The new primary may be the physical device currently attached
                // as the secondary — detach it first or the input add fails.
                if self.multiCamEnabled {
                    self.detachSecondary(from: session)
                }
                try self.attachPrimary(device: device, to: session)
                if self.multiCamEnabled {
                    self.attachSecondary(to: session, oppositeOf: Self.avPosition(newPosition))
                }
                attached = true
            } catch {
                NSLog("[Capture] switchCamera failed: %@", "\(error)")
                var rolledBack = false
                if let previousDevice {
                    do {
                        try self.attachPrimary(device: previousDevice, to: session)
                        if self.multiCamEnabled {
                            self.attachSecondary(to: session, oppositeOf: previousDevice.position)
                        }
                        rolledBack = true
                    } catch {
                        NSLog("[Capture] switchCamera rollback failed: %@", "\(error)")
                    }
                }
                if !rolledBack {
                    self.delegate?.captureService(
                        self,
                        didFail: "Camera switch failed and the previous camera could not be restored: \(error.localizedDescription)")
                }
            }
            session.commitConfiguration()
            guard attached else { return }
            self.refreshRuntimeState(position: newPosition,
                                     lens: Self.lens(for: device.deviceType) ?? .wide,
                                     device: device)
        }
    }

    func focus(at previewPoint: CGPoint) {
        guard previewPoint.x.isFinite, previewPoint.y.isFinite else { return }
        let point = Self.clampedUnitPoint(previewPoint)

        sessionQueue.async { [weak self] in
            guard let self, let target = self.focusTarget(for: point) else { return }
            let rotationAngle = target.connection?.videoRotationAngle ?? 0
            let devicePoint = Self.captureDevicePoint(
                fromOrientedPoint: target.localPoint,
                rotationAngle: rotationAngle)
            Self.applyAutoFocusAndExposure(to: target.device, at: devicePoint)
        }
    }

    func setTorch(_ on: Bool) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.primaryInput?.device,
                  device.hasTorch, device.isTorchAvailable else { return }
            do {
                try device.lockForConfiguration()
                device.torchMode = on ? .on : .off
                device.unlockForConfiguration()
                self.updateState { $0.isTorchOn = on }
            } catch {
                NSLog("[Capture] torch failed: %@", "\(error)")
            }
        }
    }

    func setExposureBias(_ ev: Float) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.primaryInput?.device else { return }
            let clamped = max(device.minExposureTargetBias, min(device.maxExposureTargetBias, ev))
            do {
                try device.lockForConfiguration()
                device.setExposureTargetBias(clamped, completionHandler: nil)
                device.unlockForConfiguration()
                self.updateState { $0.exposureBias = clamped }
            } catch {
                NSLog("[Capture] exposure bias failed: %@", "\(error)")
            }
        }
    }

    func selectLens(_ lens: CameraLens) {
        sessionQueue.async { [weak self] in
            guard let self, let session = self.session else { return }
            let position = self.currentPosition()
            guard let device = AVCaptureDevice.default(Self.deviceType(for: lens),
                                                       for: .video,
                                                       position: Self.avPosition(position)) else {
                NSLog("[Capture] Lens %@ not available on %@ camera", lens.rawValue, position.rawValue)
                return
            }
            session.beginConfiguration()
            do {
                // Rebuild resets zoom to ~1 and turns the torch off.
                try self.attachPrimary(device: device, to: session)
            } catch {
                NSLog("[Capture] selectLens failed: %@", "\(error)")
            }
            session.commitConfiguration()
            self.refreshRuntimeState(position: position, lens: lens, device: device)
        }
    }

    func setZoom(_ factor: CGFloat, ramped: Bool) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.primaryInput?.device else { return }
            let maxZoom = min(device.maxAvailableVideoZoomFactor, 16)
            let clamped = max(1, min(maxZoom, factor))
            do {
                try device.lockForConfiguration()
                if ramped {
                    device.ramp(toVideoZoomFactor: clamped, withRate: 4)
                } else {
                    device.videoZoomFactor = clamped
                }
                device.unlockForConfiguration()
                self.updateState {
                    $0.zoomFactor = clamped
                    $0.maxZoom = maxZoom
                }
            } catch {
                NSLog("[Capture] zoom failed: %@", "\(error)")
            }
        }
    }

    func setWhiteBalance(_ mode: WhiteBalanceSetting, temperature: Float) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.primaryInput?.device else { return }
            do {
                try device.lockForConfiguration()
                switch mode {
                case .auto:
                    if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                        device.whiteBalanceMode = .continuousAutoWhiteBalance
                    }
                case .fixed:
                    if device.isLockingWhiteBalanceWithCustomDeviceGainsSupported {
                        let values = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(
                            temperature: temperature, tint: 0)
                        var gains = device.deviceWhiteBalanceGains(for: values)
                        let maxGain = device.maxWhiteBalanceGain
                        gains.redGain = max(1, min(maxGain, gains.redGain))
                        gains.greenGain = max(1, min(maxGain, gains.greenGain))
                        gains.blueGain = max(1, min(maxGain, gains.blueGain))
                        device.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
                    }
                }
                device.unlockForConfiguration()
                self.updateState {
                    $0.whiteBalanceMode = mode
                    $0.wbTemperature = temperature
                }
            } catch {
                NSLog("[Capture] white balance failed: %@", "\(error)")
            }
        }
    }

    func setStabilization(_ mode: StabilizationSetting) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if let connection = self.videoOutput.connection(with: .video),
               connection.isVideoStabilizationSupported {
                connection.preferredVideoStabilizationMode = Self.avStabilization(mode)
            }
            self.updateState { $0.stabilization = mode }
        }
    }

    // MARK: - Tap to focus (sessionQueue)

    private struct FocusTarget {
        let device: AVCaptureDevice
        let connection: AVCaptureConnection?
        /// Normalized point in this camera's already-oriented output image.
        let localPoint: CGPoint
    }

    /// Resolves a point in the composited preview to the camera actually shown
    /// there. The secondary overlay wins over the primary image below it.
    private func focusTarget(for previewPoint: CGPoint) -> FocusTarget? {
        let layout = activeLayout
        if multiCamEnabled,
           let input = secondaryInput,
           let localPoint = Self.localPoint(previewPoint, inside: layout.secondaryRect.cgRect) {
            return FocusTarget(
                device: input.device,
                connection: secondaryConnection,
                localPoint: localPoint)
        }

        guard let input = primaryInput else { return nil }
        let primaryRect = multiCamEnabled ? layout.primaryRect.cgRect : CGRect(x: 0, y: 0, width: 1, height: 1)
        guard let localPoint = Self.localPoint(previewPoint, inside: primaryRect) else { return nil }
        return FocusTarget(
            device: input.device,
            connection: primaryConnection ?? videoOutput.connection(with: .video),
            localPoint: localPoint)
    }

    private static func localPoint(_ point: CGPoint, inside rect: CGRect) -> CGPoint? {
        guard rect.width > 0, rect.height > 0,
              point.x >= rect.minX, point.x <= rect.maxX,
              point.y >= rect.minY, point.y <= rect.maxY else { return nil }
        return clampedUnitPoint(CGPoint(
            x: (point.x - rect.minX) / rect.width,
            y: (point.y - rect.minY) / rect.height))
    }

    /// AVCaptureDevice points always use the unrotated landscape-right image.
    /// Invert the output connection's clockwise rotation to get back there.
    private static func captureDevicePoint(
        fromOrientedPoint point: CGPoint,
        rotationAngle: CGFloat
    ) -> CGPoint {
        let normalizedAngle = (Int(rotationAngle.rounded()) % 360 + 360) % 360
        let converted: CGPoint
        switch normalizedAngle {
        case 90:
            converted = CGPoint(x: point.y, y: 1 - point.x)
        case 180:
            converted = CGPoint(x: 1 - point.x, y: 1 - point.y)
        case 270:
            converted = CGPoint(x: 1 - point.y, y: point.x)
        default:
            converted = point
        }
        return clampedUnitPoint(converted)
    }

    private static func clampedUnitPoint(_ point: CGPoint) -> CGPoint {
        CGPoint(x: max(0, min(1, point.x)),
                y: max(0, min(1, point.y)))
    }

    private static func applyAutoFocusAndExposure(to device: AVCaptureDevice, at point: CGPoint) {
        guard device.isFocusPointOfInterestSupported
                || device.isExposurePointOfInterestSupported else { return }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }

            if device.isFocusPointOfInterestSupported {
                device.focusPointOfInterest = point
                if device.isFocusModeSupported(.autoFocus) {
                    device.focusMode = .autoFocus
                } else if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }
            }

            if device.isExposurePointOfInterestSupported {
                device.exposurePointOfInterest = point
                if device.isExposureModeSupported(.autoExpose) {
                    device.exposureMode = .autoExpose
                } else if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
            }
        } catch {
            NSLog("[Capture] tap-to-focus failed: %@", "\(error)")
        }
    }

    // MARK: - Runtime state (lock-guarded)

    private func updateState(_ mutate: (inout CameraRuntimeState) -> Void) {
        stateLock.lock()
        mutate(&_state)
        let snapshot = _state
        let handler = _onStateChange
        stateLock.unlock()
        handler?(snapshot)
    }

    private func currentPosition() -> CameraPosition {
        stateLock.lock(); defer { stateLock.unlock() }
        return _state.position
    }

    private func currentStabilization() -> StabilizationSetting {
        stateLock.lock(); defer { stateLock.unlock() }
        return _state.stabilization
    }

    /// Re-derives every device-dependent range after (re)building the input.
    private func refreshRuntimeState(position: CameraPosition, lens: CameraLens, device: AVCaptureDevice) {
        let lenses = Self.availableLenses(position: Self.avPosition(position))
        let stabilizationModes = supportedStabilization(for: device.activeFormat)
        updateState { s in
            s.position = position
            s.hasTorch = device.hasTorch
            s.isTorchOn = device.isTorchActive
            s.minExposureBias = max(-8, device.minExposureTargetBias)
            s.maxExposureBias = min(8, device.maxExposureTargetBias)
            s.exposureBias = device.exposureTargetBias
            s.availableLenses = lenses
            s.currentLens = lens
            s.minZoom = 1
            s.maxZoom = min(device.maxAvailableVideoZoomFactor, 16)
            s.zoomFactor = device.videoZoomFactor
            s.supportedStabilizationModes = stabilizationModes
            // whiteBalance + stabilization selections carry over unchanged.
        }
    }

    private func supportedStabilization(for format: AVCaptureDevice.Format) -> [StabilizationSetting] {
        var modes: [StabilizationSetting] = []
        for setting in StabilizationSetting.allCases {
            if setting == .cinematicExtendedEnhanced {
                if #available(iOS 18.0, *),
                   format.isVideoStabilizationModeSupported(.cinematicExtendedEnhanced) {
                    modes.append(setting)
                }
                continue
            }
            if format.isVideoStabilizationModeSupported(Self.avStabilization(setting)) {
                modes.append(setting)
            }
        }
        return modes.isEmpty ? [.off] : modes
    }

    // MARK: - Device lookup

    private func configuredLens(for position: CameraPosition) -> CameraLens {
        position == .back ? settings.camera.backLens : settings.camera.frontLens
    }

    private func pickDevice(position: AVCaptureDevice.Position, lens: CameraLens) -> AVCaptureDevice? {
        if let device = AVCaptureDevice.default(Self.deviceType(for: lens), for: .video, position: position) {
            return device
        }
        if let wide = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position) {
            return wide
        }
        return AVCaptureDevice.default(for: .video)
    }

    private static func availableLenses(position: AVCaptureDevice.Position) -> [CameraLens] {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInUltraWideCamera, .builtInWideAngleCamera, .builtInTelephotoCamera],
            mediaType: .video,
            position: position)
        let found = Set(discovery.devices.compactMap { lens(for: $0.deviceType) })
        let ordered: [CameraLens] = [.ultraWide, .wide, .telephoto].filter { found.contains($0) }
        return ordered.isEmpty ? [.wide] : ordered
    }

    private static func deviceType(for lens: CameraLens) -> AVCaptureDevice.DeviceType {
        switch lens {
        case .ultraWide: return .builtInUltraWideCamera
        case .wide: return .builtInWideAngleCamera
        case .telephoto: return .builtInTelephotoCamera
        }
    }

    private static func lens(for type: AVCaptureDevice.DeviceType) -> CameraLens? {
        switch type {
        case .builtInUltraWideCamera: return .ultraWide
        case .builtInWideAngleCamera: return .wide
        case .builtInTelephotoCamera: return .telephoto
        default: return nil
        }
    }

    private static func avPosition(_ position: CameraPosition) -> AVCaptureDevice.Position {
        position == .back ? .back : .front
    }

    private static func avStabilization(_ setting: StabilizationSetting) -> AVCaptureVideoStabilizationMode {
        switch setting {
        case .off: return .off
        case .standard: return .standard
        case .cinematic: return .cinematic
        case .cinematicExtended: return .cinematicExtended
        case .cinematicExtendedEnhanced:
            if #available(iOS 18.0, *) { return .cinematicExtendedEnhanced }
            return .cinematicExtended
        case .auto: return .auto
        }
    }

    // MARK: - Multi-cam helpers

    private var activeLayout: MultiCamLayout {
        settings.camera.multiCamMode == .custom ? settings.camera.multiCamLayout : MultiCamLayout()
    }

    private static func makeVideoSampleBuffer(pixelBuffer: CVPixelBuffer,
                                              timingFrom source: CMSampleBuffer) -> CMSampleBuffer? {
        var formatOut: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatOut) == noErr,
              let format = formatOut else { return nil }
        var timing = CMSampleTimingInfo(
            duration: CMSampleBufferGetDuration(source),
            presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(source),
            decodeTimeStamp: .invalid)
        var created: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &created) == noErr else { return nil }
        return created
    }

    private enum CaptureError: LocalizedError {
        case cannotAddInput, cannotAddOutput, cannotAddConnection
        var errorDescription: String? {
            switch self {
            case .cannotAddInput: return "camera input rejected by the session"
            case .cannotAddOutput: return "video output rejected by the session"
            case .cannotAddConnection: return "video connection rejected by the session"
            }
        }
    }
}

// MARK: - Sample buffer delegates (fire on sessionQueue)

extension CameraCaptureService: AVCaptureVideoDataOutputSampleBufferDelegate,
                                AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        if output === audioOutput {
            delegate?.captureService(self, didOutputAudio: sampleBuffer)
            return
        }
        if let secondaryOut = secondaryVideoOutput, output === secondaryOut {
            latestSecondaryPixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
            return
        }
        guard output === videoOutput else { return }
        if multiCamEnabled,
           let secondary = latestSecondaryPixelBuffer,
           let primaryPixels = CMSampleBufferGetImageBuffer(sampleBuffer),
           let composited = compositor.composite(primary: primaryPixels,
                                                 secondary: secondary,
                                                 layout: activeLayout),
           let composedSample = Self.makeVideoSampleBuffer(pixelBuffer: composited,
                                                           timingFrom: sampleBuffer) {
            delegate?.captureService(self, didOutputVideo: composedSample)
            return
        }
        delegate?.captureService(self, didOutputVideo: sampleBuffer)
    }
}
