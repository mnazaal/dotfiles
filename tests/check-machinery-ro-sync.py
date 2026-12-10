"""Machinery paths must be RO_LAST pins, and Claude-hidden paths masks, in the agent sandbox profile."""
import glob, json, os, subprocess, sys

root = sys.argv[1]
home = os.path.expanduser("~")
dump = r'''
H=$HOME
declare -A _loaded
use() {
	[ -z "${_loaded[$1]:-}" ] || return 0
	_loaded[$1]=1
	. "$PROFILE_DIR/$1.profile"
}
RO=() RW=() RO_LAST=() MASK=() MASK_PREPARE=() SANDBOX_ENV=()
use agent
printf 'bind\t%s\n' "${RO[@]}" "${RW[@]}" "${RO_LAST[@]}"
printf 'pin\t%s\n' "${RO_LAST[@]}"
printf 'mask\t%s\n' "${MASK[@]}" "${MASK_PREPARE[@]}"
'''
out = subprocess.run(["bash", "-c", dump], env={**os.environ, "PROFILE_DIR": f"{root}/.config/sandbox"},
                     capture_output=True, text=True)
if out.returncode:
    sys.exit(f"mask-sync: loading the agent profile failed: {out.stderr.strip()}")
found = {"bind": [], "pin": [], "mask": []}
for line in out.stdout.splitlines():
    kind, _, path = line.partition("\t")
    # An empty array prints one empty line; an empty mask would cover everything.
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
