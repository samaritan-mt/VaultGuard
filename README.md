# VaultGuard

VaultGuard is a native macOS menu bar app and Finder extension that locks folders in encrypted disk images, from the Finder context menu. A single file is first wrapped in a folder of the same name.

**VaultGuard is beta software. Keep a separate backup of anything you lock.**

[Usage guide](docs/usage.md) · [Troubleshooting](docs/troubleshooting.md) · [Build guide](docs/build.md)

## Features

- **Finder integration**: right-click a folder and lock it.
- **Encryption**: every vault is an AES-256 encrypted APFS sparsebundle (`<name>.vaultguard`). Locking copies the data into it, so you need free space of about the folder's size plus 20%.
- **Keys and authentication**: the vault key is stored in this Mac's Keychain, and VaultGuard asks for Touch ID or your Mac password before using it. In the free download that check is made by the app: macOS itself does not enforce it on the key.
- **Offline**: no network access.
- **Menu bar**: unlock, lock or permanently decrypt your vaults.
- **Auto-lock**: locks open vaults when the screen locks or the display sleeps, when the screen saver starts, when you switch users, or after the timeout set in Settings. While a vault is unlocked, its files are readable like any others.
- **Verification**: every file is compared with its copy in the vault before the originals are deleted. This is not a substitute for a backup: keep one.

## Installation

VaultGuard is free and is **not notarized by Apple**: notarization requires the paid Apple Developer Program, which this project does not have. Apple has therefore not checked the download, and macOS will block it until you approve it. Only install it if you trust this repository.

1. Download `VaultGuard.pkg` and `VaultGuard.pkg.sha256` from this repository's GitHub Releases page.
2. Check the download in Terminal. It must print `VaultGuard.pkg: OK`; if it does not, delete the file.

   ```bash
   cd ~/Downloads && shasum -a 256 -c VaultGuard.pkg.sha256
   ```

3. Open `VaultGuard.pkg`. When macOS blocks it, go to **System Settings > Privacy & Security**, scroll down and click **Open Anyway**. If macOS also blocks the app, approve it the same way. Leave Gatekeeper and SIP switched on.
4. Enable the Finder extension: **System Settings > General > Login Items & Extensions**, then turn on VaultGuard under Extensions (the location differs between macOS versions).
5. Optional: grant VaultGuard **Full Disk Access** (System Settings > Privacy & Security) for folders outside the usual locations.
6. In Finder, right-click a folder inside your Home directory and select **Lock with VaultGuard 🔒**.

### Updating

Quit VaultGuard, then install the new package. macOS will likely ask for your password before the new version can read your vault keys, and you may have to grant Full Disk Access again. Have your recovery keys at hand.

If you have vaults made with an earlier build that you signed yourself, first run this version built from source with the same Apple ID, choose **Show Recovery Key…** for each vault and save the keys. Only then switch to the download, which may not be able to read the old keys.

After you install a new version of the download, macOS asks for your Mac password when VaultGuard first reads the key of an existing vault, because the download has no Apple certificate to show that both versions are the same app. Expect two requests in a row for each vault. Check that they name VaultGuard, then choose **Always Allow** in both: with **Allow**, macOS asks again every time.

### Building from source

Open the project in Xcode, select your own development team, and run `make run`. `make pkg` builds the release package and its checksum without a certificate. See the [build guide](docs/build.md) for details.

## Recovery key: save it

When you first lock a folder, VaultGuard shows a recovery key. **Write it down or store it in a password manager, somewhere other than this Mac.** If this Mac is lost, erased or replaced, the recovery key is the only way into the vault. Without it the data is gone.

You can also unlock with it from the vault's menu (**Unlock with Recovery Key…**). For vaults made with earlier builds, choose **Show Recovery Key…** in the menu bar, and do it before you add or remove Touch ID fingerprints: those vaults' keys are tied to the fingerprints enrolled when they were made.

### Open a vault on another Mac

VaultGuard is not needed. In Terminal:

```sh
read -rs KEY    # paste the recovery key exactly as shown, then press Return
printf '%s' "$KEY" | hdiutil attach "/path/to/name.vaultguard" -stdinpass
unset KEY
```

For a vault made by an earlier build, whose password ends in a newline, use `printf '%s\n' "$KEY"` in the second line instead. If you are not sure which you have and get "Authentication error", try the other form.

The vault appears as a disk in Finder; eject it when you are done. `read -rs` keeps the key off the screen and out of your shell history. Recent macOS versions warn that `hdiutil attach` is deprecated; it still works.

## Limits of deletion

VaultGuard overwrites the originals before deleting them, but on SSDs, and where APFS snapshots, Time Machine or cloud sync have copies, older unencrypted versions may remain.

This beta was tested by hand on macOS 27.0.1 on Apple silicon only. Earlier builds were tested on macOS 26.3 and 27.0.

## License

This project is licensed under a custom Non-Commercial License. It is strictly **free for personal use only**. Any commercial, enterprise, or business usage of this software is completely prohibited. See the [LICENSE](LICENSE) file for the full license text.
