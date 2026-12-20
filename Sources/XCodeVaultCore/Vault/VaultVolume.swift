import Foundation

/// A registered external volume. Identity is the APFS volume UUID plus a sentinel file we wrote;
/// the mount point is only where we last saw it (MIGRATION_ENGINE.md §Split-brain safety).
public struct VaultVolume: Sendable, Codable, Equatable, Identifiable {
    public init(
        volumeUUID: String, volumeName: String, lastMountPoint: String, registeredAt: Date, sentinelID: String,
        relativeDirectory: String = VaultVolume.directoryName
    ) {
        self.volumeUUID = volumeUUID; self.volumeName = volumeName; self.lastMountPoint = lastMountPoint; self.registeredAt = registeredAt
        self.sentinelID = sentinelID; self.relativeDirectory = relativeDirectory
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        volumeUUID = try c.decode(String.self, forKey: .volumeUUID); volumeName = try c.decode(String.self, forKey: .volumeName)
        lastMountPoint = try c.decode(String.self, forKey: .lastMountPoint); registeredAt = try c.decode(Date.self, forKey: .registeredAt)
        sentinelID = try c.decode(String.self, forKey: .sentinelID)
        relativeDirectory = try c.decodeIfPresent(String.self, forKey: .relativeDirectory) ?? VaultVolume.directoryName
    }
    public var id: String { volumeUUID }
    public var volumeUUID: String
    public var volumeName: String
    public var lastMountPoint: String
    public var registeredAt: Date
    public var sentinelID: String  // random token stored in the sentinel file
    /// Vault directory relative to the volume root. Default "XCodeVault"; volume roots are usually
    /// root-owned, so users without the privileged helper may register a subdirectory they can write.
    public var relativeDirectory: String

    /// Deliberately a literal, not a reference to `VaultDirectory.name` in
    /// `XCodeVaultHelperProtocol`: `XCodeVaultCore` is declared with no dependencies at all
    /// ("no UI, no privileged calls, no shell"), and linking the XPC contract into the domain
    /// layer to share one string would blur that. The drift this risks is caught instead by
    /// `HelperContractTests.testVaultDirectoryNameMatchesTheHelperContract`.
    /// Capital "C": on a case-sensitive volume this is a different directory from "XcodeVault".
    public static let directoryName = "XCodeVault"
    public static let sentinelName = ".xcodevault-volume.json"
    public var lastVaultDirectory: String { lastMountPoint + "/" + relativeDirectory }
    public func vaultDirectory(atMountPoint mp: String) -> String { mp + "/" + relativeDirectory }
}

public struct VaultSentinel: Sendable, Codable, Equatable {
    public var volumeUUID: String
    public var sentinelID: String
    public var createdAt: Date
    public var createdBy: String  // tool version
    /// Which Mac wrote it (`HostFingerprint`); nil in a sentinel from before ADR-0015.
    public var hostFingerprint: String?
}

/// What we can say about a registered volume right now. `ambiguous` and `foreign` are refusal
/// states: nothing that depends on the volume may run.
public enum VaultVolumeState: String, Sendable, Codable {
    case verified  // mounted at a real mount point, UUID and sentinel match
    case absent  // not mounted anywhere, nothing mounted at the last mount point, and no folder seen there holding a file (not proof that none is)
    case movedMountPoint  // mounted, verified, but at a different path than last time (e.g. "Name 1")
    case foreign  // something is mounted at the path but UUID/sentinel do not match
    case ambiguous  // not mounted, but the last mount point exists as a local directory with content (shadow data), or one that could not be read in full
    case sentinelMissing  // right UUID but our sentinel is gone (reformatted? restored from backup?)
    case unreadable  // mounted, but the sentinel did not answer; not a replacement disk
}

public struct VaultVolumeCheck: Sendable, Codable, Equatable {
    public var volume: VaultVolume
    public var state: VaultVolumeState
    public var currentMountPoint: String?
    public var shadowBytes: UInt64?  // bytes found at the local path when ambiguous; nil when it could not be read in full, so no size is known
    public var detail: String
    public var isUsable: Bool { state == .verified || state == .movedMountPoint }
}

public struct VaultError: DescribedError, Sendable {
    public let description: String
    public init(_ d: String) { description = d }
}

/// Registry of vault volumes, persisted as JSON next to the journal.
public struct VaultRegistry: Sendable {
    public let url: URL
    public static let defaultURL = Journal.defaultURL.deletingLastPathComponent().appendingPathComponent("volumes.json")
    public init(url: URL = VaultRegistry.defaultURL) { self.url = url }

    public func volumes() throws -> [VaultVolume] {
        // `FileManager.contents(atPath:)` returns nil for a permission error exactly as it does for
        // a missing file, so the earlier `guard let … else { return [] }` reported "no vault
        // volumes" — a clean bill of health — for an unreadable registry. `doctor` then had nothing
        // to report and exited 0. Same idiom as `Journal.read()`: check existence, then let the
        // read throw. Found by the migration-safety review of 2026-09-18, which noticed that the
        // do/catch added to `Doctor+Vault` that day could not fire for the case it was written for.
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let data = try Data(contentsOf: url)
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return try dec.decode([VaultVolume].self, from: data)
    }

    public func save(_ volumes: [VaultVolume]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(volumes).write(to: url, options: .atomic)
    }

    /// Registers a mounted, qualified volume: creates `<mount>/<relativeDirectory>/` (default
    /// `XCodeVault`) and the sentinel. Refuses unsuitable volumes, the boot volume, and any
    /// directory that escapes the volume.
    /// `isMountPoint` and `volumeUUID` are injectable for the same reason `VaultVerifier` takes a
    /// closure: without them a unit test cannot distinguish "refused by the check at the top" from
    /// "refused by the re-assertion before the write", because both use the same predicates. They
    /// also keep the happy path testable at all — the fixtures use synthetic UUIDs against a real
    /// mount point, which the identity guard below rejects by construction.
    @discardableResult
    public func register(
        _ v: Volume, relativeDirectory: String = VaultVolume.directoryName, journal: Journal = Journal(),
        isMountPoint: @escaping @Sendable (String) -> Bool = { MountStatus.isMountPoint($0) },
        volumeUUID: @escaping @Sendable (String) -> String? = { MountStatus.volumeUUID(at: $0) },
        host: @Sendable () -> String? = { HostFingerprint.current() }
    ) throws -> VaultVolume {
        guard let mp = v.mountPoint, let uuid = v.volumeUUID else { throw VaultError("Volume has no mount point or UUID.") }
        let q = VolumeQualification.evaluate(v)
        guard q.verdict != .unsuitable else { throw VaultError("Volume \(v.volumeName) is not suitable: \(q.blockers.joined(separator: " "))") }
        try Self.requireMountPoint(mp, isMountPoint: isMountPoint, otherwise: "\(mp) is not a mount point.")
        let rel = relativeDirectory.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !rel.isEmpty, !rel.split(separator: "/").contains(where: { $0 == ".." || $0 == "." }) else {
            throw VaultError("Invalid vault directory '\(relativeDirectory)'.")
        }
        let dir = mp + "/" + rel
        // Where the folder will be created, missing parents included. `isContained` resolves the parent with `realpath`,
        // which fails when any folder on the way is missing, so `--directory a/b/c` with `a/b` absent was refused as
        // "not inside" before `createDirectory`, or the command naming each missing folder, could be reached
        // (migration-safety review of deliverable 4, F9). A path that cannot be resolved still refuses, as itself.
        let inside: Bool
        do { inside = try PathSafety.isContainedAllowingMissingParents(dir, in: mp) } catch {
            throw VaultError("Cannot tell where \(dir) would be created: \(error). Nothing was written.")
        }
        guard inside else { throw VaultError("\(dir) is not inside \(mp).") }
        if rel.hasPrefix(".TemporaryItems") {
            try journal.record(
                kind: .migration, state: .planned, summary: "warning: vault directory under .TemporaryItems is not durable (macOS may purge it)", paths: [dir])
        }
        let sentinelPath = dir + "/" + VaultVolume.sentinelName
        var existing = try volumes()
        if let already = existing.first(where: { $0.volumeUUID == uuid }) {
            // Re-registration: verify the sentinel instead of overwriting it.
            let check = VaultVerifier(registry: self).check(already)
            if check.state == .verified || check.state == .movedMountPoint { return already }
            throw VaultError(
                "Volume \(uuid) is already registered but in state \(check.state.rawValue): \(check.detail). Use `vault forget` first if this is intentional.")
        }
        // Re-assert the volume BEFORE creating anything. Ordering is the whole point: with the
        // mkdir first, a guard failure left a directory behind — on the internal disk, at the
        // canonical vault path, in exactly the failure mode being guarded against — while the error
        // said "Nothing was written". Guards first make that sentence true and remove the orphan.
        //
        // What makes this safe is NOT that `isMountPoint` runs first: these are separate syscalls
        // with a gap between them, the same class of gap this code exists to close. It is that the
        // UUID check is a *positive identity assertion that fails closed*. Every degradation —
        // unmounted and the directory gone (nil), unmounted with the mount directory persisting (the
        // boot volume's UUID), a different volume mounted in its place (that volume's UUID) — fails
        // the comparison and refuses. Do not rewrite this as `if let now = …, now != uuid { throw }`:
        // that form lets nil *pass* and silently reinstates the bug.
        try Self.requireMountPoint(
            mp, isMountPoint: isMountPoint,
            otherwise: "\(mp) is no longer a mount point — the volume was unmounted during registration. Nothing was written; re-run with it mounted.")
        // Read once. Re-reading it for the error message is a third syscall and a fresh race, so the
        // message could name a different volume than the one that actually failed the comparison.
        let observed = try Self.volumeUUIDOrThrow(mp, volumeUUID: volumeUUID)
        guard let nowUUID = observed else {
            throw VaultError(
                "Could not read the volume identity at \(mp) (permissions, or an I/O error) — refusing rather than guessing. Nothing was written.")
        }
        guard nowUUID.caseInsensitiveCompare(uuid) == .orderedSame else {
            throw VaultError(
                "\(mp) is now volume \(nowUUID), not \(uuid) — a different volume was mounted here during registration. Nothing was written.")
        }

        // ADR-0015: a drive can be shared by several Macs, each with its own folder. A sentinel already in this folder is
        // never overwritten. Probe it BEFORE mkdir: a timeout after createDirectory used to leave the folder behind
        // while the error said "Nothing was written."
        let me = host()
        let sentinel: VaultSentinel
        let sentinelExists: Bool
        switch BoundedIO.fileExists(atPath: sentinelPath, timeout: BoundedIO.externalTimeout) {
        case .timedOut:
            throw VaultError("\(sentinelPath) did not answer. Nothing was written.")
        case .value(let found):
            sentinelExists = found.exists
        }
        if sentinelExists {
            switch VaultVerifier.readSentinelOutcome(at: dir) {
            case .timedOut:
                throw VaultError("\(dir) already holds a \(VaultVolume.sentinelName) that did not answer. Nothing was written.")
            case .missing:
                throw VaultError("\(dir) already holds a \(VaultVolume.sentinelName) that cannot be read. Nothing was written; choose another folder name.")
            case .sentinel(let found):
                guard found.volumeUUID.caseInsensitiveCompare(uuid) == .orderedSame else {
                    throw VaultError("\(dir) holds the sentinel of another volume (\(found.volumeUUID)). Nothing was written; choose another folder name.")
                }
                if let other = found.hostFingerprint, other != me {
                    throw VaultError(
                        "\(rel) is already a vault of another Mac. Nothing was written; choose another folder name (for example one that names this Mac).")
                }
                sentinel = found
            }
            // Probe then write is a gap: a disconnect can leave `/Volumes/<name>` as a boot-volume directory.
            // Re-assert identity immediately before adopting the sentinel into the registry.
            try Self.reassertIdentity(mp: mp, uuid: uuid, isMountPoint: isMountPoint, volumeUUID: volumeUUID)
        } else {
            try Self.reassertIdentity(mp: mp, uuid: uuid, isMountPoint: isMountPoint, volumeUUID: volumeUUID)
            do { try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) } catch {
                // Journalled for `doctor`, which offers the helper's `createVaultDirectory` as an action — but only
                // for the failure that verb is meant for: the default folder, refused for lack of permission. The helper
                // can only ever create the default name, so a custom `--directory` stays the user's to create.
                // `try?` for the reason the writability branch below gives: a journal failure must not replace
                // the real error, which is the one the user can act on.
                if rel == VaultVolume.directoryName, VaultDirectoryRefusal.isPermissionRefusal(error) {
                    _ = try? journal.record(
                        kind: .migration, state: .failed, summary: "vault folder could not be created (permission): \(dir)", paths: [dir],
                        detail: [VaultDirectoryRefusal.reasonKey: VaultDirectoryRefusal.reason, VaultDirectoryRefusal.volumeUUIDKey: uuid])
                }
                throw VaultError(
                    "Cannot create \(dir): \(error.localizedDescription)\n" + OwnershipAdvice.createVaultDirectory(mountPoint: mp, relativeDirectory: rel))
            }
            // The directory may pre-exist (created by the privileged step, by Finder, or by a previous
            // run). Creating it is not enough — it has to be *ours*, or every later write fails in a
            // place much harder to diagnose than here.
            if let problem = OwnershipAdvice.writabilityProblem(dir) {
                // Journalled because by this point a directory may exist that we created and are now
                // refusing to use; without a record it is an orphan nothing downstream will look at.
                //
                // `try?` and not `try`: a journal write that fails here must not replace the real
                // error, which is the one the user can act on. The trade is that if the journal is
                // itself unwritable the orphan goes unrecorded — exactly the thing the paragraph above
                // says must not happen. That is the lesser of the two, and it is stated rather than
                // implied. `_ =` because discarding the result is the decision, not an oversight.
                _ = try? journal.record(kind: .migration, state: .failed, summary: "vault directory unusable: \(problem.prefix(120))", paths: [dir])
                throw VaultError(problem)
            }
            // Without this Mac's identity a new sentinel could not tell its owner from any other Mac: refuse (ADR-0015).
            guard let me else { throw VaultError("This Mac could not be identified, so a vault folder cannot be claimed on a drive. Nothing was written.") }
            sentinel = VaultSentinel(
                volumeUUID: uuid, sentinelID: UUID().uuidString, createdAt: Date(), createdBy: XCodeVaultVersion.current, hostFingerprint: me)
            let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try Self.reassertIdentity(mp: mp, uuid: uuid, isMountPoint: isMountPoint, volumeUUID: volumeUUID)
            try VaultRegistry.createExclusively(try enc.encode(sentinel), at: sentinelPath)
        }
        let vv = VaultVolume(
            volumeUUID: uuid, volumeName: v.volumeName, lastMountPoint: mp, registeredAt: Date(), sentinelID: sentinel.sentinelID, relativeDirectory: rel)
        existing.append(vv)
        try Self.reassertIdentity(mp: mp, uuid: uuid, isMountPoint: isMountPoint, volumeUUID: volumeUUID)
        try save(existing)
        try journal.record(kind: .migration, state: .completed, summary: "registered vault volume \(v.volumeName) (\(uuid))", paths: [dir])
        return vv
    }

    /// A wedged mount's `statfs` does not return. Timeout refuses and writes nothing.
    private static func requireMountPoint(_ mp: String, isMountPoint: @escaping @Sendable (String) -> Bool, otherwise: String) throws {
        let mounted: Bool
        if mp.hasPrefix("/Volumes/") || BoundedIO.shouldBound(mp) {
            switch BoundedIO.probe(path: mp, timeout: BoundedIO.externalTimeout, { isMountPoint(mp) }) {
            case .timedOut: throw VaultError("\(mp) did not answer. Nothing was written.")
            case .value(let answer): mounted = answer
            }
        } else {
            mounted = isMountPoint(mp)
        }
        guard mounted else { throw VaultError(otherwise) }
    }

    /// Positive identity, immediately before a write. A timeout or a changed UUID writes nothing.
    private static func reassertIdentity(
        mp: String, uuid: String, isMountPoint: @escaping @Sendable (String) -> Bool, volumeUUID: @escaping @Sendable (String) -> String?
    ) throws {
        try requireMountPoint(
            mp, isMountPoint: isMountPoint,
            otherwise: "\(mp) is no longer a mount point — the volume was unmounted during registration. Nothing was written; re-run with it mounted.")
        let observed = try volumeUUIDOrThrow(mp, volumeUUID: volumeUUID)
        guard let nowUUID = observed else {
            throw VaultError(
                "Could not read the volume identity at \(mp) (permissions, or an I/O error) — refusing rather than guessing. Nothing was written.")
        }
        guard nowUUID.caseInsensitiveCompare(uuid) == .orderedSame else {
            throw VaultError(
                "\(mp) is now volume \(nowUUID), not \(uuid) — a different volume was mounted here during registration. Nothing was written.")
        }
    }

    private static func volumeUUIDOrThrow(_ mp: String, volumeUUID: @escaping @Sendable (String) -> String?) throws -> String? {
        if mp.hasPrefix("/Volumes/") || BoundedIO.shouldBound(mp) {
            switch BoundedIO.probe(path: mp, timeout: BoundedIO.externalTimeout, { volumeUUID(mp) }) {
            case .timedOut: throw VaultError("\(mp) did not answer. Nothing was written.")
            case .value(let uuid): return uuid
            }
        }
        return volumeUUID(mp)
    }

    /// Writes `data` at `path` only if nothing is there: a temporary file, then `link(2)`, which fails with `EEXIST` rather than
    /// replacing. Two Macs claiming the same folder at once, or a sentinel that appeared since it was looked for, lose cleanly.
    static func createExclusively(_ data: Data, at path: String) throws {
        let tmp = path + "." + UUID().uuidString + ".tmp"
        try data.write(to: URL(fileURLWithPath: tmp), options: [.withoutOverwriting])
        defer { unlink(tmp) }
        guard link(tmp, path) == 0 else {
            if errno == EEXIST {
                throw VaultError(
                    "\(path) appeared while it was being claimed — another Mac may have taken this folder. Nothing was overwritten; choose another folder name."
                )
            }
            throw VaultError("Cannot write \(path): \(String(cString: strerror(errno))).")
        }
    }

    public func forget(uuid: String) throws {
        var all = try volumes()
        all.removeAll { $0.volumeUUID == uuid }
        try save(all)
    }
}

/// Answers "is this really our volume, right now?" without trusting names or paths.
public struct VaultVerifier: Sendable {
    public let registry: VaultRegistry
    public let mountedVolumes: @Sendable () -> [Volume]
    /// Mount-point predicate; defaults to `ATTR_DIR_MOUNTSTATUS`. Injectable so tests can stand in a directory for a volume.
    public let isMountPoint: @Sendable (String) -> Bool
    /// The volume UUID the kernel reports for a path (`getattrlist`, no `diskutil`). Asked when `mountedVolumes` does not
    /// list the vault but something is mounted at its last path: `diskutil` can fail to read a mounted volume, and the
    /// verifier then called the vault's own volume "a different volume". `scripts/public-surface.sh` pins the default.
    public let volumeUUIDAt: @Sendable (String) -> String?
    /// The filesystem mounted at a path (`statfs`). With `volumeUUIDAt`: a snapshot of the vault's volume (its device
    /// carries `@`) or a read-only mount of it reports the same UUID, and must not pass as the vault (review, L4).
    public let filesystemAt: @Sendable (String) -> MountStatus.FilesystemInfo?
    /// The kernel's mount table (`getfsstat`). Searched by volume UUID when `mountedVolumes` does not list the vault and
    /// nothing is mounted at its last path: a vault mounted somewhere else and missed by `diskutil` read as not connected
    /// (#51). `scripts/public-surface.sh` pins the default.
    public let mountTable: @Sendable () -> [MountStatus.FilesystemInfo]
    /// Deadline for the sentinel `open`. Tests pass a short value; production uses the same 8s as `BoundedIO.externalTimeout`.
    let sentinelTimeout: TimeInterval
    public init(
        registry: VaultRegistry = VaultRegistry(), mountedVolumes: @escaping @Sendable () -> [Volume] = { (try? VolumeDiscovery.mountedVolumes()) ?? [] },
        isMountPoint: @escaping @Sendable (String) -> Bool = { MountStatus.isMountPoint($0) },
        volumeUUIDAt: @escaping @Sendable (String) -> String? = MountStatus.volumeUUID(at:),
        filesystemAt: @escaping @Sendable (String) -> MountStatus.FilesystemInfo? = MountStatus.filesystem(containing:),
        mountTable: @escaping @Sendable () -> [MountStatus.FilesystemInfo] = MountStatus.mountedFilesystems,
        sentinelTimeout: TimeInterval = 8
    ) {
        self.registry = registry; self.mountedVolumes = mountedVolumes; self.isMountPoint = isMountPoint; self.volumeUUIDAt = volumeUUIDAt
        self.filesystemAt = filesystemAt; self.mountTable = mountTable; self.sentinelTimeout = sentinelTimeout
    }

    enum SentinelRead: Sendable, Equatable {
        case sentinel(VaultSentinel)
        case missing
        case timedOut
    }

    public static func readSentinel(at vaultDir: String) -> VaultSentinel? {
        switch readSentinelOutcome(at: vaultDir) {
        case .sentinel(let sentinel): return sentinel
        case .missing, .timedOut: return nil
        }
    }

    /// `open` of a sentinel on a wedged volume does not return (measured 2026-12-20). A timeout is not "missing".
    static func readSentinelOutcome(at vaultDir: String, timeout: TimeInterval = BoundedIO.externalTimeout) -> SentinelRead {
        switch BoundedIO.run(timeout: timeout, { readSentinelUnbound(at: vaultDir) }) {
        case .timedOut: return .timedOut
        case .value(let sentinel):
            if let sentinel { return .sentinel(sentinel) }
            return .missing
        }
    }

    /// The unbounded read. Call only from a worker that is already inside `BoundedIO.run`, or from a path that is not
    /// on an external volume. A nested `readSentinel` would start a second deadline and collapse a timeout to nil.
    ///
    /// POSIX `open`, not `FileManager.contents`: Foundation returns nil immediately for a FIFO, while a wedged volume's
    /// `open` does not return (measured 2026-12-20). The timeout has to wrap the call that actually stalls.
    static func readSentinelUnbound(at vaultDir: String) -> VaultSentinel? {
        let path = vaultDir + "/" + VaultVolume.sentinelName
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &buf, buf.count)
            if n < 0 { return nil }
            if n == 0 { break }
            data.append(contentsOf: buf.prefix(n))
            if data.count > 1_000_000 { return nil }
        }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(VaultSentinel.self, from: data)
    }

    private func didNotAnswer(_ v: VaultVolume, at mp: String?) -> VaultVolumeCheck {
        VaultVolumeCheck(
            volume: v, state: .unreadable, currentMountPoint: mp, shadowBytes: nil,
            detail: "Volume \(v.volumeUUID) did not answer"
                + (mp.map { " at \($0)" } ?? "")
                + ". Refusing until it can be read.")
    }

    private func mountPointAnswer(_ path: String) -> Bool? {
        switch BoundedIO.probe(path: path, timeout: sentinelTimeout, { self.isMountPoint(path) }) {
        case .timedOut: return nil
        case .value(let answer): return answer
        }
    }

    public func check(_ v: VaultVolume) -> VaultVolumeCheck {
        let mounted = mountedVolumes()
        // 1. Is the volume (by UUID) mounted anywhere?
        if let live = mounted.first(where: { $0.volumeUUID == v.volumeUUID }), let mp = live.mountPoint {
            guard let mountedHere = mountPointAnswer(mp) else { return didNotAnswer(v, at: mp) }
            if mountedHere { return checkMounted(v, at: mp) }
        }
        // 2. Not listed. Is something mounted at our last path? Ask the kernel which volume it is: `diskutil` can fail to
        //    read a volume that is mounted (2026-10-18), and ours is then verified there like any other, by its sentinel.
        guard let lastIsMount = mountPointAnswer(v.lastMountPoint) else { return didNotAnswer(v, at: v.lastMountPoint) }
        if lastIsMount {
            let foundUUID: String?
            switch BoundedIO.probe(path: v.lastMountPoint, timeout: sentinelTimeout, { self.volumeUUIDAt(v.lastMountPoint) }) {
            case .timedOut: return didNotAnswer(v, at: v.lastMountPoint)
            case .value(let uuid): foundUUID = uuid
            }
            switch MountStatus.compareVolumeIdentity(recorded: v.volumeUUID, found: foundUUID) {
            case .matches:
                // The live volume itself, mounted there and writable: not a snapshot of it, nor a read-only mount.
                let fs: MountStatus.FilesystemInfo?
                switch BoundedIO.probe(path: v.lastMountPoint, timeout: sentinelTimeout, { self.filesystemAt(v.lastMountPoint) }) {
                case .timedOut: return didNotAnswer(v, at: v.lastMountPoint)
                case .value(let found): fs = found
                }
                guard let fs, fs.mountPoint == v.lastMountPoint, !fs.device.contains("@"), !fs.isReadOnly else {
                    return VaultVolumeCheck(
                        volume: v, state: .foreign, currentMountPoint: v.lastMountPoint, shadowBytes: nil,
                        detail: "What is mounted at \(v.lastMountPoint) reports this vault's UUID but is not the writable volume itself "
                            + "(a snapshot, a read-only mount, or it changed while being checked). Refusing.")
                }
                return checkMounted(v, at: v.lastMountPoint)
            case .differs:
                return VaultVolumeCheck(
                    volume: v, state: .foreign, currentMountPoint: v.lastMountPoint, shadowBytes: nil,
                    detail: "A different volume is mounted at \(v.lastMountPoint) (our UUID \(v.volumeUUID) is not mounted here).")
            case .unreadable:
                return VaultVolumeCheck(
                    volume: v, state: .foreign, currentMountPoint: v.lastMountPoint, shadowBytes: nil,
                    detail: "A volume is mounted at \(v.lastMountPoint) and its identity could not be read, so it cannot be told from this "
                        + "vault (\(v.volumeUUID)). Refusing until it can.")
            case .notRecorded:
                return VaultVolumeCheck(
                    volume: v, state: .foreign, currentMountPoint: v.lastMountPoint, shadowBytes: nil,
                    detail: "A volume is mounted at \(v.lastMountPoint), and the registry has no volume UUID for this vault to compare "
                        + "it with. Refusing.")
            }
        }
        // 3. Nothing at the last path. Look for the vault's UUID in the kernel's mount table: `diskutil` can miss a volume
        //    mounted somewhere else (#51), which then read as not connected.
        if let moved = checkMountedElsewhere(v) { return moved }
        return checkUnmounted(v)
    }

    /// The vault's volume found by UUID in the mount table, at a path other than its last one, under the same demands as
    /// at the last path: a mount point by `statfs`, the live volume (no `@` in the device: not a snapshot), writable, and
    /// then the sentinel. Since the path differs, the best this can return is `.movedMountPoint`, never `.verified`.
    /// `nil` when no mount qualifies. Snapshots, non-local mounts and file systems a vault cannot be on are not asked at
    /// all, so `getattrlist` never reaches a network, automounted or FUSE path; a read-only mount of it is refused as such.
    private func checkMountedElsewhere(_ v: VaultVolume) -> VaultVolumeCheck? {
        // An allowlist of the file systems a vault can be on, so a FUSE or other synthetic mount is never asked.
        let vaultFilesystems: Set<String> = ["apfs", "hfs", "exfat", "msdos"]
        var timedOut = false
        let ours = mountTable().filter { fs in
            guard fs.mountPoint != v.lastMountPoint && fs.isLocal && !fs.device.contains("@") && vaultFilesystems.contains(fs.typeName) else {
                return false
            }
            let foundUUID: String?
            switch BoundedIO.probe(path: fs.mountPoint, timeout: sentinelTimeout, { self.volumeUUIDAt(fs.mountPoint) }) {
            case .timedOut:
                timedOut = true
                return false
            case .value(let uuid):
                foundUUID = uuid
            }
            guard MountStatus.compareVolumeIdentity(recorded: v.volumeUUID, found: foundUUID) == .matches else { return false }
            guard let mounted = mountPointAnswer(fs.mountPoint) else {
                timedOut = true
                return false
            }
            return mounted
        }
        if timedOut {
            return didNotAnswer(v, at: nil)
        }
        let found = ours.filter { fs in
            guard !fs.isReadOnly else { return false }
            switch BoundedIO.probe(path: fs.mountPoint, timeout: sentinelTimeout, { self.filesystemAt(fs.mountPoint) }) {
            case .timedOut:
                timedOut = true
                return false
            case .value(let info):
                return info.map { $0.mountPoint == fs.mountPoint && !$0.device.contains("@") && !$0.isReadOnly } == true
            }
        }
        if timedOut {
            return didNotAnswer(v, at: nil)
        }
        guard let first = found.first else {
            // Mounted, but read-only: said as such, as at the last path, not "not connected" (review finding 2).
            guard let readOnly = ours.first(where: \.isReadOnly) else { return nil }
            return VaultVolumeCheck(
                volume: v, state: .foreign, currentMountPoint: readOnly.mountPoint, shadowBytes: nil,
                detail: "This vault's volume is mounted read-only at \(readOnly.mountPoint), so it cannot be used. Refusing.")
        }
        // One volume UUID mounted in two places cannot be told apart, so neither is taken for the vault.
        guard found.count == 1 else {
            return VaultVolumeCheck(
                volume: v, state: .foreign, currentMountPoint: nil, shadowBytes: nil,
                detail: "This vault's UUID (\(v.volumeUUID)) is mounted at more than one place (\(found.map(\.mountPoint).joined(separator: ", "))). "
                    + "Refusing until only one remains.")
        }
        return checkMounted(v, at: first.mountPoint)
    }

    /// Our volume, mounted at `mp`: the sentinel decides the rest.
    private func checkMounted(_ v: VaultVolume, at mp: String) -> VaultVolumeCheck {
        let sentinel: VaultSentinel
        switch VaultVerifier.readSentinelOutcome(at: v.vaultDirectory(atMountPoint: mp), timeout: sentinelTimeout) {
        case .timedOut:
            return VaultVolumeCheck(
                volume: v, state: .unreadable, currentMountPoint: mp, shadowBytes: nil,
                detail:
                    "Volume \(v.volumeUUID) is mounted at \(mp) but \(v.relativeDirectory)/\(VaultVolume.sentinelName) did not answer. "
                    + "Refusing until it can be read.")
        case .missing:
            return VaultVolumeCheck(
                volume: v, state: .sentinelMissing, currentMountPoint: mp, shadowBytes: nil,
                detail: "Volume \(v.volumeUUID) is mounted at \(mp) but \(v.relativeDirectory)/\(VaultVolume.sentinelName) is missing.")
        case .sentinel(let found):
            sentinel = found
        }
        guard sentinel.sentinelID == v.sentinelID, sentinel.volumeUUID == v.volumeUUID else {
            return VaultVolumeCheck(
                volume: v, state: .foreign, currentMountPoint: mp, shadowBytes: nil,
                detail: "Sentinel at \(mp) does not match the registry (expected \(v.sentinelID), found \(sentinel.sentinelID)).")
        }
        if mp != v.lastMountPoint {
            // Moved, and nothing mounted where it was: what is left at the old path may be shadow data — a folder left there
            // is the usual reason macOS mounts the drive as "Name 1" — and Xcode settings recorded earlier still point at it
            // (migration-safety review of #51's fix, finding 1). The same probe as when the volume is absent.
            // Written as if/else, not a negation (`MountAnswerTests`): a mount check that cannot answer reads as "not a mount
            // point" here, so the probe runs — the over-reporting direction.
            guard let lastIsMount = mountPointAnswer(v.lastMountPoint) else { return didNotAnswer(v, at: v.lastMountPoint) }
            if lastIsMount {
                // Another volume holds the old name; nothing of ours to probe there.
            } else if let shadow = shadowCheck(v) {
                return shadow
            }
            return VaultVolumeCheck(
                volume: v, state: .movedMountPoint, currentMountPoint: mp, shadowBytes: nil,
                detail: "Verified, but mounted at \(mp) instead of \(v.lastMountPoint). Absolute paths recorded earlier will not resolve.")
        }
        return VaultVolumeCheck(volume: v, state: .verified, currentMountPoint: mp, shadowBytes: nil, detail: "Mounted at \(mp); UUID and sentinel match.")
    }

    /// Not mounted, and nothing mounted at the last path.
    private func checkUnmounted(_ v: VaultVolume) -> VaultVolumeCheck {
        shadowCheck(v)
            ?? VaultVolumeCheck(
                volume: v, state: .absent, currentMountPoint: nil, shadowBytes: nil, detail: "Volume \(v.volumeName) (\(v.volumeUUID)) is not connected.")
    }

    /// `.ambiguous` when the last path is a local directory holding files, or one that could not be read in full; nil
    /// when nothing is there.
    private func shadowCheck(_ v: VaultVolume) -> VaultVolumeCheck? {
        // 4. Not mounted. Does the last path exist as a plain local directory with content? That is shadow data. A
        //    directory found there that could not be read in full is not known to be empty, so it is ambiguous too, not
        //    "not connected" (rule 6; migration-safety review, 2026-09-28), and what could be read is not given as its
        //    size. Not every "could not tell" reaches this branch: a path that cannot be looked up, a file and a symlink
        //    still read as absent (KNOWN-ISSUES-AT-PUBLICATION.md, "Fixed 2026-09-28: a folder the verifier could not read").
        let existsDir: Bool
        switch BoundedIO.fileExists(atPath: v.lastMountPoint, timeout: sentinelTimeout) {
        case .timedOut:
            return VaultVolumeCheck(
                volume: v, state: .ambiguous, currentMountPoint: nil, shadowBytes: nil,
                detail:
                    "\(v.lastMountPoint) did not answer, so shadow data written while the volume was absent cannot be ruled out. Refusing to proceed until it has been inspected."
            )
        case .value(let found):
            existsDir = found.exists && found.isDirectory
        }
        if existsDir {
            let usage: DiskUsage?
            switch BoundedIO.probe(path: v.lastMountPoint, timeout: sentinelTimeout, { DiskUsage.measure(v.lastMountPoint) }) {
            case .timedOut:
                return VaultVolumeCheck(
                    volume: v, state: .ambiguous, currentMountPoint: nil, shadowBytes: nil,
                    detail:
                        "\(v.lastMountPoint) did not answer, so shadow data written while the volume was absent cannot be ruled out. Refusing to proceed until it has been inspected."
                )
            case .value(let measured):
                usage = measured
            }
            let bytes = usage?.allocatedBytes ?? 0
            let files = usage?.fileCount ?? 0
            if let usage, usage.isLowerBound {
                let first = usage.unreadable.first.map { ", the first \($0)" } ?? ""
                let unread = "\(usage.unreadable.count) path(s) could not be read\(first)"
                let detail: String
                // Files seen are shadow data for certain; with nothing seen, there may be none. Either way no size.
                if files > 0 {
                    detail =
                        "\(v.lastMountPoint) exists as a local directory holding at least \(files) file(s), \(ByteCount.english(bytes)), written while the volume was absent (shadow data), and it could not be read in full (\(unread)), so it may hold more. Refusing to proceed until reconciled."
                } else {
                    detail =
                        "\(v.lastMountPoint) exists as a local directory that could not be read in full (\(unread)), so shadow data written while the volume was absent cannot be ruled out. Refusing to proceed until it has been inspected."
                }
                return VaultVolumeCheck(volume: v, state: .ambiguous, currentMountPoint: nil, shadowBytes: nil, detail: detail)
            }
            if files > 0 {
                return VaultVolumeCheck(
                    volume: v, state: .ambiguous, currentMountPoint: nil, shadowBytes: bytes,
                    detail:
                        "\(v.lastMountPoint) exists as a local directory containing \(files) file(s), \(ByteCount.english(bytes)) — written while the volume was absent (shadow data). Refusing to proceed until reconciled."
                )
            }
        }
        return nil
    }

    public func checkAll() throws -> [VaultVolumeCheck] { try registry.volumes().map(check) }

    /// Resolves a user-supplied vault reference (UUID, name, or mount point) to a usable, verified volume.
    public func resolveUsable(_ ref: String) throws -> (VaultVolume, String) {
        let all = try registry.volumes()
        guard let v = all.first(where: { $0.volumeUUID == ref || $0.volumeName == ref || $0.lastMountPoint == ref }) else {
            throw VaultError("No registered vault volume matches '\(ref)'. Register one with `vault init <mount point>`.")
        }
        let c = check(v)
        guard c.isUsable, let mp = c.currentMountPoint else { throw VaultError("Vault volume \(v.volumeName) is \(c.state.rawValue): \(c.detail)") }
        return (v, v.vaultDirectory(atMountPoint: mp))
    }
}

/// The journal record `VaultRegistry.register` leaves when it cannot create the default vault folder for
/// lack of permission, which `Doctor.checkUncreatableVaultDirectories` reads back. Writer and reader take
/// the keys from here so they cannot disagree about them.
///
/// A lone `.failed` record, like the writability refusal's: nothing was started, so there is nothing for
/// `interrupted()` to report, and with no `.planned` line `leftoverPartialCopies()` does not match it either.
enum VaultDirectoryRefusal {
    static let reasonKey = "reason"
    static let reason = "vaultDirectoryNotCreatable"
    static let volumeUUIDKey = "volumeUUID"

    static func matches(_ e: JournalEntry) -> Bool {
        e.kind == .migration && e.state == .failed && e.detail[reasonKey] == reason
    }

    /// Whether `createDirectory` failed for lack of permission — the failure the helper's verb is meant for.
    /// `EPERM` is included, and on `mkdir` it can also be macOS privacy protection (H15); whether the daemon
    /// is subject to that there is unmeasured (#30). A read-only volume, a full disk or a name collision is
    /// not a permission refusal, and must not be offered the verb.
    static func isPermissionRefusal(_ error: Error) -> Bool {
        let e = error as NSError
        if e.domain == NSCocoaErrorDomain, e.code == CocoaError.fileWriteNoPermission.rawValue { return true }
        if e.domain == NSPOSIXErrorDomain, e.code == Int(EACCES) || e.code == Int(EPERM) { return true }
        if let underlying = e.userInfo[NSUnderlyingErrorKey] as? Error { return isPermissionRefusal(underlying) }
        return false
    }

    /// What `lstat` says about the vault folder. `absent` is `ENOENT` and nothing else: a folder that cannot
    /// be looked at (`EACCES`, `EIO`) may exist, and the finding must not offer to create one that does.
    enum FolderState { case absent, present, unknown }

    static func folderState(_ path: String) -> FolderState {
        switch BoundedIO.probe(
            path: path, timeout: BoundedIO.externalTimeout,
            { () -> FolderState in
                var st = stat()
                if lstat(path, &st) == 0 { return .present }
                return errno == ENOENT ? .absent : .unknown
            })
        {
        case .timedOut: return .unknown
        case .value(let state): return state
        }
    }

    /// The shape `HelperService.createVaultDirectory` accepts: a drive mounted directly under `/Volumes`, and
    /// a UUID it can parse. It mirrors the helper's own guard, which this module cannot see;
    /// `HelperContractTests` holds the helper's source to the same expression. Elsewhere the helper refuses,
    /// so the action is not offered there (ADR-0007: a button that cannot work is never shown).
    static func helperAccepts(mountPoint mp: String, volumeUUID: String) -> Bool {
        mp.hasPrefix("/Volumes/") && mp.split(separator: "/").count == 2 && UUID(uuidString: volumeUUID) != nil
    }
}
