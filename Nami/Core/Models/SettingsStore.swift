import Foundation
import Combine

/// Persists ordinary app settings in UserDefaults and connection configuration
/// (which can contain stream keys and passwords) in the device-only Keychain.
@MainActor
final class SettingsStore: ObservableObject {
    private static let settingsKey = "app.settings.v1"
    private static let legacyConnectionsKey = "app.connections.v1"
    private static let connectionsService = "me.stageguard.Nami.connection-configurations.v1"
    private static let connectionsAccount = "connections"

    @Published var settings: AppSettings {
        didSet { persist(settings, key: Self.settingsKey) }
    }
    @Published var connections: [ConnectionConfig] {
        didSet { persistConnections() }
    }
    @Published private(set) var connectionStorageError: String?

    var enabledConnections: [ConnectionConfig] {
        connections.filter { $0.enabled && $0.isValid }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.settings = Self.load(AppSettings.self, key: Self.settingsKey, defaults: defaults) ?? AppSettings()

        let legacyConnections = Self.load(
            [ConnectionConfig].self,
            key: Self.legacyConnectionsKey,
            defaults: defaults)
        do {
            if let data = try KeychainDataStore.read(
                service: Self.connectionsService,
                account: Self.connectionsAccount) {
                self.connections = try JSONDecoder().decode([ConnectionConfig].self, from: data)
            } else if let legacyConnections {
                self.connections = legacyConnections
                let data = try JSONEncoder().encode(legacyConnections)
                try KeychainDataStore.save(
                    data,
                    service: Self.connectionsService,
                    account: Self.connectionsAccount)
                defaults.removeObject(forKey: Self.legacyConnectionsKey)
            } else {
                self.connections = []
            }
        } catch {
            // Preserve legacy data if migration fails so credentials are never
            // lost merely because Keychain access was temporarily unavailable.
            self.connections = legacyConnections ?? []
            self.connectionStorageError = error.localizedDescription
        }
    }

    private let defaults: UserDefaults

    private static func load<T: Decodable>(_ type: T.Type, key: String, defaults: UserDefaults) -> T? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private func persist<T: Encodable>(_ value: T, key: String) {
        if let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: key)
        }
    }

    private func persistConnections() {
        do {
            let data = try JSONEncoder().encode(connections)
            try KeychainDataStore.save(
                data,
                service: Self.connectionsService,
                account: Self.connectionsAccount)
            defaults.removeObject(forKey: Self.legacyConnectionsKey)
            connectionStorageError = nil
        } catch {
            connectionStorageError = error.localizedDescription
        }
    }

    func clearConnectionStorageError() {
        connectionStorageError = nil
    }
}
