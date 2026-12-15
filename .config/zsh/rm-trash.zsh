# rm sends to the trash (~/.local/share/Trash): `gomi -b` restores. Nothing
# empties it on its own; `gomi --prune=14d` deletes entries older than 14 days
# for good. An alias reaches only commands typed into a shell, never a script,
# so scripts keep the real rm and their temp cleanup stays out of the trash.
# `\rm` or /bin/rm deletes for real.
#
# Agents get it only inside the moat container, where their trash is in the
# fake home and nothing on the host empties it. On the host their sandbox hides
# the user's trash (machinery-ro.profile), because `gomi --prune` acts on it
# with the user's authority. Agents are known by AGENT_BRANCH_PREFIX, which
# Claude, pi and agy set; the container by APPTAINER_CONTAINER.
#
# Sourced by $ZDOTDIR/.zshrc, and for Claude Code in moat by the fake home's
# .zshrc (deploy-moat-home.py) and by .bashrc (its bash snapshot). Plain POSIX
# sh plus `alias`, so bash can source it. It lives under .config/zsh because the
# sandbox keeps that directory read-only to agents: every shell of yours runs
# it. pi defines the same alias in moat through its shellCommandPrefix.
if command -v gomi >/dev/null 2>&1 &&
    { [ -z "${AGENT_BRANCH_PREFIX-}" ] || [ -n "${APPTAINER_CONTAINER-}" ]; }; then
    alias rm=gomi
fi
