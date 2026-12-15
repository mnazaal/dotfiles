# machinery-ro — OS-level protection the sandbox applies for every harness.
# Two tiers, both enforced by the kernel rather than by any harness's hook:
# RO_LAST pins the agent enforcement stack against writes, and MASK hides host
# credential stores from reads entirely. agent.profile composes this.
#
# RO_LAST binds are emitted after every RW bind, including the auto-bound
# read-write $PWD. The plain read-only binds on $H/.agents and $H/.config do
# not protect these paths: both trees are stow symlinks whose targets live
# under $H/dotfiles, so a harness launched with cwd=~/dotfiles could otherwise
# rewrite its own guardrails, hooks, or this sandbox script by writing the
# symlink target. Editing machinery is a deliberate out-of-sandbox action.
RO_LAST+=(
	"$H/dotfiles/.agents/guardrails"
	"$H/dotfiles/.claude/hooks"
	"$H/dotfiles/.claude/settings.json"
	"$H/dotfiles/.config/pi/agent/extensions"
	"$H/dotfiles/.config/pi/agent/settings.json"
	"$H/dotfiles/.config/sandbox"
	"$H/dotfiles/.config/git/hooks"
	"$H/dotfiles/.local/scripts"
	"$H/dotfiles/.local/share/gnupg/gpg-agent.conf"
	# Shell-startup files (machinery tier in sensitive-paths.json): hijacking
	# one persists across sessions outside any sandbox.
	"$H/dotfiles/.config/zsh"
	"$H/dotfiles/.zshenv"
	"$H/dotfiles/.bashrc"
	"$H/dotfiles/.bash_profile"
	# Writable dirs on SANDBOX_PATH_PREPEND are a cross-session persistence
	# vector: agent.profile's blanket RW ~/.local/share shadows dev's read-only
	# bun bind, leaving the bun bin dir writable AND on PATH. Pin it.
	"$H/.local/share/bun/bin"
	# Same shadowing, and the same class of hole: a harness binary living under
	# the blanket read-write bind. ~/.local/bin/claude resolves into this
	# directory, so without the pin either agent could rewrite the other's
	# executable and persist outside the sandbox. The retired agent-claude profile
	# declared it in the plain read-only pass, which is emitted BEFORE the
	# read-write parent — protection that read as real and was not. It belongs
	# here, where the pins are emitted last and actually win.
	"$H/.local/share/claude"
	# Same class, found 2026-09-07 in a live Pi Bash sandbox: three more host PATH
	# directories under the blanket read-write ~/.local/share were writable from
	# inside. tests/sandbox-profile-test.sh now walks the real PATH, so the next
	# one fails the suite instead of waiting to be noticed.
	"$H/.local/share/cargo/bin"
	"$H/.local/share/go/bin"
	# The whole pkgit tree, not just the one launcher on PATH: 98 ~/.local/bin
	# wrappers exec binaries from here, and every one of them was writable.
	"$H/.local/share/pkgit"
	# The fourth of the same class, 2026-09-09. Pinned as the TREE, not as the
	# PATH entry: that entry is $H/.local/share/fnm/aliases/default/bin, and
	# aliases/default is a SYMLINK into node-versions/<v>/installation. bwrap
	# mkdirs a mountpoint before binding it and cannot mkdir through a symlink
	# whose target is not yet in the namespace, so pinning the entry itself
	# aborts the launch outright ("Can't mkdir .../aliases/default/bin").
	# Pinning the tree also closes the route the leaf pin left open: aliases/
	# becomes read-only, so the symlink cannot be repointed at a writable dir.
	# Nothing writes here in normal use -- node is read from the default alias,
	# and fnm install/alias are deliberate acts run outside a sandbox.
	"$H/.local/share/fnm"
	# 2026-09-23 review: host-executed config reachable through the writable cwd.
	"$H/dotfiles/.config/git/config"
	"$H/dotfiles/.config/systemd"
	"$H/dotfiles/.config/pi/agent/mcp.json"
	"$H/dotfiles/.config/antigravity"
	# crontab-sync installs this file unsandboxed every 15 minutes.
	"$H/dotfiles/.local/cron"
)

# Git credential-cache normally opens $XDG_CACHE_HOME/git/credential/socket.
# The parent cache is writable inside the agent sandbox; prepare this private
# mountpoint even on a fresh account, then mask it before the command starts.
MASK_PREPARE+=("$H/.cache/git/credential")
# The user's trash (`rm` is gomi in their shell, .config/zsh/rm-trash.zsh).
# `gomi --prune`, which the user runs with their own authority, deletes through
# a link planted in it, so no agent may write it, swap it for a link, or read
# what the user deleted. Prepared so that it exists, and is masked, even on a
# fresh home.
MASK_PREPARE+=("$H/.local/share/Trash")
# gomi's log, for the same reason: every `rm` of the user's appends the trashed
# file's name to debug.log, through a link if one is there. An agent that linked
# it to a shell startup file could have a file name run as code.
MASK_PREPARE+=("$H/.local/share/gomi")

# Host secrets that a broad read-write bind would otherwise hand over. .zshenv
# relocates the GnuPG keyring and the password store under $H/.local/share, and
# the mail store lives there too; agent.profile binds that whole directory
# read-write for uv/bun/cargo, so all three arrived writable. A read-only pin
# would only stop tampering — the encrypted store, the keyring and every mail
# file would stay readable, and a warm gpg-agent socket would still decrypt. An
# empty tmpfs makes them absent instead, which is what the never-bound stores
# already get. Lives here rather than in agent.profile so that any harness
# growing a broad bind inherits it without a second edit.
MASK+=(
	"$H/.local/share/gnupg"
	"$H/.local/share/pass"
	"$H/.local/share/password-store"
	"$H/.local/share/keyrings"
	"$H/.local/share/mail"
	"$H/.local/share/zsh"
	"$H/.local/state/zsh"
	"$H/.local/state/gemini" # agy transcripts and its !-command history
)

# Credentials under agent.profile's read-only ~/.config bind and dev.profile's
# ~/.config/git bind. sensitive-paths.json lists them, and Claude's sandbox
# hides them through its Read() denies; make check-machinery-ro-sync fails when
# a listed credential is bound here and not masked.
MASK+=(
	"$H/.config/git/credentials"
	"$H/.config/pi/agent/auth.json"
	"$H/.config/pi/agent/mcp-auth.json"
	"$H/.config/onedrive"
	"$H/.config/google-chrome"
	"$H/.config/Signal"
)

# The same paths as Claude's `Read(./.env)` deny and the two patterns in its
# sandbox.filesystem.denyRead, expanded when the profile loads. A pattern that
# matches nothing stays literal and the launcher skips it, because no such path
# exists.
MASK+=("$PWD/.env" "$H"/projects/*/.env "$H"/projects/*/.env.*)
