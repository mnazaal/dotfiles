#!/usr/bin/env bash
# Each drift check must fail on a fixture drifted in exactly the way it guards,
# and pass on an undrifted copy. The machinery case once passed while drifted:
# the check grepped the whole profile instead of RO_LAST.
set -euo pipefail

repo=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

failed=0
fail() { # report and keep going, so one run lists every check that missed
	printf 'drift-checks: FAIL %s\n' "$1" >&2
	failed=1
}

fixture() { # name -> fresh copy of the files the drift checks read
	local dir="$tmp/$1" path
	mkdir -p "$dir"
	for path in Makefile .agents/render-agent-roles.py .agents/roles .agents/guardrails/sensitive-paths.json \
		.claude/settings.json .config/sandbox tests/check-machinery-ro-sync.py; do
		mkdir -p "$dir/$(dirname "$path")"
		cp -R "$repo/$path" "$dir/$path"
	done
	printf '%s\n' "$dir"
}

passes() { # label command...
	local label=$1
	shift
	"$@" >"$tmp/out" 2>&1 || {
		cat "$tmp/out" >&2
		fail "$label: failed on an undrifted fixture"
	}
	return 0
}

catches() { # label needle command... -> must fail and name the drift
	local label=$1 needle=$2
	shift 2
	if "$@" >"$tmp/out" 2>&1; then
		fail "$label: passed although drifted"
	elif ! grep -qF -- "$needle" "$tmp/out"; then
		cat "$tmp/out" >&2
		fail "$label: failed without naming $needle"
	fi
}

# --- machinery pins: only RO_LAST counts -----------------------------------
# shellcheck disable=SC2016 # the profile's own spelling, expanded only when sourced
pin='"$H/dotfiles/.config/systemd"'
# shellcheck disable=SC2088 # policy spelling the check prints, not for expansion
want='~/dotfiles/.config/systemd'
unpin() { # dir -> the pin is gone from RO_LAST
	grep -vxF "	$pin" "$1/.config/sandbox/machinery-ro.profile" >"$tmp/profile"
	cp "$tmp/profile" "$1/.config/sandbox/machinery-ro.profile"
}

dir=$(fixture ro-clean)
passes 'machinery-ro clean' make -s -C "$dir" check-machinery-ro-sync

dir=$(fixture ro-rw)
unpin "$dir"
printf 'RW+=(%s)\n' "$pin" >>"$dir/.config/sandbox/machinery-ro.profile"
catches 'machinery-ro pin moved to RW' "$want" \
	make -s -C "$dir" check-machinery-ro-sync

dir=$(fixture ro-comment)
unpin "$dir"
sed -i "s|^	\"\$H/dotfiles/.local/cron\"\$|& # was $pin|" "$dir/.config/sandbox/machinery-ro.profile"
grep -qF "# was $pin" "$dir/.config/sandbox/machinery-ro.profile" || fail 'ro-comment fixture not built'
catches 'machinery-ro pin left only in a comment' "$want" \
	make -s -C "$dir" check-machinery-ro-sync

dir=$(fixture ro-no-policy)
python3 -c 'import json, sys
p = json.load(open(sys.argv[1]))
p["machinery"] = [m for m in p["machinery"] if not m.startswith("~/dotfiles/")]
json.dump(p, open(sys.argv[1], "w"))' "$dir/.agents/guardrails/sensitive-paths.json"
catches 'machinery-ro policy lists no ~/dotfiles paths' 'lists no ~/dotfiles machinery paths' \
	make -s -C "$dir" check-machinery-ro-sync

# --- agent roles: one source file per role, rendered per harness ------------
dir=$(fixture roles)
python3 "$dir/.agents/render-agent-roles.py"
grep -q '^tools: Read, Bash, Skill$' "$dir/.claude/agents/code-reviewer.md" || fail 'roles: claude keys not rendered'
grep -q '^tools: read, bash$' "$dir/.config/pi/agent/agents/code-reviewer.md" || fail 'roles: pi keys not rendered'
! grep -q '^pi\.\|^claude\.' "$dir"/.claude/agents/*.md "$dir"/.config/pi/agent/agents/*.md || fail 'roles: a prefixed key leaked'
[ ! -e "$dir/.config/pi/agent/agents/build.md" ] || fail 'roles: rendered pi for a role with no pi keys'

[ "$failed" -eq 0 ] || exit 1
printf 'drift-checks: ok\n'
