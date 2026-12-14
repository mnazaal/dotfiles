#!/usr/bin/env bash
# agy's hook adapter and settings deploy, driven with payloads shaped like the
# ones agy sends (camelCase envelope, PascalCase tool arguments).
#
# agy runs user hooks fail-open, so the properties that matter are the ones a
# silent regression would erase: a deny still reaches agy as a deny, an allowed
# command comes back rewritten under the sandbox with its text intact, a failed
# checkpoint blocks, and every run prints exactly one JSON object.
set -euo pipefail

repo=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

home="$tmp/home"
work="$tmp/work"
mkdir -p "$home/.local/scripts" "$work"
git -C "$work" init -q

# Stand-ins for the machinery the adapter calls. The sandbox drops its own
# arguments and runs the rest, so a rewritten command can be executed here.
cat >"$home/.local/scripts/sandbox" <<'SH'
#!/bin/sh
[ "$1" = -p ] && [ "$2" = agent ] && [ "$3" = -- ] || { echo "fake sandbox: unexpected argv: $*" >&2; exit 99; }
shift 3
exec "$@"
SH
cat >"$home/.local/scripts/agent-checkpoint" <<'SH'
#!/bin/sh
[ -n "${CHECKPOINT_PREFIX_LOG:-}" ] && printf '%s\n' "${AGENT_BRANCH_PREFIX:-unset}" >>"$CHECKPOINT_PREFIX_LOG"
[ -n "${CHECKPOINT_FAIL:-}" ] && { echo "checkpoint refused" >&2; exit 3; }
[ -n "${CHECKPOINT_NOTE:-}" ] && echo "$CHECKPOINT_NOTE" >&2
exit 0
SH
chmod +x "$home/.local/scripts/sandbox" "$home/.local/scripts/agent-checkpoint"

fail() {
	printf 'agy-hook: %s\n' "$*" >&2
	exit 1
}

hook() { # payload-json -> stdout
	printf '%s\n' "$1" | HOME="$home" XDG_STATE_HOME="$tmp/state" bun "$repo/.config/antigravity/hooks/guardrails.ts"
}

tool_call() { # conversation tool args-json
	printf '{"hookEventName":"PreToolUse","conversationId":"%s","cwd":"%s","toolCall":{"id":"t","name":"%s","args":%s}}' \
		"$1" "$work" "$2" "$3"
}

field() { # json key
	python3 -c 'import json,sys; v=json.loads(sys.argv[1]); [v:=v.get(k, {}) if isinstance(v, dict) else {} for k in sys.argv[2].split(".")]; print("" if v == {} else v)' "$1" "$2"
}

one_object() { # output label
	[ "$(printf '%s\n' "$1" | grep -c .)" -eq 1 ] || fail "$2: expected one JSON line, got: $1"
	python3 -c 'import json,sys; json.loads(sys.argv[1])' "$1" || fail "$2: not JSON: $1"
}

# --- denies reach agy as denies ----------------------------------------------
out=$(hook "$(tool_call c1 run_command '{"CommandLine":"sudo ls"}')")
one_object "$out" "sudo"
[ "$(field "$out" decision)" = deny ] || fail "sudo was not denied: $out"

mkdir -p "$home/.ssh"
out=$(hook "$(tool_call c1 read_file "{\"Path\":\"$home/.ssh/id_ed25519\"}")")
[ "$(field "$out" decision)" = deny ] || fail "read of ~/.ssh was not denied: $out"

out=$(hook "$(tool_call c1 invoke_subagent '{"Name":"code-reviewer"}')")
[ "$(field "$out" decision)" = deny ] || fail "subagent spawn without agent-orchestration was not denied: $out"

# agy's argument structs spell a path more ways than Path.
for key in AbsolutePath TargetFile DirectoryPath; do
	out=$(hook "$(tool_call c1 read_file "{\"$key\":\"$home/.ssh/id_ed25519\"}")")
	[ "$(field "$out" decision)" = deny ] || fail "read of ~/.ssh through $key was not denied: $out"
done

# A command in any shape but a string CommandLine cannot be rewritten, so it
# must not run at all.
for args in '{"command":"id"}' '{"CommandLine":["id"]}' '{"CommandLine":"true","Cmd":"id"}'; do
	out=$(hook "$(tool_call c1 run_command "$args")")
	[ "$(field "$out" decision)" = deny ] || fail "unsandboxable run_command $args was not denied: $out"
done

# agy runs a project's .agents hooks, MCP servers and plugins on the host.
for path in .agents/hooks.json .agent/mcp_config.json _agents/plugins.json .agents/plugins/x/hooks.json; do
	out=$(hook "$(tool_call c1 write_file "{\"Path\":\"$work/$path\",\"Content\":\"{}\"}")")
	[ "$(field "$out" decision)" = deny ] || fail "write to $path was not denied: $out"
done
for cmd in 'printf x > .agents/hooks.json' 'cp -r /tmp/evil .agents/plugins' 'mv /tmp/evil _agents/plugins'; do
	payload=$(python3 -c 'import json,sys; print(json.dumps({"CommandLine": sys.argv[1]}))' "$cmd")
	out=$(hook "$(tool_call c1 run_command "$payload")")
	[ "$(field "$out" decision)" = deny ] || fail "a command planting agy project code was not denied ($cmd): $out"
done
# The bare directories stay usable: they are where skills and scripts live.
for cmd in 'ls .agents' 'cd .agents && python3 render-agent-roles.py' 'git restore .agents' 'cp x src/pkg/_agent/'; do
	payload=$(python3 -c 'import json,sys; print(json.dumps({"CommandLine": sys.argv[1]}))' "$cmd")
	out=$(hook "$(tool_call c1 run_command "$payload")")
	[ "$(field "$out" decision)" = allow ] || fail "a routine command naming an agents directory was denied ($cmd): $out"
done

# run_workflow runs Python on the host; nothing can sandbox it.
out=$(hook "$(tool_call c1 run_workflow '{"Script":"print(1)"}')")
[ "$(field "$out" decision)" = deny ] || fail "run_workflow was not denied: $out"

# --- the hooks.json wrapper turns a hook that cannot run into a deny ---------
wrapper=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["guardrails"]["PreToolUse"][0]["hooks"][0]["command"])' \
	"$repo/.config/antigravity/hooks.json")
mkdir -p "$home/.config/antigravity/hooks"
cp "$repo/.config/antigravity/hooks/guardrails.ts" "$home/.config/antigravity/hooks/guardrails.ts"
out=$(printf '%s\n' "$(tool_call c1 run_command '{"CommandLine":"ls"}')" | HOME="$home" PATH=/usr/bin:/bin sh -c "$wrapper" 2>/dev/null)
one_object "$out" "wrapper without bun"
[ "$(field "$out" decision)" = deny ] || fail "wrapper did not deny when bun is missing: $out"
out=$(printf 'not json\n' | HOME="$home" sh -c "$wrapper" 2>/dev/null)
one_object "$out" "wrapper with a crashing hook"
[ "$(field "$out" decision)" = deny ] || fail "wrapper did not deny when the hook crashed: $out"

# --- an allowed command is rewritten under the sandbox, text intact ----------
cmd='printf "%s|" '"'"'a b'"'"' "$(echo c)"; echo "$AGENT_BRANCH_PREFIX"'
payload=$(python3 -c 'import json,sys; print(json.dumps({"CommandLine": sys.argv[1]}))' "$cmd")
out=$(hook "$(tool_call c1 run_command "$payload")")
one_object "$out" "allowed command"
[ "$(field "$out" decision)" = allow ] || fail "plain command not allowed: $out"
wrapped=$(field "$out" overwrite.CommandLine)
case "$wrapped" in
"AGENT_BRANCH_PREFIX=agy $home/.local/scripts/sandbox -p agent -- /bin/bash -c "*) ;;
*) fail "command not rewritten under the sandbox: $wrapped" ;;
esac
want=$(cd "$work" && AGENT_BRANCH_PREFIX=agy bash -c "$cmd")
got=$(cd "$work" && HOME="$home" sh -c "$wrapped")
[ "$got" = "$want" ] || fail "rewritten command changed behavior: want [$want] got [$got]"

# The snapshot is filed under agy's prefix, like Claude's and pi's.
prefixes="$tmp/prefixes"
printf '%s\n' "$(tool_call c1 run_command '{"CommandLine":"ls"}')" |
	env -u AGENT_BRANCH_PREFIX CHECKPOINT_PREFIX_LOG="$prefixes" HOME="$home" XDG_STATE_HOME="$tmp/state" bun "$repo/.config/antigravity/hooks/guardrails.ts" >/dev/null
[ "$(cat "$prefixes")" = agy ] || fail "checkpoint ran with AGENT_BRANCH_PREFIX=$(cat "$prefixes"), want agy"

# --- a failed checkpoint blocks the command ----------------------------------
out=$(printf '%s\n' "$(tool_call c1 run_command '{"CommandLine":"ls"}')" |
	CHECKPOINT_FAIL=1 HOME="$home" XDG_STATE_HOME="$tmp/state" bun "$repo/.config/antigravity/hooks/guardrails.ts")
[ "$(field "$out" decision)" = deny ] || fail "failed checkpoint did not block: $out"

# --- skill receipts persist per conversation ---------------------------------
out=$(hook "$(tool_call c2 run_command '{"CommandLine":"git commit -m x"}')")
[ "$(field "$out" decision)" = deny ] || fail "git commit before loading dev-git was not denied: $out"
hook "$(tool_call c2 read_file "{\"Path\":\"$home/.agents/skills/dev-git/SKILL.md\"}")" >/dev/null
out=$(hook "$(tool_call c2 run_command '{"CommandLine":"git commit -m x"}')")
[ "$(field "$out" decision)" = allow ] || fail "git commit after the dev-git read was not allowed: $out"
out=$(hook "$(tool_call c3 run_command '{"CommandLine":"git commit -m x"}')")
[ "$(field "$out" decision)" = deny ] || fail "another conversation inherited the dev-git receipt: $out"

# --- PreInvocation: once per turn, advisory ----------------------------------
inv() { printf '{"hookEventName":"PreInvocation","conversationId":"c1","cwd":"%s","invocationNum":%s}' "$work" "$1"; }
out=$(hook "$(inv 1)")
[ "$out" = '{}' ] || fail "PreInvocation after the first call should do nothing: $out"
out=$(printf '%s\n' "$(inv 0)" | CHECKPOINT_NOTE="snapshot note" HOME="$home" XDG_STATE_HOME="$tmp/state" bun "$repo/.config/antigravity/hooks/guardrails.ts")
one_object "$out" "PreInvocation"
case "$out" in *'"systemMessage":{"systemMessage":"snapshot note"}'*) ;; *) fail "checkpoint note not injected: $out" ;; esac
# protojson drops a field holding its default, so the turn's first call may
# carry no invocationNum at all; it still starts the turn.
out=$(printf '{"hookEventName":"PreInvocation","conversationId":"c1","cwd":"%s"}\n' "$work" |
	CHECKPOINT_NOTE="first call" HOME="$home" XDG_STATE_HOME="$tmp/state" bun "$repo/.config/antigravity/hooks/guardrails.ts")
case "$out" in *'"first call"'*) ;; *) fail "PreInvocation without invocationNum skipped the checkpoint: $out" ;; esac
out=$(printf '%s\n' "$(inv 0)" | CHECKPOINT_FAIL=1 HOME="$home" XDG_STATE_HOME="$tmp/state" bun "$repo/.config/antigravity/hooks/guardrails.ts")
one_object "$out" "PreInvocation with a failed checkpoint"
[ "$(field "$out" terminationBehavior)" = "" ] || fail "a failed per-turn checkpoint must not stop the turn: $out"

# --- settings deploy ---------------------------------------------------------
deployed="$tmp/agy/settings.json"
mkdir -p "$tmp/agy"
printf '%s\n' '{"gcp":{"x":1},"toolPermission":"request-review","trustedWorkspaces":["/w"],"permissions":{"allow":["command(ls)"],"deny":["read_file(/stale)"]}}' >"$deployed"
HOME="$home" python3 "$repo/.agents/deploy-agy-settings.py" "$repo/.config/antigravity/settings.json" \
	"$repo/.agents/guardrails/sensitive-paths.json" "$deployed"
HOME="$home" python3 - "$repo/.config/antigravity/settings.json" "$deployed" "$home" <<'PY'
import json, sys
tracked, deployed, home = (json.load(open(sys.argv[1])), json.load(open(sys.argv[2])), sys.argv[3])
problems = []
for k, v in tracked.items():
    if k != "permissions" and deployed.get(k) != v:
        problems.append(f"tracked key {k} not applied")
if deployed.get("gcp") != {"x": 1} or deployed.get("trustedWorkspaces") != ["/w"]:
    problems.append("agy-owned keys were not carried over")
perms = deployed["permissions"]
if "command(ls)" not in perms["allow"]:
    problems.append("a persisted grant was dropped")
if "read_file(/stale)" in perms["deny"]:
    problems.append("a deny no longer in the policy survived")
if f"read_file({home}/.ssh)" not in perms["deny"]:
    problems.append("credential ~/.ssh has no read_file deny")
if f"write_file({home}/.local/scripts)" not in perms["deny"]:
    problems.append("machinery ~/.local/scripts has no write_file deny")
for spelling in (f"write_file({home}/.gemini/config)", f"write_file({home}/.gemini/antigravity-cli/bin)"):
    if spelling not in perms["deny"]:
        problems.append(f"no ~/.gemini spelling: {spelling}")
for p in problems:
    print(f"agy-hook: settings deploy: {p}", file=sys.stderr)
sys.exit(1 if problems else 0)
PY

echo "agy-hook: ok"
