import Foundation

public struct Finding: Sendable, Codable, Equatable, Identifiable {
    public enum Severity: String, Sendable, Codable, Comparable {
        case info, warning, error, critical
        public static func < (a: Severity, b: Severity) -> Bool { a.rank < b.rank }
        private var rank: Int {
            switch self {
            case .info: 0;
            case .warning: 1;
            case .error: 2;
            case .critical: 3
            }
        }
    }
    public var id: String
    public var severity: Severity
    public var title: String
    public var detail: String
    public var path: String?
    /// What the user (or a future `doctor --fix`) would do. Doctor never executes it.
    public var remediation: String?
    public var evidence: String?
    /// A privileged step a client may offer as a button once the helper can run (spec §2). `remediation` stays
    /// the text fallback and is always set when this is. Doctor never executes it. `nil` on every finding but
    /// `vault-dir:<uuid>`.
    public var action: PrivilegedAction? = nil
    /// The finding's size, when it is about bytes on disk (R4: the Health card shows it). `detail` still says it in
    /// words for the CLI; this is the number. Nil on every finding that is not a measured total.
    public var bytes: UInt64? = nil
    /// The finding's long text in parts, for a client that folds it (R4, Health's "Details"): `detail` is unchanged
    /// and remains the whole text the CLI prints. Nil where `detail` is one piece.
    public var parts: Parts? = nil

    /// `detail` split into what it is made of. English, like `detail` (S2: Core prose is never translated).
    public struct Parts: Sendable, Codable, Equatable {
        /// The explanation alone, without the lines or the note.
        public var explanation: String
        /// One line per item the finding totals (a device, by its UDID), largest first.
        public var lines: [Line]
        /// Why `clean` does not offer it, when it does not.
        public var notOfferedByClean: String?

        public init(explanation: String, lines: [Line], notOfferedByClean: String?) {
            self.explanation = explanation
            self.lines = lines
            self.notOfferedByClean = notOfferedByClean
        }
    }

    public struct Line: Sendable, Codable, Equatable {
        public var label: String
        public var bytes: UInt64

        public init(label: String, bytes: UInt64) {
            self.label = label
            self.bytes = bytes
        }
    }
}

/// Read-only diagnostics per docs/product/UX_AND_CLI.md §Doctor. Proposes; never executes.
public struct Doctor: Sendable {
    public var home: String
    public var runner: CommandRunning
    /// Injectable like `home`, and for the same reason: without it the rule that reads this tree can
    /// only ever be exercised against whatever the machine happens to hold, and its wiring into
    /// `diagnose` cannot be tested at all.
    public var dyldCacheRoot: String
    /// Read-only here. `checkUnavailableDevices` needs it to tell "this runtime is gone for good"
    /// apart from "XCodeVault offloaded this runtime and the installer is still on the vault", which
    /// is the difference between advice that frees space and advice that destroys the user's devices.
    public var journal: Journal
    /// The volume identity of the filesystem holding a path.
    ///
    /// Injected for the reason `MigrationEngine.volumeUUIDAt` is, and the same spelling is used on
    /// purpose: the question "is the file now at this path on the volume that was verified?" (#26)
    /// cannot be staged from a unit test without two real drives and root. A test's two volumes are
    /// the same `/tmp`, and the real lookup correctly says so.
    ///
    /// **The residual, stated rather than discovered later:** flipping the *production default*
    /// below to something that always matches would disable the identity check with the whole suite
    /// green, because the tests supply their own. That is the failure mode issue #13 documented for
    /// the mount-point seams, and the answer there — use a real primitive instead — is not available
    /// here. This one is held by review.
    /// `let`, not `var`: a mutable seam on a shipped type is a second way to disable the check —
    /// any caller could assign `{ _ in nil }` (refuse everything) or a matching stub (disable the
    /// identity comparison) with the whole suite green. Set once, through `init`.
    ///
    /// The argument indicted its own sibling, which is why this comment used to name
    /// `MigrationEngine.volumeUUIDAt` as still being a `public var`. It was converted under issue
    /// #27, with the migration-safety review that change needed. The rest of that struct's seams
    /// are still mutable and are tracked as issue #31 — `verifier` in particular is a larger lever
    /// than either of these two.
    public let volumeUUIDAt: @Sendable (String) -> String?
    /// `/Volumes` in production. Tests point this at a temp directory so a hung listing can be staged.
    public let volumesDirectory: String
    public init(
        home: String = NSHomeDirectory(), runner: CommandRunning = ProcessCommandRunner(),
        dyldCacheRoot: String = "/Library/Developer/CoreSimulator/Caches/dyld", journal: Journal? = nil,
        volumeUUIDAt: @escaping @Sendable (String) -> String? = { MountStatus.volumeUUID(at: $0) },
        volumesDirectory: String = "/Volumes"
    ) {
        self.home = home
        self.runner = runner
        self.dyldCacheRoot = dyldCacheRoot
        self.volumeUUIDAt = volumeUUIDAt
        self.volumesDirectory = volumesDirectory
        // Derived from `home`, not from `Journal.defaultURL`. The default reads `NSHomeDirectory()`
        // directly, so a test that injected `home` still got this machine's real journal — the
        // injection looked complete and was not, which is how a test can pass against production data.
        self.journal = journal ?? Journal(url: URL(fileURLWithPath: home).appendingPathComponent("Library/Application Support/XCodeVault/journal.jsonl"))
    }

    public func diagnose(report: ScanReport) -> [Finding] {
        var f: [Finding] = []
        f += checkVolumesRead(report: report)
        // Computed once and shared: the shadow-root rule escalates when a live redirect is also
        // present, because that is the case where two device sets can take writes at the same time.
        let forbidden = checkForbiddenSymlinks()
        f += forbidden
        f += checkBrokenSymlinks()
        f += checkShadowCoreSimulatorRoots(volumes: report.volumes, forbiddenSymlinks: forbidden)
        f += checkPriorToolLeftovers(volumes: report.volumes)
        f += checkFreeSpace(host: report.host)
        f += checkRuntimeRegistry(runtimes: report.runtimes)
        f += checkStrandedInbox()
        f += checkOrphanedAssets(runtimes: report.runtimes)
        f += checkOrphanedDyldCaches(runtimes: report.runtimes, host: report.host, devices: report.devices, warnings: report.warnings)
        f += checkUnavailableDevices(devices: report.devices)
        f += checkPerDeviceRegenerables(items: report.items)
        f += checkDerivedDataLocation(volumes: report.volumes)
        f += checkXcodeSelect(xcodes: report.xcodes)
        f += checkOS(host: report.host)
        return f.sorted { ($0.severity > $1.severity) || ($0.severity == $1.severity && $0.id < $1.id) }
    }

    // MARK: rules

    /// The volume checks below walk `report.volumes`; a volume `diskutil` could not read is not in it, so they said
    /// nothing about it — silence that read as "no problem" (review of PR #51, M2). A list that failed is an error, as
    /// `vault-registry-unreadable` is: no external volume was checked, so `doctor` must not exit 0. A few unreadable
    /// volumes are a warning: partial, and usually gone on the next run, like `shadow-coresimulator-unscannable`.
    func checkVolumesRead(report: ScanReport) -> [Finding] {
        if !report.volumesListed {
            return [
                Finding(
                    id: "volumes-unreadable", severity: .error, title: "The volume list could not be read",
                    detail: "diskutil list failed, so no volume was checked: shadow data, prior-tool leftovers and vault locations "
                        + "on external volumes are unknown, not absent.",
                    path: nil, remediation: "Re-run doctor. Do not treat this run as a clean result for external volumes.",
                    evidence: "VolumeDiscovery.enumerate: a list that does not parse is an error, not \"no volumes\"")
            ]
        }
        guard !report.unreadableVolumeIDs.isEmpty else { return [] }
        let ids = report.unreadableVolumeIDs.joined(separator: ", ")
        return [
            Finding(
                id: "volumes-unreadable", severity: .warning,
                title: "diskutil could not read \(report.unreadableVolumeIDs.count) volume(s)",
                detail: "\(ids): listed by diskutil, but its info could not be read even on a second try. They may be mounted; "
                    + "the checks for shadow data, prior-tool leftovers and vault locations did not see them.",
                path: nil, remediation: "Re-run doctor in a moment. If one stays unreadable, check it in Disk Utility.",
                evidence: "VolumeEnumeration.unreadable: unknown, never absent")
        ]
    }

    func checkForbiddenSymlinks() -> [Finding] {
        var out: [Finding] = []
        for t in CatalogRules.neverSymlink {
            let p = t.expandingTilde(home: home)
            let mode: mode_t?
            if Scanner.ioNeedsBound(p) || Scanner.ioNeedsBound(home + "/Library/Developer") {
                switch BoundedIO.lstatMode(atPath: p, timeout: BoundedIO.externalTimeout) {
                case .timedOut:
                    out.append(
                        Finding(
                            id: "forbidden-symlink-unreadable:\(t)", severity: .error,
                            title: "Could not check whether \(t) is a symlink",
                            detail: "\(p) did not answer. Whether this forbidden redirect is in place is unknown, not absent.",
                            path: p, remediation: "Reconnect the volume or wait until it answers, then re-run doctor.",
                            evidence: "NON_GOALS_AND_SAFETY.md rule 6"))
                    continue
                case .value(let found):
                    mode = found
                }
            } else {
                var st = stat()
                mode = lstat(p, &st) == 0 ? st.st_mode : nil
            }
            guard let mode, (mode & S_IFMT) == S_IFLNK else { continue }
            let target: String
            if Scanner.ioNeedsBound(p) || Scanner.ioNeedsBound(home + "/Library/Developer") {
                switch BoundedIO.probe(
                    path: p, timeout: BoundedIO.externalTimeout,
                    { (try? FileManager.default.destinationOfSymbolicLink(atPath: p)) ?? "?" })
                {
                case .timedOut:
                    out.append(
                        Finding(
                            id: "forbidden-symlink-unreadable:\(t)", severity: .error,
                            title: "Could not check whether \(t) is a symlink",
                            detail: "\(p) did not answer. Whether this forbidden redirect is in place is unknown, not absent.",
                            path: p, remediation: "Reconnect the volume or wait until it answers, then re-run doctor.",
                            evidence: "NON_GOALS_AND_SAFETY.md rule 6"))
                    continue
                case .value(let found):
                    target = found
                }
            } else {
                target = (try? FileManager.default.destinationOfSymbolicLink(atPath: p)) ?? "?"
            }
            let why: String
            switch t {
            case "~/Library/Developer": why = "Breaks Xcode 15+ physical-device DDI discovery (FB12363725)."
            case "~/Library/Developer/CoreSimulator":
                // Wording corrected after E9 (2026-09-08): we could NOT reproduce the Files-app
                // breakage on macOS 26.6.2 / Xcode 26.5, so stating it as fact would be wrong.
                // The path stays forbidden — the reason is "unverified and known to leave shadow
                // data", not "proven to break".
                why =
                    "Unsupported redirect (this is what mac-ssd-rescue creates). CoreSimulator caches the resolved target, so this layout leaves shadow "
                    + "device sets behind. An Aug 2025 report also describes the Simulator's Files app losing share/save/create-folder on this "
                    + "configuration; we could not reproduce that on macOS 26.6.2 / Xcode 26.5, so treat it as unverified rather than safe."
            case "~/Library/Developer/DeveloperDiskImages": why = "Must be a real directory for device support to work (FB12363725)."
            default: why = "This path must never be redirected wholesale."
            }
            out.append(
                Finding(
                    id: "forbidden-symlink:\(t)", severity: .critical, title: "\(t) is a symlink → \(target)",
                    detail: why + " This configuration was not created by XCodeVault (it is exactly what mac-ssd-rescue creates).",
                    path: p,
                    remediation:
                        "Move the data back to \(p) as a real directory (copy with `ditto`, verify, then replace the symlink). XCodeVault will offer a "
                        + "verified restore in a later milestone.",
                    evidence: "docs/research/FINDINGS-2026-09-05.md §F3"))
        }
        return out
    }

    func checkBrokenSymlinks() -> [Finding] {
        let root = home + "/Library/Developer"
        if Scanner.ioNeedsBound(root) {
            switch BoundedIO.probe(path: root, timeout: BoundedIO.externalTimeout, { self.checkBrokenSymlinksUnbound() }) {
            case .timedOut:
                return [
                    Finding(
                        id: "broken-symlink-unscannable", severity: .error, title: "Could not scan ~/Library/Developer for broken symlinks",
                        detail: "\(root) did not answer. This rule reports nothing about that tree — treat it as unknown, not as clean.",
                        path: root, remediation: "Reconnect the volume or wait until it answers, then re-run doctor.",
                        evidence: "NON_GOALS_AND_SAFETY.md rule 6")
                ]
            case .value(let findings):
                return findings
            }
        }
        return checkBrokenSymlinksUnbound()
    }

    private func checkBrokenSymlinksUnbound() -> [Finding] {
        var out: [Finding] = []
        let root = home + "/Library/Developer"
        guard let e = FileManager.default.enumerator(atPath: root) else { return out }
        var depth = 0
        while let rel = e.nextObject() as? String {
            depth = rel.split(separator: "/").count
            if depth > 3 { e.skipDescendants(); continue }
            let p = root + "/" + rel
            var st = stat()
            guard lstat(p, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK else { continue }
            let target = (try? FileManager.default.destinationOfSymbolicLink(atPath: p)) ?? "?"
            let resolved = target.hasPrefix("/") ? target : (p as NSString).deletingLastPathComponent + "/" + target
            let targetExists: Bool
            if Scanner.ioNeedsBound(resolved) {
                switch BoundedIO.fileExists(atPath: resolved, timeout: BoundedIO.externalTimeout) {
                case .timedOut:
                    out.append(
                        Finding(
                            id: "broken-symlink-unreadable:\(rel)", severity: .error, title: "Symlink target did not answer",
                            detail: "\(p) → \(target). Whether the target exists is unknown, not missing.",
                            path: p, remediation: "Reconnect the volume or wait until it answers, then re-run doctor.",
                            evidence: "NON_GOALS_AND_SAFETY.md rule 6"))
                    continue
                case .value(let found):
                    targetExists = found.exists
                }
            } else {
                targetExists = FileManager.default.fileExists(atPath: resolved)
            }
            if !targetExists {
                out.append(
                    Finding(
                        id: "broken-symlink:\(rel)", severity: .error, title: "Broken symlink under ~/Library/Developer",
                        detail: "\(p) → \(target) (target missing). Typical of a relocation tool whose destination volume is not mounted.",
                        path: p,
                        remediation:
                            "Reconnect the destination volume, or restore the directory. Do not let Xcode recreate it as a local directory first — that "
                            + "creates shadow data.",
                        evidence: "docs/process/PRIOR_ART.md"))
            } else if target.hasPrefix("/Volumes/") {
                out.append(
                    Finding(
                        id: "external-symlink:\(rel)", severity: .warning, title: "Symlink into /Volumes under ~/Library/Developer",
                        detail:
                            "\(p) → \(target). Absolute symlinks into /Volumes break when the volume mounts under a different name (e.g. 'Name 1') or is "
                            + "absent.",
                        path: p, remediation: "Prefer XCodeVault's UUID-identified strategies; keep the volume connected until migrated.",
                        evidence: "docs/architecture/MIGRATION_ENGINE.md"))
            }
        }
        return out
    }

    /// A CoreSimulator device-set root sitting outside `~/Library/Developer/CoreSimulator`.
    ///
    /// This is the rule-6 shadow/duplicate failure mode, and it does not need an external volume
    /// to happen: E9 (2026-09-08) produced one on the internal disk alone. CoreSimulator caches
    /// the *resolved* target path while a symlink is in place — `simctl get_app_container`
    /// returns the resolved path, not the symlinked one — so after the symlink is removed, a
    /// restarted `CoreSimulatorService` can recreate the device-set skeleton at the old target
    /// and keep writing there.
    ///
    /// Scope is deliberately bounded and differs per root: the home directory is scanned one
    /// level deep (going deeper would walk every project directory on every `doctor` run), while
    /// external volumes and disk images are scanned two levels deep, because the layout that
    /// actually occurs in the wild puts the device set one level down —
    /// `/Volumes/<disk>/mac-ssd-rescue/CoreSimulator`. Matching is by name, so an arbitrarily
    /// named shadow root buried elsewhere is still missed; catching those would need a full
    /// filesystem walk, which `doctor` must stay cheap enough to avoid.
    ///
    /// Known false negatives, deliberately accepted:
    /// - A **symlink** whose target is a shadow set (e.g. `~/CoreSimulator-backup` → a real set)
    ///   is skipped here, and is *not* picked up elsewhere either: `checkForbiddenSymlinks` only
    ///   walks `CatalogRules.neverSymlink` and `checkBrokenSymlinks` only walks
    ///   `~/Library/Developer`. This is a genuine gap, not a delegation.
    /// - `/Volumes` is not itself a scanned root, so a set on a volume that `diskutil` does not
    ///   enumerate — network mounts, or any volume whose `mountPoint` is nil — is invisible.
    /// - The rule cannot tell a live set from a stale duplicate or a deliberate cold backup.
    ///   That is why severity stops at `.error` unless a live redirect is also present.
    /// - An *unreadable* hidden directory on a volume is passed over without a finding, so a set
    ///   underneath one is missed. Readable hidden directories are still scanned.
    /// - The depth cap of 2 means a set in the volume's Trash —
    ///   `/Volumes/X/.Trashes/<uid>/CoreSimulator`, at depth 3 — is invisible. This one is not a
    ///   deliberate stash: it is where a set lands when a user follows this rule's own
    ///   `.holdsDevices` advice and removes the duplicate through Finder. The bytes are still on
    ///   the disk and `doctor` will report clean. Worth fixing when the depth cap is revisited.
    /// - The home scan is depth 1, so the same prior-tool layout pointed at an internal path
    ///   (`~/mac-ssd-rescue/CoreSimulator`) is missed while the identical layout on a volume is
    ///   caught. Deliberate asymmetry: descending the home directory would walk every project.
    func checkShadowCoreSimulatorRoots(volumes: [Volume], forbiddenSymlinks: [Finding] = []) -> [Finding] {
        let fm = FileManager.default
        let resolved: @Sendable (String) -> String = { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        let canonical = home + "/Library/Developer/CoreSimulator"
        let resolvedCanonical: String
        switch BoundedIO.probe(path: canonical, timeout: BoundedIO.externalTimeout, { resolved(canonical) }) {
        case .timedOut: resolvedCanonical = canonical
        case .value(let path): resolvedCanonical = path
        }
        var roots: [(path: String, scope: String, display: String, depth: Int)] = [(home, "home", "your home directory", 1)]
        for v in volumes where v.isExternal || v.isDiskImage {
            guard let mp = v.mountPoint else { continue }
            roots.append((mp, v.id, v.volumeName, 2))
        }

        // A live redirect means the canonical path and the shadow set can both be taking writes
        // right now, which is worse than any single stale copy. Computed once for all roots.
        //
        // Note for anyone tempted to "fix" the resolved-path guard below so this fires for
        // mac-ssd-rescue: it deliberately does not. When `~/Library/Developer` is symlinked onto
        // an external volume, the redirect *target* resolves to the canonical path and is
        // excluded here on purpose — that layout is already reported by `checkForbiddenSymlinks`
        // (`.critical`) and `checkPriorToolLeftovers`. Escalating it here too would double-report
        // the same configuration.
        let liveRedirect = forbiddenSymlinks.contains {
            $0.id == "forbidden-symlink:~/Library/Developer/CoreSimulator" || $0.id == "forbidden-symlink:~/Library/Developer"
        }

        var out: [Finding] = []
        enum DirList { case names([String]), unreadable, timedOut }
        for root in roots {
            // Relative paths of everything to consider, at the depth this root allows.
            // A root we cannot enumerate is reported rather than skipped: silence is precisely
            // the failure mode this rule exists to prevent, and a volume that vanished between
            // the scan and now is a disconnect event, not a clean bill of health.
            //
            // External volumes and disk images are listed with a deadline: `open` of a wedged USB
            // mount does not return (measured 2026-12-20 on this Mac's `XCodeVault` volume), and
            // `report`/`doctor` must not wait with it. Home stays unbounded: it is the boot volume.
            let bound = root.scope != "home"
            var wedged = false
            func listing(_ path: String) -> DirList {
                if wedged { return .timedOut }
                if bound {
                    switch BoundedIO.contentsOfDirectory(atPath: path, timeout: BoundedIO.externalTimeout, fileManager: fm) {
                    case .timedOut:
                        // One wedged `open` must not cost the timeout again for every child of this volume.
                        wedged = true
                        return .timedOut
                    case .value(nil):
                        return .unreadable
                    case .value(let names?):
                        return .names(names)
                    }
                }
                if let names = try? fm.contentsOfDirectory(atPath: path) { return .names(names) }
                return .unreadable
            }
            func isDirectory(_ path: String) -> Bool? {
                if wedged { return nil }
                if bound {
                    switch BoundedIO.fileExists(atPath: path, timeout: BoundedIO.externalTimeout, fileManager: fm) {
                    case .timedOut:
                        wedged = true
                        return nil
                    case .value(let found):
                        return found.exists && found.isDirectory
                    }
                }
                var isDir: ObjCBool = false
                return fm.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
            }
            func resolvedBound(_ p: String) -> String? {
                if !bound { return resolved(p) }
                if wedged { return nil }
                switch BoundedIO.run(timeout: BoundedIO.externalTimeout, { resolved(p) }) {
                case .timedOut:
                    wedged = true
                    return nil
                case .value(let path):
                    return path
                }
            }
            func lstatMode(_ path: String) -> mode_t?? {
                // `.some(nil)` = lstat failed; `nil` = timeout; `.some(mode)` = answered.
                if wedged { return nil }
                if bound {
                    switch BoundedIO.lstatMode(atPath: path, timeout: BoundedIO.externalTimeout) {
                    case .timedOut:
                        wedged = true
                        return nil
                    case .value(let mode):
                        return .some(mode)
                    }
                }
                var st = stat()
                guard lstat(path, &st) == 0 else { return .some(nil) }
                return .some(st.st_mode)
            }
            var reportedTimeout = false
            func volumeTimedOut() {
                guard !reportedTimeout else { return }
                reportedTimeout = true
                out.append(
                    Finding(
                        id: "shadow-coresimulator-unscannable:\(root.scope)", severity: .error,
                        title: "Could not scan \(root.display) for stray CoreSimulator device sets",
                        detail:
                            "\(root.path) did not answer. This rule reports nothing about that location — treat it as unknown, not as clean. "
                            + "Remaining paths on that volume were not checked.",
                        path: root.path,
                        remediation:
                            "Re-run `xcodevaultctl doctor` with the volume mounted and answering. If it stays wedged, inspect it manually before assuming "
                            + "no shadow data is there.",
                        evidence: "docs/architecture/COMPATIBILITY_MATRIX.md (E9, 2026-09-08); NON_GOALS_AND_SAFETY.md rule 6"))
            }
            let topLevel: [String]
            switch listing(root.path) {
            case .timedOut:
                volumeTimedOut()
                continue
            case .unreadable:
                out.append(
                    Finding(
                        id: "shadow-coresimulator-unscannable:\(root.scope)", severity: .warning,
                        title: "Could not scan \(root.display) for stray CoreSimulator device sets",
                        detail:
                            "\(root.path) could not be enumerated (permissions). This rule reports nothing about that location — treat it as unknown, not as "
                            + "clean. Note it does NOT catch a volume that merely went away: an unmounted mount point that is still a readable empty "
                            + "directory enumerates fine and produces no finding at all.",
                        path: root.path,
                        remediation:
                            "Re-run `xcodevaultctl doctor` with the volume mounted and readable. If it stays unreadable, inspect it manually before assuming "
                            + "no shadow data is there.",
                        evidence: "docs/architecture/COMPATIBILITY_MATRIX.md (E9, 2026-09-08); NON_GOALS_AND_SAFETY.md rule 6"))
                continue
            case .names(let names):
                topLevel = names
            }
            var relatives = topLevel.sorted()
            if root.depth >= 2 {
                // Hidden directories ARE descended into. The noise problem they caused is about
                // *reporting*, not scanning: every external volume carries root-owned macOS
                // metadata stores (`.Spotlight-V100`, `.DocumentRevisions-V100`, `.TemporaryItems`,
                // `.Trashes`, `.fseventsd`, …) that this process cannot read, and announcing each
                // as "could not scan" every run is unactionable noise. Suppressing the finding
                // rather than the readdir costs one extra listing per hidden top-level directory
                // and keeps coverage of the readable ones — a set at `/Volumes/X/.stash/…` is
                // still found. A deny-list of known stores was rejected: that set is not closed,
                // so every macOS release would be a latent noise regression discovered on a
                // user's machine.
                //
                // A timeout is not a permission skip: a hidden directory that does not answer
                // means the volume is wedged, and the rest of that volume is unknown.
                var stopped = false
                for parent in relatives {
                    guard let directory = isDirectory(root.path + "/" + parent) else {
                        volumeTimedOut()
                        stopped = true
                        break
                    }
                    guard directory else { continue }
                    // Same principle as the root guard above: an unreadable intermediate directory
                    // would otherwise swallow a whole device set one level below it and report
                    // nothing at all, which is the silence this rule exists to prevent.
                    switch listing(root.path + "/" + parent) {
                    case .timedOut:
                        volumeTimedOut()
                        stopped = true
                    case .unreadable:
                        // An unreadable *hidden* directory is almost certainly a macOS metadata
                        // store this process was never meant to read. Reporting it teaches the
                        // user to ignore this rule's findings, which is worse than the coverage
                        // it buys.
                        if parent.hasPrefix(".") { continue }
                        out.append(
                            Finding(
                                id: "shadow-coresimulator-unscannable:\(root.scope):\(parent)", severity: .warning,
                                title: "Could not scan \(parent) on \(root.display) for stray CoreSimulator device sets",
                                detail:
                                    "\(root.path)/\(parent) could not be enumerated (permissions). Anything below it — including a whole CoreSimulator device "
                                    + "set — is invisible to this check. Treat it as unknown, not as clean.",
                                path: root.path + "/" + parent,
                                remediation:
                                    "Inspect it as a user who can read it before assuming no shadow data is there, then re-run `xcodevaultctl doctor`.",
                                evidence: "docs/architecture/COMPATIBILITY_MATRIX.md (E9, 2026-09-08); NON_GOALS_AND_SAFETY.md rule 6"))
                    case .names(let children):
                        relatives.append(contentsOf: children.sorted().map { parent + "/" + $0 })
                    }
                    if stopped { break }
                }
                if stopped { continue }
            }
            var candidateTimedOut = false
            for name in relatives where (name as NSString).lastPathComponent.lowercased().contains("coresimulator") {
                let candidate = root.path + "/" + name
                // Compare *resolved* paths, not strings: a volume or an aliased parent in the
                // chain (e.g. a root containing `dev -> ~/Library/Developer`) otherwise makes the
                // real device set report itself as its own shadow, which would tell the user
                // their live data is a duplicate.
                guard let resolvedCandidate = resolvedBound(candidate) else {
                    volumeTimedOut()
                    candidateTimedOut = true
                    break
                }
                guard resolvedCandidate != resolvedCanonical else { continue }
                // Only real directories. A symlink at this name is a different problem and is
                // already covered by checkForbiddenSymlinks / checkBrokenSymlinks.
                guard let candidateMode = lstatMode(candidate) else {
                    volumeTimedOut()
                    candidateTimedOut = true
                    break
                }
                guard let candidateMode, (candidateMode & S_IFMT) == S_IFDIR else { continue }
                // The `Devices` subdirectory is what makes this CoreSimulator-shaped rather than
                // an unrelated folder that happens to be named after it. `lstat`, not
                // `fileExists`: the latter follows symlinks, and a symlinked `Devices` pointing at
                // an empty directory would otherwise be classified as removable residue — while
                // the `rmdir` that advice names returns ENOTDIR on a symlink.
                guard let devicesMode = lstatMode(candidate + "/Devices") else {
                    volumeTimedOut()
                    candidateTimedOut = true
                    break
                }
                guard let devicesMode, (devicesMode & S_IFMT) == S_IFDIR else { continue }

                // A failed listing must NEVER be read as "empty". `try?` here would turn an
                // EPERM/EACCES on a root-owned set (external volume with owners enabled, or a
                // TCC-protected path) into an empty array, i.e. report real shadow data as
                // harmless residue and offer to delete it. Keep the distinction.
                let deviceList = listing(candidate + "/Devices")
                let rootList = listing(candidate)
                if case .timedOut = deviceList {
                    volumeTimedOut()
                    candidateTimedOut = true
                    break
                }
                if case .timedOut = rootList {
                    volumeTimedOut()
                    candidateTimedOut = true
                    break
                }
                let deviceEntries: [String]? = {
                    if case .names(let names) = deviceList { return names }
                    return nil
                }()
                let rootEntries: [String]? = {
                    if case .names(let names) = rootList { return names }
                    return nil
                }()
                // Device directories are UUID-named (36 chars, hyphenated). Dotfiles are skipped
                // so a stray .DS_Store never reads as "this holds devices".
                let udids = (deviceEntries ?? []).filter { $0.count == 36 && $0.contains("-") && !$0.hasPrefix(".") }
                let hasDeviceSet = (deviceEntries ?? []).contains("device_set.plist")
                // Residue is only residue when the whole root is nothing but a genuinely empty
                // `Devices`. Two separate traps here:
                //  - a root whose `Devices` is empty but which still holds `Caches` (the dyld
                //    cache alone is multi-GB), `Temp`, `Runtimes`… is not removable;
                //  - `Devices` itself may hold entries that are not UUID-shaped — a restored
                //    device under a hand-given name, or just a `.DS_Store` from a Finder visit,
                //    which is the likely state of any set on a drive somebody has browsed.
                // Both are checked on the *unfiltered* listings, because `rmdir` refuses over a
                // `.DS_Store` too: the advice must not promise what the tool cannot deliver.
                // Dot entries are NOT filtered out here. `rootIsOnlyDevices` below counts them and
                // `rmdir` refuses over them, so a message that drops them would say "not empty
                // either — ." and name nothing. That is not hypothetical: a real CoreSimulator
                // root carries `.metadata_never_index`, so the recreated skeleton this rule exists
                // to catch lands in exactly that state. Naming nothing sends the user to Finder,
                // which hides dotfiles, to conclude the tool is wrong and reach for `rm -rf`.
                let siblings = (rootEntries ?? []).filter { $0 != "Devices" }
                let rootIsOnlyDevices = (rootEntries ?? []).allSatisfy { $0 == "Devices" }
                let devicesIsTrulyEmpty = (deviceEntries ?? []).isEmpty

                enum Shape { case unreadable, holdsDevices, otherContent, pureResidue }
                let shape: Shape
                if deviceEntries == nil || rootEntries == nil {
                    shape = .unreadable
                } else if !udids.isEmpty || hasDeviceSet {
                    shape = .holdsDevices
                } else if rootIsOnlyDevices && devicesIsTrulyEmpty {
                    shape = .pureResidue
                } else {
                    shape = .otherContent
                }

                let severity: Finding.Severity
                let detail: String
                let remediation: String
                switch shape {
                case .unreadable:
                    // The case we know least about, so it escalates on the same signal as a
                    // populated set: an unreadable shadow root next to a live redirect could be
                    // anything, including a second set actively taking writes.
                    severity = liveRedirect ? .critical : .error
                    detail =
                        "\(candidate) looks like a CoreSimulator device set, but its contents could not be read (permissions). It cannot be classified as "
                        + "empty residue or as live data, so it is reported at the higher severity on purpose."
                        + (liveRedirect ? " A forbidden symlink under ~/Library/Developer is present at the same time." : "")
                    // No shell command here either: the path would need escaping for volume names
                    // containing spaces or quotes, which is the same trap the residue branch avoids.
                    remediation =
                        "Inspect the directory yourself before doing anything — list the contents of its `Devices` subdirectory as a user who can read it. Do "
                        + "not delete it: an unreadable directory is not an empty one."
                case .holdsDevices:
                    // Two device sets that can both take writes right now — the shadow set plus a
                    // live redirect pointing simulator traffic away from the canonical path — is
                    // materially worse than a stale duplicate sitting on a shelf.
                    severity = liveRedirect ? .critical : .error
                    detail =
                        "\(candidate)/Devices holds "
                        + (udids.isEmpty
                            ? "a device_set.plist and no device directories"
                            : "\(udids.count) device director\(udids.count == 1 ? "y" : "ies")\(hasDeviceSet ? " and a device_set.plist" : "")")
                        + ". Either this is a live device set reached through a redirect — an unsupported configuration — or it is a stale duplicate left "
                        + "behind by one, or a deliberate cold backup. All three mean simulator state exists in two places, which is the shadow-data "
                        + "failure mode; this rule cannot tell them apart."
                        + (liveRedirect
                            ? " A forbidden symlink under ~/Library/Developer is present at the same time, so both sets can be taking writes right now — "
                                + "resolve that redirect first."
                            : "")
                    remediation =
                        "Do not delete it yet. Compare it against ~/Library/Developer/CoreSimulator/Devices first — check which set `xcrun simctl list "
                        + "devices` actually reports, and confirm no path still points here. XCodeVault `verify` will diff the two in a later milestone."
                case .otherContent:
                    severity = .warning
                    // Name what is actually there, on both levels. Saying only "not empty" invites
                    // the user to go looking with `rm -rf`; saying exactly what is left does not.
                    var leftovers: [String] = []
                    if !siblings.isEmpty { leftovers.append("alongside `Devices`: " + siblings.sorted().joined(separator: ", ")) }
                    let insideDevices = (deviceEntries ?? []).sorted()
                    if !insideDevices.isEmpty { leftovers.append("inside `Devices`: " + insideDevices.joined(separator: ", ")) }
                    detail =
                        "\(candidate) holds no UUID-named devices and no device_set.plist, but it is not empty either — \(leftovers.joined(separator: "; ")). "
                        + "Not removable residue: CoreSimulator keeps multi-gigabyte caches next to the device set, a device may have been restored under "
                        + "a non-UUID name, and even a stray `.DS_Store` is enough for `rmdir` to refuse."
                    remediation =
                        "Inspect what remains before removing anything — `Caches` in particular can be several GB, and a non-UUID entry under `Devices` may "
                        + "still be a real device directory. Confirm what each item is rather than assuming it is junk."
                case .pureResidue:
                    severity = .warning
                    detail =
                        "\(candidate) contains nothing but an empty `Devices` directory. This is residue: CoreSimulator caches the resolved target path while "
                        + "a redirect is in place and can recreate the skeleton there after the redirect is gone (observed in E9)."
                    // No copy-pasteable command on purpose. The path would need shell-escaping for
                    // volume names containing quotes, and `report` redacts $HOME to a literal `~`,
                    // which does not expand inside quotes — so an emitted command is the one thing
                    // a user is most likely to copy and the most likely to be subtly wrong.
                    remediation =
                        "Empty as of this scan. Remove it with `rmdir` — never `rm -rf` — taking `Devices` first and then the directory itself; `rmdir` "
                        + "refuses a non-empty directory, so it cannot take data with it. If `rmdir` refuses, the directory is no longer empty: stop, and "
                        + "re-run `xcodevaultctl doctor` to see what appeared."
                }

                out.append(
                    Finding(
                        id: "shadow-coresimulator:\(root.scope):\(name)", severity: severity,
                        title: "CoreSimulator device set outside ~/Library/Developer: \(name) in \(root.display)",
                        detail: detail, path: candidate, remediation: remediation,
                        evidence: "docs/architecture/COMPATIBILITY_MATRIX.md (E9, 2026-09-08); NON_GOALS_AND_SAFETY.md rule 6"))
            }
            if candidateTimedOut { continue }
        }
        return out
    }

    func checkPriorToolLeftovers(volumes: [Volume]) -> [Finding] {
        var out: [Finding] = []
        for v in volumes where v.isExternal || v.isDiskImage {
            guard let mp = v.mountPoint else { continue }
            let candidate = mp + "/mac-ssd-rescue"
            // `lstat`, not `fileExists`: the latter follows symlinks, so a symlinked
            // `mac-ssd-rescue` would report some *other* tree's contents under this path, and the
            // empty branch would offer `sudo rmdir` on a symlink (ENOTDIR).
            let candidateMode: mode_t?
            switch BoundedIO.lstatMode(atPath: candidate, timeout: BoundedIO.externalTimeout) {
            case .timedOut:
                out.append(
                    Finding(
                        id: "prior-tool:mac-ssd-rescue:\(v.id)", severity: .warning,
                        title: "Could not check \(v.volumeName) for mac-ssd-rescue leftovers",
                        detail: "\(candidate) did not answer, so whether prior-tool data is there is unknown — treat it as unknown, not as absent.",
                        path: candidate, remediation: "Re-run `xcodevaultctl doctor` when the volume answers. Inspect it manually if it stays wedged.",
                        evidence: "docs/process/PRIOR_ART.md"))
                continue
            case .value(let mode):
                candidateMode = mode
            }
            if let candidateMode, (candidateMode & S_IFMT) == S_IFLNK {
                let target: String
                switch BoundedIO.run(timeout: BoundedIO.externalTimeout, { (try? FileManager.default.destinationOfSymbolicLink(atPath: candidate)) ?? "?" }) {
                case .timedOut:
                    out.append(
                        Finding(
                            id: "prior-tool:mac-ssd-rescue:\(v.id)", severity: .warning,
                            title: "Could not check \(v.volumeName) for mac-ssd-rescue leftovers",
                            detail: "\(candidate) did not answer, so whether prior-tool data is there is unknown — treat it as unknown, not as absent.",
                            path: candidate, remediation: "Re-run `xcodevaultctl doctor` when the volume answers. Inspect it manually if it stays wedged.",
                            evidence: "docs/process/PRIOR_ART.md"))
                    continue
                case .value(let found):
                    target = found
                }
                out.append(
                    Finding(
                        id: "prior-tool:mac-ssd-rescue:\(v.id)", severity: .warning,
                        title: "mac-ssd-rescue on \(v.volumeName) is a symlink",
                        detail:
                            "\(candidate) is a symlink to \(target), not a directory. Whatever it reports would be that other tree's contents, so this rule "
                            + "does not follow it.",
                        path: candidate,
                        remediation: "Inspect the link and its target yourself. Removing the link does not remove the data it points at.",
                        evidence: "docs/process/PRIOR_ART.md"))
            } else if let candidateMode, (candidateMode & S_IFMT) == S_IFDIR {
                // `try?` collapsed into `[]` used to render "contains: ." for an emptied directory
                // and still told the user to compare before deleting — advice about nothing. Found
                // in real use, after the tool's data had been removed but the directory could not
                // be (the volume root is root-owned, so unlinking an entry from it needs sudo).
                // Same defect class as the shadow-root rule's: keep unreadable and empty distinct.
                let listing: [String]?
                switch BoundedIO.contentsOfDirectory(atPath: candidate, timeout: BoundedIO.externalTimeout) {
                case .timedOut:
                    out.append(
                        Finding(
                            id: "prior-tool:mac-ssd-rescue:\(v.id)", severity: .warning,
                            title: "Could not check \(v.volumeName) for mac-ssd-rescue leftovers",
                            detail: "\(candidate) did not answer, so its contents are unknown — treat it as unknown, not as empty.",
                            path: candidate, remediation: "Re-run `xcodevaultctl doctor` when the volume answers. Inspect it manually if it stays wedged.",
                            evidence: "docs/process/PRIOR_ART.md"))
                    continue
                case .value(let names):
                    listing = names
                }
                // Emptiness is decided on the RAW listing. Filtering dotfiles first is the same
                // mistake this rewrite was meant to fix, one line lower: `rm -rf dir/*` in a shell
                // without `dotglob` — exactly how this directory got emptied in practice — leaves
                // `.DS_Store` behind, `rmdir` then refuses, and calling it "empty" would be a false
                // all-clear from a rule whose whole job is deciding whether data is at risk.
                let isEmpty = (listing ?? []).isEmpty
                let visible = (listing ?? []).filter { !$0.hasPrefix(".") }.sorted()
                let hiddenCount = (listing ?? []).count - visible.count
                let hiddenNote = hiddenCount > 0 ? " plus \(hiddenCount) hidden entr\(hiddenCount == 1 ? "y" : "ies")" : ""
                // "Nothing at risk" is only true if nothing still points here. The populated branch
                // already reasons about that; the empty branch must not skip it — an empty directory
                // that is still a live redirect target is a live redirect to an empty tree.
                // `PathSafety.symlinkRedirectsBetween` owns the resolution: relative destinations,
                // chained symlinks, doubled slashes, case, and containment in both directions. The
                // link set is `CatalogRules.neverSymlink` rather than literals, so it stays in step
                // with the shadow-root rule.
                let stillTargeted: Bool
                switch BoundedIO.probe(
                    path: candidate, timeout: BoundedIO.externalTimeout,
                    {
                        CatalogRules.neverSymlink.contains {
                            PathSafety.symlinkRedirectsBetween($0.expandingTilde(home: home), candidate)
                        }
                    })
                {
                case .timedOut:
                    stillTargeted = true
                case .value(let targeted):
                    stillTargeted = targeted
                }
                let detail: String
                let remediation: String
                if listing == nil {
                    detail = "\(candidate) exists but could not be read (permissions), so its contents are unknown — treat it as unknown, not as empty."
                    remediation = "Inspect it as a user who can read it before deciding anything."
                } else if isEmpty {
                    detail =
                        "\(candidate) is empty — the prior tool's data is gone and only the directory itself remains."
                        + (stillTargeted
                            ? " But something under ~/Library/Developer still redirects here, so this is a live redirect pointing at an empty tree — resolve "
                                + "that first."
                            : " Nothing to compare and nothing at risk.")
                    remediation =
                        stillTargeted
                        ? "Do not remove it yet: fix the redirect under ~/Library/Developer first, then this directory is safe to delete."
                        : "Remove the empty directory. The volume root is root-owned, so this one needs sudo:\n  sudo rmdir "
                            + "\(OwnershipAdvice.shellQuoted(candidate))\nUse `rmdir`, not `rm -rf` — it refuses if anything reappeared inside."
                } else {
                    detail =
                        "\(candidate) contains: \(visible.isEmpty ? "(only hidden entries)" : visible.joined(separator: ", "))\(hiddenNote). If "
                        + "~/Library/Developer no longer links here, these are stale duplicates; if it does, they are live data in an unsupported "
                        + "configuration (the Aug 2025 Files-app breakage did not reproduce on macOS 26.6.2 / Xcode 26.5, but the layout still leaves "
                        + "shadow device sets behind)."
                    remediation = "Compare with the local copies before deleting anything. XCodeVault `verify` will diff them in a later milestone."
                }
                out.append(
                    Finding(
                        id: "prior-tool:mac-ssd-rescue:\(v.id)", severity: .warning,
                        title: isEmpty && listing != nil
                            ? "Empty mac-ssd-rescue directory left on \(v.volumeName)" : "mac-ssd-rescue data found on \(v.volumeName)",
                        detail: detail, path: candidate, remediation: remediation,
                        evidence: "docs/process/PRIOR_ART.md"))
            }
        }
        return out
    }

    func checkFreeSpace(host: HostEnvironment) -> [Finding] {
        let free = host.dataVolumeFreeBytes
        guard free < 40 * 1_000_000_000 else { return [] }
        let sev: Finding.Severity = free < 10 * 1_000_000_000 ? .critical : .warning
        return [
            Finding(
                id: "low-free-space", severity: sev, title: "Low free space on the internal volume: \(ByteCount.english(free))",
                detail:
                    "Simulator runtime installs stage on the internal volume and reportedly need ~40 GB free even when the installer is elsewhere; Xcode "
                    + "itself needs headroom for indexes and builds.",
                path: host.homeDirectory,
                remediation:
                    "Run `xcodevaultctl scan` and clean regenerable categories first (DerivedData, old Device Support, unused runtimes via `simctl runtime "
                    + "delete`).",
                evidence: "docs/research/FINDINGS-2026-09-05.md §F9 (E11)")
        ]
    }

    /// Reports the regenerable data sitting *inside* the simulator devices (F22): the largest
    /// user-owned, root-free total on a typical developer's machine.
    ///
    /// Reporting is the whole of it. `clean` offers none of these, so this finding is the only place
    /// the user learns the number — which makes it the one place the reason has to be stated rather
    /// than implied. Each category supplies its own `remediationHint`, and nil is a real answer: it
    /// renders as no remediation at all, which is the honest shape of "nothing we can stand behind",
    /// and it is never replaced by a plausible-sounding command we have not run. Only
    /// `simulatorDeadContainers` has one today, and it is not a deletion — a booted device reaps
    /// that directory itself (F22, measured against a shutdown control), so the advice is to boot.
    ///
    /// Nothing here may hand the user a destructive command. `checkUnavailableDevices` above is the
    /// rule that is allowed to, and only from one journal-verified state; this rule has no such
    /// gate and must therefore never acquire such a hint. The catalog test pins that.
    func checkPerDeviceRegenerables(items: [StorageItem]) -> [Finding] {
        let perDevice = StorageCatalog.all.filter { !$0.perDeviceSubpaths.isEmpty }
        return perDevice.compactMap { category -> Finding? in
            let mine = items.filter { $0.categoryID == category.id && $0.exists && !$0.isSymlink }
            // `doctor` scans with `measureSizes: false`, so these items usually arrive with zero
            // bytes and the rule would report nothing at all — which is how it shipped broken the
            // first time, with a test that injected a measuring scanner and therefore agreed. The
            // sizes are measured here, for these paths only, so the rule does not depend on a
            // caller's choice it cannot see: `doctor` stays cheap everywhere else, and a report that
            // did measure is reused rather than walked twice.
            var measureTimedOut = false
            let sized: [(udid: String, bytes: UInt64)] = mine.map { item in
                let bytes: UInt64
                if item.allocatedBytes > 0 {
                    bytes = item.allocatedBytes
                } else if Scanner.ioNeedsBound(item.path) {
                    switch BoundedIO.probe(path: item.path, timeout: BoundedIO.externalTimeout, { DiskUsage.measure(item.path)?.allocatedBytes ?? 0 }) {
                    case .timedOut:
                        measureTimedOut = true
                        bytes = 0
                    case .value(let measured): bytes = measured
                    }
                } else {
                    bytes = DiskUsage.measure(item.path)?.allocatedBytes ?? 0
                }
                return (Doctor.deviceUDID(fromItemPath: item.path) ?? item.path, bytes)
            }
            // One line per device, not per subpath: a category that occupies two directories inside
            // the same device (the log store) is still one idea and one number to the reader.
            let perDeviceTotals = Dictionary(sized.map { ($0.udid, $0.bytes) }, uniquingKeysWith: +)
            let total = perDeviceTotals.values.reduce(0, +)
            if measureTimedOut && total == 0 {
                return Finding(
                    id: "perDeviceRegenerable.\(category.id).unreadable", severity: .warning,
                    title: "Could not measure \(category.name.lowercased()) on an external volume",
                    detail: "A device path did not answer, so the size of this regenerable data is unknown, not zero.",
                    path: nil, remediation: "Reconnect the volume or wait until it answers, then re-run doctor.",
                    evidence: "NON_GOALS_AND_SAFETY.md rule 6")
            }
            guard total > 0 else { return nil }
            if measureTimedOut {
                return Finding(
                    id: "perDeviceRegenerable.\(category.id).unreadable", severity: .warning,
                    title: "Could not finish measuring \(category.name.lowercased())",
                    detail: "At least \(ByteCount.english(total)) was measured, and a device path did not answer, so the total is a lower bound, not the size.",
                    path: nil, remediation: "Reconnect the volume or wait until it answers, then re-run doctor.",
                    evidence: "NON_GOALS_AND_SAFETY.md rule 6", bytes: total)
            }
            // Largest first: which device holds the bytes is the actionable part, since a device the
            // user no longer wants can be deleted outright with the official command.
            // Ties by UDID, so the order does not depend on the dictionary's.
            let lines =
                perDeviceTotals
                .filter { $0.value > 0 }
                .sorted { ($0.value, $1.key) > ($1.value, $0.key) }
                .map { Finding.Line(label: $0.key, bytes: $0.value) }
            let breakdown = lines.map { "  \($0.label): \(ByteCount.english($0.bytes))" }.joined(separator: "\n")
            let notOffered = category.notes.first ?? "reported for accounting only."
            return Finding(
                id: "perDeviceRegenerable.\(category.id)",
                severity: .info,
                title: "\(ByteCount.english(total)) in \(category.name.lowercased()) across \(perDeviceTotals.filter { $0.value > 0 }.count) device(s)",
                detail: category.description + "\n" + breakdown
                    + "\n\nNot offered by `clean`: " + notOffered,
                path: nil,
                remediation: category.remediationHint,
                evidence: category.evidence, bytes: total,
                parts: Finding.Parts(explanation: category.description, lines: lines, notOfferedByClean: notOffered))
        }
    }

    /// The device UDID out of a per-device item path, for display. Returns nil rather than guessing
    /// when the path is not shaped like one, so a surprise never renders as a confident label.
    static func deviceUDID(fromItemPath path: String) -> String? {
        path.split(separator: "/").map(String.init).last { SimulatorNaming.isDeviceUDID($0) }
    }

    func checkDerivedDataLocation(volumes: [Volume]) -> [Finding] {
        guard let r = try? runner.run(Tools.defaults, ["read", "com.apple.dt.Xcode", "IDECustomDerivedDataLocation"]), r.succeeded else { return [] }
        let loc = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !loc.isEmpty else { return [] }
        let expanded = loc.expandingTilde(home: home)
        let fs: MountStatus.FilesystemInfo?
        if Scanner.ioNeedsBound(expanded) || loc.hasPrefix("/Volumes/") {
            switch BoundedIO.probe(path: expanded, timeout: BoundedIO.externalTimeout, { MountStatus.filesystem(containing: expanded) }) {
            case .timedOut:
                return [
                    Finding(
                        id: "deriveddata-location-unreadable", severity: .warning,
                        title: "DerivedData location did not answer: \(loc)",
                        detail: "\(expanded) is on an external volume that did not answer. Whether DerivedData is on an external volume is unknown.",
                        path: loc, remediation: "Reconnect the volume or wait until it answers, then re-run doctor.", evidence: "H3 / F4")
                ]
            case .value(let found): fs = found
            }
        } else {
            fs = MountStatus.filesystem(containing: expanded)
        }
        let vol = volumes.first { $0.mountPoint == fs?.mountPoint }
        if let vol, vol.isExternal || vol.isDiskImage || loc.hasPrefix("/Volumes/") {
            return [
                Finding(
                    id: "deriveddata-external", severity: .info, title: "DerivedData is on an external volume (\(loc))",
                    detail:
                        "Apple's supported relocation, but framework unit tests are reported to fail loading test bundles from external volumes (F4). E2 on "
                        + "this machine: see COMPATIBILITY_MATRIX.md.",
                    path: loc, remediation: "If `xcodebuild test` fails with a bundle-load error, point DerivedData back to the internal disk.",
                    evidence: "docs/research/FINDINGS-2026-09-05.md §F4; H6")
            ]
        }
        return []
    }

    func checkXcodeSelect(xcodes: [XcodeInstallation]) -> [Finding] {
        guard !xcodes.isEmpty, !xcodes.contains(where: \.isSelected) else { return [] }
        return [
            Finding(
                id: "xcode-select", severity: .warning, title: "xcode-select does not point at any installed Xcode",
                detail: "Command-line tools (xcodebuild, simctl) may be using the Command Line Tools package instead of Xcode.",
                path: nil, remediation: "`sudo xcode-select -s /Applications/Xcode.app`", evidence: nil)
        ]
    }

    func checkOS(host: HostEnvironment) -> [Finding] {
        guard !host.meetsMinimumOS else { return [] }
        return [
            Finding(
                id: "unsupported-macos", severity: .error, title: "macOS \(host.macOSVersion) is below the supported minimum (14.0)",
                detail: "XCodeVault runs in read-only diagnostic mode here; no relocation is offered (ADR-0001).",
                path: nil, remediation: nil, evidence: "docs/adr/0001-minimum-macos-target.md")
        ]
    }
}
