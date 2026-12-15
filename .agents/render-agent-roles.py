#!/usr/bin/env python3
"""Render each role file into the agent files Claude Code, pi and agy read.

A file in .agents/roles is the only source for its role. Its frontmatter holds
the shared keys (name, description) and keys prefixed `claude.`, `pi.` or `agy.` that
only that harness gets, with the prefix stripped; the body is shared. A harness
gets the role only if the role has a key with its prefix (`build` has no `pi.`
key, so pi gets no `build` agent). The output directories are gitignored and
rebuilt whole on every run, so a rendered file cannot drift from its source.
`make link` runs this before stow deploys the output.
"""
from __future__ import annotations  # `str | None` on Python 3.9 hosts (Triton)

from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ROLES = ROOT / ".agents/roles"
OUTPUT = {
    "claude": ROOT / ".claude/agents",
    "pi": ROOT / ".config/pi/agent/agents",
    "agy": ROOT / ".config/antigravity/agents",
}


def render(text: str, harness: str) -> str | None:
    _, head, body = text.split("---\n", 2)
    keys, own = [], False
    for line in head.splitlines():
        prefix, dot, rest = line.split(":", 1)[0].partition(".")
        if not dot:
            keys.append(line)
        elif prefix == harness:
            keys.append(line.removeprefix(f"{harness}."))
            own = True
    return "---\n" + "\n".join(keys) + "\n---\n" + body if own else None


def main() -> None:
    for harness, out in OUTPUT.items():
        out.mkdir(parents=True, exist_ok=True)
        for old in out.glob("*.md"):
            old.unlink()
        for role in sorted(ROLES.glob("*.md")):
            text = render(role.read_text(), harness)
            if text is not None:
                (out / role.name).write_text(text)


if __name__ == "__main__":
    main()
