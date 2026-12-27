import AppKit
import os.log

private let log = OSLog(subsystem: "com.vaultguard", category: "AutoLockDaemon")

/// Monitors system events and triggers auto-lock on sleep, screen lock, screen saver, or idle timeout.
/// Everything here runs on the main thread.
final class AutoLockDaemon {
    static let shared = AutoLockDaemon()

    private var idleTimer: DispatchSourceTimer?

    private init() {}

    // MARK: - Start / Stop

    func start() {
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            workspace.addObserver(self, selector: #selector(sleepOrScreenLock), name: name, object: nil)
        }

        // Without deliverImmediately, AppKit holds these back while the app is inactive, which is nearly always.
        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(self, selector: #selector(sleepOrScreenLock),
                                name: Notification.Name("com.apple.screenIsLocked"), object: nil,
                                suspensionBehavior: .deliverImmediately)
        distributed.addObserver(self, selector: #selector(screenSaverStarted),
                                name: Notification.Name("com.apple.screensaver.didstart"), object: nil,
                                suspensionBehavior: .deliverImmediately)
        resetTimer()
    }

    func stop() {
        idleTimer?.cancel()
        idleTimer = nil
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
    }

    // MARK: - System events

    @objc private func sleepOrScreenLock(_ note: Notification) {
        guard setting("autoLockOnSleep") else { return }
        lockAll(reason: note.name.rawValue)
    }

    @objc private func screenSaverStarted(_ note: Notification) {
        guard setting("autoLockOnScreenSaver") else { return }
        lockAll(reason: note.name.rawValue)
    }

    private func setting(_ key: String) -> Bool {
        AppDefaults.store.bool(forKey: key)
    }

    // MARK: - Idle timer

    /// Seconds since the last keyboard, mouse or trackpad input anywhere in the session.
    private static func systemIdleTime() -> TimeInterval {
        // ~0 is kCGAnyInputEventType, which Swift does not import.
        guard let anyInput = CGEventType(rawValue: ~0) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
    }

    /// Call after the interval setting changes.
    func resetTimer() {
        idleTimer?.cancel()
        idleTimer = nil

        let interval = TimeInterval(AppDefaults.store.integer(forKey: "autoLockInterval") * 60)
        guard interval > 0 else { return }  // 0 = Never
        schedule(after: max(1, interval - Self.systemIdleTime()), interval: interval)
    }

    private func schedule(after delay: TimeInterval, interval: TimeInterval) {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(wallDeadline: .now() + delay)  // wall clock, so time asleep counts
        timer.setEventHandler { [weak self] in
            let remaining = interval - Self.systemIdleTime()
            if remaining <= 0 { self?.lockAll(reason: "idle") }
            self?.schedule(after: remaining > 0 ? max(1, remaining) : interval, interval: interval)
        }
        idleTimer?.cancel()
        idleTimer = timer
        timer.resume()
    }

    // MARK: - Lock all

    private func lockAll(reason: String) {
        os_log(.info, log: log, "Locking all vaults: %{public}@", reason)
        VaultActions.autoLockAll()
    }
}
