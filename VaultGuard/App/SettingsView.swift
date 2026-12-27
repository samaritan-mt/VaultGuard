import SwiftUI
import ServiceManagement

struct SettingsView: View {
    @AppStorage("autoLockInterval", store: AppDefaults.store)
    private var autoLockInterval: Int = 15

    @AppStorage("autoLockOnSleep", store: AppDefaults.store)
    private var autoLockOnSleep: Bool = true

    @AppStorage("autoLockOnScreenSaver", store: AppDefaults.store)
    private var autoLockOnScreenSaver: Bool = true

    @AppStorage("showNotifications", store: AppDefaults.store)
    private var showNotifications: Bool = true

    @State private var launchAtLogin: Bool = false
    @State private var vaults: [VaultEntry] = []

    private let intervals = [5, 15, 30, 60, 0]

    var body: some View {
        TabView {
            generalTab
                .tabItem { Label("General", systemImage: "gear") }

            vaultsTab
                .tabItem { Label("Vaults", systemImage: "lock.rectangle.stack.fill") }

            securityTab
                .tabItem { Label("Security", systemImage: "shield.fill") }
        }
        .frame(width: 420, height: 380)
        .onAppear {
            vaults = VaultRegistry.shared.vaults
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }

    // MARK: - Tabs

    private var generalTab: some View {
        Form {
            Section("Auto-Lock") {
                Picker("Lock after idle:", selection: $autoLockInterval) {
                    ForEach(intervals, id: \.self) { i in
                        Text(labelForInterval(i)).tag(i)
                    }
                }
                .onChange(of: autoLockInterval, perform: { _ in
                    AutoLockDaemon.shared.resetTimer()
                })

                Toggle("Lock on sleep / screen lock", isOn: $autoLockOnSleep)
                Toggle("Lock on screen saver", isOn: $autoLockOnScreenSaver)
            }

            Section("Notifications") {
                Toggle("Show notification on lock/unlock", isOn: $showNotifications)
                    .onChange(of: showNotifications, perform: { _ in
                        AppDelegate.requestNotificationPermissionIfEnabled()
                    })
            }

            Section("Login") {
                Toggle("Launch at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin, perform: { enabled in
                        do {
                            if enabled {
                                try SMAppService.mainApp.register()
                            } else {
                                try SMAppService.mainApp.unregister()
                            }
                        } catch {
                            // Silently revert if SMAppService fails
                            launchAtLogin = !enabled
                        }
                    })
            }
        }
        .padding()
    }

    private var vaultsTab: some View {
        VStack(alignment: .leading) {
            if vaults.isEmpty {
                Text("No vaults registered yet.\nRight-click any folder in Finder to lock it.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .multilineTextAlignment(.center)
            } else {
                List(vaults) { vault in
                    HStack {
                        Image(systemName: vault.state == .unlocked ? "lock.open.fill" : "lock.fill")
                            .foregroundStyle(vault.state == .unlocked ? .green : .red)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(vault.name).fontWeight(.medium)
                            Text(vault.bundlePath ?? vault.originalFolderPath).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Button(vault.state == .unlocked ? "Lock" : "Unlock") {
                            toggle(vault: vault)
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .vaultRegistryDidChange)) { _ in
            vaults = VaultRegistry.shared.vaults
        }
    }

    private var securityTab: some View {
        Form {
            Section("Encryption") {
                LabeledContent("Algorithm:", value: "AES-256 (encrypted disk image)")
                LabeledContent("Key storage:", value: "This Mac's Keychain")
                LabeledContent("Auth:", value: "Touch ID or Mac password, asked by VaultGuard")
                LabeledContent("Network:", value: "None — fully offline")
                Text("In the free download, macOS itself does not enforce the Touch ID or password check on the key; VaultGuard does.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Full Disk Access") {
                Text("Grant Full Disk Access so VaultGuard can lock and unlock folders anywhere without per-folder permission prompts.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Open Privacy & Security Settings…") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
                }
            }

            Section("SSD Notice") {
                Text("On SSDs, secure deletion uses best-effort overwrite. Forensic recovery may still be possible on wear-levelled storage.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
    }

    // MARK: - Helpers

    private func labelForInterval(_ i: Int) -> String {
        switch i {
        case 0: return "Never"
        case 5: return "5 minutes"
        case 15: return "15 minutes"
        case 30: return "30 minutes"
        case 60: return "1 hour"
        default: return "\(i) minutes"
        }
    }

    private func toggle(vault: VaultEntry) {
        if vault.state == .unlocked {
            VaultActions.lock([vault])
        } else {
            VaultActions.unlock(vault)
        }
    }
}
