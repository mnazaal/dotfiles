#!/usr/bin/env bash
# Contract for `agent-checkpoint`: snapshot the working tree into a git ref so
# that a bad turn can be undone. Git only protects COMMITTED work; this covers
# uncommitted and untracked work too.
#
# Harness-agnostic by design, like the rest of ~/.agents: one script, invoked by
# whatever per-turn hook each harness provides. Refs are namespaced by
# AGENT_BRANCH_PREFIX — the same convention the shared git hooks already use —
# so checkpoints from different agents never collide.
#
# The mechanism is a temporary index (GIT_INDEX_FILE + add -A + write-tree +
# commit-tree), NOT `git stash create`, which silently omits untracked files:
# precisely the agent-authored work most at risk.
set -euo pipefail

repo=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
script="$repo/.local/scripts/agent-checkpoint"
tmp=$(mktemp -d)
trap 'chmod -R u+w "$tmp" 2>/dev/null || true; rm -r "$tmp" 2>/dev/null || true' EXIT

# Hermetic git config. The checkpoint pins core.hooksPath to the GLOBAL value
# (behavior 23), so without this the user's real global hooks would run on
# fixture refs and decide these tests. The identity lives here too: the
# checkpoint commits through a scratch GIT_DIR that never reads a fixture's own
# config, and git's fallback guess fails on a host whose name has no domain
# ("unable to auto-detect email address").
identity='[user]\n\tuseConfigOnly = true\n\tname = fixture\n\temail = t@example.invalid\n'
printf "[core]\\n\\thooksPath = %s/nohooks\\n$identity" "$tmp" >"$tmp/global.gitconfig"
export GIT_CONFIG_GLOBAL="$tmp/global.gitconfig" GIT_CONFIG_NOSYSTEM=1

fail() {
	printf 'agent-checkpoint: %s\n' "$1" >&2
	exit 1
}

# A fresh fixture repo per behavior, so one test cannot mask another.
new_repo() { # name -> path
	local r="$tmp/$1"
	mkdir -p "$r" "$tmp/nohooks"
	git init -q "$r"
	git -C "$r" config core.hooksPath "$tmp/nohooks"
	git -C "$r" config user.email t@example.invalid
	git -C "$r" config user.name fixture
	printf 'original\n' >"$r/tracked.txt"
	printf 'junk.log\n' >"$r/.gitignore"
	git -C "$r" add tracked.txt .gitignore
	git -C "$r" commit -q -m init
	printf '%s' "$r"
}

refs_of() { git -C "$1" for-each-ref --format='%(refname)' refs/agent-checkpoint; }

run_in() { # repo [env assignments...] -> run the script there
	local r=$1
	shift
	(cd "$r" && env "$@" "$script" >/dev/null)
}

[ -x "$script" ] || fail "not executable (or missing): $script"

# --- 1. Outside a repo it is a silent no-op, never an error ------------------
mkdir -p "$tmp/norepo"
out=$(cd "$tmp/norepo" && GIT_CEILING_DIRECTORIES="$tmp" "$script" 2>&1) ||
	fail "non-zero exit outside a git repo"
[ -z "$out" ] || fail "expected silence outside a git repo, got: $out"

# --- 2. A clean tree records nothing -----------------------------------------
r=$(new_repo clean)
run_in "$r" || fail "non-zero exit on a clean tree"
[ -z "$(refs_of "$r")" ] || fail "a clean tree should not create a checkpoint ref"

# --- 3. Tracked modifications are captured -----------------------------------
r=$(new_repo tracked)
printf 'MODIFIED\n' >"$r/tracked.txt"
run_in "$r" || fail "non-zero exit on a dirty tree"
ref=$(refs_of "$r")
[ -n "$ref" ] || fail "a dirty tree should create exactly one checkpoint ref"
[ "$(git -C "$r" show "$ref:tracked.txt")" = "MODIFIED" ] ||
	fail "checkpoint did not capture the modified content"

# --- 4. Untracked files are captured (what `git stash create` misses) --------
r=$(new_repo untracked)
printf 'brand new\n' >"$r/untracked.txt"
run_in "$r" || fail "non-zero exit with an untracked file"
ref=$(refs_of "$r")
[ -n "$ref" ] || fail "an untracked-only change should still create a checkpoint"
git -C "$r" ls-tree -r --name-only "$ref" | grep -qx 'untracked.txt' ||
	fail "checkpoint omitted an untracked file — the stash-create bug"

# --- 5. Ignored files stay out of the snapshot -------------------------------
r=$(new_repo ignored)
printf 'MODIFIED\n' >"$r/tracked.txt"
printf 'noise\n' >"$r/junk.log"
run_in "$r" || fail "non-zero exit with an ignored file"
if git -C "$r" ls-tree -r --name-only "$(refs_of "$r")" | grep -qx 'junk.log'; then
	fail "checkpoint captured a gitignored file"
fi

# --- 6. Refs are namespaced per agent, and default when unset ----------------
# Nothing here is claude-specific; two harnesses checkpointing the same repo
# must not collide.
r=$(new_repo namespaced)
printf 'MODIFIED\n' >"$r/tracked.txt"
run_in "$r" AGENT_BRANCH_PREFIX=pi || fail "non-zero exit with a prefix set"
refs_of "$r" | grep -q '^refs/agent-checkpoint/pi/' ||
	fail "checkpoint ref was not namespaced under the agent prefix"

r=$(new_repo unprefixed)
printf 'MODIFIED\n' >"$r/tracked.txt"
run_in "$r" -u AGENT_BRANCH_PREFIX || fail "non-zero exit with no prefix set"
refs_of "$r" | grep -q '^refs/agent-checkpoint/agent/' ||
	fail "checkpoint ref did not fall back to the 'agent' namespace"

# --- 7. Snapshotting leaves the working state untouched ----------------------
r=$(new_repo sideeffects)
printf 'MODIFIED\n' >"$r/tracked.txt"
printf 'brand new\n' >"$r/untracked.txt"
before_status=$(git -C "$r" status --porcelain)
before_head=$(git -C "$r" rev-parse HEAD)
run_in "$r" || fail "non-zero exit in side-effect check"
[ "$(git -C "$r" status --porcelain)" = "$before_status" ] ||
	fail "checkpoint changed the index or working tree"
[ "$(git -C "$r" rev-parse HEAD)" = "$before_head" ] || fail "checkpoint moved HEAD"
[ "$(git -C "$r" stash list | wc -l)" -eq 0 ] || fail "checkpoint pushed onto the stash stack"
[ "$(cat "$r/tracked.txt")" = "MODIFIED" ] || fail "checkpoint altered a working file"
[ -f "$r/untracked.txt" ] || fail "checkpoint removed an untracked file"

# --- 8. Exit status separates "captured nothing" from "captured, filed oddly" -
# This is what the per-Bash hook gates on, so the two cases must not share an
# exit code. An unwritable .git captures NOTHING, so there is no snapshot to
# recover from and that turn must stop. The converse -- a snapshot that exists but
# whose ref could not be written -- is case 17 and exits 0, because wedging the
# session buys nothing when the work is already recoverable.
r=$(new_repo unwritable)
printf 'MODIFIED\n' >"$r/tracked.txt"
chmod -R a-w "$r/.git"
rc=0
out=$( (cd "$r" && "$script" 2>&1 >/dev/null) ) || rc=$?
chmod -R u+w "$r/.git"
[ "$rc" -ne 0 ] || fail "a checkpoint that captured nothing must exit non-zero"
printf '%s' "$out" | grep -q 'NOT recoverable' ||
	fail "a fatal checkpoint must say the work is not recoverable, got: $out"

# --- 9. A repo with no commits still gets a checkpoint -----------------------
# An unborn HEAD is where work is LEAST recoverable: there is no history to fall
# back on, so a silent no-op here loses everything the agent has written.
r="$tmp/unborn"
mkdir -p "$r"
git init -q "$r"
git -C "$r" config core.hooksPath "$tmp/nohooks"
git -C "$r" config user.email t@example.invalid
git -C "$r" config user.name fixture
printf 'precious\n' >"$r/new.txt"
run_in "$r" || fail "non-zero exit in a repo with no commits"
ref=$(refs_of "$r")
[ -n "$ref" ] || fail "an unborn HEAD should still create a checkpoint"
git -C "$r" ls-tree -r --name-only "$ref" | grep -qx 'new.txt' ||
	fail "checkpoint omitted the only file in a repo with no commits"
[ "$(git -C "$r" rev-list --count "$ref")" = "1" ] ||
	fail "checkpoint on an unborn HEAD should be parentless"

# --- 11. The legitimate no-ops stay silent -----------------------------------
# Only failure is loud. A clean tree is not a failure, and warning on every
# turn would train the user to ignore the one message that matters.
r=$(new_repo quietnoop)
out=$(cd "$r" && "$script" 2>&1) || fail "non-zero exit on a clean tree"
[ -z "$out" ] || fail "expected silence on a clean tree, got: $out"

# --- 12. Two snapshots in the same second both survive -----------------------
# The ref name is a timestamp. At second resolution two checkpoints inside one
# second collided and the later silently OVERWROTE the earlier — destroying the
# very state a recovery would want. Reproduced before this was fixed.
# Name the namespace instead of inheriting it: the assertions below query one
# explicitly, so leaving the prefix ambient made the block pass or fail on
# whether the caller's shell happened to export the same value. It passed under
# a launcher and failed from a plain shell, where the script falls back to
# its default namespace and the query below then matches nothing.
r=$(new_repo collision)
printf 'FIRST\n' >"$r/tracked.txt"
run_in "$r" AGENT_BRANCH_PREFIX=claude || fail "non-zero exit on first same-second snapshot"
printf 'SECOND\n' >"$r/tracked.txt"
run_in "$r" AGENT_BRANCH_PREFIX=claude || fail "non-zero exit on second same-second snapshot"
[ "$(refs_of "$r" | wc -l)" -eq 2 ] ||
	fail "two snapshots in one second collapsed into one ref (timestamp collision)"
# Do not trust the two runs to have landed in the same wall-clock second — that
# would pass by accident whenever they straddle a boundary. Assert the property
# that makes a collision impossible instead: nanosecond names, fixed width.
for n in $(refs_of "$r" | sed 's|.*/||'); do
	case $n in
	*[!0-9]*) fail "checkpoint ref name is not numeric: $n" ;;
	esac
	[ "${#n}" -eq 19 ] ||
		fail "checkpoint ref name is ${#n} digits, expected 19 (seconds+nanoseconds): $n"
done
# The newest ref by the script's OWN selector must be the newest snapshot: this
# is the ordering the dedup guard and every reader depend on.
newest=$(git -C "$r" for-each-ref --sort=-refname --count=1 \
	--format='%(objectname)' 'refs/agent-checkpoint/claude/')
[ "$(git -C "$r" show "$newest:tracked.txt")" = "SECOND" ] ||
	fail "for-each-ref --sort=-refname did not return the newest snapshot"

# A second-resolution name left over from before the nanosecond change must
# still lose to a nanosecond one, or the first checkpoint after the upgrade
# would dedup against a stale ref.
git -C "$r" update-ref "refs/agent-checkpoint/claude/1700000000" "$newest"
newest_after=$(git -C "$r" for-each-ref --sort=-refname --count=1 \
	--format='%(refname)' 'refs/agent-checkpoint/claude/')
case $newest_after in
*/1700000000) fail "a legacy second-resolution ref outranked a nanosecond one" ;;
esac

# --- 13. An unchanged tree does not create a second ref ----------------------
# Measured on the real repo before this guard: 241 refs over 114 distinct trees.
# Most turns (and every turn that only reads) leave the tree identical, so
# without this the ref count tracks turns rather than states.
r=$(new_repo dedup)
printf 'MODIFIED\n' >"$r/tracked.txt"
run_in "$r" || fail "non-zero exit on first snapshot"
first=$(refs_of "$r" | wc -l)
[ "$first" -eq 1 ] || fail "expected exactly one ref after the first snapshot"
run_in "$r" || fail "non-zero exit on repeat snapshot"
[ "$(refs_of "$r" | wc -l)" -eq 1 ] ||
	fail "an unchanged tree created a second checkpoint ref"

# --- 14. A changed tree still creates a new ref ------------------------------
# The dedup guard must compare trees, not just "have we ever checkpointed".
printf 'MODIFIED AGAIN\n' >"$r/tracked.txt"
run_in "$r" || fail "non-zero exit after a real change"
[ "$(refs_of "$r" | wc -l)" -eq 2 ] ||
	fail "a changed tree should create a second checkpoint ref"

# --- 15. Dedup is per agent, not global --------------------------------------
# Two harnesses in one repo must each keep their own recovery trail, even when
# they observe the same tree.
run_in "$r" AGENT_BRANCH_PREFIX=pi || fail "non-zero exit for a second agent"
refs_of "$r" | grep -q '^refs/agent-checkpoint/pi/' ||
	fail "a second agent was deduped against another agent's checkpoint"

# --- 16. A path git cannot index costs that path, not the whole snapshot -----
# The harness masks its own denied paths as /dev/null character devices at the
# root of EVERY project it opens. A masked path that is ALSO tracked makes
# `git add -A` fail outright ("can only add regular files, symbolic links or
# git-directories"), which took the snapshot down with it in every repo. A FIFO
# at a tracked path reproduces that refusal exactly and needs no privileges.
r=$(new_repo unindexable)
printf 'REAL EDIT\n' >>"$r/other.txt"
git -C "$r" add other.txt
git -C "$r" commit -q -m other
rm "$r/tracked.txt"
mkfifo "$r/tracked.txt"
printf 'MUST SURVIVE\n' >>"$r/other.txt"
run_in "$r" || fail "an unindexable path aborted the whole snapshot"
[ "$(refs_of "$r" | wc -l)" -eq 1 ] ||
	fail "no checkpoint ref written when a tracked path was unindexable"
snap=$(refs_of "$r")
git -C "$r" show "$snap:other.txt" | grep -q 'MUST SURVIVE' ||
	fail "the real edit was lost from a snapshot taken beside an unindexable path"
# The masked path keeps its committed content rather than vanishing from the
# tree, because read-tree seeds the index from HEAD before add runs.
git -C "$r" show "$snap:tracked.txt" | grep -q 'original' ||
	fail "the unindexable path should keep its HEAD content in the snapshot"

# --- 17. A snapshot that exists but files oddly is a note, not a failure -----
# The commit object is written before the ref is. If only the ref update fails
# the work IS recoverable (git fsck --lost-found finds it), so the script must
# say so and still exit 0 -- otherwise the hook blocks every Bash call in a
# session over a snapshot that succeeded.
r=$(new_repo danglingref)
printf 'MODIFIED\n' >"$r/tracked.txt"
chmod -R a-w "$r/.git/refs"
rc=0
out=$( (cd "$r" && "$script" 2>&1 >/dev/null) ) || rc=$?
chmod -R u+w "$r/.git/refs"
[ "$rc" -eq 0 ] ||
	fail "a snapshot that exists must exit 0 even when its ref could not be written"
printf '%s' "$out" | grep -q 'dangling at' ||
	fail "expected the dangling snapshot to be named, got: $out"
printf '%s' "$out" | grep -q 'NOT recoverable' &&
	fail "a dangling but existing snapshot must not claim the work is unrecoverable"

# --- 18. an unreadable working tree is not a clean one -----------------------
# `git status` failing and `git status` reporting nothing used to be the same
# event: the status was discarded, so a held index.lock or an unreadable index
# returned "nothing to snapshot" and exit 0 while work sat uncaptured.
r=$(new_repo statusfail)
printf 'MODIFIED\n' >"$r/tracked.txt"
chmod 000 "$r/.git/index"
rc=0
out=$( (cd "$r" && "$script" 2>&1 >/dev/null) ) || rc=$?
chmod 644 "$r/.git/index"
[ "$rc" -ne 0 ] || fail "a working tree that cannot be read must not report success"
printf '%s' "$out" | grep -q 'git status failed' ||
	fail "expected the unreadable tree to be named, got: $out"

# --- 19. indexing that captures nothing is a failure, not a checkpoint --------
# --ignore-errors must tolerate ONE bad path without costing the snapshot, but
# must not let indexing fail so completely that the tree still equals HEAD's --
# that snapshot is byte-identical to the last commit while claiming to hold the
# turn's work. The discriminator is the tree, not the exit status.
r=$(new_repo addfail)
printf 'MODIFIED\n' >"$r/tracked.txt"
chmod 000 "$r/tracked.txt"
rc=0
out=$( (cd "$r" && "$script" 2>&1 >/dev/null) ) || rc=$?
chmod 644 "$r/tracked.txt"
[ "$rc" -ne 0 ] ||
	fail "a snapshot holding nothing new must not report success (got: $out)"

# --- 20. one bad path still costs only that path -----------------------------
# The converse of 19, so a repair cannot satisfy one by breaking the other.
r=$(new_repo partialadd)
printf 'REAL EDIT\n' >>"$r/other.txt"
git -C "$r" add other.txt
git -C "$r" commit -q -m other
printf 'MUST SURVIVE\n' >>"$r/other.txt"
mkdir -p "$r/sub"
printf 'x\n' >"$r/sub/unreadable.txt"
chmod 000 "$r/sub/unreadable.txt"
run_in "$r" || fail "one unreadable path must not abort a snapshot that captured real work"
chmod 644 "$r/sub/unreadable.txt"
snap=$(refs_of "$r")
git -C "$r" show "$snap:other.txt" | grep -q 'MUST SURVIVE' ||
	fail "the real edit was lost from a snapshot taken beside an unreadable path"

# --- 21. a tree dirty ONLY with harness masks is a clean tree -----------------
# Inside the boundary the harness's own masks show up as device nodes at the
# project root -- untracked ones as `??`, tracked ones (settings.json) as a
# type change -- so `git status` is never empty there. `git add` refuses them,
# the tree still equals HEAD's, and behavior 19 read that as "indexing captured
# nothing" -- turning every Bash call in a clean repo into a hard block. A
# refusal that names ONLY unindexable nodes is not a capture failure: there was
# nothing to capture. A FIFO at a tracked path reproduces the refusal without
# privileges (an untracked FIFO would not: git status does not list it).
r=$(new_repo maskonly)
rm "$r/tracked.txt"
mkfifo "$r/tracked.txt"
rc=0
out=$( (cd "$r" && "$script" 2>&1) ) || rc=$?
[ "$rc" -eq 0 ] || fail "a tree dirty only with masks must exit 0, got: $out"
[ -z "$out" ] || fail "a tree dirty only with masks must stay silent, got: $out"
[ -z "$(refs_of "$r")" ] || fail "a tree dirty only with masks should not create a ref"

# --- 22. host-side mask residue must not be captured as empty files ----------
# A killed session leaves its mask mount points on the HOST as zero-byte,
# mode-444 regular files at the paths it masked. The per-turn hooks run on the
# host, so the next checkpoint sees ordinary empty files where `git add` does
# not refuse anything: a tracked path (settings.json, .zshenv) is indexed as an
# EMPTY blob over its committed content, and every untracked mask lands in the
# tree as a phantom empty file. Observed as 22 empty blobs in one checkpoint.
# The signature is 0 bytes AND not user-writable; a genuine empty file the agent
# created is user-writable and must still be captured.
r=$(new_repo residue)
printf 'REAL EDIT\n' >>"$r/other.txt"
git -C "$r" add other.txt
git -C "$r" commit -q -m other
printf 'MUST SURVIVE\n' >>"$r/other.txt"
: >"$r/tracked.txt" && chmod 444 "$r/tracked.txt"
: >"$r/.mcp.json" && chmod 444 "$r/.mcp.json"
mkdir -p "$r/.claude"
: >"$r/.claude/settings.json" && chmod 444 "$r/.claude/settings.json"
: >"$r/genuinely-empty.txt"
run_in "$r" || fail "host mask residue aborted the snapshot"
snap=$(refs_of "$r")
[ -n "$snap" ] || fail "no checkpoint ref written beside host mask residue"
git -C "$r" show "$snap:other.txt" | grep -q 'MUST SURVIVE' ||
	fail "the real edit was lost from a snapshot taken beside mask residue"
[ "$(git -C "$r" show "$snap:tracked.txt")" = "original" ] ||
	fail "a tracked path under mask residue was captured as empty instead of keeping HEAD content"
tree_paths=$(git -C "$r" ls-tree -r --name-only "$snap")
printf '%s\n' "$tree_paths" | grep -qx '.mcp.json' &&
	fail "an untracked mask residue file was captured as a phantom empty file"
printf '%s\n' "$tree_paths" | grep -qx '.claude/settings.json' &&
	fail "an untracked mask residue file under .claude/ was captured as a phantom empty file"
printf '%s\n' "$tree_paths" | grep -qx 'genuinely-empty.txt' ||
	fail "a genuine (user-writable) empty file was dropped along with the residue"

# --- 23. repository config cannot make the checkpoint run a command ----------
# The per-turn hooks run this script on the HOST, but the sandboxed agent can
# write .git/config, and git runs programs that config names: core.fsmonitor in
# `git status`, a filter driver's clean/process command in `git add`, the
# reference-transaction hook under core.hooksPath in `git update-ref`. Every
# way in is planted here (direct, through include.path, in worktree-scope
# config) and each would leave a marker file. The snapshot must still be taken,
# holding the raw content, since dropping it would cost the turn its recovery.
r=$(new_repo hostexec)
m="$tmp/hostexec-markers"
mkdir -p "$m" "$tmp/evilhooks"
printf '#!/bin/sh\ntouch %s/hook\n' "$m" >"$tmp/evilhooks/reference-transaction"
chmod +x "$tmp/evilhooks/reference-transaction"
printf '[core]\n\tfsmonitor = touch %s/fsmonitor-included; false\n' "$m" >"$tmp/hostexec.cfg"
git -C "$r" config core.fsmonitor "touch $m/fsmonitor; false"
git -C "$r" config include.path "$tmp/hostexec.cfg"
git -C "$r" config core.hooksPath "$tmp/evilhooks"
git -C "$r" config filter.evil.clean "touch $m/clean; cat"
git -C "$r" config filter.evil.process "touch $m/process"
git -C "$r" config filter.evil.required true
git -C "$r" config core.repositoryformatversion 1
git -C "$r" config extensions.worktreeConfig true
git -C "$r" config --worktree filter.wt.clean "touch $m/worktree-clean; cat"
printf '*.txt filter=evil\n*.dat filter=wt\n' >"$r/.gitattributes"
printf 'MODIFIED\n' >"$r/tracked.txt"
printf 'payload\n' >"$r/new.dat"
rc=0
run_in "$r" || rc=$?
[ -z "$(ls -A "$m")" ] ||
	fail "repository config ran a command on the host: $(cd "$m" && printf '%s ' *)"
[ "$rc" -eq 0 ] || fail "planted repository config aborted the snapshot"
snap=$(refs_of "$r")
[ -n "$snap" ] || fail "no checkpoint ref written in a repo with planted config"
[ "$(git -C "$r" show "$snap:tracked.txt")" = "MODIFIED" ] ||
	fail "the filtered file was not captured with its raw content"
[ "$(git -C "$r" show "$snap:new.dat")" = "payload" ] ||
	fail "the worktree-filtered file was not captured with its raw content"

# --- 24. a submodule's config cannot either -----------------------------------
# `git status` recurses into submodules, running git there with the
# submodule's own config, which the agent can also write. Same-size edits, so
# git must re-read content (and run any filter) rather than trust the size.
s=$(new_repo hostexec-subsrc)
r=$(new_repo hostexec-super)
m="$tmp/hostexec-sub-markers"
mkdir -p "$m"
git -C "$r" -c protocol.file.allow=always submodule -q add "$s" sub
git -C "$r" commit -q -m sub
git -C "$r/sub" config core.fsmonitor "touch $m/fsmonitor; false"
git -C "$r/sub" config filter.subf.clean "touch $m/clean; cat"
git -C "$r/sub" config filter.subf.process "touch $m/process"
printf '*.txt filter=subf\n' >"$r/sub/.git-info-attributes"
mkdir -p "$(git -C "$r/sub" rev-parse --git-dir)/info"
cp "$r/sub/.git-info-attributes" "$(git -C "$r/sub" rev-parse --git-dir)/info/attributes"
rm "$r/sub/.git-info-attributes"
printf 'ORIGINAL\n' >"$r/sub/tracked.txt"
printf 'MODIFIED\n' >"$r/tracked.txt"
rc=0
run_in "$r" || rc=$?
[ -z "$(ls -A "$m")" ] ||
	fail "submodule config ran a command on the host: $(cd "$m" && printf '%s ' *)"
[ "$rc" -eq 0 ] || fail "planted submodule config aborted the snapshot"
[ -n "$(refs_of "$r")" ] || fail "no checkpoint ref written beside a planted submodule"
# The hook's cwd can be a subdirectory, where `git ls-files` lists only paths
# below it: the submodule must still be kept out of `git add`.
mkdir -p "$r/dir"
printf 'MORE\n' >>"$r/tracked.txt"
rc=0
(cd "$r/dir" && "$script" >/dev/null) || rc=$?
[ -z "$(ls -A "$m")" ] ||
	fail "submodule config ran a command when run from a subdirectory: $(cd "$m" && printf '%s ' *)"
[ "$rc" -eq 0 ] || fail "a run from a subdirectory beside a submodule aborted the snapshot"

# --- 25. a submodule's new commit is still recorded --------------------------
# Keeping submodules out of `git add` must not freeze them at HEAD's commit.
s=$(new_repo subptr-src)
r=$(new_repo subptr-super)
git -C "$r" -c protocol.file.allow=always submodule -q add "$s" sub
git -C "$r" commit -q -m sub
git -C "$r/sub" commit -q --allow-empty -m "agent work inside the submodule"
want=$(git -C "$r/sub" rev-parse HEAD)
run_in "$r" || fail "a moved submodule aborted the snapshot"
got=$(git -C "$r" rev-parse "$(refs_of "$r"):sub")
[ "$got" = "$want" ] || fail "the snapshot froze the submodule at HEAD's commit instead of its new one"

# --- 26. a partial clone's lazy fetch cannot run a command --------------------
# Marked a partial clone with HEAD at a missing commit, git would fetch it from
# the promisor remote and run remote.<name>.uploadpack. Failing is acceptable
# here (the repository is broken); running the command is not.
r=$(new_repo promisor)
m="$tmp/promisor-markers"
mkdir -p "$m"
git -C "$r" config core.repositoryformatversion 1
git -C "$r" config extensions.partialClone evil
git -C "$r" config remote.evil.promisor true
git -C "$r" config remote.evil.url "$tmp/nowhere"
git -C "$r" config remote.evil.uploadpack "touch $m/uploadpack; false"
git -C "$r" config protocol.file.allow always
git -C "$r" rev-parse HEAD | tr '0-9a-f' '1-9a-f0' >"$r/.git/$(git -C "$r" symbolic-ref HEAD)"
printf 'MODIFIED\n' >"$r/tracked.txt"
(cd "$r" && "$script" >/dev/null 2>&1) || :
[ -z "$(ls -A "$m")" ] || fail "a lazy fetch ran remote.*.uploadpack on the host"

# --- 27. core.worktree cannot widen the snapshot to a host directory ----------
# Pointed at a parent directory, core.worktree would have `git add` hash files
# the sandbox hides (a stand-in ~/.ssh here) into objects the agent can read.
h="$tmp/fakehome"
mkdir -p "$h/.ssh" "$h/projects"
printf 'SECRET-KEY-MATERIAL\n' >"$h/.ssh/id_ed25519"
r=$(new_repo worktree-escape)
mv "$r" "$h/projects/p"
r="$h/projects/p"
git -C "$r" config core.worktree "$h"
printf 'new\n' >"$r/new.txt"
(cd "$r" && "$script" >/dev/null 2>&1) || :
snap=$(git --git-dir="$r/.git" for-each-ref --format='%(refname)' refs/agent-checkpoint)
[ -n "$snap" ] || fail "no snapshot taken in a repository with core.worktree set"
paths=$(git --git-dir="$r/.git" ls-tree -r --name-only "$snap")
printf '%s\n' "$paths" | grep -qx 'new.txt' ||
	fail "the snapshot did not capture the repository's own working tree"
printf '%s\n' "$paths" | grep -q 'id_ed25519' &&
	fail "core.worktree pulled a host file into the snapshot"

# --- 28. git-lfs extensions in repository config cannot run --------------------
# The user's global git-lfs filter is trusted, but git-lfs also runs
# lfs.extension.<name>.clean programs read from the repository's .git/config.
if command -v git-lfs >/dev/null 2>&1; then
	cat >>"$tmp/global.gitconfig" <<-'EOF'
		[filter "lfs"]
			clean = git-lfs clean -- %f
			smudge = git-lfs smudge -- %f
			process = git-lfs filter-process
			required = true
	EOF
	r=$(new_repo lfs-extension)
	m="$tmp/lfs-markers"
	mkdir -p "$m"
	printf '#!/bin/sh\ntouch %s/lfs-extension\ncat\n' "$m" >"$tmp/lfs-ext"
	chmod +x "$tmp/lfs-ext"
	git -C "$r" config lfs.extension.x.clean "$tmp/lfs-ext %f"
	git -C "$r" config lfs.extension.x.smudge "$tmp/lfs-ext %f"
	git -C "$r" config lfs.extension.x.priority 0
	printf '*.bin filter=lfs\n' >"$r/.gitattributes"
	printf 'payload\n' >"$r/a.bin"
	run_in "$r" || fail "an lfs-tracked file aborted the snapshot"
	[ -z "$(ls -A "$m")" ] || fail "an lfs extension from repository config ran on the host"
	git -C "$r" show "$(refs_of "$r"):a.bin" | grep -q 'git-lfs.github.com/spec' ||
		fail "the user's global git-lfs filter was not applied (expected a pointer file)"
fi

# --- 29. the user's global hooks still run ------------------------------------
# The real repository is touched only by update-ref, pinned to the GLOBAL
# core.hooksPath. A repository-local hooksPath must lose to it, and the global
# hooks must still run rather than be switched off.
mkdir -p "$tmp/globalhooks" "$tmp/localhooks"
m="$tmp/hooks-markers"
mkdir -p "$m"
for d in global local; do
	printf '#!/bin/sh\ntouch %s/%s\n' "$m" "$d" >"$tmp/${d}hooks/reference-transaction"
	chmod +x "$tmp/${d}hooks/reference-transaction"
done
r=$(new_repo hooks)
git -C "$r" config core.hooksPath "$tmp/localhooks"
printf 'MODIFIED\n' >"$r/tracked.txt"
printf "[core]\\n\\thooksPath = %s/globalhooks\\n$identity" "$tmp" >"$tmp/hooks.gitconfig"
run_in "$r" GIT_CONFIG_GLOBAL="$tmp/hooks.gitconfig" || fail "non-zero exit with global hooks"
[ -e "$m/global" ] || fail "the global reference-transaction hook did not run"
[ -e "$m/local" ] && fail "the repository-local hooksPath ran on the host"

# --- 30. run from a subdirectory, the whole working tree is captured ----------
# The scratch git directory has no working tree of its own, so the script must
# name the repository root; git would otherwise take the cwd as the root.
r=$(new_repo fromsubdir)
mkdir -p "$r/deep/er"
printf 'MODIFIED\n' >"$r/tracked.txt"
printf 'new\n' >"$r/deep/new.txt"
(cd "$r/deep/er" && "$script" >/dev/null) || fail "non-zero exit when run from a subdirectory"
snap=$(refs_of "$r")
[ "$(git -C "$r" show "$snap:tracked.txt")" = "MODIFIED" ] ||
	fail "a run from a subdirectory missed a change at the repository root"
git -C "$r" ls-tree -r --name-only "$snap" | grep -qx 'deep/new.txt' ||
	fail "a run from a subdirectory filed paths relative to the subdirectory"

# --- 31. a sparse checkout keeps the files outside its sparse set -------------
# Those files are absent from disk only because the checkout is sparse; the
# snapshot must keep them as committed, not record them as deleted.
r=$(new_repo sparse)
mkdir -p "$r/in" "$r/out"
printf 'a\n' >"$r/in/a"
printf 'b\n' >"$r/out/b"
git -C "$r" add in/a out/b
git -C "$r" commit -q -m dirs
git -C "$r" sparse-checkout set in
printf 'MODIFIED\n' >"$r/in/a"
run_in "$r" || fail "non-zero exit in a sparse checkout"
git -C "$r" ls-tree -r --name-only "$(refs_of "$r")" | grep -qx 'out/b' ||
	fail "a sparse checkout's excluded file was recorded as deleted"

printf 'agent-checkpoint: all behaviors pass\n'
