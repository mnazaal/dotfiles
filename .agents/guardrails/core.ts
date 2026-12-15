/**
 * Guardrail core — the single implementation of the agent bash/path guards.
 *
 * Consumed at runtime by all agent harnesses:
 *   - Claude : .claude/hooks/guardrails.ts          (bun CLI PreToolUse hook)
 *   - pi     : .config/pi/agent/extensions/guardrails.ts
 *
 * Data lives in sibling JSON files (sensitive-paths.json, dangerous-commands.json);
 * this file owns the LOGIC. No third-party deps — only node/bun builtins — so it
 * loads identically in every harness runtime. Command parsing is plain string
 * parsing: quote/segment/wrapper aware, recurses into `sh -c`.
 *
 * Entry point: createGuardrails(agent).evaluate(toolEvent, loadedSkills?) -> Decision.
 */
import { readFileSync, readlinkSync, existsSync, statSync, mkdirSync, writeFileSync, realpathSync } from "node:fs";
import { resolve, dirname, join } from "node:path";
import { homedir } from "node:os";
import { fileURLToPath } from "node:url";

const HOME = homedir();

/**
 * `inSandbox`: the kernel already pins machinery read-only, so denying it in
 * bash would block the reads sensitive-paths.json explicitly allows ("blocked
 * for write/bash but allowed for normal read tools") while adding no
 * protection. The Claude adapter passes it when it reads an enabled native
 * sandbox from the machinery-pinned settings.json. Deliberately not an
 * environment variable: an agent can set one of those.
 */
/**
 * `inContainer`: the guard runs inside an Apptainer container, which is how
 * agents run on the cluster under moat. It applies `severity_in_container` from
 * dangerous-commands.json on top of `severity`. Defaults to whether
 * APPTAINER_CONTAINER is set. Unlike `inSandbox`, an environment variable is
 * safe here: the variable only makes the guard ask MORE, and the guard reads
 * the harness's own environment, which a command the agent runs cannot change.
 */
/**
 * `trashRm`: a bare `rm` typed at the top level of a command moves files to the
 * trash, because inside the moat container rm-trash.zsh (sourced by the fake
 * home's .zshrc and by .bashrc, which Claude's shell snapshots read) and pi's
 * shellCommandPrefix alias it to gomi. Defaults to: in the container and gomi
 * on PATH. On the host agents get no alias; their sandbox hides the trash. It
 * only makes the guard ask LESS for a delete the trash can undo; `\rm`,
 * `/bin/rm` and every nested or wrapped rm still count as real.
 */
export type GuardOptions = { inSandbox?: boolean; inContainer?: boolean; trashRm?: boolean };

/** A segment whose command word is a bare `rm`, with nothing before it. */
const TYPED_RM = /^\s*rm(?:\s|$)/;
/**
 * Words that keep a line out of the trash rule: a newline or heredoc (a body, a
 * `\` continuation, a second command line), and anything that changes what `rm`
 * or `gomi` resolves to: an alias or option change, a function definition
 * (`gomi() { /bin/rm "$@"; }`), `hash`, or a PATH, HOME or XDG_* assignment
 * (which picks another gomi or another trash).
 */
const UNTRUSTED_FOR_TRASH =
  /\n|<<|\(\s*\)|\b(?:alias|unalias|expand_aliases|setopt|unsetopt|disable|enable|function|hash|builtin|chdir|pushd|popd)\b|\b(?:PATH|HOME|XDG_[A-Z_]+)\+?=/;
/** `cd PLAINPATH && `, opening the line. */
const LEADING_CD = /^\s*cd\s+(?:~\/)?[A-Za-z0-9._\/][A-Za-z0-9._\/-]*\s*&&/;

/**
 * Whether the trash rule may judge this line. It stats rm's operands, so it has
 * to know rm's directory: either the line has no `cd`, or it opens with one to a
 * plain path and only `&&` follows. Anything else can leave rm somewhere other
 * than where the `cd` points: a subshell, a pipe, `&`, or a `cd` that failed
 * before a `;`.
 */
function trustedForTrash(cmd: string): boolean {
  if (UNTRUSTED_FOR_TRASH.test(cmd)) return false;
  const rest = cmd.replace(LEADING_CD, "");
  if (/(?<![\w.\/-])cd(?![\w.\/-])/.test(rest)) return false;
  // `2>&1` is a redirect, not a join.
  return rest === cmd || !/[;|&]/.test(rest.replace(/&&|\d?>&\d/g, " "));
}

/**
 * rm's arguments, as gomi reads them, are files and nothing else: operands,
 * `--`, and short flags from -f -i -d -v. Anything more is either recursive
 * (kept at its tier: a tree trashed across sandbox mounts is copied) or a
 * gomi option rm lacks (`--prune` empties the trash, `--config`, `-b`).
 */
function plainRmArgs(args: string[], cwd: string): boolean {
  let operands = false;
  for (const a of args) {
    if (a === "--" && !operands) { operands = true; continue; }
    if (!operands) {
      if (a.startsWith("-") && a !== "-" && !/^-[fidv]+$/.test(a)) return false;
    }
    // Only a plain file name. The shell rewrites anything else before gomi reads
    // it: `{--prune=0d,x}`, `$V`, `\--prune`, `~`, and a glob, which can match a
    // planted file named `--prune=0d` or a directory. A `)` or `>` touching the
    // name (`rm build>log`) would hide a directory from the check below.
    if (!/^[A-Za-z0-9._\/-][^*?[\](){}<>$`\\]*$/.test(a)) return false;
    // gomi's -r is a dummy: it trashes a directory, the whole tree, without it.
    if (!a.startsWith("-") || operands) {
      try { if (statSync(resolve(cwd, a)).isDirectory()) return false; } catch { /* absent: rm fails */ }
    }
  }
  return true;
}

export type Decision = { decision: "deny" | "ask" | "allow"; reason?: string };
export type Operation = "read" | "write" | "bash" | "fetch" | "unknown";
export type ToolEvent = {
  command?: string;
  paths?: string[];
  urls?: string[];
  tool?: string;
  cwd?: string;
  operation?: Operation;
};
export type GuardrailDecision = Decision & { skills?: string[] };

// --- shared JSON loading ----------------------------------------------------
// Prefer the policy beside this module, so a checkout's tests and adapters
// evaluate that checkout's JSON rather than the deployed one. Then the deployed
// copy, then the ~/dotfiles stow source. Everything under
// ~/.agents is a stow symlink into ~/dotfiles, so a harness that can reach one
// tree but not the other (fresh deploy, or a sandbox whose bind of ~/.agents was
// skipped because the path did not exist at launch) must still find its policy.
// Unreachable through BOTH, or malformed, is a launch/configuration failure —
// never an unprotected allow-all policy.
function loadJson(name: string): any {
  const candidates = [
    resolve(dirname(fileURLToPath(import.meta.url)), name),
    resolve(HOME, ".agents/guardrails", name),
    resolve(HOME, "dotfiles/.agents/guardrails", name),
  ];
  for (const path of candidates) {
    if (!existsSync(path)) continue;
    try {
      return JSON.parse(readFileSync(path, "utf8"));
    } catch (e) {
      throw new Error(`guardrails: failed to parse ${path}: ${e}`);
    }
  }
  throw new Error(`guardrails: missing ${name} (tried ${candidates.join(", ")})`);
}

/** Policy value for this agent: either one value shared by all, or a per-agent map. */
function perAgent(spec: unknown, agent: string): unknown {
  return spec && typeof spec === "object" ? (spec as Record<string, unknown>)[agent] : spec;
}

// --- stateless string helpers (no config dependency) ------------------------

/**
 * A segment plus the one thing the old string-only split threw away: whether a
 * single `|` joined it to the segment before. `curl … | sh` is only dangerous
 * because of that pipe -- both halves are ordinary commands on their own.
 */
type Segment = { text: string; pipedFromPrev: boolean };

/** Split on ; && || | & and newlines, respecting simple quotes. */
function splitSegmentsTagged(cmd: string): Segment[] {
  const out: Segment[] = [];
  let start = 0, inSQ = false, inDQ = false, piped = false;
  for (let i = 0; i <= cmd.length; i++) {
    const ch = cmd[i] ?? "";
    if (inSQ) { if (ch === "'") inSQ = false; continue; }
    if (inDQ) { if (ch === '"') inDQ = false; continue; }
    if (ch === "'") { inSQ = true; continue; }
    if (ch === '"') { inDQ = true; continue; }
    const two = (ch === "&" && cmd[i + 1] === "&") || (ch === "|" && cmd[i + 1] === "|");
    // `&` inside a redirection (`2>&1`, `&>f`) joins a file descriptor; only a
    // free-standing `&` backgrounds a command. Splitting on the former made
    // `2>&1 sudo id` a segment whose command was `1`, hiding everything after.
    const fdDup = ch === "&" && !two && (cmd[i - 1] === ">" || cmd[i - 1] === "<" || cmd[i + 1] === ">");
    if (!fdDup && (i === cmd.length || two || ch === "\n" || ch === ";" || ch === "&" || ch === "|")) {
      const seg = cmd.slice(start, i);
      if (seg.trim()) out.push({ text: seg, pipedFromPrev: piped });
      // A single `|` continues one pipeline; `||`, `&&`, `;`, `&` start a new one.
      piped = ch === "|" && !two;
      start = i + (two ? 2 : 1);
    }
  }
  return out;
}

/**
 * Bodies of command substitutions -- `$(…)` and backticks -- which the shell
 * runs as command lines in their own right.
 *
 * They never stand in command position, so the tokenizer saw ordinary
 * characters and `echo $(sudo id)` returned no verdict at all where the bare
 * form denies. Callers scan each body as a command line, which covers nesting
 * because a body containing another is scanned the same way.
 *
 * The text HOLDING the bodies is deliberately left untouched. An earlier
 * attempt replaced each body with a placeholder token to make the parent's
 * argument positions line up; that fixed two rules and broke five, because
 * every predicate asking "is this flag among the arguments" then saw one opaque
 * word. Scanning without rewriting has no such interaction.
 *
 * Single quotes suppress substitution, so a body inside them is literal text.
 * Double quotes do not. `$((…))` is arithmetic, not a command.
 */
function shellRunBodies(cmd: string): string[] {
  const out: string[] = [];
  let inSQ = false, inDQ = false;
  for (let i = 0; i < cmd.length; i++) {
    const ch = cmd[i] ?? "";
    if (inSQ) { if (ch === "'") inSQ = false; continue; }
    if (ch === "\\") { i++; continue; }
    if (ch === "'") { if (!inDQ) inSQ = true; continue; }
    if (ch === '"') { inDQ = !inDQ; continue; }
    // `<(…)` and `>(…)` run their body too -- verified against bash, where
    // `cat <(echo X)` prints X. Same depth counting as `$(…)`.
    const opens = (ch === "$" && cmd[i + 1] === "(" && cmd[i + 2] !== "(") ||
      ((ch === "<" || ch === ">") && cmd[i + 1] === "(");
    if (opens) {
      // Depth counting respects quotes too: blind to them, `$(echo ')')` ended
      // at the quoted paren and the orphaned quote made the rest of the line
      // read as literal, hiding a second substitution behind it.
      let depth = 1, j = i + 2, bSQ = false, bDQ = false;
      for (; j < cmd.length; j++) {
        const c = cmd[j];
        if (bSQ) { if (c === "'") bSQ = false; continue; }
        if (c === "\\") { j++; continue; }
        if (c === "'") { if (!bDQ) bSQ = true; continue; }
        if (c === '"') { bDQ = !bDQ; continue; }
        if (bDQ) continue;
        if (c === "(") depth++;
        else if (c === ")" && --depth === 0) break;
      }
      out.push(cmd.slice(i + 2, j));
      i = j;
      continue;
    }
    if (ch === "`") {
      const close = cmd.indexOf("`", i + 1);
      if (close < 0) break;
      out.push(cmd.slice(i + 1, close));
      i = close;
      continue;
    }
  }
  return out.filter(b => b.trim());
}

/**
 * The operand of a here-string, with one level of quoting removed the way the
 * shell removes it -- `bash <<< 'sudo id'` otherwise tokenizes to the single
 * argument `sudo id` and matches no command.
 *
 * A here-string is a SCRIPT only when a shell receives it and has no script of
 * its own: with `-c` the operand is that script's stdin, and with a file
 * operand it is the file's stdin. Verified against bash -- `bash f.sh <<< 'echo
 * X'` prints only what f.sh prints. Options are not operands, so `bash -s`,
 * `bash -i` and `bash --norc` still read the script from stdin.
 */
function hereStringScript(seg: string, wrappers: Set<string>): string | undefined {
  const at = seg.indexOf("<<<");
  if (at < 0) return undefined;
  // Resolve the receiving command WITH the wrapper set: `env bash <<< …` and
  // `timeout 5 bash <<< …` run the operand exactly as `bash <<< …` does, and
  // an empty wrapper set reported the command as `env`, which is not a shell
  // runner -- a one-token rewrite of the case this rule exists to catch.
  const parsed = commandAndArgs(seg.slice(0, at), wrappers);
  if (!parsed) return undefined;
  // Options bash takes a value for; without this, `bash -O extglob <<< …` read
  // `extglob` as a script operand and stopped scanning.
  const VALUE_OPTS = new Set(["-O", "+O", "--rcfile", "--init-file"]);
  let hasScriptOperand = false;
  for (let i = 0; i < parsed.args.length; i++) {
    const a = parsed.args[i];
    // `-s` means the script comes from stdin; anything after it is a positional
    // parameter, not a file. Same for what follows `--`.
    if (a === "-s" || a === "--") break;
    if (isRedirection(a)) { if (isBareRedirectionOperator(a)) i++; continue; }
    if (VALUE_OPTS.has(a)) { i++; continue; }
    if (a.startsWith("-")) continue;
    hasScriptOperand = true;
    break;
  }
  if (hasScriptOperand) return undefined;
  // A here-string operand is ONE word. Running to the end of the segment
  // swallowed a trailing redirection, and the quote-strip then failed:
  // `bash <<< 'sudo id' > /dev/null` stopped matching anything.
  const rest = seg.slice(at + 3).replace(/^\s+/, "");
  let end = 0, quote = "";
  for (; end < rest.length; end++) {
    const c = rest[end];
    if (quote) { if (c === quote) quote = ""; continue; }
    if (c === "'" || c === '"') { quote = c; continue; }
    if (/\s/.test(c)) break;
  }
  const operand = rest.slice(0, end);
  const quoted = operand.length > 1 &&
    ((operand.startsWith("'") && operand.endsWith("'")) ||
     (operand.startsWith('"') && operand.endsWith('"')));
  const script = quoted ? operand.slice(1, -1) : operand;
  return script.trim() ? script : undefined;
}

function splitSegments(cmd: string): string[] {
  return splitSegmentsTagged(cmd).map(s => s.text);
}

/** Split into words on any char of `seps`, stripping quotes. */
function splitWords(s: string, seps: string): string[] {
  const out: string[] = [];
  let cur = "", inSQ = false, inDQ = false;
  for (const ch of s) {
    if (inSQ) { if (ch === "'") inSQ = false; else cur += ch; continue; }
    if (inDQ) { if (ch === '"') inDQ = false; else cur += ch; continue; }
    if (ch === "'") { inSQ = true; continue; }
    if (ch === '"') { inDQ = true; continue; }
    if (seps.includes(ch)) { if (cur) { out.push(cur); cur = ""; } }
    else cur += ch;
  }
  if (cur) out.push(cur);
  return out;
}

/** Tokenize one segment, stripping quotes. */
const tokenize = (seg: string): string[] => splitWords(seg, " \t");

/** Tokenize a whole command for path scanning (splits on separators too). */
const pathTokenize = (cmd: string): string[] => splitWords(cmd, " \t\n;|&");

function basename(word: string): string {
  const parts = word.split("/");
  return parts[parts.length - 1] || word;
}

function isAssignment(word: string): boolean {
  const eq = word.indexOf("=");
  if (eq <= 0) return false;
  return [...word.slice(0, eq)].every((c, i) =>
    (c >= "A" && c <= "Z") || (c >= "a" && c <= "z") || c === "_" || (i > 0 && c >= "0" && c <= "9"));
}

/**
 * Substitute variables this command set earlier in itself. Only simple literal
 * assignments are tracked, so `W="$TMPDIR/x"; rm -rf "$W"` can be judged on
 * what W holds rather than on the opaque token `$W` -- which fell to the ask
 * tier and prompted for every scratch cleanup written that way.
 *
 * An unknown name is left alone, which keeps the target opaque and therefore
 * keeps today's answer: this only ever makes a target MORE resolved, never less.
 * It cuts both ways on purpose -- `D=~/projects/foo; rm -rf "$D"` now resolves
 * to a repository root and is denied, where before it merely asked.
 */
function expandVars(word: string, vars: Map<string, string>): string {
  if (!word.includes("$") || vars.size === 0) return word;
  return word.replace(/\$\{([A-Za-z_][A-Za-z0-9_]*)\}|\$([A-Za-z_][A-Za-z0-9_]*)/g,
    (whole, braced, bare) => vars.get(braced ?? bare) ?? whole);
}

/**
 * A value worth remembering: a plain literal. Anything carrying a command
 * substitution, a subshell or a separator is not something this scanner can
 * evaluate, and guessing at it would be worse than leaving the token opaque.
 */
function isLiteralValue(value: string): boolean {
  return !/[`;&|]/.test(value) && !value.includes("$(");
}

function hasRmRecursiveForce(args: string[]): boolean {
  let r = false, f = false;
  for (const a of args) {
    if (a === "--recursive") r = true;
    if (a === "--force") f = true;
    if (a.startsWith("-") && !a.startsWith("--")) {
      if (a.includes("r") || a.includes("R")) r = true;
      if (a.includes("f")) f = true;
    }
  }
  return r && f;
}

function firstNonFlag(args: string[]): string {
  for (const a of args) { if (a === "--") continue; if (!a.startsWith("-")) return a; }
  return "";
}

function isWorldWritableMode(arg: string): boolean {
  if (!arg) return false;
  if (arg.length <= 4 && [...arg].every(c => "01234567".includes(c))) {
    return (parseInt(arg, 8) & 0o002) === 0o002;
  }
  for (const clause of arg.split(",")) {
    const match = clause.match(/^([ugoa]*)([+=-])([rwxXstugo]*)$/);
    if (!match) continue;
    const [, who, op, perms] = match;
    if (op === "-" || !perms.includes("w")) continue;
    if (who.includes("o") || who.includes("a")) return true;
  }
  return false;
}

function dashCArg(args: string[]): string | undefined {
  for (let i = 0; i < args.length; i++) {
    const a = args[i];
    if (a === "-c") return args[i + 1];
    // Bundled short flags: `sh -ec 'script'`, `bash -lc …`, `bash -cx …`. The
    // script is the NEXT argument, not the rest of the flag word -- reading it
    // as the latter turned `bash -cx 'sudo id'` into the script "x" and let the
    // real one through unexamined.
    if (/^-[A-Za-z]+$/.test(a) && a.includes("c")) return args[i + 1];
    if (a.startsWith("-c") && !a.startsWith("--") && a.length > 2) return a.slice(2);
  }
  return undefined;
}

function gitConfigKey(token: string): string {
  return token.split("=", 1)[0].trim().toLowerCase();
}

function skipEnvArgs(toks: string[], i: number): number {
  while (i < toks.length) {
    const a = toks[i];
    if (a === "--") return i + 1;
    // A short cluster ends in its one value option: -iS, -uFOO, -CDIR.
    const short = /^-[i0v]*([uCSa])(.*)$/.exec(a);
    if (short) {
      const attached = short[2] !== "";
      // -S carries a command line in one word; open it up so the walk reads it.
      if (short[1] === "S") toks.splice(i, attached ? 1 : 2, ...tokenize(attached ? short[2] : toks[i + 1] ?? ""));
      else i += attached ? 1 : 2;
      continue;
    }
    if (a.startsWith("--")) {
      // Long options take a unique abbreviation, and a value by `=` or in the next word.
      const eq = a.indexOf("=");
      const name = eq === -1 ? a : a.slice(0, eq);
      const value = eq === -1 ? undefined : a.slice(eq + 1);
      const spells = (option: string) => name.length > 2 && option.startsWith(name);
      if (spells("--split-string")) { toks.splice(i, value === undefined ? 2 : 1, ...tokenize(value ?? toks[i + 1] ?? "")); continue; }
      i += value === undefined && ["--unset", "--chdir", "--argv0"].some(spells) ? 2 : 1;
      continue;
    }
    if (/^-[i0v]+$/.test(a)) { i++; continue; }
    if (isAssignment(a)) { i++; continue; }
    return i;
  }
  return i;
}

function skipTimeoutArgs(toks: string[], i: number): number {
  while (i < toks.length) {
    const a = toks[i];
    if (a === "--") { i++; break; }
    if (["-k", "--kill-after", "-s", "--signal"].includes(a)) { i += 2; continue; }
    if (a.startsWith("--kill-after=") || a.startsWith("--signal=")) { i++; continue; }
    if (a.startsWith("-")) { i++; continue; }
    i++; break; // duration
  }
  return i;
}

function skipNiceArgs(toks: string[], i: number): number {
  while (i < toks.length) {
    const a = toks[i];
    if (a === "--") return i + 1;
    if (a === "-n" || a === "--adjustment") { i += 2; continue; }
    if (a.startsWith("--adjustment=")) { i++; continue; }
    if (a.startsWith("-n") && a.length > 2) { i++; continue; }
    if (a.startsWith("-")) { i++; continue; }
    return i;
  }
  return i;
}

function skipXargsArgs(toks: string[], i: number): number {
  // Value-taking options, so `xargs -n 1 rm -rf` does not read `1` as the
  // command. Attached forms (-I{}, -n1) and flags (-0, -r, -t) fall through.
  // Not -i, -l, --replace or --max-lines: their value is optional and attached
  // only, so the next word is the command.
  const valueOpts = new Set([
    "-a", "--arg-file", "-d", "--delimiter", "-E", "-I",
    "-L", "-n", "--max-args", "-P", "--max-procs",
    "-s", "--max-chars",
  ]);
  while (i < toks.length) {
    const a = toks[i];
    if (a === "--") return i + 1;
    if (valueOpts.has(a)) { i += 2; continue; }
    if (a.startsWith("-")) { i++; continue; }
    return i;
  }
  return i;
}

/** Separate-word option values for wrappers with no parser of their own above. */
const WRAPPER_VALUE_OPTS: Record<string, Set<string>> = {
  stdbuf: new Set(["-i", "-o", "-e", "--input", "--output", "--error"]),
  time: new Set(["-f", "--format", "-o", "--output"]),
  exec: new Set(["-a", "-ca", "-la", "-cla", "-lca"]),
};

function skipWrapperArgs(wrapper: string, toks: string[], i: number): number {
  if (wrapper === "env") return skipEnvArgs(toks, i);
  if (wrapper === "timeout") return skipTimeoutArgs(toks, i);
  if (wrapper === "nice") return skipNiceArgs(toks, i);
  if (wrapper === "xargs") return skipXargsArgs(toks, i);
  while (i < toks.length && toks[i].startsWith("-") && toks[i] !== "--") {
    i += WRAPPER_VALUE_OPTS[wrapper]?.has(toks[i]) ? 2 : 1;
  }
  if (toks[i] === "--") i++;
  while (i < toks.length && isAssignment(toks[i])) i++;
  return i;
}

/**
 * Shell words that precede a command without being one. A segment can open with
 * a keyword (`then` after `if …;`), a grouping token, or a redirection, and the
 * command follows. Each of these let any rule be evaded with one extra token
 * until 2026-09-08: `(sudo id)`, `{ sudo id ; }`, `if true; then sudo id; fi`
 * and `>/dev/null sudo id` all read as commands named `(sudo`, `{`, `then` and
 * `>/dev/null`, none of which is in any rule list.
 */
const SHELL_KEYWORDS = new Set([
  "if", "then", "elif", "else", "fi", "while", "until", "do", "done",
  "for", "case", "esac", "select", "function", "!", "{", "}", "(", ")",
]);

/** `>f`, `2>&1`, `<f`, `&>f` — a redirection, not a command. */
function isRedirection(tok: string): boolean {
  return /^[0-9]*[<>&]?[<>]/.test(tok);
}

/**
 * A redirection written as bare punctuation -- `>`, `2>`, `>>`, `<`, `&>` --
 * whose filename is the NEXT token rather than attached to it.
 *
 * Stepping over the operator alone leaves the walk on the filename, which is
 * then read as the command word. That made ONE SPACE defeat the entire deny
 * tier: `>/dev/null sudo id` denied, `> /dev/null sudo id` was permitted, and
 * the same held for `rm -rf /` and everything else. POSIX lets redirections
 * and assignments appear in any order in the command prefix, so this has to be
 * handled where the prefix is walked, not at the rules.
 *
 * `2>&1` is deliberately excluded: it is one token and consumes no filename,
 * so stepping over two tokens there would swallow the command.
 */
function isBareRedirectionOperator(tok: string): boolean {
  return /^[0-9]*[<>&]?[<>]+$/.test(tok);
}

/** Leading command + args of one segment, skipping assignments and known wrappers. */
function commandAndArgs(seg: string, wrappers: Set<string>): { command: string; args: string[] } | undefined {
  const toks = tokenize(seg);
  let i = 0;
  // Each pass may expose another: `( exec env FOO=1 sudo … )`.
  for (let moved = true; moved && i < toks.length;) {
    moved = false;
    while (i < toks.length && isAssignment(toks[i])) { i++; moved = true; }
    while (i < toks.length && (SHELL_KEYWORDS.has(toks[i]) || isRedirection(toks[i]))) {
      const bare = isBareRedirectionOperator(toks[i]);
      i++;
      // Step over the filename too, or the walk halts on it and reports it as
      // the command.
      if (bare && i < toks.length) i++;
      moved = true;
    }
    // A `--` left by a wrapper's own option parsing separates options from the
    // command; `timeout 5 -- sudo id` otherwise reports its command as `--`.
    while (i < toks.length && toks[i] === "--") { i++; moved = true; }
    while (i < toks.length && wrappers.has(basename(stripCommandPrefix(toks[i])))) {
      const wrapper = basename(stripCommandPrefix(toks[i]));
      i = skipWrapperArgs(wrapper, toks, i + 1);
      moved = true;
    }
  }
  if (i >= toks.length) return undefined;
  return { command: basename(stripCommandPrefix(toks[i])), args: toks.slice(i + 1) };
}

/**
 * Remove what the shell removes before it looks the command up: a leading
 * backslash (which only suppresses alias expansion -- `\sudo` runs sudo) and
 * any grouping punctuation fused to the word, as in `(sudo`.
 */
function stripCommandPrefix(tok: string): string {
  let t = tok;
  while (t.length > 1 && (t[0] === "(" || t[0] === "{")) t = t.slice(1);
  // A backslash anywhere, not only leading: the shell removes it before
  // lookup, so `s\udo id` ran sudo while this read the command as `s\udo` and
  // matched no rule. Nothing legitimate puts a backslash in a command word.
  if (t.includes("\\")) t = t.replace(/\\/g, "");
  return t;
}

/** First non-flag arg, skipping value-taking global options (e.g. git -C <dir>). */
function subcommandOf(args: string[], valueOpts?: Set<string>): string {
  for (let i = 0; i < args.length; i++) {
    const a = args[i];
    if (valueOpts?.has(a)) { i++; continue; }
    if (a === "--") continue;
    if (a.startsWith("-")) continue;
    return a;
  }
  return "";
}

function resolveAny(input: string, cwd: string): string {
  if (input.startsWith("~/") || input === "~") return resolve(HOME, input === "~" ? "" : input.slice(2));
  if (input === "$HOME" || input === "${HOME}") return HOME;
  if (input.startsWith("$HOME/")) return resolve(HOME, input.slice(6));
  if (input.startsWith("${HOME}/")) return resolve(HOME, input.slice(8));
  // $PWD is how a shell names the directory the guard already knows as cwd;
  // without this `$PWD/.claude/hooks/guardrails.ts` resolved to a literal path
  // component and missed every machinery rule.
  if (input === "$PWD" || input === "${PWD}") return resolve(cwd);
  if (input.startsWith("$PWD/")) return resolve(cwd, input.slice(5));
  if (input.startsWith("${PWD}/")) return resolve(cwd, input.slice(7));
  // $TMPDIR is how AGENTS.md tells an agent to name the session scratch
  // directory, so leaving it literal made the recursive-rm scratch exemption
  // unreachable for the ONE form it exists to cover: `rm -rf "$TMPDIR/x"`
  // resolved to <cwd>/$TMPDIR/x and fell to the ask tier, prompting the user
  // for every scratch cleanup. Expanded only when the variable is actually
  // set -- an empty value must not turn "$TMPDIR/x" into "/x".
  // Read per call, not once at module load: the scratch roots resolve $TMPDIR
  // when createGuardrails runs, and a module-level copy disagrees with them
  // whenever the variable is set after import -- which silently disabled this
  // whole branch for any process that imported the module first.
  const tmpdir = process.env.TMPDIR ?? "";
  if (tmpdir) {
    if (input === "$TMPDIR" || input === "${TMPDIR}") return resolve(tmpdir);
    if (input.startsWith("$TMPDIR/")) return resolve(tmpdir, input.slice(8));
    if (input.startsWith("${TMPDIR}/")) return resolve(tmpdir, input.slice(10));
  }
  if (input.startsWith("/")) return resolve(input);
  return resolve(cwd, input);
}

/**
 * A recursive-force rm target that would take a whole project, a home, or the
 * filesystem with it. agent-checkpoint refs live in .git *inside* the repo, so
 * deleting a repo root destroys the work and its only recovery in one command.
 *
 * `base` is the effective directory the target resolves against (which `cd`
 * moves); `origin` is the directory the tool call started in. Both are anchors:
 * `cd /tmp && rm -rf project` resolves against /tmp but still destroys origin.
 *
 * Best-effort by design: this guards against model error, not deliberate
 * circumvention, which no amount of string parsing can cover.
 */
function isTopLevelRmTarget(target: string, base: string, origin: string): boolean {
  // A glob names its PARENT'S CONTENTS, so judge the directory it expands
  // inside: `rm -rf ~/projects/foo/*` empties that repository while reading as
  // an ordinary path. Tested before resolution, because the literal token with
  // the `*` in it never exists on disk and every filesystem check below would
  // miss it. The slice has no glob character, so the recursion terminates.
  const globAt = target.split("/").findIndex(p => /[*?[]/.test(p));
  if (globAt !== -1) {
    const upto = target.split("/").slice(0, globAt).join("/");
    return isTopLevelRmTarget(upto || (target.startsWith("/") ? "/" : "."), base, origin);
  }
  const resolved = resolveAny(target, base);
  if (resolved === "/" || resolved === HOME) return true;
  // A direct child of $HOME is a project root or top-level store.
  if (resolved.startsWith(HOME + "/") && !resolved.slice(HOME.length + 1).includes("/")) return true;
  // `.git` itself, or anything inside it. Deleting it destroys the history and
  // the agent-checkpoint refs together -- the refs live at
  // refs/agent-checkpoint/<prefix>/*, INSIDE the .git being removed -- so the
  // recovery goes with the thing it was meant to recover. Nothing else
  // backstops this: measured inside the sandbox, .git,
  // .git/refs and .git/objects are all writable (only .git/hooks is pinned).
  if (isInsideGitDir(resolved)) return true;
  // A directory holding .git is a repository root wherever it sits -- projects
  // live under ~/projects/<name>, and a sibling repo's checkpoint refs die with
  // its .git. Filesystem-backed, like isGitWorktree below.
  if (existsSync(resolve(resolved, ".git"))) return true;
  for (const anchor of [resolve(base), resolve(origin)]) {
    if (resolved === anchor || anchor.startsWith(resolved + "/")) return true;
  }
  return false;
}

/** `.git` itself, or any path inside it -- the history and the checkpoint refs. */
function isInsideGitDir(resolved: string): boolean {
  return resolved.endsWith("/.git") || resolved.includes("/.git/");
}

/**
 * The paths a `find` walks: the positional arguments between its leading
 * options (`-H -L -P -D <opt> -O<n>`) and the first expression token. GNU find
 * defaults to `.` when none is given.
 */
function findStartingPoints(args: string[]): string[] {
  const starts: string[] = [];
  let i = 0;
  for (; i < args.length; i++) {
    const a = args[i];
    if (a === "-D") { i++; continue; }
    if (a === "-H" || a === "-L" || a === "-P" || /^-O\d*$/.test(a)) continue;
    break;
  }
  for (; i < args.length; i++) {
    const a = args[i];
    if (a.startsWith("-") || a === "(" || a === "!") break;
    starts.push(a);
  }
  return starts.length ? starts : ["."];
}

/**
 * Tools that only read the filesystem, and the flags whose argument is a
 * pattern rather than a target. Deliberately an allowlist: an unrecognized
 * command keeps the old, stricter reading of every token.
 */
const SEARCH_TOOLS = new Set(["find", "fd", "fdfind", "rg", "ripgrep", "grep", "egrep", "fgrep", "ag", "ack"]);
const PATTERN_FLAGS = new Set([
  "-path", "-ipath", "-wholename", "-iwholename", "-name", "-iname", "-regex", "-iregex",
  "-E", "--exclude", "--exclude-dir", "--include", "--glob", "-g",
]);

function hasProtectedSegment(path: string, operation: Operation = "unknown"): boolean {
  const comps = path.replace(/\\/g, "/").split("/");
  for (let i = 0; i < comps.length; i++) {
    const comp = comps[i];
    if (comp === ".env" || comp.startsWith(".env.")) return true;
    // Repo-local git hooks run on the next commit, so they are an execution
    // route rather than repository data, and they stay armed for bash. The
    // false positives that took the bash branch off were `cat .git/HEAD` and
    // `du -sh .git`; neither names hooks/, so this costs them nothing. The
    // typed Write tool already denies this exact path, and a rule an agent can
    // route around by switching from Write to `echo >` is not a rule.
    if (comp === ".git" && comps[i + 1] === "hooks") return true;
    // Typed write tools only: applied to every bash token this denied routine
    // work (rm -rf node_modules, cat .git/HEAD). Destroying a .git from bash is
    // covered by isTopLevelRmTarget instead, which judges what rm would remove
    // rather than whether a token mentions the directory.
    if (operation !== "read" && operation !== "bash" && (comp === ".git" || comp === "node_modules")) return true;
  }
  return false;
}

// --- guard factory ----------------------------------------------------------

export function createGuard(agent: string, opts: GuardOptions = {}) {
  const sp = loadJson("sensitive-paths.json");
  const dc = loadJson("dangerous-commands.json");

  const credentials: string[] = [...(sp.credentials ?? [])];
  const protectedWriteGlobs: string[] = [...(sp.protected_write_globs ?? [])];
  const GLOB_READERS = new Set<string>(sp.protected_glob_readers ?? []);
  const GLOB_GIT_READERS = new Set<string>(sp.protected_glob_git_readers ?? []);
  const LATEX_ENGINES = new Set(["latex", "pdflatex", "lualatex", "xelatex", "latexmk"]);
  const ENGINE_FLAGS = /^-(interaction=\w+|halt-on-error|file-line-error|synctex=-?\d+|recorder|draftmode|no-shell-escape|pdf|pdflua|pdfxe|lualatex|xelatex|dvi|ps|f|g|silent|quiet|(output-directory|outdir|auxdir|aux-directory|jobname)=[\p{L}\p{N}_.\/+-]+)$/u;
  const machinery: string[] = [...(sp.machinery ?? [])];
  const segments = new Set<string>(sp.sensitive_segments ?? []);
  // Bash-only relaxation. Typed write/edit tool calls still consult `machinery`
  // in every mode, and credentials are never relaxed in any mode.
  const bashMachinery: string[] = (opts.inSandbox ?? false) ? [] : machinery;

  const ESCALATORS = new Set<string>(dc.escalators ?? []);
  const DESTRUCTIVE = new Set<string>(dc.destructive ?? []);
  const DESTRUCTIVE_PREFIXES: string[] = dc.destructive_prefixes ?? [];
  const HOST_CONTROL = new Set<string>(dc.host_control ?? []);
  const NETWORK_FETCHERS = new Set<string>(dc.network_fetchers ?? []);
  // $TMPDIR is resolved here rather than stored, so the policy file stays
  // portable to a machine whose scratch directory sits elsewhere.
  const SCRATCH_ROOTS: string[] = (dc.scratch_roots ?? [])
    .map((r: string) => (r === "$TMPDIR" ? process.env.TMPDIR ?? "" : r))
    .filter((r: string) => r !== "")
    .map((r: string) => resolve(r));

  /**
   * Strictly below a throwaway directory. The ask tier on recursive rm exists
   * because agent-checkpoint cannot recover the target; for a scratch tree that
   * is what the directory is FOR, so the prompt buys nothing. The root itself is
   * never exempt -- another session's in-flight work lives directly under it.
   * Where the guard runs with TMPDIR=/tmp, that makes everything below /tmp scratch:
   * see _scratch_roots in dangerous-commands.json.
   */
  function isScratchTarget(resolved: string): boolean {
    // A root is never its own scratch: `rm -rf` of it would take every other
    // session's in-flight work with it.
    if (SCRATCH_ROOTS.includes(resolved)) return false;
    return SCRATCH_ROOTS.some(root => resolved.startsWith(root + "/"));
  }
  const WRAPPERS = new Set<string>(dc.command_wrappers ?? []);
  const SHELL_RUNNERS = new Set<string>(dc.shell_runners ?? []);
  const FIND_EXEC = new Set<string>(dc.find_exec_primaries ?? []);
  const GIT_REF_WRITE = new Set<string>(dc.git_ref_write_subcmds ?? []);
  const GIT_VALUE_OPTS = new Set<string>(dc.git_global_value_opts ?? []);
  const findPolicy: string = (perAgent(dc.find_policy, agent) as string) ?? "exec";

  const inContainer = opts.inContainer ?? Boolean(process.env.APPTAINER_CONTAINER);
  const TRASH_RM = opts.trashRm ?? (inContainer &&
    (process.env.PATH ?? "").split(":").some(d => d !== "" && existsSync(join(d, "gomi"))));
  const SEVERITY: Record<string, unknown> = {
    ...(dc.severity ?? {}),
    ...(inContainer ? dc.severity_in_container ?? {} : {}),
  };
  const SLURM_JOB = new Set<string>(dc.slurm_job_commands ?? []);
  const SCONTROL_JOB = new Set<string>(dc.slurm_job_scontrol_subcmds ?? []);
  const FILE_DELETE = new Set<string>(dc.file_delete_commands ?? []);
  const PERMISSION = new Set<string>(dc.permission_commands ?? []);
  const INSTALLERS: string[][] = (dc.package_installers ?? []).map((p: string) => p.split(" "));
  const FETCH_SUBCMDS: string[][] = (dc.network_fetch_subcommands ?? []).map((p: string) => p.split(" "));
  const INSTALL_FLAGS = new Set<string>(dc.package_install_flags ?? []);
  const SLURM_VALUE_OPTS = new Set<string>(dc.slurm_value_opts ?? []);
  const ENV_RUNNERS = new Set(["uv", "conda", "mamba", "micromamba", "pixi"]);
  const ENV_RUNNER_VALUE_OPTS = new Set([
    "-n", "--name", "-p", "--prefix", "-e", "--environment", "--manifest-path",
    "--python", "--project", "--directory", "--package", "--env-file", "--index", "--extra-index-url", "--index-url",
  ]);
  /**
   * Does `command args` match an entry such as "pip install" or "uv run --with"?
   * The entry's first word is the command, with a version suffix dropped
   * (pip3.11 and python3.11 count as pip3 and python3). Its second word must be
   * the subcommand: the first positional word, or the one after it when the
   * first follows a flag and so may be that flag's value (`pip --index-url URL
   * install`). Any further words must follow in order. Flags count as words only
   * when package_install_flags keeps them (python's -m, uv's --with).
   * `uv run CMD` (and conda, mamba, micromamba, pixi run) is judged as CMD, so
   * `uv run python -m pip install` matches.
   */
  function matchesEntry(entries: string[][], command: string, args: string[]): boolean {
    const cmd = command.replace(/^(pip|python)(3)\.\d+$/, "$1$2");
    const words: string[] = [];
    let candidates: number[] = [];
    let afterFlag = false;
    for (const raw of args) {
      // python -mpip is python -m pip
      const parts = /^-m[^-=]/.test(raw) ? ["-m", raw.slice(2)] : [raw];
      for (const a of parts) {
        const flag = a.startsWith("-") ? a.split("=")[0] : undefined;
        if (flag !== undefined && !INSTALL_FLAGS.has(flag)) { afterFlag = a === flag; continue; }
        const w = flag ?? a;
        if (candidates.length === 0) candidates = afterFlag ? [words.length, words.length + 1] : [words.length];
        words.push(w);
        afterFlag = false;
      }
    }
    if (ENV_RUNNERS.has(cmd) && words[0] === "run") {
      const rest = args.slice(args.indexOf("run") + 1);
      let j = 0;
      for (; j < rest.length; j++) {
        if (INSTALL_FLAGS.has(rest[j].split("=")[0])) { j = rest.length; break; }
        if (ENV_RUNNER_VALUE_OPTS.has(rest[j])) { j++; continue; }
        if (!rest[j].startsWith("-")) break;
      }
      if (j < rest.length && matchesEntry(entries, basename(rest[j]), rest.slice(j + 1))) return true;
    }
    return entries.some(([first, second, ...more]) => {
      if (first !== cmd) return false;
      if (second === undefined) return true;
      const at = candidates.find(c => words[c] === second);
      if (at === undefined) return false;
      let i = 0;
      for (const w of words.slice(at + 1)) if (i < more.length && w === more[i]) i++;
      return i === more.length;
    });
  }
  /** Quote a word that tokenize() unquoted, so the rejoined line parses back to the same words. */
  function shellQuote(w: string): string {
    return /^[\w@%+=:,./~$-]+$/.test(w) ? w : `'${w.replace(/'/g, `'"'"'`)}'`;
  }
  const TEXT_TOOLS = new Set(["grep", "rg", "echo", "printf", "cat", "sed", "awk", "less", "head", "tail"]);
  /**
   * The arguments a Hydra script receives, where a short -m means --multirun:
   * after `x.py`, after `python [flags] x.py`, after `python -m module` (pytest
   * excepted, whose -m selects markers), and through `uv run`, `conda run` and
   * the other environment runners.
   */
  function hydraArgs(command: string, args: string[]): string[] | undefined {
    if (command.endsWith(".py")) return args;
    if (/^python(3(\.\d+)?)?$/.test(command)) {
      for (let i = 0; i < args.length; i++) {
        if (args[i] === "-m") return args[i + 1] === "pytest" ? undefined : args.slice(i + 2);
        if (args[i] === "-W" || args[i] === "-X") { i++; continue; }
        if (!args[i].startsWith("-")) return args[i].endsWith(".py") ? args.slice(i + 1) : undefined;
      }
      return undefined;
    }
    if (ENV_RUNNERS.has(command) && args[0] === "run") {
      for (let j = 1; j < args.length; j++) {
        if (ENV_RUNNER_VALUE_OPTS.has(args[j])) { j++; continue; }
        if (!args[j].startsWith("-")) return hydraArgs(basename(args[j]), args.slice(j + 1));
      }
    }
    return undefined;
  }
  /**
   * The command line a Slurm command runs on a compute node, and the directory
   * it runs in: `sbatch --wrap`'s value, or for srun and salloc the arguments
   * from the first word that is neither an option nor an option's value
   * (slurm_value_opts lists the options that take one as the next word).
   * -D/--chdir moves the directory.
   */
  function slurmPayload(command: string, args: string[], here: string): { line: string; dir: string } | undefined {
    let dir = here;
    if (command === "sbatch") {
      for (let i = 0; i < args.length; i++) {
        const a = args[i];
        if (a === "--wrap" && i + 1 < args.length) return { line: args[i + 1], dir };
        if (a.startsWith("--wrap=")) return { line: a.slice("--wrap=".length), dir };
      }
      return undefined;
    }
    if (command !== "srun" && command !== "salloc") return undefined;
    for (let i = 0; i < args.length; i++) {
      const a = args[i];
      if (a === "-D" || a === "--chdir") { if (i + 1 < args.length) dir = resolveAny(args[++i], here); continue; }
      if (a.startsWith("--chdir=")) { dir = resolveAny(a.slice("--chdir=".length), here); continue; }
      if (SLURM_VALUE_OPTS.has(a)) { i++; continue; }
      if (a === "--") continue;
      if (a.startsWith("-")) continue;
      return { line: args.slice(i).map(shellQuote).join(" "), dir };
    }
    return undefined;
  }
  function severityOf(category: string): "deny" | "ask" | "allow" {
    const value = perAgent(SEVERITY[category], agent) as string | undefined;
    return value === "deny" || value === "allow" ? value : "ask";
  }

  // path guard ---------------------------------------------------------------
  /**
   * The path with every symlink resolved, for rules that compare literal paths:
   * ~/.pi links to ~/.config/pi, so its spelling otherwise walks past every rule
   * naming the real location. A path being created has no realpath of its own,
   * so resolve its deepest existing ancestor and keep the rest. A dangling link
   * is followed by hand, because a write through it creates its target, and the
   * count stops a link cycle. Nothing past PATH_MAX can be opened at all.
   */
  function resolvedThroughLinks(path: string): string {
    if (path.length > 4096) return path;
    const tail: string[] = [];
    let current = path;
    for (let links = 0; links < 40;) {
      try {
        return join(realpathSync.native(current), ...tail);
      } catch {
        try {
          current = resolve(dirname(current), readlinkSync(current));
          links++;
          continue;
        } catch {}
        const parent = dirname(current);
        if (parent === current) return path;
        tail.unshift(current.slice(parent === "/" ? 1 : parent.length + 1));
        current = parent;
      }
    }
    return path;
  }

  function blocked(path: string, operation: Operation = "unknown", machineryList: string[] = machinery): string | undefined {
    for (const s of credentials) {
      const r = s.startsWith("~/") ? resolve(HOME, s.slice(2)) : resolve(s);
      if (path === r || path.startsWith(r + "/")) return s;
    }
    if (hasProtectedSegment(path, operation)) return "protected";
    if (operation !== "read") {
      for (const s of machineryList) {
        const r = s.startsWith("~/") ? resolve(HOME, s.slice(2)) : resolve(s);
        if (path === r || path.startsWith(r + "/")) return s;
      }
    }
  }

  function matchingProtectedGlob(path: string): string | undefined {
    const normalized = path.replace(/\\/g, "/");
    return protectedWriteGlobs.find(g => globMatch(g, normalized));
  }

  /**
   * Every word in a command that could name a file: quotes removed, one level of
   * braces opened (`*.{aux,x}`), and split on anything a filename rarely holds, so
   * a name inside a quoted script or fused to punctuation still counts.
   */
  function wordsNamingFiles(command: string): string[] {
    const notName = /[^\p{L}\p{N}_.*?\/~+-]+/u;
    const words = new Set<string>();
    for (const tok of command.replace(/\\\n/g, "").replace(/["']/g, "").split(/\s+/)) {
      for (const word of tok.split(notName)) words.add(word);
      for (const m of tok.matchAll(/\{([^{}]*)\}/g)) {
        const before = tok.slice(Math.max(0, m.index - 4096), m.index).split(notName).pop();
        const after = tok.slice(m.index + m[0].length, m.index + m[0].length + 4096).split(notName)[0];
        for (const alt of m[1].split(",")) words.add(`${before}${alt}${after}`);
      }
    }
    words.delete("");
    return [...words];
  }

  /** One pipeline step whose arguments ask for no write: a listed reader, minus its write options. */
  function isReadingStep(toks: string[]): boolean {
    const [name, ...args] = toks;
    if (!name || !GLOB_READERS.has(name)) return false;
    const flags = args.filter(a => a.startsWith("-"));
    if (name === "git") return GLOB_GIT_READERS.has(args[0] ?? "") && !flags.some(f => /^--(out|ext-diff)/.test(f));
    if (name === "sed") return flags.every(f => f === "-n") && /^[0-9,$\s]*p$/.test(args.find(a => !a.startsWith("-")) ?? "");
    if (name === "find") return !args.some(a => FIND_EXEC.has(a));
    if (name === "rg") return !flags.some(f => /^--(pre|hostname-bin)/.test(f));
    if (LATEX_ENGINES.has(name)) {
      // An allowlist, because these tools have many options that write or run
      // something (-output-driver, --lua, -deps -MF, latexmk's -e). Either dash count
      // works. An operand must be a plain filename, as anything else can be TeX source.
      return flags.every(f => ENGINE_FLAGS.test(f.replace(/^--/, "-"))) &&
        args.filter(a => !a.startsWith("-")).every(a => /^[\p{L}\p{N}_.\/+-]+$/u.test(a));
    }
    return true;
  }

  /**
   * A command simple enough to be read as what it says: reader steps joined by a
   * pipe or `&&`, with no redirect, variable, loop or substitution outside single
   * quotes. Anything else is not parsed further, because a write is not reliably
   * visible in the text: `f=a.x; echo > "$f"` never names its target.
   */
  function isPlainRead(command: string): boolean {
    const text = command.replace(/\\\n/g, "").replace(/(^|\s)2>(\/dev\/null|&1)(?=\s|$)/g, "$1").trim();
    let quote = "";
    for (let i = 0; i < text.length; i++) {
      const c = text[i];
      if (quote === "'") { if (c === "'") quote = ""; continue; }
      if (quote === '"') {
        if (c === '"') quote = "";
        else if (c === "$" || c === "`" || c === "\\") return false;
        continue;
      }
      if (c === "'" || c === '"') { quote = c; continue; }
      if (c === "&" && text[i + 1] === "&") { i++; continue; }
      if ("$`\\<>(){};&#\n".includes(c)) return false;
    }
    return !quote && splitSegments(text).every(seg => isReadingStep(tokenize(seg)));
  }

  /**
   * Bash may read a file matching protected_write_globs but not change it. Naming
   * one refuses the command unless the whole command is a plain read, so a form
   * nobody thought of is refused rather than allowed.
   *
   * Best-effort, as the rest of this file is: it reads command text, so it does not
   * see a name built at runtime, a wildcard or pathspec that never spells the
   * extension (`git checkout .`), a name spelled with an escape (`main.te\\x`), a
   * link reached after a `cd`, or a script, latexmkrc or TeX document that writes
   * the file on its own.
   */
  function protectedGlobCommandReason(command: string, cwd: string): string | undefined {
    let named: string | undefined;
    for (const word of wordsNamingFiles(command)) {
      const path = resolveAny(word, cwd);
      named = matchingProtectedGlob(path) ?? matchingProtectedGlob(resolvedThroughLinks(path));
      if (named) break;
    }
    if (!named || isPlainRead(command)) return undefined;
    return `sensitive path in command (protected write glob (${named})): only a plain read may name it, with no redirect, variable, loop or substitution. Use the Read tool, or run the read on its own`;
  }

  // A mention ends at a path boundary: ~/.aws-sdk-notes.md is not ~/.aws, and
  // ~/.npmrc.example is not ~/.npmrc. Any character that cannot continue a
  // path component (/, whitespace, quotes, :, operators) ends the match.
  function mentions(hay: string, needle: string): boolean {
    for (let i = hay.indexOf(needle); i !== -1; i = hay.indexOf(needle, i + 1)) {
      const after = hay[i + needle.length];
      if (after === undefined || !/[A-Za-z0-9._-]/.test(after)) return true;
    }
    return false;
  }

  function blockedCommand(command: string, cwd: string): string | undefined {
    const norm = command.replaceAll("${HOME}", HOME).replaceAll("$HOME", HOME).replaceAll("~/", `${HOME}/`);
    for (const s of [...credentials, ...bashMachinery]) {
      const abs = s.startsWith("~/") ? resolve(HOME, s.slice(2)) : resolve(s);
      if (mentions(norm, s) || mentions(norm, abs)) return s;
    }
    // The argument to a search tool's pattern flag is a PATTERN, not a path the
    // command touches: `find . -not -path '*/.git/*'` is the idiom for AVOIDING
    // the git directory, and judging it as a path denies the exclusion for
    // naming what it excludes. Narrowed two ways so it fails closed: only for
    // tools that just search, and only while the invocation carries no primary
    // that can delete or execute — `find . -path '*/.git/*' -delete` is still
    // judged on what it would remove.
    const tokens = pathTokenize(norm);
    const searching = SEARCH_TOOLS.has(basename(tokens[0] ?? "")) &&
      !tokens.some((t) => FIND_EXEC.has(t));
    for (let i = 0; i < tokens.length; i++) {
      const tok = tokens[i];
      if (tok.startsWith("-") || tok.includes("=")) continue;
      if (searching && i > 0 && PATTERN_FLAGS.has(tokens[i - 1])) continue;
      for (const comp of tok.replace(/\\/g, "/").split("/")) if (segments.has(comp)) return comp;
      const r = blocked(resolveAny(tok, cwd), "bash", bashMachinery);
      if (r) return r;
    }
    // A link's target is judged for secrets, not machinery: .venv/bin/python links
    // into ~/.local/share, and running it is routine. A search pattern is exempt as
    // above, or a linked working directory would make every pattern a path.
    // Punctuation can sit against the name, as in `cat <link`.
    const words = pathTokenize(norm.replace(/[()`<>]/g, " "));
    for (let i = 0; i < words.length; i++) {
      const tok = words[i];
      if (tok.startsWith("-")) continue;
      if (searching && i > 0 && PATTERN_FLAGS.has(words[i - 1])) continue;
      const literal = resolveAny(tok.slice(tok.indexOf("=") + 1), cwd);
      const target = resolvedThroughLinks(literal);
      if (target === literal) continue;
      const r = blocked(target, "bash", []);
      if (r) return r;
    }
  }

  // command guard ------------------------------------------------------------
  /** The branch a repo currently has checked out, or "" if unreadable. A
   * `git reset` names no branch: it moves whichever one HEAD points at. */
  function currentBranch(cwd: string): string {
    let dir = resolve(cwd);
    for (let i = 0; i < 40; i++) {
      try {
        const dotgit = join(dir, ".git");
        if (existsSync(dotgit)) {
          let gitdir = dotgit;
          if (!statSync(dotgit).isDirectory()) {
            const m = /^gitdir:\s+(.+)$/m.exec(readFileSync(dotgit, "utf8"));
            if (!m) return "";
            gitdir = m[1].trim();
          }
          const h = join(gitdir, "HEAD");
          if (!existsSync(h)) return "";
          const r = /^ref:\s+refs\/heads\/(.+)$/m.exec(readFileSync(h, "utf8"));
          return r ? r[1].trim() : "";
        }
      } catch { return ""; }
      const up = dirname(dir);
      if (up === dir) break;
      dir = up;
    }
    return "";
  }

  /**
   * Moving a branch the agent may not own. Mirrors the reference-transaction git
   * hook rather than inventing a second policy: same prefix, same worktree-
   * allowance. Silent when no prefix is set: a human has none, and for a confined
   * session with none the hook refuses every branch write.
   *
   * It exists because the hook was NOT consulted for `git reset --hard`
   * (observed 2026-09-08: driven directly the hook rejects a main ref move, the
   * variable is exported, and the reset still succeeded). update-ref and
   * branch -f were already denied; these are the remaining forms that move one.
   */
  function protectedBranchMove(args: string[], cwd: string): string | undefined {
    const prefix = process.env.AGENT_BRANCH_PREFIX ?? "";
    if (!prefix) return undefined;
    const ownable = (b: string) =>
      b === "" || b.startsWith(prefix + "/") || b.startsWith("worktree-" + prefix);
    const sub = subcommandOf(args, GIT_VALUE_OPTS);
    const rest = args.slice(args.indexOf(sub) + 1);
    if (sub === "reset") {
      // Only a reset carrying a commit-ish moves the branch.
      if (rest.filter(a => !a.startsWith("-")).length === 0) return undefined;
      const b = currentBranch(cwd);
      if (!ownable(b)) return `moves the ${b} branch (git reset)`;
      return undefined;
    }
    if (sub === "checkout" || sub === "switch") {
      const i = rest.findIndex(a => a === "-B" || a === "-C");
      if (i === -1) return undefined;
      const target = rest[i + 1] ?? "";
      if (!ownable(target)) return `force-moves the ${target} branch (git ${sub} ${rest[i]})`;
    }
    return undefined;
  }

  /**
   * A write to the GLOBAL git config. That file is stow-deployed from this
   * repository, so `git config --global` edits the repo from anywhere on the
   * system -- which is how an agent silently replaced the commit identity on
   * 2026-09-08. hooksPath was already guarded; this covers the rest of the file.
   * Reads stay allowed and a repo-local `git config` is untouched.
   */
  function globalConfigWriteReason(args: string[]): string | undefined {
    if (subcommandOf(args, GIT_VALUE_OPTS) !== "config") return undefined;
    if (!args.some(a => a === "--global" || a === "--system")) return undefined;
    const READS = new Set(["--get", "--get-all", "--get-regexp", "--get-urlmatch",
      "--list", "-l", "--name-only", "--show-origin", "--show-scope"]);
    if (args.some(a => READS.has(a))) return undefined;
    return "writes the global git config (stow-deployed machinery)";
  }

  function gitBypassReason(args: string[]): string | undefined {
    let i = 0;
    const n = args.length;
    while (i < n) {
      const a = args[i];
      if (a === "-c") {
        if (i + 1 < n && gitConfigKey(args[i + 1]) === "core.hookspath") return "git hooks bypass (-c core.hooksPath)";
        i += 2; continue;
      }
      if (a.startsWith("-c") && !a.startsWith("--") && a.length > 2) {
        if (gitConfigKey(a.slice(2)) === "core.hookspath") return "git hooks bypass (-c core.hooksPath)";
        i += 1; continue;
      }
      if (a.startsWith("--config-env=") && gitConfigKey(a.slice("--config-env=".length)) === "core.hookspath")
        return "git hooks bypass (--config-env core.hooksPath)";
      if (GIT_VALUE_OPTS.has(a)) { i += 2; continue; }
      if (a.startsWith("-")) { i += 1; continue; }
      const sub = a, rest = args.slice(i + 1);
      if (GIT_REF_WRITE.has(sub)) {
        // update-ref and fast-import are always writes. symbolic-ref and replace
        // have read forms that must pass -- .config/git/hooks/pre-commit runs
        // `git symbolic-ref --quiet --short HEAD`, and `git replace -l` lists.
        // Both are write-unless-proven-read: an operand count alone misses
        // `git replace --graft <commit>` (one operand) and
        // `git replace --convert-graft-file` (none), which both rewrite refs.
        const deleting = rest.some(t => t === "-d" || t === "--delete");
        const operands = rest.filter(t => !t.startsWith("-")).length;
        const readForm =
          (sub === "symbolic-ref" && !deleting && operands < 2) ||
          (sub === "replace" && !deleting &&
            (rest.length === 0 || rest.some(t => t === "-l" || t === "--list")));
        if (!readForm) return `direct git ref op (git ${sub})`;
      }
      if (sub === "config" && rest.some(t => gitConfigKey(t) === "core.hookspath")) return "git hooks bypass (git config core.hooksPath)";
      // Git accepts a unique abbreviation of a long option.
      const abbreviates = (t: string, name: string) => t.length > 2 && name.startsWith(t);
      if (rest.some(t => t.startsWith("--no-v") && "--no-verify".startsWith(t))) return "git hook skip (--no-verify)";
      // -n is --no-verify on these two only: `git push -n` is a dry run. The letters
      // excluded take a value, so `-mn` is the message "n". A bare one takes the next
      // word instead, which may itself begin with -n; `-mtest` has already got its.
      const takesValue = /^(-[^-mFCct]*[mFCct]|--(message|file|reuse-message|reedit-message|template|fixup|squash|author|date))$/;
      if ((sub === "commit" || sub === "am") && rest.some((t, at) => /^-[^-mFCctSu]*n/.test(t) && !takesValue.test(rest[at - 1] ?? ""))) return "git hook skip (-n)";
      // Bundled short flags such as `-fu` are not parsed: telling them from a value
      // like `--sort -committerdate` kept going wrong. The pre-push hook refuses a
      // forced push or remote delete, and the reference-transaction hook guards main.
      if (sub === "branch" && rest.some(t => ["-f", "-D", "-d", "-M", "-C"].includes(t) || abbreviates(t, "--force") || abbreviates(t, "--delete"))) return "forced/deleted git branch";
      if (sub === "push" && rest.some(t => t === "-f" || t === "-d" || abbreviates(t, "--force") || abbreviates(t, "--delete") || t.startsWith("--force"))) return "force/delete git push";
      // Refspec forms: `+dst` forces, `:dst` deletes. `src:dst` is an ordinary push.
      if (sub === "push" && rest.some(t => t.startsWith("+") || (t.startsWith(":") && t.length > 1))) return "force/delete git push (refspec)";
      return undefined;
    }
    return undefined;
  }

  /**
   * Git subcommands that destroy RECOVERY rather than work, kept separate from
   * the hook-bypass family because they are a different kind of harm.
   *
   * Neither touches the checkpoint refs -- measured 2026-09-08: those are
   * reachable roots and survive both, objects included. What dies is the margin
   * around them. `gc --prune` collects the DANGLING snapshot, the case
   * agent-checkpoint itself reports as recoverable by `git fsck --lost-found`
   * "until gc runs" -- this is the command that ends that window. `reflog
   * expire` drops the reflog, which `dev-git-rescue` leans on to undo a bad
   * reset, rebase or branch delete.
   *
   * Plain `git gc` and plain `git reflog` stay allowed: routine maintenance and
   * an ordinary read. Only the forms that discard history are named.
   */
  function gitRecoveryPruneReason(args: string[]): string | undefined {
    // subcommandOf, not the first non-flag token: `git -C . gc --prune=now`
    // otherwise reads its subcommand as `.` and passes. Its sibling
    // gitCleanIgnoredReason already does this.
    const sub = subcommandOf(args, GIT_VALUE_OPTS);
    const rest = args.filter(a => a !== sub);
    if (sub === "gc" && rest.some(t => t === "--prune" || t.startsWith("--prune=")))
      return "prunes unreachable objects (takes dangling checkpoint snapshots)";
    if (sub === "reflog" && rest.some(t => t === "expire"))
      return "expires the reflog (the undo history for a bad reset)";
    return undefined;
  }

  /**
   * Environment settings that stop the git hooks running AT ALL, which is the
   * one case no kernel fact can defend: `GIT_CONFIG_GLOBAL=/tmp/x` points git
   * at a config that can set core.hooksPath, and then no hook executes to check
   * anything. Same family as `git -c core.hooksPath=` and `--no-verify`, which
   * gitBypassReason handles.
   *
   * The AGENT_BRANCH_PREFIX rules that used to live here are DELETED, along
   * with everything built to reach them. They existed because the branch guard
   * read an environment variable and treated empty as "a human is running
   * this", so `env -i git commit` switched it off -- and defending that meant
   * enumerating `env`, `unset`, `export`, `declare`, and every command capable
   * of carrying another command. The hooks now take their signal from machinery
   * being read-only, which an agent cannot change, so clearing the environment
   * refuses every branch write instead of lifting the restriction. The rules
   * stopped protecting anything the moment that landed.
   *
   * tests/git-hooks-confinement-test.sh holds the contract that replaced them,
   * and scores the previous hooks 8/10 on it.
   */
  function hookBypassEnvReason(toks: string[]): string | undefined {
    for (const t of toks) {
      if (t.startsWith("GIT_CONFIG") && t.includes("=")) return "git config via environment (GIT_CONFIG_*)";
    }
    return undefined;
  }

  // agent-checkpoint snapshots with `git add -A`, which honours .gitignore, so
  // ignored trees are outside its reach: `git clean -x`/`-X` is the one clean
  // form nothing can undo. Its own category, so the severity map can rate it.
  function gitCleanIgnoredReason(args: string[]): string | undefined {
    if (subcommandOf(args, GIT_VALUE_OPTS) !== "clean") return undefined;
    if (args.some(t => t.startsWith("-") && !t.startsWith("--") && /[xX]/.test(t))) return "git clean of ignored files (-x)";
    return undefined;
  }

  type Danger = { reason: string; category: string };

  function existingRealPath(path: string): string {
    try {
      return realpathSync.native(path);
    } catch {
      return path;
    }
  }

  function chmodWorldWritableDanger(args: string[], here: string, vars: Map<string, string>): Danger | undefined {
    let modeIndex = -1;
    for (let i = 0; i < args.length; i++) {
      const a = args[i];
      if (a === "--") { modeIndex = i + 1; break; }
      if (a === "--reference" || a.startsWith("--reference=")) return undefined;
      if (a === "-R" || a === "--recursive" || a === "-f" || a === "--silent" ||
          a === "--quiet" || a === "-v" || a === "--verbose" || a === "-c" ||
          a === "--changes" || a === "--preserve-root" || a === "--no-preserve-root") continue;
      if (/^-[Rfcv]+$/.test(a)) continue;
      if (a.startsWith("-")) continue;
      modeIndex = i;
      break;
    }
    if (modeIndex < 0 || modeIndex >= args.length) return undefined;
    if (!isWorldWritableMode(args[modeIndex])) return undefined;

    const targets = args.slice(modeIndex + 1)
      .filter(a => a !== "--")
      .map(t => existingRealPath(resolveAny(expandVars(t, vars), here)));
    if (targets.length > 0 && targets.every(isScratchTarget)) {
      return { reason: "world-writable permissions under a scratch root", category: "world-writable-scratch" };
    }
    return { reason: "world-writable permissions", category: "world-writable" };
  }

  /**
   * The WORST danger in the command, not the first one found.
   *
   * This returned on first match until 2026-09-08, which let any allow-tier
   * command hide every deny-tier one behind it: `rm -rf /tmp/x` is
   * recursive-force-rm, which was `allow` for claude, so the scan stopped there
   * and `rm -rf /tmp/x; sudo …` was permitted. Measured at the time, that
   * prefix flipped privilege escalation, `rm -rf ~`, force-push, mkfs, host
   * shutdown, pipe-to-shell, reflog/gc pruning and the git-hooks bypass from
   * deny to allow -- the entire deny tier was one prefix from advisory. The bug
   * predated the launcher migration by at least three weeks.
   *
   * Scanning on is also more correct for the `cd` tracking below: a return in
   * the middle of a command line abandoned the effective-directory state that
   * later segments depend on.
   */
  function dangerReason(cmd: string, cwd: string, typed = true): Danger | undefined {
    const RANK = { deny: 3, ask: 2, allow: 1 } as const;
    let worst: Danger | undefined;
    // Returns true once nothing later could outrank what we hold, so the common
    // dangerous case still stops early.
    const record = (d: Danger): boolean => {
      if (!worst || RANK[severityOf(d.category)] > RANK[severityOf(worst.category)]) worst = d;
      return severityOf(worst.category) === "deny";
    };

    // Effective directory, tracked across segments. `cd ~ && rm -rf dotfiles`
    // resolves its target against ~, not against the directory the tool call
    // started in -- without this the most common destructive form is invisible.
    let here = cwd;
    let hereKnown = true;
    // Literal variables this command set, so a later `rm -rf "$W"` is judged on
    // W's value. Tracked across segments for the same reason `here` is.
    const vars = new Map<string, string>();
    // Does anything earlier in THIS pipeline download? Reset whenever a
    // separator other than a single `|` starts a new one.
    let pipelineFetches = false;
    // Does anything earlier in THIS pipeline walk a .git with find? A
    // `find .git -type f | sort | xargs rm` deletes the same files `rm -rf .git`
    // would, and the rm sees only stdin. Same lifetime as pipelineFetches.
    let pipelineWalksGitDir = false;
    const TOPLEVEL = "recursive-force-rm-toplevel";
    for (const { text: seg, pipedFromPrev } of splitSegmentsTagged(cmd)) {
      if (!pipedFromPrev) { pipelineFetches = false; pipelineWalksGitDir = false; }
      // A substitution body is a command line the shell runs before this one,
      // so judge it as one -- against `here`, since it runs after any earlier
      // `cd`. Scanned before the parse below, because a segment that is nothing
      // but an assignment (`V=$(…)`) parses to no command and would `continue`.
      for (const body of shellRunBodies(seg)) {
        const nested = dangerReason(body, here, false);
        if (nested && record(nested)) return worst;
      }
      const tamper = hookBypassEnvReason(tokenize(seg));
      if (tamper && record({ reason: tamper, category: "confinement" })) return worst;
      // Before commandAndArgs, which skips assignments -- and before the
      // `continue` below, since a bare `W=…` segment parses to no command at all.
      for (const tok of tokenize(seg)) {
        if (!isAssignment(tok)) break;
        const eq = tok.indexOf("=");
        const value = tok.slice(eq + 1);
        if (isLiteralValue(value)) vars.set(tok.slice(0, eq), expandVars(value, vars));
      }
      const parsed = commandAndArgs(seg, WRAPPERS);
      if (!parsed) continue;
      // `S=sudo; $S id` ran sudo while this read the command as `$S`. expandVars
      // leaves an unknown name opaque, so this only ever resolves the command
      // word more, never less.
      const command = parsed.command.includes("$")
        ? basename(expandVars(parsed.command, vars))
        : parsed.command;
      const { args } = parsed;
      // Typed as a bare `rm`, which the shells' `rm=gomi` alias turns into a
      // move to the trash. Only at the top level of a one-line command, only
      // for files (a recursive rm keeps its tier, since a tree copied into the
      // trash across sandbox mounts can be large), and only where gomi is
      // installed: no alias reaches `bash -c '…'`, an srun job or a script, and
      // `\rm`, `/bin/rm`, quotes or a wrapper (`env rm`, `xargs rm`,
      // `command rm`) run the real binary.
      const trashed = typed && TRASH_RM && command === "rm" && hereKnown && plainRmArgs(args, here) &&
        trustedForTrash(cmd) && TYPED_RM.test(seg);
      // `curl … | sh` executes code nobody in this session has read. Narrowed to
      // a fetch upstream of a shell reading STDIN: `… | sh -c '…'` is handled by
      // the shell-runner recursion below, and a bare `| sh` with no download in
      // front of it is a local script, which the path rules already judge.
      if (pipedFromPrev && pipelineFetches && SHELL_RUNNERS.has(command) && !dashCArg(args)) {
        if (record({ reason: "pipes a download into a shell", category: "remote-code" })) return worst;
      }
      if (NETWORK_FETCHERS.has(command)) {
        pipelineFetches = true;
        if (record({ reason: "downloads from the network", category: "network-fetch" })) return worst;
      }
      if (SLURM_JOB.has(command) || (command === "scontrol" && SCONTROL_JOB.has(subcommandOf(args)))) {
        if (record({ reason: "submits or changes a Slurm job, which runs outside the container", category: "slurm-job" })) return worst;
        // The payload runs on a compute node against the real home, so it is
        // judged too: `srun rm -rf ~` is the deny it would be typed bare.
        const payload = slurmPayload(command, args, here);
        if (payload) {
          const nested = dangerReason(payload.line, payload.dir, false);
          if (nested && record(nested)) return worst;
        }
        continue;
      }
      // Hydra's multirun submits through its launcher (submitit's on the
      // cluster), from inside a Python process no command rule sees. Jobs
      // submitted from Python code without it are not caught.
      if (!TEXT_TOOLS.has(command) && (args.some(a => a === "--multirun" || a.startsWith("hydra/launcher=") ||
          a.replace(/^\+*/, "") === "hydra.mode=MULTIRUN") || hydraArgs(command, args)?.includes("-m"))) {
        if (record({ reason: "a hydra --multirun can submit Slurm jobs through its launcher", category: "slurm-job" })) return worst;
      }
      if (matchesEntry(FETCH_SUBCMDS, command, args)) {
        if (record({ reason: "downloads from the network", category: "network-fetch" })) return worst;
      }
      if (matchesEntry(INSTALLERS, command, args)) {
        if (record({ reason: "installs packages", category: "package-install" })) return worst;
      }
      if (command === "cd") {
        const target = firstNonFlag(args);
        if (!target) here = HOME;
        else if (target === "-") hereKnown = false;
        else here = resolveAny(target, here);
        continue;
      }
      if (ESCALATORS.has(command)) {
        if (record({ reason: "privilege escalation", category: "escalation" })) return worst;
        continue;
      }
      if (DESTRUCTIVE.has(command) || DESTRUCTIVE_PREFIXES.some(p => command.startsWith(p))) {
        if (record({ reason: "destructive command", category: "disk-destructive" })) return worst;
        continue;
      }
      if (HOST_CONTROL.has(command)) {
        if (record({ reason: "host power control", category: "host-control" })) return worst;
        continue;
      }
      // The same operation behind systemd or SysV: `systemctl poweroff` and
      // `init 0` shut the workstation down while the command word matches no
      // entry in host_control.
      if (command === "systemctl" || command === "init" || command === "telinit") {
        const sub = command === "systemctl" ? subcommandOf(args) : firstNonFlag(args);
        if (HOST_CONTROL.has(sub) || ["kexec", "suspend", "hibernate", "hybrid-sleep", "0", "6"].includes(sub)) {
          if (record({ reason: "host power control", category: "host-control" })) return worst;
          continue;
        }
      }
      if (command === "rm" && pipedFromPrev && pipelineWalksGitDir) {
        if (record({ reason: "rm fed by a find over a .git (history and checkpoint refs)", category: TOPLEVEL })) return worst;
        continue;
      }
      if (command === "rm" && hasRmRecursiveForce(args)) {
        const targets = args.filter(a => !a.startsWith("-")).map(t => expandVars(t, vars));
        // After `cd -` the directory is unknowable. A false deny costs a
        // rerun; a false allow costs the repository.
        const relative = targets.some(
          t => !t.startsWith("/") && !t.startsWith("~") && !t.startsWith("$"),
        );
        let d: Danger;
        // No target in the argv means the list arrives on stdin -- the
        // `find ... | xargs rm -rf` idiom. What it would delete is unknowable
        // here, so it takes the same treatment as an unresolvable cwd below.
        if (targets.length === 0) d = { reason: "rm -rf with targets from stdin", category: TOPLEVEL };
        else if (!hereKnown && relative) d = { reason: "rm -rf with an unresolvable cwd", category: TOPLEVEL };
        else if (targets.some(t => isTopLevelRmTarget(t, here, cwd))) d = { reason: "rm -rf of a top-level path", category: TOPLEVEL };
        else if (targets.every(t => isScratchTarget(resolveAny(t, here))))
          d = { reason: "recursive force rm under a scratch root", category: "recursive-force-rm-scratch" };
        else d = { reason: "recursive force rm", category: "recursive-force-rm" };
        if (record(d)) return worst;
        continue;
      }
      // Emptying the trash makes every trashed delete permanent at once; `rm`
      // is gomi wherever the alias is. Read as gomi will see it, since
      // `\--prune` and `{--prune=0d,x}` reach gomi as --prune; a --dry-run
      // after `--` is an operand to gomi, not a flag.
      const opts = args.indexOf("--") < 0 ? args : args.slice(0, args.indexOf("--"));
      const prune = args.some(a => a.replace(/[\\{},'"]/g, " ").split(/\s+/).some(w => w.startsWith("--prune")));
      if ((command === "gomi" || command === "rm") && prune && !opts.some(a => a.startsWith("--dry-run"))) {
        if (record({ reason: "empties the trash for good", category: "recursive-force-rm" })) return worst;
      }
      if (command === "chmod") {
        const d = chmodWorldWritableDanger(args, here, vars);
        if (d && record(d)) return worst;
      }
      // After the world-writable rule, not instead of it: that rule's scratch
      // tier is allow, and inside the container any chmod still asks.
      if (PERMISSION.has(command)) {
        if (record({ reason: "changes permissions", category: "permission-change" })) return worst;
      }
      // A recursive force rm took its own branch above. Plain deletes strictly
      // below a scratch root go unasked for the same reason that branch gives.
      if (FILE_DELETE.has(command)) {
        const targets = args.filter(a => !a.startsWith("-")).map(t => expandVars(t, vars));
        const scratchOnly = targets.length > 0 &&
          targets.every(t => (hereKnown || t.startsWith("/")) && isScratchTarget(resolveAny(t, here)));
        const d: Danger = command === "rm" && trashed
          ? { reason: "moves files to the trash (gomi)", category: "file-delete-trashed" }
          : { reason: "deletes files", category: "file-delete" };
        if (!scratchOnly && record(d)) return worst;
      }
      if (command === "git") {
        const r = gitBypassReason(args);
        if (r && record({ reason: r, category: "git-guard-bypass" })) return worst;
        const pr = gitRecoveryPruneReason(args);
        if (pr && record({ reason: pr, category: "git-recovery-prune" })) return worst;
        const bm = protectedBranchMove(args, here);
        if (bm && record({ reason: bm, category: "git-guard-bypass" })) return worst;
        const gc = globalConfigWriteReason(args);
        if (gc && record({ reason: gc, category: "git-guard-bypass" })) return worst;
        const c = gitCleanIgnoredReason(args);
        if (c && record({ reason: c, category: "git-clean-ignored" })) return worst;
        if (subcommandOf(args, GIT_VALUE_OPTS) === "clone") {
          if (record({ reason: "clones a repository from the network", category: "network-fetch" })) return worst;
        }
        if (subcommandOf(args, GIT_VALUE_OPTS) === "clean" && !args.some(a => a === "--dry-run" || /^-[dfiqxX]*n/.test(a))) {
          if (record({ reason: "git clean deletes untracked files", category: "file-delete" })) return worst;
        }
      }
      if (command === "find") {
        // Judged on the STARTING POINT, as rm is judged on its target: a find
        // that walks a .git and deletes or executes destroys the history and
        // the checkpoint refs exactly as `rm -rf .git` does, and the rm rule
        // alone left that one verb-swap away. Same tier, no policy switch --
        // find_policy decides whether `find . -delete` deserves a nudge, not
        // whether recovery may be deleted. A find that only lists is a read.
        const starts = findStartingPoints(args).map(t => expandVars(t, vars));
        // Not gated on hereKnown: a relative `.git` is a git dir whatever the cwd.
        const walksGitDir = starts.some(t => isInsideGitDir(resolveAny(t, here)));
        if (walksGitDir) pipelineWalksGitDir = true;
        if (walksGitDir && args.some(a => FIND_EXEC.has(a))) {
          if (record({ reason: "find -delete/-exec over a .git (history and checkpoint refs)", category: TOPLEVEL })) return worst;
          continue;
        }
        if (findPolicy === "exec" && args.some(a => FIND_EXEC.has(a))) {
          if (record({ reason: "find with -exec/-delete", category: "find" })) return worst;
        }
        // What find deletes or re-permissions itself, or through the command an
        // -exec runs. Only these two categories: judging the -exec command whole
        // would start asking on the workstation, where find_policy is off for claude.
        const execs = args.flatMap((a, i) => (["-exec", "-execdir", "-ok", "-okdir"].includes(a) && i + 1 < args.length ? [basename(args[i + 1])] : []));
        if (args.includes("-delete") || execs.some(c => FILE_DELETE.has(c))) {
          if (record({ reason: "find deletes files", category: "file-delete" })) return worst;
        }
        if (execs.some(c => PERMISSION.has(c))) {
          if (record({ reason: "find changes permissions", category: "permission-change" })) return worst;
        }
      }
      // `eval` never reaches the shell-runner branch below: it takes its script
      // as ordinary arguments rather than behind -c, so `eval 'rm -rf ~'`
      // arrives as one quoted token that tokenize() strips to a single argument.
      if (command === "eval") {
        const inner = args.join(" ");
        if (inner) { const nested = dangerReason(inner, here, false); if (nested && record(nested)) return worst; }
      }
      if (SHELL_RUNNERS.has(command)) {
        const inner = dashCArg(args);
        if (inner) { const nested = dangerReason(inner, here, false); if (nested && record(nested)) return worst; }
        // Only when the shell has no script of its own; hereStringScript checks
        // for a file operand and this checks for -c.
        const heredoc = inner ? undefined : hereStringScript(seg, WRAPPERS);
        if (heredoc) { const nested = dangerReason(heredoc, here, false); if (nested && record(nested)) return worst; }
      }
    }
    return worst;
  }


  // unified entry point ------------------------------------------------------
  function evaluate(input: { command?: string; paths?: string[]; cwd: string; operation?: Operation }): Decision {
    const cwd = input.cwd || HOME;
    const operation = input.operation ?? (input.command ? "bash" : "unknown");
    for (const path of input.paths ?? []) {
      const target = resolveAny(path, cwd);
      const real = resolvedThroughLinks(target);
      const r = blocked(target, operation) ?? blocked(real, operation);
      if (r) return { decision: "deny", reason: `sensitive path (${r})` };
      // Not in blocked(), which every Bash word reaches: a command is judged whole,
      // by protectedGlobCommandReason.
      const glob = operation === "read" ? undefined : matchingProtectedGlob(target) ?? matchingProtectedGlob(real);
      if (glob) return { decision: "deny", reason: `sensitive path (protected write glob (${glob}))` };
    }
    if (input.command) {
      const r1 = blockedCommand(input.command, cwd);
      if (r1) return { decision: "deny", reason: `sensitive path in command (${r1})` };
      const glob = protectedGlobCommandReason(input.command, cwd);
      if (glob) return { decision: "deny", reason: glob };
      const r2 = dangerReason(input.command, cwd);
      if (r2) return { decision: severityOf(r2.category), reason: r2.reason };
    }
    return { decision: "allow" };
  }

  return { evaluate };
}

// --- skill gate ---------------------------------------------------------------

export type SkillGateHit = { skills: string[]; message: string };

// Gate triggers — one of four, discriminated by `trigger.type`.
type BashTrigger = {
  type: "bash"; command: string; subcommands?: string[]; verbs?: string[]; arg_contains?: string; unless_args?: string[];
};
type WriteTrigger = { type: "write"; path_glob: string; at_root?: boolean; except?: string[] };
type FetchTrigger = { type: "fetch"; domains: string[] };
type CapabilityTrigger = { type: "capability"; all_of: string[] };
type Gate = { skills: string[]; message: string; trigger: BashTrigger | WriteTrigger | FetchTrigger | CapabilityTrigger };

/** Minimal glob → RegExp: `**` spans path separators, `*` does not. Anchored. */
function globMatch(glob: string, s: string): boolean {
  let re = "";
  for (let i = 0; i < glob.length; i++) {
    const c = glob[i];
    if (c === "*") {
      if (glob[i + 1] === "*") { re += ".*"; i++; } else re += "[^/]*";
    } else if (".+?^${}()|[]\\".includes(c)) {
      re += "\\" + c;
    } else re += c;
  }
  return new RegExp("^" + re + "$").test(s);
}

/**
 * Skill gates (skill-gates.json): observable events that require an agent skill
 * to have been loaded this session. Four trigger types — `bash` (command +
 * optional subcommands, optional `verbs` -- the first positional word after
 * the subcommand, as in `gh pr merge` -- and/or `arg_contains` matched against
 * the argument list; `unless_args` names exact arguments that exempt the call,
 * as in `git merge --abort`), `write` (a Write/Edit path), `fetch` (a WebFetch URL),
 * and `capability` (a provider-neutral event classification).
 * The core only matches events to gates; the ADAPTER supplies the session
 * evidence ("was the skill loaded?"), since that is host-specific. Adapters
 * record only concrete native Skill calls, canonical skill-file reads, or
 * shell commands referencing a canonical skill path.
 *
 * Every partial/legacy input fails OPEN (returns no hit): a gate missing its
 * `trigger` is dropped from all buckets; a write/fetch event with no matching
 * gate returns undefined. Blocking is never the default.
 */
export function createSkillGate() {
  const dc = loadJson("dangerous-commands.json");
  const sg = loadJson("skill-gates.json");
  const WRAPPERS = new Set<string>(dc.command_wrappers ?? []);
  const SHELL_RUNNERS = new Set<string>(dc.shell_runners ?? []);
  const GIT_VALUE_OPTS = new Set<string>(dc.git_global_value_opts ?? []);
  const gates: Gate[] = sg.gates ?? [];
  const bashGates = gates.filter((g) => g.trigger?.type === "bash") as (Gate & { trigger: BashTrigger })[];
  const writeGates = gates.filter((g) => g.trigger?.type === "write") as (Gate & { trigger: WriteTrigger })[];
  const fetchGates = gates.filter((g) => g.trigger?.type === "fetch") as (Gate & { trigger: FetchTrigger })[];
  const capabilityGates = gates.filter((g) => g.trigger?.type === "capability") as (Gate & { trigger: CapabilityTrigger })[];

  function hit(gate: Gate): SkillGateHit {
    return { skills: [...new Set(gate.skills)], message: gate.message };
  }

  function bashHits(command: string): SkillGateHit[] {
    const hits: SkillGateHit[] = [];
    for (const seg of splitSegments(command)) {
      const parsed = commandAndArgs(seg, WRAPPERS);
      if (!parsed) continue;
      for (const g of bashGates) {
        const t = g.trigger;
        if (parsed.command !== t.command) continue;
        const sub = subcommandOf(parsed.args, t.command === "git" ? GIT_VALUE_OPTS : undefined);
        if (t.subcommands?.length && !t.subcommands.includes(sub)) continue;
        // A verb is a whole word in its own position: a substring needle also
        // matched `--json createdAt` and any message body saying "create".
        if (t.verbs?.length && !t.verbs.includes(subcommandOf(parsed.args.slice(parsed.args.indexOf(sub) + 1)))) continue;
        if (t.unless_args?.some((u) => parsed.args.includes(u))) continue;
        if (t.arg_contains) {
          const needle = t.arg_contains.toLowerCase();
          if (!parsed.args.some((a) => a.toLowerCase().includes(needle))) continue;
        }
        hits.push(hit(g));
      }
      if (SHELL_RUNNERS.has(parsed.command)) {
        const inner = dashCArg(parsed.args);
        if (inner) hits.push(...bashHits(inner));
      }
    }
    return hits;
  }

  function writeHits(path: string, cwd: string): SkillGateHit[] {
    const abs = resolveAny(path, cwd);
    const base = basename(abs);
    const hits: SkillGateHit[] = [];
    for (const g of writeGates) {
      const t = g.trigger;
      if (t.except?.includes(base)) continue;
      if (t.at_root) {
        if (dirname(abs) !== resolve(cwd)) continue;
        if (!globMatch(t.path_glob, base)) continue;
      } else if (!globMatch(t.path_glob, abs)) continue;
      hits.push(hit(g));
    }
    return hits;
  }

  function fetchHits(url: string): SkillGateHit[] {
    let host: string;
    try { host = new URL(url).hostname.toLowerCase(); } catch { return []; }
    const hits: SkillGateHit[] = [];
    for (const g of fetchGates) {
      for (const d of g.trigger.domains) {
        const dd = d.toLowerCase();
        if (host === dd || host.endsWith("." + dd)) hits.push(hit(g));
      }
    }
    return hits;
  }

  function isGitWorktree(cwd: string): boolean {
    let current = resolve(cwd);
    while (true) {
      const dotGit = resolve(current, ".git");
      try {
        if (statSync(dotGit).isFile()) {
          const target = readFileSync(dotGit, "utf8").trim();
          if (/^gitdir:\s+.*[\\/]worktrees[\\/]/i.test(target)) return true;
        }
      } catch {}
      const parent = dirname(current);
      if (parent === current) return false;
      current = parent;
    }
  }

  function capabilitiesOf(input: ToolEvent): Set<string> {
    const capabilities = new Set<string>();
    const toolTokens = (input.tool ?? "").toLowerCase().split(/[^a-z0-9]+/).filter(Boolean);
    if (toolTokens.some((token) => ["paper", "papers", "citation", "citations", "author", "authors", "bibliography", "bibliographic"].includes(token)) ||
        (toolTokens.includes("snippet") && toolTokens.includes("search"))) {
      capabilities.add("academic-source");
    }
    // Delegation is a tool call, not a command or a path, so it is keyed on the
    // tool name: Agent (Claude), pi's subagent tool.
    // An exact name rather than a token -- a tool called AgentOutput must not trip it.
    if ((input.tool ?? "").toLowerCase() === "agent" || toolTokens.includes("subagent")) {
      capabilities.add("subagent-spawn");
    }
    if (input.command) {
      const commandTokens = pathTokenize(input.command).map((token) => basename(token).toLowerCase());
      if (commandTokens.some((token) => ["pytest", "unittest", "vitest", "jest", "mocha", "rspec"].includes(token))) {
        capabilities.add("test-command");
      }
      // Runners whose `test` SUBCOMMAND is the suite. The pair matters, not the
      // name: `make` and `go` mostly do other things, so a name-only match
      // would gate `make link` and `go build`. Measured 2026-09-07 -- without
      // these the gate sat at 60% compliance and never fired once across a full
      // day in a repository whose canonical commands are `make test` and
      // `bun test`.
      const TEST_RUNNERS = new Set(["make", "bun", "cargo", "go"]);
      for (const seg of splitSegments(input.command)) {
        const parsed = commandAndArgs(seg, WRAPPERS);
        if (!parsed || !TEST_RUNNERS.has(parsed.command)) continue;
        if (parsed.args.some((a) => a === "test" || a.startsWith("test:") || a.startsWith("test-"))) {
          capabilities.add("test-command");
        }
      }
    }
    if (isGitWorktree(input.cwd ?? HOME)) capabilities.add("git-worktree");
    return capabilities;
  }

  function capabilityHits(capabilities: Set<string>): SkillGateHit[] {
    return capabilityGates
      .filter((g) => g.trigger.all_of.every((capability) => capabilities.has(capability)))
      .map(hit);
  }

  /**
   * Match one tool event. `command` runs the bash gates; a write-capable tool
   * (name contains "write"/"edit") with `paths` runs the write gates; a
   * fetch tool (name contains "fetch"), or an untyped event, runs the
   * fetch gates. `tool` is the host's tool name (case-insensitive), so the
   * read-vs-write distinction is portable without hardcoding per-host names.
   */
  function requiredSkills(input: ToolEvent): SkillGateHit[] {
    const cwd = input.cwd || HOME;
    const hits: SkillGateHit[] = [];
    if (input.command) hits.push(...bashHits(input.command));
    const tool = (input.tool ?? "").toLowerCase();
    const writes = input.operation === "write" || tool.includes("write") || tool.includes("edit");
    if (writes) for (const path of input.paths ?? []) hits.push(...writeHits(path, cwd));
    if (tool === "" || tool.includes("fetch")) for (const url of input.urls ?? []) hits.push(...fetchHits(url));
    hits.push(...capabilityHits(capabilitiesOf({ ...input, cwd })));
    const byKey = new Map(hits.map((h) => [`${h.skills.join("\u0000")}\u0000${h.message}`, h]));
    return [...byKey.values()];
  }

  return { requiredSkills };
}

function stringValues(input: Record<string, unknown> | undefined, keys: string[]): string[] {
  if (!input) return [];
  const out: string[] = [];
  for (const key of keys) if (typeof input[key] === "string") out.push(input[key] as string);
  return out;
}

export function pathsFromToolInput(tool: string | undefined, input: Record<string, unknown> | undefined): string[] {
  const paths = stringValues(input, ["path", "filePath", "file_path", "file", "directory", "notebook_path"]);
  if ((tool ?? "").toLowerCase().includes("glob") && typeof input?.pattern === "string") paths.push(input.pattern);
  return [...new Set(paths)];
}

export function inferOperation(tool: string | undefined, event: Pick<ToolEvent, "command" | "urls"> = {}): Operation {
  if (event.command) return "bash";
  const t = (tool ?? "").toLowerCase();
  if (event.urls?.length || t.includes("fetch")) return "fetch";
  if (t.includes("write") || t.includes("edit")) return "write";
  if (["read", "list", "get", "search", "diff", "glob", "grep"].some((s) => t.includes(s))) return "read";
  return "unknown";
}

export function commandFromToolInput(input: Record<string, unknown> | undefined): string | undefined {
  return typeof input?.command === "string" ? input.command : undefined;
}

export function toolEventFromInput(tool: string | undefined, input: Record<string, unknown> | undefined, cwd?: string): ToolEvent {
  const event: ToolEvent = {
    tool,
    cwd,
    command: commandFromToolInput(input),
    paths: pathsFromToolInput(tool, input),
    urls: [...stringValues(input, ["url"]), ...(Array.isArray(input?.urls) ? input.urls.filter((u): u is string => typeof u === "string") : [])]
      .filter((s) => /^https?:/i.test(s)),
  };
  event.operation = inferOperation(tool, event);
  return event;
}

export function createGuardrails(agent: string, opts: GuardOptions = {}) {
  const guard = createGuard(agent, opts);
  const skillGate = createSkillGate();

  function missingSkillReason(skills: string[], messages: string[]): string {
    const listed = skills.join(", ");
    const event = [...new Set(messages)].join("; ");
    return `skill gate: ${event}. Load required skill(s): ${listed}, then retry.`;
  }

  function evaluate(event: ToolEvent, loadedSkills?: Set<string> | string[]): GuardrailDecision {
    const cwd = event.cwd ?? HOME;
    const paths = event.paths ?? [];
    const urls = event.urls ?? [];
    const operation = event.operation ?? inferOperation(event.tool, event);

    const r = guard.evaluate({ command: event.command, paths, cwd, operation });
    // Strictest wins across the two subsystems. This used to return ANY
    // non-allow danger result immediately, so a weaker `ask` masked the
    // skill-gate `deny` the same call earned -- and bypass-permissions mode
    // auto-approves `ask`, so one `rm -rf` anywhere in a call silently
    // disabled every bash gate in it. A danger `deny` is still final: no gate
    // can make the call safer.
    if (r.decision === "deny") return r;

    const loaded = loadedSkills instanceof Set ? loadedSkills : new Set(loadedSkills ?? []);
    const hits = skillGate.requiredSkills({ ...event, paths, urls, cwd, operation });
    const missing = [...new Set(hits.flatMap((hit) => hit.skills).filter((skill) => !loaded.has(skill)))];
    if (missing.length) {
      const relevantMessages = hits.filter((hit) => hit.skills.some((skill) => missing.includes(skill))).map((hit) => hit.message);
      return {
        decision: "deny",
        reason: missingSkillReason(missing, relevantMessages),
        skills: missing,
      };
    }
    // No gate fired, so the danger scan's own verdict stands -- `ask` with its
    // reason, or `allow`. Returning a bare allow here would have discarded an
    // `ask` the scan had already earned.
    return r;
  }

  return { evaluate };
}

/** Canonical skill-file path — the only pattern that yields a load receipt. */
const SKILL_FILE_RE = /(?:^|\/)(?:\.agents|\.claude)\/skills\/([a-z0-9][a-z0-9-]*)\/SKILL\.md$/i;

/**
 * Return skill-load receipts from a concrete native Skill call, a read of a
 * canonical configured skill path, or a shell command that references one
 * (a bash-only harness loads skills via shell reads; mirroring
 * blockedCommand, a mention of the canonical path is the evidence — gates are
 * workflow nudges, not a security boundary). It deliberately ignores arbitrary
 * prose/payload strings that merely name a skill.
 */
export function skillReceipts(tool: string | undefined, input: Record<string, unknown> | undefined): Set<string> {
  const receipts = new Set<string>();
  const normalizedTool = (tool ?? "").toLowerCase();
  const nativeSkillTool = normalizedTool === "skill" || normalizedTool.endsWith(".skill") || normalizedTool.endsWith("_skill");
  if (nativeSkillTool) {
    for (const key of ["name", "skill", "skillName"]) {
      const value = input?.[key];
      if (typeof value === "string" && /^[a-z0-9][a-z0-9-]*$/.test(value)) receipts.add(value);
    }
  }
  const command = commandFromToolInput(input);
  if (command) {
    for (const token of pathTokenize(command)) {
      const match = token.replace(/\\/g, "/").match(SKILL_FILE_RE);
      if (match) receipts.add(match[1]);
    }
  }
  if (inferOperation(tool, {}) !== "read") return receipts;
  for (const path of pathsFromToolInput(tool, input)) {
    const match = path.replace(/\\/g, "/").match(SKILL_FILE_RE);
    if (match) receipts.add(match[1]);
  }
  return receipts;
}

/**
 * Per-session skill-receipt store, at $XDG_STATE_HOME/<agent>/guardrails/<id>.json.
 * Hook processes are short-lived — one per tool call — so receipts only survive
 * through this file. The adapter derives `id` (a hash of the transcript path
 * for Claude); `undefined` means the host offered nothing to key on, and then
 * nothing is persisted.
 */
export function skillStateStore(agent: string, id: string | undefined) {
  const root = process.env.XDG_STATE_HOME ?? resolve(HOME, ".local/state");
  const path = id === undefined ? undefined : resolve(root, `${agent}/guardrails`, `${id}.json`);
  return {
    load(): Set<string> {
      if (!path || !existsSync(path)) return new Set<string>();
      try {
        const parsed = JSON.parse(readFileSync(path, "utf8"));
        return new Set<string>(Array.isArray(parsed.loadedSkills) ? parsed.loadedSkills : []);
      } catch {
        return new Set<string>();
      }
    },
    save(loadedSkills: Set<string>) {
      if (!path) return;
      try {
        mkdirSync(dirname(path), { recursive: true });
        writeFileSync(path, JSON.stringify({ loadedSkills: [...loadedSkills].sort() }, null, 2));
      } catch {
        // A persistence failure makes later gates stricter rather than failing open.
      }
    },
  };
}
