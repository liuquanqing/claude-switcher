import SwiftUI
import SwitcherCore

@MainActor
struct CLISharingSheet: View {
    @ObservedObject var store: Store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appLanguage) private var language
    @State private var draft: CLIRoute.SharePreferences = .disabled
    @State private var errorMessage: String?

    private func t(_ key: String) -> String { appText(key, language: language) }

    private func title(for entry: CLIRoute.SharedEntry) -> String {
        switch entry {
        case .claudeMD: return "CLAUDE.md"
        case .rules: return "rules"
        case .skills: return "skills"
        case .commandsAndAgents: return "commands / agents"
        case .projects: return t("cliSharing.entry.projects")
        case .history: return t("cliSharing.entry.history")
        case .fileHistory: return "file-history"
        case .plugins: return "plugins"
        case .sessions: return t("cliSharing.entry.sessions")
        case .keybindings: return "keybindings.json"
        case .settings: return t("cliSharing.entry.settings")
        case .sessionEnv: return t("cliSharing.entry.sessionEnv")
        }
    }

    private func note(for entry: CLIRoute.SharedEntry) -> String? {
        switch entry {
        case .settings: return t("cliSharing.entry.settingsNote")
        case .sessionEnv: return t("cliSharing.entry.sessionEnvNote")
        default: return nil
        }
    }

    private func entryBinding(_ entry: CLIRoute.SharedEntry) -> Binding<Bool> {
        Binding(
            get: { draft.entries.contains(entry) },
            set: { checked in
                errorMessage = nil
                if checked { draft.entries.insert(entry) } else { draft.entries.remove(entry) }
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(t("cliSharing.title"))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.txt)
                Text(t("cliSharing.subtitle"))
                    .font(.system(size: 11.5))
                    .foregroundColor(.sub)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Toggle(isOn: $draft.enabled) {
                Text(t("cliSharing.masterToggle"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.txt)
            }
            .toggleStyle(.checkbox)

            if draft.enabled {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(CLIRoute.SharedEntry.allCases, id: \.self) { entry in
                            VStack(alignment: .leading, spacing: 2) {
                                Toggle(isOn: entryBinding(entry)) {
                                    HStack(spacing: 6) {
                                        Text(title(for: entry))
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundColor(entry.isHighRisk ? .warn : .txt)
                                        if entry.isHighRisk {
                                            Text(t("cliSharing.highRiskBadge"))
                                                .font(.system(size: 9.5, weight: .semibold))
                                                .foregroundColor(.warn)
                                                .padding(.horizontal, 5).padding(.vertical, 1)
                                                .background(RoundedRectangle(cornerRadius: 4).fill(Color.warn.opacity(0.16)))
                                        }
                                    }
                                }
                                .toggleStyle(.checkbox)
                                if let detail = note(for: entry) {
                                    Text(detail)
                                        .font(.system(size: 10.5))
                                        .foregroundColor(entry.isHighRisk ? .warn.opacity(0.88) : .sub)
                                        .padding(.leading, 20)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                }
                .frame(maxHeight: 240)
                .background(RoundedRectangle(cornerRadius: 9).fill(Color.card))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.hairline, lineWidth: 1))
            }

            if let errorMessage {
                Text(AppLocalization.message(errorMessage, language: language))
                    .font(.system(size: 11))
                    .foregroundColor(.bad)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button(t("common.cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(t("cliSharing.save")) {
                    if let failure = store.saveCLISharePreferences(draft) {
                        errorMessage = failure
                    } else {
                        dismiss()
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 380)
        .background(Color.bg)
        .preferredColorScheme(.dark)
        .onAppear {
            draft = store.cliSharePreferences
            errorMessage = nil
        }
    }
}
