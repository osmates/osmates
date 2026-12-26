import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Keep awake applies at once (ADR-0109); Start at Login needs osmatesd's login job (ADR-0123). The watchdog's toggle is
// disabled while off on a Mac without Pro, with the footer that says so (ADR-0164 point 18).
struct PowerPane: View {
    let model: MachineSettingsModel
    @Environment(AccountModel.self) private var account: AccountModel?

    var body: some View {
        Form {
            Section {
                Toggle(
                    isOn: Binding(
                        get: { model.keepsMacAwake },
                        set: { on in Task { await model.setKeepsMacAwake(on) } })
                ) {
                    Text(MachineSettingsItem.keepMacAwake.title)
                }
                .accessibilityIdentifier("settings.keepAwake")
                .settingsItem(.keepMacAwake)
                SettingProblem(model.error(of: .keepsMacAwake))
                if model.isKeepingMacAwake {
                    Text("Keeping the Mac awake now", bundle: .module)
                        .accessibilityIdentifier("settings.keepingAwake")
                }
            } footer: {
                Text(
                    "Closing the lid, choosing Sleep from the Apple menu or a low battery still puts the Mac to sleep. The machine then pauses, and continues when the Mac wakes. The display still turns off.",
                    bundle: .module
                )
                .foregroundStyle(.primary)
                .accessibilityIdentifier("settings.keepAwakeFooter")
            }
            Section {
                Toggle(
                    isOn: Binding(
                        get: { model.startsAtLogin },
                        set: { on in Task { await model.setStartsAtLogin(on) } })
                ) {
                    Text(MachineSettingsItem.startAtLogin.title)
                }
                .disabled(!model.canStartAtLogin)
                .accessibilityIdentifier("settings.startAtLogin")
                .settingsItem(.startAtLogin)
                if let refusal = model.startAtLoginRefusal {
                    Text(verbatim: refusal.description(in: .app))
                        .accessibilityIdentifier("settings.startAtLoginRefusal")
                }
                SettingProblem(model.error(of: .startsAtLogin))
                if model.loginItemMissing {
                    LabeledContent {
                        Button {
                            Task { await model.registerLoginJob() }
                        } label: {
                            Text("Register", bundle: .module)
                        }
                        .accessibilityIdentifier("settings.registerLoginItem")
                    } label: {
                        Label {
                            Text(
                                "OSMates’ login item isn’t registered, so “\(model.name)” won’t start at login.",
                                bundle: .module)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .symbolRenderingMode(.multicolor)
                                .accessibilityHidden(true)
                        }
                    }
                    .settingsItem(member: .startAtLogin)
                    if let problem = model.loginItemProblem {
                        ExplanationView(problem)
                            .accessibilityIdentifier("settings.loginItemProblem")
                    }
                }
            } footer: {
                Text(
                    "It starts without a window, or continues where it was suspended. After the Mac restarts, it starts once someone logs in. With FileVault on, macOS can’t log in by itself, so after a power loss the Mac waits at its login screen until someone does.",
                    bundle: .module
                )
                .foregroundStyle(.primary)
                .accessibilityIdentifier("settings.startAtLoginFooter")
            }
            Section {
                Picker(
                    selection: Binding(
                        get: { model.suspendsAfterIdle },
                        set: { minutes in Task { await model.setSuspendsAfterIdle(minutes) } })
                ) {
                    Text("Never", bundle: .module).tag(Int?.none)
                    ForEach(model.idleChoices, id: \.self) { minutes in
                        Text("After \(Wording.app.duration(.seconds(minutes * 60)))", bundle: .module)
                            .tag(Int?.some(minutes))
                    }
                } label: {
                    Text(MachineSettingsItem.suspendWhenIdle.title)
                }
                .disabled(model.idleSuspendRefusal() != nil)
                .accessibilityIdentifier("settings.suspendWhenIdle")
                .settingsItem(.suspendWhenIdle)
                if let refusal = model.idleSuspendRefusal(in: .app) {
                    Text(verbatim: refusal)
                        .accessibilityIdentifier("settings.suspendWhenIdleRefusal")
                }
                SettingProblem(model.error(of: .suspendsAfterIdle))
            } footer: {
                Text(
                    "An open window, a command, a copy, a port forward in use, a recording and a view on another device count as use. Work that began inside the machine doesn’t. An agent’s next call resumes it, and you start it as any suspended machine.",
                    bundle: .module
                )
                .foregroundStyle(.primary)
                .accessibilityIdentifier("settings.suspendWhenIdleFooter")
            }
            if let limit = model.timeLimit {
                timeLimit(limit)
            }
            Section {
                Toggle(
                    isOn: Binding(
                        get: { model.watchdog },
                        set: { on in Task { await model.setWatchdog(on) } })
                ) {
                    Text(MachineSettingsItem.watchdog.title)
                }
                .disabled(!model.canWatch || requirement(.watchdog, isOn: model.watchdog) != nil)
                .accessibilityIdentifier("settings.watchdog")
                .settingsItem(.watchdog)
                if let refusal = model.watchdogRefusal(in: .app) {
                    Text(verbatim: refusal)
                        .accessibilityIdentifier("settings.watchdogRefusal")
                }
                SettingProblem(model.error(of: .watchdog))
            } footer: {
                footer(.watchdog, isOn: model.watchdog, identifier: "settings.watchdog") {
                    Text(
                        "When its guest agent doesn’t answer for 3 minutes while the machine runs and the Mac is awake, OSMates shuts the machine down, turning it off if it doesn’t shut down in time, and starts it again. After 3 restarts in an hour, the next time it stays shut down and you’re notified.",
                        bundle: .module
                    )
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier("settings.watchdogFooter")
                }
            }
        }
        .formStyle(.grouped)
        .disabled(model.configuration == nil)
        .onAppear { model.refreshLoginItem() }
        .task { await account?.refresh() }
    }

    private func timeLimit(_ limit: MachineTimeLimit) -> some View {
        Section {
            LabeledContent {
                Text(verbatim: Wording.app.duration(limit.duration))
            } label: {
                Text(MachineSettingsItem.timeLimit.title)
                if let left = model.timeLeft {
                    if limit.reachedAt == nil {
                        Text("\(Wording.app.duration(left)) left", bundle: .module)
                    } else {
                        Text("Over. Deleted in \(Wording.app.duration(left)).", bundle: .module)
                    }
                } else if limit.reachedAt != nil {
                    Text("Over. OSMates doesn’t delete it by itself.", bundle: .module)
                }
            }
            .accessibilityIdentifier("settings.timeLimit")
            .settingsItem(.timeLimit)
            if model.canKeep {
                Button {
                    Task { await model.keep() }
                } label: {
                    Text("Keep This Machine", bundle: .module)
                }
                .accessibilityIdentifier("settings.keepMachine")
            }
            SettingProblem(model.error(of: .timeLimit))
        } footer: {
            Group {
                if model.configuration?.isEphemeral == true {
                    Text(
                        "An agent made this temporary machine for a limited time. OSMates then turns it off, which deletes it. If you use it, it has no time limit, but is still deleted when it stops.",
                        bundle: .module
                    )
                } else {
                    Text(
                        "An agent made this machine for a limited time. OSMates then turns it off, and deletes it with its disks and snapshots once this Mac was awake for 24 more hours. If you start it, use it or change its settings, it stays until you delete it.",
                        bundle: .module
                    )
                }
            }
            .foregroundStyle(.primary)
            .accessibilityIdentifier("settings.timeLimitFooter")
        }
    }

    private func requirement(_ feature: EditionFeature, isOn: Bool) -> EditionRequirement? {
        account?.requirement(for: feature, isOn: isOn)
    }

    private func footer<Explanation: View>(
        _ feature: EditionFeature, isOn: Bool, identifier: String, @ViewBuilder explanation: () -> Explanation
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let requirement = requirement(feature, isOn: isOn) {
                EditionRequirementView(requirement, identifier: identifier)
            }
            explanation()
        }
    }
}
