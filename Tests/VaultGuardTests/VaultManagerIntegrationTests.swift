import XCTest
@testable import VaultGuard

/// Whole operations on throwaway folders, with real encrypted images made by hdiutil.
final class VaultManagerIntegrationTests: VaultTestCase {

    // MARK: - A lock that does not finish must not cost any data

    func testKeychainFailureLeavesOriginalsIntact() throws {
        try file("Docs/a.txt", "secret")
        var missing: SecKeychain?
        XCTAssertEqual(SecKeychainOpen(dir + "/missing.keychain", &missing), errSecSuccess)
        KeychainHelper.testKeychain = try XCTUnwrap(missing)

        guard case .failure(.keychainError) = lock("Docs").result else { return XCTFail("expected a keychain error") }

        try assertUntouched("Docs", files: ["a.txt": "secret"])
    }

    func testCancellingAtTheRecoveryKeyChangesNothing() throws {
        try file("Docs/a.txt", "secret")
        guard case .failure(.cancelled) = lock("Docs", confirm: false).result else { return XCTFail("expected cancelled") }
        try assertUntouched("Docs", files: ["a.txt": "secret"])
    }

    func testCopyDamagedInsideTheVaultIsDetectedAndOriginalsStay() throws {
        try file("Docs/a.txt", "secret")
        var damaged = false
        let outcome = lock("Docs", progress: { _, status in
            guard status.hasPrefix("Verifying"), let id = self.interruptedLocks.first?.id else { return }
            // Same size, one different byte.
            damaged = (try? "secreT".write(toFile: "\(SparsebundleEngine.mountBase)/\(id.uuidString)/a.txt", atomically: false, encoding: .utf8)) != nil
        }).result

        XCTAssertTrue(damaged)
        guard case .failure(.integrityCheckFailed) = outcome else { return XCTFail("damage was not noticed: \(outcome)") }
        try assertUntouched("Docs", files: ["a.txt": "secret"])
    }

    func testExistingBundleIsNeverOverwritten() throws {
        try file("Docs/a.txt", "secret")
        try file("Docs.vaultguard/token", "someone else's vault")
        guard case .failure(.bundleExists) = lock("Docs").result else { return XCTFail("expected bundleExists") }
        XCTAssertEqual(try text("Docs.vaultguard/token"), "someone else's vault")
        XCTAssertEqual(try text("Docs/a.txt"), "secret")
    }

    // MARK: - Full cycle

    func testLockUnlockRelockRestoreKeepsEverything() throws {
        try file("Docs/a.txt", "secret")
        try file("Docs/sub/b.txt", "deeper")
        try fm.createSymbolicLink(atPath: dir + "/Docs/link", withDestinationPath: "sub/b.txt")
        try fm.createSymbolicLink(atPath: dir + "/Docs/dangling", withDestinationPath: "/nowhere")
        chmod(dir + "/Docs", 0o700)
        chmod(dir + "/Docs/sub", 0o750)
        func assertContents(line: UInt = #line) throws {
            XCTAssertEqual(try text("Docs/a.txt"), "secret", line: line)
            XCTAssertEqual(try text("Docs/sub/b.txt"), "deeper", line: line)
            XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: dir + "/Docs/link"), "sub/b.txt", line: line)
            XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: dir + "/Docs/dangling"), "/nowhere", line: line)
            XCTAssertEqual(FileTree.info(dir + "/Docs").map { $0.st_mode & 0o777 }, 0o700, line: line)
            XCTAssertEqual(FileTree.info(dir + "/Docs/sub").map { $0.st_mode & 0o777 }, 0o750, line: line)
        }

        let (key, locked) = lock("Docs")
        let vault = try locked.get()
        XCTAssertEqual(try names(), ["Docs.vaultguard"], "only the vault may be left")
        XCTAssertEqual(interruptedLocks, [])

        // The Keychain lost the key. The typed one opens the vault and is saved again, which restore needs below.
        KeychainHelper.delete(for: vault.id)
        try result { VaultManager.shared.unlock(vault: vault, recoveryKey: key, completion: $0) }.get()
        try assertContents()
        try file("Docs/new.txt", "added while unlocked")

        // An entry saved as locked although the vault is open is corrected too.
        VaultRegistry.shared.update(id: vault.id, state: .locked)
        VaultRegistry.shared.load()
        XCTAssertEqual(VaultRegistry.shared.vault(for: vault.id)?.state, .unlocked)

        // Locking the open folder again must close the same vault, without a new key.
        let again = lock("Docs")
        XCTAssertEqual(try again.result.get().id, vault.id)
        XCTAssertEqual(again.key, "")
        XCTAssertEqual(try names(), ["Docs.vaultguard"])

        try result { VaultManager.shared.restore(vault: vault, completion: $0) }.get()
        try assertContents()
        XCTAssertEqual(try text("Docs/new.txt"), "added while unlocked")
        XCTAssertEqual(try names(), ["Docs"])
        XCTAssertEqual(VaultRegistry.shared.vaults, [])
        XCTAssertFalse(KeychainHelper.isStored(for: vault.id))
    }

    func testFoldersThatDifferOnlyAfterADotGetSeparateVaults() throws {
        try file("Project v1.2/a.txt", "two")
        try file("Project v1.3/a.txt", "three")
        let second = lock("Project v1.2"), third = lock("Project v1.3")
        XCTAssertNoThrow(try second.result.get())
        XCTAssertNoThrow(try third.result.get())
        XCTAssertEqual(try names(), ["Project v1.2.vaultguard", "Project v1.3.vaultguard"])

        try result { VaultManager.shared.unlock(vault: try! third.result.get(), completion: $0) }.get()
        XCTAssertEqual(try text("Project v1.3/a.txt"), "three")
    }

    func testHardLinkOutsideTheFolderSurvives() throws {
        let outside = try file("outside.txt", "shared")
        try file("Docs/a.txt", "secret")
        try fm.linkItem(atPath: outside, toPath: dir + "/Docs/linked.txt")

        XCTAssertNoThrow(try lock("Docs").result.get())

        XCTAssertEqual(try names(), ["Docs.vaultguard", "outside.txt"])
        XCTAssertEqual(try text("outside.txt"), "shared")
        XCTAssertNoThrow(try file("outside.txt", "still writable"))
    }

    // MARK: - Keys

    func testRecoveryKeyAsShownOpensTheVaultWithoutTheApp() throws {
        try file("Docs/a.txt", "secret")
        let (key, locked) = lock("Docs")
        let vault = try locked.get()

        try fm.createDirectory(atPath: dir + "/mnt", withIntermediateDirectories: false)
        let attach = try hdiutil(["attach", dir + "/Docs.vaultguard", "-stdinpass", "-nobrowse", "-mountpoint", dir + "/mnt"], stdin: key)
        XCTAssertEqual(attach.status, 0)
        XCTAssertEqual(try text("mnt/a.txt"), "secret")

        XCTAssertEqual(try result { VaultManager.shared.recoveryKey(for: vault, completion: $0) }.get(), key, "shown again later")
    }

    func testVaultFromAnOlderVersionStillOpens() throws {
        // Old versions used 126 hex characters and, by accident, a newline as the passphrase.
        let old = String(repeating: "0123456789abcdef", count: 8).prefix(126)
        try SparsebundleEngine.hdiutilCreate(bundlePath: dir + "/Old.sparsebundle", sizeMB: 100, passphrase: Array((old + "\n").utf8)).get()
        try fm.moveItem(atPath: dir + "/Old.sparsebundle", toPath: dir + "/Old.vaultguard")
        let vault = VaultEntry(name: "Old", bundlePath: dir + "/Old.vaultguard", originalFolderPath: dir + "/Old")
        XCTAssertTrue(VaultRegistry.shared.register(vault))
        try KeychainHelper.store(passphrase: Array(old.utf8), for: vault.id).get()

        try result { VaultManager.shared.unlock(vault: vault, completion: $0) }.get()
        try file("Old/a.txt", "old")
        try result { VaultManager.shared.lock(vault: vault, completion: $0) }.get()
        XCTAssertEqual(try names(), ["Old.vaultguard"])
        try result { VaultManager.shared.unlock(vault: vault, recoveryKey: " \(old.uppercased())\n", completion: $0) }.get()
        XCTAssertEqual(try text("Old/a.txt"), "old")
    }

    func testWrongKeyDoesNotOpenTheVault() throws {
        try file("Docs/a.txt", "secret")
        let vault = try lock("Docs").result.get()
        let outcome = result { VaultManager.shared.unlock(vault: vault, recoveryKey: "AAAA-AAAA-AAAA-AAAA-AAAA-AAAA-AAAA-AAAA", completion: $0) }
        guard case .failure(.wrongKey) = outcome else { return XCTFail("expected wrongKey, got \(outcome)") }
        XCTAssertEqual(try names(), ["Docs.vaultguard"])
        XCTAssertEqual(VaultRegistry.shared.vault(for: vault.id)?.state, .locked)
    }

    func testFailedAuthenticationDoesNotRestore() throws {
        try file("Docs.vaultguard/token", "vault")
        let vault = VaultEntry(name: "Docs", bundlePath: dir + "/Docs.vaultguard", originalFolderPath: dir + "/Docs")
        XCTAssertTrue(VaultRegistry.shared.register(vault))
        try KeychainHelper.store(passphrase: [1], for: vault.id).get()
        TestIsolation.authenticationError = .userCancel

        guard case .failure(.biometricFailed(.userCancel)) = result({ VaultManager.shared.restore(vault: vault, completion: $0) }) else {
            return XCTFail("expected userCancel")
        }
        XCTAssertEqual(try names(), ["Docs.vaultguard"])
        XCTAssertTrue(KeychainHelper.isStored(for: vault.id))
    }

    func testOldVaultOpensWhenMacOSSpeaksAnotherLanguage() throws {
        try file("french.sh", """
        #!/bin/bash
        out=$(/usr/bin/hdiutil "$@" 2>&1); status=$?
        printf '%s\\n' "${out//Authentication error/Erreur d’authentification}" >&2
        exit $status
        """)
        chmod(dir + "/french.sh", 0o700)
        let old = String(repeating: "0123456789abcdef", count: 8).prefix(126)
        try SparsebundleEngine.hdiutilCreate(bundlePath: dir + "/Old.sparsebundle", sizeMB: 100, passphrase: Array((old + "\n").utf8)).get()
        try fm.moveItem(atPath: dir + "/Old.sparsebundle", toPath: dir + "/Old.vaultguard")
        let vault = VaultEntry(name: "Old", bundlePath: dir + "/Old.vaultguard", originalFolderPath: dir + "/Old")
        XCTAssertTrue(VaultRegistry.shared.register(vault))

        TestIsolation.hdiutilReplacement = dir + "/french.sh"
        try result { VaultManager.shared.unlock(vault: vault, recoveryKey: String(old), completion: $0) }.get()
        XCTAssertTrue(SparsebundleEngine.isMountPoint(dir + "/Old"))
    }

    /// Disk Utility's Unmount leaves the decrypted image attached.
    func testVaultUnmountedByHandIsClosedByLockAndCanBeReopened() throws {
        try file("Docs/a.txt", "secret")
        let (key, locked) = lock("Docs")
        let vault = try locked.get()
        func unlock() throws { try result { VaultManager.shared.unlock(vault: vault, recoveryKey: key, completion: $0) }.get() }
        func unmountByHand() throws {
            let process = try Process.run(URL(fileURLWithPath: "/usr/sbin/diskutil"), arguments: ["unmount", "force", dir + "/Docs"])
            process.waitUntilExit()
            XCTAssertFalse(SparsebundleEngine.isMountPoint(dir + "/Docs"))
        }
        func isAttached() throws -> Bool { String(decoding: try hdiutil(["info"]).output, as: UTF8.self).contains(dir) }

        try unlock()
        try unmountByHand()
        XCTAssertTrue(try isAttached())
        try unlock()
        XCTAssertEqual(try text("Docs/a.txt"), "secret")

        try unmountByHand()
        try result { VaultManager.shared.lock(vault: vault, completion: $0) }.get()
        XCTAssertFalse(try isAttached(), "Lock must not leave a decrypted image behind")
    }

    // MARK: - Removing a lost vault from the list

    func testOnlyAVaultThatIsReallyGoneCanBeForgotten() throws {
        try file("disk/Docs.vaultguard/token", "vault")
        let vault = VaultEntry(name: "Docs", bundlePath: dir + "/disk/Docs.vaultguard", originalFolderPath: dir + "/disk/Docs")
        XCTAssertTrue(VaultRegistry.shared.register(vault))
        func forget() -> Bool { (try? result { VaultManager.shared.forget(vault: vault, completion: $0) }.get()) != nil }

        XCTAssertFalse(forget(), "the vault is still there")
        XCTAssertEqual(rename(dir + "/disk", dir + "/unplugged"), 0)
        XCTAssertFalse(forget(), "its disk may only be unplugged")
        XCTAssertEqual(VaultRegistry.shared.vaults, [vault])

        XCTAssertEqual(rename(dir + "/unplugged", dir + "/disk"), 0)
        try fm.removeItem(atPath: dir + "/disk/Docs.vaultguard")
        XCTAssertTrue(forget())
        XCTAssertEqual(VaultRegistry.shared.vaults, [])
    }

    // MARK: - Things that change while a lock is running

    func testDiskMountedInsideTheFolderDuringTheKeyPromptIsNotTouched() throws {
        try file("Docs/a.txt", "secret")
        try fm.createDirectory(atPath: dir + "/Docs/disk", withIntermediateDirectories: false)
        XCTAssertEqual(try hdiutil(["create", "-size", "5m", "-fs", "HFS+", "-volname", "vgtest", dir + "/other.dmg"]).status, 0)

        let outcome = result {
            VaultManager.shared.lock(folderPath: dir + "/Docs", confirmRecoveryKey: { _ in
                let attach = try? self.hdiutil(["attach", self.dir + "/other.dmg", "-nobrowse", "-mountpoint", self.dir + "/Docs/disk"])
                return attach?.status == 0 && (try? self.file("Docs/disk/b.txt", "on the disk")) != nil
            }, completion: $0)
        }

        if case .success = outcome { XCTFail("locked a folder with a disk in it") }
        if case .failure(.cancelled) = outcome { XCTFail("the disk was not mounted") }
        XCTAssertTrue(SparsebundleEngine.isMountPoint(dir + "/Docs/disk"))
        XCTAssertEqual(try text("Docs/disk/b.txt"), "on the disk")
        XCTAssertNoThrow(try file("Docs/disk/b.txt", "still writable"))
        XCTAssertEqual(try text("Docs/a.txt"), "secret")
        XCTAssertNoThrow(try file("Docs/a.txt", "still writable"))
        XCTAssertEqual(try names(), ["Docs", "other.dmg"])
    }

    func testFolderThatDisappearsDuringALockIsRecoveredLater() throws {
        try file("disk/Docs/a.txt", "secret")
        var gone = false
        let outcome = lock("disk/Docs", progress: { _, status in
            // Like a disk that is pulled out.
            guard status.hasPrefix("Copying"), !gone else { return }
            gone = rename(self.dir + "/disk", self.dir + "/unplugged") == 0
        }).result
        XCTAssertTrue(gone)
        if case .success = outcome { XCTFail("cannot have worked") }
        XCTAssertEqual(interruptedLocks.map(\.originalFolderPath), [dir + "/disk/Docs"], "nobody would make the files writable again")

        try? fm.removeItem(atPath: dir + "/disk")
        XCTAssertEqual(rename(dir + "/unplugged", dir + "/disk"), 0)
        recover(try XCTUnwrap(AppDefaults.store.data(forKey: "interruptedLocks")), folder: "/disk/Docs")

        XCTAssertNoThrow(try file("disk/Docs/a.txt", "writable again"))
        XCTAssertEqual(try names("disk"), ["Docs"])
        XCTAssertEqual(interruptedLocks, [])
    }

    // MARK: - Restore onto files that are already there

    func testRestoreConflictKeepsBothCopies() throws {
        try file("Docs/photo.jpg", "from the vault")
        try file("Docs/same.txt", "same")
        let vault = try lock("Docs").result.get()
        try file("Docs/photo.jpg", "newer on disk")
        try file("Docs/same.txt", "same")

        try result { VaultManager.shared.restore(vault: vault, completion: $0) }.get()

        XCTAssertEqual(try names("Docs"), ["photo (from vault).jpg", "photo.jpg", "same.txt"])
        XCTAssertEqual(try text("Docs/photo.jpg"), "newer on disk")
        XCTAssertEqual(try text("Docs/photo (from vault).jpg"), "from the vault")
    }

    func testMergeKeepsEarlierConflictCopiesAndMergesSubfolders() throws {
        try file("vault/2023/a.txt", "vault")
        try file("vault/2023/only-vault.txt", "v")
        try file("disk/2023/a.txt", "disk")
        try file("disk/2023/a (from vault).txt", "earlier restore")
        try file("disk/2023/only-disk.txt", "d")

        let renamed = try VaultManager.shared.mergeRestore(from: URL(fileURLWithPath: dir + "/vault"), into: URL(fileURLWithPath: dir + "/disk"))

        XCTAssertEqual(renamed, 1)
        XCTAssertEqual(try names("disk/2023"), ["a (from vault 2).txt", "a (from vault).txt", "a.txt", "only-disk.txt", "only-vault.txt"])
        XCTAssertEqual(try text("disk/2023/a.txt"), "disk")
        XCTAssertEqual(try text("disk/2023/a (from vault).txt"), "earlier restore")
        XCTAssertEqual(try text("disk/2023/a (from vault 2).txt"), "vault")
    }

    func testRestoreNeverShowsAnIncompleteFileUnderItsRealName() throws {
        let size = 200 << 20
        try fm.createDirectory(atPath: dir + "/vault", withIntermediateDirectories: false)
        try Data(count: size).write(to: URL(fileURLWithPath: dir + "/vault/movie.mov"))
        let target = dir + "/disk/movie.mov"

        // A crash or power cut could come at any moment, so look all the time.
        var incomplete = 0, looks = 0
        let copied = DispatchSemaphore(value: 0), stopped = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInteractive).async {
            while copied.wait(timeout: .now()) == .timedOut {
                looks += 1
                if let info = FileTree.info(target), info.st_size != size { incomplete += 1 }
            }
            stopped.signal()
        }
        let outcome = Result { try VaultManager.shared.mergeRestore(from: URL(fileURLWithPath: dir + "/vault"), into: URL(fileURLWithPath: dir + "/disk")) }
        copied.signal()
        stopped.wait()

        XCTAssertNoThrow(try outcome.get())
        XCTAssertGreaterThan(looks, 100)
        XCTAssertEqual(incomplete, 0)
        XCTAssertEqual(try names("disk"), ["movie.mov"])
        XCTAssertTrue(try FileTree.sameItem(dir + "/vault/movie.mov", target))
    }

    func testPipesAndSocketsInAVaultDoNotBlockRestore() throws {
        try file("vault/a.txt", "secret")
        XCTAssertEqual(mkfifo(dir + "/vault/pipe", 0o600), 0)
        try makeSocket(in: dir + "/vault", name: "socket")

        // Not through VaultManager's queue: a hang there would take every later test with it.
        var outcome: Result<Int, Error>?
        let done = expectation(description: "restored")
        DispatchQueue.global().async { [dir] in
            let result = Result { try VaultManager.shared.mergeRestore(from: URL(fileURLWithPath: dir + "/vault"), into: URL(fileURLWithPath: dir + "/disk")) }
            DispatchQueue.main.async { outcome = result; done.fulfill() }
        }
        wait(for: [done], timeout: 10)
        XCTAssertNoThrow(try outcome?.get())
        XCTAssertEqual(try text("disk/a.txt"), "secret")
    }

    private func makeSocket(in folder: String, name: String) throws {
        // Socket addresses hold about 100 characters, so the path has to be relative.
        let before = fm.currentDirectoryPath
        XCTAssertTrue(fm.changeCurrentDirectoryPath(folder))
        defer { _ = fm.changeCurrentDirectoryPath(before) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: name.utf8) }
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        XCTAssertEqual(status, 0)
    }

    // MARK: - Crash recovery

    /// Takes the marker a real lock writes, then rebuilds the state a crash at that moment leaves behind.
    private func crashDuringLock() throws -> (marker: Data, vault: VaultEntry) {
        try file("Docs/a.txt", "secret")
        var marker: Data?
        var wasImmutable = false
        let vault = try lock("Docs", progress: { _, status in
            guard status.hasPrefix("Copying"), marker == nil else { return }
            marker = AppDefaults.store.data(forKey: "interruptedLocks")
            wasImmutable = (try? self.file("Docs/a.txt", "changed")) == nil
        }).result.get()
        XCTAssertTrue(wasImmutable, "originals must be protected during the copy")
        VaultRegistry.shared.remove(id: vault.id)
        return (try XCTUnwrap(marker, "a lock must be recorded before it copies"), vault)
    }

    private func recover(_ marker: Data, folder: String = "/Docs") {
        AppDefaults.store.set(marker, forKey: "interruptedLocks")
        let told = expectation(forNotification: .vaultLockInterrupted, object: nil) {
            $0.userInfo?["sourcePath"] as? String == self.dir + folder
        }
        // The app may answer the notification with an alert.
        answerAlerts(["OK"])
        VaultManager.shared.recoverInterruptedLocks()
        wait(for: [told], timeout: 20)
        RunLoop.main.run(until: Date() + 0.5)
    }

    func testInterruptedLockIsUndoneAtLaunch() throws {
        let (marker, vault) = try crashDuringLock()
        try fm.removeItem(atPath: dir + "/Docs.vaultguard")
        try file("Docs/a.txt", "secret")
        let partial = SparsebundleEngine.partialBundlePath(for: dir + "/Docs.vaultguard", vaultID: vault.id)
        try file((partial as NSString).lastPathComponent + "/token", "half a vault")
        SparsebundleEngine.setImmutableRecursive(true, at: URL(fileURLWithPath: dir + "/Docs"))
        XCTAssertThrowsError(try file("Docs/a.txt", "changed"))

        recover(marker)

        try assertUntouched("Docs", files: ["a.txt": "secret"])
    }

    /// The record of a failed lock can outlive it; the folder may have been locked again, and be open.
    func testStaleLockRecordNeitherDuplicatesAnOpenVaultNorReportsLeftovers() throws {
        try file("Docs/a.txt", "secret")
        let (key, locked) = lock("Docs")
        let vault = try locked.get()
        try result { VaultManager.shared.unlock(vault: vault, recoveryKey: key, completion: $0) }.get()
        let stale = VaultEntry(name: "Docs", bundlePath: dir + "/Docs.vaultguard", originalFolderPath: dir + "/Docs")

        for record in [stale, vault] {
            AppDefaults.store.set(try JSONEncoder().encode([record]), forKey: "interruptedLocks")
            let told = expectation(forNotification: .vaultLockInterrupted, object: nil)
            told.isInverted = true
            VaultManager.shared.recoverInterruptedLocks()
            wait(for: [told], timeout: 1)
            XCTAssertEqual(VaultRegistry.shared.vaults.map(\.id), [vault.id])
            XCTAssertEqual(interruptedLocks, [])
            XCTAssertEqual(try text("Docs/a.txt"), "secret")
        }
    }

    func testFinishedVaultMissingFromTheListIsRegisteredAgain() throws {
        let (marker, vault) = try crashDuringLock()
        recover(marker)
        XCTAssertEqual(VaultRegistry.shared.vaults.map(\.id), [vault.id])
        XCTAssertEqual(try names(), ["Docs.vaultguard"])
        XCTAssertEqual(interruptedLocks, [])
    }
}
