import XCTest

@testable import XCodeVaultCore

/// A wedged volume's `open` does not return. The waiter must not wait with it.
final class BoundedIOTests: XCTestCase {
    func testAHungCallTimesOutWithoutWaitingForIt() {
        let started = Date()
        let outcome = BoundedIO.run(timeout: 0.2) {
            Thread.sleep(forTimeInterval: 4)
            return 1
        }
        guard case .timedOut = outcome else { return XCTFail("hung work must time out") }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2, "the waiter returned only after the hung work finished")
    }

    func testACallThatAnswersInTimeReturnsItsValue() {
        let outcome = BoundedIO.run(timeout: 2) { 7 }
        guard case .value(7) = outcome else { return XCTFail("\(outcome)") }
    }

    func testListingAMissingDirectoryIsUnreadableRatherThanATimeout() {
        let outcome = BoundedIO.contentsOfDirectory(atPath: "/no/such/xcv-bounded-io-\(UUID().uuidString)", timeout: 2)
        guard case .value(nil) = outcome else { return XCTFail("\(outcome)") }
    }

    /// A FIFO with no writer blocks `open`. That is the same stall a wedged USB volume produces, without touching
    /// the operator's disk.
    func testAFifoSentinelTimesOutAsUnreadableRatherThanForeign() throws {
        let t = TempDir()
        let dir = t.dir("Vault")
        let fifo = dir + "/" + VaultVolume.sentinelName
        XCTAssertEqual(mkfifo(fifo, 0o644), 0, String(cString: strerror(errno)))
        defer { unblockFIFO(fifo) }
        let started = Date()
        switch VaultVerifier.readSentinelOutcome(at: dir, timeout: 0.3) {
        case .timedOut: break
        case .missing: XCTFail("a timeout is not a missing sentinel")
        case .sentinel: XCTFail("a FIFO is not a sentinel")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)

        let occupancyStarted = Date()
        let occupancy = VaultFolderName.occupancy(of: dir, volumeUUID: "U", host: "mac1", timeout: 0.3)
        XCTAssertEqual(occupancy, .unreadable, "a sentinel that does not answer is unreadable, not another Mac's vault")
        XCTAssertLessThan(Date().timeIntervalSince(occupancyStarted), 2, "occupancy must not start a second nested deadline")

        let vol = Volume(
            deviceNode: "/dev/disk99s1", volumeName: "VAULT", volumeUUID: "U-fifo", mountPoint: t.path, filesystemPersonality: "APFS",
            filesystemType: "apfs", isInternal: false, isRemovableMedia: false, isEjectable: true, busProtocol: "USB", isSolidState: true,
            isWritable: true, ownersEnabled: true, totalBytes: 10, freeBytes: 5, isBootVolume: false)
        let registered = VaultVolume(
            volumeUUID: "U-fifo", volumeName: "VAULT", lastMountPoint: t.path, registeredAt: Date(), sentinelID: "tok", relativeDirectory: "Vault")
        let registry = VaultRegistry(url: URL(fileURLWithPath: t.path + "/volumes.json"))
        try registry.save([registered])
        let mount = t.path
        let check = VaultVerifier(
            registry: registry, mountedVolumes: { [vol] }, isMountPoint: { $0 == mount }, mountTable: { [] }, sentinelTimeout: 0.3
        ).check(registered)
        XCTAssertEqual(check.state, .unreadable)
        XCTAssertFalse(check.isUsable)
        XCTAssertTrue(check.detail.contains("did not answer"), check.detail)
        XCTAssertFalse(check.detail.localizedCaseInsensitiveContains("different"), check.detail)
    }

    func testAHiddenDirectoryTimeoutIsVolumeUnscannableRatherThanAPermissionSkip() throws {
        let t = TempDir()
        t.dir("Library/Developer")
        t.dir("ext/.stash/CoreSimulator/Devices")
        let hidden = t.path + "/ext/.stash"
        BoundedIO.hangPathForTesting = hidden
        BoundedIO.timeoutOverrideForTesting = 0.3
        defer {
            BoundedIO.hangPathForTesting = nil
            BoundedIO.timeoutOverrideForTesting = nil
        }
        let vol = Volume(
            deviceNode: "/dev/disk9s1", volumeName: "EXT", volumeUUID: "extuuid", mountPoint: t.path + "/ext",
            filesystemPersonality: "APFS", filesystemType: "apfs", isInternal: false, isRemovableMedia: false,
            isEjectable: true, busProtocol: "USB", isSolidState: true, isWritable: true, ownersEnabled: true,
            totalBytes: 1, freeBytes: 1, isBootVolume: false)
        let host = HostEnvironment(
            macOSVersion: "26.6", macOSBuild: "25G83", architecture: "arm64", homeDirectory: t.path,
            dataVolumeFreeBytes: 100_000_000_000, dataVolumeTotalBytes: 500_000_000_000, userName: "tester", isRoot: false)
        let report = ScanReport(
            generatedAt: Date(), toolVersion: "t", catalogVersion: "c", host: host, xcodes: [], runtimes: [],
            devices: [], volumes: [vol], items: [], summary: ScanSummary(), warnings: [])
        let started = Date()
        let findings = Doctor(home: t.path, runner: FakeRunner(responses: [:])).diagnose(report: report)
        XCTAssertLessThan(Date().timeIntervalSince(started), 4)
        XCTAssertTrue(
            findings.contains { $0.id == "shadow-coresimulator-unscannable:extuuid" && $0.severity == .error },
            "a hidden directory that does not answer is the volume unknown, not a permission skip: \(findings.map(\.id))")
        XCTAssertFalse(findings.contains { $0.id.contains("unscannable:extuuid:.stash") })
    }

    func testAVolumesListingTimeoutIsAnErrorRatherThanSilence() throws {
        let t = TempDir()
        t.dir("vols")
        BoundedIO.hangPathForTesting = t.path + "/vols"
        BoundedIO.timeoutOverrideForTesting = 0.3
        defer {
            BoundedIO.hangPathForTesting = nil
            BoundedIO.timeoutOverrideForTesting = nil
        }
        let started = Date()
        let findings = Doctor(home: t.path, volumesDirectory: t.path + "/vols").checkShadowVolumesDirectories(volumes: [])
        XCTAssertLessThan(Date().timeIntervalSince(started), 4)
        XCTAssertEqual(findings.map(\.id), ["shadow-volumes-unscannable"])
        XCTAssertEqual(findings.first?.severity, .error)
        XCTAssertTrue(findings.first?.detail.contains("unknown, not as clean") == true)
    }

    func testAWedgedMountPointProbeIsUnreadableRatherThanAbsent() throws {
        let t = TempDir()
        let mount = t.path
        BoundedIO.hangPathForTesting = mount
        defer { BoundedIO.hangPathForTesting = nil }
        let registered = VaultVolume(
            volumeUUID: "U-hang", volumeName: "VAULT", lastMountPoint: mount, registeredAt: Date(), sentinelID: "tok")
        let registry = VaultRegistry(url: URL(fileURLWithPath: t.path + "/volumes.json"))
        try registry.save([registered])
        let started = Date()
        let check = VaultVerifier(registry: registry, mountedVolumes: { [] }, mountTable: { [] }, sentinelTimeout: 0.3).check(registered)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        XCTAssertEqual(check.state, .unreadable)
        XCTAssertFalse(check.isUsable)
    }

    func testAScanTimeoutIsUndeterminedRatherThanPermissionToDelete() {
        let t = TempDir()
        let path = t.dir("DerivedData")
        BoundedIO.hangPathForTesting = path
        BoundedIO.timeoutOverrideForTesting = 0.3
        defer {
            BoundedIO.hangPathForTesting = nil
            BoundedIO.timeoutOverrideForTesting = nil
        }
        let started = Date()
        let item = Scanner(measureSizes: false).resolve(categoryID: "derivedData", path: path, bootMountPoint: "/")
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        XCTAssertTrue(item.exists)
        XCTAssertTrue(item.mountStateUndetermined, "a path that did not answer is never cleaned")
        let plan = CleanPlanner().plan(
            report: ScanReport(
                generatedAt: Date(), toolVersion: "t", catalogVersion: "c",
                host: HostEnvironment(
                    macOSVersion: "26.6", macOSBuild: "25G83", architecture: "arm64", homeDirectory: t.path,
                    dataVolumeFreeBytes: 100_000_000_000, dataVolumeTotalBytes: 500_000_000_000, userName: "tester", isRoot: false),
                xcodes: [], runtimes: [], devices: [], volumes: [], items: [item], summary: ScanSummary(), warnings: []))
        XCTAssertFalse(plan.actions.contains { $0.path == path }, "CleanPlanner must skip an undetermined mount")
        XCTAssertTrue(plan.skipped.contains { $0.contains("could not determine whether it is a mount point") }, "\(plan.skipped)")
    }

    func testATimeMachineMarkerTimeoutRefusesPrepare() throws {
        BoundedIO.hangPathForTesting = "/Volumes/XCVWDFAT"
        BoundedIO.timeoutOverrideForTesting = 0.3
        defer {
            BoundedIO.hangPathForTesting = nil
            BoundedIO.timeoutOverrideForTesting = nil
        }
        let started = Date()
        let snap = try DriveSnapshot.read(runner: WholeDiskVolumeTests.WholeDiskDiskutil(), fileExists: { _ in false })
        XCTAssertLessThan(Date().timeIntervalSince(started), 4)
        XCTAssertTrue(snap.timeMachineMarkedVolumeIDs.contains("disk10"), "unknown is not 'not Time Machine'")
        let disk = try XCTUnwrap(snap.disks.first { $0.id == "disk10" })
        XCTAssertTrue(DiskSafety.changeRefusals(disk, in: snap).contains(.timeMachine))
    }

    func testALeftoverPresenceTimeoutMayBePresentRatherThanAbsent() {
        let t = TempDir()
        let leftover = t.dir("partial")
        BoundedIO.hangPathForTesting = leftover
        BoundedIO.timeoutOverrideForTesting = 0.3
        defer {
            BoundedIO.hangPathForTesting = nil
            BoundedIO.timeoutOverrideForTesting = nil
        }
        let started = Date()
        let state = MigrationEngine.presence(of: leftover)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        XCTAssertTrue(state.mayBePresent)
        XCTAssertNotEqual(state, .absent)
    }

    func testADerivedDataLocationTimeoutIsUnknownRatherThanSilence() {
        let loc = "/Volumes/EXT-HANG/DerivedData"
        BoundedIO.hangPathForTesting = loc
        BoundedIO.timeoutOverrideForTesting = 0.3
        defer {
            BoundedIO.hangPathForTesting = nil
            BoundedIO.timeoutOverrideForTesting = nil
        }
        let runner = FakeRunner(responses: [
            "defaults read com.apple.dt.Xcode IDECustomDerivedDataLocation": CommandResult(status: 0, stdout: loc + "\n", stderr: "")
        ])
        let started = Date()
        let findings = Doctor(home: "/tmp", runner: runner).checkDerivedDataLocation(volumes: [])
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        XCTAssertEqual(findings.map(\.id), ["deriveddata-location-unreadable"])
    }

    func testARegisterMountTimeoutWritesNothing() throws {
        let t = TempDir()
        BoundedIO.hangPathForTesting = t.path
        BoundedIO.timeoutOverrideForTesting = 0.3
        defer {
            BoundedIO.hangPathForTesting = nil
            BoundedIO.timeoutOverrideForTesting = nil
        }
        let vol = Volume(
            deviceNode: "/dev/disk99s1", volumeName: "VAULT", volumeUUID: "U-reg", mountPoint: t.path, filesystemPersonality: "APFS",
            filesystemType: "apfs", isInternal: false, isRemovableMedia: false, isEjectable: true, busProtocol: "USB", isSolidState: true,
            isWritable: true, ownersEnabled: true, totalBytes: 10, freeBytes: 5, isBootVolume: false)
        let registry = VaultRegistry(url: URL(fileURLWithPath: t.path + "/volumes.json"))
        let started = Date()
        XCTAssertThrowsError(
            try registry.register(
                vol, journal: Journal(url: URL(fileURLWithPath: t.path + "/j.jsonl")),
                isMountPoint: { _ in true }, volumeUUID: { _ in "U-reg" }, host: { "mac1" }))
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: t.path + "/XCodeVault"))
    }

    func testARegisterSentinelTimeoutWritesNothing() throws {
        let t = TempDir()
        let dir = t.dir("XCodeVault")
        let sentinel = dir + "/" + VaultVolume.sentinelName
        BoundedIO.hangPathForTesting = sentinel
        BoundedIO.timeoutOverrideForTesting = 0.3
        defer {
            BoundedIO.hangPathForTesting = nil
            BoundedIO.timeoutOverrideForTesting = nil
        }
        let vol = Volume(
            deviceNode: "/dev/disk99s1", volumeName: "VAULT", volumeUUID: "U-sent", mountPoint: t.path, filesystemPersonality: "APFS",
            filesystemType: "apfs", isInternal: false, isRemovableMedia: false, isEjectable: true, busProtocol: "USB", isSolidState: true,
            isWritable: true, ownersEnabled: true, totalBytes: 10, freeBytes: 5, isBootVolume: false)
        let registryURL = t.path + "/volumes.json"
        let registry = VaultRegistry(url: URL(fileURLWithPath: registryURL))
        let started = Date()
        XCTAssertThrowsError(
            try registry.register(
                vol, journal: Journal(url: URL(fileURLWithPath: t.path + "/j.jsonl")),
                isMountPoint: { _ in true }, volumeUUID: { _ in "U-sent" }, host: { "mac1" }))
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: registryURL), "a sentinel timeout must not register the volume")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir), "the pre-existing folder is left alone")
    }

    func testAForbiddenSymlinkTimeoutIsUnknownRatherThanAbsent() {
        let t = TempDir()
        t.dir("Library/Developer")
        let coreSim = t.path + "/Library/Developer/CoreSimulator"
        BoundedIO.hangPathForTesting = coreSim
        BoundedIO.timeoutOverrideForTesting = 0.3
        defer {
            BoundedIO.hangPathForTesting = nil
            BoundedIO.timeoutOverrideForTesting = nil
        }
        let started = Date()
        let findings = Doctor(home: t.path, runner: FakeRunner(responses: [:])).checkForbiddenSymlinks()
        XCTAssertLessThan(Date().timeIntervalSince(started), 4)
        XCTAssertTrue(
            findings.contains { $0.id == "forbidden-symlink-unreadable:~/Library/Developer/CoreSimulator" && $0.severity == .error },
            "a forbidden path that did not answer is unknown, not 'not a symlink': \(findings.map(\.id))")
    }

    func testAnOffloadInstallerTimeoutIsUnknownRatherThanMissing() throws {
        let t = TempDir()
        let installer = t.path + "/iphonesimulator_26.5_23F77.dmg"
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: t.path + "/Library/Application Support/XCodeVault"), withIntermediateDirectories: true)
        let journal = Journal(url: URL(fileURLWithPath: t.path + "/Library/Application Support/XCodeVault/journal.jsonl"))
        try journal.record(
            id: UUID().uuidString, kind: .runtimeOffload, state: .completed, summary: "offloaded",
            paths: [installer],
            detail: ["runtimeIdentifier": "com.apple.CoreSimulator.SimRuntime.iOS-26-5", "installer": installer])
        BoundedIO.hangPathForTesting = installer
        BoundedIO.timeoutOverrideForTesting = 0.3
        defer {
            BoundedIO.hangPathForTesting = nil
            BoundedIO.timeoutOverrideForTesting = nil
        }
        let device = SimulatorDevice(
            udid: "U1", name: "iPhone 17", runtimeIdentifier: "com.apple.CoreSimulator.SimRuntime.iOS-26-5",
            state: "Shutdown", isAvailable: false, availabilityError: "runtime profile not found")
        let started = Date()
        let finding = Doctor(home: t.path, runner: FakeRunner(responses: [:]), journal: journal).checkUnavailableDevices(devices: [device]).first
        XCTAssertLessThan(Date().timeIntervalSince(started), 4)
        let text = finding?.remediation ?? ""
        XCTAssertTrue(text.contains("did not answer"), text)
        XCTAssertTrue(text.contains("Do NOT run"), text)
        XCTAssertFalse(text.contains("is not there"), "a timeout is not a missing installer: \(text)")
        XCTAssertFalse(text.contains("journal records no offloaded runtime"), text)
    }

    func testALibraryListingTimeoutIsUnknownRatherThanEmpty() {
        let t = TempDir()
        let dir = t.dir("Runtimes")
        BoundedIO.hangPathForTesting = dir
        BoundedIO.timeoutOverrideForTesting = 0.3
        defer {
            BoundedIO.hangPathForTesting = nil
            BoundedIO.timeoutOverrideForTesting = nil
        }
        let started = Date()
        XCTAssertThrowsError(try RuntimeOperations.library(at: dir)) {
            XCTAssertTrue("\($0)".contains("did not answer"), "\($0)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    func testASplitDirectoryTimeoutIsUnknownRatherThanMissing() {
        let bulk = "/Volumes/EXT-HANG/DerivedData"
        BoundedIO.hangPathForTesting = bulk
        BoundedIO.timeoutOverrideForTesting = 0.3
        defer {
            BoundedIO.hangPathForTesting = nil
            BoundedIO.timeoutOverrideForTesting = nil
        }
        let started = Date()
        XCTAssertThrowsError(
            try XcodeLocations.preflightDerivedDataSplit(
                bulk: bulk, products: "/tmp/Products", volumes: [], xcodeRunning: false, acknowledgeExperimental: true)
        ) {
            XCTAssertTrue("\($0)".contains("did not answer"), "\($0)")
            XCTAssertFalse("\($0)".contains("not an existing directory"), "a timeout is not a missing folder: \($0)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    func testAnOffloadConfirmationTimeoutDeletesNothing() throws {
        let t = TempDir()
        let installer = t.path + "/iphonesimulator_26.5_23F77.dmg"
        FileManager.default.createFile(atPath: installer, contents: Data([0]))
        var capabilities = XcodeCapabilities()
        capabilities.simctlRuntimeDelete = true
        let runner = FakeRunner(responses: [
            "hdiutil imageinfo": CommandResult(status: 0, stdout: "", stderr: ""),
            "xcrun": CommandResult(status: 0, stdout: "", stderr: ""),
        ])
        let ops = RuntimeOperations(
            runner: runner, journal: Journal(url: URL(fileURLWithPath: t.path + "/j.jsonl")),
            xcode: XcodeInstallation(
                path: "/Applications/Xcode.app", developerDirectory: "/Applications/Xcode.app/Contents/Developer",
                version: "26.5", build: "17F42", isSelected: true, capabilities: capabilities),
            host: HostEnvironment(
                macOSVersion: "26.6", macOSBuild: "x", architecture: "x86_64", homeDirectory: t.path,
                dataVolumeFreeBytes: 1 << 40, dataVolumeTotalBytes: 1 << 41, userName: "t", isRoot: false))
        let runtime = SimulatorRuntime(
            identifier: "RT", runtimeIdentifier: "com.apple.CoreSimulator.SimRuntime.iOS-26-5",
            platformIdentifier: "com.apple.platform.iphonesimulator", version: "26.5", build: "23F77", sizeBytes: 1_000)
        let image = RuntimeInstaller(
            path: installer, fileName: "iphonesimulator_26.5_23F77.dmg", sizeBytes: 900_000_000, modifiedAt: Date(),
            platform: "iOS", version: "26.5", build: "23F77")
        let (plan, _) = try ops.preflightOffload(
            identifier: "RT", library: t.path, installedRuntimes: [runtime],
            isMountPoint: { _ in true }, listLibrary: { _ in [image] }, imageIsReadable: { _ in true },
            volumeUUIDAt: { _ in "U" })
        BoundedIO.hangPathForTesting = installer
        BoundedIO.timeoutOverrideForTesting = 0.3
        defer {
            BoundedIO.hangPathForTesting = nil
            BoundedIO.timeoutOverrideForTesting = nil
        }
        let started = Date()
        XCTAssertThrowsError(try ops.offload(plan, confirmedByUser: .explicitUserIntent(recordedAs: "test"), isMountPoint: { _ in true })) {
            XCTAssertTrue("\($0)".contains("did not answer"), "\($0)")
            XCTAssertTrue("\($0)".contains("Nothing was deleted"), "\($0)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    func testABrokenSymlinkWalkTimeoutIsUnscannableRatherThanClean() {
        let t = TempDir()
        let developer = t.dir("Library/Developer")
        BoundedIO.hangPathForTesting = developer
        BoundedIO.timeoutOverrideForTesting = 0.3
        defer {
            BoundedIO.hangPathForTesting = nil
            BoundedIO.timeoutOverrideForTesting = nil
        }
        let started = Date()
        let findings = Doctor(home: t.path, runner: FakeRunner(responses: [:])).checkBrokenSymlinks()
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        XCTAssertEqual(findings.map(\.id), ["broken-symlink-unscannable"])
        XCTAssertEqual(findings.first?.severity, .error)
    }

    func testAnImportInstallerTimeoutIsUnknownRatherThanMissing() throws {
        let t = TempDir()
        let dmg = t.path + "/iphonesimulator_26.5_23F77.dmg"
        FileManager.default.createFile(atPath: dmg, contents: Data([0]))
        var capabilities = XcodeCapabilities()
        capabilities.importPlatform = true
        let ops = RuntimeOperations(
            runner: FakeRunner(responses: [:]), journal: Journal(url: URL(fileURLWithPath: t.path + "/j.jsonl")),
            xcode: XcodeInstallation(
                path: "/Applications/Xcode.app", developerDirectory: "/Applications/Xcode.app/Contents/Developer",
                version: "26.5", build: "17F42", isSelected: true, capabilities: capabilities),
            host: HostEnvironment(
                macOSVersion: "26.6", macOSBuild: "x", architecture: "x86_64", homeDirectory: t.path,
                dataVolumeFreeBytes: 1 << 40, dataVolumeTotalBytes: 1 << 41, userName: "t", isRoot: false))
        BoundedIO.hangPathForTesting = dmg
        BoundedIO.timeoutOverrideForTesting = 0.3
        defer {
            BoundedIO.hangPathForTesting = nil
            BoundedIO.timeoutOverrideForTesting = nil
        }
        let started = Date()
        XCTAssertThrowsError(try ops.preflightImport(dmg: dmg)) {
            XCTAssertTrue("\($0)".contains("did not answer"), "\($0)")
            XCTAssertFalse("\($0)".contains("does not exist"), "a timeout is not a missing installer: \($0)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    func testAGranularCleanListingTimeoutDoesNotOfferTheParent() {
        let t = TempDir()
        let path = t.dir("DerivedData")
        t.dir("DerivedData/App-abc")
        BoundedIO.hangPathForTesting = path
        BoundedIO.timeoutOverrideForTesting = 0.3
        defer {
            BoundedIO.hangPathForTesting = nil
            BoundedIO.timeoutOverrideForTesting = nil
        }
        var usage = DiskUsage.zero
        usage.allocatedBytes = 42
        let item = StorageItem(
            categoryID: "derivedData", path: path, exists: true, isSymlink: false, symlinkTarget: nil,
            isMountPoint: false, usage: usage, volumeMountPoint: nil, onBootVolume: true)
        let started = Date()
        let plan = CleanPlanner().plan(
            report: ScanReport(
                generatedAt: Date(), toolVersion: "t", catalogVersion: "c",
                host: HostEnvironment(
                    macOSVersion: "26.6", macOSBuild: "25G83", architecture: "arm64", homeDirectory: t.path,
                    dataVolumeFreeBytes: 100_000_000_000, dataVolumeTotalBytes: 500_000_000_000, userName: "tester", isRoot: false),
                xcodes: [], runtimes: [], devices: [], volumes: [], items: [item], summary: ScanSummary(), warnings: []),
            granular: true)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        XCTAssertFalse(plan.actions.contains { $0.path == path }, "a listing timeout must not widen the plan to the parent: \(plan.actions.map(\.path))")
        XCTAssertTrue(plan.skipped.contains { $0.contains("did not answer") }, "\(plan.skipped)")
    }

    func testACopyParentTimeoutJournalsFailedAndKeepsTheSource() throws {
        let f = try MigrationEngineTests.Fixture()
        let engine = f.engine()
        let plan = try engine.planExternalize(categoryID: "archives", source: f.archives, vaultRef: "VU")
        let parent = (plan.destination as NSString).deletingLastPathComponent
        BoundedIO.hangPathForTesting = parent
        BoundedIO.timeoutOverrideForTesting = 0.3
        defer {
            BoundedIO.hangPathForTesting = nil
            BoundedIO.timeoutOverrideForTesting = nil
        }
        let started = Date()
        XCTAssertThrowsError(try engine.copyAndVerify(plan)) {
            XCTAssertTrue("\($0)".contains("did not answer") || "\($0)".contains("Nothing was copied"), "\($0)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.archives + "/2026-09-01/App.xcarchive/Info.plist"), "source intact")
        XCTAssertFalse(FileManager.default.fileExists(atPath: plan.destination), "nothing copied")
        XCTAssertEqual(try f.journal.interrupted(), [], "a parent timeout must not leave COPY started")
        XCTAssertEqual(try f.journal.entries().last?.state, .failed)
    }

    func testAResumeDestinationTimeoutDoesNotJournalDone() throws {
        let f = try MigrationEngineTests.Fixture()
        let engine = f.engine(afterRenameAside: { _ in throw MigrationError("injected") })
        let plan = try engine.planExternalize(categoryID: "archives", source: f.archives, vaultRef: "VU")
        let outcome = try engine.copyAndVerify(plan)
        XCTAssertThrowsError(try engine.removeSource(outcome, confirmNonRegenerable: true))
        BoundedIO.hangPathForTesting = plan.destination
        BoundedIO.timeoutOverrideForTesting = 0.3
        defer {
            BoundedIO.hangPathForTesting = nil
            BoundedIO.timeoutOverrideForTesting = nil
        }
        let started = Date()
        XCTAssertThrowsError(try engine.resume(operationID: plan.operationID, confirmNonRegenerable: true)) {
            let text = "\($0)"
            XCTAssertTrue(text.contains("did not answer") || text.contains("could not be determined"), text)
            XCTAssertFalse(text.contains("the vault copy is at \(plan.destination)"), "a timeout is not presence: \(text)")
            XCTAssertFalse(text.contains("NOT present"), "a timeout is not absence: \(text)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        XCTAssertNotEqual(try f.journal.entries().last?.detail["phase"], "DONE")
        XCTAssertTrue(FileManager.default.fileExists(atPath: plan.destination), "resume must not delete the vault copy")
    }

    func testAnAbortDestinationTimeoutDoesNotHangOrDeleteTheSource() throws {
        let f = try MigrationEngineTests.Fixture()
        let engine = f.engine()
        let plan = try engine.planExternalize(categoryID: "archives", source: f.archives, vaultRef: "VU")
        try f.journal.record(
            id: plan.operationID, kind: JournalEntry.Kind.migration, state: JournalEntry.State.planned, summary: "x",
            paths: [plan.source, plan.destination],
            detail: ["vault": "VU", "phase": "PLAN", "category": "archives"])
        try f.journal.record(
            id: plan.operationID, kind: JournalEntry.Kind.migration, state: JournalEntry.State.started, summary: "COPY",
            paths: [plan.source, plan.destination])
        try FileManager.default.createDirectory(atPath: plan.destination, withIntermediateDirectories: true)
        BoundedIO.hangPathForTesting = plan.destination
        BoundedIO.timeoutOverrideForTesting = 0.3
        defer {
            BoundedIO.hangPathForTesting = nil
            BoundedIO.timeoutOverrideForTesting = nil
        }
        let started = Date()
        XCTAssertThrowsError(try engine.abort(operationID: plan.operationID))
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.archives), "abort never touches the source")
        XCTAssertTrue(FileManager.default.fileExists(atPath: plan.destination), "a timeout is not permission to delete the partial copy")
    }

    func testTurnOnOwnershipIdentityTimeoutWritesNothing() {
        let t = TempDir()
        let root = t.dir("vols")
        let mp = t.dir("vols/DRIVE")
        BoundedIO.hangPathForTesting = mp
        BoundedIO.timeoutOverrideForTesting = 0.3
        defer {
            BoundedIO.hangPathForTesting = nil
            BoundedIO.timeoutOverrideForTesting = nil
        }
        let started = Date()
        let outcome = VaultFolderPrecreate.createBeforeOwnership(
            mountPoint: mp, volumeUUID: "A1B2C3D4-E5F6-4A7B-8C9D-0E1F2A3B4C5D",
            journal: Journal(url: URL(fileURLWithPath: t.path + "/j.jsonl")),
            isMountPoint: { _ in true }, volumeUUIDAt: { _ in "A1B2C3D4-E5F6-4A7B-8C9D-0E1F2A3B4C5D" },
            volumesRoot: root)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        guard case .skipped(let why) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertTrue(why.contains("did not answer"), why)
        XCTAssertFalse(FileManager.default.fileExists(atPath: mp + "/Vault"))
    }

    func testASplitProductsTimeoutIsUnknownRatherThanMissing() {
        let products = "/Volumes/EXT-HANG/Products"
        BoundedIO.hangPathForTesting = products
        BoundedIO.timeoutOverrideForTesting = 0.3
        defer {
            BoundedIO.hangPathForTesting = nil
            BoundedIO.timeoutOverrideForTesting = nil
        }
        let t = TempDir()
        let bulk = t.dir("DerivedData")
        let started = Date()
        XCTAssertThrowsError(
            try XcodeLocations.preflightDerivedDataSplit(
                bulk: bulk, products: products, volumes: [], xcodeRunning: false, acknowledgeExperimental: true)
        ) {
            XCTAssertTrue("\($0)".contains("did not answer"), "\($0)")
            XCTAssertFalse("\($0)".contains("not an existing directory"), "a timeout is not a missing folder: \($0)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    private func unblockFIFO(_ path: String) {
        // A reader blocked in `open`/`read` returns at EOF once a writer has opened and closed.
        let fd = open(path, O_WRONLY | O_NONBLOCK)
        if fd >= 0 { close(fd) }
    }
}
