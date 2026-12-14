---
trigger: always_on
---

# Antigravity CLI specifics

The shared rules in `AGENTS.md` are written tool-agnostically. Map them onto
agy as follows:

- **Shell** — `run_command`. Every command runs under `sandbox -p agent`: a
  guardrail hook rewrites it before it runs, and the tool result says so. That
  notice is expected; do not retry the command to avoid it. The sandbox hides
  everything under `$HOME` except the current repository (read-write) and the
  profile's read-only binds. `cd` and exported variables do not persist
  between calls.
- **Files** — `read_file`, `edit_file`, `write_file`. Use absolute paths.
- **Scripts and scratch files** — `run_workflow` is refused: it runs Python
  outside the sandbox. Put scratch files under `~/.cache/agy/`, not the
  conversation scratch directory, which `run_command` cannot see.
- **Skills** — load a skill by reading `~/.agents/skills/<name>/SKILL.md` with
  `read_file`. The guardrail hook counts that read as the skill being loaded;
  a skill gate that blocks a call names the skill to read before retrying.
- **Subagents** — `invoke_subagent`, with the agents in
  `~/.gemini/config/agents/`. Delegation is gated on `agent-orchestration`.
- **Git** — commits land only on `agy/*` branches; the shared git hooks refuse
  others. Create one before committing.
