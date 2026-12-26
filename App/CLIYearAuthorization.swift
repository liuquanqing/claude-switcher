import AppKit
import SwiftUI
import SwitcherCore

@MainActor extension Store {
    static let yearLoginManagementPage = URL(string: "https://claude.ai/settings/claude-code")!

    /// Starts the official one-year authorization for the current desktop account. Nothing is saved
    /// unless the official CLI hands back a complete token for a page locked to this organization.
    func authorizeYearLogin() {
        guard !isDemo, yearAuthorization == nil else { return }
        yearLoginNotice = nil
        guard followsInPanel, !terminalChangeLocked, protection.desktopScope == .subscription,
              let identity = active?.snapshot?.identity, desktopMatchesCLI(identity) else {
            yearLoginNotice = "当前账号或状态还没有确认，请稍后重试。"
            return
        }
        yearAuthorization = Task {
            defer { yearAuthorization = nil }
            do {
                let home = FileManager.default.homeDirectoryForCurrentUser
                let proxy = try await checkedCLIProxy()
                guard desktopMatchesCLI(identity), cliConfiguration().allowsSubscriptionMutation else {
                    throw SafetyError("当前账号或状态还没有确认，请稍后重试。")
                }
                let environment = proxy.cliEnvironment(CLITerminalLaunch.environment(
                    home: home, directory: home.appendingPathComponent(".claude"), inherited: ProcessInfo.processInfo.environment))
                let token = try await CLIYearSignIn.run(executable: CLITerminalLaunch.executable(home: home),
                    environment: environment, identity: identity, track: BoundedCLICommand.track) { page in
                    await MainActor.run { NSWorkspace.shared.open(page) }
                }
                try yearLogins.save(identity, token, .init(createdAt: Date()))
                yearLoginNotice = "授权完成。新开的 claude 会自动使用。"
                await refreshAfterYearLoginChange()
            } catch is CancellationError {
            } catch { yearLoginNotice = error.localizedDescription }
        }
    }

    func cancelYearAuthorization() { yearAuthorization?.cancel() }

    /// Only this Mac's copy. Revoking the token itself happens on the official page.
    func removeYearLogin() async {
        guard !isDemo, yearAuthorization == nil, let identity = active?.snapshot?.identity, identity.isComplete else { return }
        do {
            try yearLogins.remove(identity)
            yearLoginNotice = "已从这台 Mac 移除。要彻底作废，请到官网撤销。"
            invalidateCLIStatus()
            await refreshAfterYearLoginChange()
        } catch { yearLoginNotice = error.localizedDescription }
    }

    private func refreshAfterYearLoginChange() async {
        // A read already in flight began before the change and would be the last word otherwise.
        for _ in 0..<40 where cliStatusRefreshing { try? await Task.sleep(nanoseconds: 250_000_000) }
        await refreshCLI()
    }

    /// The official status names no account for this login, so ownership comes from the keychain key.
    func yearLoginStatus(_ binding: CLIBinding) throws -> CLIStatusPresentation? {
        guard let info = try yearLogins.info(binding.identity), info.isUsable() else { return nil }
        var result = CLIStatusPresentation()
        result.status = .reported
        result.identity = binding.identity
        result.email = binding.identity.email
        result.expectedEnd = info.expiresAt
        result.usesYearLogin = true
        result.checkedBinding = binding
        return result
    }
}

@MainActor struct CLIYearLoginSheet: View {
    @ObservedObject var store: Store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appLanguage) private var language
    @State private var info: CLIYearLogin.Info?
    @State private var confirmRemoval = false

    private func t(_ key: String, _ arguments: [String: String] = [:]) -> String {
        appText(key, language: language, arguments: arguments)
    }
    private var identity: CLIIdentity? { store.active?.snapshot?.identity }
    private var working: Bool { store.yearAuthorization != nil }

    private var state: String {
        guard let info else { return t("yearLogin.none") }
        let format = DateFormatter()
        format.locale = Locale(identifier: language == "en" ? "en_US" : "zh_CN")
        format.dateStyle = .long
        return t(info.isUsable() ? "yearLogin.valid" : "yearLogin.expired", ["date": format.string(from: info.expiresAt)])
    }

    private func reload() { info = identity.flatMap { try? store.yearLogins.info($0) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(t("yearLogin.title")).font(.system(size: 15, weight: .semibold)).foregroundColor(.txt)
            VStack(alignment: .leading, spacing: 4) {
                Text(identity?.email ?? store.current).font(.system(size: 12.5, weight: .medium)).foregroundColor(.txt)
                Text(state).font(.system(size: 11.5)).foregroundColor(info?.isUsable() == true ? .good : .sub)
            }
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 9).fill(Color.card))
            Group {
                Text(t("yearLogin.about"))
                Text(t("yearLogin.limits"))
            }
            .font(.system(size: 11.5)).foregroundColor(.sub).fixedSize(horizontal: false, vertical: true)
            if working {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(t("yearLogin.waiting", ["account": identity?.email ?? store.current]))
                        .font(.system(size: 11.5)).foregroundColor(.warn).fixedSize(horizontal: false, vertical: true)
                }
            } else if let notice = store.yearLoginNotice {
                Text(AppLocalization.message(notice, language: language))
                    .font(.system(size: 11.5)).foregroundColor(.txt).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if info != nil, !working {
                    Button(t("yearLogin.remove"), role: .destructive) { confirmRemoval = true }
                    Link(t("yearLogin.manage"), destination: Store.yearLoginManagementPage).font(.system(size: 11.5))
                }
                Spacer()
                if working {
                    Button(t("common.cancel")) { store.cancelYearAuthorization() }.keyboardShortcut(.cancelAction)
                } else {
                    Button(t("yearLogin.close")) { dismiss() }.keyboardShortcut(.cancelAction)
                    Button(t(info == nil ? "yearLogin.authorize" : "yearLogin.renew")) { store.authorizeYearLogin() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(store.terminalChangeLocked || identity?.isComplete != true)
                }
            }
        }
        .padding(16)
        .frame(width: 380)
        .background(Color.bg)
        .preferredColorScheme(.dark)
        .onAppear { if !working { store.yearLoginNotice = nil }; reload() }
        .onChange(of: working) { _ in reload() }
        .onChange(of: store.yearLoginNotice) { _ in reload() }
        .onChange(of: identity) { _ in reload() }
        .alert(t("yearLogin.removeTitle"), isPresented: $confirmRemoval) {
            Button(t("common.cancel"), role: .cancel) { }
            Button(t("yearLogin.remove"), role: .destructive) { Task { await store.removeYearLogin() } }
        } message: { Text(t("yearLogin.removeMessage")) }
    }
}
