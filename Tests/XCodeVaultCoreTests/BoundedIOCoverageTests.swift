import XCTest

@testable import XCodeVaultCore

/// The hang tests pin the timeout side of each bound call. These pin the answering side: a path that
/// takes the bounded branch and still returns. Without that, Sonar scores the `.value` lines as new
/// and uncovered. Scratch directories only; `/Volumes/XCodeVault` and `/Volumes/PABLO` are never probed.
final class BoundedIOCoverageTests: XCTestCase {
    private func bind(_ path: String) {
        BoundedIO.boundPathForTesting = path
        BoundedIO.timeoutOverrideForTesting = 2
    }

    private func unbind() {
        BoundedIO.boundPathForTesting = nil
        BoundedIO.hangPathForTesting = nil
        BoundedIO.timeoutOverrideForTesting = nil
    }

    private func hang(_ path: String) {
        BoundedIO.hangPathForTesting = path
        BoundedIO.timeoutOverrideForTesting = 0.3
    }

    private func volume(_ mount: String, uuid: String = "U-cov", name: String = "VAULT") -> Volume {
        Volume(
            deviceNode: "/dev/disk99s1", volumeName: name, volumeUUID: uuid, mountPoint: mount, filesystemPersonality: "APFS",
            filesystemType: "apfs", isInternal: false, isRemovableMedia: false, isEjectable: true, busProtocol: "USB", isSolidState: true,
            isWritable: true, ownersEnabled: true, totalBytes: 10, freeBytes: 5, isBootVolume: false)
    }

    private func host(_ home: String) -> HostEnvironment {
        HostEnvironment(
            macOSVersion: "26.6", macOSBuild: "25G83", architecture: "arm64", homeDirectory: home,
            dataVolumeFreeBytes: 100_000_000_000, dataVolumeTotalBytes: 500_000_000_000, userName: "tester", isRoot: false)
    }

    func testAVolumesDirectoryThatCannotBeListedIsSilenceRatherThanATimeout() throws {
        let t = TempDir()
        let file = t.file("not-a-dir", bytes: 1)
        let findings = Doctor(home: t.path, volumesDirectory: file).checkShadowVolumesDirectories(volumes: [])
        XCTAssertEqual(findings, [])
    }

    func testAPlainDirectoryUnderTheVolumesRootIsShadowData() throws {
        let t = TempDir()
        let vols = t.dir("vols")
        t.file("vols/SHADOW/leftover.bin", bytes: 32)
        t.file("vols/notes.txt", bytes: 4)
        t.dir("vols/EMPTY")
        let findings = Doctor(home: t.path, volumesDirectory: vols).checkShadowVolumesDirectories(volumes: [])
        XCTAssertTrue(findings.contains { $0.id == "shadow-volumes-dir:SHADOW" }, "\(findings.map(\.id))")
        XCTAssertFalse(findings.contains { $0.id.contains("EMPTY") })
        XCTAssertFalse(findings.contains { $0.id.contains("notes") })
    }

    func testAShadowChildThatDoesNotAnswerStopsTheScan() throws {
        let t = TempDir()
        let vols = t.dir("vols")
        let child = t.dir("vols/WEDGED")
        hang(child)
        defer { unbind() }
        let started = Date()
        let findings = Doctor(home: t.path, volumesDirectory: vols).checkShadowVolumesDirectories(volumes: [])
        XCTAssertLessThan(Date().timeIntervalSince(started), 4)
        XCTAssertEqual(findings.map(\.id), ["shadow-volumes-unscannable"])
        XCTAssertTrue(findings.first?.detail.contains(child) == true, findings.first?.detail ?? "")
    }

    func testAVaultThatDoesNotAnswerIsAnErrorFinding() throws {
        let t = TempDir()
        hang(t.path)
        defer { unbind() }
        let registered = VaultVolume(
            volumeUUID: "U-unread", volumeName: "VAULT", lastMountPoint: t.path, registeredAt: Date(), sentinelID: "tok")
        let registry = VaultRegistry(url: URL(fileURLWithPath: t.path + "/volumes.json"))
        try registry.save([registered])
        let started = Date()
        let findings = Doctor(home: t.path).checkVaultVolumes(registry: registry, volumes: [])
        // Doctor builds VaultVerifier with the production sentinel deadline (8s), not the test override.
        XCTAssertLessThan(Date().timeIntervalSince(started), 12)
        XCTAssertTrue(findings.contains { $0.id == "vault-unreadable:U-unread" && $0.severity == .error }, "\(findings.map(\.id))")
    }

    func testAVaultFolderProbeTimeoutWithholdsTheCreateOffer() throws {
        let t = TempDir()
        let mnt = t.dir("mnt")
        let dir = mnt + "/" + VaultVolume.directoryName
        hang(dir)
        defer { unbind() }
        let journal = Journal(url: URL(fileURLWithPath: t.path + "/j.jsonl"))
        try journal.record(
            kind: .migration, state: .failed, summary: "vault folder could not be created (permission)",
            detail: [VaultDirectoryRefusal.reasonKey: VaultDirectoryRefusal.reason, VaultDirectoryRefusal.volumeUUIDKey: "U-dir"])
        let started = Date()
        let findings = Doctor(home: t.path).checkUncreatableVaultDirectories(
            registry: VaultRegistry(url: URL(fileURLWithPath: t.path + "/volumes.json")), journal: journal,
            volumes: [volume(mnt, uuid: "U-dir")])
        XCTAssertLessThan(Date().timeIntervalSince(started), 4)
        XCTAssertEqual(findings.map(\.id), ["vault-dir-unreadable:U-DIR"])
        XCTAssertNil(findings.first?.action)
    }

    func testALeftoverOnABoundPathReportsAMeasuredSize() throws {
        let t = TempDir()
        let leftover = t.dir("partial")
        t.file("partial/chunk.bin", bytes: 64)
        bind(t.path)
        defer { unbind() }
        let journal = Journal(url: URL(fileURLWithPath: t.path + "/j.jsonl"))
        try journal.record(
            id: "op-left", kind: .migration, state: .planned, summary: "PLAN", paths: [t.path + "/src", leftover],
            detail: ["vault": "VU", "phase": "PLAN", "category": "archives"])
        try journal.record(id: "op-left", kind: .migration, state: .failed, summary: "COPY failed", paths: [t.path + "/src", leftover])
        let findings = Doctor(home: t.path, journal: journal).checkLeftoverPartialCopies(journal: journal)
        XCTAssertTrue(findings.contains { $0.id == "partial-copy:op-left" }, "\(findings.map(\.id))")
        let title = findings.first { $0.id == "partial-copy:op-left" }?.title ?? ""
        XCTAssertFalse(title.contains("size unknown"), title)
        XCTAssertNotNil(title.range(of: #"\([0-9]"#, options: .regularExpression), "a measured leftover names its size: \(title)")
    }

    func testBoundPathMatchingSurvivesPrivateVarCanonicalization() throws {
        let t = TempDir()
        bind(t.path)
        defer { unbind() }
        let resolved = try PathSafety.canonicalize(t.path)
        XCTAssertTrue(BoundedIO.shouldBound(t.path), t.path)
        XCTAssertTrue(BoundedIO.shouldBound(resolved), "canonicalize rewrote \(t.path) to \(resolved)")
        XCTAssertTrue(Scanner.ioNeedsBound(resolved), resolved)
    }

    func testABoundLocationThatAnswersIsCheckedForShadowData() {
        let t = TempDir()
        t.dir("Library/Developer")
        let derived = t.dir("DerivedData")
        bind(t.path)
        defer { unbind() }
        let runner = FakeRunner(responses: [
            "defaults read com.apple.dt.Xcode IDECustomDerivedDataLocation": CommandResult(status: 0, stdout: derived + "\n", stderr: ""),
            "defaults read com.apple.dt.Xcode IDECustomDistributionArchivesLocation": CommandResult(status: 1, stdout: "", stderr: ""),
            "defaults read com.apple.dt.Xcode IDECustomCompilationCacheLocation": CommandResult(status: 1, stdout: "", stderr: ""),
        ])
        let findings = Doctor(home: t.path, runner: runner).checkLocationsPointAtPresentVolumes(volumes: [])
        XCTAssertFalse(findings.contains { $0.id.hasPrefix("location-unreadable:") }, "\(findings.map(\.id))")
        XCTAssertFalse(findings.contains { $0.id == "location-missing:DerivedData" }, "\(findings.map(\.id))")
    }

    func testABoundLocationThatIsMissingIsReportedMissing() {
        let t = TempDir()
        t.dir("Library/Developer")
        let missing = t.path + "/gone-DerivedData"
        bind(t.path)
        defer { unbind() }
        let runner = FakeRunner(responses: [
            "defaults read com.apple.dt.Xcode IDECustomDerivedDataLocation": CommandResult(status: 0, stdout: missing + "\n", stderr: ""),
            "defaults read com.apple.dt.Xcode IDECustomDistributionArchivesLocation": CommandResult(status: 1, stdout: "", stderr: ""),
            "defaults read com.apple.dt.Xcode IDECustomCompilationCacheLocation": CommandResult(status: 1, stdout: "", stderr: ""),
        ])
        let findings = Doctor(home: t.path, runner: runner).checkLocationsPointAtPresentVolumes(volumes: [])
        XCTAssertTrue(findings.contains { $0.id == "location-missing:DerivedData" }, "\(findings.map(\.id))")
    }

    func testABoundForbiddenSymlinkThatAnswersIsStillDetected() {
        let t = TempDir()
        t.dir("Library/Developer")
        t.dir("elsewhere/CoreSimulator")
        t.symlink("Library/Developer/CoreSimulator", to: t.path + "/elsewhere/CoreSimulator")
        bind(t.path)
        defer { unbind() }
        let findings = Doctor(home: t.path, runner: FakeRunner(responses: [:])).checkForbiddenSymlinks()
        XCTAssertTrue(findings.contains { $0.id == "forbidden-symlink:~/Library/Developer/CoreSimulator" }, "\(findings.map(\.id))")
    }

    func testABoundBrokenSymlinkWalkThatAnswersStillReportsTheBreak() {
        let t = TempDir()
        t.dir("Library/Developer")
        t.symlink("Library/Developer/gone", to: t.path + "/missing-target")
        bind(t.path)
        defer { unbind() }
        let findings = Doctor(home: t.path, runner: FakeRunner(responses: [:])).checkBrokenSymlinks()
        XCTAssertTrue(findings.contains { $0.id.hasPrefix("broken-symlink:") }, "\(findings.map(\.id))")
    }

    func testABoundBrokenSymlinkTargetOnVolumesThatIsMissingIsStillABreak() {
        let t = TempDir()
        t.dir("Library/Developer")
        let target = "/Volumes/xcv-cov-missing-\(UUID().uuidString)/DerivedData"
        t.symlink("Library/Developer/ext", to: target)
        bind(t.path)
        defer { unbind() }
        let findings = Doctor(home: t.path, runner: FakeRunner(responses: [:])).checkBrokenSymlinks()
        XCTAssertTrue(findings.contains { $0.id.hasPrefix("broken-symlink:") }, "\(findings.map(\.id))")
    }

    func testPriorToolLeftoversOnABoundVolumeAreStillNamed() {
        let t = TempDir()
        t.dir("Library/Developer")
        t.dir("ext/mac-ssd-rescue/DerivedData")
        bind(t.path)
        defer { unbind() }
        let findings = Doctor(home: t.path, runner: FakeRunner(responses: [:])).checkPriorToolLeftovers(volumes: [volume(t.path + "/ext", uuid: "ext")])
        XCTAssertTrue(findings.contains { $0.id.hasPrefix("prior-tool:mac-ssd-rescue") }, "\(findings.map(\.id))")
    }

    func testAPriorToolSymlinkOnABoundVolumeIsNotFollowed() throws {
        let t = TempDir()
        t.dir("Library/Developer")
        t.dir("elsewhere")
        let ext = t.dir("ext")
        try FileManager.default.createSymbolicLink(atPath: ext + "/mac-ssd-rescue", withDestinationPath: t.path + "/elsewhere")
        bind(t.path)
        defer { unbind() }
        let findings = Doctor(home: t.path, runner: FakeRunner(responses: [:])).checkPriorToolLeftovers(volumes: [volume(ext, uuid: "ext")])
        XCTAssertTrue(findings.contains { $0.title.contains("symlink") }, "\(findings.map(\.title))")
    }

    func testAnEmptyPriorToolDirectoryOnABoundVolumeIsNamedEmpty() {
        let t = TempDir()
        t.dir("Library/Developer")
        t.dir("ext/mac-ssd-rescue")
        bind(t.path)
        defer { unbind() }
        let findings = Doctor(home: t.path, runner: FakeRunner(responses: [:])).checkPriorToolLeftovers(volumes: [volume(t.path + "/ext", uuid: "ext")])
        XCTAssertTrue(findings.contains { $0.detail.contains("empty") }, "\(findings.map(\.detail))")
    }

    func testAPriorToolTimeoutIsUnknownRatherThanAbsent() {
        let t = TempDir()
        let candidate = t.dir("ext") + "/mac-ssd-rescue"
        hang(candidate)
        defer { unbind() }
        let started = Date()
        let findings = Doctor(home: t.path, runner: FakeRunner(responses: [:])).checkPriorToolLeftovers(volumes: [volume(t.path + "/ext", uuid: "ext")])
        XCTAssertLessThan(Date().timeIntervalSince(started), 4)
        XCTAssertTrue(findings.contains { $0.detail.contains("did not answer") }, "\(findings.map(\.detail))")
    }

    func testABoundScanResolveThatAnswersIsNotUndetermined() {
        let t = TempDir()
        let path = t.dir("DerivedData")
        bind(path)
        defer { unbind() }
        let item = Scanner(measureSizes: false).resolve(categoryID: "derivedData", path: path, bootMountPoint: "/")
        XCTAssertTrue(item.exists)
        XCTAssertFalse(item.mountStateUndetermined)
    }

    func testBoundDeviceRootsThatAnswerAreListed() {
        let t = TempDir()
        let set = t.dir("Devices")
        t.dir("Devices/0F29E552-3BA3-413D-96ED-B810CD690DC4")
        bind(set)
        defer { unbind() }
        let (roots, error) = Scanner.deviceRoots(in: set)
        XCTAssertNil(error)
        XCTAssertEqual(roots.count, 1)
    }

    func testABoundDeviceSetThatCannotBeListedIsAnError() throws {
        let t = TempDir()
        let file = t.file("Devices", bytes: 1)
        bind(file)
        defer { unbind() }
        let (roots, error) = Scanner.deviceRoots(in: file)
        XCTAssertEqual(roots, [])
        XCTAssertNotNil(error)
    }

    func testAMissingBoundDeviceSetIsNotAnError() {
        let t = TempDir()
        let missing = t.path + "/no-Devices"
        bind(missing)
        defer { unbind() }
        let (roots, error) = Scanner.deviceRoots(in: missing)
        XCTAssertEqual(roots, [])
        XCTAssertNil(error)
    }

    func testGranularCleanOnABoundPathListsChildren() {
        let t = TempDir()
        let path = t.dir("DerivedData")
        t.file("DerivedData/App-abc/Build/a.o", bytes: 4096)
        bind(path)
        defer { unbind() }
        var usage = DiskUsage.zero
        usage.allocatedBytes = 4096
        let item = StorageItem(
            categoryID: "derivedData", path: path, exists: true, isSymlink: false, symlinkTarget: nil,
            isMountPoint: false, usage: usage, volumeMountPoint: nil, onBootVolume: true)
        let plan = CleanPlanner(home: t.path).plan(
            report: ScanReport(
                generatedAt: Date(), toolVersion: "t", catalogVersion: "c", host: host(t.path),
                xcodes: [], runtimes: [], devices: [], volumes: [], items: [item], summary: ScanSummary(), warnings: []),
            granular: true)
        XCTAssertTrue(plan.actions.contains { $0.path.hasSuffix("App-abc") }, "\(plan.actions.map(\.path)) \(plan.skipped)")
    }

    func testCleanPreflightOnABoundPathThatAnswersDeletesIt() throws {
        let t = TempDir()
        let dd = t.file("Library/Developer/Xcode/DerivedData/ProjA-abc/Build/a.o", bytes: 4096)
        let ddDir = (dd as NSString).deletingLastPathComponent.replacingOccurrences(of: "/Build", with: "")
        bind(t.path)
        defer { unbind() }
        let executor = CleanExecutor(
            journal: Journal(url: URL(fileURLWithPath: t.path + "/j.jsonl")), home: t.path, useTrash: false, isXcodeRunning: { false })
        let action = CleanAction(
            categoryID: "derivedData", categoryName: "DerivedData", path: ddDir, bytes: 4096, isExperimental: true, risk: .low, requiresRoot: false,
            notes: [])
        let result = try executor.execute(CleanPlan(actions: [action], skipped: [], warnings: []), force: true)
        XCTAssertEqual(result.deleted.map(\.path), [ddDir])
        XCTAssertFalse(FileManager.default.fileExists(atPath: ddDir))
    }

    func testABoundLibraryListingThatAnswersReturnsInstallers() throws {
        let t = TempDir()
        t.file("iOS 26.5 Simulator Runtime.dmg", bytes: 600_000_000)
        bind(t.path)
        defer { unbind() }
        let lib = try RuntimeOperations.library(at: t.path)
        XCTAssertEqual(lib.map(\.fileName), ["iOS 26.5 Simulator Runtime.dmg"])
    }

    func testABoundLibraryThatCannotBeListedIsAnError() throws {
        let t = TempDir()
        let file = t.file("lib", bytes: 1)
        bind(file)
        defer { unbind() }
        XCTAssertThrowsError(try RuntimeOperations.library(at: file)) {
            XCTAssertTrue("\($0)".contains("could not be listed"), "\($0)")
        }
    }

    func testBoundExportPreflightThatAnswersAcceptsTheDestination() throws {
        let t = TempDir()
        bind(t.path)
        defer { unbind() }
        var capabilities = XcodeCapabilities()
        capabilities.downloadPlatform = true
        capabilities.exportPath = true
        let ops = RuntimeOperations(
            runner: FakeRunner(responses: [:]), journal: Journal(url: URL(fileURLWithPath: t.path + "/j.jsonl")),
            xcode: XcodeInstallation(
                path: "/Applications/Xcode.app", developerDirectory: "/Applications/Xcode.app/Contents/Developer",
                version: "26.5", build: "17F42", isSelected: true, capabilities: capabilities),
            host: host(t.path))
        XCTAssertNoThrow(
            try ops.preflightExport(.init(platform: "iOS", destination: t.path), freeBytesAtDestination: nil, isMountPoint: { _ in true }))
    }

    func testBoundImportPreflightThatAnswersReadsTheImageSize() throws {
        let t = TempDir()
        let dmg = t.path + "/iphonesimulator_26.5_23F77.dmg"
        FileManager.default.createFile(atPath: dmg, contents: Data(count: 16))
        bind(dmg)
        defer { unbind() }
        var capabilities = XcodeCapabilities()
        capabilities.importPlatform = true
        let ops = RuntimeOperations(
            runner: FakeRunner(responses: [:]), journal: Journal(url: URL(fileURLWithPath: t.path + "/j.jsonl")),
            xcode: XcodeInstallation(
                path: "/Applications/Xcode.app", developerDirectory: "/Applications/Xcode.app/Contents/Developer",
                version: "26.5", build: "17F42", isSelected: true, capabilities: capabilities),
            host: host(t.path))
        XCTAssertNoThrow(try ops.preflightImport(dmg: dmg))
    }

    func testBoundSplitPreflightThatAnswersAcceptsExistingFolders() throws {
        let t = TempDir()
        let bulk = t.dir("DerivedData")
        let products = t.dir("Products")
        bind(t.path)
        defer { unbind() }
        XCTAssertNoThrow(
            try XcodeLocations.preflightDerivedDataSplit(
                bulk: bulk, products: products, volumes: [], xcodeRunning: false, acknowledgeExperimental: true,
                pathIsExternal: { $0.contains("/DerivedData") }, home: t.path))
    }

    func testBoundLocationPreflightThatAnswersAcceptsAWritableFolder() throws {
        let t = TempDir()
        let folder = t.dir("DerivedData")
        bind(folder)
        defer { unbind() }
        XCTAssertNoThrow(
            try XcodeLocations.preflightLocation(
                path: folder, volumes: [], xcodeRunning: false, acknowledgeExternalTests: true, warnsAboutTests: false))
    }

    func testCreateFoldersOnABoundMountThatAnswersWritesTheLayout() throws {
        let t = TempDir()
        let vault = t.dir("XCodeVault")
        bind(t.path)
        defer { unbind() }
        let created = try VaultLayout.createFolders(
            vaultDirectory: vault, mountPoint: t.path, expectedVolumeUUID: "U-cov",
            isMountPoint: { _ in true }, volumeUUID: { _ in "U-cov" })
        XCTAssertEqual(created.count, 3)
        XCTAssertTrue(FileManager.default.fileExists(atPath: vault + "/DerivedData"))
    }

    func testCreateStandardFolderOnABoundVaultThatAnswersCreatesIt() throws {
        let t = TempDir()
        let vaultDir = t.dir("XCodeVault")
        bind(t.path)
        defer { unbind() }
        let vault = VaultVolume(
            volumeUUID: "U-cov", volumeName: "VAULT", lastMountPoint: t.path, registeredAt: Date(), sentinelID: "tok")
        let check = VaultVolumeCheck(volume: vault, state: .verified, currentMountPoint: t.path, shadowBytes: nil, detail: "ok")
        try VaultLayout.createStandardFolder(
            vaultDir + "/DerivedData", vaultDirectory: vaultDir, vault: vault, check: { _ in check },
            volumeUUID: { _ in "U-cov" }, isMountPoint: { _ in true })
        XCTAssertTrue(FileManager.default.fileExists(atPath: vaultDir + "/DerivedData"))
    }

    func testRegisterOnABoundMountThatAnswersWritesTheSentinel() throws {
        let t = TempDir()
        bind(t.path)
        defer { unbind() }
        let registry = VaultRegistry(url: URL(fileURLWithPath: t.path + "/volumes.json"))
        let registered = try registry.register(
            volume(t.path), journal: Journal(url: URL(fileURLWithPath: t.path + "/j.jsonl")),
            isMountPoint: { _ in true }, volumeUUID: { _ in "U-cov" }, host: { "mac1" })
        XCTAssertEqual(registered.volumeUUID, "U-cov")
        XCTAssertTrue(FileManager.default.fileExists(atPath: t.path + "/XCodeVault/" + VaultVolume.sentinelName))
    }

    func testCreateBeforeOwnershipOnABoundMountThatAnswersCreatesTheFolder() {
        let t = TempDir()
        let root = t.dir("vols")
        let mp = t.dir("vols/DRIVE")
        bind(mp)
        defer { unbind() }
        let outcome = VaultFolderPrecreate.createBeforeOwnership(
            mountPoint: mp, volumeUUID: "A1B2C3D4-E5F6-4A7B-8C9D-0E1F2A3B4C5D",
            journal: Journal(url: URL(fileURLWithPath: t.path + "/j.jsonl")),
            isMountPoint: { _ in true }, volumeUUIDAt: { _ in "A1B2C3D4-E5F6-4A7B-8C9D-0E1F2A3B4C5D" },
            volumesRoot: root)
        XCTAssertEqual(outcome, .created(mp + "/Vault"))
    }

    func testABoundMigrationPlanThatAnswersSeesAFreeDestination() throws {
        let f = try MigrationEngineTests.Fixture()
        bind(f.t.path)
        defer { unbind() }
        let plan = try f.engine().planExternalize(categoryID: "archives", source: f.archives, vaultRef: "VU")
        XCTAssertEqual(plan.destination, f.vaultDir + "/archives/Archives")
        let outcome = try f.engine().copyAndVerify(plan)
        XCTAssertTrue(outcome.verification.isIdentical)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.archives), "source stays until explicit removal")
    }

    func testBoundPresenceThatAnswersReportsPresent() {
        let t = TempDir()
        let leftover = t.dir("partial")
        bind(leftover)
        defer { unbind() }
        XCTAssertEqual(MigrationEngine.presence(of: leftover), .present)
        XCTAssertEqual(MigrationEngine.presence(of: leftover + "-missing"), .absent)
    }

    func testWritableAndExistenceHelpersAnswerOnABoundPath() {
        let t = TempDir()
        bind(t.path)
        defer { unbind() }
        XCTAssertEqual(Scanner.existenceIfAnswered(t.path)?.exists, true)
        XCTAssertEqual(Scanner.writableIfAnswered(t.path), true)
        XCTAssertEqual(Scanner.mountAnswerIfAnswered(t.path), MountStatus.mountAnswer(t.path))
    }

    func testAVolumesLocationOnAMissingMountIsStillBounded() {
        let loc = "/Volumes/xcv-cov-missing-\(UUID().uuidString)/DerivedData"
        let runner = FakeRunner(responses: [
            "defaults read com.apple.dt.Xcode IDECustomDerivedDataLocation": CommandResult(status: 0, stdout: loc + "\n", stderr: ""),
            "defaults read com.apple.dt.Xcode IDECustomDistributionArchivesLocation": CommandResult(status: 1, stdout: "", stderr: ""),
            "defaults read com.apple.dt.Xcode IDECustomCompilationCacheLocation": CommandResult(status: 1, stdout: "", stderr: ""),
        ])
        let findings = Doctor(home: "/tmp", runner: runner).checkLocationsPointAtPresentVolumes(volumes: [])
        XCTAssertTrue(findings.contains { $0.id == "location-missing:DerivedData" }, "\(findings.map(\.id))")
    }

    func testALeftoverUnderAMissingVolumesPathReportsUnknownSize() throws {
        let t = TempDir()
        let leftover = "/Volumes/xcv-cov-missing-\(UUID().uuidString)/partial"
        let journal = Journal(url: URL(fileURLWithPath: t.path + "/j.jsonl"))
        try journal.record(
            id: "op-vol", kind: .migration, state: .planned, summary: "PLAN", paths: [t.path + "/src", leftover],
            detail: ["vault": "VU", "phase": "PLAN", "category": "archives"])
        try journal.record(id: "op-vol", kind: .migration, state: .failed, summary: "COPY failed", paths: [t.path + "/src", leftover])
        // presence of a missing /Volumes path is absent, so leftoverPartialCopies drops it. The size helper
        // is reached only while the copy may still be present; hang that probe instead.
        hang(leftover)
        defer { unbind() }
        let started = Date()
        let findings = Doctor(home: t.path, journal: journal).checkLeftoverPartialCopies(journal: journal)
        XCTAssertLessThan(Date().timeIntervalSince(started), 4)
        XCTAssertTrue(findings.contains { $0.id == "partial-copy:op-vol" }, "\(findings.map(\.id))")
        XCTAssertTrue(findings.contains { $0.title.contains("size unknown") }, findings.map(\.title).joined(separator: "; "))
    }

    func testPerDeviceMeasureOnABoundPathThatAnswersReportsBytes() {
        let t = TempDir()
        let udid = "0F29E552-3BA3-413D-96ED-B810CD690DC4"
        let path = t.dir("Devices/\(udid)/data")
        t.file("Devices/\(udid)/data/blob.bin", bytes: 2048)
        bind(path)
        defer { unbind() }
        let item = StorageItem(
            categoryID: "simulatorDeadContainers", path: path, exists: true, isSymlink: false, symlinkTarget: nil,
            isMountPoint: false, usage: nil, volumeMountPoint: nil, onBootVolume: false)
        let findings = Doctor(home: t.path).checkPerDeviceRegenerables(items: [item])
        XCTAssertFalse(findings.contains { $0.id.contains("unreadable") }, "\(findings.map(\.id))")
        let measured = findings.first { $0.id == "perDeviceRegenerable.simulatorDeadContainers" }
        XCTAssertNotNil(measured, "\(findings.map(\.id))")
        XCTAssertGreaterThan(measured?.bytes ?? 0, 0, measured?.title ?? "")
        XCTAssertTrue(measured?.detail.contains(udid) == true, measured?.detail ?? "")
    }

    func testPerDeviceMeasureTimeoutIsUnknownRatherThanZero() {
        let t = TempDir()
        let path = t.dir("Devices/0F29E552-3BA3-413D-96ED-B810CD690DC4/data")
        hang(path)
        defer { unbind() }
        let item = StorageItem(
            categoryID: "simulatorDeadContainers", path: path, exists: true, isSymlink: false, symlinkTarget: nil,
            isMountPoint: false, usage: nil, volumeMountPoint: nil, onBootVolume: false)
        let started = Date()
        let findings = Doctor(home: t.path).checkPerDeviceRegenerables(items: [item])
        XCTAssertLessThan(Date().timeIntervalSince(started), 4)
        XCTAssertTrue(findings.contains { $0.id.contains("unreadable") }, "\(findings.map(\.id))")
    }

    func testDerivedDataLocationOnABoundPathThatAnswersIsClassified() throws {
        let t = TempDir()
        let loc = t.dir("DerivedData")
        bind(loc)
        defer { unbind() }
        let runner = FakeRunner(responses: [
            "defaults read com.apple.dt.Xcode IDECustomDerivedDataLocation": CommandResult(status: 0, stdout: loc + "\n", stderr: "")
        ])
        let mount = try XCTUnwrap(MountStatus.filesystem(containing: loc)?.mountPoint)
        let findings = Doctor(home: t.path, runner: runner).checkDerivedDataLocation(volumes: [volume(mount, uuid: "U-dd")])
        XCTAssertEqual(findings.map(\.id), ["deriveddata-external"], "\(findings.map(\.id))")
    }

    func testAnInstallerProbeOnABoundPathThatAnswersIsClassified() throws {
        let t = TempDir()
        let installer = t.path + "/iphonesimulator_26.5_23F77.dmg"
        FileManager.default.createFile(atPath: installer, contents: Data(count: 600_000_000))
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: t.path + "/Library/Application Support/XCodeVault"), withIntermediateDirectories: true)
        let journal = Journal(url: URL(fileURLWithPath: t.path + "/Library/Application Support/XCodeVault/journal.jsonl"))
        try journal.record(
            id: UUID().uuidString, kind: .runtimeOffload, state: .completed, summary: "offloaded",
            paths: [installer],
            detail: ["runtimeIdentifier": "com.apple.CoreSimulator.SimRuntime.iOS-26-5", "installer": installer])
        bind(installer)
        defer { unbind() }
        let device = SimulatorDevice(
            udid: "U1", name: "iPhone 17", runtimeIdentifier: "com.apple.CoreSimulator.SimRuntime.iOS-26-5",
            state: "Shutdown", isAvailable: false, availabilityError: "runtime profile not found")
        let finding = Doctor(home: t.path, runner: FakeRunner(responses: [:]), journal: journal).checkUnavailableDevices(devices: [device]).first
        XCTAssertNotNil(finding)
        XCTAssertFalse(finding?.remediation?.contains("did not answer") == true, finding?.remediation ?? "")
    }
}
