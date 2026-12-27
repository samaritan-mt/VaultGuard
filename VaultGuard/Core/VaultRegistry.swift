import Foundation
import Security

// MARK: - VaultEngineType

enum VaultEngineType: String, Codable {
    case sparsebundle
}

// MARK: - VaultEntry

/// Codable model stored in the app's UserDefaults.
/// Does NOT store passphrases — those live exclusively in Keychain.
struct VaultEntry: Identifiable, Codable, Equatable {
    let id: UUID
    /// Human-readable name derived from the original folder name.
    var name: String
    /// Engine used to create this vault.
    var engineType: VaultEngineType
    /// Absolute path to the .vaultguard sparsebundle.
    var bundlePath: String?
    /// Original folder path — restored as the mount point on unlock.
    var originalFolderPath: String
    /// Last-known mount state; `VaultRegistry.load()` corrects it from what is really mounted.
    var state: VaultState

    init(
        id: UUID = UUID(),
        name: String,
        bundlePath: String,
        originalFolderPath: String,
        state: VaultState = .locked
    ) {
        self.id = id
        self.name = name
        self.engineType = .sparsebundle
        self.bundlePath = bundlePath
        self.originalFolderPath = originalFolderPath
        self.state = state
    }
}

enum VaultState: String, Codable {
    case locked
    case unlocked
}

// MARK: - Notification

extension Notification.Name {
    static let vaultRegistryDidChange = Notification.Name("com.vaultguard.registryDidChange")
}

// MARK: - VaultRegistry

/// Thread-safe vault list stored in AppDefaults.
final class VaultRegistry {
    static let shared = VaultRegistry()

    private let queue = DispatchQueue(label: "com.vaultguard.registry", attributes: .concurrent)
    private var _vaults: [VaultEntry] = []
    private var unreadable = false
    /// Entries this version cannot decode, kept as they are and written back on every save.
    private var foreignEntries: [Any] = []

    var vaults: [VaultEntry] {
        queue.sync { _vaults }
    }

    /// False when a stored vault list exists but is not a list at all. Nothing is saved then, so it survives.
    var isReadable: Bool {
        queue.sync { !unreadable }
    }

    private init() {}

    // MARK: - Persistence

    func load() {
        queue.sync(flags: .barrier) {
            guard let stored = AppDefaults.store.object(forKey: "vaultRegistry") else {
                unreadable = false
                foreignEntries = []
                _vaults = []
                return
            }
            guard let data = stored as? Data,
                  let raw = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
                unreadable = true
                return
            }
            var decoded: [VaultEntry] = []
            foreignEntries = []
            for entry in raw {
                // Wrapped in an array, because JSONSerialization rejects bare values.
                if let data = try? JSONSerialization.data(withJSONObject: [entry]),
                   let vault = try? JSONDecoder().decode([VaultEntry].self, from: data) {
                    decoded += vault
                } else {
                    foreignEntries.append(entry)
                }
            }
            for i in decoded.indices {
                decoded[i].state = SparsebundleEngine.isMountPoint(decoded[i].originalFolderPath) ? .unlocked : .locked
            }
            unreadable = false
            _vaults = decoded
        }
    }

    private func save() -> Bool {
        guard !unreadable, let encoded = try? JSONEncoder().encode(_vaults),
              let known = try? JSONSerialization.jsonObject(with: encoded) as? [Any],
              let data = try? JSONSerialization.data(withJSONObject: known + foreignEntries) else { return false }
        AppDefaults.store.set(data, forKey: "vaultRegistry")
        AppDefaults.store.synchronize()
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .vaultRegistryDidChange, object: nil)
        }
        return AppDefaults.store.data(forKey: "vaultRegistry") == data
    }

    // MARK: - CRUD

    /// Returns only once the entry is saved; false means it could not be, and it is not kept in memory either.
    @discardableResult
    func register(_ vault: VaultEntry) -> Bool {
        queue.sync(flags: .barrier) {
            guard !_vaults.contains(where: { $0.id == vault.id }) else { return true }
            _vaults.append(vault)
            guard save() else {
                _vaults.removeLast()
                return false
            }
            return true
        }
    }

    func remove(id: UUID) {
        queue.sync(flags: .barrier) {
            self._vaults.removeAll { $0.id == id }
            _ = self.save()
        }
    }

    func update(id: UUID, state: VaultState) {
        queue.sync(flags: .barrier) {
            guard let idx = self._vaults.firstIndex(where: { $0.id == id }) else { return }
            self._vaults[idx].state = state
            _ = self.save()
        }
    }

    func vault(for id: UUID) -> VaultEntry? {
        queue.sync { _vaults.first { $0.id == id } }
    }

    /// Find a vault that owns the given path (by bundle path or original folder path).
    func vault(forPath path: String) -> VaultEntry? {
        queue.sync {
            _vaults.first {
                $0.bundlePath == path ||
                $0.originalFolderPath == path ||
                path.hasPrefix(($0.bundlePath ?? "____") + "/")
            }
        }
    }
}

// MARK: - AppDefaults

enum AppDefaults {
    static let store = UserDefaults.standard
    private static let settings: [String: Any] = [
        "autoLockInterval": 15,
        "autoLockOnSleep": true,
        "autoLockOnScreenSaver": true,
        "showNotifications": true
    ]

    static func registerDefaults() {
        store.register(defaults: settings)
    }

    /// Copies the vault list and settings of versions that kept them in the App Group. The old data stays.
    static func migrateFromAppGroup() {
        let group = "group.com.vaultguard.shared"
        // Touching the group container without the entitlement would make macOS show a privacy prompt.
        guard store.object(forKey: "vaultRegistry") == nil,
              let task = SecTaskCreateFromSelf(nil),
              let groups = SecTaskCopyValueForEntitlement(
                  task, "com.apple.security.application-groups" as CFString, nil) as? [String],
              groups.contains(group) else { return }
        // UserDefaults would also answer with the registered defaults; only saved values count here.
        func saved(_ key: String, in domain: CFString) -> CFPropertyList? {
            CFPreferencesCopyValue(key as CFString, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        }
        for key in ["vaultRegistry"] + settings.keys where saved(key, in: kCFPreferencesCurrentApplication) == nil {
            if let value = saved(key, in: group as CFString) { store.set(value, forKey: key) }
        }
    }
}
