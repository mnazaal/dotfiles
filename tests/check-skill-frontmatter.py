"""Every skill's frontmatter must load as YAML with string name/description: pi drops a bad one silently."""
import glob, os, sys
import yaml

status = 0
# Directories, not SKILL.md globs, so a missing SKILL.md is reported. synced/ is a cache.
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
    # Unclosed, split() returns the whole file, which may parse as YAML.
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
