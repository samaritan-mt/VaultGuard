# Using VaultGuard

VaultGuard is a macOS app with a Finder extension. It works offline and uses Touch ID or your Mac password for vault access. Only folders inside your Home directory can be locked; items outside it are rejected. Locking a file wraps it in a same-named folder first. Keep the app installed and its Finder extension enabled to use the Finder actions.

## First launch

1. Launch VaultGuard. For access without per-folder permission prompts, grant Full Disk Access in System Settings. From VaultGuard's settings, **Open Privacy & Security Settings…** opens the relevant privacy pane. Full Disk Access is recommended for seamless access; macOS may still ask for individual folder permissions if it is not granted.
2. In **System Settings > General > Login Items & Extensions**, enable the VaultGuard Finder extension.
3. VaultGuard runs in the menu bar. Choosing a VaultGuard action in Finder opens the app if it is not running.

## Lock items in Finder

In Finder, right-click an eligible folder and choose **Lock with VaultGuard 🔒**. Confirm the **Lock "name"?** dialog by choosing **Lock**; choose **Cancel** to stop. VaultGuard then shows the vault's recovery key. It is not copied automatically: save it somewhere other than this Mac, tick **I have saved this key** and choose **Continue**. Nothing is encrypted or removed before that. A progress window appears while the folder is encrypted. Standard folders directly in Home (such as Documents or Downloads) prompt with **Lock "name"?** and warn that encryption may affect apps; choose **Lock Anyway** only if you intend to proceed, or **Cancel**.

To lock a single file, right-click it and choose **Lock with VaultGuard 🔒**. VaultGuard creates a sibling folder named after the file (without its extension), moves the file into it, and locks that folder. If that folder name already exists, VaultGuard adds a number.

To lock several selected items together, select at least two in the same Finder folder, right-click, and choose **Lock N Items with VaultGuard 🔒** (N is the selected non-vault item count). VaultGuard groups the items in a new timestamped “VaultGuard Bundle” folder and locks the bundle. This is one vault, so unlocking or restoring applies to the bundle.

The first lock copies the data into a new `.vaultguard` file, compares every file with its copy and only then deletes the originals. Large folders take time, and you need free space of about the folder's size plus 20%.

## Unlock, lock again, and restore

Right-click a locked `.vaultguard` item and choose **Restore with VaultGuard 🔓** to restore it. (This permanently decrypts the vault and removes it. To only open a vault, use **Unlock** in the menu bar.) Touch ID or your Mac password is required.

Unlocking mounts the vault so its contents are accessible, but keeps the encrypted vault and its registration. In the menu bar, choose the vault, then **Unlock**. To lock it again, choose **Lock** in that same vault submenu; this unmounts/locks it without deleting the vault. You can also use **Lock All** to lock every currently unlocked vault.

Restoring permanently decrypts the contents back to the original folder, removes the encrypted vault, and unregisters it; it cannot be undone. Select the vault in the menu bar and choose **Restore (permanently decrypt)…**, then confirm with **Restore** or back out with **Cancel**. The vault must be locked to restore. Touch ID or your Mac password authorizes the operation. Items that were in the vault's Trash are restored in a folder named **Trash (from vault)**.

## Recovery key

Each vault's submenu has **Show Recovery Key…** and, while the vault is locked, **Unlock with Recovery Key…**. If you click **Copy**, paste the key somewhere safe right away: clipboard history apps are asked not to keep it. The [README](../README.md#recovery-key-save-it) explains how to open a vault on another Mac.

## Menu bar and settings

The menu bar lock icon changes to an open-lock icon when any vault is unlocked. Its menu lists registered vaults (or **No vaults registered** when empty). Each vault has **Lock** or **Unlock** according to its current state, plus **Restore (permanently decrypt)…** when locked and the recovery key actions. **Remove from List…** appears only when the vault's file is missing; it deletes nothing. The menu also contains **Lock All**, **Settings…**, and **Quit VaultGuard**.

Open **Settings…** to view the three tabs:

- **General**
  - **Lock after idle:** choose **5 minutes**, **15 minutes**, **30 minutes**, **1 hour**, or **Never** (15 minutes by default). This controls automatic locking after inactivity.
  - **Lock on sleep / screen lock:** automatically lock unlocked vaults when the Mac sleeps or its screen locks (enabled by default).
  - **Lock on screen saver:** automatically lock unlocked vaults when the screen saver starts (enabled by default).
  - **Show notification on lock/unlock:** show VaultGuard notifications for vault events (enabled by default).
  - **Launch at login:** start VaultGuard at login (off by default).
- **Vaults:** see registered vaults and their paths and use **Lock** or **Unlock** on each. An empty list says “No vaults registered yet. Right-click any folder in Finder to lock it.”
- **Security:** shows encryption, key-storage, authentication, and network information; **Open Privacy & Security Settings…** opens Full Disk Access controls. The **SSD Notice** explains that secure deletion on SSDs is best-effort and forensic recovery may remain possible on wear-levelled storage.
