#!/usr/bin/env bash
# The moat fake home: `make link` on the cluster (WRKDIR set) mirrors the real
# home's stow links into it, writes the cluster settings copies, and links the
# site's shared skills. Inside the container the fake home sits at the home
# path and the dotfiles at HOME/dotfiles, so every mirrored link must resolve,
# read against HOME, to the same dotfiles file the real link reaches.
set -euo pipefail

repo=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT
fail() {
	printf 'moat-home: %s\n' "$*" >&2
	exit 1
}

home="$tmp/home"
wrk="$tmp/wrk"
fake="$wrk/moat-home"
site="$tmp/site"
mkdir -p "$home" "$wrk"
rsync -a --no-devices --no-specials "$repo/" "$home/dotfiles/"
dotfiles="$home/dotfiles"

mkdir -p "$site/triton-sbatch-drafting-skill" "$site/dev-hpc" "$site/notaskill"
printf -- '---\nname: triton-sbatch-drafting-skill\n---\n' >"$site/triton-sbatch-drafting-skill/SKILL.md"
printf -- '---\nname: dev-hpc\n---\n' >"$site/dev-hpc/SKILL.md"
printf 'rules\n' >"$site/triton-rules.md"
printf 'x\n' >"$dotfiles/.config/moat/extra.txt"
# A real file where a link would go is the user's: kept, with a warning.
mkdir -p "$fake/.agents"
chmod 755 "$fake"
printf 'mine\n' >"$fake/.agents/AGENTS.md"
# A server with no shell-command secret, kept beside asta-mcp, which reads its
# key with `!pass show` and is left out.
python3 - "$dotfiles/.config/pi/agent/mcp.json" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
assert any(str(v).startswith("!") for s in c["mcpServers"].values() for v in s.get("headers", {}).values()), \
    "fixture: no server reads its key from a shell command"
c["mcpServers"]["plain"] = {"url": "https://example.invalid/mcp"}
json.dump(c, open(sys.argv[1], "w"))
PY
# An earlier deploy mirrored mcp.json as a link; it becomes the cluster copy.
mkdir -p "$fake/.config/pi/agent"
ln -s ../../../dotfiles/.config/pi/agent/mcp.json "$fake/.config/pi/agent/mcp.json"

# Without WRKDIR, link builds no fake home.
env -u WRKDIR make --no-print-directory -C "$dotfiles" link HOME="$home" >/dev/null
[ ! -e "$fake/.claude" ] || fail "link without WRKDIR built a fake home"

# A stand-in gomi on PATH; it must never run during link.
fakebin="$tmp/fakebin"
mkdir -p "$fakebin"
printf '#!/bin/sh\necho ran >>"%s"\n' "$tmp/gomi.log" >"$fakebin/gomi"
chmod +x "$fakebin/gomi"

out=$(PATH="$fakebin:$PATH" make --no-print-directory -C "$dotfiles" link HOME="$home" WRKDIR="$wrk" MOAT_SITE_SKILLS="$site" 2>&1)
case "$out" in *"$fake/.agents/AGENTS.md exists and is not a link"*) ;; *) fail "no warning for the real file in the fake home" ;; esac
[ "$(cat "$fake/.agents/AGENTS.md")" = mine ] || fail "overwrote a real file in the fake home"

[ "$(stat -c %a "$fake")" = 700 ] || fail "fake home is not mode 700"

# Every stow link in the real home has a twin with the same text, which the
# container resolves to the same file.
python3 - "$dotfiles" "$home" "$fake" <<'PY' || fail "mirrored links do not match"
import os, sys
dotfiles, home, fake = sys.argv[1:]
checked = 0
for rel in (".agents/guardrails/core.ts", ".claude/hooks/guardrails.ts", ".local/scripts/agent-checkpoint",
            ".config/pi/agent/extensions/guardrails.ts", ".agents/skills/dev-hpc/SKILL.md", ".claude/skills"):
    real, twin = os.path.join(home, rel), os.path.join(fake, rel)
    assert os.path.islink(real), f"fixture: {real} is not a link"
    assert os.path.islink(twin), f"missing twin {twin}"
    assert os.readlink(twin) == os.readlink(real), f"{rel}: {os.readlink(twin)} != {os.readlink(real)}"
    seen = os.path.realpath(os.path.join(home, os.path.dirname(rel), os.readlink(twin)))
    assert seen == os.path.realpath(real), f"{rel} resolves to {seen} in the container"
    checked += 1
print(checked, "links checked")
PY

python3 - "$dotfiles" "$fake" <<'PY' || fail "claude settings copy is wrong"
import json, os, stat, sys
dotfiles, fake = sys.argv[1:]
path = os.path.join(fake, ".claude/settings.json")
assert not os.path.islink(path)
assert stat.S_IMODE(os.stat(path).st_mode) == 0o444, oct(os.stat(path).st_mode)
got = json.load(open(path)); want = json.load(open(os.path.join(dotfiles, ".claude/settings.json")))
assert got["sandbox"] == {"enabled": False}, got["sandbox"]
# bypassPermissions would auto-approve the guardrails' "ask".
assert got["permissions"]["defaultMode"] == "acceptEdits", got["permissions"]["defaultMode"]
assert "Bash" in got["permissions"]["allow"]
assert got["permissions"]["deny"] == want["permissions"]["deny"], "deny rules changed"
assert got["hooks"] == want["hooks"], "hooks changed"
for k in ("sandbox", "permissions", "skipDangerousModePermissionPrompt"):
    got.pop(k, None); want.pop(k, None)
assert got == want, "other keys changed"
PY

python3 - "$dotfiles" "$fake" <<'PY' || fail "pi settings copy is wrong"
import json, os, sys
dotfiles, fake = sys.argv[1:]
path = os.path.join(fake, ".config/pi/agent/settings.json")
assert not os.path.islink(path) and os.access(path, os.W_OK)
got = json.load(open(path)); want = json.load(open(os.path.join(dotfiles, ".config/pi/agent/settings.json")))
assert "shellPath" not in got, "shellPath would run every command under bwrap"
want.pop("shellPath")
assert got == want
PY

python3 - "$dotfiles" "$fake" <<'PY' || fail "pi MCP copy is wrong"
import json, os, sys
dotfiles, fake = sys.argv[1:]
path = os.path.join(fake, ".config/pi/agent/mcp.json")
assert not os.path.islink(path), "still the mirrored link"
got = json.load(open(path))["mcpServers"]
want = json.load(open(os.path.join(dotfiles, ".config/pi/agent/mcp.json")))["mcpServers"]
assert "asta-mcp" not in got, "kept a server whose key comes from pass"
assert got["plain"] == want["plain"], "dropped a server with no shell secret"
assert set(got) == set(want) - {"asta-mcp"}, sorted(got)
PY

[ "$(readlink "$fake/.agents/skills/triton-sbatch-drafting-skill")" = "$site/triton-sbatch-drafting-skill" ] ||
	fail "site skill not linked"
[ ! -e "$fake/.agents/skills/notaskill" ] || fail "linked a directory without SKILL.md"
[ ! -L "$fake/.agents/skills/dev-hpc" ] || fail "a site skill replaced ours"
[ "$(readlink "$fake/.claude/rules/triton-rules.md")" = "$site/triton-rules.md" ] || fail "site rules not linked"

[ -d "$fake/dotfiles" ] && [ ! -L "$fake/dotfiles" ] || fail "no mount point for the dotfiles bind"

# gomi is copied in, not linked (the real home is not mounted in moat), and
# never run: emptying the agents' trash from the host would follow any link an
# agent planted in it.
[ -f "$fake/.local/bin/gomi" ] && [ ! -L "$fake/.local/bin/gomi" ] || fail "gomi not copied into the fake home"
cmp -s "$fakebin/gomi" "$fake/.local/bin/gomi" || fail "fake home's gomi differs from the host's"
[ "$(stat -c %a "$fake/.local/bin/gomi")" = 755 ] || fail "fake home's gomi is not 755"
[ ! -e "$tmp/gomi.log" ] || fail "link ran gomi"
# The rm=gomi alias reaches Claude Code in moat through the fake home's
# .zshrc, once however often link runs. The real home's ~/.zshrc is not
# touched: on the host agents get no alias.
line=$(sed -n "s/^ZSHRC_TRASH_LINE = '\(.*\)'$/\1/p" "$dotfiles/.agents/deploy-moat-home.py")
[ -n "$line" ] || fail "fixture: no ZSHRC_TRASH_LINE in deploy-moat-home.py"
[ ! -e "$home/.zshrc" ] || fail "link wrote the real home's ~/.zshrc"
# The agents may leave the fake .zshrc's last line without a newline; ours
# must not be glued onto it.
printf 'export SEEDED=1' >"$fake/.zshrc"
for _ in 1 2; do
	PATH="$fakebin:$PATH" make --no-print-directory -C "$dotfiles" link HOME="$home" WRKDIR="$wrk" MOAT_SITE_SKILLS="$site" >/dev/null 2>&1
done
[ "$(grep -cxF "$line" "$fake/.zshrc")" = 1 ] || fail "fake .zshrc does not carry the rm-trash line exactly once"
grep -qxF 'export SEEDED=1' "$fake/.zshrc" || fail "fake .zshrc: the line before ours was changed"
# rm-trash.zsh aliases rm for the user, and for an agent only in the container,
# in zsh and in bash. .bashrc sources it for Claude's bash snapshot.
# Input from /dev/null: bash -c reads ~/.bashrc when its input is a socket.
alias_in() { # SHELL FILE ENV... -> the alias, or nothing
	local sh=$1 file=$2
	shift 2
	env -i HOME="$home" PATH="$fakebin:/usr/bin:/bin" "$@" "$sh" -c "source $file; alias rm" </dev/null 2>/dev/null || true
}
rmt="$home/.config/zsh/rm-trash.zsh"
for sh in zsh bash; do
	case "$(alias_in "$sh" "$rmt")" in *gomi*) ;; *) fail "$sh: no alias for the user" ;; esac
	case "$(alias_in "$sh" "$rmt" AGENT_BRANCH_PREFIX=claude)" in *gomi*) fail "$sh: alias for an agent on the host" ;; esac
	case "$(alias_in "$sh" "$rmt" AGENT_BRANCH_PREFIX=claude APPTAINER_CONTAINER=/x)" in *gomi*) ;; *) fail "$sh: no alias for an agent in the container" ;; esac
done
case "$(alias_in bash "$home/.bashrc" AGENT_BRANCH_PREFIX=claude APPTAINER_CONTAINER=/x)" in *gomi*) ;; *) fail "bash: ~/.bashrc does not alias rm in the container" ;; esac
# pi puts shellCommandPrefix on its own line before every command.
prefix=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["shellCommandPrefix"])' "$dotfiles/.config/pi/agent/settings.json")
pi_alias() { # ENV... -> the alias a pi command sees, or nothing
	env -i HOME="$home" PATH="$fakebin:/usr/bin:/bin" "$@" bash -c "$prefix"$'\n''alias rm' </dev/null 2>/dev/null || true
}
case "$(pi_alias APPTAINER_CONTAINER=/x)" in *gomi*) ;; *) fail "pi: no alias in the container" ;; esac
case "$(pi_alias)" in *gomi*) fail "pi: alias on the host" ;; esac
# A non-UTF-8 byte in the fake .zshrc must not stop link.
printf 'x\377\n' >"$fake/.zshrc"
PATH="$fakebin:$PATH" make --no-print-directory -C "$dotfiles" link HOME="$home" WRKDIR="$wrk" MOAT_SITE_SKILLS="$site" >/dev/null 2>&1 ||
	fail "link failed on a non-UTF-8 fake .zshrc"
grep -qxF "$line" "$fake/.zshrc" || fail "fake .zshrc lost the rm-trash line after a non-UTF-8 byte"
# Nor may a fake .zshrc the agents made unreadable; the site skills still link.
chmod 000 "$fake/.zshrc"
out=$(PATH="$fakebin:$PATH" make --no-print-directory -C "$dotfiles" link HOME="$home" WRKDIR="$wrk" MOAT_SITE_SKILLS="$site" 2>&1) ||
	fail "link failed on an unreadable fake .zshrc: $out"
case "$out" in *"rm-trash setup skipped"*) ;; *) fail "no warning for an unreadable fake .zshrc" ;; esac
chmod 600 "$fake/.zshrc"
# Without gomi on PATH there is nothing to copy, and link says rm deletes for real.
out=$(PATH=/usr/bin:/bin make --no-print-directory -C "$dotfiles" moat-home HOME="$home" WRKDIR="$wrk" MOAT_SITE_SKILLS="$site" 2>&1)
case "$out" in *"gomi is not on PATH"*) ;; *) fail "no warning when gomi is missing" ;; esac

# Copying a site skill into the dotfiles replaces the site link, and nothing is
# written into the site's directory through it.
[ -L "$fake/.agents/skills/triton-sbatch-drafting-skill" ] || fail "fixture: site skill not linked"
mkdir -p "$dotfiles/.agents/skills/triton-sbatch-drafting-skill"
cp "$site/triton-sbatch-drafting-skill/SKILL.md" "$dotfiles/.agents/skills/triton-sbatch-drafting-skill/"
printf 'extra\n' >"$dotfiles/.agents/skills/triton-sbatch-drafting-skill/extra.md"
make --no-print-directory -C "$dotfiles" link HOME="$home" WRKDIR="$wrk" MOAT_SITE_SKILLS="$site" >/dev/null 2>&1
[ ! -e "$site/triton-sbatch-drafting-skill/extra.md" ] || fail "wrote into the site skill through its link"
[ -L "$fake/.agents/skills/triton-sbatch-drafting-skill/extra.md" ] || fail "our copy of the skill was not mirrored"

# Deleting that copy again removes its twins, directory and all, and the
# site's skill takes the name back.
rm -r "$dotfiles/.agents/skills/triton-sbatch-drafting-skill"
make --no-print-directory -C "$dotfiles" moat-home HOME="$home" WRKDIR="$wrk" MOAT_SITE_SKILLS="$site" >/dev/null 2>&1
[ "$(readlink "$fake/.agents/skills/triton-sbatch-drafting-skill")" = "$site/triton-sbatch-drafting-skill" ] ||
	fail "a directory deleted from the repository left its twins behind"

# A file removed from the repository loses its twin on the next run.
[ -L "$fake/.config/moat/extra.txt" ] || fail "fixture: extra.txt was not mirrored"
rm "$dotfiles/.config/moat/extra.txt"
make --no-print-directory -C "$dotfiles" moat-home HOME="$home" WRKDIR="$wrk" MOAT_SITE_SKILLS="$site" >/dev/null 2>&1
[ ! -L "$fake/.config/moat/extra.txt" ] || fail "stale link kept after its file left the repository"

# Redeploying over the read-only settings copy works, and changes no link.
out=$(make --no-print-directory -C "$dotfiles" moat-home HOME="$home" WRKDIR="$wrk" MOAT_SITE_SKILLS="$site" 2>/dev/null)
case "$out" in *"(0 links updated)"*) ;; *) fail "second run changed links: $out" ;; esac

# moat mounts HOME/dotfiles; a checkout anywhere else would give dangling links.
if python3 "$dotfiles/.agents/deploy-moat-home.py" "$dotfiles" "$tmp" "$fake" 2>/dev/null; then
	fail "accepted dotfiles outside HOME/dotfiles"
fi

# The fake home path is written twice; they must agree.
grep -q '^        home: \$WRKDIR/moat-home/$' "$repo/.config/moat/moat-config.yaml" ||
	fail "moat-config.yaml home is not \$WRKDIR/moat-home/"
grep -q '^MOAT_HOME = $(if $(WRKDIR),$(WRKDIR)/moat-home)$' "$repo/Makefile" ||
	fail "Makefile MOAT_HOME is not \$(WRKDIR)/moat-home"

echo "moat-home: ok"
