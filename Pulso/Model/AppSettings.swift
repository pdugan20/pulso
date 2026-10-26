import Foundation
import Observation
import CryptoKit

enum SettingsKeys {
    static let endpoint = "server.endpoint"
    static let enabledTypes = "types.enabled"
    static let tokenAccount = "server-token"
    static let outboxSequence = "outbox.seq"
    /// True from the moment a full re-import is requested until a sync pass
    /// covers every enabled type without error. While set, the /latest
    /// catch-up shortcut is disabled so the re-import cannot be defeated by
    /// an interleaved or resumed pass.
    static let reimportPending = "sync.reimportPending"
    /// The build-time default endpoint and token last applied, so a rebuilt
    /// app can point an existing install at a new server.
    static let seededEndpoint = "server.seededEndpoint"
    static let seededTokenDigest = "server.seededTokenDigest"
    /// The server the persisted anchors were built against.
    static let anchorsEndpoint = "sync.anchorsEndpoint"
}

/// User configuration. The @Observable instance drives the UI; the static
/// accessors read the same storage (UserDefaults / Keychain, both
/// thread-safe) so background actors never touch the UI object.
@Observable
@MainActor
final class AppSettings {
    var endpoint: String {
        didSet { UserDefaults.standard.set(endpoint, forKey: SettingsKeys.endpoint) }
    }

    var token: String {
        didSet { Keychain.set(token.isEmpty ? nil : token, for: SettingsKeys.tokenAccount) }
    }

    private var enabled: [String: Bool] {
        didSet { UserDefaults.standard.set(enabled, forKey: SettingsKeys.enabledTypes) }
    }

    init() {
        Self.applyBuildDefaults()
        endpoint = UserDefaults.standard.string(forKey: SettingsKeys.endpoint) ?? ""
        token = Keychain.string(for: SettingsKeys.tokenAccount) ?? ""
        enabled = Self.storedEnabled()
    }

    func isEnabled(_ key: String) -> Bool { enabled[key] ?? TypeRegistry.enabledByDefault.contains(key) }
    func setEnabled(_ key: String, _ value: Bool) { enabled[key] = value }

    var baseURL: URL? { Self.baseURL(from: endpoint) }
    var healthURL: URL? { baseURL.flatMap { URL(string: $0.absoluteString + "/health") } }

    // MARK: - Shared parsing / thread-safe accessors

    /// Applies PULSO_DEFAULT_ENDPOINT / PULSO_DEFAULT_TOKEN from the build
    /// (Info.plist) when they differ from the values last applied. Empty in
    /// normal builds; a personal build can carry its server so the phone
    /// needs no typing. Edits made in Settings stick until the build's
    /// defaults change.
    nonisolated static func applyBuildDefaults(bundle: Bundle = .main, defaults: UserDefaults = .standard) {
        let info = bundle.infoDictionary ?? [:]
        if let endpoint = info["PulsoDefaultEndpoint"] as? String, !endpoint.isEmpty,
           defaults.string(forKey: SettingsKeys.seededEndpoint) != endpoint {
            defaults.set(endpoint, forKey: SettingsKeys.endpoint)
            defaults.set(endpoint, forKey: SettingsKeys.seededEndpoint)
        }
        if let token = info["PulsoDefaultToken"] as? String, !token.isEmpty {
            let digest = SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
            if defaults.string(forKey: SettingsKeys.seededTokenDigest) != digest {
                Keychain.set(token, for: SettingsKeys.tokenAccount)
                defaults.set(digest, forKey: SettingsKeys.seededTokenDigest)
            }
        }
    }

    nonisolated static func baseURL(from raw: String) -> URL? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if !s.contains("://") { s = "http://" + s }
        while s.hasSuffix("/") { s.removeLast() }
        guard let url = URL(string: s), url.host() != nil else { return nil }
        return url
    }

    /// Where to POST, resolved at send time. nil = not configured yet.
    nonisolated static func currentTarget() -> (url: URL, token: String?)? {
        guard let base = currentBase(),
              let url = URL(string: base.url.absoluteString + "/ingest") else { return nil }
        return (url, base.token)
    }

    nonisolated static func currentBase() -> (url: URL, token: String?)? {
        let raw = UserDefaults.standard.string(forKey: SettingsKeys.endpoint) ?? ""
        guard let base = baseURL(from: raw) else { return nil }
        return (base, Keychain.string(for: SettingsKeys.tokenAccount))
    }

    nonisolated static func currentEnabled(_ key: String) -> Bool {
        storedEnabled()[key] ?? TypeRegistry.enabledByDefault.contains(key)
    }

    nonisolated static func currentEnabledTypes() -> [SyncedType] {
        TypeRegistry.all.filter { currentEnabled($0.key) }
    }

    nonisolated private static func storedEnabled() -> [String: Bool] {
        (UserDefaults.standard.dictionary(forKey: SettingsKeys.enabledTypes) ?? [:])
            .compactMapValues { $0 as? Bool }
    }
}
