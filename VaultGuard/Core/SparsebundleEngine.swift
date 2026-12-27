import Foundation
import os.log

private let log = OSLog(subsystem: "com.vaultguard", category: "SparsebundleEngine")

/**
 * Handles AES-256 APFS sparsebundles via hdiutil.
 *
 * Transaction safety:
 * - A vault is built under a hidden partial name and gets its real name only once its contents have been
 *   read back from the closed and reopened bundle and compared with the originals.
 * - Nothing here deletes originals; VaultManager does that after the vault is registered.
 */
final class SparsebundleEngine {

    private static let fm = FileManager.default

    /**
     * Private mount base — inside the user's Library, not world-readable /tmp.
     * Created with 0700 permissions so no other local process can enumerate mounted volumes.
     */
    static var mountBase: String {
        "\(NSHomeDirectory())/Library/Application Support/com.vaultguard/mounts"
    }

    static func restoreMountPoint(for vaultID: UUID) -> String {
        "\(mountBase)/restore-\(vaultID.uuidString)"
    }

    /// Names macOS itself creates at the top of a mounted volume.
    static let volumeRootNames: Set<String> = [
        ".fseventsd", ".Spotlight-V100", ".Trashes", ".TemporaryItems", ".DocumentRevisions-V100"
    ]

    // MARK: - Create

    /**
     * Builds and verifies an encrypted copy of `folderURL` at `bundlePath`, which must not exist.
     * On success the vault is detached and flushed to disk; the originals are untouched but still flagged
     * immutable, so nothing can change them before the caller deletes them.
     * On failure the originals are writable again and nothing is left behind.
     */
    static func createVault(
        from folderURL: URL,
        bundlePath: String,
        vaultID: UUID,
        passphrase: [UInt8],
        progress: ((Double, String) -> Void)?
    ) -> Result<Void, VaultError> {
        do {
            try buildVault(source: folderURL.path, bundlePath: bundlePath, vaultID: vaultID,
                           passphrase: passphrase, progress: progress)
            os_log(.info, log: log, "Sparsebundle vault created: %{public}@", vaultID.uuidString)
            return .success(())
        } catch {
            removePartialVault(bundlePath: bundlePath, vaultID: vaultID)
            setImmutableRecursive(false, at: folderURL)
            return .failure(error as? VaultError ?? .failed("Copy failed: \(error.localizedDescription)"))
        }
    }

    private static func buildVault(
        source: String,
        bundlePath: String,
        vaultID: UUID,
        passphrase: [UInt8],
        progress: ((Double, String) -> Void)?
    ) throws {
        guard FileTree.info(bundlePath) == nil else { throw VaultError.bundleExists(bundlePath) }

        setImmutableRecursive(true, at: URL(fileURLWithPath: source))
        let before = try snapshot(source)
        let totalBytes = before.values.reduce(0) { $0 + $1.size }

        progress?(0.05, "Creating encrypted container…")
        // The bundle only takes the space that is written, so the limit can be far above any real need.
        let sizeMB = max(1024 * 1024, totalBytes / (1024 * 1024) * 4)
        let partial = partialBundlePath(for: bundlePath, vaultID: vaultID)
        try hdiutilCreate(bundlePath: partial, sizeMB: sizeMB, passphrase: passphrase).get()

        let mountPoint = "\(mountBase)/\(vaultID.uuidString)"
        createPrivateMountDir(at: mountPoint)
        try attachOnce(bundlePath: partial, mountPoint: mountPoint, passphrase: passphrase).get()

        progress?(0.15, "Copying files…")
        var copied = 0
        try copyTree(from: source, to: mountPoint) { bytes in
            copied += bytes
            if totalBytes > 0 {
                progress?(0.15 + min(1, Double(copied) / Double(totalBytes)) * 0.65, "Copying files…")
            }
        }

        // Reopen before verifying: a write that failed while flushing (disk full) would otherwise go
        // unnoticed, because the check would read the file cache and not the bundle.
        progress?(0.80, "Verifying integrity…")
        try hdiutilDetach(mountPoint: mountPoint).get()
        try attachOnce(bundlePath: partial, mountPoint: mountPoint, passphrase: passphrase).get()
        try verifyIntegrity(source: source, copy: mountPoint)
        try hdiutilDetach(mountPoint: mountPoint).get()
        rmdir(mountPoint)

        guard try snapshot(source) == before else {
            throw VaultError.failed("The folder changed while it was being locked. Nothing was removed. Close apps that use it and try again.")
        }
        try fm.moveItem(atPath: partial, toPath: bundlePath)
        flushVolume(containing: bundlePath)
    }

    static func partialBundlePath(for bundlePath: String, vaultID: UUID) -> String {
        URL(fileURLWithPath: bundlePath).deletingLastPathComponent()
            .appendingPathComponent(".vaultguard-\(vaultID.uuidString).sparsebundle").path
    }

    /// Removes what an unfinished `createVault` leaves behind. Never touches a finished vault.
    /// Returns whether nothing is left.
    @discardableResult
    static func removePartialVault(bundlePath: String, vaultID: UUID) -> Bool {
        let mountPoint = "\(mountBase)/\(vaultID.uuidString)"
        if isMountPoint(mountPoint) { hdiutilDetach(mountPoint: mountPoint) }
        rmdir(mountPoint)
        let partial = partialBundlePath(for: bundlePath, vaultID: vaultID)
        if FileTree.info(partial) != nil {
            do { try fm.removeItem(atPath: partial) } catch {
                os_log(.error, log: log, "Could not remove partial vault: %{public}@", error.localizedDescription)
            }
        }
        return FileTree.info(partial) == nil && !isMountPoint(mountPoint)
    }

    // MARK: - Mount / Unmount

    static func mount(vault: VaultEntry, passphrase: [UInt8]) -> Result<Void, VaultError> {
        guard let bundlePath = vault.bundlePath, fm.fileExists(atPath: bundlePath) else {
            return .failure(.sparsebundleNotFound)
        }
        let mountPoint = vault.originalFolderPath
        if isMountPoint(mountPoint) { return .failure(.alreadyMounted) }

        var created = false
        do {
            if let info = FileTree.info(mountPoint) {
                guard info.st_mode & S_IFMT == S_IFDIR,
                      try fm.contentsOfDirectory(atPath: mountPoint).allSatisfy({ $0 == ".DS_Store" }) else {
                    return .failure(.failed("There are already files at \(mountPoint), and unlocking \"\(vault.name)\" would hide them. Move or rename that item, then unlock again. Your vault is safe."))
                }
            } else {
                try fm.createDirectory(atPath: mountPoint, withIntermediateDirectories: true)
                created = true
            }
            guard !ignoresOwnership(volumeOf: mountPoint) else {
                throw VaultError.failed("macOS cannot open a vault in place on this disk, because the disk ignores ownership. Use Restore instead, or select the disk in Finder, choose Get Info, turn off \"Ignore ownership on this volume\" and unlock again.")
            }
            try detachInterruptedRestore(of: vault.id)
            try hdiutilAttach(bundlePath: bundlePath, mountPoint: mountPoint, passphrase: passphrase).get()
            return .success(())
        } catch {
            if created { rmdir(mountPoint) }
            return .failure(error as? VaultError ?? .failed(error.localizedDescription))
        }
    }

    /// A vault that is not mounted (after a restart, or ejected by hand) is already locked.
    static func unmount(vault: VaultEntry) -> Result<Void, VaultError> {
        let mountPoint = vault.originalFolderPath
        guard isMountPoint(mountPoint) else {
            return vault.bundlePath.map(detachIfNotMounted) ?? .success(())
        }
        let result = hdiutilDetach(mountPoint: mountPoint)
        if case .success = result { rmdir(mountPoint) }
        return result
    }

    /// A crash during restore can leave the bundle open there, which blocks every other mount of it.
    static func detachInterruptedRestore(of vaultID: UUID) throws {
        let mountPoint = restoreMountPoint(for: vaultID)
        if isMountPoint(mountPoint) { try hdiutilDetach(mountPoint: mountPoint).get() }
        rmdir(mountPoint)
    }

    /// Asks the file system, not our records, whether a volume is mounted exactly at `path`.
    static func isMountPoint(_ path: String) -> Bool {
        var here = stat(), parent = stat()
        guard stat(path, &here) == 0, stat(path + "/..", &parent) == 0 else { return false }
        return here.st_dev != parent.st_dev
    }

    /// macOS lets only an administrator mount anything inside a disk that ignores ownership, which is
    /// the default for many external disks. A vault there can be restored but not unlocked in place.
    static func ignoresOwnership(volumeOf path: String) -> Bool {
        var info = statfs()
        return statfs(path, &info) == 0 && info.f_flags & UInt32(MNT_IGNORE_OWNERSHIP) != 0
    }

    // MARK: - hdiutil wrappers

    static func hdiutilCreate(bundlePath: String, sizeMB: Int, passphrase: [UInt8]) -> Result<Void, VaultError> {
        run([
            "create",
            "-size", "\(sizeMB)m",
            "-fs", "APFS",
            "-volname", "VaultGuard",
            "-encryption", "AES-256",
            "-stdinpass",
            "-type", "SPARSEBUNDLE",
            bundlePath
        ], passphrase: passphrase)
    }

    /// hdiutil's messages are translated and its exit code is always 1, so a wrong key cannot be told
    /// apart from a damaged bundle; everything else that can be checked is ruled out first.
    static func hdiutilAttach(bundlePath: String, mountPoint: String, passphrase: [UInt8]) -> Result<Void, VaultError> {
        guard fm.fileExists(atPath: bundlePath) else { return .failure(.sparsebundleNotFound) }
        if case .failure(let e) = detachIfNotMounted(bundlePath) { return .failure(e) }
        guard attachment(of: bundlePath) == nil else {
            return .failure(.failed("This vault is already open somewhere else on this Mac. Eject the disk named \"VaultGuard\" and try again."))
        }
        if case .success = attachOnce(bundlePath: bundlePath, mountPoint: mountPoint, passphrase: passphrase) {
            return .success(())
        }
        // Older versions created vaults with a trailing newline as part of the passphrase.
        var legacy = passphrase + [0x0a]
        defer { KeychainHelper.secureZero(&legacy) }
        return attachOnce(bundlePath: bundlePath, mountPoint: mountPoint, passphrase: legacy).mapError { _ in .wrongKey }
    }

    /// Unmounting by hand (Disk Utility, diskutil) leaves the decrypted image attached, which blocks reopening it.
    private static func detachIfNotMounted(_ bundlePath: String) -> Result<Void, VaultError> {
        guard let image = attachment(of: bundlePath), !image.isMounted else { return .success(()) }
        return run(["detach", image.device])
    }

    private static func attachment(of bundlePath: String) -> (device: String, isMounted: Bool)? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        proc.arguments = ["info", "-plist"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        guard (try? proc.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        let images = info?["images"] as? [[String: Any]] ?? []
        guard let image = images.first(where: {
            ($0["image-path"] as? String).map { FileTree.isSame($0, bundlePath) } ?? false
        }) else { return nil }
        let entities = image["system-entities"] as? [[String: Any]] ?? []
        // The whole disk has the shortest name; its partitions add a suffix.
        guard let device = entities.compactMap({ $0["dev-entry"] as? String }).min(by: { $0.count < $1.count }) else { return nil }
        return (device, entities.contains { $0["mount-point"] != nil })
    }

    /// Succeeds only when the volume is really mounted at `mountPoint`.
    private static func attachOnce(bundlePath: String, mountPoint: String, passphrase: [UInt8]) -> Result<Void, VaultError> {
        let result = run([
            "attach", bundlePath,
            "-stdinpass",
            "-mountpoint", mountPoint,
            "-nobrowse",
            "-noautoopen"
        ], passphrase: passphrase)
        if case .success = result, !isMountPoint(mountPoint) {
            return .failure(.hdiutilFailed("The vault did not open at \(mountPoint). It may already be open elsewhere."))
        }
        return result
    }

    @discardableResult
    static func hdiutilDetach(mountPoint: String) -> Result<Void, VaultError> {
        let result = run(["detach", mountPoint, "-force"])
        if case .success = result, isMountPoint(mountPoint) {
            return .failure(.hdiutilFailed("The volume is still mounted at \(mountPoint)."))
        }
        return result
    }

    // MARK: - Copy

    /// Copies the contents of `source` into the existing directory `destination`, and its attributes onto it.
    static func copyTree(from source: String, to destination: String, copiedBytes: (Int) -> Void) throws {
        try FileTree.walk(source) { item in
            let target = item.relativePath.isEmpty ? destination : destination + "/" + item.relativePath
            switch item.phase {
            case .enterDirectory:
                if !item.relativePath.isEmpty, mkdir(target, 0o700) != 0 { throw FileTree.posixError(target) }
            case .leaveDirectory:
                // Last, because adding children changes the dates and the mode may forbid writing.
                try FileTree.copyAttributes(from: item.path, to: target)
            case .entry:
                try FileTree.copyItem(from: item.path, to: target)
                copiedBytes(item.isRegular ? Int(item.info.st_size) : 0)
            }
        }
    }

    // MARK: - Integrity verification

    /// Every item of `source` must exist in `copy` with the same type, size, symlink target and contents.
    static func verifyIntegrity(source: String, copy: String) throws {
        try FileTree.walk(source) { item in
            guard item.phase != .leaveDirectory, !item.relativePath.isEmpty else { return }
            guard try FileTree.sameItem(item.path, copy + "/" + item.relativePath) else {
                throw VaultError.integrityCheckFailed("\"\(item.relativePath)\" is missing or different in the copy.")
            }
        }
    }

    private struct Stamp: Equatable {
        let inode: UInt64, type: UInt16, size: Int, seconds: Int, nanoseconds: Int
    }

    private static func snapshot(_ root: String) throws -> [String: Stamp] {
        var stamps: [String: Stamp] = [:]
        try FileTree.walk(root) { item in
            guard item.phase != .leaveDirectory else { return }
            stamps[item.relativePath] = Stamp(
                inode: item.info.st_ino, type: item.info.st_mode & S_IFMT,
                size: item.isRegular ? Int(item.info.st_size) : 0,
                seconds: item.info.st_mtimespec.tv_sec, nanoseconds: item.info.st_mtimespec.tv_nsec)
        }
        return stamps
    }

    // MARK: - Helpers

    /**
     * Sums the logical file size of all files under `url`, tracking inodes to avoid
     * double-counting hard-linked files (audit finding 2.3).
     *
     * Works on both files and directories:
     * - File URL → returns its `fileSizeKey` directly (fm.enumerator requires a directory).
     * - Directory URL → recursively enumerates all descendant files.
     */
    static func directorySize(at url: URL) -> Int {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }

        if !isDir.boolValue {
            return (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        }

        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .fileResourceIdentifierKey]
        ) else { return 0 }
        var total = 0
        var seenInodes = Set<AnyHashable>()
        for case let fileURL as URL in enumerator {
            guard let vals = try? fileURL.resourceValues(
                forKeys: [.fileSizeKey, .fileResourceIdentifierKey]
            ) else { continue }
            if let inode = vals.fileResourceIdentifier as? AnyHashable {
                guard seenInodes.insert(inode).inserted else { continue }
            }
            total += vals.fileSize ?? 0
        }
        return total
    }

    /**
     * Sets or clears the `UF_IMMUTABLE` (user-immutable) flag on `url` and every descendant.
     *
     * This closes the window between copying files and deleting the originals: any concurrent write or
     * deletion is rejected by the kernel. A process that already had a file open can still write to it;
     * `createVault` detects that by comparing the tree before and after.
     *
     * Symlinks are flagged themselves, never their targets. Files with several hard links are skipped,
     * because the flag would also lock the name outside the folder.
     *
     * Locking order: children first, then parent. Unlocking order: parent first, then children.
     *
     * Returns whether every item was reached and has the wanted flag.
     */
    @discardableResult
    static func setImmutableRecursive(_ immutable: Bool, at url: URL) -> Bool {
        var complete = true
        let directoryPhase: FileTree.Phase = immutable ? .leaveDirectory : .enterDirectory
        do {
            try FileTree.walk(url.path, onError: { _ in complete = false }) { item in
                guard item.phase == .entry || item.phase == directoryPhase else { return }
                guard !item.isRegular || item.info.st_nlink == 1 else { return }
                if !FileTree.setImmutable(immutable, item.path) { complete = false }
            }
        } catch {
            complete = false
        }
        return complete
    }

    /**
     * Creates a mount directory with restrictive 0700 permissions so no other
     * local process can enumerate or read the mounted plaintext (audit finding 1.2).
     */
    static func createPrivateMountDir(at path: String) {
        let url = URL(fileURLWithPath: path)
        let parent = url.deletingLastPathComponent()
        try? fm.createDirectory(at: parent, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: NSNumber(value: Int16(0o700))],
                               ofItemAtPath: parent.path)
        try? fm.createDirectory(at: url, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: NSNumber(value: Int16(0o700))],
                               ofItemAtPath: path)
    }

    /// Waits until everything written to that volume is on the disk, so that a power cut
    /// cannot lose the new copy after the old one has been deleted.
    static func flushVolume(containing path: String) {
        if sync_volume_np(path, SYNC_VOLUME_FULLSYNC | SYNC_VOLUME_WAIT) != 0 { sync() }
    }

    /**
     * Runs hdiutil. The passphrase goes to stdin exactly as given (hdiutil would make a trailing newline
     * part of it), so it never shows up in the argument list visible via `ps`.
     * The timeout only breaks a hang; closing or checking a very large vault can take many minutes.
     */
    private static func run(
        _ arguments: [String],
        passphrase: [UInt8]? = nil,
        timeout: TimeInterval = 3600
    ) -> Result<Void, VaultError> {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        proc.arguments = arguments
        if let passphrase {
            var data = Data(passphrase)
            let pipe = Pipe()
            proc.standardInput = pipe
            pipe.fileHandleForWriting.write(data)
            pipe.fileHandleForWriting.closeFile()
            data.resetBytes(in: 0..<data.count)
        }
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError  = errPipe
        let cmd = "hdiutil " + arguments.joined(separator: " ")
        let sem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in sem.signal() }
        do {
            try proc.run()
        } catch {
            return .failure(.hdiutilFailed("launch failed: \(error.localizedDescription)"))
        }
        if sem.wait(timeout: .now() + timeout) == .timedOut {
            proc.terminate()
            os_log(.error, log: log, "hdiutil timed out after %ds: %{private}@", Int(timeout), cmd)
            return .failure(.hdiutilFailed("Operation timed out after \(Int(timeout / 60)) minutes."))
        }
        guard proc.terminationStatus == 0 else {
            let out = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let err = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            // Deprecation warnings come first, the actual error last.
            let msg = String((err.split(separator: "\n").last ?? out.split(separator: "\n").last) ?? "")
            os_log(.error, log: log, "hdiutil failed (exit %d): %{public}@\ncmd: %{private}@", proc.terminationStatus, msg, cmd)
            return .failure(.hdiutilFailed(msg))
        }
        return .success(())
    }
}

// MARK: - FileTree

/// File operations on whole trees that never follow a symlink and never hide an error.
enum FileTree {

    enum Phase { case enterDirectory, leaveDirectory, entry }

    struct Item {
        let path: String
        /// Empty for the root itself.
        let relativePath: String
        let phase: Phase
        let info: stat

        var isRegular: Bool { info.st_mode & S_IFMT == S_IFREG }
    }

    /// Visits `root` and everything below it: directories before and after their contents, all else once.
    /// An item that cannot be read, or that belongs to another mounted disk, throws; with `onError` it is
    /// reported there and skipped.
    static func walk(_ root: String, onError: ((Error) -> Void)? = nil, _ visit: (Item) throws -> Void) throws {
        func fail(_ error: Error) throws {
            guard let onError else { throw error }
            onError(error)
        }
        guard let cRoot = strdup(root) else { throw posixError(root) }
        defer { free(cRoot) }
        var paths: [UnsafeMutablePointer<CChar>?] = [cRoot, nil]
        guard let tree = fts_open(&paths, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { throw posixError(root) }
        defer { fts_close(tree) }

        let prefix = strlen(cRoot) + 1
        var device: dev_t?
        while true {
            errno = 0
            guard let entry = fts_read(tree) else {
                if errno != 0 { throw posixError(root) }
                return
            }
            let cPath = entry.pointee.fts_path
            guard let cPath, let path = String(validatingUTF8: cPath) else {
                try fail(posixError(root, code: EILSEQ))
                continue
            }
            let phase: Phase
            switch Int32(entry.pointee.fts_info) {
            case FTS_D: phase = .enterDirectory
            case FTS_DP: phase = .leaveDirectory
            case FTS_DNR, FTS_ERR, FTS_NS, FTS_DC:
                try fail(posixError(path, code: entry.pointee.fts_errno))
                continue
            default: phase = .entry
            }
            guard let info = entry.pointee.fts_statp?.pointee else { throw posixError(path, code: EIO) }
            if device == nil { device = info.st_dev }
            guard info.st_dev == device else {
                if phase == .enterDirectory { fts_set(tree, entry, FTS_SKIP) }
                try fail(VaultError.failed("\"\((path as NSString).lastPathComponent)\" inside this folder is a mounted disk or an unlocked vault. Lock or eject it first."))
                continue
            }
            let relative = strlen(cPath) > prefix ? String(cString: cPath + prefix) : ""
            try autoreleasepool {
                try visit(Item(path: path, relativePath: relative, phase: phase, info: info))
            }
        }
    }

    /// The item itself, not what a symlink points to; nil when there is nothing at `path`.
    static func info(_ path: String) -> stat? {
        var info = stat()
        return lstat(path, &info) == 0 ? info : nil
    }

    @discardableResult
    static func setImmutable(_ immutable: Bool, _ path: String) -> Bool {
        guard let info = info(path) else { return false }
        let flag = UInt32(UF_IMMUTABLE)
        let flags = immutable ? info.st_flags | flag : info.st_flags & ~flag
        return flags == info.st_flags || lchflags(path, flags) == 0
    }

    /// Whether both paths lead to the same item, however they are spelled.
    static func isSame(_ a: String, _ b: String) -> Bool {
        var infoA = stat(), infoB = stat()
        guard stat(a, &infoA) == 0, stat(b, &infoB) == 0 else { return false }
        return infoA.st_dev == infoB.st_dev && infoA.st_ino == infoB.st_ino
    }

    /// Whether `path` is `ancestor` or lies below it. `path` itself need not exist.
    static func isInside(_ path: String, _ ancestor: String) -> Bool {
        var current = realpath(path, nil).map { pointer in
            defer { free(pointer) }
            return String(cString: pointer)
        } ?? path
        while true {
            if isSame(current, ancestor) { return true }
            if current == "/" || current.isEmpty { return false }
            current = (current as NSString).deletingLastPathComponent
        }
    }

    /// Copies one file or symlink with all its attributes; fails if `target` exists. The copy is never immutable.
    static func copyItem(from source: String, to target: String) throws {
        guard copyfile(source, target, nil, copyfile_flags_t(COPYFILE_ALL | COPYFILE_EXCL | COPYFILE_NOFOLLOW)) == 0 else {
            let code = errno
            let error = posixError(source, code: code)
            if code != EEXIST {
                setImmutable(false, target)
                unlink(target)
            }
            throw error
        }
        setImmutable(false, target)
    }

    static func renameWithoutReplacing(_ source: String, to target: String) throws {
        if renamex_np(source, target, UInt32(RENAME_EXCL)) == 0 { return }
        // Some file systems (FAT) lack the atomic form.
        guard errno == ENOTSUP, info(target) == nil, rename(source, target) == 0 else { throw posixError(target) }
    }

    /// Mode, dates, flags, ACL and extended attributes.
    static func copyAttributes(from source: String, to target: String) throws {
        guard copyfile(source, target, nil, copyfile_flags_t(COPYFILE_METADATA | COPYFILE_NOFOLLOW)) == 0 else {
            throw posixError(target)
        }
        setImmutable(false, target)
    }

    /// Same type and, for files and symlinks, same contents. For directories only the type counts.
    static func sameItem(_ a: String, _ b: String) throws -> Bool {
        guard let infoA = info(a) else { throw posixError(a) }
        guard let infoB = info(b), infoA.st_mode & S_IFMT == infoB.st_mode & S_IFMT else { return false }
        switch infoA.st_mode & S_IFMT {
        case S_IFDIR:
            return true
        case S_IFLNK:
            let fm = FileManager.default
            return try fm.destinationOfSymbolicLink(atPath: a) == fm.destinationOfSymbolicLink(atPath: b)
        case S_IFREG:
            guard infoA.st_size == infoB.st_size, try sameBytes(a, b) else { return false }
            let forkA = resourceForkSize(a), forkB = resourceForkSize(b)
            guard forkA == forkB else { return false }
            return try forkA == 0 || sameBytes(a + "/..namedfork/rsrc", b + "/..namedfork/rsrc")
        default:
            return false
        }
    }

    private static func resourceForkSize(_ path: String) -> Int {
        max(0, getxattr(path, "com.apple.ResourceFork", nil, 0, 0, XATTR_NOFOLLOW))
    }

    private static func sameBytes(_ a: String, _ b: String) throws -> Bool {
        let fdA = open(a, O_RDONLY)
        guard fdA >= 0 else { throw posixError(a) }
        defer { close(fdA) }
        let fdB = open(b, O_RDONLY)
        guard fdB >= 0 else { throw posixError(b) }
        defer { close(fdB) }

        var bufA = [UInt8](repeating: 0, count: 1 << 20)
        var bufB = bufA
        while true {
            let countA = try fill(&bufA, from: fdA, path: a)
            let countB = try fill(&bufB, from: fdB, path: b)
            guard countA == countB, memcmp(bufA, bufB, countA) == 0 else { return false }
            if countA < bufA.count { return true }
        }
    }

    private static func fill(_ buffer: inout [UInt8], from fd: Int32, path: String) throws -> Int {
        var filled = 0
        while filled < buffer.count {
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress! + filled, $0.count - filled) }
            if count < 0 {
                if errno == EINTR { continue }
                throw posixError(path)
            }
            if count == 0 { break }
            filled += count
        }
        return filled
    }

    static func posixError(_ path: String, code: Int32 = errno) -> Error {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [
            NSLocalizedDescriptionKey: "\(path): \(String(cString: strerror(code)))"
        ])
    }
}
