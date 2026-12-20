import Foundation

/// The standard folders inside a vault (R6, ADR-0012), defined once and used everywhere: the app's default destination
/// folders, `vault init`, **Use This Drive** and the docs.
///
///     <volume>/XCodeVault/              the vault directory (`VaultVolume.relativeDirectory`)
///     <volume>/XCodeVault/DerivedData   Xcode's DerivedData location
///     <volume>/XCodeVault/Archives      Xcode's Archives location
///     <volume>/XCodeVault/Runtimes      simulator runtime installers (offload, export)
///
/// **Externalize Archives** (a migration) keeps the engine's own path under the vault directory, not these.
public enum VaultLayout {
    public enum Purpose: String, Sendable, CaseIterable, Codable {
        case derivedData = "DerivedData"
        case archives = "Archives"
        case runtimes = "Runtimes"

        public var folderName: String { rawValue }
    }

    /// `<vaultDirectory>/<folder>`.
    public static func path(_ purpose: Purpose, vaultDirectory: String) -> String {
        (vaultDirectory.hasSuffix("/") ? String(vaultDirectory.dropLast()) : vaultDirectory) + "/" + purpose.folderName
    }

    /// The vault's standard folder for `purpose`, at its current mount point; nil when it is not mounted.
    public static func path(_ purpose: Purpose, in vault: VaultVolumeCheck) -> String? {
        guard vault.isUsable, let mp = vault.currentMountPoint else { return nil }
        return path(purpose, vaultDirectory: vault.volume.vaultDirectory(atMountPoint: mp))
    }

    /// Creates every standard folder under `vaultDirectory` (each one only if missing) and returns their paths. A folder
    /// that cannot be created for lack of permission is reported with `OwnershipAdvice`, the same advice `vault init`
    /// gives for the vault directory itself.
    @discardableResult
    public static func createFolders(
        vaultDirectory: String, fileManager: FileManager = .default,
        mountPoint: String? = nil, expectedVolumeUUID: String? = nil,
        isMountPoint: @escaping @Sendable (String) -> Bool = { MountStatus.isMountPoint($0) },
        volumeUUID: @escaping @Sendable (String) -> String? = { MountStatus.volumeUUID(at: $0) }
    ) throws -> [String] {
        var created: [String] = []
        for purpose in Purpose.allCases {
            let dir = path(purpose, vaultDirectory: vaultDirectory)
            // Inside the vault directory, never through a symlink out of it.
            let inside: Bool
            do { inside = try contained(dir, in: vaultDirectory) } catch {
                throw VaultError("Cannot tell where \(dir) would be created: \(error). Nothing more was written.")
            }
            guard inside else { throw VaultError("\(dir) is not inside \(vaultDirectory). Nothing more was written.") }
            try reassertVault(mountPoint: mountPoint, expectedVolumeUUID: expectedVolumeUUID, isMountPoint: isMountPoint, volumeUUID: volumeUUID)
            do {
                try fileManager.createDirectory(atPath: dir, withIntermediateDirectories: true)
            } catch {
                var message = "Cannot create \(dir): \(error.localizedDescription)"
                if VaultDirectoryRefusal.isPermissionRefusal(error) {
                    message += "\n" + OwnershipAdvice.createVaultDirectory(mountPoint: vaultDirectory, relativeDirectory: purpose.folderName)
                }
                throw VaultError(message)
            }
            created.append(dir)
        }
        return created
    }

    /// Positive identity immediately before a write. A leftover `/Volumes/<name>` directory is the boot volume.
    static func reassertVault(
        mountPoint: String?, expectedVolumeUUID: String?,
        isMountPoint: @escaping @Sendable (String) -> Bool, volumeUUID: @escaping @Sendable (String) -> String?
    ) throws {
        guard let mountPoint, let expectedVolumeUUID else { return }
        let mounted: Bool
        if Scanner.ioNeedsBound(mountPoint) {
            switch BoundedIO.probe(path: mountPoint, timeout: BoundedIO.externalTimeout, { isMountPoint(mountPoint) }) {
            case .timedOut: throw VaultError("\(mountPoint) did not answer. Nothing more was written.")
            case .value(let answer): mounted = answer
            }
        } else {
            mounted = isMountPoint(mountPoint)
        }
        guard mounted else {
            throw VaultError("\(mountPoint) is no longer a mount point — the volume was unmounted. Nothing more was written.")
        }
        let observed: String?
        if Scanner.ioNeedsBound(mountPoint) {
            switch BoundedIO.probe(path: mountPoint, timeout: BoundedIO.externalTimeout, { volumeUUID(mountPoint) }) {
            case .timedOut: throw VaultError("\(mountPoint) did not answer. Nothing more was written.")
            case .value(let uuid): observed = uuid
            }
        } else {
            observed = volumeUUID(mountPoint)
        }
        guard let observed else {
            throw VaultError("Could not read the volume identity at \(mountPoint). Nothing more was written.")
        }
        guard observed.caseInsensitiveCompare(expectedVolumeUUID) == .orderedSame else {
            throw VaultError("\(mountPoint) is now volume \(observed), not \(expectedVolumeUUID). Nothing more was written.")
        }
    }

    static func contained(_ path: String, in root: String) throws -> Bool {
        if Scanner.ioNeedsBound(path) || Scanner.ioNeedsBound(root) {
            switch BoundedIO.probe(
                path: path, timeout: BoundedIO.externalTimeout,
                { (try? PathSafety.isContainedAllowingMissingParents(path, in: root)) ?? false })
            {
            case .timedOut: throw VaultError("\(path) did not answer. Nothing more was written.")
            case .value(let inside): return inside
            }
        }
        return try PathSafety.isContainedAllowingMissingParents(path, in: root)
    }
}

extension VaultLayout {
    /// I1: creates ONE standard folder of a registered vault — `folder` must be exactly `path(purpose, vaultDirectory:)`
    /// for one purpose. Nothing else is ever created; a folder chosen by hand is never passed here.
    ///
    /// N1 (fix round 2): before the mkdir, the vault must be the drive mounted here. `check` (default `VaultVerifier`)
    /// must report it verified or moved, at a mount point whose vault directory is `vaultDirectory` — mounted, the right
    /// volume UUID, the sentinel matching. The vault directory must be a real directory, not a symlink, resolve inside
    /// that mount point, and sit on a volume whose UUID (`volumeUUID`, read without following symlinks) is the vault's.
    /// Any refusal creates nothing. Ownership failures carry `OwnershipAdvice`.
    public static func createStandardFolder(
        _ folder: String, vaultDirectory: String, vault: VaultVolume, check: (VaultVolume) -> VaultVolumeCheck = { VaultVerifier().check($0) },
        volumeUUID: @escaping @Sendable (String) -> String? = { MountStatus.volumeUUID(at: $0) },
        isMountPoint: @escaping @Sendable (String) -> Bool = { MountStatus.isMountPoint($0) },
        fileManager: FileManager = .default
    ) throws {
        let refusal = "Nothing was created. The vault \(vault.volumeName) is not the drive mounted here; check the drive and preview again."
        guard Purpose.allCases.contains(where: { path($0, vaultDirectory: vaultDirectory) == folder }) else {
            throw VaultError("\(folder) is not a standard folder of the vault \(vaultDirectory). Nothing was created.")
        }
        let verified = check(vault)
        guard verified.isUsable, let mp = verified.currentMountPoint, vault.vaultDirectory(atMountPoint: mp) == vaultDirectory else {
            throw VaultError("\(vaultDirectory): \(refusal) (\(verified.state.rawValue): \(verified.detail))")
        }
        let type: FileAttributeType?
        if Scanner.ioNeedsBound(vaultDirectory) {
            nonisolated(unsafe) let fm = fileManager
            switch BoundedIO.probe(
                path: vaultDirectory, timeout: BoundedIO.externalTimeout,
                { (try? fm.attributesOfItem(atPath: vaultDirectory))?[.type] as? FileAttributeType })
            {
            case .timedOut: throw VaultError("\(vaultDirectory) did not answer. \(refusal)")
            case .value(let found): type = found
            }
        } else {
            type = (try? fileManager.attributesOfItem(atPath: vaultDirectory))?[.type] as? FileAttributeType
        }
        guard type == .typeDirectory else {
            throw VaultError("\(vaultDirectory) is \(type == .typeSymbolicLink ? "a symbolic link" : "not a directory"). \(refusal)")
        }
        let onVolume: Bool
        do { onVolume = try contained(vaultDirectory, in: mp) } catch {
            throw VaultError("Cannot tell where \(vaultDirectory) resolves: \(error). \(refusal)")
        }
        let found: String?
        if Scanner.ioNeedsBound(vaultDirectory) {
            switch BoundedIO.probe(path: vaultDirectory, timeout: BoundedIO.externalTimeout, { volumeUUID(vaultDirectory) }) {
            case .timedOut: throw VaultError("\(vaultDirectory) did not answer. \(refusal)")
            case .value(let uuid): found = uuid
            }
        } else {
            found = volumeUUID(vaultDirectory)
        }
        guard onVolume, let found, found.caseInsensitiveCompare(vault.volumeUUID) == .orderedSame else {
            throw VaultError("\(vaultDirectory) is not on the vault's volume \(vault.volumeUUID). \(refusal)")
        }
        let inside: Bool
        do { inside = try contained(folder, in: vaultDirectory) } catch {
            throw VaultError("Cannot tell where \(folder) would be created: \(error). Nothing was created.")
        }
        guard inside else { throw VaultError("\(folder) is not inside \(vaultDirectory). Nothing was created.") }
        try reassertVault(mountPoint: mp, expectedVolumeUUID: vault.volumeUUID, isMountPoint: isMountPoint, volumeUUID: volumeUUID)
        do {
            try fileManager.createDirectory(atPath: folder, withIntermediateDirectories: true)
        } catch {
            var message = "Cannot create \(folder): \(error.localizedDescription)"
            if VaultDirectoryRefusal.isPermissionRefusal(error) {
                message += "\n" + OwnershipAdvice.createVaultDirectory(mountPoint: vaultDirectory, relativeDirectory: (folder as NSString).lastPathComponent)
            }
            throw VaultError(message)
        }
    }
}

/// **Use This Drive** (R6): register the volume as a vault with the same validations as `vault init`, then create the
/// standard layout.
public enum DriveRegistration {
    /// The vault is registered in both cases; `foldersError` says the standard folders could not all be made (I2) — a
    /// distinct, partial outcome, never reported as "not registered".
    public struct Outcome: Sendable, Equatable {
        public var vault: VaultVolume
        public var folders: [String]
        /// Why the standard folders could not be created, with `OwnershipAdvice` when it was a permission refusal.
        public var foldersError: String?
        public var isComplete: Bool { foldersError == nil }
    }

    public static func useDrive(
        _ volume: Volume, folderName: String = VaultVolume.directoryName, registry: VaultRegistry = VaultRegistry(), journal: Journal = Journal(),
        isMountPoint: @escaping @Sendable (String) -> Bool = { MountStatus.isMountPoint($0) },
        volumeUUID: @escaping @Sendable (String) -> String? = { MountStatus.volumeUUID(at: $0) }
    ) throws -> Outcome {
        guard !volume.isNetwork else { throw VaultError("\(volume.volumeName) is a network volume; a vault must be a local disk.") }
        // ADR-0015: the folder is the user's to name; one folder directly in the drive's root, whatever was typed.
        if let problem = VaultFolderName.problem(folderName) { throw VaultError(VaultFolderName.message(for: problem) ?? "The folder name is not usable.") }
        if let uuid = volume.volumeUUID, let already = try registry.volumes().first(where: { $0.volumeUUID == uuid }), already.relativeDirectory != folderName {
            throw VaultError(
                "\(volume.volumeName) is already a vault, in the folder “\(already.relativeDirectory)”. Use that, or forget it first to choose another name.")
        }
        // A folder the user named is used only when it is absent, empty, or already this Mac's vault (ADR-0015).
        if let mp = volume.mountPoint, let uuid = volume.volumeUUID,
            let why = VaultFolderName.message(
                for: VaultFolderName.occupancy(of: mp + "/" + folderName, volumeUUID: uuid, host: HostFingerprint.current()), name: folderName)
        {
            throw VaultError(why)
        }
        let vault = try registry.register(volume, relativeDirectory: folderName, journal: journal, isMountPoint: isMountPoint, volumeUUID: volumeUUID)
        guard let mp = volume.mountPoint else { throw VaultError("Volume has no mount point.") }
        return outcome(vault: vault) {
            try VaultLayout.createFolders(
                vaultDirectory: vault.vaultDirectory(atMountPoint: mp), mountPoint: mp, expectedVolumeUUID: vault.volumeUUID,
                isMountPoint: isMountPoint, volumeUUID: volumeUUID)
        }
    }

    /// R8: the privileged step **Use This Drive** needs first, or nil when there is none. With ownership on, a volume's
    /// root keeps its real owner: a volume the user made is theirs, and `XCodeVault/` is created without root. A root
    /// the user cannot write to — root-owned — needs the helper's `createVaultDirectory`, which makes the folder and hands
    /// it to the user; registration then finds it there. Offered only where the helper accepts the volume
    /// (`VaultDirectoryRefusal.helperAccepts`) and only while the folder is known to be absent: never for a folder that
    /// is there, or that cannot be looked at.
    public static func vaultFolderHelperStep(
        _ volume: Volume, folderName: String = VaultVolume.directoryName,
        rootIsWritable: @escaping @Sendable (String) -> Bool = { access($0, W_OK) == 0 },
        folderIsAbsent: ((String) -> Bool)? = nil
    ) -> PrivilegedAction? {
        let folderIsAbsent = folderIsAbsent ?? { VaultDirectoryRefusal.folderState($0) == .absent }
        // The helper makes exactly one folder name, `XCodeVault`; any other name is made by the user (ADR-0015).
        guard folderName == VaultVolume.directoryName else { return nil }
        guard let mp = volume.mountPoint, let uuid = volume.volumeUUID, VaultDirectoryRefusal.helperAccepts(mountPoint: mp, volumeUUID: uuid) else {
            return nil
        }
        let writable: Bool
        switch BoundedIO.probe(path: mp, timeout: BoundedIO.externalTimeout, { rootIsWritable(mp) }) {
        case .timedOut: writable = true  // unknown is not "needs the helper"
        case .value(let answer): writable = answer
        }
        guard folderIsAbsent(mp + "/" + VaultVolume.directoryName), !writable else { return nil }
        return .createVaultDirectory(volumeUUID: uuid)
    }

    /// The registered vault and what creating its folders gave: the folders, or the error as a partial outcome.
    public static func outcome(vault: VaultVolume, createFolders: () throws -> [String]) -> Outcome {
        do {
            return Outcome(vault: vault, folders: try createFolders(), foldersError: nil)
        } catch {
            return Outcome(vault: vault, folders: [], foldersError: "\(error)")
        }
    }
}

/// A destination folder chosen by hand (R6's **Choose Another Folder…**): refused on a network file system.
public enum DestinationFolder {
    /// English prose when the folder is on a network file system; nil otherwise or when it cannot be read.
    public static func networkRefusal(_ fs: MountStatus.FilesystemInfo?) -> String? {
        guard let fs else { return nil }
        guard Volume.isNetworkFilesystem(fs.typeName) || !fs.isLocal else { return nil }
        return "\(fs.mountPoint) is a network volume (\(fs.typeName)). Choose a folder on a local disk: a network share disconnects with the network."
    }
}
