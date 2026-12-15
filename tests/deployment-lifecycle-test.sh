#!/usr/bin/env bash
set -euo pipefail

repo=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
# chmod first: a home that was linked and not cleaned holds a read-only directory.
trap 'chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT

# Copy the checkout the way `cp -a` would, minus device/socket/fifo nodes.
# Run from inside a sandboxed agent session, the repo contains ~18 paths that the
# sandbox has masked with a bind mount of /dev/null -- .gitconfig, .zshrc, .env,
# .claude/commands and friends. They are character devices, `cp -a` tries to
# mknod them, and every one fails with EPERM, so the whole suite died here with
# `Error 1`. Those paths do not exist on the host at all, so skipping them
# reproduces the host tree rather than losing anything. rsync preserves the
# internal symlinks (.config/pi/agent/AGENTS.md) that the assertions below depend on.
copy_repo() { rsync -a --no-devices --no-specials "$1/" "$2"; }

# On the cluster WRKDIR is set, and link would also build the moat fake home
# there; tests/moat-home-test.sh covers that step.
unset WRKDIR
home="$tmp/home"
outside="$tmp/unrelated-target"
mkdir -p "$home" "$outside" "$tmp/bin"
ln -s "$outside" "$home/unrelated"

# crontab is per-user, not per-HOME: link and clean must leave it alone when
# HOME is a fixture. Any call at all is the failure.
cat >"$tmp/bin/crontab" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >>"$CRONTAB_CALLS"
exit 1
SH
chmod +x "$tmp/bin/crontab"
export PATH="$tmp/bin:$PATH" CRONTAB_CALLS="$tmp/crontab-calls"

# A home linked before the change holds ~/.claude/skills pointing into the
# checkout; link must replace it.
mkdir -p "$home/.claude"
ln -s ../dotfiles/.claude/skills "$home/.claude/skills"
# ...and pi's settings as a stow link, which link must turn into a real file.
mkdir -p "$home/.config/pi/agent"
ln -s ../../../dotfiles/.config/pi/agent/settings.json "$home/.config/pi/agent/settings.json"

make --no-print-directory -C "$repo" link HOME="$home" >/dev/null

pi_settings="$home/.config/pi/agent/settings.json"
[ -f "$pi_settings" ] && [ ! -L "$pi_settings" ] && [ -w "$pi_settings" ] || {
	printf 'make link did not replace the pi settings link with a writable file\n' >&2
	exit 1
}
python3 - "$pi_settings" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
d["deviceId"], d["theme"], d["stale"] = "kept", "changed", 1
json.dump(d, open(sys.argv[1], "w"))
PY
make --no-print-directory -C "$repo" link HOME="$home" >/dev/null
python3 - "$repo/.config/pi/agent/settings.json" "$pi_settings" <<'PY' || exit 1
import json, sys
tracked, deployed = (json.load(open(p)) for p in sys.argv[1:])
want = {**tracked, "deviceId": "kept"}
if deployed != want:
    sys.exit(f"pi settings after relink: want tracked keys plus deviceId, got {deployed}")
PY

# Claude Code writes into ~/.claude/skills (it installs and trashes skills of
# its own there), so that path must reach the deployed tree, never the checkout.
[ "$(readlink "$home/.claude/skills")" = "../.agents/skills" ] || {
	printf 'make link did not point ~/.claude/skills at ~/.agents/skills\n' >&2
	exit 1
}
[ -e "$home/.claude/skills/dev-git/SKILL.md" ] || {
	printf 'the ~/.claude/skills link does not resolve to the deployed skills\n' >&2
	exit 1
}

# agy hardcodes ~/.gemini: it must be a link to the XDG state home, whose
# config/ reaches the stowed hooks, and its settings a real file agy can write.
[ "$(readlink "$home/.gemini")" = ".local/state/gemini" ] || {
	printf 'make link did not point ~/.gemini at ~/.local/state/gemini\n' >&2
	exit 1
}
[ -f "$home/.gemini/config/hooks.json" ] || {
	printf 'the .gemini/config link does not reach the stowed .config/antigravity\n' >&2
	exit 1
}
agy_settings="$home/.local/state/gemini/antigravity-cli/settings.json"
[ -f "$agy_settings" ] && [ ! -L "$agy_settings" ] && [ -w "$agy_settings" ] || {
	printf 'make link did not deploy agy settings as a writable file\n' >&2
	exit 1
}

for path in \
	".zshenv" \
	".claude/hooks/guardrails.ts" \
	".config/antigravity/hooks.json" \
	".agents/guardrails/core.ts"; do
	[ -L "$home/$path" ] || {
		printf 'make link did not create expected link: %s\n' "$path" >&2
		exit 1
	}
done

# Claude Code must be unable to save into the deployed settings, and the copy
# must be the tracked content.
deployed="$home/.config/claude-settings/settings.json"
[ "$(readlink "$home/.claude/settings.json")" = "$deployed" ] || {
	printf 'make link did not point Claude settings at the deployed copy\n' >&2
	exit 1
}
cmp -s "$repo/.claude/settings.json" "$deployed" || {
	printf 'make link deployed different Claude settings\n' >&2
	exit 1
}
[ "$(stat -c '%a' "$deployed" "${deployed%/*}" | tr '\n' ' ')" = '444 555 ' ] || {
	printf 'make link left the Claude settings copy writable\n' >&2
	exit 1
}
make --no-print-directory -C "$repo" link HOME="$home" >/dev/null || {
	printf 'make link could not redeploy over its own read-only copy\n' >&2
	exit 1
}

clean_output=$(make --no-print-directory -C "$repo" clean HOME="$home")
[ -z "$clean_output" ] || {
	printf 'make clean printed normal cleanup output:\n%s\n' "$clean_output" >&2
	exit 1
}

for path in \
	".zshenv" \
	".claude/hooks/guardrails.ts" \
	".agents/guardrails/core.ts"; do
	[ ! -L "$home/$path" ] || {
		printf 'make clean left repository link behind: %s\n' "$path" >&2
		exit 1
	}
done

[ ! -e "$home/.claude/settings.json" ] && [ ! -e "$home/.config/claude-settings" ] || {
	printf 'make clean left the Claude settings copy behind\n' >&2
	exit 1
}

[ ! -L "$home/.claude/skills" ] || {
	printf 'make clean left the ~/.claude/skills link behind\n' >&2
	exit 1
}

[ ! -L "$home/.gemini" ] && [ ! -L "$home/.local/state/gemini/config" ] || {
	printf 'make clean left an agy link behind\n' >&2
	exit 1
}

[ -L "$home/unrelated" ] || {
	printf 'make clean removed an unrelated symlink\n' >&2
	exit 1
}

# --no-folding deploys real directories, so unstowing alone leaves them behind;
# an emptied skill directory reads as a skill with no SKILL.md to anything
# enumerating that tree.
[ ! -d "$home/.agents/skills/dev-git" ] || {
	printf 'make clean left an emptied deployed directory behind\n' >&2
	exit 1
}

# A REAL directory sitting where a link would go is the user's, not ours. stow
# folds its contents in rather than replacing it, and clean must leave both the
# directory and any file the user put there alone -- the rmdir pass only removes
# what it emptied. This was asserted by a test that left with the codex harness,
# though the behavior it covers is stow's and stayed behind.
occupied_home="$tmp/occupied-home"
mkdir -p "$occupied_home/.agents/skills"
printf 'mine\n' >"$occupied_home/.agents/skills/USER-NOTES.md"
make --no-print-directory -C "$repo" link HOME="$occupied_home" >/dev/null
[ -f "$occupied_home/.agents/skills/USER-NOTES.md" ] || {
	printf 'make link destroyed a real file occupying a deployed directory\n' >&2
	exit 1
}
[ -L "$occupied_home/.agents/skills/dev-git" ] || [ -d "$occupied_home/.agents/skills/dev-git" ] || {
	printf 'make link did not deploy into a directory that already existed\n' >&2
	exit 1
}
make --no-print-directory -C "$repo" clean HOME="$occupied_home" >/dev/null
[ -f "$occupied_home/.agents/skills/USER-NOTES.md" ] || {
	printf 'make clean removed a real file it did not deploy\n' >&2
	exit 1
}
[ -d "$occupied_home/.agents/skills" ] || {
	printf 'make clean removed a directory that was not empty\n' >&2
	exit 1
}

# Renaming repository content strands the links deployed under the old name:
# stow no longer knows about them, so only the DEEP sweep can see them.
renamed_home="$tmp/renamed-home"
renamed_repo="$tmp/renamed-repo"
mkdir -p "$renamed_home"
copy_repo "$repo" "$renamed_repo"

make --no-print-directory -C "$renamed_repo" link HOME="$renamed_home" >/dev/null
mv "$renamed_repo/.agents/skills/dev-scout" "$renamed_repo/.agents/skills/dev-scout-renamed"

make --no-print-directory -C "$renamed_repo" clean HOME="$renamed_home" >/dev/null
[ -L "$renamed_home/.agents/skills/dev-scout/SKILL.md" ] || {
	printf 'expected the stale link to survive plain clean (test premise is wrong)\n' >&2
	exit 1
}

make --no-print-directory -C "$renamed_repo" clean DEEP=1 HOME="$renamed_home" >/dev/null
[ ! -L "$renamed_home/.agents/skills/dev-scout/SKILL.md" ] || {
	printf 'make clean DEEP=1 left a stale link behind\n' >&2
	exit 1
}

# The checkout commonly lives beneath $HOME.  Cleanup must not mistake its
# internal links for deployed links merely because they point back into it.
nested_home="$tmp/nested-home"
source="$nested_home/dotfiles"
mkdir -p "$nested_home"
copy_repo "$repo" "$source"

make --no-print-directory -C "$source" link HOME="$nested_home" >/dev/null
make --no-print-directory -C "$source" clean HOME="$nested_home" >/dev/null

[ -L "$source/.config/pi/agent/AGENTS.md" ] || {
	printf 'make clean removed an internal source symlink\n' >&2
	exit 1
}

[ ! -e "$CRONTAB_CALLS" ] || {
	printf 'link or clean on a fixture HOME called crontab:\n' >&2
	cat "$CRONTAB_CALLS" >&2
	exit 1
}
