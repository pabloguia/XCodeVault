import XCTest

@testable import XCodeVaultCore

/// Regression tests for the migration-safety review findings (2026-09-06).
final class PathSafetyTests: XCTestCase {
    func testCanonicalizationRejectsRelativeComponentsAndResolvesInteriorSymlinks() throws {
        let t = TempDir()
        t.dir("real/Archives/x"); t.symlink("link", to: t.path + "/real")
        XCTAssertThrowsError(try PathSafety.canonicalize(t.path + "/real/Archives/../../etc"))
        XCTAssertThrowsError(try PathSafety.canonicalize("relative/path"))
        XCTAssertEqual(try PathSafety.canonicalize(t.path + "/link/Archives"), try PathSafety.canonicalize(t.path + "/real") + "/Archives")
        XCTAssertTrue(PathSafety.isContained(t.path + "/real/Archives/x", in: t.path + "/real/Archives"))
        XCTAssertTrue(PathSafety.isContained(t.path + "/real/Archives", in: t.path + "/real/Archives"))
        XCTAssertFalse(PathSafety.isContained(t.path + "/real/ArchivesEvil", in: t.path + "/real/Archives"), "prefix without separator must not match")
        XCTAssertFalse(PathSafety.isContained(t.path + "/real/Archives/../Other", in: t.path + "/real/Archives"))
        // A symlink INSIDE the approved tree pointing OUTSIDE is caught because canonicalization resolves the parent.
        t.dir("outside"); t.symlink("real/Archives/escape", to: t.path + "/outside")
        XCTAssertFalse(PathSafety.isContained(t.path + "/real/Archives/escape/file", in: t.path + "/real/Archives"))
    }
}

/// `canonicalizeAllowingMissingParents`, which `vault init` checks a nested `--directory` with, so one whose folders
/// do not exist yet reaches the step that creates them (migration-safety review of deliverable 4, F9). `canonicalize`
/// itself still refuses a missing parent: its other callers rely on that.
final class PathSafetyMissingParentsTests: XCTestCase {
    func testWithEveryParentPresentItIsCanonicalize() throws {
        let t = TempDir()
        t.dir("real/a")
        t.symlink("link", to: t.path + "/real")
        // A dangling symlink as the last component, kept as written: the last component is never resolved.
        t.symlink("real/a/last", to: t.path + "/nowhere")
        for path in ["/", "/xcv-no-such-folder", t.path + "/real", t.path + "/link/a/b", t.path + "/real/a/last"] {
            XCTAssertEqual(try PathSafety.canonicalizeAllowingMissingParents(path), try PathSafety.canonicalize(path), path)
        }
    }

    func testMissingFoldersAreAppendedToTheDeepestOneThatExists() throws {
        let t = TempDir()
        t.dir("mnt")
        t.symlink("via", to: t.path + "/mnt")
        let mnt = try PathSafety.canonicalize(t.path + "/mnt")
        // Positive control: `canonicalize` refuses this path, the refusal `vault init` used to reach.
        XCTAssertThrowsError(try PathSafety.canonicalize(t.path + "/mnt/a/b/c"))
        XCTAssertEqual(try PathSafety.canonicalizeAllowingMissingParents(t.path + "/mnt/a/b/c"), mnt + "/a/b/c")
        // The folder that exists is resolved, the missing ones are appended as written.
        XCTAssertEqual(try PathSafety.canonicalizeAllowingMissingParents(t.path + "/via/a/b/c"), mnt + "/a/b/c")
        XCTAssertTrue(try PathSafety.isContainedAllowingMissingParents(t.path + "/via/a/b/c", in: t.path + "/mnt"))
        XCTAssertFalse(try PathSafety.isContainedAllowingMissingParents(t.path + "/mntx/a/b", in: t.path + "/mnt"), "a prefix without a separator")
        XCTAssertFalse(FileManager.default.fileExists(atPath: t.path + "/mnt/a"), "nothing was created on the way")
    }

    func testASymlinkOnTheWayIsResolved() throws {
        let t = TempDir()
        t.dir("mnt/inside")
        t.dir("outside")
        t.symlink("mnt/a", to: t.path + "/outside")
        XCTAssertFalse(try PathSafety.isContainedAllowingMissingParents(t.path + "/mnt/a/b/c", in: t.path + "/mnt"))
        // Control: the same link pointing into the root is contained.
        try FileManager.default.removeItem(atPath: t.path + "/mnt/a")
        t.symlink("mnt/a", to: t.path + "/mnt/inside")
        XCTAssertTrue(try PathSafety.isContainedAllowingMissingParents(t.path + "/mnt/a/b/c", in: t.path + "/mnt"))
    }

    /// A path that cannot be resolved is not "outside": where it would be created is unknown, and that refuses.
    func testWhatCannotBeResolvedRefuses() throws {
        let t = TempDir()
        t.dir("mnt")
        t.symlink("mnt/dangling", to: t.path + "/nowhere")
        t.file("mnt/file", bytes: 1)
        XCTAssertThrowsError(try PathSafety.canonicalizeAllowingMissingParents(t.path + "/mnt/dangling/b/c")) {
            XCTAssertTrue("\($0)".contains("/mnt/dangling: No such file"), "\($0)")
        }
        XCTAssertThrowsError(try PathSafety.canonicalizeAllowingMissingParents(t.path + "/mnt/file/b/c")) {
            XCTAssertTrue("\($0)".contains("/mnt/file/b: Not a directory"), "\($0)")
        }
        for path in ["mnt/a", t.path + "/mnt/../mnt/a", t.path + "/mnt/./a"] {
            XCTAssertThrowsError(try PathSafety.canonicalizeAllowingMissingParents(path), path)
        }
        // Positive control: a missing folder that is only missing resolves.
        XCTAssertNoThrow(try PathSafety.canonicalizeAllowingMissingParents(t.path + "/mnt/missing/b/c"))
    }

    func testAFolderThatCannotBeSearchedRefuses() throws {
        let t = TempDir()
        let locked = t.dir("mnt/locked")
        XCTAssertEqual(chmod(locked, 0o000), 0)
        defer { chmod(locked, 0o755) }
        var st = stat()
        guard lstat(locked + "/probe", &st) != 0, errno == EACCES else { throw XCTSkip("this user can search a mode-000 folder") }
        XCTAssertThrowsError(try PathSafety.canonicalizeAllowingMissingParents(locked + "/x/y")) {
            XCTAssertTrue("\($0)".contains("/locked/x: Permission denied"), "\($0)")
        }
        // Positive control: searchable again, the same path resolves with its missing folders appended.
        XCTAssertEqual(chmod(locked, 0o755), 0)
        XCTAssertEqual(try PathSafety.canonicalizeAllowingMissingParents(locked + "/x/y"), try PathSafety.canonicalize(locked) + "/x/y")
    }
}

final class ReviewFixMigrationTests: XCTestCase {
    typealias Fixture = MigrationEngineTests.Fixture

    func testAbortRefusesAfterVerification() throws {
        let f = try Fixture()
        let engine = f.engine()
        let plan = try engine.planExternalize(categoryID: "archives", source: f.archives, vaultRef: "VU")
        let outcome = try engine.copyAndVerify(plan)
        // Simulate a crash during CLEANUP: journal has the CLEANUP phase, source half-deleted.
        try f.journal.record(
            id: plan.operationID, kind: .migration, state: .started, summary: "CLEANUP", paths: [plan.source, plan.destination], detail: ["phase": "CLEANUP"])
        try FileManager.default.removeItem(atPath: f.archives + "/2026-09-02")
        XCTAssertThrowsError(try engine.abort(operationID: plan.operationID)) { XCTAssertTrue("\($0)".contains("only complete copy"), "\($0)") }
        XCTAssertTrue(FileManager.default.fileExists(atPath: outcome.plan.destination + "/2026-09-02/B.xcarchive/Info.plist"), "vault copy must survive")
        // Even the VERIFIED phase alone is enough to refuse.
        let plan2 = MigrationPlan(
            operationID: "op2", direction: .externalize, categoryID: "archives", source: f.archives, destination: f.vaultDir + "/archives/Other",
            vaultUUID: "VU", sourceBytes: 1, sourceFiles: 1, deepVerify: true, warnings: [])
        try f.journal.record(id: "op2", kind: .migration, state: .planned, summary: "p", paths: [plan2.source, plan2.destination], detail: ["phase": "PLAN"])
        try f.journal.record(
            id: "op2", kind: .migration, state: .completed, summary: "v", paths: [plan2.source, plan2.destination], detail: ["phase": "VERIFIED"])
        XCTAssertThrowsError(try engine.abort(operationID: "op2"))
    }

    func testRemoveSourceRefusesWhileXcodeRunsAndRestoresOnPostRenameMutation() throws {
        let f = try Fixture()
        // One engine, a world that changes around it — which is what this stages, and why the seams
        // being `let` (issue #31) does not cost anything here. The closures read a flag when they
        // are called, so the engine is built once and answers differently as the flag moves. That is
        // closer to the real sequence than rebuilding the engine would be: Xcode quits between two
        // attempts at the *same* operation.
        let xcodeHasQuit = Flag()
        let engine = f.engine(
            afterRenameAside: { aside in
                // Only in the second attempt. In the first, `removeSource` refuses before any
                // rename, so this never fires — gating it on the same flag keeps that true rather
                // than resting on the order of two checks.
                guard xcodeHasQuit.isSet else { return }
                FileManager.default.createFile(atPath: aside + "/late.xcarchive", contents: Data([1]))
            },
            isXcodeRunning: { !xcodeHasQuit.isSet })
        let plan = try engine.planExternalize(categoryID: "archives", source: f.archives, vaultRef: "VU")
        let outcome = try engine.copyAndVerify(plan)
        XCTAssertThrowsError(try engine.removeSource(outcome, confirmNonRegenerable: true)) { XCTAssertTrue("\($0)".contains("Xcode.app is running")) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.archives))
        // Mutation after the rename (a write that raced the rename) must fail verification and restore the source.
        xcodeHasQuit.set()
        XCTAssertThrowsError(try engine.removeSource(outcome, confirmNonRegenerable: true)) { XCTAssertTrue("\($0)".contains("restored"), "\($0)") }
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.archives + "/late.xcarchive"), "source restored at its original path with the late write intact")
        XCTAssertTrue(FileManager.default.fileExists(atPath: plan.destination))
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.archives + ".xcodevault-removing-" + String(plan.operationID.prefix(8))))
    }

    func testSourcePathEscapesAreRejected() throws {
        let f = try Fixture()
        let engine = f.engine()
        f.t.dir("home/Documents/Important")
        XCTAssertThrowsError(try engine.planExternalize(categoryID: "archives", source: f.archives + "/../../../../Documents/Important", vaultRef: "VU"))
        f.t.symlink("home/Library/Developer/Xcode/Archives/escape", to: f.home + "/Documents/Important")
        XCTAssertThrowsError(try engine.planExternalize(categoryID: "archives", source: f.archives + "/escape", vaultRef: "VU"))
        // restore --to must stay inside the category path
        let plan = try engine.planExternalize(categoryID: "archives", source: f.archives, vaultRef: "VU")
        _ = try engine.copyAndVerify(plan)
        XCTAssertThrowsError(try engine.planRestore(categoryID: "archives", vaultRef: "VU", name: "Archives", to: f.home + "/Documents/Restored"))
        XCTAssertThrowsError(try engine.planRestore(categoryID: "archives", vaultRef: "VU", name: "../..", to: f.archives + "-restored"))
    }

    func testDestinationClaimIsAtomicAndPreexistingDataIsNeverDeleted() throws {
        let f = try Fixture()
        let engine = f.engine()
        let plan = try engine.planExternalize(categoryID: "archives", source: f.archives, vaultRef: "VU")
        // Something appears at the destination between planning and copying (another process, another Mac).
        f.t.file("vault/" + VaultVolume.directoryName + "/archives/Archives/precious", bytes: 3)
        XCTAssertThrowsError(try engine.copyAndVerify(plan)) { XCTAssertTrue("\($0)".contains("appeared since planning"), "\($0)") }
        XCTAssertTrue(FileManager.default.fileExists(atPath: plan.destination + "/precious"), "pre-existing vault data must not be deleted on failure")
    }
}

final class ReReviewTests: XCTestCase {
    typealias Fixture = MigrationEngineTests.Fixture

    func testQuarantinedFilesSurviveVerificationAfterDitto() throws {
        let f = try Fixture()
        let quarantined = f.archives + "/2026-09-01/App.xcarchive/Info.plist"
        let q = "0083;68bd0000;Safari;ABCDEF"
        XCTAssertEqual(setxattr(quarantined, "com.apple.quarantine", q, q.utf8.count, 0, 0), 0)
        let engine = f.engine()
        let plan = try engine.planExternalize(categoryID: "archives", source: f.archives, vaultRef: "VU")
        let outcome = try engine.copyAndVerify(plan)
        XCTAssertTrue(outcome.verification.isIdentical, "\(outcome.verification.mismatches)")
        // The flag itself must have survived the copy.
        XCTAssertGreaterThan(getxattr(plan.destination + "/2026-09-01/App.xcarchive/Info.plist", "com.apple.quarantine", nil, 0, 0, 0), 0)
        // But a *missing* quarantine flag on the copy is still a mismatch.
        XCTAssertEqual(removexattr(plan.destination + "/2026-09-01/App.xcarchive/Info.plist", "com.apple.quarantine", 0), 0)
        XCTAssertFalse(TreeVerifier(deep: false).verify(source: f.archives, destination: plan.destination).isIdentical)
    }

    /// `resume` used to recover the category by splitting the journal's free-text `summary` on
    /// spaces, falling back to `"archives"`, and to read the `aside` path — the one that reaches
    /// `removeItem` — as "the last entry that happens to carry the key". Both are gone. These tests
    /// are written to FAIL against the implementations they exclude; two earlier versions of them
    /// passed against the old parser as well, which made them decoration.
    private func cleanupInterruptedAfterRename(_ f: MigrationEngineTests.Fixture) throws -> (MigrationPlan, String) {
        let engine = f.engine()
        let plan = try engine.planExternalize(categoryID: "archives", source: f.archives, vaultRef: "VU")
        _ = try engine.copyAndVerify(plan)
        // The name `removeSource` would have produced. `resume` derives it rather than reading it.
        let aside = f.archives + ".xcodevault-removing-" + String(plan.operationID.prefix(8))
        XCTAssertEqual(rename(f.archives, aside), 0)
        // The line `removeSource` writes before renaming. Without it the operation reads as complete
        // rather than interrupted, and `resume` is not the verb under test at all.
        try f.journal.record(
            id: plan.operationID, kind: .migration, state: .started, summary: "CLEANUP rename",
            paths: [plan.source, plan.destination], detail: ["phase": "CLEANUP"])
        return (plan, aside)
    }

    private func rewriteJournal(_ f: MigrationEngineTests.Fixture, _ transform: (String) -> String) throws {
        let url = URL(fileURLWithPath: f.t.path + "/journal.jsonl")
        try transform(try String(contentsOf: url, encoding: .utf8)).write(to: url, atomically: true, encoding: .utf8)
    }

    /// Foundation's `JSONEncoder` escapes forward slashes by default, so the journal holds
    /// `\/var\/folders\/…`. A plain replacement of a path silently matches nothing — which is how a
    /// test like this ends up asserting against an unmodified journal and passing for free.
    private func replacePath(_ text: String, _ from: String, _ to: String) -> String {
        let esc = { (p: String) in p.replacingOccurrences(of: "/", with: "\\/") }
        return text.replacingOccurrences(of: esc(from), with: esc(to)).replacingOccurrences(of: from, with: to)
    }

    /// The distinguishing case: the PLAN line's *summary* names one category and its `category`
    /// field names another. The old parser read the plan line's summary, so this is exactly where
    /// the two implementations disagree.
    func testResumeBelievesTheCategoryFieldAndNotThePlanLinesProse() throws {
        let f = try MigrationEngineTests.Fixture()
        let (plan, aside) = try cleanupInterruptedAfterRename(f)
        try rewriteJournal(f) { $0.replacingOccurrences(of: "externalize archives:", with: "externalize derivedData:") }
        // Without this the test passes against an untouched journal: the field would still say
        // `archives`, the confirmation would still be demanded, and the assertion below would be
        // satisfied for the wrong reason. The string depends on a summary format defined in
        // `copyAndVerify`, three functions away.
        XCTAssertTrue(
            try String(contentsOf: URL(fileURLWithPath: f.t.path + "/journal.jsonl"), encoding: .utf8).contains("externalize derivedData:"),
            "precondition: the summary rewrite did not take effect")
        // derivedData is regenerable: under the old parser the confirmation would have been skipped
        // and the delete would have proceeded. The field still says archives, so it must be demanded.
        XCTAssertThrowsError(try f.engine().resume(operationID: plan.operationID, confirmNonRegenerable: false)) { e in
            XCTAssertTrue("\(e)".contains("non-regenerable"), "the summary was believed over the field: \(e)")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: aside), "a refused resume deleted the aside copy")
    }

    /// And the case that separates `planned.detail` from "the first entry that carries the key":
    /// strip the field from the PLAN line only, and let a later line offer one.
    func testALaterLineCannotSupplyTheCategoryThePlanLineLacks() throws {
        let f = try MigrationEngineTests.Fixture()
        let (plan, aside) = try cleanupInterruptedAfterRename(f)
        try rewriteJournal(f) {
            $0.replacingOccurrences(of: ",\"category\":\"archives\"", with: "").replacingOccurrences(of: "\"category\":\"archives\",", with: "")
        }
        try f.journal.record(
            id: plan.operationID, kind: .migration, state: .started, summary: "CLEANUP rename",
            paths: [plan.source, plan.destination], detail: ["phase": "CLEANUP", "category": "derivedData"])
        XCTAssertThrowsError(try f.engine().resume(operationID: plan.operationID, confirmNonRegenerable: true)) { e in
            XCTAssertTrue("\(e)".contains("without guessing"), "a later line supplied the category: \(e)")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: aside))
    }

    /// **The split-brain refusal inside the one function that deletes a source**, and nothing pinned
    /// it until a reviewer ran issue #31's acceptance criterion properly.
    ///
    /// `removeSource` re-resolves the vault by UUID and requires the destination to still be inside
    /// it. Deleting that guard survived the whole suite as it then stood (432 tests) — while its exact
    /// twin in `resume` was pinned.
    /// `MIGRATION_ENGINE.md` §Split-brain safety is the reason it is there: after a crash and a
    /// reboot the external volume can lose the mount race, and a directory holding an older copy can
    /// sit at the mount point. `lstat` cannot tell those apart, and deleting the original against
    /// the wrong one leaves shadow data on the internal disk as the only survivor.
    ///
    /// Staged as the vault answering from somewhere else between the copy and the removal, which is
    /// a second engine rather than a mutated one — the seams are `let` now.
    func testRemoveSourceRefusesWhenTheVaultNoLongerHoldsTheCopy() throws {
        let f = try MigrationEngineTests.Fixture()
        let engine = f.engine()
        let plan = try engine.planExternalize(categoryID: "archives", source: f.archives, vaultRef: "VU")
        let outcome = try engine.copyAndVerify(plan)
        XCTAssertTrue(FileManager.default.fileExists(atPath: plan.destination), "precondition: the copy landed")

        // A second, fully valid vault at a different mount point — sentinel and all, because
        // `resolveUsable` refuses a directory without one long before the containment check, and a
        // refusal for the wrong reason would pin nothing. The same UUID now answers from there, so
        // the destination recorded in the plan is no longer inside the verified vault directory.
        let elsewhere = f.t.dir("somewhere-else")
        let elsewhereVault = f.t.dir("somewhere-else/" + VaultVolume.directoryName)
        let sentinel = VaultSentinel(volumeUUID: "VU", sentinelID: "tok", createdAt: Date(), createdBy: "t")
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(sentinel).write(to: URL(fileURLWithPath: elsewhereVault + "/" + VaultVolume.sentinelName))
        // The old path is kept a mount point, as when another volume took the name: otherwise the verifier sees the copy
        // left at the old path as shadow data and refuses first, and this guard would be pinned by nothing.
        XCTAssertThrowsError(
            try f.engine(vaultMountPoint: elsewhere, alsoMountPoints: [f.vaultMount]).removeSource(outcome, confirmNonRegenerable: true)
        ) { e in
            XCTAssertTrue("\(e)".contains("not on the verified vault volume"), "\(e)")
        }
        // With nothing mounted at the old path, the files there are shadow data: refused before the guard, the same way.
        XCTAssertThrowsError(try f.engine(vaultMountPoint: elsewhere).removeSource(outcome, confirmNonRegenerable: true)) { e in
            XCTAssertTrue("\(e)".contains("ambiguous"), "\(e)")
        }
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: f.archives),
            "the original must survive — deleting it here is the shadow-data outcome rule 6 forbids")
    }

    /// `resume` refuses when the vault copy is gone, and nothing pinned that either. Same pass, same
    /// reviewer: deleting this guard survived the whole suite as it then stood (432 tests).
    ///
    /// It is the disconnect case stated plainly — the operation crashed after the rename, the volume
    /// went away, and completing the cleanup would delete the only remaining copy.
    func testResumeRefusesWhenTheVaultCopyIsNoLongerPresent() throws {
        let f = try MigrationEngineTests.Fixture()
        let (plan, aside) = try cleanupInterruptedAfterRename(f)
        try FileManager.default.removeItem(atPath: plan.destination)

        XCTAssertThrowsError(try f.engine().resume(operationID: plan.operationID, confirmNonRegenerable: true)) { e in
            // Anchored on the parenthetical, which only this refusal emits. `stateSentence()` also
            // says "is NOT present at ...", and discriminating between the two by the case of one
            // word is a coin-flip away from passing on the wrong message.
            XCTAssertTrue("\(e)".contains("(volume disconnected?)"), "\(e)")
        }
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: aside),
            "with the vault copy gone the aside copy is the only one left; it must not be removed")
    }

    /// `resume` refuses while Xcode runs, and nothing pinned that until issue #31.
    ///
    /// Found by the mutation testing #31's own acceptance criteria asked for: `isXcodeRunning` gates
    /// two refusals, and deleting this one — the one guarding the branch that completes a cleanup
    /// after a crash, which is the branch that **deletes the original** — failed no test.
    ///
    /// Its sibling in `removeSource` fails four *assertions, all inside one test*. An earlier
    /// version of this sentence said "fails four", which reads as four tests and claims a redundancy
    /// that does not exist: that guard has exactly one witness too.
    ///
    /// The guard is not decoration here. `resume` reaches `removeItem` on the aside copy, and Xcode
    /// writing into that tree while it is being deleted is the race the refusal exists for.
    func testResumeRefusesToCompleteACleanupWhileXcodeIsRunning() throws {
        let f = try MigrationEngineTests.Fixture()
        let (plan, aside) = try cleanupInterruptedAfterRename(f)

        XCTAssertThrowsError(
            try f.engine(isXcodeRunning: { true }).resume(operationID: plan.operationID, confirmNonRegenerable: true)
        ) { e in
            XCTAssertTrue("\(e)".contains("Xcode.app is running"), "\(e)")
        }
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: aside),
            "the original must still be at the aside path — a refusal that deleted first would be no refusal")
    }

    /// The `aside` path is the one that reaches `removeItem`. It used to come from the journal, so a
    /// single appended line pointing it at the destination would have deleted the vault copy — a
    /// tree verifies as identical against itself.
    func testAJournalLineCannotAimTheDeletionAtTheVaultCopy() throws {
        let f = try MigrationEngineTests.Fixture()
        let (plan, aside) = try cleanupInterruptedAfterRename(f)
        try f.journal.record(
            id: plan.operationID, kind: .migration, state: .started, summary: "CLEANUP rename",
            paths: [plan.source, plan.destination], detail: ["phase": "CLEANUP", "aside": plan.destination])
        _ = try? f.engine().resume(operationID: plan.operationID, confirmNonRegenerable: true)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: plan.destination + "/2026-09-02/B.xcarchive/Info.plist"),
            "the vault copy was deleted by a path taken from the journal")
        XCTAssertFalse(FileManager.default.fileExists(atPath: aside), "the real aside should still have been processed normally")
    }

    /// A refusal must describe what is on disk, not assert it. The original is at the aside path at
    /// this point, not at `source`; an earlier version of this message sent the user to `source` and
    /// told them to delete "the original" there.
    func testTheRefusalMessageNamesTheCopyThatActuallyHoldsTheData() throws {
        let f = try MigrationEngineTests.Fixture()
        let (plan, aside) = try cleanupInterruptedAfterRename(f)
        try rewriteJournal(f) {
            $0.replacingOccurrences(of: ",\"category\":\"archives\"", with: "").replacingOccurrences(of: "\"category\":\"archives\",", with: "")
        }
        XCTAssertThrowsError(try f.engine().resume(operationID: plan.operationID, confirmNonRegenerable: true)) { e in
            let m = "\(e)"
            XCTAssertTrue(m.contains(aside), "the message does not name where the original actually is: \(m)")
            XCTAssertFalse(m.contains("remove the original yourself"), "still tells the user to delete by hand: \(m)")
            XCTAssertTrue(m.contains("forget"), "a refusal that wedges the tool must name the way out: \(m)")
        }
    }

    /// The destination is re-confirmed to be *on the verified vault volume*, by UUID and sentinel —
    /// not merely to exist. After a crash and a reboot the external volume can lose the mount race
    /// and a directory holding an older copy can sit at the mount point; `lstat` cannot tell those
    /// apart, and deleting against the wrong one leaves shadow data as the only survivor.
    func testResumeRefusesWhenTheVaultVolumeCannotBeReConfirmed() throws {
        let f = try MigrationEngineTests.Fixture()
        let (plan, aside) = try cleanupInterruptedAfterRename(f)
        // The plan recorded vault "VU"; point it at a volume the registry does not know.
        try rewriteJournal(f) { $0.replacingOccurrences(of: "\"vault\":\"VU\"", with: "\"vault\":\"NOT-REGISTERED\"") }
        XCTAssertThrowsError(try f.engine().resume(operationID: plan.operationID, confirmNonRegenerable: true)) { e in
            // Named, not just "some error": this refusal comes out of `resolveUsable` rather than a
            // `MigrationError`, so a bare throws-assertion would keep passing if that function later
            // started throwing for an incidental reason.
            XCTAssertTrue("\(e)".contains("NOT-REGISTERED"), "the refusal does not name the volume it could not confirm: \(e)")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: aside), "the original was deleted against an unconfirmed volume")
    }

    /// ...and the copy must actually be *inside* that volume's vault directory. A byte-identical
    /// shadow at some other path is exactly what this check exists to reject.
    func testResumeRefusesWhenTheCopyIsNotInsideTheVaultDirectory() throws {
        let f = try MigrationEngineTests.Fixture()
        let (plan, aside) = try cleanupInterruptedAfterRename(f)
        // A perfect copy of the vault copy, outside the vault — the shadow-directory shape.
        let shadow = f.t.path + "/shadow"
        // Take the destination as the journal actually spells it. `plan.destination` and the stored
        // string can differ by /private prefixing, and a rewrite keyed on the wrong one silently
        // changes nothing — which would leave this test passing against a missing guard.
        let stored = try XCTUnwrap(
            f.journal.entries().first { $0.id == plan.operationID && $0.state == .planned }?.paths.last)
        try ProcessCommandRunner().check(Tools.ditto, [stored, shadow])
        try rewriteJournal(f) { replacePath($0, stored, shadow) }
        XCTAssertNotEqual(
            try f.journal.entries().first { $0.id == plan.operationID && $0.state == .planned }?.paths.last, stored,
            "precondition: the journal rewrite did not take effect")
        XCTAssertThrowsError(try f.engine().resume(operationID: plan.operationID, confirmNonRegenerable: true)) { e in
            XCTAssertTrue("\(e)".contains("not on the verified vault volume"), "\(e)")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: aside), "the original was deleted against a shadow copy")
    }

    /// `Journal.read` drops undecodable lines silently, so a torn write to the PLAN line would make
    /// the COPY line first — two paths, no category — and an implementation that trusts
    /// `entries.first` would proceed on it. The refusal must name the real problem, not misreport a
    /// corrupt journal as an old one.
    func testACorruptPlanLineIsReportedAsCorruptRatherThanAsAnOldJournal() throws {
        let f = try MigrationEngineTests.Fixture()
        let (plan, aside) = try cleanupInterruptedAfterRename(f)
        try rewriteJournal(f) { text in
            text.split(separator: "\n", omittingEmptySubsequences: true)
                .map { $0.contains("\"planned\"") ? "{ this line is truncated" : String($0) }
                .joined(separator: "\n") + "\n"
        }
        XCTAssertThrowsError(try f.engine().resume(operationID: plan.operationID, confirmNonRegenerable: true)) { e in
            XCTAssertTrue("\(e)".contains("no readable PLAN line"), "a non-plan line was trusted, or the cause was misreported: \(e)")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: aside))
    }

    /// `copyAndVerify` deliberately leaves the source intact and the operation `completed`. That is
    /// not an interrupted cleanup, and `resume` — whose abstract promises only to finish interrupted
    /// work — must not delete the original of a healthy copy.
    func testResumeRefusesAHealthyCompletedCopyRatherThanDeletingItsOriginal() throws {
        let f = try MigrationEngineTests.Fixture()
        let engine = f.engine()
        let plan = try engine.planExternalize(categoryID: "archives", source: f.archives, vaultRef: "VU")
        _ = try engine.copyAndVerify(plan)  // VERIFIED, source intact, nothing interrupted
        XCTAssertThrowsError(try engine.resume(operationID: plan.operationID, confirmNonRegenerable: true)) { e in
            XCTAssertTrue("\(e)".contains("not interrupted"), "\(e)")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.archives + "/2026-09-02/B.xcarchive/Info.plist"), "the original was deleted")
    }

    /// The disconnect case, not an attack: crash during COPY, reboot, the vault loses the mount race
    /// and an ordinary local directory sits where the volume should be. `lstat` succeeds and the
    /// mount-point check does not fire, because the *volume* would be the mount point while the
    /// destination is several levels under it. `abort` is the command the tool tells the user to run.
    func testAbortRefusesToDeleteADestinationThatIsNotInsideTheVaultDirectory() throws {
        let f = try MigrationEngineTests.Fixture()
        let engine = f.engine()
        let plan = try engine.planExternalize(categoryID: "archives", source: f.archives, vaultRef: "VU")
        // A crash during COPY: the partial copy exists, nothing reached verification.
        let stranded = f.t.path + "/not-the-vault/archives/Archives"
        try FileManager.default.createDirectory(atPath: stranded, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: stranded + "/partial", contents: Data([1]))
        try f.journal.record(
            id: plan.operationID, kind: .migration, state: .planned, summary: "x", paths: [plan.source, stranded],
            detail: ["vault": "VU", "phase": "PLAN", "category": "archives", "direction": "externalize"])
        try f.journal.record(
            id: plan.operationID, kind: .migration, state: .started, summary: "COPY", paths: [plan.source, stranded], detail: ["phase": "COPY"])

        XCTAssertThrowsError(try engine.abort(operationID: plan.operationID)) { e in
            XCTAssertTrue("\(e)".contains("not the partial copy this externalization made"), "\(e)")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: stranded + "/partial"), "abort deleted local data that was never a partial copy")
    }

    /// `forget` must not take the operations that belong to `abort`. Recording `.rolledBack` on a
    /// pre-verification failure drops it out of `leftoverPartialCopies`, so `doctor`,
    /// `migration status` and the retry hint all stop being able to name the partial copy it left.
    func testForgetRefusesPreVerificationFailuresSoItCannotOrphanAPartialCopy() throws {
        let f = try MigrationEngineTests.Fixture()
        let engine = f.engine()
        let plan = try engine.planExternalize(categoryID: "archives", source: f.archives, vaultRef: "VU")
        try f.journal.record(
            id: plan.operationID, kind: .migration, state: .planned, summary: "x", paths: [plan.source, plan.destination],
            detail: ["vault": "VU", "phase": "PLAN", "category": "archives"])
        try f.journal.record(
            id: plan.operationID, kind: .migration, state: .started, summary: "COPY", paths: [plan.source, plan.destination], detail: ["phase": "COPY"])
        try FileManager.default.createDirectory(atPath: plan.destination, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: plan.destination + "/partial", contents: Data([1]))
        XCTAssertEqual(try engine.leftoverPartialCopies().map(\.id), [plan.operationID], "precondition: the partial copy is visible")

        XCTAssertThrowsError(try engine.forget(operationID: plan.operationID, confirmComparedBothCopies: true)) { e in
            XCTAssertTrue("\(e)".contains("migration abort"), "the refusal must name the verb that actually cleans this up: \(e)")
        }
        XCTAssertEqual(try engine.leftoverPartialCopies().map(\.id), [plan.operationID], "the partial copy stopped being visible")
    }

    /// The aside branch is the one `removeItem` that does not go through `preflightSource`. Its
    /// target must still belong to the category that is supposed to own it.
    func testTheAsideDeleteRevalidatesTheSourceAgainstItsCategory() throws {
        let f = try MigrationEngineTests.Fixture()
        let (plan, aside) = try cleanupInterruptedAfterRename(f)
        // Move both the recorded source and its aside outside anything `archives` templates cover.
        let outside = f.t.path + "/elsewhere/Archives"
        try FileManager.default.createDirectory(atPath: f.t.path + "/elsewhere", withIntermediateDirectories: true)
        XCTAssertEqual(rename(aside, outside + ".xcodevault-removing-" + String(plan.operationID.prefix(8))), 0)
        let storedSource = try XCTUnwrap(
            f.journal.entries().first { $0.id == plan.operationID && $0.state == .planned }?.paths.first)
        try rewriteJournal(f) { replacePath($0, storedSource, outside) }

        XCTAssertThrowsError(try f.engine().resume(operationID: plan.operationID, confirmNonRegenerable: true)) { e in
            // Pinned by message, not merely "it threw". A later refusal inserted above this guard
            // would otherwise make the test pass while the guard itself stopped being reached — the
            // mutation run that proved control gets here happens once; this assertion runs forever.
            // Two clauses, both from this guard: the category-containment refusal and this site's
            // own tail. Before, this pinned the single word "approved" from the shared
            // `PathSafety.requireContained` text, which every containment site produced — so it
            // discriminated the reason but not the site. This is the stronger version of the same
            // intent.
            XCTAssertTrue("\(e)".contains("is not a path of Archives"), "refused for some other reason than containment: \(e)")
            XCTAssertTrue("\(e)".contains("Nothing is removed"), "not the aside-delete guard: \(e)")
        }
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: outside + ".xcodevault-removing-" + String(plan.operationID.prefix(8))),
            "deleted a path that does not belong to the category")
    }

    /// A restore's partial copy sits at the canonical home path, not on the vault — so checking
    /// every abort against the vault directory refuses every restore, with a message claiming the
    /// copy is not this migration's when it is exactly this migration's. No test aborted a restore,
    /// which is how that shipped unnoticed for a pass.
    func testAbortRemovesTheHalfRestoredCopyAtTheCanonicalPath() throws {
        let f = try MigrationEngineTests.Fixture()
        let engine = f.engine()
        // A restore that failed during COPY: source is the vault copy, destination is the home path.
        let vaultCopy = f.vaultDir + "/archives/Archives"
        try FileManager.default.createDirectory(atPath: vaultCopy, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: vaultCopy + "/A", contents: Data([1]))
        // Inside the category's template, which is what `planRestore` requires of a destination —
        // restoring one archive back beside the others. A sibling with a suffix is not contained and
        // would not have been an acceptable plan in the first place.
        let halfRestored = f.archives + "/2026-09-03"
        try FileManager.default.createDirectory(atPath: halfRestored, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: halfRestored + "/partial", contents: Data([1]))
        let op = UUID().uuidString
        try f.journal.record(
            id: op, kind: .migration, state: .planned, summary: "restore archives", paths: [vaultCopy, halfRestored],
            detail: ["vault": "VU", "phase": "PLAN", "category": "archives", "direction": "restore"])
        try f.journal.record(id: op, kind: .migration, state: .started, summary: "COPY", paths: [vaultCopy, halfRestored], detail: ["phase": "COPY"])

        try engine.abort(operationID: op)
        XCTAssertFalse(FileManager.default.fileExists(atPath: halfRestored), "the half-restored copy was left at a canonical developer path")
        XCTAssertTrue(FileManager.default.fileExists(atPath: vaultCopy + "/A"), "abort touched the vault copy")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: f.archives + "/2026-09-02/B.xcarchive/Info.plist"),
            "abort removed more of the live tree than the copy this migration made")
    }

    /// The `.restore` arm narrows, it does not merely duplicate the legacy one: a restore whose
    /// destination is on the vault is not a restore's partial copy. Without this, deleting the
    /// `.restore` case entirely would leave every other abort test green, because `.none` accepts
    /// `onVault` as well as `atOwnHome`.
    func testARestoreIsJudgedAgainstItsOwnLocationAndNotTheVault() throws {
        let f = try MigrationEngineTests.Fixture()
        let engine = f.engine()
        let onVault = f.vaultDir + "/archives/Archives"
        try FileManager.default.createDirectory(atPath: onVault, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: onVault + "/A", contents: Data([1]))
        let op = UUID().uuidString
        try f.journal.record(
            id: op, kind: .migration, state: .planned, summary: "restore archives", paths: [f.archives, onVault],
            detail: ["vault": "VU", "phase": "PLAN", "category": "archives", "direction": "restore"])
        try f.journal.record(id: op, kind: .migration, state: .started, summary: "COPY", paths: [f.archives, onVault], detail: ["phase": "COPY"])

        XCTAssertThrowsError(try engine.abort(operationID: op)) { e in
            XCTAssertTrue("\(e)".contains("not the partial copy this restore made"), "\(e)")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: onVault + "/A"), "a restore's abort deleted something on the vault")
    }

    /// The ordinary failed restore on an unplugged drive: `abort` cannot act (its `source` is the
    /// vault copy), so `forget` must take it. Before the decision was factored into one function,
    /// both verbs refused this and the residue at a canonical path had no owner.
    func testForgetTakesAFailedRestoreWhoseDriveIsUnplugged() throws {
        let f = try MigrationEngineTests.Fixture()
        let engine = f.engine()
        let halfRestored = f.archives + "/2026-09-03"
        try FileManager.default.createDirectory(atPath: halfRestored, withIntermediateDirectories: true)
        let op = UUID().uuidString
        let goneSource = "/Volumes/GONE/XCodeVault/archives/Archives"
        try f.journal.record(
            id: op, kind: .migration, state: .planned, summary: "restore archives", paths: [goneSource, halfRestored],
            detail: ["vault": "NOT-REGISTERED", "phase": "PLAN", "category": "archives", "direction": "restore"])
        try f.journal.record(id: op, kind: .migration, state: .started, summary: "COPY", paths: [goneSource, halfRestored], detail: ["phase": "COPY"])

        // `abort` CAN act here — the destination is local and inside the category's own location —
        // so `forget` must decline and point at it. That is the invariant, stated once.
        XCTAssertThrowsError(try engine.forget(operationID: op, confirmComparedBothCopies: true)) { e in
            XCTAssertTrue("\(e)".contains("migration abort"), "\(e)")
        }
        try engine.abort(operationID: op)
        XCTAssertFalse(FileManager.default.fileExists(atPath: halfRestored), "the half-restored copy survived an abort that should have removed it")
    }

    /// The two rows where "ask `abort`" and "re-derive the rule" disagree. Without these, factoring
    /// the decision is indistinguishable from leaving it duplicated, and the duplication is what put
    /// a partial copy beyond every verb in the product.
    ///
    /// Row one: a legacy PLAN line (no `direction`) with the vault absent but the destination at the
    /// category's own location. `abort` can clean it. The old derivation read "not a restore, vault
    /// absent" and let `forget` take it — dropping a reachable partial copy out of
    /// `leftoverPartialCopies` permanently.
    func testForgetDeclinesALegacyOperationAbortCanStillClean() throws {
        let f = try MigrationEngineTests.Fixture()
        let engine = f.engine()
        let stray = f.archives + "/2026-09-03"
        try FileManager.default.createDirectory(atPath: stray, withIntermediateDirectories: true)
        let op = UUID().uuidString
        try f.journal.record(
            id: op, kind: .migration, state: .planned, summary: "x", paths: [f.archives, stray],
            detail: ["vault": "NOT-REGISTERED", "phase": "PLAN", "category": "archives"])  // no `direction`
        try f.journal.record(id: op, kind: .migration, state: .started, summary: "COPY", paths: [f.archives, stray], detail: ["phase": "COPY"])

        XCTAssertThrowsError(try engine.forget(operationID: op, confirmComparedBothCopies: true)) { e in
            XCTAssertTrue("\(e)".contains("migration abort"), "forget took an operation abort can clean: \(e)")
        }
        try engine.abort(operationID: op)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stray), "abort could not clean what forget refused to take")
    }

    /// Row two: a restore whose destination `abort` declines. `abort` cannot act, so `forget` must
    /// take it. The old derivation refused every restore, so this one had no owner at all.
    func testForgetTakesARestoreAbortDeclines() throws {
        let f = try MigrationEngineTests.Fixture()
        let engine = f.engine()
        let elsewhere = f.t.path + "/nowhere-a-restore-belongs"
        try FileManager.default.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
        let op = UUID().uuidString
        try f.journal.record(
            id: op, kind: .migration, state: .planned, summary: "restore archives", paths: [f.vaultDir + "/archives/Archives", elsewhere],
            detail: ["vault": "VU", "phase": "PLAN", "category": "archives", "direction": "restore"])
        try f.journal.record(
            id: op, kind: .migration, state: .started, summary: "COPY", paths: [f.vaultDir + "/archives/Archives", elsewhere], detail: ["phase": "COPY"])

        XCTAssertThrowsError(try engine.abort(operationID: op), "precondition: abort declines this one")
        try engine.forget(operationID: op, confirmComparedBothCopies: true)
        XCTAssertEqual(try f.journal.interrupted(), [], "the operation still blocks migrations")
        let record = try XCTUnwrap(f.journal.entries().filter { $0.id == op }.last)
        XCTAssertTrue(record.summary.contains("left untouched"), "the record does not say what happened to the path: \(record.summary)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: elsewhere), "forget touched a file")
    }

    /// Row three: a torn PLAN line on a pre-verification failure. `abort` cannot establish paths,
    /// direction or category, so it refuses — and `forget` must therefore take it. Deciding "is
    /// there a usable PLAN line?" separately in each verb is what left this one owned by neither,
    /// and it was a regression introduced by the very pass that factored the rest of the decision.
    func testForgetTakesAnOperationWhosePlanLineIsUnreadable() throws {
        let f = try MigrationEngineTests.Fixture()
        let engine = f.engine()
        let plan = try engine.planExternalize(categoryID: "archives", source: f.archives, vaultRef: "VU")
        _ = try engine.copyAndVerify(plan)
        // Pre-verification state with the PLAN line destroyed, the shape a torn write leaves.
        try rewriteJournal(f) { text in
            text.split(separator: "\n", omittingEmptySubsequences: true)
                .filter { !$0.contains("\"VERIFIED\"") }
                .map { $0.contains("\"planned\"") ? "{ truncated" : String($0) }
                .joined(separator: "\n") + "\n"
        }
        XCTAssertFalse(try f.journal.interrupted().isEmpty, "precondition: the operation blocks migrations")

        XCTAssertThrowsError(try engine.abort(operationID: plan.operationID)) { e in
            XCTAssertTrue("\(e)".contains("no readable PLAN line"), "\(e)")
        }
        try engine.forget(operationID: plan.operationID, confirmComparedBothCopies: true)
        XCTAssertEqual(try f.journal.interrupted(), [], "both verbs refused and the operation stayed wedged")
        XCTAssertTrue(FileManager.default.fileExists(atPath: plan.destination), "forget touched the copy")
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.archives), "forget touched the source")
    }

    /// With the vault absent, `abort` cannot look at the destination at all. Recording "no partial
    /// copy present" would be a confident terminal claim about a disk that is not here — and would
    /// drop the operation out of `leftoverPartialCopies` forever.
    func testAbortWillNotClaimThereIsNoPartialCopyOnAVolumeItCannotSee() throws {
        let f = try MigrationEngineTests.Fixture()
        let engine = f.engine()
        let op = UUID().uuidString
        let onGoneDrive = "/Volumes/GONE/XCodeVault/archives/Archives"
        try f.journal.record(
            id: op, kind: .migration, state: .planned, summary: "externalize archives", paths: [f.archives, onGoneDrive],
            detail: ["vault": "NOT-REGISTERED", "phase": "PLAN", "category": "archives", "direction": "externalize"])
        try f.journal.record(id: op, kind: .migration, state: .started, summary: "COPY", paths: [f.archives, onGoneDrive], detail: ["phase": "COPY"])

        XCTAssertThrowsError(try engine.abort(operationID: op)) { e in
            XCTAssertTrue("\(e)".contains("cannot be determined"), "\(e)")
        }
        XCTAssertEqual(try f.journal.entries().filter { $0.id == op }.last?.state, .started, "abort recorded a terminal state anyway")
        XCTAssertEqual(try engine.leftoverPartialCopies().map(\.id), [], "nothing is listed while the volume is away, but the entry is still open")
    }

    /// ...and that is the one case `forget` must accept, or the two verbs refuse the same operation
    /// and the user has no way out at all.
    func testForgetAcceptsThePreVerificationCaseAbortCannotReach() throws {
        let f = try MigrationEngineTests.Fixture()
        let engine = f.engine()
        let op = UUID().uuidString
        let onGoneDrive = "/Volumes/GONE/XCodeVault/archives/Archives"
        try f.journal.record(
            id: op, kind: .migration, state: .planned, summary: "externalize archives", paths: [f.archives, onGoneDrive],
            detail: ["vault": "NOT-REGISTERED", "phase": "PLAN", "category": "archives", "direction": "externalize"])
        try f.journal.record(id: op, kind: .migration, state: .started, summary: "COPY", paths: [f.archives, onGoneDrive], detail: ["phase": "COPY"])

        try engine.forget(operationID: op, confirmComparedBothCopies: true)
        XCTAssertEqual(try f.journal.interrupted(), [], "the operation still blocks migrations")
        let record = try XCTUnwrap(f.journal.entries().filter { $0.id == op }.last)
        XCTAssertTrue(record.summary.contains("may remain"), "the record does not say a copy was abandoned: \(record.summary)")
        XCTAssertTrue(record.summary.contains(onGoneDrive), "the record does not name where: \(record.summary)")
    }

    /// Refusing leaves the operation `started` forever, which blocks every future migration. `forget`
    /// is the supported way out, and it must not touch a single file.
    func testForgetClearsTheEntryWithoutTouchingEitherCopy() throws {
        let f = try MigrationEngineTests.Fixture()
        let (plan, aside) = try cleanupInterruptedAfterRename(f)
        let engine = f.engine()
        XCTAssertThrowsError(try engine.forget(operationID: plan.operationID, confirmComparedBothCopies: false), "confirmation required")
        XCTAssertFalse(try f.journal.interrupted().isEmpty, "precondition: the operation is blocking")
        XCTAssertThrowsError(try engine.planExternalize(categoryID: "archives", source: f.archives, vaultRef: "VU"), "precondition: blocked")

        try engine.forget(operationID: plan.operationID, confirmComparedBothCopies: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: aside), "forget deleted the original")
        XCTAssertTrue(FileManager.default.fileExists(atPath: plan.destination + "/2026-09-02/B.xcarchive/Info.plist"), "forget deleted the vault copy")
        XCTAssertEqual(try f.journal.interrupted(), [], "the operation still blocks migrations")
    }

    func testResumeCompletesACleanupInterruptedAfterRename() throws {
        let f = try Fixture()
        let engine = f.engine()
        let plan = try engine.planExternalize(categoryID: "archives", source: f.archives, vaultRef: "VU")
        _ = try engine.copyAndVerify(plan)
        // Crash after the rename-aside, before delete.
        let aside = f.archives + ".xcodevault-removing-" + String(plan.operationID.prefix(8))
        XCTAssertEqual(rename(f.archives, aside), 0)
        try f.journal.record(
            id: plan.operationID, kind: .migration, state: .started, summary: "CLEANUP rename", paths: [plan.source, plan.destination],
            detail: ["phase": "CLEANUP", "aside": aside])
        XCTAssertThrowsError(try engine.planExternalize(categoryID: "archives", source: f.archives, vaultRef: "VU"), "blocked while interrupted")
        XCTAssertThrowsError(try engine.abort(operationID: plan.operationID), "abort must refuse post-verification")
        XCTAssertThrowsError(try engine.resume(operationID: plan.operationID, confirmNonRegenerable: false))
        let msg = try engine.resume(operationID: plan.operationID, confirmNonRegenerable: true)
        XCTAssertTrue(msg.contains("removed"), msg)
        XCTAssertFalse(FileManager.default.fileExists(atPath: aside))
        XCTAssertTrue(FileManager.default.fileExists(atPath: plan.destination + "/2026-09-02/B.xcarchive/Info.plist"))
        XCTAssertEqual(try f.journal.interrupted(), [], "resolved")
        // Resume with a corrupted aside restores it instead of deleting.
        let f2 = try Fixture(); let e2 = f2.engine()
        let p2 = try e2.planExternalize(categoryID: "archives", source: f2.archives, vaultRef: "VU")
        _ = try e2.copyAndVerify(p2)
        // The derived name, not an arbitrary one: `resume` no longer reads the aside path from the
        // journal, because that was the value that reached `removeItem`. A test that keeps naming
        // its own aside stops exercising the branch it claims to.
        let aside2 = f2.archives + ".xcodevault-removing-" + String(p2.operationID.prefix(8))
        XCTAssertEqual(rename(f2.archives, aside2), 0)
        FileManager.default.createFile(atPath: aside2 + "/late", contents: Data([1]))
        try f2.journal.record(
            id: p2.operationID, kind: .migration, state: .started, summary: "CLEANUP rename", paths: [p2.source, p2.destination],
            detail: ["phase": "CLEANUP"])
        XCTAssertThrowsError(try e2.resume(operationID: p2.operationID, confirmNonRegenerable: true))
        XCTAssertTrue(FileManager.default.fileExists(atPath: f2.archives + "/late"), "restored to the original path")
    }
}

final class E6LeftoverTests: XCTestCase {
    typealias Fixture = MigrationEngineTests.Fixture
    func testFailedCopyWithSurvivingDestinationIsReportedAndAbortable() throws {
        let f = try Fixture()
        // The volume "vanishes" mid-copy: the failure path cannot remove the destination (simulate by making
        // the removal fail) — here we emulate the aftermath directly: a failed journal entry + a leftover copy.
        let engine = f.engine(afterCopy: { plan in
            // Recreate the destination after the engine deletes it, as if the volume had been absent at cleanup time
            // and came back later with the partial copy still on it.
            throw MigrationError("volume vanished")
        })
        let plan = try engine.planExternalize(categoryID: "archives", source: f.archives, vaultRef: "VU")
        XCTAssertThrowsError(try engine.copyAndVerify(plan))
        // Emulate the partial copy surviving (the engine removed it here because the fixture "volume" never went away).
        f.t.file("vault/" + VaultVolume.directoryName + "/archives/Archives/partial.bin", bytes: 4096)
        let leftovers = try engine.leftoverPartialCopies()
        XCTAssertEqual(leftovers.map(\.id), [plan.operationID])
        XCTAssertThrowsError(try engine.planExternalize(categoryID: "archives", source: f.archives, vaultRef: "VU")) {
            XCTAssertTrue("\($0)".contains("migration abort \(plan.operationID)"), "\($0)")
        }
        try engine.abort(operationID: plan.operationID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: plan.destination))
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.archives + "/2026-09-02/B.xcarchive/Info.plist"), "source untouched")
        XCTAssertEqual(try engine.leftoverPartialCopies(), [])
        XCTAssertNoThrow(try engine.planExternalize(categoryID: "archives", source: f.archives, vaultRef: "VU"))
        // A verified migration's destination is never reported as a leftover, and never abortable.
        let healthy = f.engine()
        let ok = try healthy.planExternalize(categoryID: "archives", source: f.archives, vaultRef: "VU")
        _ = try healthy.copyAndVerify(ok)
        XCTAssertEqual(try healthy.leftoverPartialCopies(), [])
        XCTAssertThrowsError(try healthy.abort(operationID: ok.operationID))
    }
}

final class ReviewFixCleanTests: XCTestCase {
    func testExecutorRefusesPathEscapesAndNestedMounts() throws {
        let t = TempDir()
        t.dir("Library/Developer/Xcode/DerivedData"); t.dir("Documents/Secret")
        t.symlink("Library/Developer/Xcode/DerivedData/link", to: t.path + "/Documents/Secret")
        let executor = CleanExecutor(journal: Journal(url: URL(fileURLWithPath: t.path + "/j.jsonl")), home: t.path, isXcodeRunning: { false })
        let escape = CleanAction(
            categoryID: "derivedData", categoryName: "DD", path: t.path + "/Library/Developer/Xcode/DerivedData/../../../../Documents/Secret", bytes: 1,
            isExperimental: true, risk: .low, requiresRoot: false, notes: [])
        let viaLink = CleanAction(
            categoryID: "derivedData", categoryName: "DD", path: t.path + "/Library/Developer/Xcode/DerivedData/link/inner", bytes: 1, isExperimental: true,
            risk: .low, requiresRoot: false, notes: [])
        t.dir("Documents/Secret/inner")
        let r = try executor.execute(CleanPlan(actions: [escape, viaLink], skipped: [], warnings: []))
        XCTAssertEqual(r.deleted, []); XCTAssertEqual(r.failedPairs.count, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: t.path + "/Documents/Secret/inner"))
        // Nested mount: attach a tiny disk image inside a DerivedData child and check the planner skips and the executor refuses.
        let img = t.path + "/img.sparseimage"
        let proj = t.dir("Library/Developer/Xcode/DerivedData/Proj-1")
        let mp = t.dir("Library/Developer/Xcode/DerivedData/Proj-1/mount")
        let create = try ProcessCommandRunner().run(
            Tools.hdiutil, ["create", "-quiet", "-size", "16m", "-fs", "APFS", "-type", "SPARSE", "-volname", "XCVT", img, "-ov"])
        guard create.succeeded, (try ProcessCommandRunner().run(Tools.hdiutil, ["attach", "-quiet", "-nobrowse", "-mountpoint", mp, img])).succeeded else {
            throw XCTSkip("hdiutil unavailable")
        }
        defer { _ = try? ProcessCommandRunner().run(Tools.hdiutil, ["detach", "-quiet", mp]) }
        FileManager.default.createFile(atPath: mp + "/on-the-volume", contents: Data([1]))
        let scanner = XCodeVaultCore.Scanner(runner: FakeRunner(responses: [:]), home: t.path, catalog: [StorageCatalog.category("derivedData")!])
        let items = scanner.resolveItems()
        let plan = CleanPlanner(home: t.path).plan(
            report: ScanReport(
                generatedAt: Date(), toolVersion: "t", catalogVersion: "c",
                host: HostEnvironment(
                    macOSVersion: "26", macOSBuild: "x", architecture: "arm64", homeDirectory: t.path, dataVolumeFreeBytes: 1, dataVolumeTotalBytes: 2,
                    userName: "t", isRoot: false), xcodes: [], runtimes: [], devices: [], volumes: [], items: items, summary: ScanSummary(), warnings: []))
        XCTAssertFalse(plan.actions.contains { $0.path == proj }, "child containing a mount must not be planned: \(plan.actions.map(\.path))")
        let forced = CleanAction(
            categoryID: "derivedData", categoryName: "DD", path: proj, bytes: 1, isExperimental: true, risk: .low, requiresRoot: false, notes: [])
        let r2 = try executor.execute(CleanPlan(actions: [forced], skipped: [], warnings: []))
        XCTAssertEqual(r2.deleted, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: mp + "/on-the-volume"), "data on the mounted volume must survive")
    }

    func testDeviceSetsUseSimctl() throws {
        let t = TempDir()
        t.file("Library/Developer/XCTestDevices/UUID/device.plist", bytes: 10)
        let scanner = XCodeVaultCore.Scanner(runner: FakeRunner(responses: [:]), home: t.path, catalog: [StorageCatalog.category("xctestDevices")!])
        let plan = CleanPlanner(home: t.path).plan(
            report: ScanReport(
                generatedAt: Date(), toolVersion: "t", catalogVersion: "c",
                host: HostEnvironment(
                    macOSVersion: "26", macOSBuild: "x", architecture: "arm64", homeDirectory: t.path, dataVolumeFreeBytes: 1, dataVolumeTotalBytes: 2,
                    userName: "t", isRoot: false), xcodes: [], runtimes: [], devices: [], volumes: [], items: scanner.resolveItems(), summary: ScanSummary(),
                warnings: []))
        XCTAssertEqual(plan.actions.map(\.method), [.simctlDeleteAllInDeviceSet])
        let runner = FakeRunner(responses: ["xcrun simctl --set \(t.path)/Library/Developer/XCTestDevices delete all": .init(status: 0, stdout: "", stderr: "")]
        )
        let executor = CleanExecutor(journal: Journal(url: URL(fileURLWithPath: t.path + "/j.jsonl")), home: t.path, isXcodeRunning: { false }, runner: runner)
        let r = try executor.execute(plan)
        XCTAssertEqual(r.deleted.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: t.path + "/Library/Developer/XCTestDevices"))
    }
}

final class ReviewFixLocationsTests: XCTestCase {
    /// The opportunistic version of the rule now covered deterministically by
    /// `testPointingXcodeAtAnUnmountedVolumesDirectoryIsRefusedDeterministically`. Kept because
    /// it exercises the *real* `MountStatus` and the real resolution against whatever this
    /// machine actually has under `/Volumes`, which the seamed test deliberately does not — but
    /// it is no longer the only thing standing behind the guard, so its `XCTSkip` costs nothing.
    func testRefusesPlainDirectoryUnderVolumes() throws {
        if let names = try? FileManager.default.contentsOfDirectory(atPath: "/Volumes"),
            let plain = names.first(where: {
                $0 != "XCodeVault" && $0 != "PABLO" && !MountStatus.isMountPoint("/Volumes/" + $0) && !$0.hasPrefix(".")
            })
        {
            XCTAssertThrowsError(try XcodeLocations.preflightArchives(path: "/Volumes/" + plain, volumes: [], xcodeRunning: false))
        } else {
            throw XCTSkip("no plain directory under /Volumes on this machine")
        }
    }
}

/// Tests for the 2026-09-18 pre-publication review. The migration-safety review of that day
/// observed that none of its eight changes had a single test, which is the same shape as the
/// findings the review itself was fixing — a claim with nothing holding it.
final class PrePublicationReviewTests: XCTestCase {

    // MARK: - TreeVerifier distinguishes "could not read" from "differs", and stays fail-closed

    /// The guard was always fail-closed; only the message was wrong, reporting an EACCES as
    /// "content hash differs" — which tells a user their archive is corrupt when the truth is that
    /// it could not be read. On a multi-hundred-gigabyte non-regenerable migration that is the
    /// difference between "check permissions" and "the drive is failing".
    func testAnUnreadableSourceIsAMismatchAndSaysWhich() throws {
        try XCTSkipIf(getuid() == 0, "root ignores mode 000, so the unreadable case cannot be staged")
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("xcv-tv-\(UUID().uuidString)")
        let src = root.appendingPathComponent("src"), dst = root.appendingPathComponent("dst")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: src.appendingPathComponent("f").path)
            try? FileManager.default.removeItem(at: root)
        }
        try Data("payload".utf8).write(to: src.appendingPathComponent("f"))
        try Data("payload".utf8).write(to: dst.appendingPathComponent("f"))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: src.appendingPathComponent("f").path)

        let report = TreeVerifier(deep: true).verify(source: src.path, destination: dst.path)
        XCTAssertFalse(report.isIdentical, "an unreadable file must never verify as identical — this is the fail-closed property")
        let reasons = report.mismatches.map(\.reason)
        XCTAssertTrue(
            reasons.contains(where: { $0.contains("could not be read") }),
            "an unreadable file must say so, not be reported as a content difference: \(reasons)")
        XCTAssertFalse(
            reasons.contains("content hash differs"),
            "reporting EACCES as a hash difference is the defect this test exists for: \(reasons)")
    }

    // MARK: - xcodeIsRunning identifies by bundle identifier, not by bundle directory name

    /// The first version of the process-table rewrite matched `/Xcode.app/Contents/MacOS/Xcode`,
    /// which looked tighter and was a regression: Xcode betas install as `Xcode-beta.app`, and
    /// anyone keeping several toolchains renames them. The `NSWorkspace` query it replaced caught
    /// all of those. Caught by the migration-safety review before it was committed.
    func testARenamedOrBetaXcodeIsStillRecognised() {
        // The seam takes a path -> bundle-identifier function, so the predicate is testable without
        // launching anything. Any process whose executable sits at .app/Contents/MacOS/Xcode and
        // whose bundle says com.apple.dt.Xcode counts, whatever the bundle is called.
        for bundle in ["Xcode.app", "Xcode-beta.app", "Xcode_16.4.app", "Xcode26.app"] {
            let path = "/Applications/\(bundle)/Contents/MacOS/Xcode"
            XCTAssertTrue(
                CleanExecutor.isXcodeExecutable(path, bundleIdentifierAt: { _ in "com.apple.dt.Xcode" }),
                "\(bundle) must be recognised; matching the bundle directory name misses every renamed install")
        }
    }

    /// The other direction: a folder merely named Xcode.app, or a different app, must not answer
    /// this question — a false positive here blocks a legitimate clean forever.
    func testSomethingThatIsNotXcodeDoesNotCount() {
        let real = "/Applications/Xcode.app/Contents/MacOS/Xcode"
        XCTAssertFalse(
            CleanExecutor.isXcodeExecutable(real, bundleIdentifierAt: { _ in "com.example.NotXcode" }),
            "only com.apple.dt.Xcode counts")
        XCTAssertFalse(CleanExecutor.isXcodeExecutable(real, bundleIdentifierAt: { _ in nil }), "an unreadable Info.plist is not Xcode")
        // A directory merely named Xcode.app, and an executable outside a bundle, must not answer.
        XCTAssertFalse(
            CleanExecutor.isXcodeExecutable("/tmp/Xcode.app", bundleIdentifierAt: { _ in "com.apple.dt.Xcode" }),
            "a bundle directory is not the running executable")
        XCTAssertFalse(
            CleanExecutor.isXcodeExecutable("/usr/bin/Xcode", bundleIdentifierAt: { _ in "com.apple.dt.Xcode" }),
            "an executable outside a .app bundle must not match")
    }

    // MARK: - the process list reaches the whole table

    /// `proc_listallpids` answers a count and takes its buffer size in bytes. Read as bytes both ways, the list
    /// stopped at the first 44 of 699 pids, and launchd was not among them (measured 2026-09-28): `xcodeIsRunning()`
    /// and `simulatorWorkIsRunning()` answered from a sliver of the table. Found by the migration-safety review of
    /// deliverable 4.
    func testTheProcessListReachesLaunchd() throws {
        // Positive control: launchd's path is readable from here, so its absence below would be the listing's
        // fault and not `proc_pidpath`'s.
        var buf = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let len = proc_pidpath(1, &buf, UInt32(buf.count))
        XCTAssertGreaterThan(len, 0, "launchd's path must be readable for this test to mean anything")
        let launchd = String(decoding: buf[0..<Int(max(len, 0))], as: UTF8.self)
        let paths = try XCTUnwrap(CleanExecutor.runningExecutablePaths(), "the process table could not be listed")
        XCTAssertTrue(paths.contains(launchd), "pid 1 (\(launchd)) must be in the list; \(paths.count) paths were read")
    }

    /// Both in-use checks answer "running" when the list could not be read: "I cannot tell" is not "no". Every
    /// caller injects its own check, so until the decision was split out nothing held this branch.
    func testNeitherInUseCheckReadsAnUnreadableListAsNotRunning() {
        XCTAssertTrue(CleanExecutor.xcodeIsRunning(paths: nil))
        XCTAssertTrue(CleanExecutor.simulatorWorkIsRunning(paths: nil))
        // Positive controls: a list that was read, and holds neither, answers "not running".
        XCTAssertFalse(CleanExecutor.xcodeIsRunning(paths: ["/bin/ls", "/sbin/launchd"]))
        XCTAssertFalse(CleanExecutor.simulatorWorkIsRunning(paths: ["/bin/ls", "/sbin/launchd"]))
        XCTAssertTrue(
            CleanExecutor.simulatorWorkIsRunning(
                paths: ["/bin/ls", "/Library/Developer/PrivateFrameworks/CoreSimulator.framework/Versions/A/Resources/bin/launchd_sim"]))
    }

    // MARK: - doctor reports "I could not check" rather than a clean bill of health

    /// `doctor` exits 0 unless an `.error` finding exists, so a registry that could not be read used
    /// to make the command whose whole job is to say what is wrong say nothing at all.
    func testAnUnreadableVaultRegistryIsAnErrorFindingNotSilence() throws {
        try XCTSkipIf(getuid() == 0, "root ignores mode 000")
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("xcv-reg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("volumes.json")
        try Data("[]".utf8).write(to: url)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            try? FileManager.default.removeItem(at: dir)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)

        let findings = Doctor().checkVaultVolumes(registry: VaultRegistry(url: url), volumes: [])
        XCTAssertTrue(
            findings.contains { $0.id == "vault-registry-unreadable" && $0.severity == .error },
            "an unreadable registry must produce an error finding, not an empty result: \(findings.map(\.id))")
    }

    /// A journal that opens but whose lines do not decode is not an empty history — the distinction
    /// `Journal.ReadResult` exists to preserve, and which `entries()` discards.
    func testAJournalOfUndecodableLinesIsReportedRatherThanReadAsEmpty() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("xcv-jrl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("journal.jsonl")
        try Data("{not json\n{also not json\n".utf8).write(to: url)

        let findings = Doctor().checkInterruptedMigrations(journal: Journal(url: url))
        XCTAssertTrue(
            findings.contains { $0.id == "journal-partially-corrupt" },
            "two undecodable lines must be reported, not silently read as 'nothing interrupted': \(findings.map(\.id))")
    }

    // MARK: - A failing lstat is not absence (issues #8, #9, #10)

    /// The truth table for the helper the three sites now share.
    func testPresenceSeparatesNotThereFromCouldNotTell() throws {
        let t = TempDir()
        let dir = t.path + "/box"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dir + "/file", contents: Data([1]))

        XCTAssertEqual(MigrationEngine.presence(of: dir + "/file"), .present)
        XCTAssertEqual(MigrationEngine.presence(of: dir + "/nope"), .absent)
        XCTAssertFalse(MigrationEngine.presence(of: dir + "/nope").mayBePresent, "a definite absence is the one answer that licenses silence")
        // A prefix component that is not a directory: the path cannot exist, so this is absence.
        XCTAssertEqual(MigrationEngine.presence(of: dir + "/file/under-a-file"), .absent)

        // No search permission on the parent: lstat fails with EACCES, and the file is still there.
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o000)], ofItemAtPath: dir)
        defer { try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: dir) }
        guard case .undetermined(let code) = MigrationEngine.presence(of: dir + "/file") else {
            return XCTFail("an unreadable parent must give .undetermined, never .absent")
        }
        XCTAssertEqual(code, EACCES)
        XCTAssertTrue(MigrationEngine.presence(of: dir + "/file").mayBePresent, "undetermined must count as may-be-there")
        // And note what this means: with the parent unreadable, even a name that does not exist
        // now answers `.undetermined`. That is the point — the question is genuinely unanswerable
        // from here, and only `.absent` licenses saying the copy is gone.
        XCTAssertTrue(MigrationEngine.presence(of: dir + "/nope").mayBePresent)
    }

    /// The copy most worth surfacing is the one that could not be checked. Dropping it is how
    /// `doctor` reports a clean machine that is not.
    func testALeftoverThatCannotBeStattedIsStillReported() throws {
        let f = try MigrationEngineTests.Fixture()
        let engine = f.engine()
        let plan = try engine.planExternalize(categoryID: "archives", source: f.archives, vaultRef: "VU")
        try f.journal.record(
            id: plan.operationID, kind: .migration, state: .planned, summary: "x", paths: [plan.source, plan.destination],
            detail: ["vault": "VU", "phase": "PLAN", "category": "archives"])
        try f.journal.record(
            id: plan.operationID, kind: .migration, state: .failed, summary: "COPY", paths: [plan.source, plan.destination], detail: ["phase": "COPY"])
        try FileManager.default.createDirectory(atPath: plan.destination, withIntermediateDirectories: true)
        XCTAssertEqual(try engine.leftoverPartialCopies().map(\.id), [plan.operationID], "precondition")

        let parent = (plan.destination as NSString).deletingLastPathComponent
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o000)], ofItemAtPath: parent)
        defer { try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: parent) }

        XCTAssertEqual(
            try engine.leftoverPartialCopies().map(\.id), [plan.operationID],
            "a partial copy whose presence cannot be determined must stay visible, not be silently dropped")
    }

    /// `abort` must not journal "no partial copy present, source intact" over a path it could
    /// not read — AND must still leave the pair able to close the entry.
    ///
    /// The first version of this fix refused outright on `.undetermined`, which read as the
    /// honest thing to do and was a product wedge: throwing happens before the `ABORT_FAILED`
    /// record, so the count that bounds the abort/forget pair never advanced, `forget`'s
    /// `.cleanable` case has no non-throwing exit, and both verbs refused forever. A review
    /// found it and noted that the earlier version of this very test asserted the throw — it
    /// proved half the deadlock and called it correct. Hence the second half below.
    func testAbortRefusesRatherThanClaimingAbsenceItCouldNotVerify() throws {
        let f = try MigrationEngineTests.Fixture()
        let engine = f.engine()
        let plan = try engine.planExternalize(categoryID: "archives", source: f.archives, vaultRef: "VU")
        try f.journal.record(
            id: plan.operationID, kind: .migration, state: .planned, summary: "x", paths: [plan.source, plan.destination],
            detail: ["vault": "VU", "phase": "PLAN", "category": "archives"])
        try f.journal.record(
            id: plan.operationID, kind: .migration, state: .failed, summary: "COPY", paths: [plan.source, plan.destination], detail: ["phase": "COPY"])
        try FileManager.default.createDirectory(atPath: plan.destination, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: plan.destination + "/partial", contents: Data([9]))

        let parent = (plan.destination as NSString).deletingLastPathComponent
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o000)], ofItemAtPath: parent)
        defer { try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: parent) }

        // It must fail — the copy cannot be removed through an unreadable parent.
        XCTAssertThrowsError(try engine.abort(operationID: plan.operationID))
        // But it must fail *having recorded the attempt*, or nothing can ever close this entry.
        XCTAssertEqual(
            try f.journal.entries().filter { $0.id == plan.operationID && $0.detail["phase"] == "ABORT_FAILED" }.count, 1,
            "abort must journal the failure before rethrowing, or the termination bound never advances")
        XCTAssertFalse(
            try f.journal.entries().contains { $0.id == plan.operationID && $0.summary.contains("no partial copy present") },
            "nothing may record absence that was never established")

        // Second attempt, then `forget` closes it. This is the liveness property the bound exists
        // for, and the first version of this change destroyed it.
        XCTAssertThrowsError(try engine.abort(operationID: plan.operationID))
        try engine.forget(operationID: plan.operationID, confirmComparedBothCopies: true)
        XCTAssertEqual(
            try engine.knownLeftoversAfterForget().map(\.id), [plan.operationID],
            "the entry must close, and the copy it leaves behind must stay named")
        XCTAssertTrue(try engine.leftoverPartialCopies().isEmpty, "and the open-entry surface must be clear")
    }

    /// `.unreachable` — the vault volume is gone — is the commonest way a copy is left behind,
    /// and the first version of this change wrote "a partial copy may remain at …" into the
    /// journal without the marker that makes it findable. Reconnect the drive a week later and
    /// nothing in the product could name the copy sitting on it.
    func testForgettingWithTheVaultUnpluggedStillLeavesTheCopyNamed() throws {
        let f = try MigrationEngineTests.Fixture()
        let engine = f.engine()
        let op = UUID().uuidString
        let onGoneDrive = "/Volumes/GONE/XCodeVault/archives/Archives"
        try f.journal.record(
            id: op, kind: .migration, state: .planned, summary: "externalize archives", paths: [f.archives, onGoneDrive],
            detail: ["vault": "NOT-REGISTERED", "phase": "PLAN", "category": "archives", "direction": "externalize"])
        try f.journal.record(id: op, kind: .migration, state: .started, summary: "COPY", paths: [f.archives, onGoneDrive], detail: ["phase": "COPY"])

        try engine.forget(operationID: op, confirmComparedBothCopies: true)

        let record = try XCTUnwrap(f.journal.entries().filter { $0.id == op }.last)
        XCTAssertTrue(record.summary.contains("may remain"), "precondition: the prose says a copy may remain")
        XCTAssertEqual(
            record.detail["leftover"], "1",
            "the prose said a copy may remain and the record was not marked — so nothing could find it again")
        XCTAssertEqual(record.detail["leftoverPath"], onGoneDrive, "and the marker must name the destination, not the source")
        XCTAssertEqual(try engine.knownLeftoversAfterForget().map(\.id), [op])
    }

    /// The other arm must stay unmarked. `.declined` means the copy is not ours, or the source is
    /// gone and the destination may be the only copy left — nagging there would be wrong, and a
    /// marker applied to both arms would be indistinguishable from not thinking about it.
    func testTheDeclinedArmIsNotMarkedAsALeftover() throws {
        let f = try MigrationEngineTests.Fixture()
        let engine = f.engine()
        let op = UUID().uuidString
        let dest = f.vaultDir + "/archives/Archives"
        try f.journal.record(
            id: op, kind: .migration, state: .planned, summary: "externalize archives", paths: [f.archives, dest],
            detail: ["vault": "VU", "phase": "PLAN", "category": "archives", "direction": "externalize"])
        try f.journal.record(id: op, kind: .migration, state: .started, summary: "COPY", paths: [f.archives, dest], detail: ["phase": "COPY"])
        // Source gone: abort declines because the destination may now be the only copy.
        try FileManager.default.removeItem(atPath: f.archives)

        try engine.forget(operationID: op, confirmComparedBothCopies: true)

        let record = try XCTUnwrap(f.journal.entries().filter { $0.id == op }.last)
        XCTAssertNil(record.detail["leftover"], "declined must not be marked: \(record.summary)")
        XCTAssertTrue(try engine.knownLeftoversAfterForget().isEmpty)
    }

    /// The escape hatch must not also be the place the reminder disappears.
    func testACopyClosedOutByForgetIsStillNamedSomewhereTheUserLooks() throws {
        let f = try MigrationEngineTests.Fixture()
        let engine = f.engine()
        let plan = try engine.planExternalize(categoryID: "archives", source: f.archives, vaultRef: "VU")
        try f.journal.record(
            id: plan.operationID, kind: .migration, state: .planned, summary: "x", paths: [plan.source, plan.destination],
            detail: ["vault": "VU", "phase": "PLAN", "category": "archives"])
        try f.journal.record(
            id: plan.operationID, kind: .migration, state: .failed, summary: "COPY", paths: [plan.source, plan.destination], detail: ["phase": "COPY"])
        // Two prior abort failures are what lets `forget` close it while a copy remains.
        for _ in 0..<2 {
            try f.journal.record(
                id: plan.operationID, kind: .migration, state: .failed, summary: "abort could not remove it",
                paths: [plan.source, plan.destination], detail: ["phase": "ABORT_FAILED", "cleanupFailed": "1"])
        }
        try FileManager.default.createDirectory(atPath: plan.destination, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: plan.destination + "/partial", contents: Data([7]))

        try engine.forget(operationID: plan.operationID, confirmComparedBothCopies: true)

        XCTAssertTrue(
            try engine.leftoverPartialCopies().isEmpty,
            "precondition: closing the entry is the point of forget, so it leaves the open-entry surface")
        XCTAssertEqual(
            try engine.knownLeftoversAfterForget().map(\.id), [plan.operationID],
            "but the copy must still be named somewhere, or the user is the only record of it")
    }

    // MARK: - Three mount-point guards that had no test that could fail (issue #13)

    /// `/` is a real mount point on every Mac, exists, and is not a symlink — so all three rules
    /// below can be reached with the real `MountStatus` and none of them needs an injected
    /// answer. A first version of this change added seams instead. A reviewer showed that only
    /// moved the untested mutation: the guard became covered and the line feeding it did not,
    /// so switching the production call to `{ _ in false }` disabled the refusal on the deletion
    /// path with the whole suite still green. The seams are gone.

    /// The executor must refuse a mount point, and refuse it before deleting anything. This
    /// drives `execute` rather than `preflight`, because an earlier version asserted "deletes
    /// nothing" against a function that contains no deletion code — the assertion could not have
    /// failed, and the name claimed a property the test did not establish.
    func testCleanExecutorRefusesAMountPointAndDeletesNothing() throws {
        let t = TempDir()
        let dd = t.file("Library/Developer/Xcode/DerivedData/ProjA-abc/Build/a.o", bytes: 4096)
        let cleanable = (dd as NSString).deletingLastPathComponent.replacingOccurrences(of: "/Build", with: "")
        let executor = CleanExecutor(
            journal: Journal(url: URL(fileURLWithPath: t.path + "/j.jsonl")), home: t.path, useTrash: false, isXcodeRunning: { false })
        func action(_ path: String) -> CleanAction {
            CleanAction(
                categoryID: "derivedData", categoryName: "DerivedData", path: path, bytes: 4096, isExperimental: true, risk: .low,
                requiresRoot: false, notes: [])
        }

        let result = try executor.execute(CleanPlan(actions: [action(cleanable), action("/")], skipped: [], warnings: []))

        XCTAssertEqual(result.deleted.map(\.path), [cleanable], "the ordinary action must still run, so the refusal is about the mount point")
        let refusal = try XCTUnwrap(result.failedPairs.first { $0.path == "/" })
        XCTAssertTrue(refusal.error.contains("is a mount point"), "unexpected: \(refusal.error)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: "/System"), "sanity: the root filesystem is intact")
    }

    /// The shadow-data trap: pointing Xcode at `/Volumes/<name>` when nothing is mounted there
    /// writes to a directory on the internal disk that looks like the external drive.
    ///
    /// The rule is tested on a literal resolved path. The test that covered it before had to
    /// hunt for a plain directory some unclean eject had left under `/Volumes` and `XCTSkip`
    /// when the machine was clean — a guard whose test skips on most machines has no test on
    /// most machines.
    func testPointingXcodeAtAnUnmountedVolumesDirectoryIsRefusedDeterministically() throws {
        XCTAssertThrowsError(
            try XcodeLocations.shadowDataRefusal(resolved: "/Volumes/VAULT/Archives", isMountPoint: { _ in false })
        ) { e in
            XCTAssertTrue("\(e)".contains("not a mounted volume"), "unexpected: \(e)")
            XCTAssertTrue("\(e)".contains("shadow data"), "the message must say what goes wrong, not just that it refused: \(e)")
            XCTAssertTrue("\(e)".contains("/Volumes/VAULT"), "and name the volume, not the full path: \(e)")
        }
    }

    /// The other side of it, twice over: a genuine mount point must not be refused, and neither
    /// must a path that is not under `/Volumes` at all. Without the first, the guard would block
    /// every external archive location — the product's whole purpose.
    func testTheShadowDataRuleRefusesNothingElse() throws {
        XCTAssertNoThrow(try XcodeLocations.shadowDataRefusal(resolved: "/Volumes/VAULT/Archives", isMountPoint: { _ in true }))
        XCTAssertNoThrow(try XcodeLocations.shadowDataRefusal(resolved: "/Users/someone/Archives", isMountPoint: { _ in false }))
        XCTAssertNoThrow(try XcodeLocations.shadowDataRefusal(resolved: "/Volumes", isMountPoint: { _ in false }), "no volume named at all")
    }

    /// An ordinary directory passes the whole public preflight.
    ///
    /// Named for what it actually asserts. An earlier version of this was called
    /// `testTheRealResolutionIsUsedByTheProductionPath` and asserted `XCTAssertNoThrow`, which
    /// is true whether or not `preflightLocation` calls the shadow-data rule at all — a pin that
    /// pins nothing. Deleting that call still fails no test, and the call site now says so:
    /// reaching the refusal through the production path needs a real directory under a
    /// `/Volumes/<name>` that is not a mount point, which needs root.
    func testAnOrdinaryDirectoryPassesThePublicPreflight() throws {
        let t = TempDir()
        let real = t.path + "/archives"
        try FileManager.default.createDirectory(atPath: real, withIntermediateDirectories: true)
        XCTAssertNoThrow(try XcodeLocations.preflightArchives(path: real, volumes: [], xcodeRunning: false))
    }

    /// `abortDisposition` declines a destination that is a mount point. Its own source comment
    /// said this was "UNPINNED, knowingly" — kept for consistency, with nothing able to fail it.
    /// The project had already watched an unpinned guard be replaced with `true` and pass every
    /// gate, which made that comment a standing invitation rather than a reassurance.
    func testAbortDeclinesAMountPointDestination() throws {
        let f = try MigrationEngineTests.Fixture()
        let engine = f.engine()
        let op = UUID().uuidString
        try f.journal.record(
            id: op, kind: .migration, state: .planned, summary: "x", paths: [f.archives, "/"],
            detail: ["vault": "VU", "phase": "PLAN", "category": "archives", "direction": "externalize"])
        try f.journal.record(id: op, kind: .migration, state: .failed, summary: "COPY", paths: [f.archives, "/"], detail: ["phase": "COPY"])
        let entries = try f.journal.entries().filter { $0.id == op }

        let d = engine.abortDisposition(entries: entries, operationID: op)

        guard case .declined(let reason) = d else { return XCTFail("a mount-point destination must be declined, got \(d)") }
        XCTAssertTrue(reason.contains("mount point"), "and declined for THAT reason, not another: \(reason)")
    }

    /// The source side of the same rule. A review pointed out that pinning the destination guard
    /// and leaving this one is half a job: `preflightSource` is what stands between a migration
    /// and copying *out of* a mounted volume, and `/` reaches it exactly as it reaches the others.
    func testMigrationRefusesAMountPointAsItsSource() throws {
        let f = try MigrationEngineTests.Fixture()
        let engine = f.engine()
        let archives = try XCTUnwrap(StorageCatalog.category("archives"))
        XCTAssertThrowsError(try engine.preflightSource("/", category: archives)) { e in
            XCTAssertTrue("\(e)".contains("is a mount point"), "unexpected: \(e)")
        }
        // Control: an ordinary directory of the right category is accepted, so the refusal above
        // is the mount rule and not the containment check below it.
        XCTAssertNoThrow(try engine.preflightSource(f.archives, category: archives))
    }

    /// The planner skips a scanned item that is a mount point. This one needed no root and no
    /// `/`: `isMountPoint` is a plain `Bool` on `StorageItem`, so the rule was a one-line test
    /// that nobody had written.
    func testThePlannerSkipsAScannedMountPointRatherThanPlanningIt() throws {
        let t = TempDir()
        let dir = t.dir("Library/Developer/Xcode/DerivedData/ProjA-abc")
        func item(_ mounted: Bool) -> StorageItem {
            StorageItem(
                categoryID: "derivedData", path: dir, exists: true, isSymlink: false, isMountPoint: mounted,
                usage: DiskUsage(
                    allocatedBytes: 4096, logicalBytes: 4096, fileCount: 1, directoryCount: 1,
                    symlinkCount: 0, skippedMountPoints: [], unreadable: []),
                volumeMountPoint: "/", onBootVolume: true)
        }
        func report(_ items: [StorageItem]) -> ScanReport {
            ScanReport(
                generatedAt: Date(), toolVersion: "t", catalogVersion: "c",
                host: HostEnvironment(
                    macOSVersion: "26.6", macOSBuild: "x", architecture: "arm64", homeDirectory: t.path,
                    dataVolumeFreeBytes: 1, dataVolumeTotalBytes: 2, userName: "t", isRoot: false),
                xcodes: [], runtimes: [], devices: [], volumes: [], items: items, summary: ScanSummary(), warnings: [])
        }
        let planner = CleanPlanner(home: t.path)

        let planned = planner.plan(report: report([item(false)]))
        XCTAssertEqual(planned.actions.map(\.path), [dir], "precondition: this item is plannable when it is not a mount point")

        let skipped = planner.plan(report: report([item(true)]))
        XCTAssertTrue(skipped.actions.isEmpty, "a mount point must never be planned for deletion")
        XCTAssertTrue(skipped.skipped.contains { $0.contains("is a mount point") }, "and the reason must say so: \\(skipped.skipped)")
    }
}
