import ArgumentParser
import Foundation
import XCodeVaultCore

struct Vault: ParsableCommand {
    static var configuration: CommandConfiguration {
        CommandConfiguration(
            abstract: HelpText.experimental(L10n.tr("cli.cmd.vault.abstract")), subcommands: [Init.self, Status.self, Forget.self],
            defaultSubcommand: Status.self)
    }
    struct Init: ParsableCommand {
        static var configuration: CommandConfiguration {
            CommandConfiguration(
                abstract: HelpText.experimental(L10n.tr("cli.cmd.vault.init.abstract", VaultFolderName.suggested)),
                discussion: """
                    Volume roots are usually root-owned. Until the privileged helper ships, pass --directory <subpath> \
                    to use a folder you can write, or create the default one with the command this prints when it fails.

                    It then creates the standard folders inside the vault directory: DerivedData, Archives and Runtimes \
                    (the destinations the app pre-fills). Exit status: 0 when done; 3 when the vault was registered but those \
                    folders could not be created (the message says why and what to run); 1 when it was not registered.

                    Note --directory is a client-side choice: the privileged helper can only ever create \
                    \(VaultVolume.directoryName), so any other directory has to be created by you.

                    EXAMPLES:
                      xcodevaultctl vault init /Volumes/MyDrive
                      xcodevaultctl vault init /Volumes/MyDrive --directory Developer/Vault
                      xcodevaultctl vault status
                    """)
        }
        @Argument(help: "Mount point, e.g. /Volumes/MyDrive") var mountPoint: String
        @Option(
            name: .long,
            help:
                "Vault directory relative to the volume root (default: \(VaultFolderName.suggested)). Create it yourself (or let the app do it) — see the discussion."
        ) var directory: String = VaultFolderName.suggested
        func run() throws {
            let found = try VolumeDiscovery.enumerate()
            guard let v = found.volumes.first(where: { $0.mountPoint == mountPoint }) else {
                // Not "no volume" when diskutil could not read some (2026-10-18): that one may be it.
                guard found.unreadable.isEmpty else {
                    throw ValidationError(
                        "No volume read at \(mountPoint), and diskutil could not read \(found.unreadable.count) volume(s) "
                            + "(\(found.unreadable.joined(separator: ", "))). Try again in a moment.")
                }
                throw ValidationError("No mounted volume at \(mountPoint). See `xcodevaultctl volumes`.")
            }
            let q = VolumeQualification.evaluate(v)
            for w in q.warnings { print("! \(w)") }
            if directory.hasPrefix(".TemporaryItems") { print("! .TemporaryItems is purged by macOS — fine for experiments, not for durable storage.") }
            let vv = try VaultRegistry().register(v, relativeDirectory: directory)
            print("Registered \(vv.volumeName) (\(vv.volumeUUID)) at \(vv.lastVaultDirectory).")
            // The standard layout (R6, `VaultLayout`): the folders the app pre-fills as destinations. The vault is
            // registered either way; folders that cannot be made are a distinct outcome with its own exit code (I2).
            let outcome = DriveRegistration.outcome(vault: vv) {
                try VaultLayout.createFolders(
                    vaultDirectory: vv.vaultDirectory(atMountPoint: mountPoint), mountPoint: mountPoint, expectedVolumeUUID: vv.volumeUUID)
            }
            for folder in outcome.folders { print("  \(folder)") }
            if let why = outcome.foldersError {
                print("! Registered; the standard folders could not be created.\n\(why)")
            }
            let code = Self.exitCode(outcome)
            if code != 0 { throw ExitCode(code) }
        }

        /// Exit 0 when the vault and its standard folders exist; `foldersNotCreated` (3) when the vault was registered but
        /// the folders could not be made. Any refusal to register is the usual failure (1).
        static let foldersNotCreated: Int32 = 3
        static func exitCode(_ outcome: DriveRegistration.Outcome) -> Int32 {
            outcome.isComplete ? 0 : foldersNotCreated
        }
    }
    struct Status: ParsableCommand {
        static var configuration: CommandConfiguration {
            CommandConfiguration(abstract: HelpText.experimental(L10n.tr("cli.cmd.vault.status.abstract")))
        }
        @OptionGroup var global: GlobalOptions
        func run() throws {
            let checks = try VaultVerifier().checkAll()
            try emit(checks, json: global.json) {
                if checks.isEmpty { return "No vault volumes registered. `xcodevaultctl vault init /Volumes/<name>`\n" }
                return checks.map { "\($0.state.rawValue.uppercased())  \($0.volume.volumeName)  \($0.volume.volumeUUID)\n    \($0.detail)\n" }.joined()
            }
        }
    }
    struct Forget: ParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: HelpText.experimental(L10n.tr("cli.cmd.vault.forget.abstract"))) }
        @Argument var uuid: String
        func run() throws { try VaultRegistry().forget(uuid: uuid); print("Forgot \(uuid).") }
    }
}
