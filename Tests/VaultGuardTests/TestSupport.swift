import XCTest
import LocalAuthentication
@testable import VaultGuard

/**
 * The test host is VaultGuard.app itself, possibly with the user's real bundle ID. XCTest creates this
 * principal class (Info.plist) when it loads the bundle, before any test, and from then on this process
 * cannot read or write the saved vault list and settings, use a real keychain, or ask for Touch ID.
 */
@objc(TestIsolation)
final class TestIsolation: NSObject, XCTestObservation {
    static private(set) var isActive = false
    static private(set) var keychain: SecKeychain?
    /// What the next Touch ID or password request answers; nil means success.
    static var authenticationError: LAError.Code?
    /// Runs instead of /usr/bin/hdiutil when the app starts that.
    static var hdiutilReplacement: String?

    override init() {
        super.init()
        // Same object, same size, different methods: every reference the app holds is covered.
        object_setClass(AppDefaults.store, InMemoryDefaults.self)
        VaultRegistry.shared.load()
        AutoLockDaemon.shared.stop()
        Self.replaceAuthentication()
        Self.makeHdiutilReplaceable()

        SecKeychainSetUserInteractionAllowed(false)
        let path = NSTemporaryDirectory() + "vgtest-\(UUID().uuidString).keychain"
        precondition(SecKeychainCreate(path, 4, "test", false, nil, &Self.keychain) == errSecSuccess)
        KeychainHelper.testKeychain = Self.keychain
        Self.isActive = true
        XCTestObservationCenter.shared.addTestObserver(self)
    }

    func testBundleDidFinish(_ testBundle: Bundle) {
        if let keychain = Self.keychain { SecKeychainDelete(keychain) }
    }

    private static func replaceAuthentication() {
        let selector = #selector(LAContext.evaluatePolicy(_:localizedReason:reply:))
        guard let method = class_getInstanceMethod(LAContext.self, selector) else { preconditionFailure() }
        let answer: @convention(block) (LAContext, Int, NSString, @escaping @convention(block) (Bool, NSError?) -> Void) -> Void = {
            _, _, _, reply in
            let error = authenticationError.map { LAError($0) as NSError }
            DispatchQueue.global().async { reply(error == nil, error) }
        }
        method_setImplementation(method, imp_implementationWithBlock(answer))
    }

    private static func makeHdiutilReplaceable() {
        let selector = #selector(setter: Process.executableURL)
        guard let method = class_getInstanceMethod(object_getClass(Process()), selector) else { preconditionFailure() }
        typealias Setter = @convention(c) (Process, Selector, NSURL?) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Setter.self)
        let set: @convention(block) (Process, NSURL?) -> Void = { process, url in
            let replacement = url?.path == "/usr/bin/hdiutil" ? hdiutilReplacement.map { NSURL(fileURLWithPath: $0) } : nil
            original(process, selector, replacement ?? url)
        }
        method_setImplementation(method, imp_implementationWithBlock(set))
    }
}

/// Keeps VaultGuard's keys in memory and hides whatever is really saved for them.
final class InMemoryDefaults: UserDefaults {
    private static let lock = NSLock()
    private static var saved: [String: Any] = [:]
    private static let keys: Set<String> = [
        "vaultRegistry", "interruptedLocks", "autoLockInterval", "autoLockOnSleep", "autoLockOnScreenSaver", "showNotifications"
    ]

    static func reset() { lock.withLock { saved = [:] } }

    override func object(forKey key: String) -> Any? {
        guard Self.keys.contains(key) else { return super.object(forKey: key) }
        return Self.lock.withLock { Self.saved[key] } ?? volatileDomain(forName: UserDefaults.registrationDomain)[key]
    }
    override func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
    override func bool(forKey key: String) -> Bool { (object(forKey: key) as? NSNumber)?.boolValue ?? false }
    override func integer(forKey key: String) -> Int { (object(forKey: key) as? NSNumber)?.intValue ?? 0 }
    // Every other write is dropped: nothing a test does may reach the user's preferences.
    override func set(_ value: Any?, forKey key: String) { Self.lock.withLock { Self.saved[key] = value } }
    override func set(_ value: Bool, forKey key: String) { set(value as Any, forKey: key) }
    override func set(_ value: Int, forKey key: String) { set(value as Any, forKey: key) }
    override func removeObject(forKey key: String) { set(nil, forKey: key) }
}

/// A throwaway folder, an empty vault list and a working test keychain for each test.
class VaultTestCase: XCTestCase {
    let fm = FileManager.default
    private(set) var dir = ""
    private var alertTimer: Timer?
    /// Where `dir` is made.
    var parent: String { NSTemporaryDirectory() }

    override func setUpWithError() throws {
        continueAfterFailure = false
        try XCTUnwrap(TestIsolation.isActive ? true : nil, "Not isolated from the user's vaults")
        InMemoryDefaults.reset()
        AppDefaults.registerDefaults()
        AppDefaults.store.set(false, forKey: "showNotifications")
        VaultRegistry.shared.load()
        KeychainHelper.testKeychain = TestIsolation.keychain
        TestIsolation.authenticationError = nil
        TestIsolation.hdiutilReplacement = nil

        let path = parent + "/vgtest-\(UUID().uuidString)"
        try fm.createDirectory(atPath: path, withIntermediateDirectories: false)
        let real = try XCTUnwrap(realpath(path, nil))
        defer { free(real) }
        dir = String(cString: real)
    }

    override func tearDownWithError() throws {
        alertTimer?.invalidate()
        guard !dir.isEmpty else { return }
        TestIsolation.hdiutilReplacement = nil
        try detachImages()
        SparsebundleEngine.setImmutableRecursive(false, at: URL(fileURLWithPath: dir))
        try fm.removeItem(atPath: dir)
        VaultRegistry.shared.vaults.forEach { KeychainHelper.delete(for: $0.id) }
    }

    /// Detaches every image stored in this test's folder, wherever it is mounted.
    private func detachImages() throws {
        let info = try hdiutil(["info", "-plist"])
        let plist = try PropertyListSerialization.propertyList(from: info.output, format: nil) as? [String: Any]
        for image in plist?["images"] as? [[String: Any]] ?? []
        where (image["image-path"] as? String)?.contains(dir) == true {
            let devices = (image["system-entities"] as? [[String: Any]] ?? []).compactMap { $0["dev-entry"] as? String }
            if let disk = devices.min(by: { $0.count < $1.count }) { _ = try hdiutil(["detach", disk, "-force"]) }
        }
    }

    // MARK: Helpers

    /**
     * Presses the first of `titles` that an alert offers, for every alert until the test ends. An alert still open after 3 seconds fails the test and is closed: it would block for ever.
     */
    func answerAlerts(_ titles: [String], seen: @escaping (NSView) -> Void = { _ in }) {
        alertTimer?.invalidate()
        weak var current: NSWindow?
        var opened = Date()
        let timer = Timer(timeInterval: 0.1, repeats: true) { _ in
            guard let window = NSApp.modalWindow, window.isVisible, let content = window.contentView else { return }
            if window !== current { (current, opened) = (window, Date()) }
            seen(content)
            let buttons = self.subviews(NSButton.self, of: content)
            if let button = titles.lazy.compactMap({ title in buttons.first { $0.title == title && $0.isEnabled } }).first {
                button.performClick(nil)
            } else if Date().timeIntervalSince(opened) > 3 {
                XCTFail("an alert stayed open: \(buttons.map(\.title))")
                NSApp.abortModal()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        alertTimer = timer
    }

    func subviews<T: NSView>(_ type: T.Type, of view: NSView) -> [T] {
        ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { subviews(type, of: $0) }
    }

    /// Runs the main loop until `condition` holds.
    func waitUntil(_ what: String, timeout: TimeInterval = 60, _ condition: () -> Bool) {
        let end = Date() + timeout
        while !condition(), Date() < end { RunLoop.main.run(until: Date() + 0.05) }
        XCTAssertTrue(condition(), "timed out: \(what)")
    }

    @discardableResult
    func hdiutil(_ arguments: [String], stdin: String = "") throws -> (status: Int32, output: Data) {
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        input.fileHandleForWriting.write(Data(stdin.utf8))
        try input.fileHandleForWriting.close()
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, data)
    }

    /// Creates a file under the test folder, with its parents.
    @discardableResult
    func file(_ name: String, _ text: String) throws -> String {
        let path = dir + "/" + name
        try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try text.write(toFile: path, atomically: false, encoding: .utf8)
        return path
    }

    func text(_ name: String) throws -> String { try String(contentsOfFile: dir + "/" + name, encoding: .utf8) }

    func names(_ name: String = "") throws -> [String] { try fm.contentsOfDirectory(atPath: dir + "/" + name).sorted() }

    /// Runs one VaultManager operation and waits for its result.
    func result<T>(_ operation: (@escaping (Result<T, VaultError>) -> Void) -> Void) -> Result<T, VaultError> {
        var result: Result<T, VaultError>?
        let done = expectation(description: "completed")
        operation {
            XCTAssertTrue(Thread.isMainThread)
            result = $0
            done.fulfill()
        }
        wait(for: [done], timeout: 60)
        return result ?? .failure(.failed("timed out"))
    }

    func lock(_ name: String, confirm: Bool = true, progress: ((Double, String) -> Void)? = nil) -> (key: String, result: Result<VaultEntry, VaultError>) {
        var key = ""
        let outcome = result {
            VaultManager.shared.lock(folderPath: dir + "/" + name, confirmRecoveryKey: { key = $0; return confirm },
                                     progress: progress, completion: $0)
        }
        return (key, outcome)
    }

    /// First-time locks in progress, as saved for crash recovery.
    var interruptedLocks: [VaultEntry] {
        AppDefaults.store.data(forKey: "interruptedLocks").flatMap { try? JSONDecoder().decode([VaultEntry].self, from: $0) } ?? []
    }

    /// The state before a failed or cancelled lock: only the folder, unchanged, writable, and no record of a vault.
    func assertUntouched(_ name: String, files: [String: String], file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try names(), [name], "something was left next to the folder", file: file, line: line)
        XCTAssertEqual(try names(name), files.keys.sorted(), file: file, line: line)
        for (item, contents) in files {
            XCTAssertEqual(try text(name + "/" + item), contents, file: file, line: line)
            XCTAssertNoThrow(try contents.write(toFile: dir + "/\(name)/\(item)", atomically: false, encoding: .utf8), "not writable", file: file, line: line)
        }
        XCTAssertEqual(VaultRegistry.shared.vaults, [], file: file, line: line)
        XCTAssertEqual(interruptedLocks, [], file: file, line: line)
    }
}
