#!/usr/bin/env python3
"""Set up the fake home that moat mounts as $HOME for agents on the cluster.

moat (.config/moat/moat-config.yaml) mounts FAKE at the user's home path and
~/dotfiles read-only inside it, so a link in FAKE with the same text as the
real home's stow link resolves to the same dotfiles file inside the container.
The container has no stow, so this mirrors those links from the real home
instead of running stow there. On the host the mirrored links dangle; that is
expected, they are written for the container's view.

It also writes:
  - FAKE/.claude/settings.json: the tracked settings with the bwrap sandbox
    off (bwrap is not in the moat image, and Claude refuses to start while the
    sandbox is enabled with failIfUnavailable; moat's mounts are the boundary),
    and acceptEdits with every tool allowed instead of bypassPermissions, so
    the guardrails' "ask" reaches a prompt.
  - FAKE/.config/pi/agent/settings.json: the tracked settings without
    shellPath, whose pi-bash wraps every command in bwrap.
  - FAKE/.config/pi/agent/mcp.json: the tracked MCP config without servers
    whose key comes from a shell command (`!pass show ...`). The container has
    no password store, and the key stays in it rather than being copied to
    shared cluster storage.
  - FAKE/.local/bin/gomi: a copy of the host's gomi, which `rm` is an alias
    for, and FAKE/.zshrc: the line that defines that alias for Claude Code.
  - FAKE/.agents/skills/<name>: links to the site's shared skills, and
    FAKE/.claude/rules/triton-rules.md: the site's agent rules, for Claude.

Usage: deploy-moat-home.py DOTFILES HOME FAKE [SITE_SKILLS]
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile

EXTRA_LINKS = (".claude/skills",)  # links `make link` makes outside stow
GENERATED = {".config/pi/agent/mcp.json"}  # stow links written as cluster copies instead
CLAUDE_ALLOW = ["Bash", "Read", "Edit", "Write", "NotebookEdit", "WebFetch", "WebSearch", "Agent", "Skill"]


def parent_ready(fake, dst):
    """Create dst's parent directories; refuse if any of them is a link.

    The fake home is writable from inside the container, and an earlier run
    links whole site-skill directories, so a parent can be a link out of FAKE.
    Writing through it would put files outside the fake home.
    """
    rel = os.path.relpath(os.path.dirname(dst), fake)
    path = fake
    for part in ([] if rel == "." else rel.split(os.sep)):
        path = os.path.join(path, part)
        if os.path.islink(path) or (os.path.lexists(path) and not os.path.isdir(path)):
            print(f"moat-home: {path} is a link or a file; nothing written below it", file=sys.stderr)
            return False
        if not os.path.lexists(path):
            os.mkdir(path)
    return True


MANIFEST = ".local/state/moat-home/links"  # the links the last run left, one path per line


def mirror_links(dotfiles, home, fake):
    """Give FAKE the link the real home has, for each file stow linked.

    Links the previous run made and this one did not are removed, with any
    directory that leaves empty: a file or a whole directory deleted from the
    repository would otherwise leave a dangling twin.
    """
    real_dotfiles = os.path.realpath(dotfiles)
    made, ours = 0, set()
    for root, dirs, files in os.walk(dotfiles):
        dirs[:] = [d for d in dirs if d != ".git"]
        # A link to a directory is listed in dirs, and stow links it as a file.
        names = files + [d for d in dirs if os.path.islink(os.path.join(root, d))]
        for name in names:
            rel = os.path.relpath(os.path.join(root, name), dotfiles)
            if rel not in GENERATED:
                made += mirror_one(rel, home, fake, real_dotfiles, ours)
    for rel in EXTRA_LINKS:
        if os.path.islink(os.path.join(home, rel)):
            made += mirror_one(rel, home, fake, None, ours)
    manifest = os.path.join(fake, MANIFEST)
    old = set()
    if os.path.isfile(manifest) and not os.path.islink(manifest):
        with open(manifest) as f:
            old = {line.rstrip("\n") for line in f if line.strip()}
    for rel in sorted(old - ours):
        dst = os.path.normpath(os.path.join(fake, rel))
        if not dst.startswith(fake + os.sep) or not os.path.islink(dst) or not parent_ready(fake, dst):
            continue
        os.unlink(dst)
        parent = os.path.dirname(dst)
        while parent != fake and not os.listdir(parent):
            os.rmdir(parent)
            parent = os.path.dirname(parent)
    if parent_ready(fake, manifest):
        with open(manifest, "w") as f:
            f.writelines(rel + "\n" for rel in sorted(ours))
    return made


def mirror_one(rel, home, fake, real_dotfiles, ours):
    src = os.path.join(home, rel)
    if not os.path.islink(src):
        return 0
    if real_dotfiles is not None:
        want = os.path.join(real_dotfiles, rel)
        if os.path.realpath(src) != os.path.realpath(want):
            return 0  # not a stow link into this repository
    text = os.readlink(src)
    dst = os.path.join(fake, rel)
    if not parent_ready(fake, dst):
        return 0
    if os.path.islink(dst):
        if os.readlink(dst) == text:
            ours.add(rel)
            return 0
        os.unlink(dst)
    elif os.path.lexists(dst):
        print(f"moat-home: {dst} exists and is not a link; left as is", file=sys.stderr)
        return 0
    os.symlink(text, dst)
    ours.add(rel)
    return 1


def write_json(fake, path, data, mode):
    if not parent_ready(fake, path):
        sys.exit(f"moat-home: cannot write {path}")
    tmp = path + ".tmp"
    if os.path.lexists(tmp):
        os.unlink(tmp)
    # O_EXCL also refuses a link planted at tmp between the unlink and here.
    with os.fdopen(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as f:
        json.dump(data, f, indent=2)
        f.write("\n")
    os.chmod(tmp, mode)
    os.replace(tmp, path)


def claude_settings(dotfiles, fake):
    with open(os.path.join(dotfiles, ".claude/settings.json")) as f:
        settings = json.load(f)
    settings["sandbox"] = {"enabled": False}
    # bypassPermissions skips the prompt a hook's "ask" asks for (the docs list
    # no exception for hooks, and core.ts relies on that), so the cluster ask
    # list would run unasked. acceptEdits with every tool allowed keeps the
    # same flow, and a hook's "ask" still forces a prompt there.
    perms = settings.setdefault("permissions", {})
    perms["defaultMode"] = "acceptEdits"
    perms["allow"] = list(dict.fromkeys(perms.get("allow", []) + CLAUDE_ALLOW))
    settings.pop("skipDangerousModePermissionPrompt", None)
    write_json(fake, os.path.join(fake, ".claude/settings.json"), settings, 0o444)


def pi_settings(dotfiles, fake):
    with open(os.path.join(dotfiles, ".config/pi/agent/settings.json")) as f:
        settings = json.load(f)
    settings.pop("shellPath", None)
    deployed = os.path.join(fake, ".config/pi/agent/settings.json")
    if not parent_ready(fake, deployed):
        sys.exit(f"moat-home: cannot write {deployed}")
    # deploy-pi-settings.py keeps the keys pi writes itself; reuse it.
    with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as tmp:
        json.dump(settings, tmp)
    try:
        subprocess.run(
            [sys.executable, os.path.join(dotfiles, ".agents/deploy-pi-settings.py"),
             tmp.name, deployed],
            check=True,
        )
    finally:
        os.unlink(tmp.name)


def shell_secret(value):
    """Whether a server entry reads a value from a shell command (`!cmd`)."""
    if isinstance(value, str):
        return value.startswith("!")
    if isinstance(value, dict):
        return any(shell_secret(v) for v in value.values())
    if isinstance(value, list):
        return any(shell_secret(v) for v in value)
    return False


def pi_mcp(dotfiles, fake):
    with open(os.path.join(dotfiles, ".config/pi/agent/mcp.json")) as f:
        config = json.load(f)
    servers = config.get("mcpServers", {})
    for name in [n for n, s in servers.items() if shell_secret(s)]:
        del servers[name]
        print(f"moat-home: pi MCP server {name} left out (its key comes from a shell command)", file=sys.stderr)
    write_json(fake, os.path.join(fake, ".config/pi/agent/mcp.json"), config, 0o444)


ZSHRC_TRASH_LINE = '[[ -r "$HOME/.config/zsh/rm-trash.zsh" ]] && source "$HOME/.config/zsh/rm-trash.zsh"'


def trash_tool(fake):
    try:
        _trash_tool(fake)
    except OSError as e:
        # The fake home is the agents' to write: a file they changed must not
        # stop `make link` before the site skills are linked.
        print(f"moat-home: rm-trash setup skipped: {e}", file=sys.stderr)


def _trash_tool(fake):
    """Give the container the `rm=gomi` alias: gomi in .local/bin, and .zshrc.

    The container's PATH names the home's .local/bin. gomi is a copy because
    the real home is not mounted in moat, so a link to the host binary would
    dangle there. FAKE/.zshrc is not a stow file, so it is not mirrored; it gets
    a line sourcing rm-trash.zsh, because Claude Code's zsh snapshot reads
    ~/.zshrc and not $ZDOTDIR's (its bash snapshot reads .bashrc, a stow file
    that already sources it). Nothing here empties the agents' trash: run
    `gomi --prune=14d -f` inside moat now and then.
    """
    src = shutil.which("gomi")
    if src is None:
        print("moat-home: gomi is not on PATH; `rm` inside moat deletes for real", file=sys.stderr)
        return
    dst = os.path.join(fake, ".local/bin/gomi")
    tmp = dst + ".tmp"
    if not parent_ready(fake, dst):
        return
    for path in (dst, tmp):
        if os.path.isdir(path) and not os.path.islink(path):
            print(f"moat-home: {path} is a directory; gomi not copied", file=sys.stderr)
            return
    if os.path.lexists(tmp):
        os.unlink(tmp)
    # O_EXCL refuses a link planted at tmp between the unlink and here.
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o700)
    with open(src, "rb") as s, os.fdopen(fd, "wb") as d:
        shutil.copyfileobj(s, d)
        os.fchmod(d.fileno(), 0o755)
    os.replace(tmp, dst)

    rc = os.path.join(fake, ".zshrc")
    if os.path.islink(rc) or (os.path.lexists(rc) and not os.path.isfile(rc)):
        print(f"moat-home: {rc} is a link or not a file; add the rm-trash line by hand", file=sys.stderr)
        return
    # Bytes, not text: the agents can write anything into this file, and a
    # decode error would stop `make link` before the site skills are linked.
    line = ZSHRC_TRASH_LINE.encode()
    fd = os.open(rc, os.O_RDWR | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "r+b") as f:
        if os.fstat(f.fileno()).st_size > 1 << 20:
            print(f"moat-home: {rc} is over 1 MiB; add the rm-trash line by hand", file=sys.stderr)
            return
        content = f.read()
        if line in content.splitlines():
            return
        # A last line without its newline would swallow ours.
        f.write((b"\n" if content and not content.endswith(b"\n") else b"") + line + b"\n")


def prune_site_skills(site, dotfiles, fake):
    """Drop site-skill links whose skill is gone or now has a copy of ours.

    Runs before the mirror: a link left over from before the user copied a site
    skill into the dotfiles would otherwise sit where that copy's files go.
    """
    skills = os.path.join(fake, ".agents/skills")
    if not site or not os.path.isdir(skills) or not parent_ready(fake, os.path.join(skills, "x")):
        return
    ours = os.path.join(dotfiles, ".agents/skills")
    for name in os.listdir(skills):
        dst = os.path.join(skills, name)
        if not os.path.islink(dst) or not os.readlink(dst).startswith(site.rstrip("/") + "/"):
            continue
        if os.path.lexists(os.path.join(ours, name)) or not os.path.exists(dst):
            os.unlink(dst)


def site_skills(site, dotfiles, fake):
    if not site or not os.path.isdir(site):
        return
    ours = os.path.join(dotfiles, ".agents/skills")
    skills = os.path.join(fake, ".agents/skills")
    for name in sorted(os.listdir(site)):
        src = os.path.join(site, name)
        if not os.path.isfile(os.path.join(src, "SKILL.md")):
            continue
        if os.path.lexists(os.path.join(ours, name)):
            print(f"moat-home: site skill {name} shadowed by ours; skipped", file=sys.stderr)
            continue
        link(fake, src, os.path.join(skills, name))
    rules = os.path.join(site, "triton-rules.md")
    if os.path.isfile(rules):
        link(fake, rules, os.path.join(fake, ".claude/rules/triton-rules.md"))


def link(fake, src, dst):
    if not parent_ready(fake, dst):
        return
    if os.path.islink(dst):
        if os.readlink(dst) == src:
            return
        os.unlink(dst)
    elif os.path.lexists(dst):
        print(f"moat-home: {dst} exists and is not a link; left as is", file=sys.stderr)
        return
    os.symlink(src, dst)


def main():
    if len(sys.argv) not in (4, 5):
        sys.exit(__doc__.strip().splitlines()[-1])
    dotfiles, home, fake = (os.path.abspath(p) for p in sys.argv[1:4])
    site = sys.argv[4] if len(sys.argv) == 5 else None
    if os.path.realpath(dotfiles) != os.path.realpath(os.path.join(home, "dotfiles")):
        sys.exit(f"moat-home: {dotfiles} is not HOME/dotfiles, the path moat mounts")
    os.makedirs(fake, exist_ok=True)
    # Login tokens for claude and pi end up here.
    os.chmod(fake, 0o700)
    # The mount point for the read-only dotfiles bind inside the fake home.
    # Apptainer may not create one inside a directory bound from the host.
    if not os.path.lexists(os.path.join(fake, "dotfiles")):
        os.mkdir(os.path.join(fake, "dotfiles"))
    prune_site_skills(site, dotfiles, fake)
    made = mirror_links(dotfiles, home, fake)
    claude_settings(dotfiles, fake)
    pi_settings(dotfiles, fake)
    pi_mcp(dotfiles, fake)
    trash_tool(fake)
    site_skills(site, dotfiles, fake)
    print(f"moat-home: {fake} ready ({made} links updated)")


if __name__ == "__main__":
    main()
