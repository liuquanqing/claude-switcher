import XCTest
@testable import SwitcherCore

@MainActor final class RecoveryMemoryIO: CLICredentialIO {
    var credentials: Data?, document: Data?, marker: String? = "A"
    var backups: [String: Data] = [:]
    var failWrite = false, corruptReadback = false
    var liveWrites = 0
    func readCredentials() throws -> Data? { credentials }
    func writeCredentials(_ data: Data?) throws { liveWrites += 1; credentials = data }
    func readIdentityDocument() throws -> Data? { document }
    func writeIdentityDocument(_ data: Data?) throws { liveWrites += 1; document = data }
    func readMarker() throws -> String? { marker }
    func writeMarker(_ value: String?) throws { liveWrites += 1; marker = value }
    func readBackup(_ name: String) throws -> Data? { backups[name] }
    func writeBackup(_ name: String, data: Data) throws {
        if failWrite { throw SafetyError("fixture denied") }
        backups[name] = corruptReadback ? Data("{}".utf8) : data
    }
}

@MainActor final class CLIBackupRecoveryTests: XCTestCase {
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    let a = CLIIdentity(accountID: "fixture-a", organizationID: "org-a", email: "same@example.test")
    let b = CLIIdentity(accountID: "fixture-b", organizationID: "org-b", email: "same@example.test")
    func login(_ id: CLIIdentity, token: String, expired: Bool = false, refresh: Bool = true) throws -> CLIOwnedLogin {
        CLIOwnedLogin(oauth: try CLIJSON.encode(["accessToken":token,"refreshToken":refresh ? "fake-refresh-"+token : "", "expiresAt":date.addingTimeInterval(expired ? -60 : 3600).timeIntervalSince1970*1000]),
                      metadata: try CLIJSON.encode(["accountUuid":id.accountID!,"organizationUuid":id.organizationID!,"emailAddress":id.email!]))
    }
    func raw(_ login: CLIOwnedLogin) throws -> Data {
        try CLIJSON.encode(["claudeAiOauth":CLIJSON.object(login.oauth!),"oauthAccount":CLIJSON.object(login.metadata!)])
    }
    func fixture() throws -> RecoveryMemoryIO {
        let io = RecoveryMemoryIO(), live = try login(a, token: "a")
        io.credentials = try CLIJSON.replacing(nil, key:"claudeAiOauth", with:live.oauth)
        io.document = try CLIJSON.replacing(nil, key:"oauthAccount", with:live.metadata)
        io.backups["B"] = try raw(login(b, token:"old-b", expired:true))
        return io
    }
    func recover(_ io: RecoveryMemoryIO,
                 requireUsableLogin: Bool = false,
                 renew: (CLIOwnedLogin, CLIIdentity) async throws -> CLIRecoveredLogin,
                 remote: ((String) async throws -> CLIIdentity)? = nil) async throws -> CLIBackupRecovery.Outcome {
        try await CLIBackupRecovery.prepare(target:.init(name:"B",identity:b), io:io, now:{self.date},
            requireUsableLogin:requireUsableLogin, renew:renew,
            remote:remote ?? { token in guard token == "new-b" else { throw SafetyError("fake stale") }; return self.b })
    }
    func testLegacyRenewalUpgradesBackupWithoutTouchingDefaultAndRoundTrips() async throws {
        let io = try fixture(), oldLive = io.credentials
        var calls = 0, cleaned = false
        let outcome = try await recover(io, renew: { _, _ in
            calls += 1; return CLIRecoveredLogin(login:try self.login(self.b,token:"new-b"),finish:{cleaned = true})
        })
        XCTAssertEqual(outcome,.recovered); XCTAssertTrue(cleaned); XCTAssertEqual(calls,1)
        XCTAssertEqual(io.credentials,oldLive); XCTAssertEqual(io.liveWrites,0)
        XCTAssertEqual(try CLIBackup(data:io.backups["B"]!).trustedIdentity(),b)
        _ = try await recover(io,renew:{_,_ in XCTFail("already valid must not renew"); throw SafetyError("unexpected")})
        let profiles: [CLIProfileIdentity] = [.init(name:"A",identity:a),.init(name:"B",identity:b)]
        let transaction = CLITransaction(io:io,now:{self.date})
        for target in [profiles[1],profiles[0]] {
            _ = try await CLILinkedSwitch.run(transaction:transaction,target:target,profiles:profiles,requiresTargetLogin:true,
                remote:{ $0 == "a" ? self.a : self.b },quit:{true},move:{{}})
            XCTAssertEqual(try transaction.readOwned().identity,target.identity)
        }
        XCTAssertEqual(io.credentials,oldLive)
    }
    func testTrustedExpiredBackupRetainsStoredLoginPathWithoutRenewal() async throws {
        let io = try fixture()
        io.backups["B"] = try CLIBackup.verifiedData(login: login(b, token:"old-b", expired:true), identity:b, now:date.addingTimeInterval(-3600))
        let outcome = try await recover(io, renew:{_,_ in XCTFail("trusted backup should not force rotation"); throw SafetyError("unexpected")})
        XCTAssertEqual(outcome,.notNeeded); XCTAssertEqual(io.liveWrites,0)
        let plan = try await CLITransaction(io:io,now:{self.date}).prepare(target:.init(name:"B",identity:b),
            profiles:[.init(name:"A",identity:a),.init(name:"B",identity:b)],requiresTargetLogin:true,remote:{_ in self.a})
        XCTAssertEqual(plan.restoration,.storedLogin)
    }
    func testLiveTargetWinsOverExpiredParkedBackup() async throws {
        let io = try fixture(), newer = try login(b,token:"new-b")
        io.credentials = try CLIJSON.replacing(nil,key:"claudeAiOauth",with:newer.oauth)
        io.document = try CLIJSON.replacing(nil,key:"oauthAccount",with:newer.metadata)
        let outcome = try await recover(io,renew:{_,_ in XCTFail("must preserve live login"); throw SafetyError("unexpected")})
        XCTAssertEqual(outcome,.notNeeded); XCTAssertEqual(io.liveWrites,0)
    }
    func testOnlyMatchingBackupWithUsableAccessOrRefreshIsOffered() throws {
        XCTAssertFalse(try CLIBackupRecovery.canAttemptRestore(nil, expected: b, now: date))
        let expiredRefreshable = try raw(login(b, token: "old-b", expired: true))
        XCTAssertTrue(try CLIBackupRecovery.canAttemptRestore(expiredRefreshable, expected: b, now: date))
        let different = try raw(login(a, token: "other"))
        XCTAssertThrowsError(try CLIBackupRecovery.canAttemptRestore(different, expected: b, now: date))
        let empty = try raw(CLIOwnedLogin(oauth: CLIJSON.encode(["accessToken": "", "refreshToken": "", "expiresAt": 0]),
                                         metadata: login(b, token: "old-b").metadata))
        XCTAssertThrowsError(try CLIBackupRecovery.canAttemptRestore(empty, expected: b, now: date))
        let expiredOnly = try raw(login(b, token: "old-b", expired: true, refresh: false))
        XCTAssertThrowsError(try CLIBackupRecovery.canAttemptRestore(expiredOnly, expected: b, now: date))
    }
    func testExplicitRestoreRenewsExpiredBackupWhenOnlyMatchingAccountMetadataRemains() async throws {
        for previouslyVerified in [false, true] {
            let io = try fixture()
            let saved = try login(b, token: "old-b", expired: true)
            let renewed = try login(b, token: "new-b")
            io.credentials = try CLIJSON.encode(["claudeAiOauth": ["accessToken": "", "refreshToken": "", "expiresAt": 0]])
            io.document = try CLIJSON.replacing(nil, key: "oauthAccount", with: saved.metadata)
            io.backups["B"] = previouslyVerified
                ? try CLIBackup.verifiedData(login: saved, identity: b, now: date.addingTimeInterval(-3600))
                : try raw(saved)
            var finished = false
            let result = try await recover(io, requireUsableLogin: true, renew: { seed, identity in
                XCTAssertEqual(seed, saved)
                XCTAssertEqual(identity, self.b)
                return CLIRecoveredLogin(login: renewed, finish: { finished = true })
            })
            XCTAssertEqual(result, .recovered)
            XCTAssertTrue(finished)
            XCTAssertEqual(io.liveWrites, 0)
            let target = CLIProfileIdentity(name: "B", identity: b)
            let transaction = CLITransaction(io: io, now: { self.date })
            let plan = try await transaction.prepare(target: target, profiles: [target], requiresTargetLogin: true, remote: {
                XCTAssertEqual($0, "new-b")
                return self.b
            })
            try transaction.persistOutgoing(plan)
            XCTAssertEqual(try transaction.apply(plan, requireUsableLogin: true), .verifiedLogin)
            XCTAssertEqual(try transaction.readOwned(), renewed)
        }
    }

    func testExplicitRestorePreservesExistingExpiredDefaultCredentialsForNativeRenewal() async throws {
        let io = try fixture(), live = try login(b, token: "current-b", expired: true)
        io.credentials = try CLIJSON.replacing(nil, key: "claudeAiOauth", with: live.oauth)
        io.document = try CLIJSON.replacing(nil, key: "oauthAccount", with: live.metadata)
        let previous = io.backups
        do {
            _ = try await recover(io, requireUsableLogin: true, renew: { _, _ in
                XCTFail("existing refresh credential must not be duplicated into a recovery directory")
                throw SafetyError("unexpected renewal")
            })
            XCTFail("an expired default must not be reported as restored")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("官方 CLI"))
        }
        XCTAssertEqual(try CLITransaction(io: io).readOwned(), live)
        XCTAssertEqual(io.backups, previous)
        XCTAssertEqual(io.liveWrites, 0)
    }
    func testMissingRefreshRequiresLoginWithoutMutation() async throws {
        let io = try fixture(); io.backups["B"] = try raw(login(b,token:"old-b",expired:true,refresh:false))
        let before = io.backups
        do { _ = try await recover(io,renew:{_,_ in XCTFail("no refresh secret"); throw SafetyError("unexpected")}); XCTFail() } catch {}
        XCTAssertEqual(io.backups,before); XCTAssertEqual(io.liveWrites,0)
    }
    func testNativeFailureDoesNotConsumeOrOverwriteStoredBackup() async throws {
        let io = try fixture(), before = io.backups
        do { _ = try await recover(io,renew:{_,_ in throw SafetyError("fixture timeout")}); XCTFail() } catch {}
        XCTAssertEqual(io.backups,before); XCTAssertEqual(io.liveWrites,0)
    }
    func testExpiredOutputAndWrongOrganizationAreRejected() async throws {
        for bad in [try login(b,token:"old-b",expired:true), try login(a,token:"new-b")] {
            let io = try fixture(), before = io.backups
            var cleaned = false
            do { _ = try await recover(io,renew:{_,_ in CLIRecoveredLogin(login:bad,finish:{cleaned = true})}); XCTFail() } catch {}
            XCTAssertEqual(io.backups,before); XCTAssertFalse(cleaned)
        }
    }
    func testRemoteMismatchOrFailureRetainsRecoveryAndOldBackup() async throws {
        for mismatch in [false,true] {
            let io = try fixture(), before = io.backups
            var cleaned = false
            do { _ = try await recover(io,renew:{_,_ in CLIRecoveredLogin(login:try self.login(self.b,token:"new-b"),finish:{cleaned = true})},
                remote:{_ in if mismatch { return self.a }; throw SafetyError("fixture 429") }); XCTFail() } catch {}
            XCTAssertEqual(io.backups,before); XCTAssertFalse(cleaned)
        }
    }
    func testConcurrentDefaultOrTargetChangeIsPreserved() async throws {
        for targetChanges in [false,true] {
            let io = try fixture()
            var cleaned = false
            do { _ = try await recover(io,renew:{_,_ in
                if targetChanges { io.backups["B"] = try self.raw(self.login(self.b,token:"external")) }
                else { io.credentials = Data("{}".utf8) }
                return CLIRecoveredLogin(login:try self.login(self.b,token:"new-b"),finish:{cleaned = true})
            }); XCTFail() } catch {}
            XCTAssertFalse(cleaned); XCTAssertEqual(io.liveWrites,0)
            if targetChanges { XCTAssertEqual(try CLIBackup(data:io.backups["B"]!).login.usableAccessToken(now:date),"external") }
            else { XCTAssertEqual(io.credentials,Data("{}".utf8)) }
        }
    }
    func testFailedWriteOrReadbackNeverCleansRenewedCredential() async throws {
        for corrupt in [false,true] {
            let io = try fixture(); io.failWrite = !corrupt; io.corruptReadback = corrupt
            var cleaned = false
            do { _ = try await recover(io,renew:{_,_ in CLIRecoveredLogin(login:try self.login(self.b,token:"new-b"),finish:{cleaned = true})}); XCTFail() }
            catch { XCTAssertTrue(error is CLIRecoveryPersistenceFailure) }
            XCTAssertFalse(cleaned); XCTAssertEqual(io.liveWrites,0)
        }
    }
    func testCleanupFailureDoesNotInvalidateVerifiedBackup() async throws {
        let io = try fixture()
        let outcome = try await recover(io,renew:{_,_ in CLIRecoveredLogin(login:try self.login(self.b,token:"new-b"),finish:{throw SafetyError("fixture cleanup")})})
        XCTAssertEqual(outcome,.recoveredCleanupPending)
        XCTAssertEqual(try CLIBackup(data:io.backups["B"]!).trustedIdentity(),b)
    }
    func testRequiredTargetLoginDoesNotClearDefaultOrQuitDesktop() async throws {
        let io = try fixture(); io.backups.removeAll()
        var quit = false
        do {
            _ = try await CLILinkedSwitch.run(transaction:CLITransaction(io:io,now:{self.date}),target:.init(name:"B",identity:b),
                profiles:[.init(name:"A",identity:a),.init(name:"B",identity:b)],requiresTargetLogin:true,
                remote:{_ in self.a},quit:{quit = true; return true},move:{{}})
            XCTFail()
        } catch {}
        XCTAssertFalse(quit); XCTAssertEqual(io.liveWrites,0); XCTAssertTrue(io.backups.isEmpty)
    }
    func testPrepareOutgoingRenewsOvernightExpiredRotatedDefaultAndSwitchFollows() async throws {
        let io = RecoveryMemoryIO()
        let rotatedExpiredA = try login(a, token: "rotated-expired-a", expired: true)
        let olderA = CLIOwnedLogin(
            oauth: try CLIJSON.encode(["accessToken": "older-a", "refreshToken": "fake-refresh-older-a",
                                       "expiresAt": date.addingTimeInterval(-7200).timeIntervalSince1970 * 1000]),
            metadata: rotatedExpiredA.metadata
        )
        let freshA = try login(a, token: "fresh-a", expired: false)
        let freshB = try login(b, token: "fresh-b", expired: false)
        io.credentials = try CLIJSON.replacing(nil, key: "claudeAiOauth", with: rotatedExpiredA.oauth)
        io.document = try CLIJSON.replacing(nil, key: "oauthAccount", with: rotatedExpiredA.metadata)
        io.backups["A"] = try CLIBackup.verifiedData(login: olderA, identity: a, now: date.addingTimeInterval(-7200))
        io.backups["B"] = try CLIBackup.verifiedData(login: freshB, identity: b, now: date.addingTimeInterval(-60))
        let profiles: [CLIProfileIdentity] = [.init(name: "A", identity: a), .init(name: "B", identity: b)]
        var cleaned = false
        let out = try await CLIBackupRecovery.prepareOutgoing(profiles: profiles, target: profiles[1], io: io, now: { self.date },
            renew: { seed, identity in
                XCTAssertEqual(seed, rotatedExpiredA)
                XCTAssertEqual(identity, self.a)
                return CLIRecoveredLogin(login: freshA, finish: { cleaned = true })
            },
            remote: { token in
                XCTAssertEqual(token, "fresh-a")
                return self.a
            })
        XCTAssertEqual(out, .recovered)
        XCTAssertTrue(cleaned)
        XCTAssertEqual(io.liveWrites, 0)
        // Now CLITransaction must switch cleanly from A -> B while retaining freshA in backups["A"].
        let tx = CLITransaction(io: io, now: { self.date })
        let plan = try await tx.prepare(target: profiles[1], profiles: profiles, requiresTargetLogin: true, remote: { token in
            XCTAssertEqual(token, "fresh-b")
            return self.b
        })
        try tx.persistOutgoing(plan)
        let restoration = try tx.apply(plan, requireUsableLogin: true)
        XCTAssertEqual(restoration, .verifiedLogin)
        XCTAssertEqual(try tx.readOwned().identity, b)
        XCTAssertEqual(try CLIBackup(data: io.backups["A"]!).login, freshA)
    }
    func testPrepareOutgoingRenewsSameAccountExpiredDefaultSoTargetPrepareSucceeds() async throws {
        let io = RecoveryMemoryIO()
        let expiredB = try login(b, token: "expired-b", expired: true)
        let freshB = try login(b, token: "fresh-b", expired: false)
        io.credentials = try CLIJSON.replacing(nil, key: "claudeAiOauth", with: expiredB.oauth)
        io.document = try CLIJSON.replacing(nil, key: "oauthAccount", with: expiredB.metadata)
        let profiles: [CLIProfileIdentity] = [.init(name: "A", identity: a), .init(name: "B", identity: b)]
        let out = try await CLIBackupRecovery.prepareOutgoing(profiles: profiles, target: profiles[1], io: io, now: { self.date },
            renew: { _, _ in CLIRecoveredLogin(login: freshB) },
            remote: { _ in self.b })
        XCTAssertEqual(out, .recovered)
        // Target prepare with requireUsableLogin=true now sees the fresh backup and does NOT throw or rotate again.
        let targetOut = try await CLIBackupRecovery.prepare(target: profiles[1], io: io, now: { self.date }, requireUsableLogin: true,
            renew: { _, _ in XCTFail("already renewed into backup"); throw SafetyError("unexpected") },
            remote: { _ in self.b })
        XCTAssertEqual(targetOut, .notNeeded)
        let tx = CLITransaction(io: io, now: { self.date })
        let plan = try await tx.prepare(target: profiles[1], profiles: profiles, requiresTargetLogin: true, remote: { _ in self.b })
        try tx.persistOutgoing(plan)
        let restoration = try tx.apply(plan, requireUsableLogin: true)
        XCTAssertEqual(restoration, .verifiedLogin)
        XCTAssertEqual(try tx.readOwned().usableAccessToken(now: date), "fresh-b")
    }
    func testPrepareOutgoingSkipsUnchangedTrustedBackupAndRejectsConcurrentMutation() async throws {
        let io = RecoveryMemoryIO()
        let expiredA = try login(a, token: "expired-a", expired: true)
        io.credentials = try CLIJSON.replacing(nil, key: "claudeAiOauth", with: expiredA.oauth)
        io.document = try CLIJSON.replacing(nil, key: "oauthAccount", with: expiredA.metadata)
        io.backups["A"] = try CLIBackup.verifiedData(login: expiredA, identity: a, now: date.addingTimeInterval(-3600))
        let profiles: [CLIProfileIdentity] = [.init(name: "A", identity: a), .init(name: "B", identity: b)]
        let skipped = try await CLIBackupRecovery.prepareOutgoing(profiles: profiles, target: profiles[1], io: io, now: { self.date },
            renew: { _, _ in XCTFail("unchanged trusted outgoing backup must not force rotation"); throw SafetyError("unexpected") },
            remote: { _ in self.a })
        XCTAssertEqual(skipped, .notNeeded)

        // Mutate live credentials during async renewal -> must reject and preserve existing backup.
        let io2 = RecoveryMemoryIO()
        let rotatedA = try login(a, token: "rotated-a", expired: true)
        io2.credentials = try CLIJSON.replacing(nil, key: "claudeAiOauth", with: rotatedA.oauth)
        io2.document = try CLIJSON.replacing(nil, key: "oauthAccount", with: rotatedA.metadata)
        var cleaned = false
        do {
            _ = try await CLIBackupRecovery.prepareOutgoing(profiles: profiles, target: profiles[1], io: io2, now: { self.date },
                renew: { _, _ in
                    io2.credentials = Data("{}".utf8)
                    return CLIRecoveredLogin(login: try self.login(self.a, token: "new-a"), finish: { cleaned = true })
                },
                remote: { _ in self.a })
            XCTFail("must fail when live credentials changed mid-renewal")
        } catch {}
        XCTAssertFalse(cleaned)
        XCTAssertNil(io2.backups["A"])

        // Newer overnight-expired trusted backup must NOT be rotated/overwritten using an older expired default.
        let io3 = RecoveryMemoryIO()
        let olderExpiredA = CLIOwnedLogin(
            oauth: try CLIJSON.encode(["accessToken": "older-a", "refreshToken": "fake-refresh-older",
                                       "expiresAt": date.addingTimeInterval(-7200).timeIntervalSince1970 * 1000]),
            metadata: try CLIJSON.encode(["accountUuid": a.accountID!, "organizationUuid": a.organizationID!, "emailAddress": a.email!])
        )
        let newerExpiredA = CLIOwnedLogin(
            oauth: try CLIJSON.encode(["accessToken": "newer-a", "refreshToken": "fake-refresh-newer",
                                       "expiresAt": date.addingTimeInterval(-60).timeIntervalSince1970 * 1000]),
            metadata: try CLIJSON.encode(["accountUuid": a.accountID!, "organizationUuid": a.organizationID!, "emailAddress": a.email!])
        )
        io3.credentials = try CLIJSON.replacing(nil, key: "claudeAiOauth", with: olderExpiredA.oauth)
        io3.document = try CLIJSON.replacing(nil, key: "oauthAccount", with: olderExpiredA.metadata)
        io3.backups["A"] = try CLIBackup.verifiedData(login: newerExpiredA, identity: a, now: date.addingTimeInterval(-3600))
        let keptNewer = try await CLIBackupRecovery.prepareOutgoing(profiles: profiles, target: profiles[1], io: io3, now: { self.date },
            renew: { _, _ in XCTFail("newer trusted backup must be kept without renewing older default"); throw SafetyError("unexpected") },
            remote: { _ in self.a })
        XCTAssertEqual(keptNewer, .notNeeded)
        XCTAssertEqual(try CLIBackup(data: io3.backups["A"]!).login, newerExpiredA)
    }

    func testEmptyForeignStubBackupDoesNotBlockIsolatedRecovery() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("isolated-recovery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let io = RecoveryMemoryIO()
        // Default CLI is signed out (empty oauth) with leftover metadata and mcpOAuth.
        io.credentials = try CLIJSON.encode(["claudeAiOauth": ["accessToken": "", "refreshToken": "", "expiresAt": 0],
                                             "mcpOAuth": ["linear": ["token": "keep-me"]]])
        let expiredIsolatedB = try login(b, token: "isolated-old-b", expired: true)
        io.document = try CLIJSON.replacing(nil, key: "oauthAccount", with: expiredIsolatedB.metadata)
        // Legacy empty stub with foreign account metadata and zero secrets.
        io.backups["B"] = try CLIJSON.encode([
            "claudeAiOauth": ["accessToken": "", "refreshToken": "", "expiresAt": 0],
            "oauthAccount": ["accountUuid": a.accountID!, "organizationUuid": a.organizationID!, "emailAddress": a.email!]
        ])
        var scopedSecret: Data? = try CLIJSON.replacing(nil, key: "claudeAiOauth", with: expiredIsolatedB.oauth)
        var isolatedDoc: Data? = try CLIJSON.replacing(nil, key: "oauthAccount", with: expiredIsolatedB.metadata)
        let source = CLIDefaultMirror.DirectoryStore(directory: root,
            readScoped: { scopedSecret }, writeScoped: { scopedSecret = $0 },
            readDocument: { isolatedDoc }, writeDocument: { isolatedDoc = $0 })
        let renewedB = try login(b, token: "renewed-b", expired: false)
        var finished = false
        let outcome = try await CLIBackupRecovery.prepare(target: .init(name: "B", identity: b), io: io, source: source,
            now: { self.date }, requireUsableLogin: true,
            renew: { seed, identity in
                XCTAssertEqual(seed, expiredIsolatedB)
                XCTAssertEqual(identity, self.b)
                return CLIRecoveredLogin(login: renewedB, finish: { finished = true })
            },
            remote: { token in
                XCTAssertEqual(token, "renewed-b")
                return self.b
            })
        XCTAssertEqual(outcome, .recovered)
        XCTAssertTrue(finished)
        XCTAssertEqual(io.liveWrites, 0)
        XCTAssertEqual(try CLIBackup(data: io.backups["B"]!).trustedIdentity(), b)
        XCTAssertEqual(try CLIBackup(data: io.backups["B"]!).login, renewedB)

        // Contrast: a REAL foreign backup with secrets must still block and never be overwritten.
        let ioForeign = RecoveryMemoryIO()
        ioForeign.credentials = io.credentials
        ioForeign.document = io.document
        let realForeign = try raw(login(a, token: "real-foreign-a"))
        ioForeign.backups["B"] = realForeign
        do {
            _ = try await CLIBackupRecovery.prepare(target: .init(name: "B", identity: b), io: ioForeign, source: source,
                now: { self.date }, requireUsableLogin: true,
                renew: { _, _ in XCTFail("real foreign backup must block renewal"); throw SafetyError("unexpected") },
                remote: { _ in self.b })
            XCTFail("real foreign backup with secrets must fail")
        } catch {
            XCTAssertEqual(ioForeign.backups["B"], realForeign)
        }
    }

    func testPrepareOutgoingOverwritesEmptyForeignStub() async throws {
        let io = RecoveryMemoryIO()
        let expiredA = try login(a, token: "expired-a", expired: true)
        let freshA = try login(a, token: "fresh-a", expired: false)
        io.credentials = try CLIJSON.replacing(nil, key: "claudeAiOauth", with: expiredA.oauth)
        io.document = try CLIJSON.replacing(nil, key: "oauthAccount", with: expiredA.metadata)
        io.backups["A"] = try CLIJSON.encode([
            "claudeAiOauth": ["accessToken": "", "refreshToken": "", "expiresAt": 0],
            "oauthAccount": ["accountUuid": b.accountID!, "organizationUuid": b.organizationID!, "emailAddress": b.email!]
        ])
        let profiles: [CLIProfileIdentity] = [.init(name: "A", identity: a), .init(name: "B", identity: b)]
        let out = try await CLIBackupRecovery.prepareOutgoing(profiles: profiles, target: profiles[1], io: io, now: { self.date },
            renew: { seed, identity in
                XCTAssertEqual(seed, expiredA)
                XCTAssertEqual(identity, self.a)
                return CLIRecoveredLogin(login: freshA)
            },
            remote: { _ in self.a })
        XCTAssertEqual(out, .recovered)
        XCTAssertEqual(try CLIBackup(data: io.backups["A"]!).login, freshA)
    }

    func testCurrentBackupAndCurrentRecoveryOverwriteEmptyForeignStub() async throws {
        let io = RecoveryMemoryIO()
        let freshA = try login(a, token: "fresh-a", expired: false)
        io.credentials = try CLIJSON.replacing(nil, key: "claudeAiOauth", with: freshA.oauth)
        io.document = try CLIJSON.replacing(nil, key: "oauthAccount", with: freshA.metadata)
        let emptyForeignStub = try CLIJSON.encode([
            "claudeAiOauth": ["accessToken": "", "refreshToken": "", "expiresAt": 0],
            "oauthAccount": ["accountUuid": b.accountID!, "organizationUuid": b.organizationID!, "emailAddress": b.email!]
        ])
        io.backups["A"] = emptyForeignStub
        let saved = try await CLICurrentBackup.save(target: .init(name: "A", identity: a), io: io, now: { self.date },
            contextIsCurrent: { true }, gate: { true }, verify: { _ in self.a })
        XCTAssertEqual(saved, .saved)
        XCTAssertEqual(try CLIBackup(data: io.backups["A"]!).login, freshA)

        // CLICurrentRecovery also overwrites an empty stub on renewal.
        let io2 = RecoveryMemoryIO()
        let expiredA = try login(a, token: "expired-a", expired: true)
        io2.credentials = try CLIJSON.replacing(nil, key: "claudeAiOauth", with: expiredA.oauth)
        io2.document = try CLIJSON.replacing(nil, key: "oauthAccount", with: expiredA.metadata)
        io2.backups["A"] = emptyForeignStub
        let outcome = try await CLICurrentRecovery.run(target: .init(name: "A", identity: a), io: io2, now: { self.date },
            contextIsCurrent: { true }, gate: { true }, native: {
                io2.credentials = try CLIJSON.replacing(nil, key: "claudeAiOauth", with: freshA.oauth)
                return .completed
            }, verify: { _ in self.a })
        XCTAssertEqual(outcome, .renewed)
        XCTAssertEqual(try CLIBackup(data: io2.backups["A"]!).login, freshA)
    }
}
