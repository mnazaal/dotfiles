"""Refuse `make clean` when the live crontab is not the tracked one, so hand-added jobs survive."""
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
