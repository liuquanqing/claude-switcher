import XCTest
import Darwin
@testable import SwitcherCore

final class PersonalEnvironmentTests: XCTestCase {
    private let fm = FileManager.default
    private var home: URL!
    private var source: URL { home.appendingPathComponent(".claude") }
    private var accounts: URL { home.appendingPathComponent(".claude-switcher-cli") }
    private var prefs: CLIRoute.SharePreferencesRepository {
        .init(file: home.appendingPathComponent("store/cli-sharing.json"))
    }

    override func setUpWithError() throws {
        home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try fm.removeItem(at: home) }

    @discardableResult private func skill(_ name: String, in base: URL? = nil) throws -> URL {
        let dir = (base ?? source).appendingPathComponent("skills/" + name)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("fictional".utf8).write(to: dir.appendingPathComponent("SKILL.md"))
        return dir
    }
    private func prepare(_ name: String, _ sharing: CLIRoute.SharePreferences? = nil) throws -> URL {
        let dir = accounts.appendingPathComponent(name)
        try CLIRoute.prepareIsolatedDirectory(dir, home: home, sharing: sharing ?? prefs.load())
        return dir
    }
    private func link(_ path: URL) -> String? { try? fm.destinationOfSymbolicLink(atPath: path.path) }

    func testNewAccountAndLateInstallInheritPersonalItemsOnly() throws {
        let first = try skill("first")
        for item in ["rules", "agents", "commands", "plugins", "projects", "sessions", "session-env"] {
            try fm.createDirectory(at: source.appendingPathComponent(item), withIntermediateDirectories: true)
        }
        try Data("rules".utf8).write(to: source.appendingPathComponent("CLAUDE.md"))
        try Data("{}".utf8).write(to: source.appendingPathComponent("settings.json"))
        let a = try prepare("A")
        XCTAssertEqual(link(a.appendingPathComponent("skills/first")), first.path)
        XCTAssertNil(link(a.appendingPathComponent("skills")))
        for item in ["CLAUDE.md", "rules", "agents", "commands"] {
            XCTAssertEqual(link(a.appendingPathComponent(item)), source.appendingPathComponent(item).path)
        }
        for item in ["plugins", "projects", "sessions", "session-env", "settings.json"] {
            XCTAssertFalse(fm.fileExists(atPath: a.appendingPathComponent(item).path))
        }
        let b = try prepare("B")
        let late = try skill("later")
        let report = try CLIRoute.refreshPersonalSkills(home: home, preferences: prefs)
        XCTAssertEqual(report.added, 2)
        for account in [a,b] { XCTAssertEqual(link(account.appendingPathComponent("skills/later")), late.path) }
        XCTAssertEqual(try CLIRoute.refreshPersonalSkills(home: home, preferences: prefs).added, 0)
        try fm.removeItem(at: late)
        _ = try CLIRoute.refreshPersonalSkills(home: home, preferences: prefs)
        XCTAssertNil(link(a.appendingPathComponent("skills/later")))
        XCTAssertTrue(fm.fileExists(atPath: first.path))
    }

    func testLegacyAndCustomPreferencesAndMalformedInput() throws {
        XCTAssertEqual(prefs.load(), .personal)
        try prefs.save(.disabled)
        XCTAssertEqual(prefs.load(), .disabled)
        let custom = CLIRoute.SharePreferences(enabled: true, entries: [.rules])
        try prefs.save(custom)
        XCTAssertEqual(prefs.load(), custom)
        try skill("sample")
        let a = try prepare("A")
        XCTAssertNil(link(a.appendingPathComponent("skills/sample")))
        try CLIPrivateFile.write(Data(#"{"enabled":true,"entries":[]}"#.utf8), to: prefs.file)
        XCTAssertEqual(prefs.load(), .personal)
        _ = try prepare("A")
        for json in ["{", "{}", #"{"enabled":true}"#, #"{"enabled":true,"entries":["unknown"]}"#] {
            try CLIPrivateFile.write(Data(json.utf8), to: prefs.file)
            XCTAssertTrue(prefs.load().unavailable)
            _ = try prepare("A")
            XCTAssertNotNil(link(a.appendingPathComponent("skills/sample")))
        }
        try prefs.save(.disabled)
        try CLIRoute.syncAllIsolatedDirectories(home: home, sharing: prefs.load())
        XCTAssertNil(link(a.appendingPathComponent("skills/sample")))
        XCTAssertTrue(fm.fileExists(atPath: source.appendingPathComponent("skills/sample/SKILL.md").path))
    }

    func testLegacyDirectoryAndManualSkillLinksAndPrivateFilesArePreserved() throws {
        let original = try skill("original")
        let local = try prepare("Local", .disabled)
        let legacy = try prepare("Legacy", .disabled)
        try fm.createSymbolicLink(atPath: legacy.appendingPathComponent("skills").path,
                                   withDestinationPath: "../../.claude/skills")
        try skill("custom", in: local)
        try skill("custom")
        let manual = local.appendingPathComponent("skills/original")
        try fm.createSymbolicLink(at: manual, withDestinationURL: original)
        let privateNames = [".claude.json", ".credentials.json", "history.jsonl", "settings.json"]
        for f in privateNames { try Data("fixture".utf8).write(to: local.appendingPathComponent(f)) }
        let addition = try skill("addition")
        let report = try CLIRoute.refreshPersonalSkills(home: home, preferences: prefs)
        XCTAssertEqual(report.added, 1)
        XCTAssertEqual(report.conflicts, 1)
        XCTAssertEqual(link(local.appendingPathComponent("skills/addition")), addition.path)
        XCTAssertNil(link(local.appendingPathComponent("skills/custom")))
        XCTAssertEqual(link(legacy.appendingPathComponent("skills")), "../../.claude/skills")
        try CLIRoute.syncAllIsolatedDirectories(home: home, sharing: .disabled)
        XCTAssertEqual(link(manual), original.path)
        XCTAssertEqual(link(legacy.appendingPathComponent("skills")), "../../.claude/skills")
        XCTAssertNil(link(local.appendingPathComponent("skills/addition")))
        for f in privateNames { XCTAssertEqual(try Data(contentsOf: local.appendingPathComponent(f)), Data("fixture".utf8)) }
    }

    func testReservedCloudDirectoriesAliasesAndEscapingLinksAreExcluded() throws {
        let cloud = try skill("synced/remote")
        try skill("SyNcEd")
        try skill(".backup")
        let personal = try skill("portable", in: home.appendingPathComponent("toolkit"))
        for (name,dest) in [("cloud-alias", cloud), ("personal-link",personal)] {
            try fm.createSymbolicLink(at: source.appendingPathComponent("skills/" + name), withDestinationURL: dest)
        }
        let a = try prepare("A")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: a.appendingPathComponent("skills").path), ["personal-link"])
        XCTAssertTrue(fm.fileExists(atPath: a.appendingPathComponent("skills/personal-link/SKILL.md").path))
        try skill("synced/owned", in: a)
        _ = try prepare("A", .disabled)
        XCTAssertTrue(fm.fileExists(atPath: a.appendingPathComponent("skills/synced/owned/SKILL.md").path))
    }

    func testDryRunRepairAndManualReplacementRemainIndependent() throws {
        let original = try skill("tools")
        let a = try prepare("A")
        let linkURL = a.appendingPathComponent("skills/tools")
        try fm.removeItem(at: linkURL)
        let check = try CLIRoute.refreshPersonalSkills(home: home, preferences: prefs, apply: false)
        XCTAssertEqual(check.missing, 1)
        XCTAssertNil(link(linkURL))
        XCTAssertEqual(try CLIRoute.refreshPersonalSkills(home: home, preferences: prefs).added, 1)
        try fm.moveItem(at: linkURL, to: a.appendingPathComponent("moved-link"))
        try fm.createSymbolicLink(at: linkURL, withDestinationURL: original)
        try CLIRoute.syncAllIsolatedDirectories(home: home, sharing: .disabled)
        XCTAssertEqual(link(linkURL), original.path, "recreated same-path links belong to the user")
        XCTAssertTrue(fm.fileExists(atPath: original.appendingPathComponent("SKILL.md").path))
    }

    func testSourceDotfilesLinkAndExistingManualLinkHaveNoConflict() throws {
        let original = try skill("portable", in: home.appendingPathComponent(".agents"))
        let a = try prepare("A", .disabled)
        let manual = a.appendingPathComponent("skills/portable")
        let alias = source.appendingPathComponent("skills/portable")
        for directory in [manual,alias] { try fm.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true) }
        try fm.createSymbolicLink(at: alias, withDestinationURL: original)
        try fm.createSymbolicLink(at: manual, withDestinationURL: alias)
        let report = try CLIRoute.refreshPersonalSkills(home: home, preferences: prefs)
        XCTAssertEqual(report.manual, 1)
        XCTAssertEqual(report.conflicts, 0)
        XCTAssertEqual(link(manual), alias.path)
        XCTAssertFalse(fm.fileExists(atPath: a.appendingPathComponent(CLIRoute.skillMarker).path))
    }

    func testAccountSymlinkAndPluginFoldersAreNeverPublishedAsSkills() throws {
        let outside = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: outside) }
        let external = try skill("external", in: outside)
        let a = try prepare("A", .disabled)
        let privateSkill = try skill("private", in: a)
        let plugin = try skill("plugin")
        try fm.createDirectory(at: plugin.appendingPathComponent(".claude-plugin"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: source.appendingPathComponent("skills/private"), withDestinationURL: privateSkill)
        try fm.createSymbolicLink(at: source.appendingPathComponent("skills/external"), withDestinationURL: external)
        let b = try prepare("B")
        XCTAssertFalse(fm.fileExists(atPath: b.appendingPathComponent("skills").path))
        try fm.createSymbolicLink(at: b.appendingPathComponent("skills"), withDestinationURL: outside)
        try skill("new")
        let report = try CLIRoute.refreshPersonalSkills(home: home, preferences: prefs)
        XCTAssertEqual(report.conflicts, 1)
        XCTAssertNil(link(outside.appendingPathComponent("new")))
        XCTAssertEqual(link(b.appendingPathComponent("skills")), outside.path)
        XCTAssertNotNil(link(a.appendingPathComponent("skills/new")))
    }

    func testExplicitOptOutAlsoStopsFutureAdditionsAndDoesNotTouchCloudOnlyDirectory() throws {
        let a = try prepare("A")
        let remote = try skill("synced/only", in: a)
        let original = try skill("alpha")
        try prefs.save(.disabled)
        XCTAssertEqual(try CLIRoute.refreshPersonalSkills(home: home, preferences: prefs).added, 0)
        let b = try prepare("B")
        XCTAssertNil(link(b.appendingPathComponent("skills/alpha")))
        try prefs.save(.personal)
        XCTAssertEqual(try CLIRoute.refreshPersonalSkills(home: home, preferences: prefs).added, 2)
        XCTAssertEqual(link(a.appendingPathComponent("skills/alpha")), original.path)
        XCTAssertTrue(fm.fileExists(atPath: remote.path))
        try prefs.save(.disabled)
        try CLIRoute.syncAllIsolatedDirectories(home: home, sharing: prefs.load())
        XCTAssertNil(link(a.appendingPathComponent("skills/alpha")))
        XCTAssertEqual(try String(contentsOf: remote.appendingPathComponent("SKILL.md"), encoding: .utf8), "fictional")
    }

    func testUntrustedReceiptDoesNotRevokeOrPreventUsingAnAccount() throws {
        let original = try skill("portable")
        let a = try prepare("A")
        let b = try prepare("B")
        let marker = a.appendingPathComponent(CLIRoute.skillMarker)
        try Data("bad".utf8).write(to: marker)
        try skill("later")
        XCTAssertNoThrow(try prepare("A"))
        let result = try CLIRoute.refreshPersonalSkills(home: home, preferences: prefs)
        XCTAssertTrue(result.incomplete)
        XCTAssertEqual(link(a.appendingPathComponent("skills/portable")), original.path)
        XCTAssertNil(link(a.appendingPathComponent("skills/later")))
        XCTAssertNotNil(link(b.appendingPathComponent("skills/later")))
        XCTAssertEqual(try Data(contentsOf: marker), Data("bad".utf8))
    }

    func testLegacyWholeSkillsLinkIsNotTraversedOrAdopted() throws {
        let legacy = try prepare("Legacy", .disabled)
        try skill("one")
        try skill("synced/remote")
        try fm.createSymbolicLink(at: legacy.appendingPathComponent("skills"), withDestinationURL: source.appendingPathComponent("skills"))
        let report = try CLIRoute.refreshPersonalSkills(home: home, preferences: prefs)
        XCTAssertEqual(report.sharedFolders, 1)
        XCTAssertEqual(report.added, 0)
        XCTAssertFalse(fm.fileExists(atPath: legacy.appendingPathComponent(CLIRoute.skillMarker).path))
        _ = try prepare("Legacy", .disabled)
        XCTAssertEqual(link(legacy.appendingPathComponent("skills")), source.appendingPathComponent("skills").path)
        XCTAssertTrue(fm.fileExists(atPath: source.appendingPathComponent("skills/synced/remote/SKILL.md").path))
    }
}
