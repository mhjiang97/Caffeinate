import ServiceManagement
import SwiftUI

struct SettingsView: View {
    let manager: CaffeineManager
    @AppStorage("showMenuBarCountdown") private var showCountdown = true
    @AppStorage("showProgressRing") private var showProgressRing = true
    @AppStorage("activateOnLaunch") private var activateOnLaunch = false
    @State private var launchAtLogin = Self.isLaunchAtLoginEnabled

    var body: some View {
        // Spacing wider than the gaps lets neighbouring rows melt together.
        GlassEffectContainer(spacing: 6) {
            VStack(spacing: 2) {
                glassToggleRow(
                    icon: "timer",
                    title: "Menu Bar Countdown",
                    subtitle: "Show remaining time next to icon",
                    isOn: $showCountdown
                )
                glassToggleRow(
                    icon: "circle.dotted",
                    title: "Progress Ring",
                    subtitle: "Show elapsed ring on toggle button",
                    isOn: $showProgressRing
                )
                glassToggleRow(
                    icon: "play.circle",
                    title: "Activate on Launch",
                    subtitle: "Start caffeinate when app opens",
                    isOn: $activateOnLaunch
                )
                glassToggleRow(
                    icon: "person.crop.circle",
                    title: "Launch at Login",
                    subtitle: "Open automatically on startup",
                    isOn: Binding(get: { launchAtLogin }, set: setLaunchAtLogin)
                )
                glassToggleRow(
                    icon: "lock.shield",
                    title: "Closed-Lid Permission",
                    subtitle: "Toggle lid sleep without password",
                    isOn: Binding(get: { manager.hasLidPermission }, set: setLidPermission)
                )
            }
        }
        .padding(8)
        // The user may have changed this in System Settings since the popover was last shown.
        .onAppear {
            launchAtLogin = Self.isLaunchAtLoginEnabled
            manager.refreshLidPermission()
        }
    }

    private static var isLaunchAtLoginEnabled: Bool {
        switch SMAppService.mainApp.status {
        case .enabled, .requiresApproval: return true
        default: return false
        }
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        let service = SMAppService.mainApp
        do {
            if enabled {
                try service.register()
            } else {
                try service.unregister()
            }
        } catch {}
        if service.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
        }
        launchAtLogin = Self.isLaunchAtLoginEnabled
    }

    private func setLidPermission(_ enabled: Bool) {
        Task {
            if enabled {
                _ = await manager.installLidPermission()
            } else {
                _ = await manager.revokeLidPermission()
            }
        }
    }

    private func glassToggleRow(
        icon: String, title: String, subtitle: String, isOn: Binding<Bool>
    ) -> some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 11))
                    .frame(width: 14)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 11))
                    Text(subtitle)
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: isOn.wrappedValue ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 14))
                    .foregroundStyle(isOn.wrappedValue ? Color.accentColor : Color.secondary)
                    .contentTransition(.symbolEffect(.replace))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.glass)
        .tint(isOn.wrappedValue ? .accentColor : nil)
        .accessibilityAddTraits(isOn.wrappedValue ? .isSelected : [])
    }
}
