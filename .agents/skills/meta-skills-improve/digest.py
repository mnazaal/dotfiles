#!/usr/bin/env python3
"""Weekly digest of agent sessions for the skill review.

Reads the last N days of main-session transcripts, Claude Code's and pi's, and prints, per session and
in order, only what a skill review needs: the messages the user typed (cut to
300 characters), interrupts, and the tool errors a guard, hook or skill gate
raised. Everything else (tool output, file contents, the agent's own text) is
left out, which takes a week from ~550 MB of transcript to a few hundred KB.

Usage:
    digest.py [--days N] [transcript-dir ...]
    # default: 7 days, ~/.claude/projects and ~/.config/pi/agent/sessions

Kept in a file rather than in SKILL.md prose for the reason audit.sh gives:
skill text can arrive compressed, and a compressed command is unrunnable.
"""
import argparse
import json
import os
import re
import sys
import time

# Same filters as audit.sh section 7: the harness injects its own text through
# the user channel, and a `!`-run command pastes its output back as a "prompt".
INJECTED = ("<command-message>", "<command-name>", "<system-reminder>",
            "<local-command-stdout>", "Base directory for this skill:",
            "Caveat: The messages below were generated", "<task-notification>")
PASTED_OUTPUT_PREFIXES = ("❯", "$ ", "# ")
# A tool error matters to a skill review when a guard or gate raised it; an
# ordinary failed probe (file not found, test failed) is how work gets done.
GUARD = re.compile(r"hook|guard|denied|refus|skill gate|not allowed|blocked",
                   re.I)
PASTE = re.compile(r"<pasted_content[^>]*>.*?</pasted_content[^>]*>", re.S)
CUT = 300


def one_line(text, n=CUT):
    text = " ".join(PASTE.sub("[pasted]", text).split())
    return text if len(text) <= n else text[:n] + " …"


def pi_record(r, events, skills):
    """One pi record: {"type": "message", "message": {"role": ..., ...}}."""
    m = r.get("message") or {}
    role = m.get("role")
    blocks = [b for b in m.get("content") or [] if isinstance(b, dict)] \
        if isinstance(m.get("content"), list) else []
    if role == "user":
        for b in blocks:
            t = (b.get("text") or "").strip()
            if t.startswith('<skill name="'):
                skills.append(t.split('"')[1])
            elif t and not any(x in t for x in INJECTED) \
                    and not t.startswith(PASTED_OUTPUT_PREFIXES):
                events.append("  USER: " + one_line(t))
    elif role == "toolResult" and m.get("isError"):
        # A failed pi bash call carries its whole output; a guard's refusal is
        # its first line, so match only that.
        c = " ".join(b.get("text") or "" for b in blocks).strip()
        if GUARD.search(c.split("\n", 1)[0]):
            events.append("  REFUSED: " + one_line(c, 200))
    elif role == "assistant" and m.get("stopReason") == "aborted":
        events.append("  INTERRUPT")


def session_events(path):
    events, skills = [], []
    for line in open(path, encoding="utf-8", errors="replace"):
        if '"user"' not in line and '"message"' not in line:
            continue
        try:
            r = json.loads(line)
        except ValueError:
            continue
        if r.get("type") == "message":
            pi_record(r, events, skills)
            continue
        if r.get("type") != "user":
            continue
        content = (r.get("message") or {}).get("content")
        blocks = [{"type": "text", "text": content}] if isinstance(content, str) \
            else content if isinstance(content, list) else []
        for b in blocks:
            if not isinstance(b, dict):
                continue
            if b.get("type") == "text" and "toolUseResult" not in r:
                t = (b.get("text") or "").strip()
                if t.startswith("Base directory for this skill:"):
                    skills.append(t.split("/skills/")[-1].split()[0].strip("/"))
                elif t.startswith("[Request interrupted"):
                    events.append("  INTERRUPT")
                elif t and not any(m in t for m in INJECTED) \
                        and not t.startswith(PASTED_OUTPUT_PREFIXES):
                    events.append("  USER: " + one_line(t))
            elif b.get("type") == "tool_result" and b.get("is_error"):
                c = b.get("content")
                c = c if isinstance(c, str) else json.dumps(c)
                if GUARD.search(c):
                    events.append("  REFUSED: " + one_line(c, 200))
    return skills, events


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--days", type=float, default=7)
    ap.add_argument("roots", nargs="*", default=[
        os.path.expanduser("~/.claude/projects"),
        os.path.expanduser("~/.config/pi/agent/sessions")])
    a = ap.parse_args()
    since = time.time() - a.days * 86400
    files = sorted(
        (os.path.getmtime(p), p)
        for root in a.roots for d, _, fs in os.walk(root) for f in fs
        if f.endswith(".jsonl")
        # Subagent transcripts: Claude's under subagents/, pi's under run-N/.
        and "/subagents/" not in (p := os.path.join(d, f))
        and "/subagent-artifacts/" not in p
        and not re.search(r"/run-\d+/", p)
        and os.path.getmtime(p) >= since)
    print(f"# Skill-review digest: {len(files)} sessions, last {a.days:g} days,"
          f" {', '.join(a.roots)}")
    print("USER = a message you typed (cut to 300 chars), INTERRUPT = you"
          " stopped the agent, REFUSED = a guard, hook or gate error.")
    shown = 0
    for mtime, path in files:
        skills, events = session_events(path)
        # A session with one prompt and no refusal or interrupt carries no
        # correction to learn from.
        if sum(e.startswith("  USER") for e in events) < 2 and not any(
                e.startswith(("  REFUSED", "  INTERRUPT")) for e in events):
            continue
        shown += 1
        print(f"\n## {time.strftime('%Y-%m-%d', time.localtime(mtime))}"
              f" {os.path.basename(os.path.dirname(path))}"
              # pi names files <timestamp>_<id>; Claude names them <id>.
              f" {os.path.basename(path).split('_', 1)[-1][:8]}")
        if skills:
            print("skills: " + ", ".join(dict.fromkeys(skills)))
        print("\n".join(events))
    print(f"\n# {shown} of {len(files)} sessions shown; the rest had a single"
          " prompt and no refusal or interrupt.")


if __name__ == "__main__":
    sys.exit(main())
