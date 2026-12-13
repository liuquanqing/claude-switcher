import SwiftUI
import SwitcherCore

@MainActor
struct CLISharingSheet: View {
    @ObservedObject var store: Store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appLanguage) private var language
    @State private var draft: CLIRoute.SharePreferences = .disabled
    @State private var errorMessage: String?
    @State private var links = CLIRoute.SharedLinks()
    @State private var expanded = false

    private func reloadLinks() {
        if store.isDemo {
            var sample = CLIRoute.SharedLinks()
            if CommandLine.arguments.contains("--demo-existing-links") {
                sample.existing = ["CLAUDE.md": 2, "skills": 2, "projects": 2, "history.jsonl": 1,
                                   "settings.json": 2, "session-env": 2]
                expanded = CommandLine.arguments.contains("--demo-links-expanded")
            }
            links = sample
        } else {
            links = CLIRoute.sharedLinks(home: FileManager.default.homeDirectoryForCurrentUser)
        }
    }

    private var linkedFiles: [String] {
        CLIRoute.SharedEntry.allCases.flatMap(\.filenames).filter {
            links.existing[$0] != nil || links.managed[$0] != nil
        }
    }

    private func countText(_ key: String, _ count: Int) -> String {
        appText(key, language: language, arguments: ["count": String(count)])
    }

    @ViewBuilder private var linkSummary: some View {
        if !linkedFiles.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                DisclosureGroup(isExpanded: $expanded) {
                    ScrollView {
                        VStack(spacing: 5) {
                            ForEach(linkedFiles, id: \.self) { file in
                                HStack {
                                    Text(file).foregroundColor(file == "session-env" ? Color.warn : Color.txt)
                                    Spacer()
                                    if let count = links.existing[file] {
                                        Text(countText("cliSharing.existingCount", count))
                                    }
                                    if let count = links.managed[file] {
                                        Text(countText("cliSharing.managedCount", count))
                                    }
                                }
                                .font(.system(size: 11.5)).foregroundColor(.sub)
                            }
                        }
                        .padding(.top, 4).padding(.trailing, 10)
                    }
                    .frame(height: min(CGFloat(linkedFiles.count) * 21 + 6, 138))
                } label: {
                    Text(countText("cliSharing.linkCount", linkedFiles.count))
                        .font(.system(size: 12, weight: .semibold)).foregroundColor(.txt)
                }
                if !links.existing.isEmpty {
                    Text(t("cliSharing.existingNote"))
                        .font(.system(size: 11.5)).foregroundColor(.sub).fixedSize(horizontal: false, vertical: true)
                }
                if links.existing["session-env"] != nil || links.managed["session-env"] != nil {
                    Text(t("cliSharing.sharedEnvironment"))
                        .font(.system(size: 11.5)).foregroundColor(.warn).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 9).fill(Color.card))
        }
        if links.incomplete {
            Text(t("cliSharing.incomplete")).font(.system(size: 11.5)).foregroundColor(.warn)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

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

            linkSummary

            Toggle(isOn: $draft.enabled) {
                Text(t("cliSharing.masterToggle"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.txt)
            }
            .toggleStyle(.checkbox)

            if draft.enabled {
                Text(t("cliSharing.scope")).font(.system(size: 11.5)).foregroundColor(.sub)
                    .fixedSize(horizontal: false, vertical: true)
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
                .frame(height: expanded ? 162 : 222)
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
                        reloadLinks()
                        errorMessage = failure
                    } else {
                        dismiss()
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled((draft == store.cliSharePreferences && errorMessage == nil)
                          || (draft.enabled && draft.entries.isEmpty) || store.terminalChangeLocked)
            }
        }
        .padding(16)
        .frame(width: 380)
        .background(Color.bg)
        .preferredColorScheme(.dark)
        .onAppear {
            reloadLinks()
            draft = store.cliSharePreferences
            if store.isDemo && CommandLine.arguments.contains("--demo-sharing-on") {
                draft = .init(enabled: true, entries: [.skills, .rules])
            }
            errorMessage = nil
        }
    }
}
