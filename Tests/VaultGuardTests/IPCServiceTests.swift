import XCTest
@testable import VaultGuard

/// Any web page can open a vaultguard:// URL, so these are the app's outer defences.
final class IPCServiceTests: VaultTestCase {

    /// The path that would be locked, with `dir/home` standing in for the user's home; nil if refused.
    private func validated(_ path: String) -> String? {
        try? IPCService.validate(path: path, home: dir + "/home").path
    }

    // MARK: - URLs

    func testPathsSurviveTheURLExactly() throws {
        let odd = ["/a b", "/a&path=/etc", "/a+b", "/100%", "/%2e%2e", "/a#b", "/😀👩‍💻", "/a\nb", "/Saad’s", "/a?b=c;d", "/é", "/e\u{301}"]
        guard case .lock(let got)? = IPCService.parse(try requestURL("lock", odd)) else { return XCTFail("not parsed") }
        XCTAssertEqual(got.map { Array($0.utf8) }, odd.map { Array($0.utf8) })
        XCTAssertEqual(IPCService.parse(try requestURL("restore", ["/x"])), .restore("/x"))
    }

    func testMalformedURLsAreIgnored() throws {
        for bad in ["vaultguard://lock", "vaultguard://lock?path=", "vaultguard://lock?path", "vaultguard://wipe?path=/x",
                    "http://lock?path=/x", "vaultguard:lock?path=/x", "vaultguard://restore?path=/a&path=/b",
                    "vaultguard://lock?path=/a%00b", "vaultguard://lock?PATH=/x", "vaultguard://lock?path=/a&path="] {
            XCTAssertNil(IPCService.parse(try XCTUnwrap(URL(string: bad))), bad)
        }
    }

    func testInvisibleCharactersCannotFakeAlertText() {
        XCTAssertEqual(VaultActions.displayable("/a\nb\u{202E}c👩‍💻"), "/a\u{FFFD}b\u{FFFD}c👩‍💻")
    }

    // MARK: - Paths

    func testItemsInsideHomeAreAccepted() throws {
        let path = try file("home/docs/a.txt", "x")
        XCTAssertEqual(validated(path), path)
        XCTAssertEqual(validated(dir + "/home/docs/../docs/"), dir + "/home/docs", "`..` is resolved")
    }

    func testHomeItselfIsRefusedHoweverItIsWritten() throws {
        try file("home/docs/a.txt", "x")
        for path in ["/home", "/home/", "/home/.", "/home/docs/.."] { XCTAssertNil(validated(dir + path), path) }
    }

    func testItemsOutsideHomeAreRefused() throws {
        try file("home/docs/a.txt", "x")
        try file("home2/a.txt", "x")
        for path in ["/etc/hosts", dir + "/home/../home2", dir + "/home2", dir, "docs", "", dir + "/home/missing"] {
            XCTAssertNil(validated(path), path)
        }
    }

    func testSymlinksCannotLeadOutOfHome() throws {
        try file("home/docs/a.txt", "x")
        try file("outside/a.txt", "x")
        try fm.createSymbolicLink(atPath: dir + "/home/out", withDestinationPath: dir + "/outside")
        try fm.createSymbolicLink(atPath: dir + "/home/in", withDestinationPath: dir + "/home/docs")
        XCTAssertNil(validated(dir + "/home/out"), "the link itself")
        XCTAssertNil(validated(dir + "/home/out/a.txt"), "through a linked parent")
        XCTAssertNil(validated(dir + "/home/in"), "a link inside home")
        XCTAssertEqual(validated(dir + "/home/in/a.txt"), dir + "/home/docs/a.txt", "resolved to the real place")
    }

    func testVaultsAndTheirContentsAreRefused() throws {
        let inside = try file("home/V.vaultguard/bands/0", "x")
        XCTAssertNil(validated(inside))
        XCTAssertNil(validated(dir + "/home/V.vaultguard"))
    }

    func testFoldersTheAccountNeedsAreRefused() throws {
        try file("home/Library/Keychains/login.keychain-db", "x")
        try file("home/Library/Preferences/a.plist", "x")
        for path in ["/home/Library/Keychains", "/home/Library/Preferences", "/home/Library"] {
            XCTAssertNil(validated(dir + path), path)
        }
    }

    // MARK: - Loose files

    func testWrappingFilesCanBeUndone() throws {
        let a = URL(fileURLWithPath: try file("a.txt", "A")), b = URL(fileURLWithPath: try file("b.txt", "B"))
        let wrapper = try IPCService.wrap([a, b])
        XCTAssertEqual(try names(), [wrapper.folder.lastPathComponent])
        XCTAssertNil(IPCService.unwrap(wrapper))
        XCTAssertEqual(try names(), ["a.txt", "b.txt"])
        XCTAssertEqual(try text("a.txt") + text("b.txt"), "AB")
    }

    func testMovingBackNeverOverwrites() throws {
        let wrapper = try IPCService.wrap([URL(fileURLWithPath: try file("a.txt", "old"))])
        try file("a.txt", "new")
        XCTAssertNotNil(IPCService.unwrap(wrapper))
        XCTAssertEqual(try text("a.txt"), "new")
        XCTAssertEqual(try text("a/a.txt"), "old")
    }

    func testFailedWrapMovesEverythingBack() throws {
        let a = URL(fileURLWithPath: try file("p/a.txt", "1")), clash = URL(fileURLWithPath: try file("q/a.txt", "2"))
        XCTAssertThrowsError(try IPCService.wrap([a, clash]))
        XCTAssertEqual(try names("p"), ["a.txt"])
        XCTAssertEqual(try names("q"), ["a.txt"])
    }

    func testWrapperAvoidsTheNameOfAnExistingVault() throws {
        let a = URL(fileURLWithPath: try file("a.txt", "x"))
        try file("a.vaultguard/token", "vault")
        XCTAssertEqual(try IPCService.wrap([a]).folder.lastPathComponent, "a 1")
    }
}

/// Same construction as FinderSync.
private func requestURL(_ action: String, _ paths: [String]) throws -> URL {
    var parts = URLComponents()
    parts.scheme = "vaultguard"
    parts.host = action
    parts.queryItems = paths.map { URLQueryItem(name: "path", value: $0) }
    return try XCTUnwrap(parts.url)
}

/// Requests from the URL to the last alert. They need files in the real home, because others are refused.
final class LockRequestTests: VaultTestCase {
    override var parent: String { NSHomeDirectory() + "/Library/Caches" }

    override func setUpWithError() throws {
        try super.setUpWithError()
        IPCService.shared.start()
    }

    private func text(of view: NSView) -> String {
        subviews(NSTextField.self, of: view).map(\.stringValue).joined(separator: "\n")
    }

    func testAsksWithTheFullPathAndCancelLeavesTheFileAlone() throws {
        let item = try file("a & b’s.txt", "A")
        var seen: [String] = []
        answerAlerts(["Cancel"]) { seen.append(self.text(of: $0)) }

        IPCService.shared.open(try requestURL("lock", [item]))
        waitUntil("one question") { !seen.isEmpty && VaultActions.isIdle }

        XCTAssertEqual(seen.count, 1)
        XCTAssertTrue(seen[0].contains(item), seen[0])
        XCTAssertEqual(try names(), ["a & b’s.txt"])
        XCTAssertEqual(try text("a & b’s.txt"), "A")
        XCTAssertEqual(VaultRegistry.shared.vaults, [])
    }

    func testOpenVaultSentTogetherWithAFileKeepsItsContents() throws {
        try file("Docs/a.txt", "secret")
        let (key, locked) = lock("Docs")
        let vault = try locked.get()
        try result { VaultManager.shared.unlock(vault: vault, recoveryKey: key, completion: $0) }.get()
        try file("other.txt", "other")

        var alerts = 0
        answerAlerts(["Lock", "Lock Anyway", "Cancel", "OK"]) { _ in alerts += 1 }
        IPCService.shared.open(try requestURL("lock", [dir + "/Docs", dir + "/other.txt"]))
        waitUntil("the request to end") { alerts > 0 && VaultActions.isIdle }

        XCTAssertEqual(try text("other.txt"), "other")
        XCTAssertEqual(try names(), ["Docs", "Docs.vaultguard", "other.txt"])
        // Open it afresh: only what is really in the vault counts.
        try result { VaultManager.shared.lock(vault: vault, completion: $0) }.get()
        XCTAssertEqual(try names(), ["Docs.vaultguard", "other.txt"])
        try result { VaultManager.shared.unlock(vault: vault, recoveryKey: key, completion: $0) }.get()
        XCTAssertEqual(try text("Docs/a.txt"), "secret")
    }

    private func confirmKey() -> Bool? {
        var saved: Bool?
        DispatchQueue.global().async {
            let answer = VaultActions.confirmRecoveryKey(for: "Docs")("ABCD-EFGH-IJKL-MNOP-QRST-UVWX-YZ23-4567")
            DispatchQueue.main.async { saved = answer }
        }
        waitUntil("the answer", timeout: 10) { saved != nil && NSApp.modalWindow == nil }
        return saved
    }

    func testRecoveryKeyMustBeTickedAsSavedBeforeContinuing() {
        var continueStates: [Bool] = []
        answerAlerts(["Continue"]) { content in
            XCTAssertTrue(self.text(of: content).contains("ABCD-EFGH-IJKL-MNOP-QRST-UVWX-YZ23-4567"))
            let buttons = self.subviews(NSButton.self, of: content)
            func isEnabled() -> Bool { buttons.first { $0.title == "Continue" }?.isEnabled ?? false }
            continueStates.append(isEnabled())
            buttons.first { $0.title == "I have saved this key" }?.performClick(nil)
            continueStates.append(isEnabled())
        }
        let saved = confirmKey()
        XCTAssertEqual(continueStates, [false, true])
        XCTAssertEqual(saved, true)
    }

    /// Uses Select All, not Paste, so the clipboard of whoever runs the tests is left alone.
    func testKeyboardShortcutsWorkInTheRecoveryKeyField() throws {
        let vault = VaultEntry(name: "Docs", bundlePath: dir + "/Docs.vaultguard", originalFolderPath: dir + "/Docs")
        var selected: NSRange?
        answerAlerts(["Cancel"]) { content in
            guard selected == nil, let window = content.window,
                  let field = self.subviews(NSSecureTextField.self, of: content).first else { return }
            field.stringValue = "ABCD"
            window.makeFirstResponder(field)
            let editor = field.currentEditor()
            editor?.selectedRange = NSRange(location: 0, length: 0)
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                            windowNumber: window.windowNumber, context: nil, characters: "a",
                                            charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0) {
                NSApp.sendEvent(event)
            }
            selected = editor?.selectedRange
        }
        VaultActions.unlockWithRecoveryKey(vault)
        XCTAssertEqual(selected, NSRange(location: 0, length: 4), "Command-A did nothing")

        let items = NSApp.mainMenu?.items.flatMap { $0.submenu?.items ?? [] } ?? []
        XCTAssertTrue(items.contains { $0.keyEquivalent == "v" && $0.action == #selector(NSText.paste(_:)) })
    }

    func testAutoLockClosesAnUnansweredRecoveryKeyAsCancelled() {
        var asked = false
        answerAlerts(["OK"]) { content in
            guard !asked, self.subviews(NSButton.self, of: content).contains(where: { $0.title == "Continue" }) else { return }
            asked = true
            VaultActions.dismissRecoveryKey()
        }
        XCTAssertEqual(confirmKey(), false)
    }
}
