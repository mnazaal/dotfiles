# shellcheck shell=bash
# Sourced by the hooks, never run: git runs only files named after a hook.
# Sets PREFIX and CONFINED, and refuses outright when the session is confined
# but AGENT_BRANCH_PREFIX is empty. The caller sets ERROR_PREFIX.

# Coding-agent branch namespacing: agents may only touch <prefix>/* branches.
# Prefix comes from AGENT_BRANCH_PREFIX: claude sets it in settings.json's
# `env` block, pi in its guardrails extension.
# Empty => human, unless the marker below says the session is confined.
PREFIX="${AGENT_BRANCH_PREFIX:-}"

# Whether an agent is running us must not rest on something an agent can unset.
# `env -i git commit` cleared AGENT_BRANCH_PREFIX and the hooks exited 0 --
# which is why the scanner grew a family of rules about `env`, `unset` and
# `export`, and why every carrier that can reach them had to be enumerated.
#
# Machinery is read-only inside the sandbox and writable outside. That is a
# kernel fact: an agent can unset a variable, it cannot make a read-only bind
# writable. Measured on both sides 2026-09-14.
#
# The marker is the tracked file, not ~/.claude/settings.json: make link deploys
# that one read-only on the host too, so it cannot tell the two sides apart.
#
# The marker must EXIST to count. A machine that has no such file is not
# confined, so this stays portable and degrades to the variable alone rather
# than refusing everyone's commits.
CONFINED_MARKER="$HOME/dotfiles/.claude/settings.json"
CONFINED=0
if [[ -n "$PREFIX" ]]; then CONFINED=1; fi
if [[ -e "$CONFINED_MARKER" && ! -w "$CONFINED_MARKER" ]]; then CONFINED=1; fi

# Confined with no prefix means the environment was cleared. Refuse rather
# than falling through to no restriction at all.
if [[ "$CONFINED" == 1 && -z "$PREFIX" ]]; then
	echo "$ERROR_PREFIX confined agent with no AGENT_BRANCH_PREFIX (environment cleared?); refusing" >&2
	exit 1
fi
