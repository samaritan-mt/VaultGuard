import Foundation
import UserNotifications
import os.log

private let log = OSLog(subsystem: "com.vaultguard", category: "VaultManager")

// MARK: - VaultError

enum VaultError: Error, LocalizedError {
    case biometricFailed(BiometricAuth.AuthError)
    case passphraseGenerationFailed(Error)
    case keychainError(KeychainHelper.KeychainError)
    case hdiutilFailed(String)
    case wrongKey
    case bundleExists(String)
    /// The message is shown to the user as it is.
    case failed(String)
    case cancelled
    case integrityCheckFailed(String)
    case secureDeletionFailed(String)
    case folderNotFound
    case sparsebundleNotFound
    case alreadyMounted
    case notMounted
    case permissionDenied(String)

    var errorDescription: String? {
        switch self {
        case .biometricFailed(let e): return e.localizedDescription
        case .passphraseGenerationFailed(let e): return "Passphrase generation failed: \(e)"
        case .keychainError(let e): return e.localizedDescription
        case .hdiutilFailed(let msg): return "hdiutil error: \(msg)"
        case .wrongKey: return "This key does not open the vault, or the vault file is damaged."
        case .bundleExists(let path): return "There is already an item at \(path). Move or rename it, then lock the folder again."
        case .failed(let msg): return msg
        case .cancelled: return "Cancelled. Nothing was changed."
        case .integrityCheckFailed(let msg): return "Integrity check failed: \(msg)"
        case .secureDeletionFailed(let msg): return msg
        case .folderNotFound: return "The source folder could not be found."
        case .sparsebundleNotFound: return "The vault file could not be found. If it is on another disk, connect that disk. If you deleted it, choose \"Remove from List\"."
        case .alreadyMounted: return "The vault is already unlocked. Please lock it first."
        case .notMounted: return "The vault is not currently mounted. Please unlock it first."
        case .permissionDenied(let msg): return "Permission check failed: \(msg)"
        }
    }
}

// MARK: - VaultManager

/// Runs every vault operation, one at a time, on a private queue. All completions arrive on the main queue.
final class VaultManager {
    static let shared = VaultManager()
    private let queue = DispatchQueue(label: "com.vaultguard.vaultmanager", qos: .userInitiated)
    private let fm = FileManager.default

    private init() {}

    /// Runs `work` on the queue and delivers its result on main.
    private func perform<T>(
        _ completion: @escaping (Result<T, VaultError>) -> Void,
        _ work: @escaping () throws -> T
    ) {
        queue.async {
            let result: Result<T, VaultError>
            do { result = .success(try work()) } catch {
                result = .failure(error as? VaultError ?? .failed(error.localizedDescription))
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    /// Authenticates, fetches the vault's passphrase, and runs `work` with it on the queue.
    private func withPassphrase<T>(
        of vault: VaultEntry,
        reason: String,
        _ completion: @escaping (Result<T, VaultError>) -> Void,
        _ work: @escaping ([UInt8]) throws -> T
    ) {
        BiometricAuth.authenticate(reason: reason) { authResult in
            self.perform(completion) {
                let context = try authResult.mapError(VaultError.biometricFailed).get()
                var passphrase = try KeychainHelper.retrieve(for: vault.id, context: context, reason: reason)
                    .mapError(VaultError.keychainError).get()
                defer { KeychainHelper.secureZero(&passphrase) }
                return try work(passphrase)
            }
        }
    }

    // MARK: - Lock (first-time or re-lock)

    /// `confirmRecoveryKey` is called off the main thread, before anything is touched, and may block until
    /// the user answers. It is not called when the folder is a vault that is currently unlocked.
    func lock(
        folderPath: String,
        confirmRecoveryKey: @escaping (String) -> Bool,
        progress: ((Double, String) -> Void)? = nil,
        completion: @escaping (Result<VaultEntry, VaultError>) -> Void
    ) {
        perform(completion) {
            let folderURL = URL(fileURLWithPath: folderPath).standardized
            guard self.fm.fileExists(atPath: folderURL.path) else { throw VaultError.folderNotFound }

            if let existing = VaultRegistry.shared.vault(forPath: folderURL.path) {
                guard SparsebundleEngine.isMountPoint(existing.originalFolderPath) else {
                    guard let bundle = existing.bundlePath, FileTree.info(bundle) != nil else {
                        throw VaultError.sparsebundleNotFound
                    }
                    throw VaultError.failed(folderURL.path == existing.originalFolderPath
                        ? "A locked vault named \"\(existing.name)\" already belongs to this folder. Restore the vault to merge it with these files, or move them elsewhere first."
                        : "\"\(existing.name)\" is already locked.")
                }
                try self.reLock(vault: existing)
                return VaultRegistry.shared.vault(for: existing.id) ?? existing
            }

            progress?(0.01, "Checking permissions...")
            try self.checkCanLock(folderURL)
            return try self.firstLock(folderURL: folderURL, confirmRecoveryKey: confirmRecoveryKey, progress: progress)
        }
    }

    /// Refuses, before anything is touched, every folder that could not be copied completely and deleted safely.
    private func checkCanLock(_ url: URL) throws {
        let path = url.path
        guard FileTree.info(path + ".vaultguard") == nil else { throw VaultError.bundleExists(path + ".vaultguard") }
        guard VaultRegistry.shared.isReadable else {
            throw VaultError.failed("VaultGuard's list of vaults cannot be read, so a new vault could not be saved. Nothing was changed.")
        }
        guard let root = FileTree.info(path), root.st_mode & S_IFMT == S_IFDIR else {
            throw VaultError.failed("\"\(url.lastPathComponent)\" is not a folder.")
        }
        guard !SparsebundleEngine.isMountPoint(path) else {
            throw VaultError.failed("\"\(url.lastPathComponent)\" is a mounted disk, not a folder.")
        }
        guard !SparsebundleEngine.ignoresOwnership(volumeOf: path) else {
            throw VaultError.failed("macOS could not unlock a vault on this disk, because the disk ignores ownership. Select the disk in Finder, choose Get Info and turn off \"Ignore ownership on this volume\", or move the folder to your Mac's own disk first.")
        }
        for name in ["Keychains", "Preferences", "Application Support/com.vaultguard"] {
            let needed = NSHomeDirectory() + "/Library/" + name
            guard !FileTree.isInside(needed, path), !FileTree.isInside(path, needed) else {
                throw VaultError.failed("\"\(url.lastPathComponent)\" holds data that macOS or VaultGuard needs to open your vaults, so it cannot be locked.")
            }
        }
        for vault in VaultRegistry.shared.vaults where SparsebundleEngine.isMountPoint(vault.originalFolderPath) {
            // Closing the outer vault would cut off the inner one while it is in use.
            if FileTree.info(vault.originalFolderPath)?.st_dev == root.st_dev {
                throw VaultError.failed("This folder is inside the unlocked vault \"\(vault.name)\", so it is protected as soon as you lock that vault.")
            }
        }
        guard access(url.deletingLastPathComponent().path, W_OK) == 0 else {
            throw VaultError.permissionDenied("The vault cannot be created next to this folder, because its parent folder is not writable.")
        }

        let currentUID = getuid()
        do {
            try FileTree.walk(path) { item in
                guard item.phase != .leaveDirectory else { return }
                let name = URL(fileURLWithPath: item.path).lastPathComponent
                let info = item.info
                if SparsebundleEngine.volumeRootNames.contains(item.relativePath) {
                    throw VaultError.failed("The folder contains \"\(name)\", a hidden item reserved by macOS. Remove it first.")
                }
                if info.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND) != 0 {
                    throw VaultError.permissionDenied("The item '\(name)' is locked (immutable). Please unlock it in Finder (Get Info -> uncheck Locked) before encrypting.")
                }
                if info.st_uid != currentUID {
                    throw VaultError.permissionDenied("You do not own '\(name)'. Please verify your ownership and permissions before encrypting.")
                }
                switch info.st_mode & S_IFMT {
                case S_IFDIR, S_IFLNK: break
                case S_IFREG:
                    if access(item.path, R_OK) != 0 {
                        throw VaultError.permissionDenied("'\(name)' cannot be read.")
                    }
                default:
                    throw VaultError.failed("'\(name)' is a special file (such as a socket or pipe) and cannot be stored in a vault.")
                }
            }
        } catch let error as VaultError {
            throw error
        } catch {
            throw VaultError.permissionDenied(error.localizedDescription)
        }
    }

    // MARK: - First-time lock

    /**
     * The order is what keeps the files safe: key confirmed and stored, vault built and verified, vault
     * registered, and only then originals deleted. Before the deletion every failure undoes everything;
     * from the deletion on, the vault, its key and its registry entry are never removed.
     */
    private func firstLock(
        folderURL: URL,
        confirmRecoveryKey: (String) -> Bool,
        progress: ((Double, String) -> Void)?
    ) throws -> VaultEntry {
        let bundlePath = folderURL.path + ".vaultguard"
        var passphrase = try KeychainHelper.generatePassphrase()
            .mapError(VaultError.passphraseGenerationFailed).get()
        defer { KeychainHelper.secureZero(&passphrase) }
        guard confirmRecoveryKey(String(decoding: passphrase, as: UTF8.self)) else { throw VaultError.cancelled }
        // The question can stay open for minutes; the folder may have changed since.
        try checkCanLock(folderURL)

        let entry = VaultEntry(
            name: folderURL.lastPathComponent, bundlePath: bundlePath, originalFolderPath: folderURL.path)
        do {
            try KeychainHelper.store(passphrase: passphrase, for: entry.id).mapError(VaultError.keychainError).get()
            interruptedLocks.append(entry)
            try SparsebundleEngine.createVault(
                from: folderURL, bundlePath: bundlePath, vaultID: entry.id,
                passphrase: passphrase, progress: progress).get()
            guard VaultRegistry.shared.register(entry) else {
                try? fm.removeItem(atPath: bundlePath)
                throw VaultError.failed("The new vault could not be saved to VaultGuard's list. Your folder was not changed.")
            }
        } catch {
            KeychainHelper.delete(for: entry.id)
            if cleanUp(entry) { interruptedLocks.removeAll { $0.id == entry.id } }
            throw error
        }
        os_log(.info, log: log, "Sparsebundle vault registered: %{public}@", entry.id.uuidString)

        progress?(0.85, "Securing originals…")
        let deletion = SecureDelete.deleteDirectory(at: folderURL)
        if (try? deletion.get()) != nil || cleanUp(entry) { interruptedLocks.removeAll { $0.id == entry.id } }

        // macOS does not let anyone remove folders such as Documents; emptied is good enough.
        let isEmptied = (try? fm.contentsOfDirectory(atPath: folderURL.path).isEmpty) == true
        if case .failure(let e) = deletion, !isEmptied {
            throw VaultError.secureDeletionFailed(
                "Your files are safely encrypted in \(bundlePath), but some unencrypted originals could not be removed "
                + "and are still in \(folderURL.path). Check that folder and delete it yourself. (\(e.localizedDescription))")
        }
        progress?(1.0, "Done")
        postNotification(title: "Vault Created", body: "\(entry.name) is now encrypted.")
        return entry
    }

    /// Undoes what a stopped lock left on disk, except a finished vault. False when something could not be
    /// reached, for example because the disk was unplugged: then it has to be tried again later.
    private func cleanUp(_ entry: VaultEntry) -> Bool {
        guard let bundlePath = entry.bundlePath else { return true }
        let partialGone = SparsebundleEngine.removePartialVault(bundlePath: bundlePath, vaultID: entry.id)
        let source = entry.originalFolderPath
        guard FileTree.info(source) != nil else {
            // No originals is only right when the finished vault is there instead.
            return partialGone && FileTree.info(bundlePath) != nil
        }
        // Mounted there means the vault is unlocked and the originals are long gone.
        return SparsebundleEngine.isMountPoint(source)
            || (SparsebundleEngine.setImmutableRecursive(false, at: URL(fileURLWithPath: source)) && partialGone)
    }

    // MARK: - Re-lock

    func lock(vault: VaultEntry, completion: @escaping (Result<Void, VaultError>) -> Void) {
        perform(completion) { try self.reLock(vault: vault) }
    }

    private func reLock(vault: VaultEntry) throws {
        let wasMounted = SparsebundleEngine.isMountPoint(vault.originalFolderPath)
        try SparsebundleEngine.unmount(vault: vault).get()
        VaultRegistry.shared.update(id: vault.id, state: .locked)
        if wasMounted { postNotification(title: "Vault Locked", body: "\(vault.name) has been locked.") }
    }

    // MARK: - Unlock (mount vault in place, keep .vaultguard)

    func unlock(vault: VaultEntry, completion: @escaping (Result<Void, VaultError>) -> Void) {
        withPassphrase(of: vault, reason: "Unlock \(vault.name)", completion) { passphrase in
            try self.doUnlock(vault: vault, passphrase: passphrase)
        }
    }

    /// Opens the vault with the key the user wrote down, for when Touch ID or the Keychain item is gone.
    func unlock(vault: VaultEntry, recoveryKey: String, completion: @escaping (Result<Void, VaultError>) -> Void) {
        perform(completion) {
            var passphrase = KeychainHelper.normalizeRecoveryKey(recoveryKey)
            defer { KeychainHelper.secureZero(&passphrase) }
            try self.doUnlock(vault: vault, passphrase: passphrase)
            if !KeychainHelper.isStored(for: vault.id),
               case .failure(let e) = KeychainHelper.store(passphrase: passphrase, for: vault.id) {
                os_log(.error, log: log, "Could not save the recovered key: %{public}@", e.localizedDescription)
            }
        }
    }

    private func doUnlock(vault: VaultEntry, passphrase: [UInt8]) throws {
        do {
            try SparsebundleEngine.mount(vault: vault, passphrase: passphrase).get()
        } catch VaultError.alreadyMounted {
            VaultRegistry.shared.update(id: vault.id, state: .unlocked)
            throw VaultError.alreadyMounted
        }
        VaultRegistry.shared.update(id: vault.id, state: .unlocked)
        postNotification(title: "Vault Unlocked", body: "\(vault.name) is now accessible.")
    }

    // MARK: - Forget

    /// Takes a vault whose file the user deleted off the list. The key stays in the Keychain, in case the
    /// file turns up again in a backup.
    func forget(vault: VaultEntry, completion: @escaping (Result<Void, VaultError>) -> Void) {
        perform(completion) {
            if let bundlePath = vault.bundlePath {
                guard FileTree.info(bundlePath) == nil else {
                    throw VaultError.failed("The vault file still exists at \(bundlePath). Restore the vault instead.")
                }
                guard self.fm.fileExists(atPath: URL(fileURLWithPath: bundlePath).deletingLastPathComponent().path) else {
                    throw VaultError.failed("The place where \"\(vault.name)\" is stored cannot be reached. Connect its disk first.")
                }
            }
            guard !SparsebundleEngine.isMountPoint(vault.originalFolderPath),
                  !SparsebundleEngine.isMountPoint(SparsebundleEngine.restoreMountPoint(for: vault.id)) else {
                throw VaultError.alreadyMounted
            }
            VaultRegistry.shared.remove(id: vault.id)
        }
    }

    // MARK: - Recovery key

    func recoveryKey(for vault: VaultEntry, completion: @escaping (Result<String, VaultError>) -> Void) {
        withPassphrase(of: vault, reason: "Show the recovery key of \(vault.name)", completion) { passphrase in
            String(decoding: passphrase, as: UTF8.self)
        }
    }

    // MARK: - Restore (decrypt vault → original folder, deletes vault permanently)

    /**
     * Decrypts a vault back into a regular folder.
     * Mounts the sparsebundle to a private location, copies and compares every file, unmounts,
     * and only then deletes the .vaultguard bundle, its key and its registry entry.
     */
    func restore(vault: VaultEntry, completion: @escaping (Result<Void, VaultError>) -> Void) {
        withPassphrase(of: vault, reason: "Restore \(vault.name)", completion) { passphrase in
            try self.doRestore(vault: vault, passphrase: passphrase)
        }
    }

    private func doRestore(vault: VaultEntry, passphrase: [UInt8]) throws {
        guard let bundlePath = vault.bundlePath, fm.fileExists(atPath: bundlePath) else {
            throw VaultError.sparsebundleNotFound
        }
        let destination = vault.originalFolderPath
        guard !SparsebundleEngine.isMountPoint(destination) else { throw VaultError.alreadyMounted }
        if let info = FileTree.info(destination), info.st_mode & S_IFMT != S_IFDIR {
            throw VaultError.failed("There is a file at \(destination), where the folder should go. Move or rename it, then restore again.")
        }

        try SparsebundleEngine.detachInterruptedRestore(of: vault.id)
        let mountPoint = SparsebundleEngine.restoreMountPoint(for: vault.id)
        SparsebundleEngine.createPrivateMountDir(at: mountPoint)
        defer { rmdir(mountPoint) }
        try SparsebundleEngine.hdiutilAttach(bundlePath: bundlePath, mountPoint: mountPoint, passphrase: passphrase).get()

        var renamed = 0
        do {
            let mounted = URL(fileURLWithPath: mountPoint), target = URL(fileURLWithPath: destination)
            renamed = try mergeRestore(from: mounted, into: target)
            // Files thrown away while the vault was unlocked are in its own Trash, which goes with the vault.
            let trash = mounted.appendingPathComponent(".Trashes/\(getuid())")
            if FileTree.info(trash.path) == nil {
                guard errno == ENOENT else { throw FileTree.posixError(trash.path) }
            } else if try !fm.contentsOfDirectory(atPath: trash.path).isEmpty {
                try mergeRestore(from: trash, into: target.appendingPathComponent("Trash (from vault)"))
            }
        } catch {
            SparsebundleEngine.hdiutilDetach(mountPoint: mountPoint)
            throw VaultError.failed("Restore copy failed, and your vault is unchanged: \(error.localizedDescription)")
        }

        try SparsebundleEngine.hdiutilDetach(mountPoint: mountPoint).get()
        SparsebundleEngine.flushVolume(containing: destination)

        do {
            try fm.removeItem(atPath: bundlePath)
        } catch {
            os_log(.error, log: log, "doRestore: bundle deletion failed: %{public}@", error.localizedDescription)
            throw VaultError.failed(
                "Files restored successfully, but the vault bundle could not be deleted. " +
                "You can remove it manually at: \(bundlePath)"
            )
        }

        KeychainHelper.delete(for: vault.id)
        VaultRegistry.shared.remove(id: vault.id)

        let conflicts = renamed == 0 ? "" :
            " \(renamed) item(s) differed from files already there; the vault's copies are named \"(from vault)\"."
        postNotification(title: "Folder Restored", body: "\(vault.name) has been decrypted and restored.\(conflicts)")
        os_log(.info, log: log, "Vault restored: %{public}@", vault.id.uuidString)
    }

    /// Merges `src` into `dest` without ever replacing anything there: an item that differs is added under
    /// a "(from vault)" name. Every file is compared after copying. Returns the number of items renamed.
    @discardableResult
    func mergeRestore(from src: URL, into dest: URL) throws -> Int {
        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        var renamed = 0
        try merge(src.path, into: dest.path, isRoot: true, renamed: &renamed)
        return renamed
    }

    private func merge(_ source: String, into destination: String, isRoot: Bool, renamed: inout Int) throws {
        guard let info = FileTree.info(source) else { throw FileTree.posixError(source) }
        // Left by programs that ran inside the open vault; they hold no data and cannot be copied.
        if [S_IFSOCK, S_IFIFO].contains(info.st_mode & S_IFMT) { return }
        let isDirectory = info.st_mode & S_IFMT == S_IFDIR

        var target = destination
        var attempt = 0
        while FileTree.info(target) != nil {
            if try FileTree.sameItem(source, target) {
                if isDirectory { break }
                return
            }
            attempt += 1
            target = Self.fromVaultName(destination, isDirectory: isDirectory, attempt: attempt)
        }
        if attempt > 0 { renamed += 1 }

        guard isDirectory else {
            // The real name appears only once the copy is complete, so a crash cannot leave half a file there.
            let temporary = (target as NSString).deletingLastPathComponent + "/" + Self.temporaryPrefix + UUID().uuidString
            defer { unlink(temporary) }
            try FileTree.copyItem(from: source, to: temporary)
            guard try FileTree.sameItem(source, temporary) else {
                throw VaultError.integrityCheckFailed("\(target) differs from the copy in the vault.")
            }
            try FileTree.renameWithoutReplacing(temporary, to: target)
            return
        }

        if FileTree.info(target) != nil {
            FileTree.setImmutable(false, target)
        } else if mkdir(target, 0o700) != 0 {
            throw FileTree.posixError(target)
        }
        for name in try fm.contentsOfDirectory(atPath: target) where name.hasPrefix(Self.temporaryPrefix) {
            unlink(target + "/" + name)
        }
        for name in try fm.contentsOfDirectory(atPath: source)
        where !(isRoot && SparsebundleEngine.volumeRootNames.contains(name)) {
            try merge(source + "/" + name, into: target + "/" + name, isRoot: false, renamed: &renamed)
        }
        try FileTree.copyAttributes(from: source, to: target)
    }

    private static let temporaryPrefix = ".vaultguard-restore-"

    private static func fromVaultName(_ path: String, isDirectory: Bool, attempt: Int) -> String {
        let suffix = attempt == 1 ? " (from vault)" : " (from vault \(attempt))"
        let ext = (path as NSString).pathExtension
        guard !isDirectory, !ext.isEmpty else { return path + suffix }
        return path.dropLast(ext.count + 1) + suffix + "." + ext
    }

    // MARK: - Crash recovery

    /// First-time locks that have started and not finished. What is still here at launch was interrupted.
    private var interruptedLocks: [VaultEntry] {
        get {
            AppDefaults.store.data(forKey: "interruptedLocks")
                .flatMap { try? JSONDecoder().decode([VaultEntry].self, from: $0) } ?? []
        }
        set {
            AppDefaults.store.set(try? JSONEncoder().encode(newValue), forKey: "interruptedLocks")
            AppDefaults.store.synchronize()
        }
    }

    /**
     * Call once at launch, after `VaultRegistry.load()`. Makes the originals writable again, removes the
     * partial bundle, and tells the UI. A finished bundle is never removed: its originals may already be
     * partly deleted, so if the registry lost it (power cut) it is registered again.
     */
    func recoverInterruptedLocks() {
        queue.async {
            for entry in self.interruptedLocks {
                guard let bundlePath = entry.bundlePath else { continue }
                // On an external disk that is not connected: try again at the next launch.
                let parent = URL(fileURLWithPath: bundlePath).deletingLastPathComponent().path
                guard self.fm.fileExists(atPath: parent) else { continue }

                os_log(.error, log: log, "Interrupted lock found: %{public}@", entry.id.uuidString)
                // A record that outlived its lock: the folder was locked again since, or its vault is open.
                // Neither may be registered twice, nor reported as a folder with leftover originals.
                let isReplaced = VaultRegistry.shared.vaults.contains { $0.id != entry.id && $0.bundlePath == bundlePath }
                let isOpen = SparsebundleEngine.isMountPoint(entry.originalFolderPath)
                let isClean = self.cleanUp(entry)
                if !isReplaced, FileTree.info(bundlePath) != nil, !VaultRegistry.shared.register(entry) { continue }
                guard isClean else { continue }

                self.interruptedLocks.removeAll { $0.id == entry.id }
                if isReplaced || isOpen { continue }
                DispatchQueue.main.async {
                    NotificationCenter.default.post(
                        name: .vaultLockInterrupted,
                        object: nil,
                        userInfo: ["sourcePath": entry.originalFolderPath]
                    )
                }
            }
        }
    }

    // MARK: - Notifications

    private func postNotification(title: String, body: String) {
        guard AppDefaults.store.bool(forKey: "showNotifications") else { return }
        let content = UNMutableNotificationContent()
        content.title = title; content.body = body; content.sound = .default
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }
}

// MARK: - Additional notification names

extension Notification.Name {
    static let vaultLockInterrupted = Notification.Name("com.vaultguard.lockInterrupted")
}
