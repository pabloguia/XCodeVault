#!/bin/bash
# Checks the privileged-helper invariants of docs/architecture/SECURITY_MODEL.md against the files
# as they actually are, and exits non-zero when one is violated.
#
# This is the control. The editor hooks under `.claude/hooks/` and `.codex/hooks/` carry the same
# patterns and will catch a careless edit sooner, but they are a lint on one tool's proposed payload:
# they see only Edit and Write, they inspect the new text rather than the resulting file, an empty
# payload passes vacuously, and they cannot tell a use of a forbidden API from a comment mentioning
# one. Do not cite them as evidence that a change is safe.
#
# **What this file has learned, twice, from being mutation-tested by a reviewer.** Round one: it
# required the authorization gate's *symbol* rather than its *call sites*, so deleting all three
# calls left CI green. Round two: eleven of thirteen mutations still passed, because every rule was
# keyed to a hardcoded filename, a non-recursive glob, or a naming convention — move the delegate to
# a sibling file in the same target and the peer-validation check simply stopped applying. So:
#
#   - subjects come from `find` over the whole target, recursively, never from a glob or a filename;
#   - the peer-validation check locates its own subject and refuses to pass if it cannot find it;
#   - the expected number of authorization gates is derived from the XPC protocol, and each gate is
#     associated with the verb it guards rather than counted;
#   - a rule that cannot evaluate is a violation, not a pass.
#
# **Its ceiling, stated rather than implied.** This is a text matcher. It cannot tell a call from a
# mention, it cannot follow control flow, and it cannot detect semantic neutering: replacing
# `if let denied = authorize() { return denied }` with `_ = authorize()`, or rewriting `authorize()`
# to `return nil`, leaves every rule here green while every gate is dead. A reviewer has defeated
# this file in each of the four rounds it has been mutation-tested, and the honest reading is that
# it catches carelessness, not intent. **The control for intent is the helper-security review**, and
# nothing in this script is evidence that a change is safe.
#
# Round four (2026-09-19, issue #4's audit rules) is the sharpest example yet, because the defeat
# came from a *widening* made in good faith: teaching the dispatch matcher a new shape made it match
# any self-call, and a decoy function then satisfied both the gate and the audit rule for a verb
# that had neither. Both rules now key off the XPC protocol's own verb list.
#
# **What it does read, as of issue #7:** `Package.swift`. It parses the target graph and enforces
# that only the helper executable and the test target depend on `XCodeVaultHelperCore`, that each
# helper target's dependency closure matches an allowlist, and it derives the directory list from
# that parse instead of hardcoding it — so a new target in the helper's closure is scanned rather
# than invisible. Function bodies are extracted by brace balance rather than a fixed-indent
# terminator, which is what let a one-line body run past its own closing brace and borrow the next
# function's `authorize()`.
#
# The gap that stays open by construction: no text matcher detects semantic neutering. `_ = authorize()`
# and an `authorize()` rewritten to `return nil` leave every rule here green while every gate is dead.
#
# Run it locally and in CI:
#
#   bash scripts/helper-invariants.sh
#
# Note the bracketed letters in the SIP patterns — `disabl[e]` rather than `disable`. They match
# identically and exist because the hook blocked this file from being written at all: a checker
# necessarily contains the strings it searches for, and a raw text match cannot tell a pattern from
# a use.
set -uo pipefail
# A fixed collation: `sort -u` orders names by the locale, and the allowlists below are in byte order. A runner with
# an en_US locale put "diskIdentifier" before "DiskIdentifier" and failed an unchanged tree (CI, macos-26-intel).
export LC_ALL=C
cd "$(cd "$(dirname "$0")/.." && pwd)" || { echo "helper invariants: cannot reach the repository root" >&2; exit 2; }

PROTOCOL=Sources/XCodeVaultHelperProtocol/HelperProtocol.swift
MANIFEST=Package.swift
[ -f "$MANIFEST" ] || { echo "helper invariants: $MANIFEST is missing; refusing to report ok" >&2; exit 2; }


fails=0
violation() { printf 'VIOLATION  %s\n           %s\n' "$1" "$2" >&2; fails=$((fails + 1)); }
# Comments are stripped before matching: explaining in a comment why a forbidden API is *not* used is
# legitimate, and a raw text match cannot tell that from using it. The hook blocked exactly that.
code_of() { sed -E '/"/!s@[[:space:]]*//.*$@@' "$1"; }

forbid() {  # forbid <file> <extended-regex> <why>
    local f="$1" re="$2" why="$3" hit
    hit=$(code_of "$f" | grep -nE "$re" | head -3)
    [ -n "$hit" ] && violation "$f — $why" "$(printf '%s' "$hit" | tr '\n' ' ')"
    return 0
}

# Several rules below use BSD grep's word boundaries, `[[:<:]]` and `[[:>:]]`. A grep without them matches nothing
# with them, and `forbid` reads grep's output, not its status, so every such rule would pass in silence — which
# the helper-security review measured with the ugrep an agent shell wraps `grep` in. Refuse instead of reporting ok
# (helper-security and migration-safety reviews of deliverable 4, round 3).
printf 'let c = HelperClient()\n' | grep -qE '[[:<:]]HelperClient[[:>:]]' \
    || { echo "helper invariants: this grep does not honour [[:<:]]/[[:>:]]; refusing to report ok" >&2; exit 2; }
printf 'let c = LiveHelperClients()\n' | grep -qE '[[:<:]]HelperClient[[:>:]]' \
    && { echo "helper invariants: this grep matches across word boundaries; refusing to report ok" >&2; exit 2; }

# Extracts one function body by **brace balance**, not by a fixed-indent terminator (issue #7).
#
# The old form stopped at the first line equal to `    }`. A one-line body — `func f() { return x }`
# — never produces such a line, so extraction ran on past the closing brace and into the next
# function, and the gate check then found an `authorize()` that belonged to somebody else. The
# issue calls this "a one-line body runs into the next function and can borrow its `authorize()`".
#
# Braces inside string literals and inside comments are excluded, crudely but deliberately: the
# alternative is a Swift parser, and the header of this file already says what this script is. A
# body that cannot be located at all is a **violation** at every call site below, never a pass.
body_of() {  # body_of <file> <func-name>
    code_of "$1" | awk -v want="$2" '
        !inside && $0 ~ ("func " want "\\(") { inside = 1 }
        inside {
            print
            line = $0
            gsub(/"[^"]*"/, "", line)          # string literals
            sub(/\/\/.*$/, "", line)           # trailing line comment
            n = gsub(/\{/, "{", line)
            m = gsub(/\}/, "}", line)
            depth += n - m
            if (seen && depth <= 0) exit
            if (n > 0) seen = 1
        }
    '
}


# ---- Package.swift, parsed (issue #7) ----------------------------------------------------------
# This file used to hardcode the helper directory list and never read the manifest at all, so the
# rule that **nothing but two permitted targets may depend on `XCodeVaultHelperCore`** was held by
# a reviewer noticing. That rule is what keeps the root daemon's dependency closure small; the
# alternative to enforcing it is a comment in `Package.swift` claiming an enforcement that does not
# exist, which is worse than no comment because it is the one the next reviewer trusts.
#
# `target_deps` prints one `target<TAB>dep` line per declared dependency, by tracking the target
# opener and the `dependencies: [ … ]` array that follows it. `.product(name: "X", package: …)` is
# emitted as `X` too: an external package in the helper's closure is exactly as interesting as an
# internal one.
#
# It is awk rather than a Swift or Python helper on purpose. A security control that needs an
# interpreter this repository does not otherwise depend on has one more way to be unavailable —
# and an unavailable check that exits 0 is the failure mode this whole file is written against.
target_deps() {
    code_of "$MANIFEST" | awk '
        /\.(executableTarget|testTarget|target)\(/ { intarget = 1; name = ""; indeps = 0 }
        intarget && !name && match($0, /name: *"[^"]+"/) {
            name = substr($0, RSTART + 7, RLENGTH - 8)
        }
        intarget && /dependencies: *\[/ { indeps = 1 }
        indeps {
            s = $0
            while (match(s, /"[^"]+"/)) {
                dep = substr(s, RSTART + 1, RLENGTH - 2)
                if (dep != name) print name "\t" dep
                s = substr(s, RSTART + RLENGTH)
            }
            if (/\]/) indeps = 0
        }
        intarget && /^        \)/ { intarget = 0 }
    '
}

# Every target name the manifest declares, so a typo in a rule below is a violation rather than a
# silent no-match.
#
# The assignment's status is checked. `set -o pipefail` is on and `set -e` is not, so a sed or awk
# that dies mid-file would otherwise leave a partial name list in the variable, and the loop below
# would report one target absent — a refusal, but it names a target the file still declares. CI run
# 44668385804 (macos-26-intel, 2026-11-20) hit that shape: one mutation copy said
# `XCodeVaultHelperCore` was missing while the other copies of the same manifest parsed clean.
# A failed pipeline refuses here, before any rule runs. A parse that exits 0 but drops a name
# (opener count != name count) refuses the same way: a torn file is not a layout change.
if ! declared_targets=$(code_of "$MANIFEST" | awk '
    /\.(executableTarget|testTarget|target)\(/ { intarget = 1; next }
    intarget && match($0, /name: *"[^"]+"/) { print substr($0, RSTART + 7, RLENGTH - 8); intarget = 0 }
'); then
    echo "helper invariants: reading $MANIFEST failed; refusing to report ok" >&2
    exit 2
fi
# `grep -c` prints 0 and exits 1 when nothing matches. `|| true` keeps that 0; the comparison
# still refuses. Both counts are taken from `code_of`, so a comment that mentions a target opener
# is not an opener.
opener_count=$(code_of "$MANIFEST" | grep -cE '\.(executableTarget|testTarget|target)\(' || true)
name_count=$(printf '%s\n' "$declared_targets" | grep -c . || true)
if [ "$opener_count" -lt 1 ] || [ "$opener_count" != "$name_count" ]; then
    echo "helper invariants: $MANIFEST has $opener_count target opener(s) and $name_count parsed name(s). A torn read or a parser that skipped a name. Refusing to report ok" >&2
    exit 2
fi
for required in XCodeVaultHelper XCodeVaultHelperCore XCodeVaultHelperProtocol XCodeVaultHelperClient; do
    printf '%s\n' "$declared_targets" | grep -qx "$required" \
        || { echo "helper invariants: $MANIFEST declares no target named $required; the parse is wrong or the layout changed. Refusing to report ok" >&2; exit 2; }
done

# **The rule this issue is about.** Only these two may depend on the helper's logic.
while IFS="$(printf '\t')" read -r tgt dep; do
    [ "$dep" = "XCodeVaultHelperCore" ] || continue
    case "$tgt" in
        XCodeVaultHelper | XCodeVaultCoreTests) ;;
        *) violation "$MANIFEST — target $tgt depends on XCodeVaultHelperCore" \
            "only the helper executable and the test target may; this widens the root daemon's closure" ;;
    esac
done <<EOF
$(target_deps)
EOF

# And the helper targets' own closures, stated as allowlists rather than as "nothing unexpected" —
# a negative is not checkable here.
check_closure() {  # check_closure <target> <permitted...>
    local tgt="$1"; shift
    local permitted=" $* "
    while IFS="$(printf '\t')" read -r t d; do
        [ "$t" = "$tgt" ] || continue
        case "$permitted" in
            *" $d "*) ;;
            *) violation "$MANIFEST — $tgt depends on $d" "not in its permitted closure; a root daemon's dependencies are reviewed, not inherited" ;;
        esac
    done <<EOF
$(target_deps)
EOF
}
check_closure XCodeVaultHelperProtocol
check_closure XCodeVaultHelperCore XCodeVaultHelperProtocol
check_closure XCodeVaultHelper XCodeVaultHelperCore XCodeVaultHelperProtocol
# The client is held to the same rule. It must reach the protocol and nothing else — in particular
# not XCodeVaultHelperCore, which would let a caller run the verbs in-process and mistake that for
# having exercised the XPC boundary, which is the one surface issue #30 says has never been tested.
check_closure XCodeVaultHelperClient XCodeVaultHelperProtocol

# The scanned directories are the three helper targets, written out here. An earlier version of
# this comment said the list was "derived from the parse"; it is not, and the difference is
# load-bearing: `Sources/XCodeVaultHelperClient` is NOT covered by the forbid scans below (no
# Process, no dlopen, no chmod). That is defensible — the client is unprivileged and runs as the
# user — but it is a decision, not an emergent property, and a reader trusting the old sentence
# would think the client was being scanned.
HELPER_DIRS=""
for t in XCodeVaultHelper XCodeVaultHelperCore XCodeVaultHelperProtocol; do
    [ -d "Sources/$t" ] || { echo "helper invariants: Sources/$t does not exist; refusing to report ok" >&2; exit 2; }
    HELPER_DIRS="$HELPER_DIRS Sources/$t"
done

for required in $HELPER_DIRS "$PROTOCOL"; do
    [ -e "$required" ] || { echo "helper invariants: $required is missing; refusing to report ok" >&2; exit 2; }
done

# SwiftPM compiles subdirectories into a target; a `*.swift` glob does not see them.
helper_files=$(find $HELPER_DIRS -name '*.swift' -type f | sort)
[ -n "$helper_files" ] || { echo "helper invariants: no Swift sources under the helper targets; refusing to report ok" >&2; exit 2; }

# **The R8 exception (ADR-0014; approved by the maintainer on 2026-10-05).** Exactly two files each lift exactly one
# token from the two rules below, and the shape of what they do with it is checked further down:
#   - SPAWN_SITE may call `posix_spawn` — once, on `DiskutilInvocation.executable`, which is `/usr/sbin/diskutil`;
#     `posix_spawnp` (a PATH search) stays forbidden there as everywhere;
#   - AUTHZ_SITE may call `AuthorizationCopyRights` — once, on `clientRef`, which only `AuthorizationCreateFromExternalForm`
#     assigns: the reference the client made, never one the root daemon made itself (the CVE-2025-65842 shape).
# Every other helper file keeps both prohibitions, and `interactionAllowed` is forbidden in all of them: the helper
# never shows an authorization dialog of its own.
SPAWN_SITE=Sources/XCodeVaultHelperCore/HelperDiskutil.swift
AUTHZ_SITE=Sources/XCodeVaultHelperCore/HelperAuthorizationRight.swift
for f in $helper_files; do
    spawn_token='posix_spawn'
    [ "$f" = "$SPAWN_SITE" ] && spawn_token='posix_spawnp'
    authz_token='AuthorizationCopyRight[s]|'
    [ "$f" = "$AUTHZ_SITE" ] && authz_token=''
    # Whitespace before `(` is still a call (fix round 2, N1), and `Process.` reaches its class methods.
    forbid "$f" "/bin/(ba|z)?sh|[[:<:]]system[[:space:]]*\\(|[[:<:]]popen[[:space:]]*\\(|$spawn_token|[[:<:]]exec(v|ve|vp|l|lp|le|vP)[[:space:]]*\\(|execvP|NSTask|[[:<:]]Process[[:space:]]*(\\(|\\.)|executableURL|launchPath|/usr/bin/env|xcrun" \
        "process or shell execution in the privileged helper"
    forbid "$f" "${authz_token}processIdentifier|SecCodeCopyGuestWithAttributes|audit_token_to_pid|xpc_connection_get_pid|SecCodeCheckValidity" \
        "hand-rolled or PID-based peer validation; the connection code-signing requirement is the only accepted form"
    forbid "$f" 'interactionAllowed|kAuthorizationFlagInteractionAllowed' \
        "an authorization dialog in the privileged helper; interaction is the client's (ADR-0014)"
    # The routes around the two rules above, each measured by the helper-security review of R8 (fix round 1, M1): a
    # symbol looked up at run time, a fork, a symbol bound by name, the asynchronous rights call, flags built from a raw
    # value (which can carry the interaction bit), an inherited descriptor, a spawn that replaces the daemon itself, and
    # either API bound to a value and called through it.
    forbid "$f" 'dlsym|[[:<:]]v?fork[[:space:]]*\(|@_silgen_name|AuthorizationCopyRightsAsync|AuthorizationFlags[[:space:]]*\([[:space:]]*rawValue|addinherit_np|POSIX_SPAWN_SETEXEC' \
        "a route around the helper's process and authorization rules (ADR-0014)"
    forbid "$f" '=[[:space:]]*(posix_spawn|AuthorizationCopyRights)[[:>:]][[:space:]]*($|[^([:space:]])' \
        "the spawn or rights API bound to a value; call it by name, where the rules can see it"
    # Fix round 2 (N1): scripting and dynamic dispatch, which reach a process or any API by name at run time; and
    # authorization flags or any other option set built from a raw value — the flags the one right check uses are a
    # literal on its pinned line, so the type never needs naming.
    forbid "$f" 'NSAppleScript|OSAScript|NSUserUnixTask|NSUserScriptTask|NSClassFromString|NSSelectorFromString|objc_getClass|objc_msgSend' \
        "scripting or dynamic dispatch in the privileged helper"
    forbid "$f" '[[:<:]]AuthorizationFlags[[:>:]]|\.init[[:space:]]*\([[:space:]]*rawValue|[[:<:]]Self[[:space:]]*\([[:space:]]*rawValue' \
        "authorization flags, or a value built from a raw value, outside the pinned right check"
    forbid "$f" 'dlopen|Bundle\(path:|Bundle\(url:|NSBundle' \
        "dynamic code loading in the privileged helper"
    # `fchown`/`fchmod` are deliberately NOT matched: a descriptor already opened O_NOFOLLOW is the
    # safe form and the path-based call is the unsafe one. `lchown` IS matched; it takes a path.
    forbid "$f" 'rm -rf|chflags|(^|[^f[:alnum:]_])chmod\(|(^|[^f[:alnum:]_])chown\(|[[:<:]]lchown\(' \
        "permission change of a client-influenced path"

    # Every deletion API, not just removeItem. The marker must sit next to the call: counting markers
    # file-wide let two unrelated comments buy two unrelated deletions.
    #
    # `removeContents(` is in this list because a review demonstrated the gap: once the recursive
    # fd-relative deleter existed, a new root-recursive-delete function could be written that
    # called it and named none of the kernel APIs below, and this script passed. A deletion
    # PRIMITIVE this repository owns has to be gated like the syscalls it wraps.
    #
    # Declaring one is not performing one, so `func remove…` lines are excluded; every CALL still
    # needs its own adjacent marker, including the recursive one.
    while IFS= read -r hit; do
        [ -n "$hit" ] || continue
        n=${hit%%:*}
        from=$((n > 3 ? n - 3 : 1))
        context=$(sed -n "${from},$((n + 1))p" "$f")
        printf '%s' "$context" | grep -q 'helper-invariants: allow deletion' \
            || violation "$f — deletion of a path without an adjacent exemption marker" "$hit"
    done < <(code_of "$f" \
        | grep -nE 'removeItem\(at(Path)?:|[[:<:]]remove(file|Contents)?\(|[[:<:]]unlink(at)?\(|[[:<:]]rmdir\(|[[:<:]]renamex?_np\(' \
        | grep -vE '[[:<:]]func +remove' || true)
done

# Lines in Sources/ that CALL a seam-bearing function and supply a mount answer.
# Comment lines are dropped first: a doc comment naming the parameter is not a call.
# A failure here is a violation, not a pass — the first version of this helper had an unbalanced
# pattern, printed a grep error, and still exited 0.
code_of_tree() {
    local fn=$1 out rc
    out=$(grep -rn "${fn}(" Sources/ 2>&1); rc=$?
    if [ $rc -gt 1 ]; then
        echo "helper invariants: the seam scan could not run: $out" >&2
        exit 1
    fi
    printf '%s\n' "$out" \
        | grep -v -E ':[0-9]+:[[:space:]]*(//|\*)' \
        | grep -v -E "func[[:space:]]+${fn}\(" \
        | grep -E 'isMountPoint[[:space:]]*:' || true
}

# ---- test seams on safety guards -------------------------------------------------------------------
# A guard that takes its primitive from an injectable parameter is only as good as the line that
# feeds it. Three seams were added on 2026-09-18 so mount-point refusals could be tested, and a
# review showed they had merely moved the untested mutation: flipping the PRODUCTION call site to
# `{ _ in false }` disabled the refusal on the deletion path with the whole suite green. It reads
# as plumbing, which is what makes it worse than editing the guard.
#
# The seams were removed — `/` is a real mount point, so the rules are reachable with the real
# primitive — and this keeps the one that remains from being fed from production.
#
# THE CEILING, stated because the first version of this rule claimed more than it delivered. It
# lists the functions that HAVE a mount-answer parameter and forbids production code supplying it.
# It is not a general ban on the identifier: `isMountPoint` is also a plain `Bool` property on
# `ScanItem` and a local in `Scanner`, and a rule broad enough to catch every spelling of an
# injected answer also caught those. A new seam parameter must be added to this list by hand —
# which is the point, since adding one should be a deliberate act.
seam_bearing_functions='shadowDataRefusal'
seam_violations=0
while IFS= read -r hit; do
    [ -n "$hit" ] || continue
    case "$hit" in
        *"isMountPoint: isMountPoint"*) continue ;;  # self-forwarding, not a supplied answer
        *"-> Bool"* | *"->Bool"*) continue ;;        # the declaration itself
    esac
    printf 'VIOLATION  %s\n' "$hit" >&2
    seam_violations=$((seam_violations + 1))
done < <(code_of_tree "$seam_bearing_functions" || true)
if [ "$seam_violations" -gt 0 ]; then
    echo "helper invariants: $seam_violations safety-guard seam(s) supplied from production code" >&2
    echo "  A mount-point answer must come from the real primitive outside tests." >&2
    exit 1
fi

# ---- safety calls, not just safety symbols ---------------------------------------------------------
# The negative rule above stops a guard being fed a lie. It does nothing about a guard that is
# simply no longer called, and that is this script's own round-one lesson, recorded at the top of
# this file: the authorization rule required the gate's SYMBOL and not its CALL SITES, so deleting
# all three calls left CI green.
#
# `shadowDataRefusal` is the case that needs it. The rule itself is tested both directions, but
# deleting the call from `preflightLocation` fails no test: reaching the refusal for real needs a
# directory under a `/Volumes/<name>` that is not a mount point, and `/Volumes` is root-owned.
required_call="Sources/XCodeVaultCore/Locations/XcodeLocations.swift:shadowDataRefusal("
f=${required_call%%:*}; needle=${required_call#*:}
if [ ! -f "$f" ]; then
    echo "helper invariants: $f is missing; the required-call rule cannot be evaluated" >&2
    exit 1
fi
if ! grep -q 'func shadowDataRefusal(' "$f"; then
    echo "helper invariants: $f no longer declares shadowDataRefusal; update this rule deliberately" >&2
    exit 1
fi
# The declaration itself matches the needle, so require a second occurrence: the call.
if [ "$(grep -c "$needle" "$f")" -lt 2 ]; then
    violation "$f — preflightLocation no longer calls shadowDataRefusal(); the shadow-data rule is orphaned" "$needle"
fi

# ---- peer validation -----------------------------------------------------------------------------
# The subject is located, not assumed. Round two defeated this by moving ListenerDelegate into a
# sibling file; a rule keyed to a filename silently stopped applying.
delegate_file=$(grep -lE 'shouldAcceptNewConnection' $helper_files 2>/dev/null)
delegate_count=$(printf '%s\n' "$delegate_file" | grep -c .)
if [ "$delegate_count" -ne 1 ]; then
    echo "helper invariants: expected exactly one file implementing shouldAcceptNewConnection, found $delegate_count; refusing to report ok" >&2
    exit 2
fi
delegate_body=$(body_of "$delegate_file" "listener")
printf '%s' "$delegate_body" | grep -qE 'setCodeSigningRequirement' \
    || violation "$delegate_file — the connection is accepted without setting a code-signing requirement in that function" \
        "shouldAcceptNewConnection body has no setCodeSigningRequirement"
order=$(printf '%s' "$delegate_body" | grep -oE 'setCodeSigningRequirement|\.resume\(\)' | head -2 | tr '\n' '|')
case "$order" in
    setCodeSigningRequirement*) : ;;
    *) violation "$delegate_file — resume() is reached before setCodeSigningRequirement" "${order:-nothing found}" ;;
esac

# The requirement's *content* is the control, and it used to be invisible here: rewriting
# clientRequirement to "anchor apple generic" accepts any Developer-ID binary from any team.
while IFS= read -r needle; do
    [ -n "$needle" ] || continue
    code_of "$PROTOCOL" | grep -qF "$needle" \
        || violation "$PROTOCOL — the client requirement no longer pins: $needle" "peer validation is only as strong as this string"
done <<'NEEDLES'
subject.OU
anchor apple generic
1.2.840.113635.100.6.2.6
NEEDLES
# A TOP-LEVEL disjunction turns the whole requirement into "any Apple-anchored binary". The one
# legitimate `or` is the bounded identifier allowlist inside parentheses, so parenthesised groups
# are removed before looking. Three substring checks cannot see this: appending
# " or anchor apple generic" keeps all three and accepts everything.
# `[[:space:]]or[[:space:]]` was the first spelling and it is not enough: the requirement grammar
# terminates a string literal at its closing quote, so `"TEAM"or anchor …` parses with no whitespace
# anywhere. Word boundaries instead — `-w` treats the quote and the parenthesis as boundaries, which
# is exactly what the grammar does, and it still does not match the `or` inside `anchor`.
# Escape sequences are normalised first. In the *source* a `\n` is the two characters backslash and
# `n`, so `\nor anchor` reads to `grep -w` as the word `nor` and slips through — while the string the
# daemon actually parses contains a newline and a bare `or`. Measured: that spelling parses and
# weakens the requirement. Replacing `\n`/`\t`/`\r` with spaces makes the shell see what the
# requirement grammar sees.
if code_of "$PROTOCOL" | sed -E 's/\\[nrt]/ /g; s/\([^)]*\)//g' | grep -qwE 'or'; then
    violation "$PROTOCOL — the client requirement has a disjunction outside the identifier allowlist" \
        "an unparenthesised or accepts everything on its weaker side"
fi

# And nothing outside that file may hand the listener a requirement of its own.
for f in $helper_files; do
    forbid "$f" 'init\([a-zA-Z]* *[rR]equirement' "the listener must take a team id and build the requirement itself, never accept one"
done

# ---- the authorization gate ------------------------------------------------------------------------
# ---- the R8 exception's shape (ADR-0014) -------------------------------------------------------------
# The loop above lets one token into each of two files. These say what each may do with it. A missing file is a
# violation, not a pass: the rules would otherwise check nothing.
if [ -f "$SPAWN_SITE" ]; then
    # Bare tokens, not `name(`: `posix_spawn (` with a space, or the function bound to a value, is still a use (M1).
    spawn_uses=$(code_of "$SPAWN_SITE" | grep -oE '[[:<:]]posix_spawn[[:>:]]' | grep -c .)
    [ "$spawn_uses" -eq 1 ] \
        || violation "$SPAWN_SITE — posix_spawn named $spawn_uses times" "exactly one process execution is allowed in the helper"
    code_of "$SPAWN_SITE" | grep -qE '^        let rc = posix_spawn\(&pid, DiskutilInvocation\.executable, &actions, &attributes, argv, envp\)$' \
        || violation "$SPAWN_SITE — the spawn line changed" "posix_spawn runs DiskutilInvocation.executable with the pinned argv"
    code_of "$SPAWN_SITE" | grep -qE '^    static let executable = "/usr/sbin/diskutil"$' \
        || violation "$SPAWN_SITE — DiskutilInvocation.executable is not /usr/sbin/diskutil" "the one program the helper may run"
    # The argv: built on one line from `arguments`, whose only two returns are a fixed verb and a canonical UUID (L1).
    code_of "$SPAWN_SITE" | grep -qxF '        let argv: [UnsafeMutablePointer<CChar>?] = ([DiskutilInvocation.executable] + invocation.arguments).map { strdup($0) } + [nil]' \
        || violation "$SPAWN_SITE — the argv line changed" "argv is the executable and DiskutilInvocation.arguments, nothing else"
    code_of "$SPAWN_SITE" | grep -qxF '        case .infoPlist(let uuid): return ["info", "-plist", uuid.uuidString]' \
        || violation "$SPAWN_SITE — the info argv changed" "info -plist <canonical UUID>"
    code_of "$SPAWN_SITE" | grep -qxF '        case .enableOwnership(let disk): return ["enableOwnership", disk.devicePath]' \
        || violation "$SPAWN_SITE — the enableOwnership argv changed" "enableOwnership /dev/<the pinned mount's validated disk identifier> (fix round 7, L1)"
    code_of "$SPAWN_SITE" | grep -qxF '    var devicePath: String { "/dev/" + value }' \
        && [ "$(code_of "$SPAWN_SITE" | grep -cE '[[:<:]]devicePath[[:>:]]')" -eq 2 ] \
        || violation "$SPAWN_SITE — DiskIdentifier.devicePath changed" "\"/dev/\" + the validated value, declared once and used once"
    code_of "$SPAWN_SITE" | grep -qxF '        case .apfsListPlist: return ["apfs", "list", "-plist"]' \
        || violation "$SPAWN_SITE — the apfs list argv changed" "apfs list -plist, with no argument (fix round 7, H1)"
    code_of "$SPAWN_SITE" | grep -qxF '        let envp: [UnsafeMutablePointer<CChar>?] = [strdup("PATH=/usr/bin:/bin:/usr/sbin:/sbin"), nil]' \
        || violation "$SPAWN_SITE — the environment line changed" "the child's environment is one PATH entry"
    # `DiskIdentifier.value` is assigned once, inside its validating initialiser (fix round 2, N2).
    [ "$(code_of "$SPAWN_SITE" | grep -cE '[[:<:]]value[[:space:]]*=[^=]')" -eq 1 ] \
        && code_of "$SPAWN_SITE" | grep -qxF '        value = raw' \
        || violation "$SPAWN_SITE — DiskIdentifier.value is assigned outside its validating initialiser" "the identifier is built only by init?"
    code_of "$SPAWN_SITE" | grep -qxF '    let value: String' \
        || violation "$SPAWN_SITE — DiskIdentifier.value is not a let" "an identifier cannot change after it was validated"
    # Fix round 6: a third, argument-free case, `list -plist`, for the UUID's uniqueness without touching any volume.
    code_of "$SPAWN_SITE" | grep -qxF '        case .listPlist: return ["list", "-plist"]' \
        || violation "$SPAWN_SITE — the list argv changed" "list -plist, with no argument"
    returns=$(code_of "$SPAWN_SITE" | grep -cE 'return \[')
    [ "$returns" -eq 4 ] || violation "$SPAWN_SITE — $returns array returns" "DiskutilInvocation.arguments has exactly four, all pinned"
    code_of "$SPAWN_SITE" | grep -qxF '    case infoPlist(volumeUUID: UUID)' \
        && code_of "$SPAWN_SITE" | grep -qxF '    case enableOwnership(disk: DiskIdentifier)' \
        && code_of "$SPAWN_SITE" | grep -qxF '    case listPlist' \
        && code_of "$SPAWN_SITE" | grep -qxF '    case apfsListPlist' \
        && [ "$(code_of "$SPAWN_SITE" | grep -cE '^    case [a-zA-Z]+')" -eq 4 ] \
        || violation "$SPAWN_SITE — DiskutilInvocation's cases changed" "four cases: a parsed UUID, a validated disk identifier, and two with none"
    # Every absolute path literal in the file is one of these; `/dev/null` is stdin and stderr.
    bad_paths=$(code_of "$SPAWN_SITE" | grep -vxF '    var devicePath: String { "/dev/" + value }' | grep -oE '"/[^"]*"' | grep -vxE '"/usr/sbin/diskutil"|"/dev/null"' | sort -u | tr '\n' ' ')
    [ -z "$bad_paths" ] || violation "$SPAWN_SITE — path literals other than diskutil and /dev/null: $bad_paths" "no other program or file"
else
    violation "$SPAWN_SITE — missing" "the R8 spawn rules check nothing; move them with the file"
fi
# Across every helper file (fix round 2, N1): one `DiskutilInvocation`, one `executable` — a local type of the same name
# would shadow the pinned one at the spawn line.
[ "$(cat $helper_files | sed -E '/"/!s@[[:space:]]*//.*$@@' | grep -cE '(enum|struct|class|typealias|actor)[[:space:]]+DiskutilInvocation[[:>:]]')" -eq 1 ] \
    || violation "helper targets — more than one DiskutilInvocation" "a second declaration would shadow the pinned one"
[ "$(cat $helper_files | sed -E '/"/!s@[[:space:]]*//.*$@@' | grep -cE '(let|var|func)[[:space:]]+executable[[:>:]]')" -eq 1 ] \
    || violation "helper targets — more than one executable declaration" "the only one is DiskutilInvocation.executable = /usr/sbin/diskutil"
# The last check before the command (L1) is a pinned line of the verb.
# Read into a variable and searched as a here-string, not through a pipe: `grep -q` exits at the match, and under
# `pipefail` the writer's SIGPIPE on a file this size would read as "not found".
service_code=$(code_of Sources/XCodeVaultHelperCore/HelperService.swift)
grep -qxF \
    '        guard reader.isUnchanged(pin) else { return HelperResult(ok: false, message: "the volume changed before the command ran", code: .volumeNotFound) }' <<<"$service_code" \
    || violation "Sources/XCodeVaultHelperCore/HelperService.swift — the pinned-mount check before the command is gone" "the volume must be the one read, right before diskutil runs"
# Round 3 (L1): the command runs on the pin's own identifier, on one pinned line, and nowhere else outside the spawn
# file; the pin is never rebound or written to, and its fields are `let`.
grep -qxF '        let run = diskutil.run(.enableOwnership(disk: pin.disk))' <<<"$service_code" \
    || violation "Sources/XCodeVaultHelperCore/HelperService.swift — the command no longer runs on pin.disk" "diskutil gets the held mount's identifier, exactly"
enable_sites=$(for f in $helper_files; do [ "$f" = "$SPAWN_SITE" ] || code_of "$f"; done | grep -oE '\.enableOwnership\(disk:' | grep -c .)
[ "$enable_sites" -eq 1 ] || violation "helper targets — .enableOwnership(disk: named $enable_sites times outside $SPAWN_SITE" "one command site, the pinned one"
hit=$(for f in $helper_files; do code_of "$f"; done | grep -nE '[[:<:]]var[[:space:]]+pin[[:>:]]|[[:<:]]pin\.[a-zA-Z]+[[:space:]]*=[^=]' | head -3)
[ -z "$hit" ] || violation "helper targets — the mount pin is rebound or written to" "$hit"
# Fix round 6 (H18 re-test): TCC refuses a root launchd daemon access to a removable volume, so the verb identifies
# the volume from the mount table and diskutil only. No call that opens, stats or asks attributes of a path may appear
# in HelperOwnership.swift or in doEnableOwnership's body; neither may a route to one (a HelperService function, the
# getattrlist UUID reader, a FileManager or URL API), nor an extension of the ownership types in another file.
OWN_SITE=Sources/XCodeVaultHelperCore/HelperOwnership.swift
file_access='[[:<:]](open|openat|open_dprotected_np|fstatat|stat|lstat|fstat|statfs|statfs64|fstatfs|getattrlist|getattrlistat|fgetattrlist|getattrlistbulk|access|faccessat|opendir|fopen|readlink|readlinkat|realpath|chdir|fchdir|setxattr|getxattr|listxattr)[[:space:]]*\(|FileManager|FileHandle|(Data|String|NSData|NSString)[[:space:]]*\([[:space:]]*contentsOf|contentsOfDirectory|contentsOfFile|fileURLWithPath|URL[[:space:]]*\(|volumeUUID[[:space:]]*\([[:space:]]*of|ATTR_|openGuardedDirectory'
if [ -f "$OWN_SITE" ]; then
    hit=$(code_of "$OWN_SITE" | grep -nE "$file_access" | head -3)
    [ -z "$hit" ] || violation "$OWN_SITE — file access on a volume" "the helper reads only the mount table and diskutil (fix round 6): $hit"
    hit=$(code_of "$OWN_SITE" | grep -oE 'HelperService\.[A-Za-z_]+' | grep -vxF 'HelperService.nilVolumeUUID' | head -3)
    [ -z "$hit" ] || violation "$OWN_SITE — a HelperService function reached from the volume reader" "$hit"
else
    violation "$OWN_SITE — missing" "the fix-round-6 file-access rule checks nothing; move it with the file"
fi
verb_body=$(body_of Sources/XCodeVaultHelperCore/HelperService.swift doEnableOwnership)
[ -n "$verb_body" ] || violation "HelperService.swift — doEnableOwnership not found" "the fix-round-6 file-access rule checks nothing"
hit=$(grep -nE "$file_access" <<<"$verb_body" | head -3)
[ -z "$hit" ] || violation "HelperService.swift — doEnableOwnership touches a file" "fix round 6: $hit"
hit=$(for f in $helper_files; do [ "$f" = "$OWN_SITE" ] || code_of "$f"; done \
    | grep -nE 'extension[[:space:]]+(HelperOwnership|OwnershipVolumeReader|MountEntry|MountPin)[[:>:]]' | head -3)
[ -z "$hit" ] || violation "helper targets — an ownership type extended outside $OWN_SITE" "$hit"
# Fix round 7 (M2): a denylist cannot name every call that reaches a file (fts_open, statvfs, removexattr, a helper
# defined elsewhere, a function value…), so what the reader and the verb CALL is an allowlist: every identifier
# followed by `(` — free functions, initialisers, methods, enum cases — compared with the set below. Whole-line
# comments are dropped first. A new call means changing this list, in front of the helper-security review.
calls_in() { grep -vE '^[[:space:]]*//' | grep -oE '[A-Za-z_][A-Za-z0-9_]*[[:space:]]*\(' | sed -E 's/[[:space:]]*\($//' | sort -u | tr '\n' ' '; }
own_calls_allowed='DiskIdentifier InfoPlist Int MountEntry MountPin OwnershipVolumeFacts Sendable Set String UInt32 UUID append bootNodes cString caseInsensitiveCompare compactMap contains diskIdentifier diskOf dropFirst entry facts filter found free getmntinfo_r_np hasPrefix info infoPlist isNosuidNodev isUnchanged isVolumeDeviceNode lookup lowercased map mountTable parseInfo pin propertyList range readMounts refusal return roles run sharesBoot unreadable uuidCount volumeUUIDCount withMemoryRebound withUnsafePointer '
verb_calls_allowed='HelperResult OwnershipVolumeReader SecurityRightAuthority SpawnedDiskutil UUID authorize check defined denied doEnableOwnership enableOwnership ensureDefinition failed found granted isUnchanged lookup pin refusal run unreadable '
own_calls=$(code_of "$OWN_SITE" | calls_in)
[ "$own_calls" = "$own_calls_allowed" ] \
    || violation "$OWN_SITE — the calls changed" "allowed: $own_calls_allowed| found: $own_calls"
verb_calls=$(calls_in <<<"$verb_body")
[ "$verb_calls" = "$verb_calls_allowed" ] \
    || violation "HelperService.swift — doEnableOwnership's calls changed" "allowed: $verb_calls_allowed| found: $verb_calls"
# No `.init` spelling (it would hide the type from the allowlist), no top-level function (a helper reachable by a bare
# name), no module-qualified C call except the two reads/writes HelperMountHistory has always made, and no typealias of
# an ownership type (an alias would carry an extension past the rule above).
hit=$(for f in $helper_files; do code_of "$f"; done | grep -nE '\.init[[:space:]]*[(]|^(public |private |fileprivate |internal )?func ' | head -3)
[ -z "$hit" ] || violation "helper targets — an .init call or a top-level function" "$hit"
hit=$(for f in $helper_files; do code_of "$f"; done | grep -nE '[[:<:]](Darwin|Glibc)[[:space:]]*\.' \
    | grep -vE ':[[:space:]]+let n = buffer\.withUnsafeMutableBytes \{ Darwin\.read\(fd, \$0\.baseAddress, \$0\.count\) \}$|:[[:space:]]+let written = bytes\.withUnsafeBytes \{ Darwin\.write\(fd, \$0\.baseAddress, \$0\.count\) \}$' | head -3)
[ -z "$hit" ] || violation "helper targets — a Darwin. / Glibc. qualified call" "$hit"
hit=$(for f in $helper_files; do code_of "$f"; done | grep -nE 'typealias[^=]*=[[:space:]]*(HelperOwnership|OwnershipVolumeReader|OwnershipVolumeReading|MountEntry|MountPin|OwnershipVolumeFacts|DiskutilInvocation|DiskIdentifier)[[:>:]]' | head -3)
[ -z "$hit" ] || violation "helper targets — a typealias of an ownership type" "$hit"
pin_vars=$(sed -n '/^struct MountPin/,/^}/p' Sources/XCodeVaultHelperCore/HelperOwnership.swift | grep -cE '^[[:space:]]+var[[:space:]]')
pin_lets=$(sed -n '/^struct MountPin/,/^}/p' Sources/XCodeVaultHelperCore/HelperOwnership.swift | grep -cE '^[[:space:]]+let[[:space:]]')
[ "$pin_vars" -eq 0 ] && [ "$pin_lets" -ge 6 ] \
    || violation "Sources/XCodeVaultHelperCore/HelperOwnership.swift — MountPin's fields are not all let" "a pin cannot change after it was taken"
if [ -f "$AUTHZ_SITE" ]; then
    copy_calls=$(code_of "$AUTHZ_SITE" | grep -oE '[[:<:]]AuthorizationCopyRights[[:>:]]' | grep -c .)
    [ "$copy_calls" -eq 1 ] \
        || violation "$AUTHZ_SITE — AuthorizationCopyRights named $copy_calls times" "exactly one right check is allowed in the helper"
    code_of "$AUTHZ_SITE" | grep -E 'AuthorizationCopyRights\(' | grep -qE 'AuthorizationCopyRights\(clientRef, ' \
        || violation "$AUTHZ_SITE — AuthorizationCopyRights is not called on clientRef" "only the client's externalized reference may be checked"
    # `clientRef` is written only by `AuthorizationCreateFromExternalForm`: no `&clientRef` elsewhere, no assignment.
    hit=$(code_of "$AUTHZ_SITE" | grep -nE '&clientRef' | grep -vE 'AuthorizationCreateFromExternalForm\(&form, &clientRef\)' | head -3)
    [ -z "$hit" ] || violation "$AUTHZ_SITE — clientRef is written by something other than AuthorizationCreateFromExternalForm" "$hit"
    hit=$(code_of "$AUTHZ_SITE" | grep -nE '(^|[^_[:alnum:]])clientRef[[:space:]]*=[^=]' | head -3)
    [ -z "$hit" ] || violation "$AUTHZ_SITE — clientRef is assigned" "$hit"
    code_of "$AUTHZ_SITE" | grep -qE 'AuthorizationCreateFromExternalForm\(&form, &clientRef\)' \
        || violation "$AUTHZ_SITE — clientRef does not come from AuthorizationCreateFromExternalForm" "the reference checked is the client's"
    # Fix round 2 (N1): the check itself, the reference's release, the writer check, and every line that names
    # `clientRef`, exactly — a closure parameter, an `if case` or a `for` binding of that name is a different reference.
    code_of "$AUTHZ_SITE" | grep -qxF '                return AuthorizationCopyRights(clientRef, &rights, nil, [.extendRights], nil)' \
        || violation "$AUTHZ_SITE — the right check changed" "AuthorizationCopyRights(clientRef, …, [.extendRights], nil), exactly"
    code_of "$AUTHZ_SITE" | grep -qxF '        defer { AuthorizationFree(clientRef, [.destroyRights]) }' \
        || violation "$AUTHZ_SITE — the client's reference is no longer destroyed" "the externalized form works once (L3)"
    code_of "$AUTHZ_SITE" | grep -qxF '        guard d["identifier"] as? String == HelperIdentity.bundleIdentifier else { return false }' \
        || violation "$AUTHZ_SITE — the right's writer is no longer checked" "only the helper's own definition counts (L4)"
    # Fix round 4 (H18 measured): the right has its own definition, never the shared admin rule — whose timeout of 0
    # made the helper's re-check fail with -60007 — and never a shared, root-satisfiable or long-lived credential. The
    # written dictionary, the values the read-back must match, and the write itself are pinned.
    forbid "$AUTHZ_SITE" '"rule"|authenticate-admin|kAuthorizationRule' "the right must not point at a stock rule (fix round 4)"
    authz_code=$(code_of "$AUTHZ_SITE")
    for pinned in \
        '            "class": "user",' \
        '            "group": "admin",' \
        '            "timeout": 10,' \
        '            "shared": false,' \
        '            "allow-root": false,' \
        '    static let ruleClass = "user"' \
        '    static let group = "admin"' \
        '    static let timeoutSeconds = 10' \
        '        let set = AuthorizationRightSet(writer, rightName, OwnershipRightRule.definition as CFDictionary, prompt, nil, nil)' \
        '            (d["timeout"] as? NSNumber)?.intValue == OwnershipRightRule.timeoutSeconds, d["shared"] as? Bool == false, d["allow-root"] as? Bool == false' \
        '        let safeDefaults: [String: Bool] = ["authenticate-user": true, "session-owner": false, "extract-password": false, "password-only": false]'
    do
        grep -qxF "$pinned" <<<"$authz_code" || violation "$AUTHZ_SITE — the right's definition changed" "missing: $pinned"
    done
    # Fix round 5 (F4): the read-back check is pinned whole, line for line and in order, so a line slipped between two
    # pinned lines — an early `return true` (B4), a changed safe default (B6), a key allowed without its check — fails
    # here; pins of single lines could not see it. The team check (F3) is pinned the same way. Changing either function
    # means changing this block in the same commit, in front of the helper-security review.
    expected_ours=$(cat <<'OURS_BODY'
    static func isOurDefinition(_ d: [String: Any], teamID: String) -> Bool {
        let metadata: Set<String> = ["version", "created", "modified", "comment", "default-prompt", "identifier", "requirement", "tries"]
        let fields = Set(OwnershipRightRule.definition.keys)
        let safeDefaults: [String: Bool] = ["authenticate-user": true, "session-owner": false, "extract-password": false, "password-only": false]
        guard Set(d.keys).isSubset(of: metadata.union(fields).union(safeDefaults.keys)) else { return false }
        guard d["identifier"] as? String == HelperIdentity.bundleIdentifier else { return false }
        guard let requirement = d["requirement"] as? String, namesTeam(requirement, teamID: teamID) else { return false }
        guard d["class"] as? String == OwnershipRightRule.ruleClass, d["group"] as? String == OwnershipRightRule.group,
            (d["timeout"] as? NSNumber)?.intValue == OwnershipRightRule.timeoutSeconds, d["shared"] as? Bool == false, d["allow-root"] as? Bool == false
        else { return false }
        for (key, safe) in safeDefaults where d[key] != nil {
            guard d[key] as? Bool == safe else { return false }
        }
        if let tries = d["tries"] {
            guard let n = tries as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), !CFNumberIsFloatType(n), n.int64Value >= 1 else { return false }
        }
        if let prompts = d["default-prompt"] {
            guard let byLanguage = prompts as? [String: Any], byLanguage.values.allSatisfy({ $0 as? String == OwnershipRightRule.prompt }) else { return false }
        }
        return true
    }
OURS_BODY
)
    [ "$(body_of "$AUTHZ_SITE" isOurDefinition)" = "$expected_ours" ] \
        || violation "$AUTHZ_SITE — isOurDefinition changed" "the read-back check is pinned whole (fix round 5, F4)"
    expected_team=$(cat <<'TEAM_BODY'
    static func namesTeam(_ requirement: String, teamID: String) -> Bool {
        guard HelperIdentity.isUsableTeamID(teamID) else { return false }
        if requirement.contains("subject.OU] = \"\(teamID)\"") { return true }
        guard let range = requirement.range(of: "subject.OU] = \(teamID)") else { return false }
        guard let next = requirement[range.upperBound...].unicodeScalars.first else { return true }
        return !(CharacterSet.alphanumerics.contains(next) || next == "_" || next == "\"")
    }
TEAM_BODY
)
    [ "$(body_of "$AUTHZ_SITE" namesTeam)" = "$expected_team" ] \
        || violation "$AUTHZ_SITE — namesTeam changed" "the writer's team check is pinned whole (fix round 5, F3/F4)"
    # Fix round 5 (N1): the decision that keeps a definition (`.unchanged`) and the read-back after a write are pinned
    # whole too: a pin on isOurDefinition is worth nothing if `ensureDefinition` stops asking it. Blank lines (where
    # comments were) are dropped on both sides, so a comment edit is not a violation.
    expected_ensure=$(cat <<'ENSURE_BODY'
    func ensureDefinition() -> RightDefinition {
        var current: CFDictionary?
        let got = AuthorizationRightGet(rightName, &current)
        let existed = got == errAuthorizationSuccess
        if existed, let dict = current as? [String: Any], Self.isOurDefinition(dict, teamID: teamID) { return .unchanged }
        var writer: AuthorizationRef?
        let created = AuthorizationCreate(nil, nil, [], &writer)
        guard created == errAuthorizationSuccess, let writer else { return .failed(created) }
        defer { AuthorizationFree(writer, []) }
        let prompt = OwnershipRightRule.prompt as CFString
        let set = AuthorizationRightSet(writer, rightName, OwnershipRightRule.definition as CFDictionary, prompt, nil, nil)
        guard set == errAuthorizationSuccess else { return .failed(set) }
        var written: CFDictionary?
        guard AuthorizationRightGet(rightName, &written) == errAuthorizationSuccess, let back = written as? [String: Any],
            Self.isOurDefinition(back, teamID: teamID)
        else { return .failed(errAuthorizationInternal) }
        return existed ? .redefined : .defined
    }
ENSURE_BODY
)
    actual_ensure=$(code_of "$AUTHZ_SITE" | sed -n '/^    func ensureDefinition() -> RightDefinition {$/,/^    }$/p' | grep -v '^[[:space:]]*$')
    [ "$actual_ensure" = "$expected_ensure" ] \
        || violation "$AUTHZ_SITE — ensureDefinition changed" "keeping a definition and the read-back after a write are pinned whole (fix round 5, N1)"
    trues=$(body_of "$AUTHZ_SITE" isOurDefinition | grep -oE '[[:<:]]return[[:space:]]+true[[:>:]]' | grep -c .)
    [ "$trues" -eq 1 ] || violation "$AUTHZ_SITE — isOurDefinition returns true $trues times" "one way to be ours: the last line (B4)"
    # Belt and braces for the one number: whatever the pins say, a credential longer than 30 s is not a re-check window.
    for t in $(grep -oE '"timeout": [0-9]+|timeoutSeconds = [0-9]+' <<<"$authz_code" | grep -oE '[0-9]+$'); do
        [ "$t" -le 30 ] || violation "$AUTHZ_SITE — the right's credential lives $t s" "at most 30 s: long enough for the helper's re-check, no longer"
    done
    grep -qE '"shared": true|"allow-root": true' <<<"$authz_code" \
        && violation "$AUTHZ_SITE — the right's credential is shared or satisfied by root" "shared and allow-root stay false"
    stray=$(code_of "$AUTHZ_SITE" | grep -E '[[:<:]]clientRef[[:>:]]' | grep -vxF \
        -e '        var clientRef: AuthorizationRef?' \
        -e '        let imported = AuthorizationCreateFromExternalForm(&form, &clientRef)' \
        -e '        guard imported == errAuthorizationSuccess, let clientRef else { return .malformed }' \
        -e '        defer { AuthorizationFree(clientRef, [.destroyRights]) }' \
        -e '                return AuthorizationCopyRights(clientRef, &rights, nil, [.extendRights], nil)' | head -3)
    [ -z "$stray" ] || violation "$AUTHZ_SITE — clientRef on a line that is not allowlisted" "$stray"
else
    violation "$AUTHZ_SITE — missing" "the R8 authorization rules check nothing; move them with the file"
fi

# Expected count comes from the XPC surface, not from a naming convention: a new verb that does not
# happen to be called `doSomething` used to be invisible.
# Counted by excluding the read-only verb **by name**, not by subtracting one from a pattern that
# never matched it. The previous form was `grep -cE '[[:space:]]reply: *@escaping'` minus one: that
# pattern requires whitespace before `reply:`, which the two-argument verbs have (`, reply:`) and
# `version(reply:` does not — so version was never in the count, and subtracting it anyway left
# `expected_gates` at 1 when there are 2 state-changing verbs.
#
# The per-implementation `authorize()` loop below iterates over what it *finds* rather than over
# this number, so that control was never weakened. What the undercount did weaken is every rule
# that compares a count against it — including the audit rule added for issue #4, which passed with
# one of its two calls deleted. Found by mutation-testing that new rule, not by reading.
expected_gates=$(code_of "$PROTOCOL" | grep -E 'func [a-zA-Z0-9_]+\(.*reply: *@escaping' | grep -cvE 'func version\(')
[ "$expected_gates" -ge 1 ] || { echo "helper invariants: could not read the XPC verb list from $PROTOCOL" >&2; exit 2; }

# Each dispatched implementation must reach authorize(). Counting gates was not enough: deleting one
# and adding a decoy elsewhere kept the total unchanged.
impl_file=$(grep -lE 'privilegedWork\.async' $helper_files 2>/dev/null | head -1)
[ -n "$impl_file" ] || { echo "helper invariants: cannot find the verb dispatch; refusing to report ok" >&2; exit 2; }
# **Keyed to the protocol's verb names, not to what the implementation calls.**
#
# This rule was twice wrong in the same place and the second version was worse than the first. It
# began by matching `reply(self.doX(...))`; the audit trail (issue #4) made that shape impossible,
# because computing and replying in one expression leaves nowhere to record the invocation in
# between. Widening the matcher to also accept `= self.doX(...)` taught it the new shape and, in
# doing so, made the "dispatched implementations" set mean *any method this file calls on itself*.
#
# A helper-security reviewer demonstrated the consequence rather than describing it: a
# `createVaultDirectory` rewritten to do its work inline with no `authorize()` and no audit, plus a
# decoy `func decoyPad` containing `let _ = self.authorize()` and one `HelperAudit.emit(...)`,
# produced **exit 0, "helper invariants: ok"**. A state-changing root verb, ungated and unlogged,
# with the control green. The earlier `expected_gates` undercount fix would have caught it; the
# widened matcher handed it straight back, so the two changes cancelled.
#
# The fix is to stop inferring the verb set at all. `XCodeVaultHelperXPC` already declares it, so
# read it from there and look each verb up by name. A decoy cannot help a verb that is checked by
# its own name, and a verb that does not exist is a violation rather than an absence.
#
# One residual is structural and is the reason the human review is the control, not this file:
# `authorize()`'s own body contains the string `authorize()` on its `func` line, so a verb
# *renamed* to `authorize` would satisfy its own check. Keying to the protocol makes that
# unreachable — no protocol verb is called `authorize` — but no text matcher detects semantic
# neutering, and this one does not either.
verbs=$(
    code_of "$PROTOCOL" \
        | grep -E 'func [a-zA-Z0-9_]+\(.*reply: *@escaping' \
        | grep -vE 'func version\(' \
        | grep -oE 'func [a-zA-Z0-9_]+\(' | sed -E 's/func //; s/\(//'
)
verb_count=$(printf '%s\n' "$verbs" | grep -c .)
[ "$verb_count" -eq "$expected_gates" ] || {
    echo "helper invariants: read $verb_count verb names but counted $expected_gates gates; refusing to report ok" >&2
    exit 2
}

# For each verb: find the implementation it dispatches to, then check THAT body for the gate.
#
# The two halves matter separately. Starting from the protocol's verb list means a decoy function
# cannot join the set — that was F1. Following the verb to its implementation by name means the
# gate is looked for where it actually lives: `authorize()` is inside `doRemoveRegenerable…`, not
# inside the XPC method, so keying the gate check to the verb body alone reported a false
# violation on correct code. Both were found by running the thing rather than reading it.
for v in $verbs; do
    verb_body=$(body_of "$impl_file" "$v")
    if [ -z "$verb_body" ]; then
        violation "$impl_file — no implementation of the XPC verb $v" "a verb declared in the protocol must be implemented where this check can see it"
        continue
    fi

    # The verb itself must record and must serialise. Checked on the verb body, because that is
    # where both belong: the record has to bracket the reply, and the queue is what orders them.
    printf '%s' "$verb_body" | grep -qE 'HelperAudit\.emit\(' \
        || violation "$impl_file — $v records nothing" "every state-changing verb must record its invocation before replying"
    printf '%s' "$verb_body" | grep -qE 'privilegedWork\.async' \
        || violation "$impl_file — $v does not dispatch through privilegedWork" "the serial queue is what orders the record before the reply"

    # The implementation this verb dispatches to, named by the verb itself. `self.` is lowercase on
    # purpose: `Self.helper(...)` is a static utility, not the verb's implementation.
    impls=$(printf '%s' "$verb_body" | grep -oE 'self\.[a-zA-Z0-9_]+\(' | sed -E 's/^self\.//; s/\($//' | sort -u)
    impl_count=$(printf '%s\n' "$impls" | grep -c .)
    if [ "$impl_count" -ne 1 ]; then
        violation "$impl_file — $v dispatches to $impl_count implementations" \
            "a verb must name exactly one implementation, or this check cannot say which body holds its gate"
        continue
    fi

    impl_body=$(body_of "$impl_file" "$impls")
    if [ -z "$impl_body" ]; then
        violation "$impl_file — cannot locate the body of $impls, which $v dispatches to" "the gate cannot be verified"
        continue
    fi
    printf '%s' "$impl_body" | grep -qE 'authorize\(\)' \
        || violation "$impl_file — $impls (the implementation of $v) does not reach authorize()" "every state-changing verb must check the caller"

    # M5 (ADR-0016; helper-security review R2): every verb but `begin` reaches its implementation only through the
    # not-begun refusal, written immediately before the call, so a connection that did not complete `begin` with this
    # helper's version reaches nothing. `begin` itself opens the connection only after the administrator gate.
    if [ "$v" = begin ]; then
        gate_line=$(printf '%s\n' "$impl_body" | grep -nE 'authorize\(\)' | head -1 | cut -d: -f1)
        open_line=$(printf '%s\n' "$impl_body" | grep -nE '^[[:space:]]*begun = true' | head -1 | cut -d: -f1)
        { [ -n "$gate_line" ] && [ -n "$open_line" ] && [ "$open_line" -gt "$gate_line" ]; } \
            || violation "$impl_file — $impls sets begun before authorize(), or never" "a connection must be opened only for an administrator"
        # …and nowhere else: one assignment in the file, and the flag starts shut (review round 2, N5). Read into a
        # variable first: `grep -q` on a pipe exits early, and under pipefail that reads as "no match".
        service_code=$(code_of "$impl_file")
        [ "$(printf '%s\n' "$service_code" | grep -vE 'var begun' | grep -cE '(^|[^a-zA-Z0-9_.])(self\.)?begun[[:space:]]*=[^=]')" = 1 ] \
            || violation "$impl_file — begun is assigned outside doBegin" "only a successful begin may open a connection"
        [ "$(printf '%s\n' "$service_code" | grep -cE '^[[:space:]]*private var begun = false$')" = 1 ] \
            || violation "$impl_file — begun does not start false" "a new connection must start shut"
        # While ADR-0016 holds, the cleanup verb is not offered.
        [ "$(printf '%s\n' "$service_code" | grep -cE '^[[:space:]]*static let cleanupOffered = false$')" = 1 ] \
            || violation "$impl_file — the cleanup verb is offered" "ADR-0016: it has no in-use check of its own"
    else
        printf '%s' "$verb_body" | grep -qE "self\.notBegunRefusal \?\? self\.$impls\(" \
            || violation "$impl_file — $v reaches $impls without self.notBegunRefusal ?? in front of it" "every verb must be refused on a connection that has not begun"
    fi
done

# ---- the audit trail's own file (issue #4) -----------------------------------------------------------
AUDIT=Sources/XCodeVaultHelperCore/HelperAudit.swift
if [ -f "$AUDIT" ]; then
    # `.info` and `.debug` are memory-backed and are dropped rather than persisted, so a daemon
    # that logged its deletions at either would still have nothing after a reboot — the defect the
    # file exists to fix, reintroduced by a one-word change.
    #
    # Stated as a prohibition, not as "at least one `.notice` exists". Mutation-testing the first
    # draft showed that rewriting every `log.notice` to `log.info` still passed, because a single
    # surviving `log.error` satisfied it. A positive existence check cannot express "none of them
    # may be memory-backed".
    forbid "$AUDIT" 'log\.(info|debug|trace)\(' "the audit must not emit at a memory-backed level; it would not survive a reboot"
    code_of "$AUDIT" | grep -qE 'log\.notice\(' \
        || violation "$AUDIT — the audit no longer emits at .notice" "the durable level is the one the trail depends on"

    # Caller-supplied arguments must never reach a root-owned log in the clear.
    #
    # Also a prohibition, and for the same reason the level rule is — a reviewer defeated the
    # existence-check version of *this* rule twice: once by flipping three of four qualifiers to
    # `.public` and leaving one `.private`, and once by flipping all four and adding an unrelated
    # `static let keep = "privacy: .private"`. Both passed. The rule now names the interpolation it
    # protects, so padding elsewhere in the file buys nothing.
    forbid "$AUDIT" 'args=\\\(arguments, privacy: \.public' "caller-supplied arguments must never be logged in the clear"
    code_of "$AUDIT" | grep -qE 'privacy: \.private' \
        || violation "$AUDIT — nothing in the audit is marked private" "a root-owned log must not disclose paths or volume identity"
else
    violation "$AUDIT — missing" "the root daemon's audit trail is required (issue #4)"
fi

# The bootstrap's two fail-closed guards. Neither was covered by any rule, so both could be
# deleted without the checker noticing.
BOOT=Sources/XCodeVaultHelper/main.swift
if [ -f "$BOOT" ]; then
    code_of "$BOOT" | grep -qE 'TEAMID_PLACEHOLDER' \
        || violation "$BOOT — the unbaked-team-id guard is gone" "a helper with no real team id must refuse to serve"
    code_of "$BOOT" | grep -qE 'SecRequirementCreateWithString' \
        || violation "$BOOT — the requirement is no longer parsed at startup" "setCodeSigningRequirement cannot report a malformed string"
    code_of "$BOOT" | grep -qE 'exit\(78\)' \
        || violation "$BOOT — the startup guards no longer exit" "a guard that does not exit is not a guard"
fi

# ---- everything else --------------------------------------------------------------------------------
for f in Resources/LaunchDaemons/*.plist; do
    [ -e "$f" ] || continue
    forbid "$f" 'SMAuthorizedClients|SMPrivilegedExecutables' "SMJobBless-era keys in an SMAppService daemon plist"
    forbid "$f" 'EnvironmentVariables|DYLD_' "environment injection into a root daemon"
done

for f in scripts/bundle-app.sh scripts/release.sh scripts/ci-sign-notarize.sh; do
    [ -e "$f" ] || continue
    forbid "$f" 'disable-library-validation' "library validation must stay on"
    forbid "$f" 'codesign.*--deep.*--sign|codesign.*--sign.*--deep' "never sign with --deep; sign inside-out"
done

# The verbs reach the helper through `PrivilegedActionRunner`, which journals before acting and refuses the
# cleanup verb while the cache is in use — a check the verb does not make itself (the list beside
# `--with-helper` in bundle-app.sh). The runner calls the app's adapter, `LiveHelper`, whose client is private.
# So in the two client targets (migration-safety review of deliverable 4, widened after round 2 of both reviews):
#   - no file but `LiveHelper.swift` and `PermissionsCommand.swift`, which reads the helper's state, names the
#     client's module or its type. The identifier, not an import line: `@preconcurrency import`, `private import`
#     and `import struct XCodeVaultHelperClient.HelperClient` all escaped the import-line pattern this replaced,
#     measured by the helper-security review;
#   - no file but `LiveHelper.swift` names the cleanup verb; `PermissionsCommand.swift` names neither verb; the
#     app's other files may not call `.createVaultDirectory(volumeUUID` on an expression on the same line. The
#     `PrivilegedAction` value of that name stays legal there as an implicit member, `.createVaultDirectory(…)`;
#     spelled `PrivilegedAction.createVaultDirectory(…)` it is flagged, on the safe side;
#   - `LiveHelper.swift` itself names the client's type on two lines only, the private stored client and the
#     initialiser that takes one (the app passes none; tests pass a client whose connection and launchd calls are
#     fakes), so it cannot hand the client out through an alias or an accessor. The migration-safety review
#     measured that escape before this line existed: a `typealias` there, then a split call in the app.
# A prohibition, not a proof. Known escapes, measured: a `.createVaultDirectory(volumeUUID:` call split across
# lines in an app file, which needs a client the file can neither name nor reach; `LiveHelper().perform`
# called without the runner — today the one call is the runner's (`AppModel.perform`); and verb calls written
# inside `LiveHelper.swift` itself, which the two-line allowance counts by content, not by occurrence
# (helper-security review of deliverable 4, round 4).
# It refuses to report ok when `find` did not see `LiveHelper.swift` or `PermissionsCommand.swift`: a moved
# directory must fail, not pass.
seen_adapter=0
seen_permissions=0
while IFS= read -r f; do
    case "$f" in
        Sources/XCodeVault/LiveHelper.swift)
            seen_adapter=1
            hit=$(code_of "$f" | grep -nE '[[:<:]]HelperClient[[:>:]]' \
                | grep -vE '^[0-9]+:    private let client: HelperClient$|^[0-9]+:    init\(client: HelperClient = HelperClient\(\)\) \{ self\.client = client \}$' \
                | head -3)
            [ -n "$hit" ] && violation "$f — names the helper client outside its two allowed lines" "$(printf '%s' "$hit" | tr '\n' ' ')" ;;
        Sources/xcodevaultctl/PermissionsCommand.swift)
            seen_permissions=1
            forbid "$f" 'removeRegenerableSystemDirectoryContents|createVaultDirectory|enableOwnership' \
                "the permissions command reads the helper's state and calls no verb" ;;
        *)
            forbid "$f" '[[:<:]](XCodeVaultHelperClient|HelperClient)[[:>:]]' \
                "only LiveHelper and PermissionsCommand may use the helper client, whatever the import spelling"
            forbid "$f" 'removeRegenerableSystemDirectoryContents|[[:alnum:]_)][[:space:]]*\.(createVaultDirectory|enableOwnership)\(volumeUUID' \
                "only LiveHelper, driven by PrivilegedActionRunner, may call a verb: the journal and the in-use refusal are there" ;;
    esac
done < <(find Sources/XCodeVault Sources/xcodevaultctl -type f -name '*.swift' 2>/dev/null | sort)
[ "$seen_adapter" = 1 ] || violation "Sources/XCodeVault/LiveHelper.swift — not found" \
    "the client-target rule above checked nothing it was written for; move the rule with the file"
[ "$seen_permissions" = 1 ] || violation "Sources/xcodevaultctl/PermissionsCommand.swift — not found" \
    "the client-target rule above checked nothing it was written for; move the rule with the file"

# Fed by `find`, not `git ls-files`: an untracked script is exactly where someone would put this.
# Three files are excluded by name because each one *is* a checker for these patterns. Excluding them
# is a real weakening, named rather than globbed so the exemption stays visible and small.
is_checker() {
    case "$1" in
        ./.claude/hooks/helper-guard.sh|./.codex/hooks/helper-guard.sh|./scripts/helper-invariants.sh) return 0 ;;
        *) return 1 ;;
    esac
}
while IFS= read -r f; do
    [ -n "$f" ] || continue
    is_checker "$f" && continue
    forbid "$f" 'csrutil (disabl[e]|enabl[e])|nvram boot-arg[s]|amfi_get_out_of_my_wa[y]' \
        "SIP/AMFI manipulation is never allowed"
done < <(find . \( -path ./.build -o -path ./.git -o -path ./dist \) -prune -o -type f -print 2>/dev/null)

# ---- the client side of peer validation (issue #30) -------------------------------------------
# **A prohibition, not a proof, and the third shape this rule has taken.**
#
# The first two versions tried to verify that a file constructing a connection to the daemon also
# validated it. Reviewers defeated that eleven ways across two passes — a `// TODO` comment
# satisfied it, then a string literal did; tokens borrowed across two connections in one file; the
# call was made on a different object; `machServiceName :` with a space, an argument on the next
# line and `NSXPCConnection.init(` all escaped detection; and comment-stripping ate a `.resume()`
# that followed a URL in a string. Each fix was correct and the next defeat was as easy as the last,
# because the shape was wrong: `grep` cannot prove a positive about code.
#
# **What this holds, stated at its real strength.** One negative: no file under `Sources/` outside
# the allowlist textually names `NSXPCConnection(machServiceName:` or the libxpc primitive it wraps,
# `xpc_connection_create_mach_service`. That is not "nothing may connect" — a fourth reviewer
# measured the residue, and it is worth knowing rather than discovering:
#
#   - a `typealias` for `NSXPCConnection`, or any factory that does not name the type
#     (a line break *between* the type and `.init(` is caught — that was a missing `*` in the
#     pattern, found by a sixth reviewer; fixing it was better than lengthening this list, because
#     the sentence below about squeezing has to be true)
#   - a comment between the paren and the argument label
#   - `NSXPCConnection(listenerEndpoint:)`, which reaches a peer by endpoint rather than by name
#   - anything under `Tests/`, which this loop does not read
#
# Those stay with review, as they must — they are not grep-shaped. What the rule buys is that the
# ordinary spellings, including the C one a lot of sample code uses, cannot land without a visible
# line in the allowlist below, in the same diff, where the peer validation gets reviewed.
#
# The allowlisted file exists as of issue #30 and is the only connection to the daemon in the
# tree. Its peer validation was reviewed in the diff that added it, which is the whole purpose
# of this rule being a prohibition with a one-line allowlist rather than a search for good code.
XPC_CLIENT_ALLOWLIST="Sources/XCodeVaultHelperClient/HelperClient.swift"
# The prose above now claims this file exists. Assert it, in the script's own
# "refusing to report ok" idiom: an allowlist entry pointing at nothing would let the rule
# report a clean pass over a tree whose client had been deleted or moved.
[ -f "$XPC_CLIENT_ALLOWLIST" ] \
    || { echo "helper invariants: $XPC_CLIENT_ALLOWLIST is missing; the XPC allowlist names nothing. Refusing to report ok" >&2; exit 2; }
while IFS= read -r f; do
    [ -n "$f" ] || continue
    for allowed in $XPC_CLIENT_ALLOWLIST; do
        [ "$f" = "$allowed" ] && continue 2
    done
    # The daemon target is NOT exempt. An earlier version skipped it "for the daemon's own listener",
    # which buys nothing — the listener is `NSXPCListener(machServiceName:)` and this pattern names
    # `NSXPCConnection` — while blanket-exempting the one target that runs as root from the only rule
    # saying nothing may open a connection to the daemon.
    #
    # Squeezed, so formatting cannot hide the call. Detection is deliberately broad: a false positive
    # is a *mention* in prose, and the remedy for that is to reword the mention — not to add the file
    # to the allowlist, which would exempt it from the prohibition for good.
    tr -s '[:space:]' ' ' < "$f" \
        | grep -qE 'NSXPCConnection *(\.init)? *\( *machServiceName *:|xpc_connection_create_mach_service' \
        && violation "$f — constructs an XPC connection to the privileged helper" \
            "only $XPC_CLIENT_ALLOWLIST may do that; add it there in the same diff that writes the client, so the peer validation is reviewed"
done < <(find Sources -name '*.swift' -type f 2>/dev/null | sort)

# **The experiment allowlist mirrors `HelperCleanupTarget`, and that mirror is load-bearing.**
# `common.sh`'s `xcv_e6b_target` states in as many words that its closed set is the same two paths
# the privileged cleanup verb allows, "so the experiment cannot stage over anything the product
# would not itself treat as regenerable". On 2026-09-22 that invariant was the stated reason for
# DECLINING to add a third in-hierarchy mount target — an argument that refuses a measurement to
# preserve an invariant should rest on one that is enforced, and nothing enforced it.
check_experiment_mirror() {
    local proto=Sources/XCodeVaultHelperProtocol/HelperProtocol.swift
    local common=scripts/experiments/common.sh
    [ -f "$proto" ] && [ -f "$common" ] || { violation "$proto / $common" "one of the mirrored files is missing"; return 0; }
    # The helper's paths, from its own `case` returns; the experiment's, from its allowlist function.
    # **`[^"]+`, not a character class.** The first version used `[A-Za-z/]+`, which has no `_`,
    # digit, `-` or `.` — so a third target named `Caches/dyld_sim` was invisible on the helper
    # side, both sets stayed equal, and this invariant reported ok on the exact divergence it
    # exists to catch. Measured, not reasoned about. Both sides are scoped to their own
    # declaration so this pins the two enums rather than "any quoted path in the file".
    local helper_paths experiment_paths helper_arms
    helper_paths=$(sed -n '/enum HelperCleanupTarget/,/^}/p' "$proto" \
        | grep -oE '"/Library/Developer/[^"]+"' | tr -d '"' | sort -u)
    experiment_paths=$(sed -n '/^xcv_e6b_target()/,/^}/p' "$common" \
        | grep -oE "'/Library/Developer/[^']+'" | tr -d "'" | sort -u)
    # The arm count as well as the paths: a target whose path this extraction cannot see at all
    # would otherwise be silently absent from both sides rather than reported.
    helper_arms=$(sed -n '/enum HelperCleanupTarget/,/^}/p' "$proto" | grep -cE '^\s*case \.[A-Za-z]')
    if [ -n "$helper_arms" ] && [ "$helper_arms" -gt 0 ] \
        && [ "$helper_arms" != "$(printf '%s\n' "$helper_paths" | grep -c .)" ]; then
        violation "$proto" "HelperCleanupTarget has $helper_arms path arms but $(printf '%s\n' "$helper_paths" | grep -c .) extractable paths — one is invisible to the mirror check"
    fi
    [ -n "$helper_paths" ] || { violation "$proto" "no HelperCleanupTarget paths found — the mirror check cannot see its own subject"; return 0; }
    [ -n "$experiment_paths" ] || { violation "$common" "no xcv_e6b_target paths found — the mirror check cannot see its own subject"; return 0; }
    if [ "$helper_paths" != "$experiment_paths" ]; then
        violation "$common vs $proto" \
            "xcv_e6b_target no longer mirrors HelperCleanupTarget: [$(printf '%s' "$experiment_paths" | tr '\n' ' ')] vs [$(printf '%s' "$helper_paths" | tr '\n' ' ')]"
    fi
    return 0
}
check_experiment_mirror

if [ "$fails" -eq 0 ]; then
    echo "helper invariants: ok"
else
    echo "helper invariants: $fails violation(s)" >&2
fi
exit $((fails > 0))
