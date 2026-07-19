import Foundation
import Combine

/// Persists app settings + connections as JSON in UserDefaults.
@MainActor
final class SettingsStore: ObservableObject {
    private static let settingsKey = "app.settings.v1"
    private static let connectionsKey = "app.connections.v1"

    @Published var settings: AppSettings {
        didSet { persist(settings, key: Self.settingsKey) }
    }
    @Published var connections: [ConnectionConfig] {
        didSet { persist(connections, key: Self.connectionsKey) }
    }

    var enabledConnections: [ConnectionConfig] {
        connections.filter { $0.enabled && $0.isValid }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.settings = Self.load(AppSettings.self, key: Self.settingsKey, defaults: defaults) ?? AppSettings()
        self.connections = Self.load([ConnectionConfig].self, key: Self.connectionsKey, defaults: defaults) ?? []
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
}
