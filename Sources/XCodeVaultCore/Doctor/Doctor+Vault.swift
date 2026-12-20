import Foundation

/// Disconnect-safety diagnostics (M3): registered vault volumes, shadow data, interrupted
/// migrations, and Xcode Locations pointing at absent volumes.
extension Doctor {
    public func diagnoseVault(report: ScanReport, registry: VaultRegistry = VaultRegistry(), journal: Journal = Journal()) -> [Finding] {
        var f: [Finding] = []
        f += checkVaultVolumes(registry: registry, volumes: report.volumes, unreadable: report.unreadableVolumeIDs)
        f += checkUncreatableVaultDirectories(registry: registry, journal: journal, volumes: report.volumes)
        f += checkShadowVolumesDirectories(volumes: report.volumes)
        f += checkInterruptedMigrations(journal: journal)
        f += checkLeftoverPartialCopies(journal: journal)
        f += checkLocationsPointAtPresentVolumes(volumes: report.volumes)
        return f
    }

    func checkVaultVolumes(registry: VaultRegistry, volumes: [Volume], unreadable: [String] = []) -> [Finding] {
        // An unreadable volume is missing from `volumes`: a vault among them reads as not connected, so say so.
        let maybe = unreadable.isEmpty ? "" : " diskutil could not read \(unreadable.joined(separator: ", ")); the vault may be one of them."
        let verifier = VaultVerifier(registry: registry, mountedVolumes: { volumes })
        // "I could not check" is a finding, not the absence of one. `try? … else { return [] }`
        // here reported a clean bill of health for every vault volume whenever the registry could
        // not be read — and `doctor` exits 0 unless an `.error` finding exists, so the command
        // whose whole job is to say what is wrong said nothing at all.
        let checks: [VaultVolumeCheck]
        do {
            checks = try verifier.checkAll()
        } catch {
            return [
                Finding(
                    id: "vault-registry-unreadable", severity: .error, title: "Vault registry could not be read",
                    detail: "\(error). No vault volume could be checked, so this run says nothing about them either way.",
                    path: nil,
                    remediation: "Check permissions on the vault registry, then re-run doctor. Do not treat this run as a clean result.",
                    evidence: "Journal.ReadResult: silence from a store that could not be read is not a fact")
            ]
        }
        return checks.compactMap { c in
            switch c.state {
            case .verified: return nil
            case .absent:
                return Finding(
                    id: "vault-absent:\(c.volume.volumeUUID)", severity: .info, title: "Vault volume \(c.volume.volumeName) is not connected",
                    detail: c.detail + maybe, path: c.volume.lastMountPoint,
                    remediation: "Connect the volume before running externalize/restore. Data on it is unaffected.",
                    evidence: "MIGRATION_ENGINE.md §Split-brain safety")
            case .movedMountPoint:
                return Finding(
                    id: "vault-moved:\(c.volume.volumeUUID)", severity: .warning, title: "Vault volume \(c.volume.volumeName) mounted at a different path",
                    detail: c.detail, path: c.currentMountPoint,
                    remediation:
                        "Usually a stale '\(c.volume.lastMountPoint)' directory kept macOS from reusing the name. Check for shadow data there, then eject and reconnect.",
                    evidence: "MIGRATION_ENGINE.md (never identify by /Volumes/<name>)")
            case .foreign:
                return Finding(
                    id: "vault-foreign:\(c.volume.volumeUUID)", severity: .error,
                    title: "Something else is mounted where vault volume \(c.volume.volumeName) used to be",
                    detail: c.detail, path: c.volume.lastMountPoint,
                    remediation: "Do not write to it as if it were the vault. Eject the foreign volume, connect the real one, re-run doctor.", evidence: nil)
            case .ambiguous:
                // `shadowBytes` is nil when the folder could not be read in full (`VaultVerifier.check`). There is then no
                // size to give and nobody has seen all of it, so the title says it could not be read instead of printing a
                // size, and the remediation does not suggest deleting it: the same rule as an unreadable device set in `Doctor.swift`.
                let title: String
                let remediation: String
                if let bytes = c.shadowBytes {
                    title = "Shadow data at \(c.volume.lastMountPoint) (\(ByteCount.english(bytes)))"
                    remediation =
                        "Reconciliation needed before the volume is mounted here again (mounting over it hides the data and it keeps consuming the internal disk). Inspect the directory; if it only contains regenerable data, delete it; otherwise merge it manually. XCodeVault never auto-resolves this."
                } else {
                    title = "Possible shadow data at \(c.volume.lastMountPoint): it could not be read in full"
                    remediation =
                        "Inspect it as a user who can read it, before the volume is mounted here again (mounting over it hides whatever it holds). Do not delete it unread: a folder that could not be read is not an empty one. XCodeVault never auto-resolves this."
                }
                return Finding(
                    id: "vault-shadow:\(c.volume.volumeUUID)", severity: .critical, title: title,
                    detail: c.detail, path: c.volume.lastMountPoint, remediation: remediation, evidence: "H3 / research F6")
            case .sentinelMissing:
                return Finding(
                    id: "vault-sentinel:\(c.volume.volumeUUID)", severity: .error, title: "Vault sentinel missing on \(c.volume.volumeName)",
                    detail: c.detail, path: c.currentMountPoint,
                    remediation:
                        "The volume may have been reformatted or restored from a backup. Verify its contents before trusting it; `vault forget` + `vault init` re-registers it.",
                    evidence: nil)
            case .unreadable:
                return Finding(
                    id: "vault-unreadable:\(c.volume.volumeUUID)", severity: .error,
                    title: "Vault volume \(c.volume.volumeName) did not answer",
                    detail: c.detail, path: c.currentMountPoint,
                    remediation:
                        "Reconnect the volume or wait until it answers, then re-run doctor. Do not treat this as a different disk, and do not write to it until the sentinel can be read.",
                    evidence: "NON_GOALS_AND_SAFETY.md rule 6")
            }
        }
    }

    /// The one finding that carries a privileged action (spec §2; operator decision 2026-09-27): a
    /// `vault init` that could not create the default vault folder for lack of permission — usually because
    /// the drive's top folder belongs to root, which is normal once ownership is enabled (F5).
    /// `VaultRegistry.register` journals that refusal; this turns the latest one per volume into a finding
    /// while it is still actionable.
    ///
    /// Actionable means all four: the volume is mounted (the helper resolves it by UUID and refuses
    /// otherwise), it still qualifies (a drive remounted read-only, or with ownership off, fails every route),
    /// it is not registered (a registered vault has its folder), and the folder is absent — `ENOENT`, not a
    /// folder that merely could not be looked at (the helper's verb creates it and will not adopt one someone
    /// else owns). The action is attached only where the helper would accept the mount point. An attempt the
    /// user abandoned keeps this `.info` finding while that drive is mounted — stated, rather than hidden by an
    /// expiry. Not re-checked here: that the mount point is still a mount point of that UUID at this instant;
    /// the scan's volume list is the evidence, and the helper re-resolves the UUID itself before it acts.
    ///
    /// `folderState` is injectable so the rule can be tested with `/Volumes/<name>` mount points without
    /// touching `/Volumes`; the default is the real `lstat`.
    func checkUncreatableVaultDirectories(
        registry: VaultRegistry, journal: Journal, volumes: [Volume],
        folderState: @escaping @Sendable (String) -> VaultDirectoryRefusal.FolderState = VaultDirectoryRefusal.folderState
    ) -> [Finding] {
        // An unreadable journal is already reported by the `journal-unreadable:*` findings.
        guard let entries = try? journal.entries() else { return [] }
        // An unreadable registry reads as "nothing registered", which can only add this finding, never hide
        // one; `vault-registry-unreadable` says why.
        let registered = Set(((try? registry.volumes()) ?? []).map { $0.volumeUUID.uppercased() })
        var refused: Set<String> = []
        for e in entries where VaultDirectoryRefusal.matches(e) {
            if let uuid = e.detail[VaultDirectoryRefusal.volumeUUIDKey] { refused.insert(uuid.uppercased()) }
        }
        var out: [Finding] = []
        for uuid in refused.sorted() where !registered.contains(uuid) {
            guard let v = volumes.first(where: { $0.volumeUUID?.uppercased() == uuid }), let mp = v.mountPoint, let volumeUUID = v.volumeUUID
            else { continue }
            guard VolumeQualification.evaluate(v).verdict != .unsuitable else { continue }
            let dir = mp + "/" + VaultVolume.directoryName
            let folder: VaultDirectoryRefusal.FolderState
            switch BoundedIO.probe(path: dir, timeout: BoundedIO.externalTimeout, { folderState(dir) }) {
            case .timedOut:
                out.append(
                    Finding(
                        id: "vault-dir-unreadable:\(uuid)", severity: .warning,
                        title: "Could not check the vault folder on \(v.volumeName)",
                        detail: "\(dir) did not answer, so whether the folder is absent is unknown. The create offer is withheld until it can be read.",
                        path: dir, remediation: "Reconnect the volume or wait until it answers, then re-run doctor.",
                        evidence: "NON_GOALS_AND_SAFETY.md rule 6"))
                continue
            case .value(let state): folder = state
            }
            if folder == .unknown {
                out.append(
                    Finding(
                        id: "vault-dir-unreadable:\(uuid)", severity: .warning,
                        title: "Could not check the vault folder on \(v.volumeName)",
                        detail: "\(dir) could not be looked at, so whether the folder is absent is unknown. The create offer is withheld until it can be read.",
                        path: dir, remediation: "Reconnect the volume or wait until it answers, then re-run doctor.",
                        evidence: "NON_GOALS_AND_SAFETY.md rule 6"))
                continue
            }
            guard folder == .absent else { continue }
            let helperAccepts = VaultDirectoryRefusal.helperAccepts(mountPoint: mp, volumeUUID: volumeUUID)
            out.append(
                Finding(
                    id: "vault-dir:\(uuid)", severity: .info, title: "The vault folder could not be created on \(v.volumeName)",
                    detail: "`vault init` could not create \(dir) for lack of permission — usually because the drive's top folder belongs "
                        + "to root, which is normal once ownership is enabled on an external drive. The privileged helper is designed to "
                        + "create this folder on a drive mounted directly under /Volumes and hand it to you; `createVaultDirectory` has not "
                        + "run live yet (Part F, issue #30) and needs a signed build (see `xcodevaultctl permissions`).",
                    path: dir,
                    remediation: "With \(v.volumeName) connected, create it once, owned by you:\n"
                        + "  \(OwnershipAdvice.createVaultDirectoryInPlaceCommand(dir))\n"
                        + "then run `xcodevaultctl vault init \(OwnershipAdvice.shellQuoted(mp))` again.",
                    evidence: "journal: `vault init` refused for permission",
                    action: helperAccepts ? .createVaultDirectory(volumeUUID: volumeUUID) : nil))
        }
        return out
    }

    /// Any directory under /Volumes that is not a mount point but contains files is data written
    /// while a volume was absent — the classic macOS shadow-data trap (backup tools, rsync, Xcode).
    func checkShadowVolumesDirectories(volumes _: [Volume]) -> [Finding] {
        var out: [Finding] = []
        let names: [String]
        switch BoundedIO.contentsOfDirectory(atPath: volumesDirectory, timeout: BoundedIO.externalTimeout) {
        case .timedOut:
            out.append(
                Finding(
                    id: "shadow-volumes-unscannable", severity: .error,
                    title: "Could not scan \(volumesDirectory) for shadow directories",
                    detail: "\(volumesDirectory) did not answer. This rule reports nothing about that location — treat it as unknown, not as clean.",
                    path: volumesDirectory,
                    remediation:
                        "Re-run `xcodevaultctl doctor` when the volumes answer. If one stays wedged, inspect /Volumes manually before assuming "
                        + "no shadow data is there.",
                    evidence: "NON_GOALS_AND_SAFETY.md rule 6"))
            return out
        case .value(nil):
            return out
        case .value(let listed?):
            names = listed
        }
        for n in names where !n.hasPrefix(".") {
            let p = volumesDirectory + "/" + n
            // After the listing, each child can still wedge: `lstat`, the mount-point question, and the size walk.
            let mode: mode_t?
            switch BoundedIO.lstatMode(atPath: p, timeout: BoundedIO.externalTimeout) {
            case .timedOut:
                out.append(
                    Finding(
                        id: "shadow-volumes-unscannable", severity: .error,
                        title: "Could not scan \(volumesDirectory) for shadow directories",
                        detail: "\(p) did not answer. Remaining entries under \(volumesDirectory) were not checked — treat them as unknown, not as clean.",
                        path: p,
                        remediation:
                            "Re-run `xcodevaultctl doctor` when the volumes answer. If one stays wedged, inspect /Volumes manually before assuming "
                            + "no shadow data is there.",
                        evidence: "NON_GOALS_AND_SAFETY.md rule 6"))
                return out
            case .value(let found):
                mode = found
            }
            guard let mode, (mode & S_IFMT) == S_IFDIR else { continue }
            // Direction of the `Bool` collapse here (issue #25): `.undetermined` reads as "not a
            // mount point", so this does *not* `continue` and the path is examined for shadow
            // data. Over-reporting is the safe direction for a diagnostic that only proposes.
            let mounted: Bool
            switch BoundedIO.probe(path: p, timeout: BoundedIO.externalTimeout, { MountStatus.isMountPoint(p) }) {
            case .timedOut:
                out.append(
                    Finding(
                        id: "shadow-volumes-unscannable", severity: .error,
                        title: "Could not scan \(volumesDirectory) for shadow directories",
                        detail: "\(p) did not answer. Remaining entries under \(volumesDirectory) were not checked — treat them as unknown, not as clean.",
                        path: p,
                        remediation:
                            "Re-run `xcodevaultctl doctor` when the volumes answer. If one stays wedged, inspect /Volumes manually before assuming "
                            + "no shadow data is there.",
                        evidence: "NON_GOALS_AND_SAFETY.md rule 6"))
                return out
            case .value(let isMount):
                mounted = isMount
            }
            if mounted { continue }
            let usage: DiskUsage?
            switch BoundedIO.probe(path: p, timeout: BoundedIO.externalTimeout, { DiskUsage.measure(p) }) {
            case .timedOut:
                out.append(
                    Finding(
                        id: "shadow-volumes-unscannable", severity: .error,
                        title: "Could not scan \(volumesDirectory) for shadow directories",
                        detail: "\(p) did not answer. Remaining entries under \(volumesDirectory) were not checked — treat them as unknown, not as clean.",
                        path: p,
                        remediation:
                            "Re-run `xcodevaultctl doctor` when the volumes answer. If one stays wedged, inspect /Volumes manually before assuming "
                            + "no shadow data is there.",
                        evidence: "NON_GOALS_AND_SAFETY.md rule 6"))
                return out
            case .value(let measured):
                usage = measured
            }
            guard let u = usage, u.fileCount > 0 else { continue }
            out.append(
                Finding(
                    id: "shadow-volumes-dir:\(n)", severity: .warning,
                    title: "/Volumes/\(n) is a plain directory with \(u.fileCount) file(s), \(ByteCount.english(u.allocatedBytes)) — no volume mounted there",
                    detail:
                        "Something wrote here while the volume named '\(n)' was absent. macOS will mount that volume as '\(n) 1' next time, and every absolute path into /Volumes/\(n) will silently point at this local copy.",
                    path: p, remediation: "Inspect and reconcile before reconnecting the drive. Delete only if the content is regenerable.",
                    evidence: "H3 / research F6"))
        }
        return out
    }

    func checkInterruptedMigrations(journal: Journal) -> [Finding] {
        // Same rule as checkVaultVolumes: an unreadable journal cannot mean "no interrupted
        // migrations". Journal.ReadResult exists to make that distinction and says so in its own
        // doc comment; this call site used to erase it.
        let interrupted: [JournalEntry]
        var unreadableLines = 0
        do {
            let r = try journal.interruptedWithCompleteness()
            interrupted = r.entries
            unreadableLines = r.read.undecodableLines
        } catch {
            return [
                Finding(
                    id: "journal-unreadable:interrupted", severity: .error, title: "Journal could not be read",
                    detail: "\(error). Interrupted migrations cannot be listed, so an operation may be open and unreported.",
                    path: nil,
                    remediation: "Check permissions on the journal, then re-run doctor. Do not treat this run as a clean result.",
                    evidence: "Journal.ReadResult")
            ]
        }
        // A journal that opened but whose lines did not decode is not an empty history. `entries()`
        // discards that count; `interruptedWithCompleteness()` carries it here so it can be said out
        // loud rather than silently folded into "nothing interrupted".
        var f: [Finding] = []
        if unreadableLines > 0 {
            f.append(
                Finding(
                    id: "journal-partially-corrupt", severity: .warning,
                    title: "\(unreadableLines) journal line(s) could not be decoded",
                    detail: "Those operations are invisible to every check that reads the journal, including this one.",
                    path: nil,
                    remediation: "Keep the journal file; it is the only record of what was migrated. Attach it to an issue.",
                    evidence: "Journal.ReadResult.undecodableLines")
            )
        }
        return f
            + interrupted.map { e in
                Finding(
                    id: "interrupted:\(e.id)", severity: e.kind == .migration ? .error : .warning,
                    title: "Interrupted \(e.kind.rawValue) operation (\(e.summary))",
                    detail:
                        "Journal shows this operation started at \(ISO8601DateFormatter().string(from: e.timestamp)) and never completed (crash, kill, or volume removal). Paths: \(e.paths.joined(separator: ", ")).",
                    path: e.paths.first,
                    remediation: e.kind != .migration
                        ? "Check the paths listed; re-run the command if needed."
                        : (["CLEANUP", "VERIFIED", "DONE"].contains(e.detail["phase"] ?? "")
                            ? "The vault copy was verified before the interruption. Run `xcodevaultctl migration resume \(e.id)` to re-verify and finish removing the original (nothing is deleted unless it matches the vault copy)."
                            : "Run `xcodevaultctl migration abort \(e.id)` — removes only the partial vault copy; the source is never touched."),
                    evidence: "docs/architecture/MIGRATION_ENGINE.md")
            }
    }

    func checkLeftoverPartialCopies(journal: Journal) -> [Finding] {
        let leftovers: [JournalEntry]
        do {
            leftovers = try MigrationEngine(journal: journal).leftoverPartialCopies()
        } catch {
            return [
                Finding(
                    id: "journal-unreadable:leftovers", severity: .error, title: "Leftover partial copies could not be checked",
                    detail: "\(error). A partial copy may be occupying space on a vault volume without being named here.",
                    path: nil,
                    remediation: "Check permissions on the journal, then re-run doctor. Do not treat this run as a clean result.",
                    evidence: "Journal.ReadResult")
            ]
        }
        // Copies the user consciously took responsibility for with `forget`. They are not a
        // fault — the entry is closed and the decision was deliberate — but before this they were
        // named nowhere the user looks, so the reminder rested entirely on their memory.
        let forgotten = (try? MigrationEngine(journal: journal).knownLeftoversAfterForget()) ?? []

        // `DiskUsage.measure` fails on exactly the paths `presence` could not stat, so formatting
        // its zero would render the entries this check was widened to surface as "(0 B)" — an
        // invitation to dismiss the one leftover most worth looking at.
        func sizeLabel(_ path: String) -> String {
            let measured: DiskUsage?
            if path.hasPrefix("/Volumes/") || BoundedIO.shouldBound(path) {
                switch BoundedIO.probe(path: path, timeout: BoundedIO.externalTimeout, { DiskUsage.measure(path) }) {
                case .timedOut: return "size unknown"
                case .value(let usage): measured = usage
                }
            } else {
                measured = DiskUsage.measure(path)
            }
            guard let bytes = measured?.allocatedBytes else { return "size unknown" }
            return ByteCount.english(bytes)
        }

        return leftovers.map { e in
            return Finding(
                id: "partial-copy:\(e.id)", severity: .warning, title: "Partial vault copy left by failed migration (\(sizeLabel(e.paths[1])))",
                detail:
                    "\(e.paths[1]) was being written when the migration failed (typically the volume disappeared mid-copy) and could not be cleaned up then. It blocks retrying the migration and wastes vault space. The source \(e.paths[0]) was never touched.",
                path: e.paths[1], remediation: "`xcodevaultctl migration abort \(e.id)` removes only this partial copy.",
                evidence: "E6 software run 2 (2026-09-06)")
        }
            + forgotten.compactMap { e -> Finding? in
                // `leftoverPath` is written beside the marker; `paths.last` is the fallback and
                // is the SOURCE when the PLAN line could not be read, which is why it is second.
                guard let path = e.detail["leftoverPath"] ?? e.paths.last else { return nil }
                // Only while it is actually still there. A copy the user removed by hand should
                // stop being mentioned, and `.absent` is the one answer that licenses silence.
                let state = MigrationEngine.presence(of: path)
                guard state.mayBePresent else { return nil }
                return Finding(
                    id: "forgotten-copy:\(e.id)", severity: .info,
                    title: "Copy you closed out by hand may still be at this path (\(sizeLabel(path)))",
                    detail:
                        "Migration \(e.id) was closed with `forget --i-verified-both-copies-myself` while a copy remained at \(path), because it could not be removed automatically — often because the vault volume was unplugged. That was deliberate and nothing is wrong. It is repeated here so the journal line is not the only place it is recorded. Right now, \(state.explanation).",
                    path: path,
                    remediation: "Remove \(path) by hand when you no longer want it. Nothing in the product will touch it.",
                    evidence: "docs/architecture/MIGRATION_ENGINE.md")
            }
    }

    func checkLocationsPointAtPresentVolumes(volumes _: [Volume]) -> [Finding] {
        let l = XcodeLocations.read(runner: runner)
        var out: [Finding] = []
        for (label, path) in [("DerivedData", l.derivedData), ("Archives", l.archives), ("Compilation cache", l.compilationCache)] {
            guard let path, !path.isEmpty else { continue }
            let exists: Bool
            if Scanner.ioNeedsBound(path) {
                switch BoundedIO.fileExists(atPath: path, timeout: BoundedIO.externalTimeout) {
                case .timedOut:
                    out.append(
                        Finding(
                            id: "location-unreadable:\(label)", severity: label == "Archives" ? .error : .warning,
                            title: "Xcode's \(label) location did not answer: \(path)",
                            detail: "\(path) is on an external volume that did not answer. Whether the location exists is unknown, not missing.",
                            path: path, remediation: "Reconnect the volume or wait until it answers, then re-run doctor.", evidence: "H3"))
                    continue
                case .value(let found):
                    exists = found.exists && found.isDirectory
                }
            } else {
                var isDir: ObjCBool = false
                exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
            }
            if !exists {
                out.append(
                    Finding(
                        id: "location-missing:\(label)", severity: label == "Archives" ? .error : .warning,
                        title: "Xcode's \(label) location does not exist: \(path)",
                        detail:
                            "Xcode will recreate it locally (DerivedData) or fail to archive (Archives). If this is on a disconnected volume, reconnect it before using Xcode.",
                        path: path, remediation: "Reconnect the volume, or `xcodevaultctl locations reset-…` to go back to the default.", evidence: "H3"))
            } else if Scanner.ioNeedsBound(path) {
                let resolved: String
                switch BoundedIO.probe(path: path, timeout: BoundedIO.externalTimeout, { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }) {
                case .timedOut:
                    out.append(
                        Finding(
                            id: "location-unreadable:\(label)", severity: .critical,
                            title: "Xcode's \(label) location could not be checked: \(path)",
                            detail: "\(path) did not answer, so whether Xcode is writing into shadow data is unknown.",
                            path: path, remediation: "Reconnect the volume or wait until it answers, then re-run doctor.", evidence: "H3 / F6"))
                    continue
                case .value(let found):
                    resolved = found
                }
                guard resolved.hasPrefix("/Volumes/"), let name = resolved.split(separator: "/", omittingEmptySubsequences: true).dropFirst().first
                else { continue }
                let top = "/Volumes/" + name
                // Same collapse, same direction (issue #25): `.undetermined` raises the finding
                // rather than suppressing it. A `/Volumes/<name>` whose mount state cannot be
                // read is a thing worth telling the user about either way.
                let notMounted: Bool
                switch BoundedIO.run(timeout: BoundedIO.externalTimeout, { !MountStatus.isMountPoint(top) }) {
                case .timedOut:
                    out.append(
                        Finding(
                            id: "location-unreadable:\(label)", severity: .critical,
                            title: "Xcode's \(label) location could not be checked: \(path)",
                            detail: "\(top) did not answer, so whether Xcode is writing into shadow data is unknown.",
                            path: path, remediation: "Reconnect the volume or wait until it answers, then re-run doctor.", evidence: "H3 / F6"))
                    continue
                case .value(let missing):
                    notMounted = missing
                }
                if notMounted {
                    out.append(
                        Finding(
                            id: "location-shadow:\(label)", severity: .critical,
                            title: "Xcode's \(label) location \(path) is on a plain directory, not a mounted volume",
                            detail:
                                "\(top) is not a mount point. Xcode is writing into the internal disk under a /Volumes path — shadow data forming right now.",
                            path: path, remediation: "Stop Xcode, reconcile \(top), reconnect the volume. See doctor's shadow-data finding.",
                            evidence: "H3 / F6"))
                }
            }
        }
        return out
    }
}
