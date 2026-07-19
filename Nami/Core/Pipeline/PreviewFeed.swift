import Foundation
import CoreMedia

/// Hands raw capture sample buffers to the preview layer. The UI installs a
/// single consumer; enqueue is called on the capture queue.
final class PreviewFeed {
    private let lock = NSLock()
    private var consumer: ((CMSampleBuffer) -> Void)?

    func setConsumer(_ handler: ((CMSampleBuffer) -> Void)?) {
        lock.lock(); defer { lock.unlock() }
        consumer = handler
    }

    func enqueue(_ sampleBuffer: CMSampleBuffer) {
        lock.lock()
        let handler = consumer
        lock.unlock()
        handler?(sampleBuffer)
    }
}
