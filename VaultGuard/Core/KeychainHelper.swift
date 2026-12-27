import Foundation
import Security
import LocalAuthentication

/// Manages per-vault passphrases in Keychain.
/// Developer-signed builds use the data-protection keychain, where macOS itself demands Touch ID or the
/// Mac password. The free download has no Keychain entitlement, so it uses the login keychain: there only
/// the app asks (BiometricAuth), macOS does not enforce it.
/// Passphrases are stored as raw [UInt8] and MUST be zeroed after use.
enum KeychainHelper {

    // MARK: - Error

    enum KeychainError: Error, LocalizedError {
        case unableToCreateAccessControl
        case saveFailed(OSStatus)
        case notFound
        case retrievalFailed(OSStatus)
        case deletionFailed(OSStatus)

        var errorDescription: String? {
            switch self {
            case .unableToCreateAccessControl: return "Unable to create Keychain access control flags."
            case .saveFailed(let s): return "Keychain save failed: \(s)"
            case .notFound: return "No passphrase found for this vault."
            case .retrievalFailed(let s): return "Keychain retrieval failed: \(s)"
            case .deletionFailed(let s): return "Keychain deletion failed: \(s)"
            }
        }
    }

    /// Tests only: a throwaway keychain file that replaces both real keychains.
    static var testKeychain: SecKeychain?

    // MARK: - Store

    /// Stores a passphrase for the given vault UUID and confirms it is really there.
    /// - Parameters:
    ///   - passphrase: Raw passphrase bytes. Caller must zero after this call.
    ///   - vaultID: The vault's UUID (used as keychain key).
    static func store(passphrase: [UInt8], for vaultID: UUID) -> Result<Void, KeychainError> {
        guard let access = SecAccessControlCreateWithFlags(
            kCFAllocatorDefault,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly as CFTypeRef,
            [.userPresence],
            nil
        ) else {
            return .failure(.unableToCreateAccessControl)
        }

        // Delete any existing entry first to avoid duplicates.
        delete(for: vaultID)

        let data = NSMutableData(bytes: passphrase, length: passphrase.count)
        defer { data.resetBytes(in: NSRange(location: 0, length: data.length)) }

        var status = errSecMissingEntitlement
        if testKeychain == nil {
            var query = protectedQuery(for: vaultID)
            query[kSecValueData] = data
            query[kSecAttrAccessControl] = access
            status = SecItemAdd(query as CFDictionary, nil)
        }
        if status == errSecMissingEntitlement {
            // The default access list of a login-keychain item trusts only the app that created it.
            var query = baseQuery(for: vaultID)
            query[kSecValueData] = data
            query[kSecAttrSynchronizable] = false
            query[kSecAttrLabel] = "VaultGuard vault key"
            if let testKeychain { query[kSecUseKeychain] = testKeychain }
            status = SecItemAdd(query as CFDictionary, nil)
        }
        guard status == errSecSuccess else { return .failure(.saveFailed(status)) }
        guard isStored(for: vaultID) else { return .failure(.saveFailed(errSecItemNotFound)) }
        return .success(())
    }

    /// Looks for the item without reading its secret and without prompting.
    static func isStored(for vaultID: UUID) -> Bool {
        let silent = LAContext()
        silent.interactionNotAllowed = true
        return searchQueries(for: vaultID).contains { base in
            var query = base
            query[kSecReturnAttributes] = true
            query[kSecUseAuthenticationContext] = silent
            let status = SecItemCopyMatching(query as CFDictionary, nil)
            return status == errSecSuccess || status == errSecInteractionNotAllowed
        }
    }

    // MARK: - Retrieve

    /// Retrieves the passphrase bytes for a vault, authorised by the provided LAContext.
    /// The caller is responsible for zeroing the returned buffer after use.
    static func retrieve(for vaultID: UUID, context: LAContext, reason: String) -> Result<[UInt8], KeychainError> {
        context.localizedReason = reason
        for base in searchQueries(for: vaultID) {
            var query = base
            query[kSecReturnData] = true
            query[kSecUseAuthenticationContext] = context

            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            switch status {
            case errSecSuccess:
                guard let data = item as? Data else { return .failure(.retrievalFailed(errSecDecode)) }
                return .success([UInt8](data))
            case errSecItemNotFound, errSecMissingEntitlement:
                continue
            default:
                return .failure(.retrievalFailed(status))
            }
        }
        return .failure(.notFound)
    }

    // MARK: - Delete

    @discardableResult
    static func delete(for vaultID: UUID) -> Result<Void, KeychainError> {
        for query in searchQueries(for: vaultID) {
            let status = SecItemDelete(query as CFDictionary)
            guard [errSecSuccess, errSecItemNotFound, errSecMissingEntitlement].contains(status) else {
                return .failure(.deletionFailed(status))
            }
        }
        return .success(())
    }

    // MARK: - Private helpers

    private static func baseQuery(for vaultID: UUID) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrAccount: keychainKey(for: vaultID),
            kSecAttrService: "com.vaultguard"
        ]
    }

    private static func protectedQuery(for vaultID: UUID) -> [CFString: Any] {
        var query = baseQuery(for: vaultID)
        query[kSecUseDataProtectionKeychain] = true
        return query
    }

    /// Both places a key can live: the data-protection keychain first, then the login keychain.
    private static func searchQueries(for vaultID: UUID) -> [[CFString: Any]] {
        var login = baseQuery(for: vaultID)
        if let testKeychain {
            login[kSecMatchSearchList] = [testKeychain]
            return [login]
        }
        return [protectedQuery(for: vaultID), login]
    }

    private static func keychainKey(for vaultID: UUID) -> String {
        "vault-\(vaultID.uuidString)"
    }
}

// MARK: - Passphrase generation

extension KeychainHelper {
    /// 160 random bits as uppercase base32 in 8 dash-separated groups of 4.
    /// This is also the recovery key the user writes down; the dashes are part of the passphrase.
    /// The caller must zero the returned bytes after use.
    static func generatePassphrase() -> Result<[UInt8], Error> {
        var raw = [UInt8](repeating: 0, count: 20)
        defer { secureZero(&raw) }
        let status = SecRandomCopyBytes(kSecRandomDefault, raw.count, &raw)
        guard status == errSecSuccess else {
            return .failure(NSError(domain: NSOSStatusErrorDomain, code: Int(status)))
        }
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".utf8)
        var out = [UInt8]()
        out.reserveCapacity(39)
        for i in 0..<32 {
            if i > 0 && i % 4 == 0 { out.append(UInt8(ascii: "-")) }
            let bit = i * 5
            let next = bit / 8 + 1 < raw.count ? Int(raw[bit / 8 + 1]) : 0
            let pair = Int(raw[bit / 8]) << 8 | next
            out.append(alphabet[(pair >> (11 - bit % 8)) & 31])
        }
        return .success(out)
    }

    /// Turns a typed recovery key into the exact passphrase bytes: forgives spaces, case and missing dashes.
    /// Vaults made by older versions use a long lowercase hex passphrase.
    static func normalizeRecoveryKey(_ typed: String) -> [UInt8] {
        let compact = typed.filter { !$0.isWhitespace }
        if compact.count > 100, compact.allSatisfy({ $0.isASCII && $0.isHexDigit }) {
            return Array(compact.lowercased().utf8)
        }
        let chars = Array(compact.uppercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) })
        guard chars.count == 32 else { return Array(compact.utf8) }
        return Array(stride(from: 0, to: 32, by: 4).map { String(chars[$0..<$0 + 4]) }.joined(separator: "-").utf8)
    }
}

// MARK: - Secure zero utility

extension KeychainHelper {
    /// Zeros a mutable byte buffer in a way the compiler cannot optimise away.
    static func secureZero(_ buffer: inout [UInt8]) {
        memset_s(&buffer, buffer.count, 0, buffer.count)
    }
}
