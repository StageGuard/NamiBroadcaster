import UIKit

/// App-wide interface-orientation lock. The UI is rotated to match the
/// configured stream orientation so the preview and the encoded output always
/// agree; while live the orientation is never changed.
enum OrientationLock {
    /// Read by AppDelegate.application(_:supportedInterfaceOrientationsFor:).
    private(set) static var mask: UIInterfaceOrientationMask = .portrait

    @MainActor
    static func apply(_ orientation: StreamOrientation) {
        mask = orientation == .portrait ? .portrait : [.landscapeLeft, .landscapeRight]

        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })
            ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first
        else { return }

        let request: UIInterfaceOrientationMask =
            orientation == .portrait ? .portrait : .landscapeRight
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: request)) { _ in }
        scene.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        OrientationLock.mask
    }
}
