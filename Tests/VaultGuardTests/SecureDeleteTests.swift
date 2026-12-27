import XCTest
@testable import VaultGuard

final class SecureDeleteTests: VaultTestCase {

    func testDeletesReadOnlyAndNestedItemsButNothingBehindALink() throws {
        try file("outside/keep.txt", "keep")
        try file("Docs/sub/a.txt", "secret")
        chmod(dir + "/Docs/sub/a.txt", 0o400)
        chmod(dir + "/Docs/sub", 0o500)
        try fm.createSymbolicLink(atPath: dir + "/Docs/link", withDestinationPath: dir + "/outside")

        XCTAssertNoThrow(try SecureDelete.deleteDirectory(at: URL(fileURLWithPath: dir + "/Docs")).get())

        XCTAssertEqual(try names(), ["outside"])
        XCTAssertEqual(try text("outside/keep.txt"), "keep")
    }

    func testOverwriteReplacesTheContents() throws {
        let path = try file("a.txt", "original secret content")
        SecureDelete.overwriteFile(at: URL(fileURLWithPath: path))
        let after = try Data(contentsOf: URL(fileURLWithPath: path))
        XCTAssertEqual(after.count, 23)
        XCTAssertNotEqual(after, Data("original secret content".utf8))
    }

    func testOverwriteLeavesHardLinkedFilesAlone() throws {
        let path = try file("a.txt", "shared")
        try fm.linkItem(atPath: path, toPath: dir + "/b.txt")
        SecureDelete.overwriteFile(at: URL(fileURLWithPath: path))
        XCTAssertEqual(try text("b.txt"), "shared")
    }
}
