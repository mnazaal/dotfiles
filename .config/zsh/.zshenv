: "${XDG_DATA_HOME:=$HOME/.local/share}"
: "${XDG_CONFIG_HOME:=$HOME/.config}"
: "${XDG_STATE_HOME:=$HOME/.local/state}"
: "${XDG_CACHE_HOME:=$HOME/.cache}"
export XDG_DATA_HOME XDG_CONFIG_HOME XDG_STATE_HOME XDG_CACHE_HOME

umask 077

export LANG=en_US.UTF-8
# Only force LC_ALL if the locale is actually built on this host; otherwise
# minimal/HPC nodes spew "setlocale: cannot change locale" on every command.
# $+commands check is a zsh builtin (no fork); locale runs only when present.
if (( ${+commands[locale]} )) && locale -a 2>/dev/null | grep -qiE '^en_US\.utf-?8$'; then
    export LC_ALL=en_US.UTF-8
fi

export MANROFFOPT="-c"
export MANPAGER="sh -c 'col -bx | (command -v bat >/dev/null 2>&1 && bat --paging=always --style=plain -l man || less)'"
export COLORTERM=truecolor
export GPG_TTY=$TTY

export XCURSOR_PATH="/usr/share/icons:/usr/share/themes:$XDG_DATA_HOME/icons:$XDG_DATA_HOME/themes"
export RUSTUP_HOME="$XDG_DATA_HOME/rustup"
export CARGO_HOME="$XDG_DATA_HOME/cargo"
export PASSWORD_STORE_DIR="$XDG_DATA_HOME/pass"
export PASSWORD_STORE_ENABLE_EXTENSIONS=true
# Must match where the repo stows its extensions (.config/pass-extensions);
# it previously pointed at an untracked ~/.local/share/password-store dir,
# so the tracked obfs extension was never loadable.
export PASSWORD_STORE_EXTENSIONS_DIR="$XDG_CONFIG_HOME/pass-extensions"
export BASH_COMPLETION_USER_DIR="$XDG_DATA_HOME/bash-completion"
export PYTHON_HISTORY="$XDG_STATE_HOME/python_history"
export PYTHONPYCACHEPREFIX="$XDG_CACHE_HOME/python"
export PYTHONUSERBASE="$XDG_DATA_HOME/python"
export JUPYTER_PLATFORM_DIRS=1
export UNISON="$XDG_DATA_HOME/unison"
export GNUPGHOME="$XDG_DATA_HOME/gnupg"
export NPM_CONFIG_CACHE="$XDG_CACHE_HOME/npm"
export BUN_INSTALL="$XDG_DATA_HOME/bun"
export BROWSER="firefox"
export GOPATH="$XDG_DATA_HOME/go"
export GOMODCACHE="$XDG_CACHE_HOME/go/mod"
export KERAS_HOME="$XDG_STATE_HOME/keras"
export TEXMFHOME="$XDG_DATA_HOME/texlive/texmf-local"
export TEXMFCONFIG="$XDG_CONFIG_HOME/texlive"
export TEXMFVAR="$XDG_CACHE_HOME/texlive"
export JULIA_DEPOT_PATH="$XDG_DATA_HOME/julia"

export PI_CODING_AGENT_DIR="$XDG_CONFIG_HOME/pi/agent"
# Headroom defaults its workspace to ~/.headroom, so a bare
# `headroom savings|dashboard|inspect|perf` read an empty workspace and
# reported nothing. Export it here for the CLI. The PROXY gets it from the
# systemd drop-in instead: a service does not read this file, which is how the
# whole lossy-compression config was silently lost once already.
export HEADROOM_WORKSPACE_DIR="$XDG_STATE_HOME/headroom"
export HEADROOM_SAVINGS_PROFILE="general"
export HEADROOM_MODE=cache
export HEADROOM_TOOL_SEARCH=1
export HEADROOM_PROTECT_READS=1
export HEADROOM_DISABLE_KOMPRESS=1
export HEADROOM_DISABLE_KOMPRESS_FALLBACK=1

export PATH="$GOPATH/bin:$PATH"
export PATH="$CARGO_HOME/bin:$PATH"
export PATH="$BUN_INSTALL/bin:$PATH"

export PATH="$HOME/.local/bin:$PATH"
# A home shared by login nodes of different CPU architectures (CSC Roihu: x86_64
# CPU side, aarch64 GPU side) keeps one build per arch under ~/.local/<arch>,
# ahead of the arch-agnostic ~/.local/bin so a node picks its own binaries
# first. Creating that directory is the opt-in: on such a node uv-installed
# tools also go to arch-keyed dirs, since the default UV_TOOL_DIR and its
# ~/.local/bin shims would otherwise be overwritten by the other arch.
_arch_prefix="$HOME/.local/$(uname -m)"
if [[ -d "$_arch_prefix" ]]; then
    export PATH="$_arch_prefix/bin:$PATH"
    export UV_TOOL_DIR="$XDG_DATA_HOME/uv/tools-$(uname -m)"
    export UV_TOOL_BIN_DIR="$_arch_prefix/bin"
fi
unset _arch_prefix
export PATH="$HOME/.local/scripts:$PATH"
export PATH="$XDG_DATA_HOME/fnm/aliases/default/bin:$PATH"

# After PATH is complete: resolved earlier, a bare-PATH session (desktop, cron)
# got /usr/bin/vim. Before ~/.localenv, so a host can still override it.
# Exported only when one exists: an exported empty EDITOR is worse than an unset
# one, because programs treat it as a configured editor and fail to launch.
if EDITOR=$(command -v nvim || command -v vim || command -v vi); then
    export EDITOR
    export VISUAL="$EDITOR"
fi

# Deduplicate on every shell, not only in .zshrc: a script, a `zsh -c`, or a
# nested shell re-sources this file with PATH already populated, and .zshrc's
# typeset -U never ran for those. zsh's -U keeps the FIRST occurrence, which is
# the one this file deliberately puts ahead of the rest.
typeset -U PATH

[[ -r "$HOME/.localenv" ]] && source "$HOME/.localenv"
