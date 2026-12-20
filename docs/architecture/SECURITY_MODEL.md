# Privileged Helper — Security Model

## Threat model summary

The helper runs with elevated privilege to perform mount/unmount and narrowly scoped
filesystem operations the GUI/CLI cannot do unprivileged. Assume an attacker controls
or can impersonate the unprivileged client and will try to use the XPC boundary to
escalate to arbitrary root filesystem access. The helper's job is to make that
impossible by construction, not by validation alone.

## Hard requirements

- **Allowlisted API only.** No arbitrary command execution, no arbitrary shell, no
  client-supplied arbitrary paths, no generic `rm`/`mv`/`mount`/`umount`.
- Every operation is a specific, narrow verb against a specific, approved resource,
  e.g.: mount an approved external-volume UUID at an approved XCodeVault mount point;
  unmount an approved volume; create an approved canonical mount point; query mount
  state; update a single, explicitly controlled `/etc/fstab` record (only if the
  chosen architecture requires it — prefer avoiding fstab edits entirely if possible);
  perform a narrowly scoped ownership/permission repair on an approved path; perform
  an approved transactional switch operation defined by the migration engine.
- Validate the calling application's identity appropriately for the XPC connection
  (code-signing requirement, not just PID/bundle-ID string matching).
- No operation accepts a free-form path string from the client that isn't first
  resolved against the approved catalog server-side (in the helper), not just checked
  client-side.
- Every privileged-helper change gets a security review before merge (this is a
  standing review gate — see `process/AGENTIC_ENGINEERING_SETUP.md`; the responsible
  role/agent must not be the same one that authored the change).

## Explicitly out of scope for the helper

Arbitrary filesystem browsing, arbitrary deletion, arbitrary process execution,
network access, anything not required by an approved migration/mount operation.

## Persistent state the helper keeps (issue #24)

The daemon was stateless until the fix for issue #24, and this section exists because a
reviewer pointed out that the change made that sentence false while the document still
said it. It now keeps one thing:

`/Library/Application Support/XCodeVault/helper-mount-history/<target>` — root-owned,
`0700` directory, `0600` files, one file per allowlisted cleanup target, contents
`wasMountPoint` or `wasPlainDirectory`. It records what the cleanup verb has observed at
that target so a plain directory where a mount point used to be is refused as shadow data
rather than deleted as a cache.

Properties this state has to have, and where each is enforced:

- **Reached by a guarded walk, never by a path.** `HelperMountHistory.openDirectory` walks
  from `/Library/Application Support` with `openat(… O_NOFOLLOW | O_DIRECTORY)` at every
  step, verifying through the descriptor that each component is a directory, is owned by
  whoever owns the anchor, and is not group- or other-writable. The first version used
  `FileManager` and inherited those properties from a stock macOS install instead of
  enforcing them; `FileManager.fileExists(atPath:isDirectory:)` also follows symlinks, so a
  symlinked component sent root's write wherever it pointed.
- **Its contents never reach a `.public` log field.** The read is size-capped and returns
  fixed reasons; the first version put the file's bytes in the refusal message, which
  `HelperAudit` emits `privacy: .public`, at unbounded length with interior newlines
  intact — log injection into a root-owned audit trail.
- **Failure to read it is not "never seen".** `ReadResult` has three cases. Absence of the
  store is absence; anything the walk rejects is `.unreadable`, which refuses. "Absence" means
  `ENOENT` and nothing else. It briefly also meant `ENOTDIR`, which looks harmless and is not:
  with `O_DIRECTORY` set, Darwin evaluates the type before the symlink rule, so a **symlinked**
  ancestor returns `ENOTDIR`, not `ELOOP` (measured on Darwin 25.6.0). Classifying that as
  absence turns a redirected store into "nothing was ever recorded here, proceed and delete".
  Anyone tempted to widen that test again should read `testASymlinkedAnchorComponentIsRefused‑
  RatherThanReadAsNeverSeen` first.
- **Failure to write it is reported, not swallowed.** Both call sites check the result. An
  unrecorded observation silently disables the guard for the following run.

**What `forgetMountObservation` leaves standing, stated plainly.** With that verb in the API,
the issue #24 guard is defeatable by any caller authorized to reach the XPC surface — so it
is a safety control against *accident*, not a security control against a hostile client. A
caller that satisfies the code-signing requirement and runs as an admin uid could already
call `removeRegenerableSystemDirectoryContents`; `forget` restores exactly that pre-#24
behaviour for one enum-named target and grants nothing beyond it. The confirmation that
would make it safe against a hostile client can only live in the client, which this threat
model assumes is attacker-controlled. Any client exposing this verb must require explicit
interactive confirmation naming the target.

It is **sticky on purpose**: nothing expires it, because an expiry would re-open the hole
on exactly the timescale a disconnected volume sits unplugged. `forgetMountObservation` is
therefore part of the allowlisted API rather than an omission — without it a user whose
vault volume is gone for good could never clean that cache again. It is gated and audited
like every other state-changing verb, because clearing the record re-enables a root
deletion, and it is a separate call so that no single message can both forget an
observation and act on having forgotten it.

Two consequences worth stating rather than discovering later:

- Uninstalling the app does not remove this directory. `packaging/homebrew/` zaps it, but a
  user who removes the app by hand leaves a root-owned directory behind.
- It is per-machine, not per-user, and it is not synced or backed up by design.

## The allowlist, and the one authorization the helper checks (R8, ADR-0014)

The XPC surface is four state-changing verbs and `version()`, read by `scripts/helper-invariants.sh` from
`XCodeVaultHelperXPC` itself: `removeRegenerableSystemDirectoryContents(target:)` and `forgetMountObservation(target:)`
(a closed enum), `createVaultDirectory(volumeUUID:)` and, since R8, `enableOwnership(volumeUUID:authorization:)`
(EXPERIMENTAL, rule 10). Each passes the administrator gate and is audited.

`enableOwnership` is the first verb that needs more than group membership, and the first that runs a program. Both
were forbidden in the helper; the maintainer approved a narrow exception on 2026-10-05, applied to both editor hooks
and held by `helper-invariants.sh` (mutation-tested by `R8HelperInvariantsTests`):

- **One process execution.** `posix_spawn` in `HelperCore/HelperDiskutil.swift` only, named once, on the constant
  `/usr/sbin/diskutil`; no `posix_spawnp`, no shell, no other absolute path, none of the routes around those rules
  (`dlsym`, `fork`, `@_silgen_name`, `addinherit_np`, `POSIX_SPAWN_SETEXEC`, the API bound to a value). The argv comes
  from a closed enum (`DiskutilInvocation`: `info -plist <UUID>`, `enableOwnership /dev/<diskNsM>`, and the
  argument-free `list -plist` and `apfs list -plist`): the UUID the helper's own parse, re-serialized; the disk the
  pinned mount entry's `f_mntfromname`, validated by `DiskIdentifier` (anchored, on bytes), passed as its `/dev/` path
  (fix round 7, L1) and re-verified immediately before the spawn. The lines that build it, the
  environment and the identifier's one assignment are pinned by the script. Environment: one PATH entry. stdin/stderr
  `/dev/null`, every other descriptor closed in the child, an empty signal mask and default dispositions, every setup
  call checked, output capped, a deadline after which the child is killed and reaped without blocking past it.
- **One right check, never on the helper's own reference.** `AuthorizationCopyRights` in
  `HelperCore/HelperAuthorizationRight.swift` only, exactly one call, on `clientRef` — the reference the client
  externalized, imported with `AuthorizationCreateFromExternalForm`, after a 32-byte length check, and freed with
  `.destroyRights` so the form works once. The null-reference
  and self-made-reference forms (CVE-2025-65842) remain forbidden: the daemon is root and would be told yes. The flags
  never allow interaction; `interactionAllowed` is forbidden anywhere in the helper.
- **Who defines the right.** `com.xcodevault.helper.enable-ownership`, with its own rule since fix round 4: `class
  user, group admin, timeout 10, shared false, allow-root false`. The stock `authenticate-admin` rule (timeout 0) made
  the helper's re-check fail with -60007 in the real-window test (H18); ten seconds covers that re-check only, the
  credential is never shared beyond the client's one reference (destroyed by both sides), and root never satisfies it.
  A password every call. The daemon writes it at startup and checks it on every call, because
  stock macOS lets any user *add* an undefined right: a definition that is not ours — another rule, an extra key, a
  writer other than `com.xcodevault.helper`, a writer requirement that does not name this build's team, a
  `default-prompt` that is not our text, or a `tries` that is not a whole number of at least 1 (authd adds 10000) — is
  rewritten and that call refused. The read-back check is pinned whole by `scripts/helper-invariants.sh` (fix round 5).
- **What the 10 seconds bound (fix round 5, F5).** `timeout 10` bounds this right only. The credential the client's
  reference holds after the password is an administrator credential, and while the reference lives it can satisfy
  other user-class admin rules evaluated against it, each up to its own timeout — `system.privilege.admin`, for
  example, is 300 s with `shared` false. The real limit is `.destroyRights` on both sides: the client destroys its
  reference when the call returns, and the helper frees its imported copy with `.destroyRights` after its one check.
  The H18 re-test checks, where feasible, that two clicks within 10 s both prompt and that a replayed external form is
  denied.
- **The client sends the credential only to a validated helper**: `version()` first on the same connection (replies are
  checked against the helper's requirement), then the password, then the verb.
- **A tripwire, not the control.** `helper-invariants.sh` and its mutation tests catch every route the reviews found,
  but a source lint cannot prove the absence of every encoding of a forbidden call; the mandatory helper-security
  review is the control.
- **The volume is the helper's to resolve — without touching it (fix round 6).** The helper never opens, stats or
  asks attributes of anything on the target volume: TCC refused the root daemon there in the H18 re-test ([LIKELY]).
  `diskutil info -plist <UUID>` gives the device node and mount point; the mount table must hold exactly one entry at
  that mount point and exactly one with that device node, and they must be the same entry (its `f_fsid`, type and
  flags are pinned, and must include `MNT_NOSUID` and `MNT_NODEV`); `diskutil list -plist` must list the UUID on
  exactly one volume; `diskutil apfs list -plist` must list the pinned disk exactly once with its `Roles` present and
  **empty** (fix round 7: `info -plist` carries no roles on macOS 26.7.1, so round 6's `Backup` check never fired).
  All of it is read again immediately before the command, the mount table last. No descriptor is held: the residual
  window is a device-node reassignment between that re-check and the spawn, which the reviews accepted, and which can
  land only on a `nosuid`, `nodev` mount. The command is given `/dev/diskNsM`, never a bare name a volume could also be
  called. Refused unless mounted, local, writable, external, APFS, not the boot volume or its container, not a disk
  image or virtual, without APFS roles (so not Time Machine) — and refused when a plist lacks a key those answers rest
  on. Verified afterwards from diskutil and the mount table: `GlobalPermissionsEnabled`, no `MNT_IGNORE_OWNERSHIP`, the
  same entry. `helper-invariants.sh` holds what the reader and the verb may call to a pinned allowlist.

`authenticate-admin` on this Mac: `allow-root = false`, `shared = true`, `timeout = 0` (read by the reviewer,
2026-10-05). Unmeasured until the user's signed run (H18): whether the helper's non-interactive check succeeds on the
client's freshly granted reference, the first call right after the definition is written, and TCC on the external
volume's root for the daemon.

## SIP

The helper must never disable, weaken, or instruct disabling of SIP, and must never
require it as a precondition for any documented flow. Never modify `/System`.

---

## Concrete implementation requirements (2026-09-05 research pass)

### Registration

> **Written and unit-tested (2026-09-28); `enableOwnership` ran live 2026-10-07 (H18).** `HelperClient` registers and unregisters the
> daemon through `SMAppService.daemon(plistName:)`, opens Login Items & Extensions for the approval, and
> calls the verbs over one connection per message, whose replies are checked against the helper's
> code-signing requirement — the replies, not the requests (xpc/connection.h:790-793; measured in-process
> 2026-09-28). M5 added a version handshake (`begin`) so a stale daemon cannot act on a verb first
> (ADR-0016). The app decides when through Core's
> `HelperApprovalFlow` and `PrivilegedActionRunner`, and offers any of it only to a
> build signed by a usable team that includes the daemon. Part F of the release runbook
> (`createVaultDirectory` under TCC, update over an older daemon) has not run (#30).
> `COMPATIBILITY_MATRIX.md` records that gap.

- Use **`SMAppService.daemon(plistName:)`** (macOS 13+). `SMJobBless` is deprecated as
  of macOS 13 and, per ADR-0001, we do not ship a parallel SMJobBless path.
- **Only `.daemon` runs as root**; `.agent` runs as the user.
- launchd plist at `XCodeVault.app/Contents/Library/LaunchDaemons/<name>.plist`. Pass
  the **full filename including `.plist`** (omitting it is a known cause of registration
  error 108). Use `BundleProgram` (bundle-relative) and `AssociatedBundleIdentifiers`.
  Do **not** carry over `SMPrivilegedExecutables` / `SMAuthorizedClients` — those are
  SMJobBless-era keys and mixing them is a known failure mode.
- Registration lands in `.requiresApproval`; the user must enable it in
  **System Settings ▸ General ▸ Login Items & Extensions**, and a daemon additionally
  requires admin authentication. Handle every `SMAppService.status` case in the UI.
- The registration is bound to the app bundle's location and signature — moving or
  deleting the app breaks it, and `brew uninstall` leaves a **stale BTM entry**. Ship an
  in-app uninstall that calls `unregister()`, plus a Homebrew `zap` stanza. Debug with
  `sfltool dumpbtm`.

### Client validation — the part where a bug is a local root escalation
- Use **`NSXPCConnection.setCodeSigningRequirement(_:)`** (macOS 13+), set **before
  `resume()`**. Apple DTS: it performs real certificate-chain validation; **do not
  hand-roll `SecCodeCheckValidity`** (TOCTOU exposure).
- **Never validate by PID.** `processIdentifier` → `SecCodeCopyGuestWithAttributes` is
  the classic PID-reuse/exec-race escalation. Audit token or the requirement API only.
- Never `return YES` unconditionally from `shouldAcceptNewConnection:`, and never call
  `AuthorizationCopyRights` with a NULL `AuthorizationRef` — that exact pair, plus a
  helper that execs attacker-controlled arguments, is **CVE-2025-65842** (any local user
  → root). Our allowlisted-verb design exists specifically to make that class impossible.
- Resolve and validate paths **inside the helper, after resolution**, against the
  approved catalog — symlink swap between check and use is the other half of the class.
  No shell interpretation anywhere: array-argument `posix_spawn` only.
- Include a version predicate in the requirement if the app can be downgraded.

### Privilege and TCC facts worth designing around
- **No entitlement exists or is needed** for an unsandboxed root daemon to mount. The
  App Sandbox is what blocks it (`system.volume.external.mount` authorization right).
- ~~**A root launchd daemon does not need Full Disk Access** — TCC is a user-level concept.~~
  **Struck 2026-09-27; kept so the reasoning that rested on it can be found.** It was a desk claim
  from the 2026-09-05 research pass, never measured here. H15 measured the opposite for root
  *processes*: inside `/Library/Developer/CoreSimulator/`, `mkdir`, `rm` and `mount_apfs` run as
  root failed with `EPERM` from a terminal without Full Disk Access and succeeded once that terminal
  had it. TCC applies to root. Whether a root **launchd daemon** — a different TCC context from a
  granted terminal — has that access is **unmeasured**. `enableOwnership` ran live (H18, 2026-10-07)
  and did not measure `Caches/dyld` (#30).
  ADR-0007 records what follows from it.
- ~~The **GUI app**, running as the user, is the part that hits TCC enumerating `~/Library`.~~
  Struck with the claim above: the app is not the only part TCC applies to. The split itself stands:
  app does UI and presentation, helper does privileged filesystem work ~~and can also
  serve size accounting if TCC bites~~ — struck too, because the helper cannot be assumed to read
  what TCC hides from the app. ADR-0007 records how the app asks for Full Disk Access instead.
- Whether `~/Library/Developer` is TCC-protected on macOS 26/27 is unverified — test on
  a clean VM before designing either way.
- Removable volumes have their own TCC category with **no API to preflight or request
  it** — see H6/E2; this may constrain the product regardless of mount path.
- **A root launchd daemon was refused access to an external volume's root** ([LIKELY], H18 re-test 2026-10-06): the
  helper's `getattrlist`/`open` on `/Volumes/<vault>` failed as the daemon, while the same code as the user found the
  volume. The denial was inferred, not observed (no log reached the session). Design consequence: the helper does no
  file access on an external volume; `enableOwnership` works from the mount table and diskutil only (ADR-0014, fix
  round 6). `createVaultDirectory`, which does open the volume, probably fails the same way on a removable volume —
  unmeasured, out of R8's scope; the app's Use This Drive only takes that helper path when the volume's root is not
  writable by the user, which it is on a volume with ownership on.

### Distribution
Developer ID for app *and* helper · inside-out signing (helper first) · hardened runtime
(avoid `disable-library-validation` — it lets an attacker-supplied dylib into a root
process) · `--timestamp` on every signature · notarize the **container**, staple the
`.app`/`.dmg`/`.pkg` · strip `com.apple.quarantine` xattrs before signing (Apple
requirement since 2025-02-18).

### Reference material (study, don't copy wholesale)
`trilemma-dev/SwiftAuthorizationSample` and `SecureXPC` for security reasoning
(SMJobBless-era); `alienator88/HelperToolApp` for SMAppService registration mechanics
**only** — its arbitrary-command design is the anti-pattern; `securing/SimpleXPCApp`
(archived) as a teaching repo for the vulnerability class. Apple's own SMAppService
sample is **agent-only, not a root daemon** — there is no well-audited reference
implementation for what we need, so the security review gate is not optional.
