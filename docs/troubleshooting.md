# Troubleshooting

This page describes the error strings defined by VaultGuard's vault, biometric and Keychain code, and the error dialogs raised by the main app's IPC service. Values in angle brackets are supplied at runtime. The dialogs below are shown by the main app, not by the Finder extension.

## Vault errors

| Message | Meaning and what to do |
| --- | --- |
| `Passphrase generation failed: <error>` | Secure random generation failed: `SecRandomCopyBytes` returned a failure status. Retry; the source does not identify a more specific remedy. |
| `hdiutil error: <message>` | The sparsebundle operation failed. Causes in the code include failure to launch the process, its 300-second timeout, a copy or rename failure, or (during restore) successful file restoration followed by failure to delete the bundle. Read the supplied detail. For the last case, files were restored and the detail gives the bundle path to remove manually. |
| `APFS error: <message>` | An APFS operation failed. The code can report, for example, `Volume did not mount within timeout`. Read the supplied detail and retry only when the underlying condition is resolved. |
| `Integrity check failed: <message>` | The sparsebundle check detected `Items missing from vault` or `Byte count mismatch`. Keep the source and vault intact; do not treat the check as successful. |
| `Secure deletion error: <message>` | Defined by `VaultError`, but this case is never raised by the current code. Secure-delete failures are ignored and do not produce this message or a warning. |
| `The source folder could not be found.` | The requested source path does not exist when locking starts. Locate or restore the folder, then retry. |
| `The .vaultguard bundle could not be found.` | Restore could not find the vault bundle at its registered path. Check whether it was moved or deleted and locate the correct bundle. |
| `The encrypted APFS volume could not be found.` | The APFS vault entry has no volume UUID. The code does not provide a more specific cause; avoid deleting vault data and check that the correct registered vault is selected. |
| `The vault is already unlocked. Please lock it first.` | The requested operation requires a locked vault. Lock it first. |
| `The vault is not currently mounted. Please unlock it first.` | Defined by `VaultError`, but never raised by the current code; it is not a displayed error. |
| `Permission check failed: <message>` | The pre-lock permission check could not enumerate folder contents, found an immutable item, or found an item not owned by the current user. Follow the detail: grant access, unlock the item in Finder Get Info, or address ownership, then retry. |

## Touch ID errors

These authentication errors can be wrapped in a vault error. Locking does not request Touch ID. Touch ID errors can reach an error dialog through Restore; failed unlock/lock results from the menu bar and Settings are ignored and are silent.

| Message | Meaning and what to do |
| --- | --- |
| `Touch ID is not available on this device.` | macOS reports biometrics unavailable or unenrolled. Check device support and enroll Touch ID in System Settings. |
| `Touch ID is locked. Please re-authenticate in System Settings.` | macOS reported biometric lockout. Re-authenticate in System Settings as prompted. |
| `Authentication was cancelled.` | User or app cancelled authentication. Start the operation again and complete the prompt. |
| `Authentication was cancelled by the system.` | macOS cancelled authentication. Retry the operation. |
| `<system localized error>` | Other LocalAuthentication errors use the system-provided localized description. Follow any instructions in that description; cause beyond it is not known here. |

## Keychain errors

| Message | Meaning and what to do |
| --- | --- |
| `Unable to create Keychain access control flags.` | The app could not create the biometric Keychain access control. Check Touch ID configuration and retry. |
| `Keychain save failed: <status>` | Keychain rejected storing the passphrase with the reported status. Preserve the source data and follow the status before retrying. |
| `No passphrase found for this vault.` | No matching passphrase item was found. The item is restricted to the currently enrolled fingerprints (`.biometryCurrentSet`); changing enrolled fingerprints may invalidate it (likely explanation, not tested). Confirm you selected the right vault; keep the vault intact. |
| `Keychain retrieval failed: <status>` | Keychain could not retrieve the passphrase with the reported status. Complete any authentication prompt and retry; do not delete the vault. |
| `Keychain deletion failed: <status>` | Defined by `KeychainHelper`, but deletion results are ignored by callers, so this message is not shown. |

## Main-app error dialogs

These `showError` titles are dialogs in the main app, not the Finder extension.

| Title | Meaning and what to do |
| --- | --- |
| `Cannot Lock` | The selected path could not be wrapped as a folder; the detail may say `Item not found at path.` Select an existing item and retry. |
| `Cannot Lock "<name>"` | The requested item is outside the Home directory or is the entire Home folder. Choose a folder inside Home; the entire Home folder cannot be locked. |
| `Cannot Lock Items` | Creating a bundle folder or moving a selected item failed. On a move failure the code attempts to move already-moved items back and remove the bundle folder. Read the detail and verify the originals are present before retrying. |
| `Not Enough Space` | The preflight estimate found insufficient available space for the selected engine. Free the amount stated in the detail, then retry. |
| `Lock Failed` | Locking failed; the detail contains the underlying error. Follow its corresponding entry above. |
| `Restore Failed` | Restore failed, or no registered vault matched the selected path. This dialog can be triggered from the menu bar as well as the Finder command. Read the detail, select the correct registered vault if applicable, and keep the vault intact until restore succeeds. |
