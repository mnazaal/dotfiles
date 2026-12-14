#!/usr/bin/env python3
"""Deploy agy's settings.json: tracked keys win, agy's own stay, denies derived.

agy writes its sign-in (`gcp`), `trustedWorkspaces`, `/model` and `/config`
picks, and the "always allow" grants in `permissions.allow` into this file, so
it cannot be a stow link. `make link` runs this instead. The result is the
previous copy overlaid with every tracked key. Within `permissions`, `allow`
keeps agy's grants alongside the tracked ones, while `ask` and `deny` are
rebuilt from the repository alone, so a rule saved through agy's UI lasts only
until the next `make link`. `deny` is the tracked list plus rules generated
from the shared policy:

  credentials -> read_file(<path>)   (a read deny also blocks writes)
  machinery   -> write_file(<path>)

That is agy's native second layer, the role Claude's Read()/Edit() denies
play. It is generated, not hand-copied, so it cannot drift from
sensitive-paths.json the way a duplicated list does. Each path is written as
given, as its resolved target when that differs, and as its ~/.gemini spelling
when it lies under the directories ~/.gemini and ~/.gemini/config link to:
agy and its rules name files by those spellings.

Usage: deploy-agy-settings.py TRACKED SENSITIVE_PATHS DEPLOYED
"""
import json
import os
import sys

tracked_path, policy_path, deployed = sys.argv[1:4]
with open(tracked_path) as f:
    tracked = json.load(f)
with open(policy_path) as f:
    policy = json.load(f)

old = {}
if os.path.isfile(deployed) and not os.path.islink(deployed):
    with open(deployed) as f:
        old = json.load(f)


HOME = os.path.expanduser("~")
# Longest first: config/ lives inside the state directory's link.
ALIASES = [
    (os.path.join(HOME, ".config/antigravity"), os.path.join(HOME, ".gemini/config")),
    (os.path.join(HOME, ".local/state/gemini"), os.path.join(HOME, ".gemini")),
]


def spellings(path: str) -> list[str]:
    path = os.path.expanduser(path)
    out = [path]
    if os.path.exists(path) and os.path.realpath(path) != path:
        out.append(os.path.realpath(path))
    for real, alias in ALIASES:
        if path == real or path.startswith(real + "/"):
            out.append(alias + path[len(real):])
            break
    return out


generated = [f"read_file({p})" for c in policy["credentials"] for p in spellings(c)]
generated += [f"write_file({p})" for m in policy["machinery"] for p in spellings(m)]

old_perms = old.get("permissions", {})
new_perms = tracked.get("permissions", {})


def union(*lists: list[str]) -> list[str]:
    return list(dict.fromkeys(x for xs in lists for x in xs))


merged = {**old, **tracked}
merged["permissions"] = {
    # Grants are agy's record of what the user approved; keep them.
    "allow": union(new_perms.get("allow", []), old_perms.get("allow", [])),
    "ask": union(new_perms.get("ask", [])),
    # Rebuilt every time, so a path removed from the policy leaves here too.
    "deny": union(new_perms.get("deny", []), generated),
}
os.makedirs(os.path.dirname(deployed), exist_ok=True)
tmp = deployed + ".tmp"
with open(tmp, "w") as f:
    json.dump(merged, f, indent=2)
    f.write("\n")
os.replace(tmp, deployed)  # also replaces a stray link with a real file
