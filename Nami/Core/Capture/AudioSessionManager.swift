import Foundation
import AVFoundation
import Combine

/// Completes the `Identifiable` conformance declared on the contract type
/// (CaptureContracts.swift declares it but provides no `id`).
extension AudioInputOption {
    var id: String { uid }
}

/// Owns the shared AVAudioSession: category/route configuration plus published
/// input + built-in-mic data-source state for the Options audio tab.
/// All AVAudioSession errors are non-fatal (logged, state refreshed anyway).
final class AudioSessionManager: ObservableObject {

    static let shared = AudioSessionManager()

    // Main-thread published state.
    @Published private(set) var availableInputs: [AudioInputOption] = []
    @Published private(set) var currentInputUID: String?
    @Published private(set) var supportsDataSources = false
    @Published private(set) var availableMicPositions: [MicPosition] = [.auto]
    @Published private(set) var currentMicPosition: MicPosition = .auto

    private var routeObserver: NSObjectProtocol?

    private init() {
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main) { [weak self] _ in
                self?.refresh()
            }
    }

    deinit {
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
    }

    // MARK: - Public API (callable from any thread; publishes on main)

    func activate(settings: AudioSettings) {
        let session = AVAudioSession.sharedInstance()
        attempt("set category") {
            try session.setCategory(
                .playAndRecord,
                mode: .videoRecording,
                options: [.allowBluetoothHFP, .defaultToSpeaker, .mixWithOthers])
        }
        attempt("set preferred sample rate") {
            try session.setPreferredSampleRate(Double(settings.sampleRate.rawValue))
        }
        applyInputKind(settings.inputKind)
        applyMicPosition(settings.micPosition)
        attempt("activate") { try session.setActive(true) }
        refresh()
    }

    func refresh() {
        let session = AVAudioSession.sharedInstance()
        let ports = session.availableInputs ?? []
        let inputs = ports.map {
            AudioInputOption(uid: $0.uid, name: $0.portName, portTypeLabel: Self.label(for: $0.portType))
        }
        let currentUID = session.preferredInput?.uid ?? session.currentRoute.inputs.first?.uid

        let builtIn = ports.first { $0.portType == .builtInMic }
        let sources = builtIn?.dataSources ?? []
        let positions: [MicPosition] = [.auto] + sources.compactMap { Self.micPosition(for: $0.orientation) }
        let current: MicPosition = builtIn?.preferredDataSource
            .flatMap { Self.micPosition(for: $0.orientation) } ?? .auto

        publish {
            self.availableInputs = inputs
            self.currentInputUID = currentUID
            self.supportsDataSources = !sources.isEmpty
            self.availableMicPositions = positions
            self.currentMicPosition = current
        }
    }

    /// nil ⇒ automatic route selection.
    func selectInput(uid: String?) {
        let session = AVAudioSession.sharedInstance()
        if let uid {
            if let port = (session.availableInputs ?? []).first(where: { $0.uid == uid }) {
                attempt("set preferred input") { try session.setPreferredInput(port) }
            }
        } else {
            attempt("clear preferred input") { try session.setPreferredInput(nil) }
        }
        refresh()
    }

    func setPreferredMicPosition(_ position: MicPosition) {
        applyMicPosition(position)
        refresh()
    }

    func applyInputKind(_ kind: AudioInputKind) {
        let session = AVAudioSession.sharedInstance()
        let ports = session.availableInputs ?? []
        switch kind {
        case .auto:
            attempt("clear preferred input") { try session.setPreferredInput(nil) }
        case .builtIn:
            if let port = ports.first(where: { $0.portType == .builtInMic }) {
                attempt("prefer built-in mic") { try session.setPreferredInput(port) }
            }
        case .headset:
            if let port = ports.first(where: { $0.portType == .headsetMic }) {
                attempt("prefer headset mic") { try session.setPreferredInput(port) }
            }
        case .bluetooth:
            if let port = ports.first(where: { $0.portType == .bluetoothHFP }) {
                attempt("prefer bluetooth mic") { try session.setPreferredInput(port) }
            }
        }
    }

    // MARK: - Internals

    private func applyMicPosition(_ position: MicPosition) {
        let session = AVAudioSession.sharedInstance()
        guard let builtIn = (session.availableInputs ?? []).first(where: { $0.portType == .builtInMic })
        else { return }
        if position == .auto {
            attempt("clear mic data source") { try builtIn.setPreferredDataSource(nil) }
            return
        }
        guard let source = (builtIn.dataSources ?? [])
            .first(where: { Self.micPosition(for: $0.orientation) == position })
        else { return }
        attempt("set mic data source") { try builtIn.setPreferredDataSource(source) }
    }

    private static func micPosition(for orientation: AVAudioSession.Orientation?) -> MicPosition? {
        guard let orientation else { return nil }
        switch orientation {
        case .bottom: return .bottom
        case .front: return .front
        case .back: return .back
        default: return nil
        }
    }

    private static func label(for portType: AVAudioSession.Port) -> String {
        switch portType {
        case .builtInMic: return "Built-in Microphone"
        case .headsetMic: return "Headset Microphone"
        case .bluetoothHFP: return "Bluetooth HFP"
        case .usbAudio: return "USB Audio"
        case .carAudio: return "Car Audio"
        case .lineIn: return "Line In"
        default: return portType.rawValue
        }
    }

    private func publish(_ block: @escaping () -> Void) {
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    private func attempt(_ what: String, _ body: () throws -> Void) {
        do { try body() } catch {
            NSLog("[AudioSession] %@ failed: %@", what, "\(error)")
        }
    }
}
