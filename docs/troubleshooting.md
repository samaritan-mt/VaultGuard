# Troubleshooting

This page describes the error strings defined by VaultGuard's vault, biometric and Keychain code, and the main app's dialogs. Values in angle brackets are supplied at runtime. The dialogs below are shown by the main app, not by the Finder extension.

## Vault errors

| Message | Meaning and what to do |
| --- | --- |
| `Passphrase generation failed: <error>` | Secure random generation failed: `SecRandomCopyBytes` returned a failure status. Retry; the source does not identify a more specific remedy. |
| `hdiutil error: <message>` | The sparsebundle operation failed. Causes in the code include failure to launch the process, its 300-second timeout, a copy or rename failure, or a disk that could not be ejected. Read the supplied detail; the vault is kept. |
| `This key does not open the vault, or the vault file is damaged.` | Check the recovery key and that it belongs to this vault. Do not delete the vault. |
| `There is already an item at <path>. …` | Another file or vault has the name the new vault needs. Move or rename it, then lock again. |
| `The folder changed while it was being locked. Nothing was removed. …` | Close the apps that use the folder and lock it again. |
| `There are already files at <path>, and unlocking "<name>" would hide them. …` | Move or rename the item at that path, then unlock again. |
| `This vault is already open somewhere else on this Mac. …` | Eject the disk named "VaultGuard" and try again. |
| `macOS cannot open a vault in place on this disk, …` | The disk ignores ownership. Use Restore, or turn off "Ignore ownership on this volume" in the disk's Get Info window. |
| `Integrity check failed: <message>` | A file was missing or different in the copy inside the vault. The originals were not removed. Lock the folder again. |
| `The source folder could not be found.` | The requested source path does not exist when locking starts. Locate or restore the folder, then retry. |
| `The vault file could not be found. …` | Connect the disk the vault is on, or put the vault file back where it was. If you deleted it, choose **Remove from List…** in the vault's menu. |
| `The vault is already unlocked. Please lock it first.` | The requested operation requires a locked vault. Lock it first. |
| `Permission check failed: <message>` | The pre-lock permission check could not read an item, found a locked (immutable) item or one you do not own, or found that the parent folder is not writable. Follow the detail: grant access, unlock the item in Finder Get Info, or address ownership, then retry. |

## Touch ID and password errors

Locking does not ask for Touch ID. Unlock, Restore and Show Recovery Key ask for Touch ID or your Mac password. Cancelling shows no message.

| Message | Meaning and what to do |
| --- | --- |
| `Neither Touch ID nor a Mac login password is available to confirm it is you.` | Set a login password in System Settings, or use **Unlock with Recovery Key…**. |
| `Touch ID is locked after too many attempts. Use your Mac password instead.` | Try again and enter your Mac password. |
| `<system localized error>` | Other LocalAuthentication errors use the system-provided localized description. Follow any instructions in that description; cause beyond it is not known here. |

## Keychain errors

**macOS asks for your password to use a Keychain item after an update:** the free download has no Apple certificate, so macOS treats each version as a different app. Check that the request names VaultGuard and choose **Always Allow** both times it appears.

| Message | Meaning and what to do |
| --- | --- |
| `Unable to create Keychain access control flags.` | The app could not prepare the Keychain item. Nothing was encrypted. Retry. |
| `Keychain save failed: <status>` | The Keychain refused to save the key, so the folder was not locked and is unchanged. Make sure your login keychain is unlocked, then retry. |
| `No passphrase found for this vault.` | This Mac's Keychain has no key for this vault. Use **Unlock with Recovery Key…**. Keys of vaults made with earlier builds are tied to the fingerprints enrolled at the time. Keep the vault file. |
| `Keychain retrieval failed: <status>` | Keychain could not retrieve the passphrase with the reported status. Complete any authentication prompt and retry; do not delete the vault. |

## Main-app error dialogs

| Title | Meaning and what to do |
| --- | --- |
| `Cannot Lock` | The item cannot be locked, for example because it is outside your Home folder, is the Home folder itself or could not be found. The detail gives the reason. |
| `Not Enough Space` | Free the amount stated in the detail, then retry. |
| `Lock Failed` | Locking failed. The detail contains the underlying error; see the tables above. |
| `"<name>" Was Not Locked` | Auto-lock ran before you confirmed the recovery key. Nothing was encrypted. Lock the folder again to get a new key. |
| `Vault Created, but Unencrypted Originals Remain` | The vault is complete, but some originals could not be deleted. Check the folder, then delete what is left. |
| `Locking "<name>" Was Interrupted` | VaultGuard stopped during a lock. The detail says whether the folder is still unencrypted or the vault is complete and originals may remain. |
| `Some Items Were Not Moved Back` | A failed lock could not move every selected item back to its place. The detail lists where they are. |
| `Unlock Failed`, `Could Not Lock`, `Auto-Lock Failed` | The detail contains the underlying error. After the last two, the vault may still be open. |
| `Restore Did Not Finish` | Read the detail. Keep the vault file until you have checked the restored folder. |
| `Cannot Restore` | The selected `.vaultguard` file is not in VaultGuard's list. Open it with its recovery key as described in the [README](../README.md#open-a-vault-on-another-mac). |
| `VaultGuard Is Busy` | Another operation is running. Try again when it has finished. |
