import SwiftUI
import SwitcherCore

@MainActor
struct CLISharingSheet: View {
    @ObservedObject var store: Store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appLanguage) private var language
    enum Mode { case personal, isolated, custom }
    @State private var mode: Mode = .personal
    @State private var draft: CLIRoute.SharePreferences = .personal
    @State private var report = CLIRoute.SkillReport()
    @State private var checked = false
    private var selection: CLIRoute.SharePreferences {
        switch mode {
        case .personal: return .personal
        case .isolated: return .disabled
        case .custom: return draft
        }
    }
    @State private var errorMessage: String?
    @State private var links = CLIRoute.SharedLinks()
    @State private var expanded = false

    private func reloadLinks(repair: Bool = false) {
        errorMessage = nil
        checked = repair
        if store.isDemo {
            var sample = CLIRoute.SharedLinks()
            if CommandLine.arguments.contains("--demo-existing-links") {
                sample.existing = ["CLAUDE.md": 2, "skills": 2, "projects": 2, "history.jsonl": 1,
                                   "settings.json": 2, "session-env": 2]
                expanded = CommandLine.arguments.contains("--demo-links-expanded")
            }
            links = sample
            report.available = 22
            report.sharedFolders = sample.existing["skills"] ?? 0
            report.missing = repair ? 0 : (CommandLine.arguments.contains("--demo-missing-skills") ? 2 : 0)
        } else {
            let home = FileManager.default.homeDirectoryForCurrentUser
            links = CLIRoute.sharedLinks(home: home)
            do {
                report = try CLIRoute.refreshPersonalSkills(home: home,
                    preferences: .init(file: store.cliSharingFile), apply: repair)
            } catch {
                report = .init()
                report.incomplete = true
            }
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
                if links.existing["skills"] != nil || links.managed["skills"] != nil {
                    Text(t("cliSharing.wholeSkills")).font(.system(size: 11.5)).foregroundColor(.warn)
                        .fixedSize(horizontal: false, vertical: true)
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

            Picker(t("cliSharing.title"), selection: $mode) {
                Text(t("cliSharing.personal")).tag(Mode.personal)
                Text(t("cliSharing.isolated")).tag(Mode.isolated)
                Text(t("cliSharing.custom")).tag(Mode.custom)
            }
            .pickerStyle(.segmented).labelsHidden()
            .onChange(of: mode) { _ in errorMessage = nil; checked = false }

            if mode != .custom {
                Text(t(mode == .personal ? "cliSharing.personalHint" : "cliSharing.isolatedHint"))
                    .font(.system(size: 12)).foregroundColor(.sub).fixedSize(horizontal: false, vertical: true)
            }

            if mode == .custom {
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

            if store.cliSharePreferences.unavailable {
                Text(t("cliSharing.unreadable")).foregroundColor(.warn).font(.system(size: 11.5))
            } else if selection == store.cliSharePreferences && selection.activeFilenames.contains("skills") {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(countText("cliSharing.skillsCount", report.available)).foregroundColor(.txt)
                        Spacer()
                        Button(t(report.missing > 0 ? "cliSharing.repair" : "cliSharing.check")) {
                            reloadLinks(repair: report.missing > 0)
                            checked = true
                        }
                        .disabled(store.terminalChangeLocked)
                    }
                    if report.incomplete {
                        Text(t("cliSharing.incomplete")).foregroundColor(.warn)
                    } else if report.missing > 0 {
                        Text(countText("cliSharing.missing", report.missing)).foregroundColor(.warn)
                    } else if checked && report.conflicts == 0 {
                        Text(t("cliSharing.checked")).foregroundColor(.good)
                    }
                    if report.conflicts > 0 {
                        Text(countText("cliSharing.conflicts", report.conflicts)).foregroundColor(.warn)
                    }
                    if report.manual > 0 {
                        Text(countText("cliSharing.manual", report.manual)).foregroundColor(.sub)
                    }
                }.font(.system(size: 11.5)).controlSize(.small)
            }
            linkSummary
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
                    if let failure = store.saveCLISharePreferences(selection) {
                        reloadLinks()
                        errorMessage = failure
                    } else {
                        reloadLinks()
                        if !report.incomplete && report.conflicts == 0 { dismiss() }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled((selection == store.cliSharePreferences && errorMessage == nil)
                          || (selection.enabled && selection.entries.isEmpty) || store.terminalChangeLocked
                          || store.cliSharePreferences.unavailable)
            }
        }
        .padding(16)
        .frame(width: 380)
        .background(Color.bg)
        .preferredColorScheme(.dark)
        .onAppear {
            if !store.isDemo {
                store.cliSharePreferences = CLIRoute.SharePreferencesRepository(file: store.cliSharingFile).load()
            }
            let saved = store.cliSharePreferences
            draft = saved.entries.isEmpty ? .personal : .init(enabled: true, entries: saved.entries)
            mode = saved == .personal ? .personal : (saved.enabled ? .custom : .isolated)
            if store.isDemo && CommandLine.arguments.contains("--demo-sharing-on") {
                draft = .init(enabled: true, entries: [.skills, .rules])
                mode = .custom
            }
            reloadLinks()
            errorMessage = nil
        }
    }
}
