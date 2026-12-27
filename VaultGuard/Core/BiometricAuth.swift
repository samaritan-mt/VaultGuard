import LocalAuthentication
import os.log

private let log = OSLog(subsystem: "com.vaultguard", category: "BiometricAuth")

/// Touch ID or the Mac login password, with a fresh context for every request.
enum BiometricAuth {

    enum AuthError: Error, LocalizedError {
        case biometryNotAvailable
        case biometryLockout
        case userCancel
        case systemCancel
        case failed(Error)

        var errorDescription: String? {
            switch self {
            case .biometryNotAvailable: return "Neither Touch ID nor a Mac login password is available to confirm it is you."
            case .biometryLockout:
                return "Touch ID is locked after too many attempts. Use your Mac password instead."
            case .userCancel: return "Authentication was cancelled."
            case .systemCancel: return "Authentication was cancelled by the system."
            case .failed(let e): return e.localizedDescription
            }
        }
    }

    // MARK: - Availability check

    static func isAvailable() -> Bool {
        let ctx = LAContext()
        var error: NSError?
        return ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error)
    }

    // MARK: - Authenticate

    /// Creates a fresh LAContext and asks for Touch ID or the Mac password.
    /// Calls `completion` on the main queue.
    static func authenticate(
        reason: String,
        completion: @escaping (Result<LAContext, AuthError>) -> Void
    ) {
        let context = LAContext()
        context.localizedCancelTitle = "Cancel"

        context.evaluatePolicy(
            .deviceOwnerAuthentication,
            localizedReason: reason
        ) { success, rawError in
            DispatchQueue.main.async {
                if success {
                    os_log(.info, log: log, "Authentication succeeded")
                    completion(.success(context))
                    return
                }

                let error = rawError ?? LAError(.authenticationFailed)
                let nsErr = error as NSError

                let mapped: AuthError
                switch LAError.Code(rawValue: nsErr.code) {
                case .biometryLockout:
                    mapped = .biometryLockout
                    os_log(.error, log: log, "Touch ID lockout")
                case .userCancel, .appCancel:
                    mapped = .userCancel
                case .systemCancel:
                    mapped = .systemCancel
                case .biometryNotAvailable, .biometryNotEnrolled, .passcodeNotSet:
                    mapped = .biometryNotAvailable
                default:
                    mapped = .failed(error)
                    os_log(.error, log: log, "Authentication failed: %{public}@", nsErr.localizedDescription)
                }
                completion(.failure(mapped))
            }
        }
    }
}
