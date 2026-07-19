import Foundation

/// Picks the capture backend: real camera on device, synthetic test pattern
/// on the simulator (which has no camera).
enum CaptureServiceFactory {
    static func make(settings: AppSettings) -> CaptureService {
        #if targetEnvironment(simulator)
        return SyntheticCaptureSource(settings: settings)
        #else
        return CameraCaptureService(settings: settings)
        #endif
    }
}
