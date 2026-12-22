# Troubleshooting

This page covers error messages defined by VaultGuard's vault, Touch ID and Keychain code, plus dialogs raised by the Finder integration. Text in angle-bracketed placeholders represents a value supplied at runtime; the app may show a more specific underlying system error.

## Vault and operation errors

| Message | Meaning and what to do |
| --- | --- |
| `Passphrase generation failed: <error>` | Secure random passphrase generation failed. Cause not known from the displayed message. Retry; if it persists, restart the app and seek support with the full error. |
| `hdiutil error: <message>` | The sparsebundle disk-image operation failed. Cause not known without the hdiutil detail. Check that the bundle and destination are accessible and that there is sufficient free space; follow the supplied detail. |
| `APFS error: <message>` | An encrypted APFS operation failed. Cause not known without the APFS detail. Check the supplied detail and available disk space, then retry. |
| `Integrity check failed: <message>` | A vault integrity check failed. Cause not known without the check detail. Do not delete the original data or vault; preserve both and seek support with the full message. |
| `Secure deletion error: <message>` | Secure deletion failed. Cause not known without the supplied detail. Keep the original and vault data intact and follow the detail; do not assume the original was securely removed. |
| `The source folder could not be found.` | The folder path no longer resolves. Restore the folder to its original location or select the correct existing folder, then retry. |
| `The .vaultguard bundle could not be found.` | The vault bundle path is missing. Check whether it was moved or deleted and restore it to the expected location before retrying. |
| `The encrypted APFS volume could not be found.` | The registered APFS volume UUID is absent from the vault entry. Cause not known. Avoid deleting data; restart the app and seek support. |
| `The vault is already unlocked. Please lock it first.` | An operation requiring a locked vault was requested while it is unlocked. Lock it first, then retry. |
| `The vault is not currently mounted. Please unlock it first.` | An operation requiring a mounted vault was requested while it is locked. Unlock it first. |
| `Permission check failed: <message>` | Folder permission/ownership validation failed. The detail may say contents cannot be read, an item is immutable, or an item is not owned by you. Grant read/write access, unlock immutable items in Finder Get Info, or correct ownership as appropriate; retry afterward. |

## Touch ID errors

| Message | Meaning and what to do |
| --- | --- |
| `Touch ID is not available on this device.` | Touch ID is unavailable or not enrolled according to macOS. Check that the Mac supports Touch ID and configure/enroll it in System Settings, then retry. |
| `Touch ID is locked. Please re-authenticate in System Settings.` | macOS reports a biometric lockout. Re-authenticate in System Settings as prompted, then retry. |
| `Authentication was cancelled.` | The user or app cancelled the authentication. Start the operation again and complete the Touch ID prompt. |
| `Authentication was cancelled by the system.` | The system cancelled the authentication. Retry; if it persists, check system state and try again later. |
| `<system localized error>` | An unclassified LocalAuthentication error is surfaced using its system-provided localized description. Cause not known from this message alone. Follow any system guidance and retry. |

## Keychain errors

| Message | Meaning and what to do |
| --- | --- |
| `Unable to create Keychain access control flags.` | The app could not create the biometric Keychain access control. Cause not known. Check that Touch ID is configured and retry; if it persists, seek support. |
| `Keychain save failed: <status>` | macOS rejected saving the passphrase in Keychain. Cause not known from the status alone. Check Touch ID/Keychain availability and retry; preserve the source data if vault creation did not complete. |
| `No passphrase found for this vault.` | No Keychain passphrase is stored for this vault. Cause not known. Do not remove or overwrite the vault; check that you selected the correct vault and seek support. |
| `Keychain retrieval failed: <status>` | Keychain could not retrieve the passphrase. Cause not known from the status alone. Complete Touch ID if prompted and retry; do not delete the vault. |
| `Keychain deletion failed: <status>` | Keychain rejected deletion of the passphrase. Cause not known from the status alone. Retry and seek support if it persists; do not assume the Keychain item was removed. |

## Finder dialogs

| Title | Meaning and what to do |
| --- | --- |
| `Cannot Lock` | The selected item could not be wrapped for locking; the detail may say `Item not found at path.` Select an existing item and retry. |
| `Cannot Lock "<name>"` | The target is outside your Home directory, or is your entire Home folder. Choose a folder inside Home; do not try to encrypt your entire Home folder. |
| `Cannot Lock Items` | VaultGuard could not create a bundle folder or move one of the selected items into it. The detail identifies the failed operation. Check permissions and that the items remain available, restore any items if needed, then retry. |
| `Not Enough Space` | The preflight estimate found insufficient free space for the selected engine. Free space as stated in the detail, then retry. |
| `Lock Failed` | The vault lock operation failed; the detail contains the underlying VaultError. Follow the relevant entry above and preserve the original data while investigating. |
| `Restore Failed` | The vault restore operation failed, or no registered vault matched the selected path. Select the correct registered vault and follow the underlying detail above; keep the vault intact until restore succeeds. |
