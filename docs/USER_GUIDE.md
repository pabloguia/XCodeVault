# XCodeVault user guide

What each part of XCodeVault shows or changes on your Mac, and how to undo what it changes. What
the project is, and how far along it is, is in the [README](../README.md).

Commands are written `xcodevaultctl …`; from a source build that is `.build/debug/xcodevaultctl …`.
Every read command accepts `--json`.

## Permissions: which, when, why, and how the app asks

By design ([ADR-0007](adr/0007-permissions-asked-at-need.md)), XCodeVault asks for a permission only
at the moment an action needs it; the last column of the table says what this build does. Nothing is
asked for up front: the first run scans, shows, and changes nothing, and asks for Full Disk Access only
if that scan was refused. XCodeVault never asks for your password
itself, never runs `sudo`, and never opens a root shell. Where macOS allows it, asking means one
system prompt, not a command for you to paste.

| Permission | Asked for when | Why | How XCodeVault asks | In this build |
|---|---|---|---|---|
| **Full Disk Access** | A scan could not read some folders because macOS privacy protection refused it, or could not fully read a size | Those folders' sizes are missing from the totals until it is granted | It opens System Settings ▸ Privacy & Security ▸ Full Disk Access. You switch it on; when you come back, the app notices and scans again. Code cannot grant this permission, so the app never tries | `xcodevaultctl permissions` reports it. The app asks when a scan was refused, and its Access screen shows the state (built and unit-tested; not yet exercised on screen) |
| **Privileged helper** — a background item that runs as root | You choose an action that needs root: creating the vault folder on a drive whose top folder belongs to root, or turning ownership on for a drive (both experimental). Emptying the CoreSimulator dyld cache is not offered by this release (ADR-0016): the app shows the manual route | Those paths belong to root. The helper can do only a fixed list of actions, on paths it resolves itself | A one-sentence sheet with **Allow**. macOS then asks you to approve the helper once, in System Settings ▸ General ▸ Login Items & Extensions, with an administrator password — macOS's prompt, not XCodeVault's | A source build's helper row says "Not in this build" and shows what to do instead: the helper needs a signed build that includes it, and none is released yet. `enableOwnership` has run live on the operator's drive (H18, 2026-10-07). Part F (`createVaultDirectory` under TCC, update over an older daemon) has not (issue #30). Where there is a manual route, `vault init` and `doctor` print the command for the vault folder; the dyld cache stays listed, not cleaned |

Three details that are easy to get wrong:

- **Full Disk Access is granted per app.** For `xcodevaultctl`, macOS decides by the app you run it
  from — usually your terminal — so that is the one to switch on: H15 recorded a grant to one
  terminal app that did not reach a process started another way. For `XCodeVault.app` itself this
  is unmeasured: signed draft candidates exist, and Full Disk Access on the app has not been recorded.
- **The tools an app starts work inside its grant** — the same rule that makes your terminal's grant
  reach the commands you run in it (H15). `XCodeVault.app` starts system tools, and the developer tools
  `xcrun` resolves for the Xcode chosen with `xcode-select` — through `xcrun`'s own per-user cache, which
  it trusts as every developer tool does. It ignores `DEVELOPER_DIR`, `TOOLCHAINS` and `SDKROOT`.
  `xcodevaultctl` keeps your environment: it is your terminal's grant, and your choice. Neither runs
  anything from another copy of Xcode it finds, only from the one `xcode-select -p` names: the others
  are read, not run (ADR-0009).
- **Whether the helper itself needs Full Disk Access is unmeasured.** Emptying the dyld cache needed
  root *with* Full Disk Access when it was measured from a terminal (H15). The helper runs as a
  launchd daemon, which is a different context. `enableOwnership` has run live (H18); whether the
  daemon has Full Disk Access for `Caches/dyld` is still unmeasured (issue #30).

Nothing else is requested. macOS itself may ask about removable volumes the first time an app
touches one — a system category with no API to check or request it in advance. Whether macOS asks
this of XCodeVault has not been observed or measured.

## The app

The app shows the same numbers and runs the same checks as the command line, in the language macOS uses for it
(English, Brazilian Portuguese, Spanish, Japanese or Simplified Chinese; every translation except English is still
awaiting native review). Rescan with ⌘R (View menu); ⌘1–⌘5 open the Save Space views. The sidebar has two groups: **Save
Space** — what you can reclaim, and how — and **Details** — everything the scan, the doctor and the journal recorded. The
toolbar's **Back** (⌘[) and **Forward** (⌘]) chevrons move through the screens you visited, like a browser's. The window's
subtitle shows the Mac and its internal disk, or "Scanning…" while a scan runs. When an action finishes, its result shows
in a line above the screen until the next action or its ×; an error says what failed and why.

### Save space

**Plan** (first in the sidebar, ⌘1; the app opens on it while something can be done) is the best path for this Mac as
numbered steps: choose a drive, prepare it, use it as your vault, move what can move, check health. The header says how
much can be freed — "Up to 64 GB can be freed on this Mac; 18 GB is already done." — and splits it by what happens to
each item. Each item is counted once, from the same scan as the Overview. What deleting simulator devices would free is
not in that number: it is on its own line, because what you made in them is lost. Every step shows its state, with a
word as well as a symbol: **Done**, **Next**, **Partly available** (deleting works now; the rest waits for the vault),
**Blocked** (with the reason) or **Not needed**. One button is prominent: the next thing to do.

The plan is worked out again every time from what the app reads — the scan, the drives, the vault, Xcode's locations,
the whole journal and Health — and nothing about it is saved (ADR-0013). A step is done because the Mac shows it done;
plug a drive in and the steps change. When your vault cannot be used, step 1 says why: not connected; a different
volume mounted where it should be; or shadow data — files on this Mac where the vault mounts — with its size and a
pointer to Health. The Plan runs nothing: every button opens the sheet or screen that already does that job, with its
own review and confirmation. It never proposes erasing a drive, and a preparation sheet opened from it offers no erasing
option; erasing is only in Drives.

The move step lists each item with its size and one of five outcomes. The line above the items says which need the
drive connected and which leave their only copy on it.

- **Runs from the drive** — keep the drive connected while you work. *New builds go to the drive* sets Xcode's
  DerivedData location (new builds only). The Run sheet offers two layouts. **Whole DerivedData folder on the drive**
  puts everything, including built test products, on the external volume; My Mac framework tests can fail to load a
  test bundle from there, and the sheet asks you to confirm that. **Keep test products on this Mac** leaves those
  products on this Mac and puts DerivedData, intermediates, the index and the module cache on the drive. My Mac
  framework tests were measured to pass only with that split, once, with `xcodebuild` on one Intel Mac. Saving it in
  Xcode's Locations settings was not part of that measurement, a project's own location settings can override it, and
  a disconnected drive has not been tested. It stays **Experimental**. The command is
  `locations set-derived-data-split`. *New Archives* is unchanged.
- **Moved to the drive** — *Existing Archives* are copied and verified; the original is removed only after that, when
  you confirm it.
- **Parked on the drive** — a simulator runtime. It comes back to this Mac only when you restore it, and that needs the
  drive. Runtimes parked earlier are listed as done, from the whole journal, until one is restored or installed again.
- **Deleted here, rebuilt on demand** — caches, and *Old DerivedData on this Mac*: moving the location does not delete
  the builds already here, so they are their own item, freed by deleting them. Never Archives.
- **Deleted; you recreate it yourself** — simulator devices, marked "Deletes the apps' data": nothing recreates them.

Steps and items marked **Experimental** are; the mark stays until the strategy is verified.

**Overview** draws the internal disk as one bar: other data, developer data split by the way each item can be
reclaimed, and free space. Under it are three cards, one per way of reclaiming space, each with whether the space
comes back or stays free, an "up to" amount (or, when some folders could not be read, "at least"), how much of it is
verified, and **Review**, which opens that way's view; what it promises and what undoing it costs are in the title's
tooltip and at the top of that view. The cards are alternatives for the same files — DerivedData, for example, can be deleted *or* moved — so they
overlap; the total under them counts each file once. The bar counts each item once too, under its main option.
Simulator runtime images that `simctl` measured but the catalog does not count yet are on their own line. The Overview
also shows at most one access row (see [How access is asked for](#how-access-is-asked-for)), scan warnings, and doctor
findings of error severity or worse, with **Show in Health**.

What each way costs to undo:

| Way | What it frees | Cost to undo | In the app |
|---|---|---|---|
| **Delete — comes back on demand** (Temporary) | Space now; it grows back as Xcode rebuilds or downloads it again | Rebuild or re-download time. Simulator devices are the exception: deleting one deletes its apps and their data, and they do not come back | **Delete** deletes the rows you select (see below) |
| **Park on an external drive** (Temporary) | Space until you bring it back: a verified copy waits on your vault drive | Copy it back when you need it — no download | **Park** shows the commands; **Run…** runs them in the app (see [Running a command from the app](#running-a-command-from-the-app)) |
| **Run from an external drive** (Permanent) | Space for good: the data lives on the external drive and stops growing on this Mac | Nothing to download, but the drive must be connected while you work | **Run Externally** shows the commands; **Run…** runs them in the app |

Everything that stays on this Mac — Archives among it, which nothing here ever offers to delete — is counted in the
bar, never in a card.

In **Park** and **Run Externally**, a command that takes a folder (`<dir>`) shows a second line under it: the same
command with your vault's standard folder filled in, for example
`xcodevaultctl locations set-derived-data /Volumes/PABLO/XCodeVault/DerivedData`. **Copy Command** then copies that
filled-in command. With no usable vault, the second line says so and **Show Drives** opens Drives, where a drive can be
prepared or used.

| View | What it shows | What it changes | How to undo |
|---|---|---|---|
| Delete | The cleanup plan — regenerable data only, grouped by category, with the cost to undo each row and its notes (*Experimental*, and what a row lacks when it needs root). Select rows, then **Delete Selected…** (with nothing selected the footer says "Select items to delete." and the button is dimmed; or ⌘⌫, or right-click ▸ **Delete Selected…**; right-click also has **Show in Finder** and **Copy Path**); the confirmation shows the exact count and what undoing costs for exactly those rows. **Move to Trash** is on by default. Above the table, the helper's row when a row needs root. Below it, in one panel folded by default (open when the table is empty): the planner's warnings, the CoreSimulator dyld cache (*experimental*) with its own control, the rows another tool deletes (simulator devices and runtimes) with **Copy Command** — and, for runtimes, **Run…** — and what the planner skipped, and why | Deletes the selected rows, or moves them to the Trash (the default). Simulator device sets (XCTest devices, Playground devices, SwiftUI Preview data) are first emptied with `simctl --set … delete all`, so only their emptied folder reaches the Trash. Rows that need root are never deleted by **Delete Selected…**. The dyld cache needs the privileged helper and its own confirmation. The rows another tool deletes are never deleted by **Delete Selected…**: **Copy Command** puts the command on the clipboard, and you run it — or, for a runtime, **Run…** runs `runtime delete` in the Run sheet | From the Trash, before you empty it — except those simulator devices, which are gone once `simctl` deletes them, and the dyld cache, which the helper deletes outright. Otherwise Xcode regenerates the data — see [Why did the space come back?](#why-did-the-space-come-back) |
| Park | The categories that can be parked, each with its size, markers, the command, **Copy Command** and **Run…**, and the vault drive's state: none registered, not connected, connected but not usable, or ready. A migration that was interrupted shows a banner with the commands that recover it | **Copy Command** copies the command for Terminal. **Run…** opens the Run sheet (below): Archives are copied to the vault and verified, the originals kept; a runtime is offloaded (deleted here, its installer kept on the drive) | Archives: nothing to undo until you remove the originals, a separate step. Runtime: import its installer again |
| Run externally | The categories that can run from an external drive, with the same rows | DerivedData and Archives: Xcode's folder setting, with **Undo**. Runtime Library: exports an installer | **Undo** in the sheet resets Xcode to its default folder; an exported installer is a file you can delete |

### Running a command from the app

**Run…** opens a sheet in three steps. Every step goes through the same Core code as the command line, and everything
it changes is journaled and shows in History.

1. **Review.** The choices the command line took as flags are controls: the **Destination** (the ready vaults, each
   with its verdict, said once there; the only ready one is chosen for you). When the chosen vault's drive has a
   recommended fix — a case-sensitive vault such as PABLO — a button beside the picker says what it does, such as
   **Add a Case-insensitive Volume…**. Drives that can be used or need preparation are listed under the picker, each
   with a button that says what it does (**Use This Drive…**, **Add a Case-insensitive Volume…**, **Erase the
   Volume…**); each opens its own sheet and comes back here when it closes. Then a folder — shown once, in full,
   filled in with the vault's standard folder (`XCodeVault/DerivedData`, `XCodeVault/Archives` or `XCodeVault/Runtimes`; Externalize
   Archives keeps its own path; created by the run if missing) and changed with **Choose Another Folder…** (a network
   share is refused), the runtime, the platform, and for DerivedData the checkbox "I
   understand that unit tests may fail for projects built there" (`--i-understand-tests-may-fail`). The sheet shows
   where the data comes from and goes, its size, what undoing it costs, Core's warnings, and the experimental badge
   where the strategy is experimental. A review longer than the sheet scrolls; the buttons stay at the bottom. Anything
   that stops it — Xcode running, the vault offline, too little space, no
   installer in the library yet, and for an offload or a runtime deletion a simulator, `simctl` or a test run still
   running — disables the button and says why, in words at the bottom left of the sheet, beside **Check Again**, which
   reviews it again once that has changed. For an offload
   whose library has no installer,
   **Export Installer First** runs the export in the same sheet and comes back to the offload.
2. **Confirm.** One button, bottom right, whose title is a short verb for the action, such as "Copy 18 GB of Archives
   to PABLO" or "Use This Folder" (the folder is in the review above it, never in the button). When it deletes
   something on this Mac it is styled as destructive and is not the default: Return cancels, and Escape closes the
   sheet too.
3. **Running.** The stage (checking, copying, verifying, deleting, exporting, applying), a progress bar — measured
   while copying to the vault, otherwise moving without a measure (an export shows only the time elapsed: whether its
   folder grows during the download has not been measured) — and the time elapsed. **Show Details** opens the live
   log: each command as it runs and everything it prints, following the newest line while **Follow output** is on.
   **Copy Log** copies it; the whole log is also kept in a file whose path the sheet shows, also after it ends. It
   cannot be stopped from the app once it starts, and there is no rescan while it runs. Quitting depends on what it is
   doing: while it copies, verifies or removes an original, exports an installer or offloads a runtime, the app offers
   only **Keep Running** — stopping there would leave a half-written copy, an export nobody has tested stopping, or an
   offload whose runtime may already be gone while its record says it failed. While it deletes a runtime (Delete) or
   changes a folder, **Stop and Quit** stops the command, waits for it to end, records the
   operation as failed, and then quits.

When it ends the sheet says what happened, with **Show in History**. After Archives are copied and verified, **Remove
Original…** frees their space on this Mac: it needs the checkbox "I confirm deleting non-regenerable data (Archives)"
and a confirmation, compares the original with the vault copy again, and deletes nothing if they differ. **Remove
Original…** is offered only in this sheet: once you close it, the originals stay where they are, and neither the app
nor `externalize` removes them later (`externalize` refuses because the vault copy already exists) — delete them
yourself once you have checked the vault copy, or keep both. After a folder change, **Undo** puts back the folder Xcode used before, or resets it to the default when it
used the default; the button says which. If a copy fails, the originals are untouched; when part of the copy may still
be on the vault, the sheet and the banner give the `migration abort <id>` command that removes it. One operation runs
at a time. Restoring from the vault, and resuming or aborting an interrupted migration, are still command-line only:
the banner gives the commands.

### Details

| Screen | What it shows | What it changes |
|---|---|---|
| Storage | A chart of the size in each option — each bar's name spelled out in full, wrapping rather than cut when a translation is long, with its size after the bar — for items on all drives (its symbol, name and size; each item counted once, so a per-device breakdown and a symlink are listed but not added). Click a bar to show only that option's rows; ⌘-click a bar, or turn on the filter chips under the chart (a checkmark and a blue outline when on), to show several. While anything narrows the table, "Filtering: Delete and Park" and **Show All** say so; **Show All** clears it. The search field in the toolbar finds rows by name or path, together with the options. The Overview's bar counts only the internal disk, so its amounts can be smaller. Below it, every storage item the scan found, largest first, sortable by any column: size, option, category, outcome, strategy (by name, with its *Experimental* badge) and path; symlinks and mount points are marked with a symbol and a word. Right-click a row for **Show in Finder** and **Copy Path** | Nothing |
| Simulators | A chart of every measured runtime and device, coloured and marked by kind (runtime or device), labelled by its full name and with its size after every bar; one not measured has no bar, and a line under the chart says how many. Click a bar to select its row in the table below and scroll to it; **Clear Selection** clears it. One table, in two sections: the installed simulator runtimes with their total, then the simulator devices with the size of their data and their total — each device's data folder as `simctl` reports it, so it can differ from the Delete view's "Simulator devices" row, which measures the whole `Devices` folder. Columns: size ("Not measured" when the scan did not measure it), name, version or runtime, state ("Mounted" for a runtime whose image is), path; "—" where `simctl` gave nothing. It sorts by any column, and the search field finds rows by name, runtime or path | Nothing: runtimes and devices are deleted with `simctl`, whose commands the Delete view lists |
| Drives | One row per drive — the running system's System and Data volumes as one "Internal disk (boot)" row, marked only "Boot volume" — with whether it can be a vault (what stops it shown, warnings folded behind their count) and, on a registered vault's own row, one verdict: Ready, Ready with warnings, Needs attention (the drive no longer qualifies) or Can't be used, with why under it. Each drive whose size was measured has a bar of its space: other data, the developer data the scan found on it by way of reclaiming, and free space, with a legend that names each part and its size. On a vault the bar shows what the scan found there; XCodeVault's records keep no sizes of what was placed on it. Registered vaults that are not connected have a section of their own | See **External drives** below |
| Health | A line of counts by severity ("1 warning · 3 info"), then one card per doctor finding, most severe first, then largest: the severity as a symbol and a word, the title, one short sentence, the size when the finding has one, and the fix — or, where the privileged helper can fix it (the vault folder a drive refused), its control. **Details** unfolds the full explanation, the per-device sizes, why `clean` does not offer it, the whole fix, the path and the evidence. The findings' own text stays English | Nothing by itself: the doctor proposes, it never applies a fix. The control, where it is a button, creates the vault folder through the helper; remove the folder if you no longer want it |
| History | A table, one row per operation — not one per journal record — in sections by the day it started (Today, Yesterday, then the date), newest first, the newest 100: the time, a badge for its kind (a symbol, a color and a short name: Cleanup, Runtime deleted, Runtime parked, Runtime export, Runtime import, Migration, Xcode location, Drive preparation, Privileged helper, Other), its state as a symbol and a word (Completed, Failed, Interrupted, Rolled back, Skipped, Planned — recorded but never started), the summary — whole in its tooltip, with how it ended — and the size when one was recorded. **Interrupted** means the journal records a start and no end, as `xcodevaultctl doctor` counts it; an operation another `xcodevaultctl` is running at that moment shows so too until it ends. A failed or interrupted row shows how it ended under its summary; every step of an operation, such as which path a
cleanup could not delete, is in `xcodevaultctl journal`. The kinds menu ("All Kinds", or "3 of 5 Kinds") hides kinds; **Show All**, inside it,
brings them back. Right-click ▸ **Copy Summary** copies the selected rows' summaries. The summaries are the journal's own English | Nothing |
| Permissions | One row per permission — Full Disk Access and the privileged helper — each with its state as a symbol and a word ("Off" with a neutral symbol when nothing needs it), one sentence of why, and one button | See below |

### External drives

*Experimental (R6, ADR-0012).* Drives lists every external disk the Mac sees — USB sticks, external SSDs and hard disks,
not internal disks or disk images — and refreshes on its own when one is connected or ejected. Each has one verdict, in
words beside a symbol:

| Verdict | Meaning | What you can do |
|---|---|---|
| Ready — a vault | A registered vault is on it and usable | Choose it as a destination |
| Can be used | One of its volumes qualifies (APFS, writable, ownership on) | **Use This Drive…**, or prepare it anyway |
| Needs preparation | Nothing on it qualifies, and an option can fix that | The options below |
| Can't be used | An internal disk, the boot disk, a disk image, a Time Machine disk, read-only media — or nothing can fix it | Nothing; it says why |

**Preparation options**, least destructive first, every one marked *Experimental*. Only **Add a Case-insensitive
Volume…** has been seen to work on a physical USB disk (H17, 2026-10-04); the partition and erase options have been
verified on disk images only:

Each option is a button with a short title; the line under the buttons says which one is recommended and what the Erase
options delete.

1. **Add a Case-insensitive Volume…** (erases nothing) — a new volume in the disk's APFS container (`diskutil apfs addVolume`). The
   recommended fix when the existing volume is case-sensitive or ignores ownership. You can limit its size.
2. **Add a Case-insensitive Partition…** (erases nothing), in the free space — on a GUID-partitioned disk with at least 1 GB that no
   partition uses (`diskutil addPartition`).
3. **Erase “<volume>”…** — only that volume becomes APFS; the disk's other partitions stay (`diskutil eraseVolume`).
4. **Erase the Disk…** — the whole disk: GUID partition map and one APFS volume (`diskutil eraseDisk`).
5. **Ownership off** — **Turn On Ownership** (Experimental): in a signed build that includes the privileged helper, one
   click. macOS asks for your administrator password every time; the helper checks the volume is an external APFS one it may
   change and runs `diskutil enableOwnership` on it, then the drives are read again. The first time, the app installs the
   helper and you approve it in System Settings ▸ General ▸ Login Items & Extensions. Cancelling the password dialog
   changes nothing. If the build cannot use the helper, the helper was not approved, or turning it on did not work, the
   row says why and offers the manual route instead: **Show in Finder**, then **File ▸ Get Info** and turn off "Ignore
   ownership on this volume" (Finder asks for your password), or **Copy Command** for `sudo diskutil enableOwnership` in
   Terminal.

The sheet asks for the volume name (default `XCodeVault`) and whether it is case-sensitive (off, and recommended off),
and shows the exact `diskutil` command with **Copy Command**. The name is only a name, not a path: when you add a volume
or a partition, the sheet says where it will appear ("Will appear as /Volumes/XCodeVault") and, if a volume of that name
is already mounted, warns that macOS would mount the new one as "XCodeVault 1" and suggests another name. An erase lists every volume it destroys with how much each
holds, and its button stays disabled until you type the disk's name (or the volume's) exactly; Return cancels and Escape closes the sheet. Erasing
is never offered on a disk that holds a registered vault or a Time Machine backup, nor on an internal or boot disk, nor
while an HFS+ partition or a file system macOS does not name is unmounted on it, nor while it has a CoreStorage
partition (any of them might be a Time Machine backup: mount an unmounted one so XCodeVault can check; a CoreStorage
one, the old encrypted backup layout, can only be erased in Disk Utility, by you). A partition macOS cannot read at all
(a Linux one, say) can be erased, and the confirmation names its type, since it cannot show what it holds. No
change at all is offered on a disk that holds another macOS installation, or on one where `diskutil` could not read a
volume — whatever that volume is, XCodeVault cannot tell, so try again in a moment; a new
partition is never added to a disk that holds a vault, because rewriting the partition map remounts the disk. On a USB
stick with no recognised file system the confirmation also says the disk can't be told apart from another of the same
model. If the disk is swapped or changes while the sheet is open, the sheet says "The disk changed. Close this and
preview again." and will not run; anything you had typed is cleared.
Right before running, XCodeVault reads the disks again and refuses if the disk is no longer the one you reviewed ("the
disk changed"). Nothing runs after an erase without its own confirmation; the app never asks for your password and
never retries with privileges — if `diskutil` refuses, the log has the command to run yourself. It cannot be stopped
once it starts, so quitting waits for it. Every run is in History as *Drive preparation*.

**A vault that is case-sensitive** (or ignores ownership) — for example a drive formatted Case-sensitive APFS and
registered with `vault init` — stays *Ready*, and its row also offers **Add a Case-insensitive Volume…**, the recommended
option: a new case-insensitive `XCodeVault` volume in the same container. Erasing it is never offered ("Erasing
or repartitioning is blocked: this disk holds a vault"). **Prepare…** in the Run sheet opens that recommended option
too, rather than registering a case-sensitive volume.

**A new volume ignores ownership.** macOS creates an external volume with "Ignore ownership on this volume" on, so the
`XCodeVault` volume you just added does not qualify yet. The drive's row then recommends turning ownership on for it —
**Turn On Ownership** is the row's main button in a signed build with the helper (otherwise **Show in Finder**, with
**Copy Command** beside it and the reason) — and no longer recommends another new volume (that would add a second volume
with the same problem). In the Plan this is step 2, "Turn on ownership for XCodeVault", with the same button. After the
click the drives are read again by themselves; after a change in Finder, press ⌘R (or the toolbar's refresh). Step 2 is
then done, and step 3 offers **Use This Drive…** for `XCodeVault` — registered as a second vault. Your existing vault
stays registered and nothing on it moves. While ownership is being turned on, quitting offers only **Keep Running**.
Every click is in History as *Drive preparation*. If the volume's top folder belongs to root rather than to you, **Use
This Drive…** offers **Create Vault Folder** first: the helper makes `XCodeVault` and hands it to you.

**Copy Command** on a Run Externally row copies two lines when you have a vault: the template, commented with `# `, then
the command filled with the vault's folder. Without a vault it copies the template.

**Telling buttons from labels** (R7-B, `docs/design/DESIGN_SYSTEM.md`). Everything you can click has a border: secondary
actions are grey bordered buttons, and each screen, sheet or drive row has at most one filled blue button, its main
action. A disabled button is dimmed and the reason is written next to it, never only in a tooltip. Markers such as
*Experimental*, a History row's kind or "Acts immediately" are labels — a symbol and a word in grey, with nothing around
them — and never respond to the pointer. Filter chips (Storage) are outlined capsules with a checkmark when on. A status
is always a symbol and a word: only the symbol is colored.

When adding a volume or a partition succeeds, the result offers **Use This Drive…** for the new volume. It opens its own
review and registers nothing until you confirm there; nothing is chained after a preparation.

**Use This Drive…** registers the volume as a vault (the checks of `vault init`) and creates the standard layout:

    <volume>/XCodeVault/DerivedData
    <volume>/XCodeVault/Archives
    <volume>/XCodeVault/Runtimes

If the vault is registered but a folder cannot be created (usually ownership), the sheet says "Registered; the standard
folders could not be created" with what to run; `vault init` prints the same and exits 3. A vault registered before
these folders existed needs nothing: when the Run sheet's destination is its standard folder and the folder is missing,
the review says "Will create folder …", and the run creates that one folder first and logs it. A folder you choose with
**Choose Another Folder…** is never created; it has to exist.

Whether these commands run without your password was measured on disk images only (H17); on a physical disk it is
expected but unmeasured.

### How access is asked for

Access is asked for where it matters, and in one place you can always open: the **Permissions** screen. The Overview shows
the one row that holds back something the scan measured — Full Disk Access when folders could not be read, the helper
when rows only root can delete wait on it and this build can reach it — and the Delete view shows the helper's row above its table when a row in it
needs root. Each row has one button: **Open System Settings** (or **Check Again** when the check could not tell), and
**Install Helper…** or **Approve in System Settings…** for the helper; once the helper is enabled, Permissions offers
**Uninstall…**, with a confirmation. **Open System Settings** first makes one attempt to open a folder macOS guards with
Full Disk Access (`~/Library/Safari`; it reads nothing), which puts XCodeVault in the pane's list, then opens System
Settings ▸ Privacy & Security ▸ Full Disk Access, with a small floating **Allow Full Disk Access** panel beside it.
XCodeVault is in the list, near the end — the list is alphabetical — with its switch off: turn it on. If it isn't there,
click **+** and choose XCodeVault, or drag the app's icon from the panel into the list (verified on macOS 26.7.1 by a
user on 2026-10-04; other versions are unmeasured, hence the fallback; H16; whether the drag is accepted is not
measured). The panel closes with **Done**, or by itself once XCodeVault sees the grant. Whenever you come back to the app it checks again and updates
the row, the banner and the Overview; it rescans once if Full Disk Access was just granted. If the app still does not
see it — macOS may ask you to relaunch — the row offers **Relaunch XCodeVault**, which quits this copy and opens a
new one. It is not offered while an operation or a Delete runs, and quitting during a Delete only offers **Keep
Running**: a Delete moves or deletes items one by one, and stopping it part-way is untested. A build you made yourself (ad hoc
signed, not a release) may appear in the list under its path, such as `…/XCodeVault.app`, rather than under its name and
icon; it is the same app. **Install Helper…**
registers the helper and opens Login Items & Extensions, where you approve it; the sheet waits for your approval, with
**Open System Settings** and **Stop Waiting**. In a build that cannot reach the helper —
every source build — its row says "Not in this build" and, instead of a button, a condition: the helper needs a signed
build that includes it, and none is released yet (issue #30); its tooltip says that where there is a manual route, you
run the step that `xcodevaultctl doctor` or `xcodevaultctl vault init` prints. In such a build the Overview does not show the helper's row:
it stays on the Access screen and above the Delete table, with the bytes it holds back. To undo, switch the permission
off in System Settings; for the helper, **Uninstall…**.

## The command line

### Read-only commands

These never change anything.

| Command | What it shows |
|---|---|
| `status` | A quick summary, without measuring sizes |
| `scan` | Every storage category, measured |
| `report` | `scan` plus doctor findings, with your home folder, account name, volume names and volume UUIDs redacted — made to paste into an issue |
| `doctor` | Unsafe or broken setups, with the proposed fix where there is one; exits 2 when one is an error or worse |
| `compatibility` | Every category with its strategy, evidence status and privilege level |
| `permissions` | The Full Disk Access state and the helper state, each with why and one next step. Changes nothing |
| `volumes` | Mounted volumes and whether each qualifies as a vault |
| `xcode list` | Installed Xcodes, and what the selected one supports; for the others it says their capabilities were not probed |
| `runtime list` | Installed runtimes |
| `runtime library --dir <dir>` (*experimental*) | The installers in a Runtime Library folder, and whether each installed runtime has one |
| `locations show` | Xcode's DerivedData, Archives and compilation-cache locations |
| `journal` | The last 50 journal entries by default (`--last N`): every change XCodeVault made, and any interrupted operation |
| `vault status` (*experimental*) | Registered vault volumes, and whether each is verified |
| `migration status` (*experimental*) | Interrupted migrations and leftover partial copies |

The *experimental* rows read the state of an experimental strategy (the Runtime Library, vaults and
migrations), so their help carries the label too.

`bench <dir>` does not touch your data, but it writes and then removes a temporary 256 MB file in `<dir>`.

### Commands that change your Mac

Each one is recorded in the journal, except `vault forget`, which only edits XCodeVault's registry.
No strategy has met the Definition of Done in [`NON_GOALS_AND_SAFETY.md`](product/NON_GOALS_AND_SAFETY.md)
yet, so every command below is *experimental* except `runtime delete` (Apple's own
`simctl runtime delete`) and the `locations reset-*` commands, which return to Xcode's default.

The `runtime` commands work with the Xcode `xcode-select -p` names (`DEVELOPER_DIR` steers it). With
none selected they refuse rather than pick another copy of Xcode.

| Command | What it changes | How to undo |
|---|---|---|
| `clean --apply` (`--trash` to move to the Trash instead) (*experimental*) | Deletes the planned regenerable paths. Without `--apply` it only prints the plan. Simulator device sets are first emptied with `simctl --set … delete all`. Root-owned rows are never deleted by `clean` | With `--trash`: restore from the Trash before emptying it — except simulator device sets, whose devices `simctl` has already deleted. Otherwise: none; Xcode regenerates the data |
| `locations set-derived-data <path>`, `set-archives <path>`, `set-compilation-cache <path>` (*experimental*) | Xcode's own Locations setting. No file is moved. DerivedData or the compilation cache on an external drive needs `--i-understand-tests-may-fail` (E2) | `locations reset-derived-data`, `reset-archives`, `reset-compilation-cache` return to Xcode's default; a previous custom location is in the journal |
| `runtime delete <id> --yes` | Deletes an installed simulator runtime through `simctl runtime delete` | Install it again (Xcode ▸ Settings ▸ Components), or `runtime import` an installer you exported |
| `runtime export <platform> --to <dir>` (*experimental*) | Downloads a runtime installer into `<dir>` | Delete the file |
| `runtime import <dmg>` (*experimental*) | Installs a runtime from an installer | `runtime delete` |
| `runtime offload <id> --library <dir> --yes` (*experimental*) | Deletes an installed runtime, only if its installer is already in the Runtime Library | `runtime import <installer>`. Devices came back after re-import in the two round trips measured, on one configuration and at the same version; a cross-version import has never been tried |
| `vault init <mount>` (*experimental*) | Creates `<mount>/XCodeVault` — or the folder `--directory` names, with any folder missing on the way to it — and a sentinel file, and records the volume | `vault forget <uuid>`. The folder stays on the volume, as do folders created on the way to it; delete it yourself only if it holds nothing but `.xcodevault-volume.json` — `externalize` copies into it, and after `--remove-source-after-verify` that copy is the only one |
| `vault forget <uuid>` (*experimental*) | Removes the volume from XCodeVault's registry. Nothing on the volume is touched, and nothing is journaled | `vault init` again |
| `externalize --category archives --vault <ref> --apply` (*experimental*) | Copies Archives to the vault and verifies the copy. The originals stay unless you also pass `--remove-source-after-verify --i-confirm-deleting-non-regenerable-data` | If the originals were kept (the default): delete the vault copy under the vault folder's `archives/` — `restore` refuses while the original exists. If you removed them: `restore` |
| `restore --category archives --vault <ref> --name <entry> --apply` (*experimental*) | Copies a vault entry back; never overwrites | Delete the restored copy |
| `migration abort <id>` (*experimental*) | Removes the partial copy of a migration interrupted before verification — on the vault for `externalize`, at the local destination for `restore`. The source is never touched | — |
| `migration resume <id>` (*experimental*) | Finishes a cleanup interrupted after verification: re-verifies, then removes the original — or restores it if the two differ. Archives need `--i-confirm-deleting-non-regenerable-data` | `restore` — the vault copy is kept |
| `migration forget <id> --i-verified-both-copies-myself` (*experimental*) | Clears the journal entry only, after you compared both copies yourself; no file is touched | — |

## FAQ

### My external drive was disconnected. What now?

XCodeVault identifies a vault drive by its UUID and a sentinel file, never by its name, and refuses
to act on a vault that is not connected. What was measured is a forced unmount in the middle of a
migration (E6, software variant, one machine): the failure was clean and journaled, and the source
was never touched. A physical unplug has not been measured yet (H3). `doctor` reports what a
disconnection leaves behind:

- **Vault volume … is not connected** — connect it before using `externalize` or `restore`.
- **Shadow data at …** — the drive is not connected, and a folder with files in it sits where it
  was last mounted. **Possible shadow data at …: it could not be read in full** means XCodeVault
  could not read all of that folder, so it cannot tell what is in it: inspect it as a user who can
  read it, and do not delete it unread. Either way, reconcile it before reconnecting the drive;
  until then XCodeVault refuses to act on that vault.
- **A plain directory under `/Volumes`** — something wrote into `/Volumes/<name>` while the drive
  was away. macOS will mount the drive as `<name> 1` next time, and paths into `/Volumes/<name>`
  will point at the local copy. Reconcile it before reconnecting; XCodeVault never resolves this by
  deleting a copy.
- **Xcode's DerivedData or Archives location does not exist** — reconnect the drive, or
  `locations reset-derived-data` / `reset-archives` to return to the default.
- **Interrupted migration** — `doctor` names the command: `migration abort` before verification,
  `migration resume` after it.

### Why did the space come back?

Because the data is regenerable, which is why it was offered for cleaning:

- DerivedData is rebuilt on the next build; the first build of each project is a full build.
- Device Support is copied again the next time a device with that OS build connects.
- Moving to the Trash frees space only when the Trash is emptied.
- CoreSimulator dyld caches (listed by `clean`, never deleted by it): on the one machine measured,
  the caches for installed runtimes were rebuilt within an hour after a macOS update (H11). No cache
  deleted by hand has been seen rebuilt, and what triggers a rebuild is not identified (H14).

### Why is this greyed out, or why is there no button?

- **Delete Selected… is disabled**: no row that `clean` may delete is selected. Rows that need root
  do not count; their marker in the **Markers** column says what they lack.
- **A row says it needs root, or the helper says "Not in this build"**: XCodeVault's only route to root is
  its privileged helper, and this build cannot reach it — a source build cannot (see
  [Permissions](#permissions-which-when-why-and-how-the-app-asks)). The app never shows a button that
  cannot work: it shows the manual route instead, where one exists. With a build that can reach the
  helper, the same place shows a button that asks for it at that moment.
- **Rescan is disabled**: a scan is already running.
- **Everything is labelled experimental**: no strategy has met the Definition of Done yet, and the
  label stays until one does.

### I built XCodeVault from `main` between 2026-09-18 and 2026-09-28. Should I check anything?

Only if you ran one of the commands below while Xcode was open. In builds from those days, the check
for a running Xcode read only the first few dozen processes the system listed, so it could answer "not
running" with Xcode open. It was fixed on 2026-09-28. There has been no release, so no release has it.

- **`clean` of DerivedData or previews**: a build running at the time may have failed. The next build
  starts from scratch; nothing needs checking.
- **`externalize … --remove-source-after-verify`, or `migration resume` finishing a removal**: Xcode
  may have been writing into the original while it was removed. The copy is verified again after the
  original is moved aside, which catches what was written before that moment, not during the deletion.
  Run `xcodevaultctl doctor` and `xcodevaultctl migration status`, and look for anything you made in
  Xcode during the removal — in the vault copy and at the original location.
- **`locations set-*` or `reset-*`**: Xcode keeps these settings in memory and may write its old value
  back when it quits. Run `xcodevaultctl locations show`, and set them again if they are not what you
  chose.
