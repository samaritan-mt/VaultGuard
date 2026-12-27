import XCTest
import LocalAuthentication
@testable import VaultGuard

final class KeychainHelperTests: VaultTestCase {

    func testNewKeyHasTheDocumentedFormatAndSurvivesSloppyTyping() throws {
        var seen = Set<String>()
        for _ in 0..<500 {
            let bytes = try KeychainHelper.generatePassphrase().get()
            let key = String(decoding: bytes, as: UTF8.self)
            XCTAssertNotNil(key.range(of: "^([A-Z2-7]{4}-){7}[A-Z2-7]{4}$", options: .regularExpression), key)
            XCTAssertTrue(seen.insert(key).inserted)
            XCTAssertEqual(KeychainHelper.normalizeRecoveryKey(" " + key.lowercased().replacingOccurrences(of: "-", with: " ") + "\n"), bytes)
        }
        XCTAssertEqual(Set(seen.joined()).count, 33, "all 32 letters and the dash are used")
    }

    func testStoreRetrieveDelete() throws {
        let id = UUID()
        func retrieve() -> Result<[UInt8], KeychainHelper.KeychainError> {
            KeychainHelper.retrieve(for: id, context: LAContext(), reason: "test")
        }
        try KeychainHelper.store(passphrase: [1, 2, 3], for: id).get()
        try KeychainHelper.store(passphrase: [4, 5], for: id).get()
        XCTAssertEqual(try retrieve().get(), [4, 5])
        XCTAssertFalse(KeychainHelper.isStored(for: UUID()))

        try KeychainHelper.delete(for: id).get()
        XCTAssertFalse(KeychainHelper.isStored(for: id))
        guard case .failure(.notFound) = retrieve() else { return XCTFail("expected notFound") }
        XCTAssertNoThrow(try KeychainHelper.delete(for: id).get(), "deleting twice is harmless")
    }

    func testSecureZeroErasesBuffer() {
        var buffer: [UInt8] = [1, 2, 3]
        KeychainHelper.secureZero(&buffer)
        XCTAssertEqual(buffer, [0, 0, 0])
    }
}
