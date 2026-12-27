import Foundation
import Security
import os.log

private let log = OSLog(subsystem: "com.vaultguard", category: "SecureDelete")

/**
 * Best-effort secure deletion with honest SSD limitations.
 *
 * On SSD (all modern Macs), TRIM and wear-levelling mean the SSD controller
 * decides when/where to physically erase blocks. Overwrite passes may write to
 * different physical blocks. This is a known limitation documented to the user.
 */
enum SecureDelete {

    enum DeleteError: Error, LocalizedError {
        case removalFailed(Error)

        var errorDescription: String? {
            switch self {
            case .removalFailed(let e): return "Could not remove item: \(e.localizedDescription)"
            }
        }
    }

    /**
     * Overwrites and removes every item of a directory tree, one at a time. A name goes before its
     * contents are overwritten, so an interruption never leaves a garbled file behind. Carries on past an item it cannot remove and reports
     * the first such failure. Never follows symlinks.
     * Note: APFS snapshots on this volume may retain the original plaintext data.
     */
    @discardableResult
    static func deleteDirectory(at url: URL) -> Result<Void, DeleteError> {
        var firstError: Error?
        do {
            try FileTree.walk(url.path, onError: { firstError = firstError ?? $0 }) { item in
                switch item.phase {
                case .enterDirectory:
                    FileTree.setImmutable(false, item.path)
                    _ = chmod(item.path, item.info.st_mode & 0o7777 | 0o700)
                case .leaveDirectory:
                    if rmdir(item.path) != 0 { firstError = firstError ?? FileTree.posixError(item.path) }
                case .entry:
                    // Another name for the same file may live outside the folder: only this name may go.
                    let isOnlyName = item.isRegular && item.info.st_nlink == 1
                    if isOnlyName || !item.isRegular { FileTree.setImmutable(false, item.path) }
                    if isOnlyName { _ = chmod(item.path, item.info.st_mode & 0o7777 | 0o600) }
                    let handle = isOnlyName ? openForOverwriting(item.path) : nil
                    if unlink(item.path) != 0 {
                        firstError = firstError ?? FileTree.posixError(item.path)
                    } else if let handle {
                        overwrite(handle)
                    }
                }
            }
        } catch {
            firstError = firstError ?? error
        }

        // When the disk itself disappears everything looks deleted.
        if FileTree.info(url.deletingLastPathComponent().path) == nil {
            firstError = firstError ?? FileTree.posixError(url.path, code: ENODEV)
        }

        if let error = firstError {
            os_log(.error, log: log, "Secure delete failed: %{private}@", error.localizedDescription)
            return .failure(.removalFailed(error))
        }
        os_log(.info, log: log, "Secure delete completed for: %{private}@", url.lastPathComponent)
        return .success(())
    }

    /**
     * Single-pass random overwrite using NIST SP 800-88 guidance for SSDs.
     * Does not guarantee physical erasure on SSD but raises the forensic bar.
     * Leaves symlinks and files with more than one hard link alone.
     */
    static func overwriteFile(at url: URL) {
        if let handle = openForOverwriting(url.path) { overwrite(handle) }
    }

    /// nil for anything but a regular file with a single name.
    private static func openForOverwriting(_ path: String) -> FileHandle? {
        let fd = open(path, O_WRONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            os_log(.error, log: log, "overwriteFile: could not open file for writing")
            return nil
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { return nil }
        return handle
    }

    private static func overwrite(_ handle: FileHandle) {
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0 else { return }
        let size = Int(info.st_size)
        guard size > 0 else { return }

        let chunkSize = min(size, 1024 * 1024)
        var randomBuf = [UInt8](repeating: 0, count: chunkSize)

        let rngStatus = SecRandomCopyBytes(kSecRandomDefault, randomBuf.count, &randomBuf)
        if rngStatus != errSecSuccess {
            os_log(.error, log: log, "overwriteFile: SecRandomCopyBytes failed (%d) — using zero fill", rngStatus)
        }

        var written = 0
        while written < size {
            let toWrite = min(chunkSize, size - written)
            do {
                try handle.write(contentsOf: randomBuf[0..<toWrite])
            } catch {
                os_log(.error, log: log, "overwriteFile: write failed at offset %d: %{public}@",
                       written, error.localizedDescription)
                break
            }
            written += toWrite
        }
        try? handle.synchronize()
    }
}
