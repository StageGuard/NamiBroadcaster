import SwiftUI

// MARK: - Connections list

struct ConnectionsSettingsView: View {
    @EnvironmentObject private var settingsStore: SettingsStore
    /// Non-nil while the add/edit sheet is presented.
    @State private var editorConfig: ConnectionConfig?

    var body: some View {
        Group {
            if settingsStore.connections.isEmpty {
                emptyState
            } else {
                connectionList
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
    }

    private var connectionList: some View {
        List {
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
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func upsert(_ config: ConnectionConfig) {
        if let index = settingsStore.connections.firstIndex(where: { $0.id == config.id }) {
            settingsStore.connections[index] = config
        } else {
            settingsStore.connections.append(config)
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
