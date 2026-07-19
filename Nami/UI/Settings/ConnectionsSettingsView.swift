import SwiftUI
import Network
import UIKit

// MARK: - Connections list

struct ConnectionsSettingsView: View {
    @EnvironmentObject private var settingsStore: SettingsStore
    @StateObject private var localNetworkAccess = LocalNetworkAccessRequester()
    /// Non-nil while the add/edit sheet is presented.
    @State private var editorConfig: ConnectionConfig?

    var body: some View {
        List {
            localNetworkAccessSection

            if settingsStore.connections.isEmpty {
                emptyState
            } else {
                connectionSection
            }
        }
        .navigationTitle("Connections")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    editorConfig = ConnectionConfig()
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Add Connection")
            }
        }
        .sheet(item: $editorConfig) { config in
            ConnectionEditorView(config: config) { saved in
                upsert(saved)
            }
        }
        .alert(
            "Couldn't Save Connections",
            isPresented: Binding(
                get: { settingsStore.connectionStorageError != nil },
                set: { if !$0 { settingsStore.clearConnectionStorageError() } })
        ) {
            Button("OK") { settingsStore.clearConnectionStorageError() }
        } message: {
            Text(settingsStore.connectionStorageError ?? "Unknown Keychain error")
        }
        .onDisappear { localNetworkAccess.cancel() }
    }

    private var localNetworkAccessSection: some View {
        Section {
            Button(action: handleLocalNetworkAccess) {
                HStack(spacing: 12) {
                    Label(localNetworkAccess.buttonTitle,
                          systemImage: localNetworkAccess.buttonIcon)
                    Spacer(minLength: 8)
                    if localNetworkAccess.status == .requesting {
                        ProgressView()
                    } else if localNetworkAccess.status == .granted {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    }
                }
            }
            .disabled(localNetworkAccess.status == .requesting
                      || localNetworkAccess.status == .granted)
        } header: {
            Text("Local Network")
        } footer: {
            Text(localNetworkAccess.statusMessage)
        }
    }

    private var connectionSection: some View {
        Section {
            ForEach($settingsStore.connections) { $connection in
                connectionRow($connection)
            }
            .onDelete { offsets in
                settingsStore.connections.remove(atOffsets: offsets)
            }
        } footer: {
            Text("Tap a connection to edit it. All enabled connections stream simultaneously.")
        }
    }

    private func connectionRow(_ connection: Binding<ConnectionConfig>) -> some View {
        let value = connection.wrappedValue
        return HStack(spacing: 12) {
            Toggle("", isOn: connection.enabled)
                .labelsHidden()
            Button {
                editorConfig = value
            } label: {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(value.name)
                            .font(.headline)
                        Text(value.urlString.isEmpty ? "No URL" : value.urlString)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    Text(value.protocolKind?.label ?? "?")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                        .foregroundStyle(Color.accentColor)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private var emptyState: some View {
        Section {
            VStack(spacing: 12) {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.system(size: 44))
                    .foregroundStyle(.secondary)
                Text("No Connections")
                    .font(.title3.weight(.semibold))
                Text("Add a server to stream to, for example:\nrtmp://live.example.com/app/streamKey\nrtsp://192.168.1.20:8554/mystream\nsrt://192.168.1.20:8890/mystream\nwhip://192.168.1.20:8889/mystream")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button {
                    editorConfig = ConnectionConfig()
                } label: {
                    Label("Add Connection", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .padding(.top, 4)
            }
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity)
        }
        .listRowBackground(Color.clear)
    }

    private func handleLocalNetworkAccess() {
        if localNetworkAccess.status == .denied {
            guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
            UIApplication.shared.open(url)
        } else {
            localNetworkAccess.request()
        }
    }

    private func upsert(_ config: ConnectionConfig) {
        if let index = settingsStore.connections.firstIndex(where: { $0.id == config.id }) {
            settingsStore.connections[index] = config
        } else {
            settingsStore.connections.append(config)
        }
    }
}

// MARK: - Local network privacy

/// iOS has no direct local-network authorization API. This object publishes and
/// browses a uniquely named, process-local Bonjour service so the system can ask
/// for permission without probing or connecting to another LAN device.
@MainActor
final class LocalNetworkAccessRequester: ObservableObject {
    enum Status: Equatable {
        case idle
        case requesting
        case granted
        case denied
        case failed(String)
    }

    @Published private(set) var status: Status = .idle

    private static let serviceType = "_nami-auth._tcp"
    private let queue = DispatchQueue(label: "me.stageguard.nami.local-network-auth")
    private var browser: NWBrowser?
    private var listener: NWListener?
    private var timeoutWork: DispatchWorkItem?

    var buttonTitle: String {
        switch status {
        case .idle: return "Authorize Local Network Access"
        case .requesting: return "Requesting Access…"
        case .granted: return "Local Network Access Granted"
        case .denied: return "Open Local Network Settings"
        case .failed: return "Try Local Network Access Again"
        }
    }

    var buttonIcon: String {
        switch status {
        case .granted: return "checkmark.shield.fill"
        case .denied: return "gearshape.fill"
        default: return "network"
        }
    }

    var statusMessage: String {
        switch status {
        case .idle:
            return "Authorize access before streaming to RTMP, RTSP, SRT, or WHIP servers on your local network."
        case .requesting:
            return "Respond to the iOS permission alert to continue."
        case .granted:
            return "Nami can reach streaming servers on your local network."
        case .denied:
            return "Access is disabled. Open iOS Settings and enable Local Network for Nami."
        case .failed(let message):
            return "The authorization check failed: \(message)"
        }
    }

    func request() {
        guard status != .requesting else { return }
        cancelNetworkWork()
        status = .requesting

        let serviceName = "Nami-\(UUID().uuidString)"
        let parameters = NWParameters.tcp

        do {
            let listener = try NWListener(using: parameters, on: .any)
            listener.service = NWListener.Service(
                name: serviceName,
                type: Self.serviceType)
            listener.newConnectionHandler = { connection in connection.cancel() }
            listener.stateUpdateHandler = { [weak self] state in
                self?.handleListenerState(state)
            }

            let browser = NWBrowser(
                for: .bonjour(type: Self.serviceType, domain: nil),
                using: parameters)
            browser.stateUpdateHandler = { [weak self] state in
                self?.handleBrowserState(state)
            }
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                guard results.contains(where: {
                    guard case .service(let name, _, _, _) = $0.endpoint else { return false }
                    return name == serviceName
                }) else { return }
                self?.finish(with: .granted)
            }

            self.listener = listener
            self.browser = browser
            listener.start(queue: queue)
            browser.start(queue: queue)
            scheduleTimeout()
        } catch {
            status = .failed(error.localizedDescription)
            cancelNetworkWork()
        }
    }

    func cancel() {
        guard status == .requesting else { return }
        status = .idle
        cancelNetworkWork()
    }

    private nonisolated func handleListenerState(_ state: NWListener.State) {
        switch state {
        case .waiting(let error), .failed(let error):
            finish(with: Self.isPolicyDenied(error) ? .denied : .failed(error.localizedDescription))
        case .setup, .ready, .cancelled:
            break
        @unknown default:
            break
        }
    }

    private nonisolated func handleBrowserState(_ state: NWBrowser.State) {
        switch state {
        case .waiting(let error), .failed(let error):
            finish(with: Self.isPolicyDenied(error) ? .denied : .failed(error.localizedDescription))
        case .setup, .ready, .cancelled:
            break
        @unknown default:
            break
        }
    }

    private nonisolated func finish(with newStatus: Status) {
        Task { @MainActor [weak self] in
            guard let self, self.status == .requesting else { return }
            self.status = newStatus
            self.cancelNetworkWork()
        }
    }

    private func scheduleTimeout() {
        let work = DispatchWorkItem { [weak self] in
            self?.finish(with: .failed("Timed out while waiting for iOS."))
        }
        timeoutWork = work
        queue.asyncAfter(deadline: .now() + 30, execute: work)
    }

    private func cancelNetworkWork() {
        timeoutWork?.cancel()
        timeoutWork = nil
        browser?.cancel()
        browser = nil
        listener?.cancel()
        listener = nil
    }

    private nonisolated static func isPolicyDenied(_ error: NWError) -> Bool {
        switch error {
        case .dns(let code): return code == -65_570
        case .posix(let code): return code == .EACCES
        case .tls, .wifiAware: return false
        @unknown default: return false
        }
    }
}

// MARK: - Add / edit sheet

struct ConnectionEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ConnectionConfig
    private let onSave: (ConnectionConfig) -> Void

    init(config: ConnectionConfig, onSave: @escaping (ConnectionConfig) -> Void) {
        _draft = State(initialValue: config)
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Name") {
                    TextField("Name", text: $draft.name)
                }

                Section {
                    TextField("rtmp://host/app/streamKey", text: $draft.urlString)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("URL")
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        if draft.isValid {
                            Text(validSummary)
                                .foregroundStyle(.green)
                        } else {
                            Text("Enter a valid rtmp(s)://, rtsp(s)://, srt:// or whip(s):// URL")
                                .foregroundStyle(.red)
                        }
                        Text("rtmp://host[:1935]/app/streamKey · rtsp://host[:8554]/path")
                        Text("srt://host:8890/path (or ?streamid=publish:path) · whip://host:8889/path")
                    }
                }

                Section {
                    TextField("Username", text: $draft.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Password", text: $draft.password)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Authentication (optional)")
                } footer: {
                    Text("Credentials are stored in this device's Keychain. Username/password use Basic auth for RTSP and WHIP; prefer RTSPS or WHIPS outside trusted networks. SRT uses ?passphrase= in the URL instead.")
                }
            }
            .navigationTitle("Connection")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        onSave(draft)
                        dismiss()
                    }
                    .disabled(!draft.isValid)
                }
            }
        }
    }

    /// e.g. "RTSP → host:8554/path"
    private var validSummary: String {
        guard let url = draft.url, let kind = draft.protocolKind, let host = url.host else {
            return ""
        }
        let port = url.port ?? kind.defaultPort
        let path = url.path.isEmpty ? "/" : url.path
        return "\(kind.label) → \(host):\(port)\(path)"
    }
}
