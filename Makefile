.PHONY: help link cron clean clean-cron check check-requirements test session-entry check-guardrails-native-sync check-machinery-ro-sync check-skill-frontmatter check-pi-config pi-packages audit-skills moat-home

help:
	@printf '%s\n' \
		'link   - stow repository files, deploy the read-only Claude settings and writable pi and agy settings copies, point ~/.claude/skills at ~/.agents/skills, relocate ~/.gemini' \
		'cron   - link, then install .local/cron as the whole live crontab (per host, once)' \
		'clean  - remove owned links and the crontab cron installed; refuse if the crontab was edited by hand (DEEP=1 sweeps stale links)' \
		'test   - run isolated repository behavior tests' \
		'session-entry - point the GDM session at mango-session (needs root, once per machine)' \
		'check  - run tests, the drift checks (guardrail sync, machinery binds, skill frontmatter, pi config), doctor, ShellCheck, and shfmt (Org agenda optional)' \
		'pi-packages - install the pi packages settings.json declares' \
		'moat-home - set up the fake home moat mounts for agents on the cluster (link runs it where WRKDIR is set)' \
		'audit-skills - skill firing audit over the session transcripts (minutes; not part of check)'

# Claude Code saves /model and /effort picks into ~/.claude/settings.json, and
# when it cannot write there they last for the session. So that path gets a
# read-only copy of the tracked file, and an edit reaches it by rerunning link.
# The rename-based writer replaces a read-only file, so the directory is
# read-only too. ~/.config, unlike ~/.local/share, is read-only in every sandbox.
CLAUDE_SETTINGS_DIR = $(HOME)/.config/claude-settings
#
# ~/.claude/skills points at the deployed ~/.agents/skills, not into this
# checkout: Claude Code installs skills of its own there and moves them to a
# .trash/ folder, and through a link into the checkout every such write landed
# in git. It is made here rather than tracked, because stow would deploy a
# tracked link as a link into the checkout.
# The agent files are rendered into the checkout's gitignored .claude/agents,
# .config/pi/agent/agents and .config/antigravity/agents first, so stow deploys
# them like any other file.
#
# agy (Antigravity CLI) hardcodes ~/.gemini, and no variable moves it, so the
# directory becomes one link to its XDG state home. Its global customization
# root inside it, config/, is a second link to ~/.config/antigravity, where
# stow deploys the tracked hooks, rules and MCP config. Its settings.json holds
# agy's own sign-in and grants, so it is a generated copy, like pi's.
AGY_STATE_DIR = $(HOME)/.local/state/gemini

link:
	python3 .agents/render-agent-roles.py
	stow --target="$(HOME)" --no-folding .
	python3 .agents/deploy-pi-settings.py .config/pi/agent/settings.json "$(HOME)/.config/pi/agent/settings.json"
	@link="$(HOME)/.claude/settings.json"; \
	[ -L "$$link" ] || [ ! -e "$$link" ] || { echo "link: $$link is a real file; move it first" >&2; exit 1; }; \
	mkdir -p "$(CLAUDE_SETTINGS_DIR)"; \
	chmod u+w "$(CLAUDE_SETTINGS_DIR)"; \
	install -m 444 .claude/settings.json "$(CLAUDE_SETTINGS_DIR)/settings.json"; \
	chmod 555 "$(CLAUDE_SETTINGS_DIR)"; \
	ln -sfn "$(CLAUDE_SETTINGS_DIR)/settings.json" "$$link"
	@link="$(HOME)/.claude/skills"; \
	[ -L "$$link" ] || [ ! -e "$$link" ] || { echo "link: $$link is a real directory; move it first" >&2; exit 1; }; \
	ln -sfn ../.agents/skills "$$link"
	@link="$(HOME)/.gemini"; \
	[ -L "$$link" ] || [ ! -e "$$link" ] || { echo "link: $$link is a real directory; move it to $(AGY_STATE_DIR) first" >&2; exit 1; }; \
	mkdir -p "$(AGY_STATE_DIR)"; \
	ln -sfn .local/state/gemini "$$link"
	@link="$(AGY_STATE_DIR)/config"; \
	[ -L "$$link" ] || [ ! -e "$$link" ] || { echo "link: $$link is a real directory; move its files to ~/.config/antigravity first" >&2; exit 1; }; \
	ln -sfn ../../../.config/antigravity "$$link"
	python3 .agents/deploy-agy-settings.py .config/antigravity/settings.json .agents/guardrails/sensitive-paths.json "$(AGY_STATE_DIR)/antigravity-cli/settings.json"
	@if [ -n "$(MOAT_HOME)" ]; then $(MAKE) --no-print-directory moat-home; fi

# The fake home moat mounts as $HOME for agents on the cluster (Triton), kept in
# step with envs.dotfiles.home in .config/moat/moat-config.yaml. Only where
# $WRKDIR is set, which is the cluster: elsewhere it is empty and link skips it.
MOAT_HOME = $(if $(WRKDIR),$(WRKDIR)/moat-home)
MOAT_SITE_SKILLS = /scratch/shareddata/triton-skills

moat-home:
	@[ -n "$(MOAT_HOME)" ] || { echo "moat-home: WRKDIR is unset; this target is for the cluster" >&2; exit 1; }
	python3 .agents/deploy-moat-home.py "$(CURDIR)" "$(HOME)" "$(MOAT_HOME)" "$(MOAT_SITE_SKILLS)"

# Installing the schedule is a per-host decision, so it is its own target rather
# than part of link: a crontab says what this machine runs, and the same link on
# a cluster login node would start the workstation's mail and OneDrive jobs
# there. cron reads its own copy, never the tracked file; after this first
# install the every-15-minutes crontab-sync job keeps the two in step.
cron: link
	"$(HOME)/.local/scripts/crontab-sync"

# crontab is the real user's whatever HOME says, so a fixture home must not
# reach it.
LOGIN_HOME_WITH_CRONTAB = [ "$(HOME)" = "$$(getent passwd "$$(id -un)" | cut -d: -f6)" ] && command -v crontab >/dev/null 2>&1

# Undo what link deployed, driven by the repository tree rather than by a walk
# of $HOME: stow removes its own links, and the rmdir pass clears directories
# --no-folding left behind.
#
# DEEP=1 adds a full sweep of $HOME for any link resolving into the repository.
# It walks every inode under $HOME, so it is not the everyday path; it catches
# the one case the steps above cannot see — links left behind when repository
# content is renamed or removed, which no longer correspond to anything stow
# knows about.
clean: clean-cron
	@stow --target="$(HOME)" --no-folding -D .
	@if [ "$$(readlink "$(HOME)/.claude/settings.json")" = "$(CLAUDE_SETTINGS_DIR)/settings.json" ]; then rm "$(HOME)/.claude/settings.json"; fi
	@if [ -d "$(CLAUDE_SETTINGS_DIR)" ]; then chmod u+w "$(CLAUDE_SETTINGS_DIR)" && rm -rf "$(CLAUDE_SETTINGS_DIR)"; fi
	@if [ "$$(readlink "$(HOME)/.claude/skills")" = "../.agents/skills" ]; then rm "$(HOME)/.claude/skills"; fi
	@if [ "$$(readlink "$(AGY_STATE_DIR)/config")" = "../../../.config/antigravity" ]; then rm "$(AGY_STATE_DIR)/config"; fi
	@if [ "$$(readlink "$(HOME)/.gemini")" = ".local/state/gemini" ]; then rm "$(HOME)/.gemini"; fi
	@cd "$(CURDIR)" && find . -mindepth 1 -path ./.git -prune -o -type d -print | LC_ALL=C sort -r | sed 's|^\./||' | \
		while IFS= read -r dir; do rmdir "$(HOME)/$$dir" 2>/dev/null || true; done
	@if [ -n "$(DEEP)" ]; then \
		DOTFILES="$(CURDIR)" find "$(HOME)" \
			-path "$(CURDIR)" -prune -o \
			-type l -exec sh -c 'for link do target=$$(readlink -m "$$link"); case "$$target" in "$$DOTFILES"/*) rm "$$link"; rmdir -p --ignore-fail-on-non-empty "$${link%/*}" 2>/dev/null || true;; esac; done' sh {} +; \
	fi
	@if $(LOGIN_HOME_WITH_CRONTAB) && crontab -l >/dev/null 2>&1; then \
		mkdir -p "$(HOME)/.cache" && \
		flock "$(HOME)/.cache/crontab-sync.lock" crontab -r && echo 'clean: removed the crontab that make cron installed'; \
	fi

# Refuses, changing nothing, when the live crontab is not .local/cron, so
# hand-added jobs survive. Skipped on fixture homes.
clean-cron:
	@if $(LOGIN_HOME_WITH_CRONTAB); then \
		CRON_FILE="$(CURDIR)/.local/cron" .local/scripts/crontab-sync --check >&2 || { \
			echo 'clean: refusing to remove the crontab and the links; move hand-added jobs into .local/cron or remove them, then rerun' >&2; \
			exit 1; \
		}; \
	fi

# The one piece of this deployment that cannot be declarative: GDM reads only
# system session directories, so the entry naming the session is root-owned and
# outside this repository. Keeping the command here puts it in the repository
# instead of in someone's memory, and dotfiles-doctor warns whenever the live
# entry stops naming mango-session -- which a mango reinstall would do silently.
session-entry:
	sudo sed -i 's|^Exec=.*|Exec=$(HOME)/.local/scripts/mango-session|' /usr/share/wayland-sessions/mango.desktop
	@grep -n '^Exec=' /usr/share/wayland-sessions/mango.desktop

check: check-requirements test check-guardrails-native-sync check-machinery-ro-sync check-skill-frontmatter check-pi-config
	./.local/scripts/dotfiles-doctor "$(CURDIR)"
	@SHELL_SCRIPTS="$$(find .local/scripts .config/pass-extensions .config/git/hooks tests .claude/install-mcp.sh .agents/skills -type f \( -name '*.sh' -o -name '*.bash' -o -perm /111 \) 2>/dev/null | while IFS= read -r file; do \
		case "$$file" in *.sh|*.bash) printf '%s\n' "$$file"; continue ;; esac; \
		head -n 1 "$$file" | grep -Eq '^#!.*(sh|bash)' && printf '%s\n' "$$file"; \
	done | sort)"; \
	[ -n "$$SHELL_SCRIPTS" ] || { echo 'check: no shell scripts found' >&2; exit 1; }; \
	SC_STATUS=0; \
	printf '%s\n' "$$SHELL_SCRIPTS" | tr '\n' '\0' | xargs -0 shellcheck --severity=warning || SC_STATUS=$$?; \
	SHFMT_FILES="$$(printf '%s\n' "$$SHELL_SCRIPTS" | tr '\n' '\0' | xargs -0 shfmt -l)" || \
		[ -n "$$SHFMT_FILES" ] || { echo 'check: shfmt failed to run' >&2; exit 1; }; \
	if [ -n "$$SHFMT_FILES" ]; then \
		echo 'shfmt would reformat:' >&2; \
		printf '%s\n' "$$SHFMT_FILES" >&2; \
		exit 1; \
	fi; \
	if [ "$$SC_STATUS" -ne 0 ]; then \
		echo "ShellCheck reported findings above; 'make check' fails on them." >&2; \
		exit "$$SC_STATUS"; \
	fi

check-requirements:
	@for cmd in shellcheck shfmt bun python3 git rsync bwrap zsh; do \
		command -v "$$cmd" >/dev/null 2>&1 || { echo "check: $$cmd is required" >&2; exit 1; }; \
	done
	@python3 -c 'import yaml' || { echo 'check: PyYAML is required' >&2; exit 1; }

# Every file runs even after one fails, so a red run names all the failures at
# once instead of hiding the files below the first one.
TESTS = crontab-sync clean-cron zsh-plugins agent-checkpoint guardrails-skill-state \
	pi-shim agy-hook git-hooks-confinement sandbox-env sandbox-profile deployment-lifecycle \
	drift-checks hpc hpc-frozen-code moat-home data-scripts

test:
	@failed=; \
	for t in $(TESTS); do bash "tests/$$t-test.sh" || failed="$$failed $$t"; done; \
	if command -v emacs >/dev/null 2>&1; then \
		emacs --batch -Q --script tests/emacs-sensitive-test.el || failed="$$failed emacs-sensitive"; \
	else echo 'skip: emacs sensitive-file test (emacs not installed)'; fi; \
	bun test ./tests/guardrails-severity-test.ts || failed="$$failed guardrails-severity"; \
	[ -z "$$failed" ] || { echo "make test: failed:$$failed" >&2; exit 1; }

check-pi-config:
	@bash tests/pi-config-check.sh

# Drift check between the shared policy (what the hook enforces for BOTH agents)
# and Claude's own permission layers. Bidirectional: a path missing from
# settings.json leaves claude's typed tools uncovered, and a path settings.json
# denies but the policy omits leaves PI uncovered, since pi's permission package
# keeps its own list.
check-guardrails-native-sync:
	@python3 .agents/guardrails/check-native-sync.py "$(CURDIR)"

# Only ~/dotfiles pins; the ones outside it are tests/sandbox-profile-test.sh's.
check-machinery-ro-sync:
	@python3 tests/check-machinery-ro-sync.py "$(CURDIR)"

check-skill-frontmatter:
	@python3 tests/check-skill-frontmatter.py

# The firing audit is the one skill-quality tool in the repo and nothing ran
# it: it was a bare script path to remember. Deliberately NOT a dependency of
# `check`: it walks every session transcript (minutes, and growing with the
# transcript store) and reads the DEPLOYED skills tree, so it measures the
# machine, not this checkout. Arguments pass through the script's own
# defaults; see its header for overriding the transcript or skills directory.
audit-skills:
	./.agents/skills/meta-skills-improve/audit.sh

# A `packages` entry in pi's settings.json declares a package but does not
# install it: pi auto-installs only project settings. `pi install` matches an
# existing entry before adding one, so rerunning this is safe.
pi-packages:
	@python3 -c 'import json; [print(p if isinstance(p, str) else p["source"]) for p in json.load(open(".config/pi/agent/settings.json")).get("packages", [])]' | \
	while IFS= read -r src; do pi install "$$src" || exit 1; done
