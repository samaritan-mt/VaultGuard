import XCTest
@testable import VaultGuard

final class VaultRegistryTests: VaultTestCase {
    private let registry = VaultRegistry.shared

    func testEntriesSurviveARelaunch() {
        let entry = VaultEntry(name: "Docs", bundlePath: "/x/Docs.vaultguard", originalFolderPath: "/x/Docs")
        XCTAssertTrue(registry.register(entry))
        XCTAssertTrue(registry.register(entry), "registering twice is harmless")
        registry.load()
        XCTAssertEqual(registry.vaults, [entry])
        XCTAssertEqual(registry.vault(forPath: "/x/Docs.vaultguard/bands/0"), entry)
        XCTAssertNil(registry.vault(forPath: "/x/Docs.vaultguard2"))

        registry.remove(id: entry.id)
        registry.load()
        XCTAssertEqual(registry.vaults, [])
    }

    func testStaleUnlockedStateIsCorrectedAtLoad() throws {
        // As saved by an older version, then a restart: the folder exists but nothing is mounted there.
        try file("Docs/a.txt", "x")
        let json = """
        [{"id":"\(UUID())","name":"Docs","engineType":"sparsebundle","bundlePath":"\(dir)/Docs.vaultguard","originalFolderPath":"\(dir)/Docs","state":"unlocked"}]
        """
        AppDefaults.store.set(Data(json.utf8), forKey: "vaultRegistry")
        registry.load()
        XCTAssertEqual(registry.vaults.map(\.state), [.locked])
    }

    func testUnreadableListIsNotOverwrittenAndBlocksNewVaults() throws {
        let garbage = Data("garbage".utf8)
        AppDefaults.store.set(garbage, forKey: "vaultRegistry")
        registry.load()
        XCTAssertFalse(registry.isReadable)
        XCTAssertFalse(registry.register(VaultEntry(name: "n", bundlePath: "/b", originalFolderPath: "/o")))

        try file("Docs/a.txt", "secret")
        XCTAssertThrowsError(try lock("Docs").result.get())

        try assertUntouched("Docs", files: ["a.txt": "secret"])
        XCTAssertEqual(AppDefaults.store.data(forKey: "vaultRegistry"), garbage)
    }

    func testEntryThatCannotBeReadIsKeptAndDoesNotHideTheOthers() throws {
        let good = VaultEntry(name: "Docs", bundlePath: "/x/Docs.vaultguard", originalFolderPath: "/x/Docs")
        // An engine that existed in older versions.
        let bad: NSDictionary = ["id": UUID().uuidString, "name": "Big", "engineType": "apfsVolume", "state": "locked",
                                 "apfsVolumeUUID": "12345678-1234-1234-1234-123456789ABC", "originalFolderPath": "/x/Big"]
        let goodJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(good))
        AppDefaults.store.set(try JSONSerialization.data(withJSONObject: [bad, goodJSON]), forKey: "vaultRegistry")

        registry.load()
        XCTAssertEqual(registry.vaults, [good])

        XCTAssertTrue(registry.register(VaultEntry(name: "New", bundlePath: "/x/New.vaultguard", originalFolderPath: "/x/New")))
        let saved = try JSONSerialization.jsonObject(with: XCTUnwrap(AppDefaults.store.data(forKey: "vaultRegistry"))) as? [NSDictionary]
        XCTAssertEqual(saved?.count, 3)
        XCTAssertEqual(saved?.contains(bad), true, "the entry's data was lost")
    }

    func testDefaultsAreOnUntilTheUserChangesThem() {
        InMemoryDefaults.reset()
        AppDefaults.registerDefaults()
        XCTAssertEqual(AppDefaults.store.integer(forKey: "autoLockInterval"), 15)
        for key in ["autoLockOnSleep", "autoLockOnScreenSaver", "showNotifications"] {
            XCTAssertTrue(AppDefaults.store.bool(forKey: key), key)
        }
        AppDefaults.store.set(false, forKey: "autoLockOnSleep")
        AppDefaults.registerDefaults()
        XCTAssertFalse(AppDefaults.store.bool(forKey: "autoLockOnSleep"))
    }
}
