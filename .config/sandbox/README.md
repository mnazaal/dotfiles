# sandbox

Run **any** command confined to an allowlist of directories. One profile front
end over bubblewrap; the coding-agent profiles are just one set of them.

```sh
sandbox -- sh -c './configure && make'  # confined to the current repository
sandbox -p dev -- npm test              # + dev toolchains (node/bun/git) read-only
sandbox -n -p dev -- make               # dry-run: print the bwrap command
```

The shell splits an unquoted `&&` before `sandbox` runs, so what follows it runs
outside the sandbox. Wrap a compound command in `sh -c`.

## Model

Only an allowlist is visible. The **repository** containing `$PWD` is
read-write; system dirs and whatever the active profile adds are read-only;
**everything else under `$HOME` — `~/.ssh`, `~/.gnupg`, `~/.password-store`,
other projects — is invisible**. The vaults are never mounted, and secrets in
the environment are dropped too unless a profile allowlists them (see
Limits).

"Invisible" is literal: only the allowlist is bound, so the rest of the host
simply is not there.

A writable private `/tmp` is provided for scratch files. Host `/tmp` is not
mounted.

**The writable unit is the repository, not `$PWD`.** Two failures come from
getting that wrong, and both are silent. From a subdirectory, binding only
`$PWD` leaves `.git` under a read-only bind, so an agent edits files it can
never commit. From a directory that *contains* repositories, the read-write
bind is emitted after the profile's read-only one and therefore wins — which is
how `cd ~/projects && pi` once handed over every sibling project at once.
So: `$PWD` inside a git worktree binds that worktree (plus its common git dir
for a linked worktree); `$PWD` that is not a worktree and is already bound
read-only by a profile is not auto-bound at all, and the launch says so. Asking
git is what distinguishes a project from a container of projects.

Guards: binding `$HOME` or `/`, or any ancestor of `$HOME`, is refused wherever
it comes from — profiles included, since a hand-written profile is now the only
thing that can ask. The network is shared.

## Runtime

A bubblewrap mount namespace, sharing the host kernel and needing no root. The
root is built by hand from the host: `/usr` and `/etc` read-only, usrmerge
symlinks recreated as symlinks, `/etc/resolv.conf` followed to its real file so
DNS works, and a reconstructed `passwd`/`group` entry when the uid resolves only
through LDAP — without which Node's `os.userInfo()` throws. `$HOME` is shadowed
by a tmpfs before the allowlist is bound back.

Binds apply in argv order and a repeated destination lets the LAST one win.
That is the whole mechanism behind `RO_LAST`, and why no dedupe pass exists.
The emitter sets `SANDBOX_ENGINE=bwrap` inside, since bubblewrap creates
neither `/run/.containerenv` nor `/.dockerenv`; `dotfiles-doctor` reads it to
recognise that it is inside a sandbox and skip the checks a mask would fail.

## Profiles

A profile is a tiny `*.profile` file sourced by the launcher; it appends to the
`RW` / `RO` / `RO_LAST` / `MASK` / `MASK_PREPARE` arrays and can `use NAME` to
compose another. A mask shadows a directory with an empty tmpfs and a file with `/dev/null`. `MASK_PREPARE`
creates its host mountpoint privately on actual launch, even if absent on a
fresh account, so a socket created after launch cannot escape the mask.
`-p NAME` resolves a bare name against
**`$SANDBOX_PROFILE_PATH`** (default `~/.config/sandbox`); `-p PATH`
(containing `/`) loads a file directly.

Profiles are the only way to add a bind. There are no `--rw`/`--ro`/`--mask`
flags: nothing passed them, and the repository rule above covers the case they
existed for.

| Profile | Adds |
|---------|------|
| `dev` | node/bun/fnm toolchains, `~/.config/git` (ro) + PATH fixup |
| `machinery-ro` | `RO_LAST` pins on the enforcement stack and `MASK`s on the credential stores — composed by `agent` |
| `agent` | `use dev` + `machinery-ro`; read-only `~/.config`, `~/.local`, `~/projects` (every project), `~/dotfiles`, `~/.agents`, `~/org/roam`, `~/org/agenda`; read-write `~/.cache`, `~/.local/share`, `~/org/agents`. `agent.profile` is the full list |

## Coding agents

Both harnesses keep their host process outside the Bash boundary.

- **`claude` and `claude-agent-acp`** use the `sandbox` block in
  `~/.claude/settings.json` for Bash subprocesses, with `permissions.deny`
  covering file tools. The `Edit()` deny rules there and `machinery-ro.profile`
  here must name the same persistence pins. Beyond `allowWrite`, only the folder
  Claude starts in is writable, so start it at a repository's root, never in
  `~/projects`, which would open every project; `claude --add-dir <repo>` opens
  a second one for that session. The settings path is a read-only copy of the
  tracked file, so edits need `make link`, and `/model` picks last one session.
- **`pi` and `pi-acp`** use `~/.local/scripts/pi` to launch the real host
  process without exporting the ASTA MCP key; Pi resolves it from `pass` only
  when connecting to ASTA. Pi's native `shellPath` points model
  Bash and user `!`/`!!` commands at `~/.local/scripts/pi-bash`, which executes
  `/bin/bash` under `sandbox -p agent`. Pi's guardrails extension covers typed
  file tools. Pi and its loaded extensions are therefore trusted host code,
  matching Claude's trust model.

- **`agy`** (Antigravity CLI) has no `shellPath`, and its own terminal
  sandbox needs unprivileged user namespaces, which AppArmor withholds here,
  so it silently does nothing. Its PreToolUse hook
  (`~/.config/antigravity/hooks/guardrails.ts`) rewrites each allowed
  `run_command` to `AGENT_BRANCH_PREFIX=agy sandbox -p agent -- /bin/bash -c
  '…'`. agy runs user hooks fail-open, so a hook that times out leaves that
  one command unsandboxed: a weaker guarantee than pi's `shellPath`.
  `tests/agy-hook-test.sh` verifies the rewrite.

`tests/sandbox-profile-test.sh` verifies the shared agent profile's kernel
boundary; `tests/pi-shim-test.sh` verifies the two Pi launch paths.

## One-time setup

On Ubuntu 24.04 an unconfined process that creates a user namespace is moved
into the `unprivileged_userns` AppArmor profile, which breaks bubblewrap
(`loopback: Failed RTM_NEWADDR`). The blanket `/etc/apparmor.d/bwrap` profile
(from `apparmor-profiles`) grants it; the narrow `bwrap-userns-restrict` strips
the capabilities Claude Code's nested step needs and is parked in `disable/`.

## Limits / caveats

- The network is shared (localhost services, the internal network). Convenient
  for in-the-loop use; not network isolation, and egress is accepted rather than
  mitigated.
- Environment: only the `SANDBOX_ENV` allowlist crosses (a small base set plus
  what the profile appends; pinned by `tests/sandbox-env-test.sh`). bubblewrap
  inherits the environment and the launcher subtracts with `--unsetenv`, so the
  NAMES of dropped variables are visible in argv via `ps`. Names only, never
  values.
- An agent must see its own login state to authenticate, so its credential file
  is guarded only by the in-process guardrail, never by the boundary. That is
  not a secret boundary against the agent process itself.
- No resource caps by default: a too-tight limit would kill an interactive agent
  mid-task. Add them only for unattended runs.
- `~/.ssh` and `pass` are absent inside, so `git push` over SSH and `pass` reads
  do not work in the sandbox — do those outside, or pass a token via the
  environment.
- The kernel is shared with the host, so this resists mistakes rather than a
  determined kernel exploit. A user-space kernel (gVisor) or a microVM would be
  stronger; the gVisor path was carried for a year without ever being selected
  or tested, so it was removed rather than left as untested code. The microVM
  route stays closed while the host gates `/dev/kvm`.
- **No seccomp filter.** The launcher passes bubblewrap `--unshare-*`,
  `--die-with-parent` and the bind set, and nothing else: the whole syscall
  surface of the shared kernel is reachable. podman applied its default seccomp
  profile, so this is a real reduction that came with the engine change and was
  not weighed at the time. It is consistent with the line above — this boundary
  is about mistakes, not exploits — but it should be a choice rather than an
  omission nobody wrote down.
- **Only Bash is behind the kernel, for both harnesses.** Their typed file
  tools are in-process policy: `permissions.deny` and the guardrail hook for
  claude, the guardrails extension for pi. A path's protection therefore
  depends on which tool reaches for it, so a rule added in only one of the
  layers is not a boundary.
