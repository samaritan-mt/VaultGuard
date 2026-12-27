import AppKit
import SwiftUI
import UserNotifications

@main
struct VaultGuardApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    // No scenes declared — this is a menu-bar-only app (LSUIElement=YES).
    // The settings window is managed directly by StatusBarController as an NSWindow.
    var body: some Scene {
        _EmptyScene()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusBarController: StatusBarController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = Self.mainMenu()

        #if DEBUG
        // The unit tests run inside this app and must not touch the user's vaults, settings or prompts.
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        #endif

        AppDefaults.registerDefaults()
        AppDefaults.migrateFromAppGroup()

        // Hide from dock — menu bar only
        NSApp.setActivationPolicy(.accessory)

        // Boot core services
        VaultRegistry.shared.load()
        observeInterruptedLocks()
        VaultManager.shared.recoverInterruptedLocks()
        IPCService.shared.start()
        AutoLockDaemon.shared.start()

        statusBarController = StatusBarController()

        // Warn if Full Disk Access hasn't been granted — without it the sandbox
        // blocks access to arbitrary user folders and lock/unlock will silently fail.
        checkFullDiskAccess()
        Self.requestNotificationPermissionIfEnabled()
    }

    /// Never visible in a menu-bar-only app, but Command-V, -C, -X and -A in text fields only work through it.
    private static func mainMenu() -> NSMenu {
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let menu = NSMenu()
        menu.addItem(NSMenuItem())  // macOS treats the first item as the application menu
        let item = NSMenuItem()
        item.submenu = edit
        menu.addItem(item)
        return menu
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        urls.forEach(IPCService.shared.open)
    }

    static func requestNotificationPermissionIfEnabled() {
        guard AppDefaults.store.bool(forKey: "showNotifications") else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, error in
            if let error { NSLog("VaultGuard: notification permission: %@", error.localizedDescription) }
        }
    }

    private func observeInterruptedLocks() {
        NotificationCenter.default.addObserver(
            forName: .vaultLockInterrupted, object: nil, queue: .main
        ) { note in
            guard let path = note.userInfo?["sourcePath"] as? String else { return }
            let name = VaultActions.displayable(URL(fileURLWithPath: path).lastPathComponent)
            let detail: String
            if VaultRegistry.shared.vault(forPath: path) == nil {
                detail = "VaultGuard stopped before it finished, so this folder is not encrypted. You can edit it again, and lock it again when you are ready."
            } else if FileManager.default.fileExists(atPath: path) {
                detail = "The encrypted vault is complete, but VaultGuard stopped while removing the unencrypted originals. Some may still be in this folder: check it, then delete what is left."
            } else {
                return  // vault complete, originals gone
            }
            VaultActions.onMainRunLoop {
                VaultActions.showAlert(
                    "Locking \"\(name)\" Was Interrupted",
                    "\(detail)\n\nPath: \(VaultActions.displayable(path))",
                    style: .warning)
            }
        }
    }

    private func checkFullDiskAccess() {
        // Attempt to read a path that's only accessible with FDA.
        // If readable, FDA is granted; if not, show a one-time alert.
        let probe = "/Library/Application Support/com.apple.TCC/TCC.db"
        guard !FileManager.default.isReadableFile(atPath: probe) else { return }

        let shown = UserDefaults.standard.bool(forKey: "fdaAlertShown")
        guard !shown else { return }
        UserDefaults.standard.set(true, forKey: "fdaAlertShown")

        VaultActions.onMainRunLoop {
            let alert = NSAlert()
            alert.messageText = "Full Disk Access Required"
            alert.informativeText = "VaultGuard needs Full Disk Access to lock and unlock folders anywhere on your Mac.\n\nClick Open Settings, then add VaultGuard to the Full Disk Access list."
            alert.addButton(withTitle: "Open Settings")
            alert.addButton(withTitle: "Later")
            if alert.runModal() == .alertFirstButtonReturn {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // An open question may be holding up the operation we would have to wait for.
        guard NSApp.modalWindow == nil, !VaultActions.isQuitting else { return .terminateCancel }

        VaultActions.prepareToQuit {
            VaultActions.lockAll { failures in
                guard !failures.isEmpty else {
                    NSApp.reply(toApplicationShouldTerminate: true)
                    return
                }
                let alert = NSAlert()
                alert.alertStyle = .critical
                alert.messageText = "Some Vaults Could Not Be Locked"
                alert.informativeText = VaultActions.describe(failures)
                    + "\n\nIf you quit now, they stay unlocked and their files stay readable."
                alert.addButton(withTitle: "Cancel")
                alert.addButton(withTitle: "Quit Anyway")
                NSApp.activate(ignoringOtherApps: true)
                let quit = alert.runModal() == .alertSecondButtonReturn
                if !quit { VaultActions.cancelQuit() }
                NSApp.reply(toApplicationShouldTerminate: quit)
            }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        AutoLockDaemon.shared.stop()
    }
}