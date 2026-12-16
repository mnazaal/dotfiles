# rm sends to the trash (~/.local/share/Trash): `gomi -b` restores. Nothing
# empties it on its own; `gomi --prune=14d` deletes entries older than 14 days
# for good. An alias reaches only commands typed into a shell, never a script,
# so scripts keep the real rm and their temp cleanup stays out of the trash.
# `\rm` or /bin/rm deletes for real.
#
# Yours only: agents (AGENT_BRANCH_PREFIX, which Claude, pi and agy set) get no
# alias. On the host their sandbox hides your trash (machinery-ro.profile),
# because `gomi --prune` acts on it with your authority. In the moat container
# the guardrails rewrite an agent's plain rm to gomi (core.ts, trashRewrite).
#
# Sourced by $ZDOTDIR/.zshrc and .bashrc, so plain POSIX sh plus `alias`. It
# lives under .config/zsh because the sandbox keeps that directory read-only to
# agents: every shell of yours runs it.
if [ -z "${AGENT_BRANCH_PREFIX-}" ] && command -v gomi >/dev/null 2>&1; then
    alias rm=gomi
fi
