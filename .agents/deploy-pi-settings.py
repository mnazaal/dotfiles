#!/usr/bin/env python3
"""Deploy pi's settings.json as a writable copy: tracked keys win, pi's own stay.

pi writes lastChangelogVersion, extensionChangelogVersions and deviceId into
its settings file. Stowed as a link, those writes landed in the tracked file
and left the tree dirty after every upgrade. `make link` runs this instead.
The copy is the tracked file plus those three keys carried over from the
previous copy; anything else pi wrote there (say a /model pick) is reset on
the next `make link`, so change settings in the repository.

Usage: deploy-pi-settings.py TRACKED DEPLOYED
"""
import json
import os
import sys

PI_OWNED = ("lastChangelogVersion", "extensionChangelogVersions", "deviceId")

tracked_path, deployed = sys.argv[1], sys.argv[2]
with open(tracked_path) as f:
    settings = json.load(f)
merged = {}
if os.path.isfile(deployed) and not os.path.islink(deployed):
    with open(deployed) as f:
        old = json.load(f)
    merged = {k: old[k] for k in PI_OWNED if k in old}
merged.update(settings)
os.makedirs(os.path.dirname(deployed), exist_ok=True)
tmp = deployed + ".tmp"
with open(tmp, "w") as f:
    json.dump(merged, f, indent=2)
    f.write("\n")
os.replace(tmp, deployed)  # also replaces the old stow link with a real file
