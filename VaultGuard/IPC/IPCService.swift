import AppKit
import os.log

private let log = OSLog(subsystem: "com.vaultguard", category: "IPC")

// MARK: - IPCService

/// Handles vaultguard:// requests from the Finder extension:
///   vaultguard://lock?path=<path>&path=<path>   and   vaultguard://restore?path=<path>
/// Any program or web page can open such a URL, so nothing in it is trusted and nothing is
/// touched before the user agrees.
final class IPCService {
    static let shared = IPCService()

    enum Request: Equatable {
        case lock([String])
        case restore(String)
    }

    private var isStarted = false
    private var pending: [URL] = []

    private init() {}

    /// Handles requests that arrived while the app was launching, then new ones directly.
    func start() {
        isStarted = true
        pending.forEach(open)
        pending = []
    }

    func open(_ url: URL) {
        guard isStarted else {
            pending.append(url)
            return
        }
        guard let request = Self.parse(url) else {
            os_log(.error, log: log, "Ignoring an unknown request")
            return
        }
        VaultActions.onMainRunLoop {
            // Dropped without an alert, or a web page could flood the user with them.
            guard VaultActions.isIdle, VaultActions.begin() else {
                os_log(.info, log: log, "Ignoring a request while busy")
                return
            }
            switch request {
            case .lock(let paths): self.handleLock(paths: paths)
            case .restore(let path): self.handleRestore(path: path)
            }
        }
    }

    static func parse(_ url: URL) -> Request? {
        guard url.scheme?.lowercased() == "vaultguard",
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = parts.queryItems else { return nil }
        let paths = items.filter { $0.name == "path" }.compactMap(\.value)
        guard let first = paths.first, !paths.contains(where: { $0.isEmpty || $0.contains("\0") }) else { return nil }
        switch parts.host {
        case "lock": return .lock(paths)
        case "restore" where paths.count == 1: return .restore(first)
        default: return nil
        }
    }

    // MARK: - Lock

    /// Checks everything and asks the user before any file is touched.
    private func handleLock(paths: [String]) {
        let items: [URL]
        do {
            items = try paths.map { try Self.validate(path: $0) }
            guard Set(items.map { $0.deletingLastPathComponent().path }).count == 1 else {
                throw InvalidPath(errorDescription: "The items must all be in the same folder.")
            }
            if items.count > 1 { try Self.refuseMountPoints(items) }
        } catch {
            VaultActions.finish("Cannot Lock", error.localizedDescription)
            return
        }

        guard confirmLock(items) else {
            VaultActions.finish()
            return
        }

        if items.count == 1,
           let open = VaultRegistry.shared.vaults.first(where: { $0.originalFolderPath == items[0].path && $0.state == .unlocked }) {
            VaultActions.finish()
            VaultActions.lock([open])
            return
        }

        let title = items.count == 1 ? "\"\(VaultActions.displayable(items[0].lastPathComponent))\"" : "\(items.count) Items"
        let progress = VaultActions.showProgress("Locking \(title)…")
        DispatchQueue.global(qos: .userInitiated).async {
            let spaceError = Self.diskSpaceError(for: items)
            DispatchQueue.main.async {
                if let spaceError {
                    VaultActions.finish("Not Enough Space", spaceError)
                } else {
                    self.performLock(items, progress: progress)
                }
            }
        }
    }

    private func confirmLock(_ items: [URL]) -> Bool {
        let systemFolders: Set<String> = [
            "Desktop", "Documents", "Downloads", "Movies", "Music",
            "Pictures", "Public", "Applications"
        ]
        let home = Self.canonicalPath(NSHomeDirectory())
        let system = items.filter { $0.deletingLastPathComponent().path == home && systemFolders.contains($0.lastPathComponent) }

        let alert = NSAlert()
        var text: [String] = []
        if !system.isEmpty {
            text.append("\(system.map(\.lastPathComponent).joined(separator: ", ")): standard macOS folder. Encrypting it may break apps that rely on it.")
        }
        if items.count > 1 {
            text.append("VaultGuard will move the items below into one new folder and encrypt it.")
            // Every path, however many: a request could hide one behind "and 10 more".
            let list = NSTextView.scrollableTextView()
            list.frame = NSRect(x: 0, y: 0, width: 420, height: 120)
            if let view = list.documentView as? NSTextView {
                view.isEditable = false
                view.string = items.map { VaultActions.displayable($0.path) }.joined(separator: "\n")
                view.setAccessibilityLabel("Items to lock")
            }
            alert.accessoryView = list
        } else {
            text.append(items[0].hasDirectoryPath
                ? "VaultGuard will encrypt this folder:"
                : "VaultGuard will move this file into a new folder and encrypt it:")
            text.append(VaultActions.displayable(items[0].path))
        }
        text.append("You'll need Touch ID or your Mac password to open it again. If you did not ask for this, click Cancel.")

        alert.alertStyle = system.isEmpty ? .informational : .warning
        alert.messageText = items.count == 1
            ? "Lock \"\(VaultActions.displayable(items[0].lastPathComponent))\"?" : "Lock \(items.count) Items?"
        alert.informativeText = text.joined(separator: "\n\n")
        alert.addButton(withTitle: system.isEmpty ? "Lock" : "Lock Anyway")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func performLock(_ items: [URL], progress: VaultProgressWindowController) {
        var wrapper: Wrapper?
        if items.count > 1 || !items[0].hasDirectoryPath {
            do {
                // The question may have been open for a long time: check again right before moving.
                for item in items {
                    guard try Self.validate(path: item.path) == item else {
                        throw InvalidPath(errorDescription: "\"\(VaultActions.displayable(item.lastPathComponent))\" changed while VaultGuard was waiting for your answer. Nothing was moved.")
                    }
                }
                wrapper = try Self.wrap(items)
            } catch {
                VaultActions.finish("Cannot Lock", error.localizedDescription)
                return
            }
        }
        let folder = wrapper?.folder ?? items[0]

        VaultManager.shared.lock(
            folderPath: folder.path,
            confirmRecoveryKey: VaultActions.confirmRecoveryKey(for: folder.lastPathComponent),
            progress: { progress.update(fraction: $0, status: $1) }
        ) { result in
            if case .failure(.secureDeletionFailed(let message)) = result {
                // The vault is complete: what is left in the folder are spare originals, not files to put back.
                VaultActions.finish("Vault Created, but Unencrypted Originals Remain", message)
                return
            }
            if case .failure(let error) = result {
                os_log(.error, log: log, "lock failed: %{private}@", error.localizedDescription)
                if let wrapper, let report = Self.unwrap(wrapper) {
                    VaultActions.onMainRunLoop {
                        VaultActions.showAlert("Some Items Were Not Moved Back", report, style: .warning)
                    }
                }
            }
            VaultActions.finish("Lock Failed", result.map { _ in })
        }
    }

    // MARK: - Path validation

    struct InvalidPath: LocalizedError {
        let errorDescription: String?
    }

    private static func canonicalPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Returns the item's real location, with `..` and symlinked parents resolved, if it may be locked.
    static func validate(path: String, home: String = NSHomeDirectory()) throws -> URL {
        var info = stat()
        guard path.hasPrefix("/"), lstat(path, &info) == 0 else {
            throw InvalidPath(errorDescription: "The item could not be found.\n\nPath: \(VaultActions.displayable(path))")
        }
        guard info.st_mode & S_IFMT != S_IFLNK else {
            throw InvalidPath(errorDescription: "This is a link to another item. Lock the original instead.\n\nPath: \(VaultActions.displayable(path))")
        }
        let real = canonicalPath(path), home = canonicalPath(home)
        guard real != home else {
            throw InvalidPath(errorDescription: "Encrypting your entire Home folder would make your account inaccessible.")
        }
        guard real.hasPrefix(home + "/") else {
            throw InvalidPath(errorDescription: "VaultGuard only locks items inside your Home folder (\(home)).\n\nPath: \(VaultActions.displayable(real))")
        }
        // These hold the keys and the vault list of this very app, and every other app's.
        for folder in ["Keychains", "Preferences", "Application Support/com.vaultguard"] {
            let kept = canonicalPath(home + "/Library/" + folder).lowercased(), asked = real.lowercased()
            guard asked != kept, !asked.hasPrefix(kept + "/"), !kept.hasPrefix(asked + "/") else {
                throw InvalidPath(errorDescription: "macOS and VaultGuard need Library/\(folder), so it cannot be locked.\n\nPath: \(VaultActions.displayable(real))")
            }
        }
        guard !real.split(separator: "/").contains(where: { $0.lowercased().hasSuffix(".vaultguard") }) else {
            throw InvalidPath(errorDescription: "This is already a VaultGuard vault.\n\nPath: \(VaultActions.displayable(real))")
        }
        if let inner = VaultRegistry.shared.vaults.first(where: { $0.state == .unlocked && $0.originalFolderPath.hasPrefix(real + "/") }) {
            throw InvalidPath(errorDescription: "This folder contains the open vault \"\(inner.name)\". Lock that vault first.")
        }
        return URL(fileURLWithPath: real, isDirectory: info.st_mode & S_IFMT == S_IFDIR)
    }

    // MARK: - Wrapping files in a folder

    /// The folder made to hold loose items, and where each item came from.
    struct Wrapper {
        let folder: URL
        var moved: [(original: URL, inside: URL)] = []
    }

    /// An unlocked vault or a disk cannot be moved into another folder.
    private static func refuseMountPoints(_ items: [URL]) throws {
        if let mounted = items.first(where: { SparsebundleEngine.isMountPoint($0.path) }) {
            throw InvalidPath(errorDescription: "\"\(VaultActions.displayable(mounted.lastPathComponent))\" is an unlocked vault or a disk, so it cannot be locked together with other items. Lock it on its own first.")
        }
    }

    /// Renames without replacing anything. FileManager.moveItem would copy and then delete when a rename
    /// is impossible, which empties an unlocked vault and leaves its files unencrypted.
    private static func rename(_ from: URL, to: URL) throws {
        guard renamex_np(from.path, to.path, UInt32(RENAME_EXCL)) == 0 else { throw FileTree.posixError(from.path) }
    }

    /// Moves `items` into a new sibling folder, or puts everything back and throws.
    static func wrap(_ items: [URL]) throws -> Wrapper {
        try refuseMountPoints(items)
        let fm = FileManager.default
        let base: String
        if items.count == 1 {
            base = items[0].deletingPathExtension().lastPathComponent
        } else {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withFullDate, .withTime, .withColonSeparatorInTime]
            base = "VaultGuard Bundle " + formatter.string(from: Date()).replacingOccurrences(of: ":", with: "-")
        }

        let parent = items[0].deletingLastPathComponent()
        var name = base
        var counter = 1
        while [name, name + ".vaultguard"].contains(where: { fm.fileExists(atPath: parent.appendingPathComponent($0).path) }) {
            name = "\(base) \(counter)"
            counter += 1
        }

        var wrapper = Wrapper(folder: parent.appendingPathComponent(name, isDirectory: true))
        try fm.createDirectory(at: wrapper.folder, withIntermediateDirectories: false)
        for item in items {
            let inside = wrapper.folder.appendingPathComponent(item.lastPathComponent)
            do {
                try rename(item, to: inside)
            } catch {
                let report = unwrap(wrapper) ?? "Nothing was locked, and every item is where it was."
                throw InvalidPath(errorDescription: "\"\(VaultActions.displayable(item.lastPathComponent))\" could not be moved: \(error.localizedDescription)\n\n\(report)")
            }
            wrapper.moved.append((item, inside))
        }
        return wrapper
    }

    /// Puts the items back and removes the folder if that leaves it empty. Never overwrites: an item whose
    /// old place is taken stays in the folder. Returns nil, or where every item that is not back is now.
    static func unwrap(_ wrapper: Wrapper) -> String? {
        let fm = FileManager.default
        var stuck: [String] = []
        for (original, inside) in wrapper.moved {
            do {
                try rename(inside, to: original)
            } catch {
                let place = FileTree.info(inside.path) == nil ? "not found" : "now at \(VaultActions.displayable(inside.path))"
                stuck.append("\(VaultActions.displayable(original.lastPathComponent)): \(place) (\(error.localizedDescription))")
            }
        }
        guard stuck.isEmpty else {
            return "These items are not back in their original place:\n" + stuck.joined(separator: "\n")
                + "\n\nEverything else is where it was."
        }
        if (try? fm.contentsOfDirectory(atPath: wrapper.folder.path)) == [".DS_Store"] {
            try? fm.removeItem(at: wrapper.folder.appendingPathComponent(".DS_Store"))
        }
        rmdir(wrapper.folder.path)  // unlike removeItem, refuses a folder that is not empty
        return nil
    }

    // MARK: - Disk space pre-flight

    /// Walks every item, so call it off the main thread.
    private static func diskSpaceError(for items: [URL]) -> String? {
        guard let attrs = try? FileManager.default.attributesOfFileSystem(forPath: items[0].path),
              let freeBytes = attrs[.systemFreeSize] as? Int else { return nil }
        let needed = items.reduce(0) { $0 + SparsebundleEngine.directorySize(at: $1) } * 12 / 10
        guard freeBytes < needed else { return nil }
        return String(format: "%.1f GB needed, %.1f GB available. Free up space before locking.",
                      Double(needed) / 1_073_741_824, Double(freeBytes) / 1_073_741_824)
    }

    // MARK: - Restore

    private func handleRestore(path: String) {
        if let vault = VaultRegistry.shared.vault(forPath: path) {
            VaultActions.confirmAndRestore(vault)
            return
        }
        guard path.hasPrefix("/"), path.lowercased().hasSuffix(".vaultguard"),
              FileManager.default.fileExists(atPath: path) else {
            VaultActions.finish("Cannot Restore", "No vault was found at this path.\n\nPath: \(VaultActions.displayable(path))")
            return
        }
        let quoted = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        VaultActions.finish(
            "This Vault Is Not Registered on This Mac",
            "It was probably created on another Mac. You can open it with its recovery key: run this in Terminal and enter the key, including the dashes, when asked for the password. If the key is refused, see the README's steps for vaults made by earlier versions.\n\nhdiutil attach \(VaultActions.displayable(quoted))")
    }
}
