import Foundation

/// Saves settings as JSON in UserDefaults (a separate suite in tests).
public final class SettingsStore<T: Codable> {
    private let defaults: UserDefaults
    private let key: String
    public init(defaults: UserDefaults = .standard, key: String) { self.defaults = defaults; self.key = key }
    public func load(_ fallback: T) -> T {
        guard let d = defaults.data(forKey: key), let v = try? JSONDecoder().decode(T.self, from: d) else { return fallback }
        return v
    }
    public func save(_ value: T) {
        if let d = try? JSONEncoder().encode(value) { defaults.set(d, forKey: key) }
    }
}

// Settings saved by an older version lack the fields added since: missing (or unreadable) fields get their default,
// so an update never throws the user's settings away.
extension KeyedDecodingContainer {
    func callAsFunction<T: Decodable>(_ key: Key, _ fallback: T) -> T {
        (try? decodeIfPresent(T.self, forKey: key)) ?? fallback
    }
}
