.PHONY: help link cron clean clean-cron check check-requirements test session-entry check-agent-role-sync check-guardrails-native-sync check-machinery-ro-sync check-skill-frontmatter check-pi-config pi-packages audit-skills

help:
	@printf '%s\n' \
		'link   - stow repository files, deploy the read-only Claude settings, point ~/.claude/skills at ~/.agents/skills' \
		'cron   - link, then install .local/cron as the whole live crontab (per host, once)' \
		'clean  - remove owned links and the crontab cron installed; refuse if the crontab was edited by hand (DEEP=1 sweeps stale links)' \
		'test   - run isolated repository behavior tests' \
		'session-entry - point the GDM session at mango-session (needs root, once per machine)' \
		'check  - run tests, the drift checks (agent roles, guardrail sync, machinery binds, skill frontmatter, pi config), doctor, ShellCheck, and shfmt (Org agenda optional)' \
		'pi-packages - install the pi packages settings.json declares' \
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
link:
	stow --target="$(HOME)" --no-folding .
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

# Installing the schedule is a per-host decision, so it is its own target rather
# than part of link: a crontab says what this machine runs, and the same link on
# a cluster login node would start the workstation's mail and OneDrive jobs
# there. cron reads its own copy, never the tracked file; after this first
# install the every-15-minutes crontab-sync job keeps the two in step.
cron: link
	"$(HOME)/.local/scripts/crontab-sync"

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
	@cd "$(CURDIR)" && find . -mindepth 1 -depth -type d | sed 's|^\./||' | \
		while IFS= read -r dir; do rmdir "$(HOME)/$$dir" 2>/dev/null || true; done
	@if [ -n "$(DEEP)" ]; then \
		DOTFILES="$(CURDIR)" find "$(HOME)" \
			-path "$(CURDIR)" -prune -o \
			-type l -exec sh -c 'for link do target=$$(readlink -m "$$link"); case "$$target" in "$$DOTFILES"/*) rm "$$link"; rmdir -p --ignore-fail-on-non-empty "$${link%/*}" 2>/dev/null || true;; esac; done' sh {} +; \
	fi
	@if [ "$(HOME)" = "$$(getent passwd "$$(id -un)" | cut -d: -f6)" ] && command -v crontab >/dev/null 2>&1 && crontab -l >/dev/null 2>&1; then \
		flock "$(HOME)/.cache/crontab-sync.lock" crontab -r && echo 'clean: removed the crontab that make cron installed'; \
	fi

# Mirror cron, which installs the tracked file as the WHOLE crontab: clean
# removes it. clean-cron runs first and refuses, changing nothing, when the live
# crontab is not the tracked one, so a hand-added job is never deleted. The
# crontab -r comes after unstowing: removing crontab-sync's link first means the
# every-15-minutes sync job cannot reinstall the schedule in between, and the
# lock waits out a sync already running. Reads the
# repository copy, which a previous clean cannot have unlinked. On fixture
# homes, crontab is the real user's even when HOME points at a fixture, so never
# touch it there.
define CRON_CLEAN_CHECK_PY
import os, subprocess, sys
from pathlib import Path
def entries(text):
    return {line for line in text.splitlines() if line.strip() and not line.lstrip().startswith("#")}
tracked = entries(Path(os.environ["CRON_FILE"]).read_text())
live = subprocess.run(["crontab", "-l"], capture_output=True, text=True, env={**os.environ, "LC_ALL": "C"})
if live.returncode:
    if live.stderr.startswith("no crontab for "):
        sys.exit(0)
    print("clean: cannot read the live crontab; refusing to remove links", file=sys.stderr)
    sys.exit(1)
active = entries(live.stdout)
if active and active != tracked:
    print("clean: the live crontab differs from .local/cron; refusing to remove it and the links", file=sys.stderr)
    for line in sorted(tracked - active):
        print(f"  tracked but not live: {line}", file=sys.stderr)
    # Not printed: a hand-added job may carry a credential.
    if active - tracked:
        print(f"  {len(active - tracked)} live job(s) not in .local/cron; see 'crontab -l'", file=sys.stderr)
    print("  move hand-added jobs into .local/cron or remove them, then rerun", file=sys.stderr)
    sys.exit(1)
endef
export CRON_CLEAN_CHECK_PY

clean-cron:
	@if [ "$(HOME)" = "$$(getent passwd "$$(id -un)" | cut -d: -f6)" ] && command -v crontab >/dev/null 2>&1; then \
		CRON_FILE="$(CURDIR)/.local/cron" python3 -c "$$CRON_CLEAN_CHECK_PY"; \
	fi

# The one piece of this deployment that cannot be declarative: GDM reads only
# system session directories, so the entry naming the session is root-owned and
# outside this repository. Keeping the command here puts it in the repository
# instead of in someone's memory, and dotfiles-doctor warns whenever the live
# entry stops naming mango-session -- which a mango reinstall would do silently.
session-entry:
	sudo sed -i 's|^Exec=.*|Exec=$(HOME)/.local/scripts/mango-session|' /usr/share/wayland-sessions/mango.desktop
	@grep -n '^Exec=' /usr/share/wayland-sessions/mango.desktop

check: check-requirements test check-agent-role-sync check-guardrails-native-sync check-machinery-ro-sync check-skill-frontmatter check-pi-config
	./.local/scripts/dotfiles-doctor "$(CURDIR)"
	@SHELL_SCRIPTS="$$(find .local/scripts .config/pass-extensions .config/git/hooks tests .claude/install-mcp.sh .agents/skills -type f \( -name '*.sh' -o -name '*.bash' -o -perm /111 \) 2>/dev/null | while IFS= read -r file; do \
		case "$$file" in *.sh|*.bash) printf '%s\n' "$$file"; continue ;; esac; \
		head -n 1 "$$file" | grep -Eq '^#!.*(sh|bash)' && printf '%s\n' "$$file"; \
	done | sort)"; \
	[ -n "$$SHELL_SCRIPTS" ] || { echo 'check: no shell scripts found' >&2; exit 1; }; \
	SC_STATUS=0; \
	shellcheck --severity=warning $$SHELL_SCRIPTS || SC_STATUS=$$?; \
	SHFMT_FILES="$$(shfmt -l $$SHELL_SCRIPTS)" || exit 1; \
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
	@for cmd in shellcheck shfmt bun; do \
		command -v "$$cmd" >/dev/null 2>&1 || { echo "check: $$cmd is required" >&2; exit 1; }; \
	done
	@python3 -c 'import yaml' || { echo 'check: PyYAML is required' >&2; exit 1; }

test:
	@bash tests/crontab-sync-test.sh
	@bash tests/clean-cron-test.sh
	@bash tests/zsh-plugins-test.sh
	@bash tests/agent-checkpoint-test.sh
	@bash tests/guardrails-skill-state-test.sh
	@bash tests/pi-shim-test.sh
	@if command -v emacs >/dev/null 2>&1; then emacs --batch -Q --script tests/emacs-sensitive-test.el; else echo 'skip: emacs sensitive-file test (emacs not installed)'; fi
	@bash tests/git-hooks-confinement-test.sh
	@bash tests/sandbox-env-test.sh
	@bash tests/sandbox-profile-test.sh
	@bash tests/deployment-lifecycle-test.sh
	@bash tests/dotfiles-doctor-org-test.sh
	@bash tests/drift-checks-test.sh
	@bash tests/hpc-test.sh
	@bash tests/hpc-frozen-code-test.sh
	@bun test ./tests/guardrails-severity-test.ts

check-pi-config:
	@bash tests/pi-config-check.sh

check-agent-role-sync:
	@python3 .agents/render-agent-roles.py --check

# Drift check between the shared policy (what the hook enforces for BOTH agents)
# and Claude's own permission layers. Bidirectional: a path missing from
# settings.json leaves claude's typed tools uncovered, and a path settings.json
# denies but the policy omits leaves PI uncovered, since pi's permission package
# keeps its own list.
check-guardrails-native-sync:
	@python3 .agents/guardrails/check-native-sync.py "$(CURDIR)"

# Drift check for the machinery paths the sandbox must pin read-only. Policy
# lists them in sensitive-paths.json; machinery-ro.profile is what enforces them
# at launch. A rename in one file and not the other unprotects the path with no
# symptom: the sandbox silently drops binds whose source is missing, and most
# pins have no test of their own. Only ~/dotfiles entries are checked here; the
# pins outside it (the ~/.local/share bin directories and ~/.local/share/claude)
# are covered by tests/sandbox-profile-test.sh, which walks the real PATH.
#
# The second half checks reads: every credential in sensitive-paths.json, and
# every path under ~ that Claude's sandbox denyRead names, must be masked in the
# agent profile wherever a bind would show it. It reads the profile arrays rather
# than a dry run, because the launcher drops a mask whose path is absent, and a
# credential missing on this machine still needs its mask on the next. A
# denyRead glob can only be checked against the files it matches here.
check-machinery-ro-sync:
	@python3 -c "$$MASK_SYNC_PY" "$(CURDIR)"

# Loads the agent profile the way the launcher's `use` does and prints each
# bind, pin and mask path, then compares them with both policies. A machinery
# path counts as pinned only when it is an RO_LAST entry: the check once grepped
# the whole profile, so a path named in a comment or an RW bind passed.
define MASK_SYNC_PY
import glob, json, os, subprocess, sys
root = sys.argv[1]
home = os.path.expanduser("~")
dump = r'''
H=$$HOME
declare -A _loaded
use() {
	[ -z "$${_loaded[$$1]:-}" ] || return 0
	_loaded[$$1]=1
	. "$$PROFILE_DIR/$$1.profile"
}
RO=() RW=() RO_LAST=() MASK=() MASK_PREPARE=() SANDBOX_ENV=()
use agent
printf 'bind\t%s\n' "$${RO[@]}" "$${RW[@]}" "$${RO_LAST[@]}"
printf 'pin\t%s\n' "$${RO_LAST[@]}"
printf 'mask\t%s\n' "$${MASK[@]}" "$${MASK_PREPARE[@]}"
'''
out = subprocess.run(["bash", "-c", dump], env={**os.environ, "PROFILE_DIR": f"{root}/.config/sandbox"},
                     capture_output=True, text=True)
if out.returncode:
    sys.exit(f"mask-sync: loading the agent profile failed: {out.stderr.strip()}")
found = {"bind": [], "pin": [], "mask": []}
for line in out.stdout.splitlines():
    kind, _, path = line.partition("\t")
    # printf prints one empty line for an empty array, and an empty mask
    # would cover every path.
    if path.rstrip("/"):
        found[kind].append(path.rstrip("/"))
binds, pins, masks = found["bind"], set(found["pin"]), found["mask"]
if not binds or not masks:
    sys.exit("mask-sync: the agent profile printed no binds or no masks")


def covered(path, roots):
    return any(path == r or path.startswith(r + "/") for r in roots)


policy = json.load(open(f"{root}/.agents/guardrails/sensitive-paths.json"))
settings = json.load(open(f"{root}/.claude/settings.json"))
status = 0
machinery = [p for p in policy["machinery"] if p.startswith("~/dotfiles/")]
if not machinery:
    sys.exit("machinery-ro-sync: sensitive-paths.json lists no ~/dotfiles machinery paths")
for path in machinery:
    if home + path[1:] not in pins:
        print(f"machinery-ro drift: {path} is policy-protected but not an RO_LAST pin in the agent profile", file=sys.stderr)
        status = 1
want = [home + c[1:] for c in policy["credentials"]]
for rule in settings.get("sandbox", {}).get("filesystem", {}).get("denyRead", []):
    if rule.startswith("~/"):
        path = home + rule[1:]
        want += sorted(glob.glob(path)) if "*" in path else [path]
for path in want:
    if covered(path, binds) and not covered(path, masks):
        print(f"mask drift: {path.replace(home, '~', 1)} is hidden from Claude's Bash but bound into Pi's; add it to MASK in machinery-ro.profile", file=sys.stderr)
        status = 1
sys.exit(status)
endef
export MASK_SYNC_PY

# Every skill's frontmatter must load as YAML with string values. The failure
# this catches is silent and per-file: pi parses strictly, so one unquoted
# `description: Use for X: y` drops THAT skill from routing with no error
# anywhere. Asserts the values LOAD as strings rather than grepping for quote
# characters, so any spelling that is genuinely valid passes and one that merely
# looks valid does not.
define SKILL_FRONTMATTER_PY
import glob, os, sys
import yaml
status = 0
# Enumerate DIRECTORIES, not SKILL.md files: globbing the file makes a skill
# whose SKILL.md is missing or misnamed invisible, which is precisely the
# silently-dropped-from-routing failure this check exists to catch.
# synced/ is an ignored cache of externally managed skills, not a skill itself.
dirs = sorted(d for d in glob.glob(".agents/skills/*") if os.path.isdir(d) and os.path.basename(d) != "synced")
if not dirs:
    print("skill-frontmatter: no skill directories found -- wrong directory?", file=sys.stderr)
    sys.exit(1)
files = []
for d in dirs:
    f = os.path.join(d, "SKILL.md")
    if os.path.isfile(f):
        files.append(f)
    else:
        print("skill-frontmatter: %s: no SKILL.md (the skill cannot load)" % d, file=sys.stderr)
        status = 1
for f in files:
    text = open(f, encoding="utf-8").read()
    if not text.startswith("---\n"):
        print("skill-frontmatter: %s: no frontmatter block" % f, file=sys.stderr)
        status = 1
        continue
    # A block that is never closed makes split() hand back the whole file, which
    # then parses as YAML and passes. Require the closing delimiter.
    if len(text.split("---\n", 2)) < 3:
        print("skill-frontmatter: %s: frontmatter block is not closed" % f, file=sys.stderr)
        status = 1
        continue
    try:
        data = yaml.safe_load(text.split("---\n", 2)[1])
    except yaml.YAMLError as e:
        print("skill-frontmatter: %s: not valid YAML (%s)" % (f, str(e).splitlines()[0]), file=sys.stderr)
        status = 1
        continue
    if not isinstance(data, dict):
        print("skill-frontmatter: %s: frontmatter is not a mapping" % f, file=sys.stderr)
        status = 1
        continue
    for key in ("name", "description"):
        if key not in data:
            print("skill-frontmatter: %s: missing %s" % (f, key), file=sys.stderr)
            status = 1
        elif not isinstance(data[key], str):
            print("skill-frontmatter: %s: %s loaded as %s, not a string -- quote it"
                  % (f, key, type(data[key]).__name__), file=sys.stderr)
            status = 1
    if data.get("name") != os.path.basename(os.path.dirname(f)):
        print("skill-frontmatter: %s: name does not match the directory" % f, file=sys.stderr)
        status = 1
    if len(str(data.get("description", ""))) > 1024:
        print("skill-frontmatter: %s: description over 1024 characters" % f, file=sys.stderr)
        status = 1
sys.exit(status)
endef
export SKILL_FRONTMATTER_PY

check-skill-frontmatter:
	@python3 -c "$$SKILL_FRONTMATTER_PY"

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
