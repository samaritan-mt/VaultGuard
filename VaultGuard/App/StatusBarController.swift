import AppKit
import SwiftUI
import Combine

final class StatusBarController: NSObject, NSMenuDelegate {
    private var statusItem: NSStatusItem
    private var cancellables = Set<AnyCancellable>()
    // Own the settings window — SwiftUI's Settings scene is unreliable for LSUIElement apps.
    private var settingsWindowController: NSWindowController?

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: "VaultGuard")
            button.image?.isTemplate = true
        }

        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        updateStatusIcon()
        subscribeToRegistryChanges()
    }

    // MARK: - Menu

    /// Built each time it opens, so a vault file that went missing meanwhile shows up.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let vaults = VaultRegistry.shared.vaults
        if vaults.isEmpty {
            let empty = NSMenuItem(
                title: VaultRegistry.shared.isReadable ? "No vaults registered" : "The saved vault list could not be read",
                action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        } else {
            for vault in vaults {
                menu.addItem(vaultMenuItem(for: vault))
            }
        }

        menu.addItem(.separator())

        let lockAll = NSMenuItem(title: "Lock All", action: #selector(lockAll), keyEquivalent: "l")
        lockAll.keyEquivalentModifierMask = [.command, .shift]
        lockAll.target = self
        menu.addItem(lockAll)

        menu.addItem(.separator())

        let settings = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settings.keyEquivalentModifierMask = .command
        settings.target = self
        menu.addItem(settings)

        let quit = NSMenuItem(title: "Quit VaultGuard", action: #selector(quitApp), keyEquivalent: "q")
        quit.keyEquivalentModifierMask = .command
        quit.target = self
        menu.addItem(quit)
    }

    private func vaultMenuItem(for vault: VaultEntry) -> NSMenuItem {
        let icon = vault.state == .unlocked ? "🔓" : "🔒"
        let title = "\(icon)  \(vault.name)"
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")

        let sub = NSMenu()
        sub.autoenablesItems = false

        let toggleTitle = vault.state == .unlocked ? "Lock" : "Unlock"
        sub.addItem(actionItem(toggleTitle, #selector(toggleVault(_:)), vault))

        sub.addItem(.separator())

        let restoreItem = actionItem("Restore (permanently decrypt)…", #selector(restoreVault(_:)), vault)
        restoreItem.isEnabled = vault.state == .locked
        sub.addItem(restoreItem)

        sub.addItem(.separator())
        if vault.state == .locked {
            sub.addItem(actionItem("Unlock with Recovery Key…", #selector(unlockWithRecoveryKey(_:)), vault))
        }
        sub.addItem(actionItem("Show Recovery Key…", #selector(showRecoveryKey(_:)), vault))

        if vault.state == .locked, let path = vault.bundlePath, !FileManager.default.fileExists(atPath: path) {
            sub.addItem(.separator())
            sub.addItem(actionItem("Remove from List…", #selector(removeFromList(_:)), vault))
        }

        item.submenu = sub
        return item
    }

    private func actionItem(_ title: String, _ action: Selector, _ vault: VaultEntry) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = vault.id.uuidString
        return item
    }

    private func updateStatusIcon() {
        let hasUnlocked = VaultRegistry.shared.vaults.contains { $0.state == .unlocked }
        if hasUnlocked {
            // At least one vault is unlocked — switch to the open-lock SF Symbol
            let img = NSImage(systemSymbolName: "lock.open.fill", accessibilityDescription: "VaultGuard — vault unlocked")
            img?.isTemplate = true
            statusItem.button?.image = img
        } else {
            // All vaults locked — show the system lock SF Symbol
            let img = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: "VaultGuard")
            img?.isTemplate = true
            statusItem.button?.image = img
        }
    }

    // MARK: - Actions

    private func vault(for sender: NSMenuItem) -> VaultEntry? {
        (sender.representedObject as? String)
            .flatMap(UUID.init(uuidString:))
            .flatMap(VaultRegistry.shared.vault(for:))
    }

    @objc private func toggleVault(_ sender: NSMenuItem) {
        guard let vault = vault(for: sender) else { return }
        if vault.state == .unlocked {
            VaultActions.lock([vault])
        } else {
            VaultActions.unlock(vault)
        }
    }

    @objc private func restoreVault(_ sender: NSMenuItem) {
        vault(for: sender).map(VaultActions.restore)
    }

    @objc private func showRecoveryKey(_ sender: NSMenuItem) {
        vault(for: sender).map(VaultActions.showRecoveryKey)
    }

    @objc private func unlockWithRecoveryKey(_ sender: NSMenuItem) {
        vault(for: sender).map(VaultActions.unlockWithRecoveryKey)
    }

    @objc private func removeFromList(_ sender: NSMenuItem) {
        vault(for: sender).map(VaultActions.removeFromList)
    }

    @objc private func lockAll() {
        VaultActions.lock(VaultRegistry.shared.vaults.filter { $0.state == .unlocked })
    }

    @objc private func openSettings() {
        if settingsWindowController == nil {
            let hosting = NSHostingController(rootView: SettingsView())
            let window = NSWindow(contentViewController: hosting)
            window.title = "VaultGuard Settings"
            window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
            window.setContentSize(NSSize(width: 440, height: 400))
            window.center()
            window.isReleasedWhenClosed = false
            settingsWindowController = NSWindowController(window: window)
        }
        settingsWindowController?.showWindow(nil)
        settingsWindowController?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    // MARK: - Reactive rebuild

    private func subscribeToRegistryChanges() {
        NotificationCenter.default.publisher(for: .vaultRegistryDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateStatusIcon() }
            .store(in: &cancellables)
    }
}

// MARK: - VaultActions

/// Runs the vault operations a user can start, from the menu, Settings or Finder, and shows their
/// questions, progress and errors. Main thread only, except `confirmRecoveryKey` and `onMainRunLoop`.
enum VaultActions {
    private static var isBusy = false
    private static var progress: VaultProgressWindowController?
    private static var onIdle: (() -> Void)?
    private static weak var keyWindow: NSWindow?
    private static var autoLocksRunning = 0
    /// Vaults whose failed auto-lock the user has been told about, until they lock successfully.
    private static var reportedAutoLockFailures = Set<UUID>()
    private(set) static var isQuitting = false

    /// Runs `block` from the run loop. An alert opened inside a main-queue block stalls the whole main
    /// queue until it closes: no progress, no completions, no auto-lock.
    static func onMainRunLoop(_ block: @escaping () -> Void) {
        RunLoop.main.perform(inModes: [.common], block: block)
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    // MARK: One operation at a time

    /// False while an operation runs or any alert is open.
    static var isIdle: Bool { !isBusy && !isQuitting && NSApp.modalWindow == nil }

    /// Claims the single operation slot, or tells the user it is taken. Pair with `finish`.
    static func begin() -> Bool {
        guard !isBusy, !isQuitting else {
            showAlert("VaultGuard Is Busy", "Another vault operation is still in progress. Nothing was changed. Try again when it has finished.", style: .informational)
            return false
        }
        isBusy = true
        return true
    }

    static func showProgress(_ title: String) -> VaultProgressWindowController {
        let controller = VaultProgressWindowController(title: title)
        controller.show()
        progress = controller
        return controller
    }

    /// Frees the slot. Reports a failure first, unless the user cancelled.
    static func finish(_ failureTitle: String, _ result: Result<Void, VaultError>) {
        switch result {
        case .failure(let error) where error.isUserCancel: finish()
        case .failure(.wrongKey):
            finish(failureTitle, "The key saved in this Mac's Keychain does not open this vault, or the vault file is damaged. If you have the recovery key, choose Unlock with Recovery Key… in the vault's menu.")
        case .failure(let error): finish(failureTitle, error.localizedDescription)
        case .success: finish()
        }
    }

    static func finish(_ failureTitle: String = "", _ failure: String? = nil) {
        progress?.dismiss()
        progress = nil
        onMainRunLoop {
            if let failure { showAlert(failureTitle, failure) }
            isBusy = false
            onIdle?()
            onIdle = nil
        }
    }

    /// Refuses new operations and calls `ready` once the current one has finished.
    static func prepareToQuit(_ ready: @escaping () -> Void) {
        isQuitting = true
        onMainRunLoop {
            if isBusy { onIdle = ready } else { ready() }
        }
    }

    static func cancelQuit() { isQuitting = false }

    // MARK: Lock

    /// Locks open vaults. VaultManager's serial queue runs these after any operation in progress.
    static func lock(_ vaults: [VaultEntry]) {
        lock(vaults) { failures in
            guard !failures.isEmpty else { return }
            showAlert("Could Not Lock", describe(failures))
        }
    }

    typealias LockFailure = (vault: VaultEntry, error: VaultError)

    static func describe(_ failures: [LockFailure]) -> String {
        failures.map { "\($0.vault.name): \($0.error.localizedDescription)" }.joined(separator: "\n")
    }

    static func autoLockAll() {
        autoLocksRunning += 1
        dismissRecoveryKey()
        lockAll { failures in
            autoLocksRunning -= 1
            reportAutoLockFailures(failures)
        }
    }

    /// Alerts once per vault, not at every idle check.
    static func reportAutoLockFailures(_ failures: [LockFailure]) {
        let new = failures.filter { reportedAutoLockFailures.insert($0.vault.id).inserted }
        guard !new.isEmpty else { return }
        showAlert("Auto-Lock Failed", describe(new)
            + "\n\nStill unlocked, so the files are readable by anyone using this Mac. Close apps that use them, then choose Lock in the VaultGuard menu.")
    }

    static func lockAll(completion: @escaping ([LockFailure]) -> Void) {
        lock(VaultRegistry.shared.vaults.filter { $0.state == .unlocked }, completion: completion)
    }

    /// `completion` gets the vaults that are still open.
    private static func lock(_ vaults: [VaultEntry], completion: @escaping ([LockFailure]) -> Void) {
        var failures: [LockFailure] = []
        let group = DispatchGroup()
        for vault in vaults {
            group.enter()
            VaultManager.shared.lock(vault: vault) { result in
                // A second request for a vault that got locked meanwhile fails harmlessly.
                if case .failure(let error) = result,
                   VaultRegistry.shared.vault(for: vault.id)?.state == .unlocked {
                    failures.append((vault, error))
                } else {
                    reportedAutoLockFailures.remove(vault.id)
                }
                group.leave()
            }
        }
        group.notify(queue: .main) { onMainRunLoop { completion(failures) } }
    }

    // MARK: Unlock and restore

    static func unlock(_ vault: VaultEntry) {
        guard begin() else { return }
        VaultManager.shared.unlock(vault: vault) { finish("Unlock Failed", $0) }
    }

    static func unlockWithRecoveryKey(_ vault: VaultEntry) {
        guard begin() else { return }
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 24))
        field.setAccessibilityLabel("Recovery key")
        let alert = NSAlert()
        alert.messageText = "Unlock \"\(vault.name)\" with Its Recovery Key"
        alert.informativeText = "Type or paste the key exactly as you saved it, including the dashes."
        alert.accessoryView = field
        alert.addButton(withTitle: "Unlock")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        let answer = alert.runModal()
        let key = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard answer == .alertFirstButtonReturn, !key.isEmpty else { return finish() }
        VaultManager.shared.unlock(vault: vault, recoveryKey: key) { result in
            if case .failure(.wrongKey) = result {
                finish("Unlock Failed", "This key does not open the vault. Check it against the copy you saved, and that it belongs to \"\(vault.name)\".")
            } else {
                finish("Unlock Failed", result)
            }
        }
    }

    static func restore(_ vault: VaultEntry) {
        guard begin() else { return }
        confirmAndRestore(vault)
    }

    /// The caller already holds the operation slot.
    static func confirmAndRestore(_ vault: VaultEntry) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Restore \"\(vault.name)\"?"
        alert.informativeText = "The vault will be permanently decrypted back to its original folder. The encrypted bundle will be deleted. This cannot be undone.\n\nVault: \(displayable(vault.bundlePath ?? vault.originalFolderPath))\nRestores to: \(displayable(vault.originalFolderPath))"
        alert.addButton(withTitle: "Restore")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return finish() }

        _ = showProgress("Restoring \"\(vault.name)\"…")
        VaultManager.shared.restore(vault: vault) { finish("Restore Did Not Finish", $0) }
    }

    static func removeFromList(_ vault: VaultEntry) {
        guard begin() else { return }
        let alert = NSAlert()
        alert.messageText = "Remove \"\(vault.name)\" from the List?"
        alert.informativeText = "VaultGuard cannot find this vault's file. If you only moved it, or its disk is not connected, put it back instead.\n\nNothing is deleted, and its key stays in this Mac's Keychain.\n\nMissing: \(displayable(vault.bundlePath ?? vault.originalFolderPath))"
        alert.addButton(withTitle: "Remove from List")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return finish() }
        VaultManager.shared.forget(vault: vault) { finish("Could Not Remove the Vault", $0) }
    }

    // MARK: Recovery key

    static func showRecoveryKey(_ vault: VaultEntry) {
        guard begin() else { return }
        VaultManager.shared.recoveryKey(for: vault) { result in
            onMainRunLoop {
                if case .success(let key) = result {
                    _ = showKey(key, title: "Recovery Key for \"\(vault.name)\"", mustConfirm: false)
                }
                finish("Could Not Show the Recovery Key", result.map { _ in })
            }
        }
    }

    /// Shows a new vault's key and blocks the calling background thread until the user answers.
    static func confirmRecoveryKey(for name: String) -> (String) -> Bool {
        { key in
            dispatchPrecondition(condition: .notOnQueue(.main))
            var saved = false
            let answered = DispatchSemaphore(value: 0)
            onMainRunLoop {
                let answer = autoLocksRunning > 0 ? .cancel
                    : showKey(key, title: "Save the Recovery Key for \"\(name)\"", mustConfirm: true)
                saved = answer == .alertFirstButtonReturn
                answered.signal()
                if answer == .cancel {
                    showAlert("\"\(name)\" Was Not Locked", "Auto-lock ran before you confirmed the recovery key, so VaultGuard cancelled this lock. Nothing was encrypted. Lock it again to get a new key.", style: .warning)
                }
            }
            answered.wait()
            return saved
        }
    }

    private static func showKey(_ key: String, title: String, mustConfirm: Bool) -> NSApplication.ModalResponse {
        let alert = NSAlert()
        alert.alertStyle = mustConfirm ? .warning : .informational
        alert.messageText = title
        alert.informativeText = "If this Mac is lost, erased or replaced, this key is the only way to open the vault. Without it, the files in the vault cannot be recovered by anyone.\n\nKeep it somewhere other than this Mac, such as on paper or in a password manager. Anyone who has the key and the vault file can open the vault.\n\nThe key is not copied automatically. If you click Copy, paste it somewhere safe right away: clipboard history apps are asked not to keep it."
        if key.count == 126, key.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) {
            // Earlier builds stored a trailing newline as part of the password.
            alert.informativeText += "\n\nThis vault was made by an earlier version: to open it by hand in Terminal, follow the README's steps for those vaults."
        }
        let ok = alert.addButton(withTitle: mustConfirm ? "Continue" : "Done")
        if mustConfirm { alert.addButton(withTitle: "Cancel") }
        let view = RecoveryKeyView(key: key, continueButton: mustConfirm ? ok : nil)
        alert.accessoryView = view
        keyWindow = alert.window
        NSApp.activate(ignoringOtherApps: true)
        defer { keyWindow = nil }
        return alert.runModal()
    }

    /// Closes an open recovery key alert as if cancelled. An unanswered one blocks VaultManager's queue,
    /// so auto-lock could not lock anything, and the key would stay on screen.
    static func dismissRecoveryKey() {
        guard let keyWindow, let top = NSApp.modalWindow else { return }
        NSApp.stopModal(withCode: .cancel)
        // A message on top of it has to close first.
        if top !== keyWindow { DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: dismissRecoveryKey) }
        // stopModal only takes effect once the modal loop handles an event.
        if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                          windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
            NSApp.postEvent(event, atStart: false)
        }
    }

    // MARK: Alerts

    /// A path with invisible and line-breaking characters made visible, so a crafted name cannot fake alert text.
    static func displayable(_ path: String) -> String {
        String(String.UnicodeScalarView(path.unicodeScalars.map { scalar in
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: return "\u{FFFD}"
            case .format where scalar != "\u{200D}": return "\u{FFFD}"  // U+200D joins emoji
            default: return scalar
            }
        }))
    }

    static func showAlert(_ title: String, _ detail: String, style: NSAlert.Style = .critical) {
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

extension VaultError {
    var isUserCancel: Bool {
        switch self {
        case .cancelled, .biometricFailed(.userCancel), .biometricFailed(.systemCancel): return true
        case .keychainError(.retrievalFailed(errSecUserCanceled)): return true
        default: return false
        }
    }
}

/// The key as selectable text, a Copy button and, for a new vault, the box that enables Continue.
final class RecoveryKeyView: NSStackView {
    private let key: String
    private weak var continueButton: NSButton?

    init(key: String, continueButton: NSButton?) {
        self.key = key
        self.continueButton = continueButton
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 10

        let label = NSTextField(wrappingLabelWithString: key)
        label.isSelectable = true
        label.font = .monospacedSystemFont(ofSize: 13, weight: .medium)
        label.preferredMaxLayoutWidth = 340
        label.setAccessibilityLabel("Recovery key")
        addArrangedSubview(label)
        addArrangedSubview(NSButton(title: "Copy", target: self, action: #selector(copyKey(_:))))
        if let continueButton {
            continueButton.isEnabled = false
            addArrangedSubview(NSButton(checkboxWithTitle: "I have saved this key", target: self, action: #selector(toggleSaved(_:))))
        }
        setFrameSize(fittingSize)
    }

    required init?(coder: NSCoder) { fatalError("not used from a nib") }

    @objc private func copyKey(_ sender: NSButton) {
        let item = NSPasteboardItem()
        item.setString(key, forType: .string)
        // Asks clipboard managers not to record it.
        item.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        NSPasteboard.general.prepareForNewContents(with: .currentHostOnly)
        if NSPasteboard.general.writeObjects([item]) { sender.title = "Copied" }
    }

    @objc private func toggleSaved(_ sender: NSButton) {
        continueButton?.isEnabled = sender.state == .on
    }
}
