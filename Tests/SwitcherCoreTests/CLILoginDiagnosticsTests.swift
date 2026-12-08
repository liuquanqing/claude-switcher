import XCTest
import Darwin
@testable import SwitcherCore

final class CLILoginDiagnosticsTests: XCTestCase {
    func testSanitizedEmailHintAcceptsNormalAndRejectsInjection() {
        XCTAssertEqual(CLILoginDiagnostics.sanitizedEmailHint("  user+tag@privaterelay.appleid.com \n"),
                       "user+tag@privaterelay.appleid.com")
        XCTAssertNil(CLILoginDiagnostics.sanitizedEmailHint(nil))
        XCTAssertNil(CLILoginDiagnostics.sanitizedEmailHint(""))
        XCTAssertNil(CLILoginDiagnostics.sanitizedEmailHint("--console"))
        XCTAssertNil(CLILoginDiagnostics.sanitizedEmailHint("-flag@example.com"))
        XCTAssertNil(CLILoginDiagnostics.sanitizedEmailHint("user name@example.com"))
        XCTAssertNil(CLILoginDiagnostics.sanitizedEmailHint("user@example.com\n--sso"))
        XCTAssertNil(CLILoginDiagnostics.sanitizedEmailHint("no-at-sign.com"))
        XCTAssertNil(CLILoginDiagnostics.sanitizedEmailHint("a@b@c.com"))
        XCTAssertNil(CLILoginDiagnostics.sanitizedEmailHint("user@.bad.com"))
    }

    func testClassifyDebugLogMapsKnownOAuthFailuresInZHAndEN() {
        XCTAssertEqual(CLILoginDiagnostics.classifyDebugLog("... oauth_callback_account_on_hold ..."), .accountOnHold)
        XCTAssertEqual(CLILoginDiagnostics.classifyDebugLog("... oauth_callback_state_mismatch ..."), .staleAuthorizationTab)
        XCTAssertEqual(CLILoginDiagnostics.classifyDebugLog("... oauth_callback_authorize_error ..."), .browserAuthorizationCanceled)
        XCTAssertEqual(CLILoginDiagnostics.classifyDebugLog("... oauth_exchange_invalid_code ..."), .codeRefused)
        XCTAssertEqual(CLILoginDiagnostics.classifyDebugLog("... oauth_callback_server_start_failed ..."), .localCallbackUnavailable)
        XCTAssertEqual(CLILoginDiagnostics.classifyDebugLog("... cli_auth_login_not_saved ..."), .keychainSaveFailed)
        XCTAssertEqual(CLILoginDiagnostics.classifyDebugLog("AxiosError: [url=https://platform.claude.com/v1/oauth/token,status=502]"),
                       .networkOrProxyInterrupted)
        XCTAssertNil(CLILoginDiagnostics.classifyDebugLog("Login successful."))
        XCTAssertTrue(CLILoginDiagnostics.FailureReason.browserAuthorizationCanceled.summary(english: true).contains("private window"))
        XCTAssertTrue(CLILoginDiagnostics.FailureReason.browserAuthorizationCanceled.summary(english: false).contains("无痕窗口"))
    }

    func testExclusiveAttemptFilesEnforce0600AndRejectCollisionsHardlinksSymlinksAndFIFOs() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("cli-login-diag-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let diagDir = root.appendingPathComponent("Diagnostics", isDirectory: true)

        // Two distinct attempts get separate exclusive 0700 directories
        let attemptA = try CLILoginDiagnostics.createExclusiveAttemptFiles(in: diagDir, attemptID: "attempt-A")
        let attemptB = try CLILoginDiagnostics.createExclusiveAttemptFiles(in: diagDir, attemptID: "attempt-B")
        XCTAssertNotEqual(attemptA.directory, attemptB.directory)
        XCTAssertEqual((try fm.attributesOfItem(atPath: attemptA.directory.path)[.posixPermissions] as? NSNumber)?.intValue, 0o700)

        // Duplicate attemptID must fail atomically via mkdir EEXIST
        XCTAssertThrowsError(try CLILoginDiagnostics.createExclusiveAttemptFiles(in: diagDir, attemptID: "attempt-A"))

        // Result file with 0600 succeeds; looser (0644) or executable (0700) permissions must be rejected
        try Data("browserAuthorizationCanceled\n".utf8).write(to: attemptA.resultFile)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: attemptA.resultFile.path)
        XCTAssertNil(CLILoginDiagnostics.readAttemptResult(from: attemptA.resultFile))
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: attemptA.resultFile.path)
        XCTAssertNil(CLILoginDiagnostics.readAttemptResult(from: attemptA.resultFile))
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: attemptA.resultFile.path)
        XCTAssertEqual(CLILoginDiagnostics.readAttemptResult(from: attemptA.resultFile), .browserAuthorizationCanceled)
        XCTAssertNil(CLILoginDiagnostics.readAttemptResult(from: attemptB.resultFile))

        // Hardlink must be rejected (st_nlink > 1)
        let hardlinkAlias = root.appendingPathComponent("hardlink-alias")
        XCTAssertEqual(link(attemptA.resultFile.path, hardlinkAlias.path), 0)
        XCTAssertNil(CLILoginDiagnostics.readAttemptResult(from: attemptA.resultFile))
        try fm.removeItem(at: hardlinkAlias)
        XCTAssertEqual(CLILoginDiagnostics.readAttemptResult(from: attemptA.resultFile), .browserAuthorizationCanceled)

        // FIFO must be rejected immediately without blocking (O_NONBLOCK)
        let fifoPath = attemptB.directory.appendingPathComponent("result.txt")
        XCTAssertEqual(mkfifo(fifoPath.path, 0o600), 0)
        XCTAssertNil(CLILoginDiagnostics.readAttemptResult(from: fifoPath))

        // Symlinked result file and symlinked parent directory must be rejected
        let outside = root.appendingPathComponent("outside.result")
        try Data("browserAuthorizationCanceled\n".utf8).write(to: outside)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: outside.path)
        let symlinkRes = attemptA.directory.appendingPathComponent("sym.txt")
        try fm.createSymbolicLink(atPath: symlinkRes.path, withDestinationPath: outside.path)
        XCTAssertNil(CLILoginDiagnostics.readAttemptResult(from: symlinkRes))
        try fm.removeItem(at: symlinkRes)

        let symlinkDir = root.appendingPathComponent("SymDiag", isDirectory: true)
        try fm.createSymbolicLink(atPath: symlinkDir.path, withDestinationPath: diagDir.path)
        XCTAssertThrowsError(try CLILoginDiagnostics.createExclusiveAttemptFiles(in: symlinkDir, attemptID: "attempt-C"))

        // Cleanup removes attemptA directory without touching attemptB
        CLILoginDiagnostics.cleanupAttemptFiles(attemptA)
        XCTAssertFalse(fm.fileExists(atPath: attemptA.directory.path))
        XCTAssertTrue(fm.fileExists(atPath: attemptB.directory.path))
    }
}
