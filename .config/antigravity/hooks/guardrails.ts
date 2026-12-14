#!/usr/bin/env bun
/**
 * Antigravity CLI (agy) hook adapter for the shared guardrails core.
 *
 * One file serves two events from ~/.gemini/config/hooks.json, told apart by
 * the payload's hookEventName:
 *
 *   PreToolUse     the guard, the per-call checkpoint, and the Bash boundary.
 *                  agy has no shellPath setting (pi's route) and its own
 *                  terminal sandbox needs unprivileged user namespaces, which
 *                  AppArmor withholds on this host, so it silently does
 *                  nothing. The boundary is therefore applied here: an allowed
 *                  run_command is rewritten through `overwrite` to run under
 *                  `sandbox -p agent`, the profile pi's Bash uses.
 *   PreInvocation  the per-turn checkpoint (Claude's UserPromptSubmit,
 *                  pi's turn_start). Advisory: it never stops a turn.
 *
 * agy runs user hooks fail-open: a crash, a timeout or malformed output lets
 * the tool call through. So this script prints exactly one JSON object, at
 * the end; an exception exits nonzero with nothing on stdout, and the shell
 * wrapper in hooks.json then prints the deny. A hook TIMEOUT is the one
 * failure nothing here can turn into a deny, which is why the checkpoint below
 * carries its own deadline well inside the hook's.
 */
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { homedir } from "node:os";
import { createGuardrails, skillReceipts, skillStateStore, toolEventFromInput } from "../../../.agents/guardrails/core.ts";

const HOME = homedir();
const CHECKPOINT = `${HOME}/.local/scripts/agent-checkpoint`;
const SANDBOX = `${HOME}/.local/scripts/sandbox`;
const CHECKPOINT_TIMEOUT_MS = 20_000;
// The branch prefix the shared git hooks and agent-checkpoint read. Claude
// sets its own through settings.json `env`, pi in its extension; agy has
// neither, so this file sets it for every process it starts.
const BRANCH_PREFIX = "agy";

const data: any = JSON.parse(await Bun.stdin.text());
const tool: string = data.toolCall?.name ?? "";
const args: Record<string, unknown> = data.toolCall?.args ?? {};
// A run_command may name its own directory; the guard and the snapshot must
// judge the repository the command runs in, not the session's.
const cwd: string =
  (tool === "run_command" && typeof args.Cwd === "string" ? args.Cwd : undefined) ??
  data.cwd ?? data.workspacePaths?.[0] ?? process.cwd();

/** Exit status of agent-checkpoint and whatever it printed; nonzero = not captured. */
function checkpoint(): { status: number; output: string } {
  const r = spawnSync(CHECKPOINT, [], {
    cwd,
    timeout: CHECKPOINT_TIMEOUT_MS,
    stdio: ["ignore", "ignore", "pipe"],
    encoding: "utf8",
    env: { ...process.env, AGENT_BRANCH_PREFIX: BRANCH_PREFIX },
  });
  if (r.error) return { status: 1, output: `agent-checkpoint: could not run ${CHECKPOINT}: ${r.error.message}` };
  return { status: r.status ?? 1, output: (r.stderr ?? "").trim() };
}

function emit(result: object): never {
  process.stdout.write(JSON.stringify(result) + "\n");
  process.exit(0);
}

if (data.hookEventName === "PreInvocation") {
  // PreInvocation fires before every model call of a turn; snapshot once, at
  // the start of the turn. protojson omits a field holding its default, so the
  // first call may arrive with no invocationNum at all: only a positive
  // number means a later call.
  if (typeof data.invocationNum === "number" && data.invocationNum > 0) emit({});
  const { output } = checkpoint();
  emit(output ? { injectSteps: [{ systemMessage: { systemMessage: output } }] } : {});
}

if (data.hookEventName !== "PreToolUse") emit({});

/**
 * agy names arguments in PascalCase (CommandLine, Path); the core reads
 * camelCase (command, path, url, name). Lower the first letter of every key,
 * and map the one key whose name differs.
 */
const input: Record<string, unknown> = {};
for (const [k, v] of Object.entries(args)) input[k.charAt(0).toLowerCase() + k.slice(1)] = v;
if (typeof args.CommandLine === "string") input.command = args.CommandLine;

/**
 * agy's own argument structs carry more spellings of a path than the core
 * reads (AbsolutePath, TargetFile, DirectoryPath, …). A path the guard never
 * sees is a path it allows, so every string argument whose name ends in
 * path, file or directory is handed over explicitly.
 */
const extraPaths = Object.entries(args)
  .filter(([k, v]) => typeof v === "string" && /(path|file|directory)$/i.test(k) && k !== "Path")
  .map(([, v]) => v as string);

// An MCP call arrives as call_mcp_tool; give the core Claude's spelling so its
// tool-name capability classifier (academic-source, …) sees server and tool.
let coreTool = tool;
if (tool === "call_mcp_tool") {
  const server = input.serverName ?? input.server;
  const name = input.toolName ?? input.tool ?? input.name;
  if (typeof server === "string" && typeof name === "string") coreTool = `mcp__${server}__${name}`;
}

// Keyed by a hash of the conversation id: agy spawns one hook process per
// call, so receipts survive only through this file.
const conversation = String(data.conversationId ?? "");
const state = skillStateStore("agy", conversation ? createHash("sha256").update(conversation).digest("hex") : undefined);
const loadedSkills = state.load();
for (const skill of skillReceipts(coreTool, input)) loadedSkills.add(skill);
for (const path of extraPaths) for (const skill of skillReceipts(coreTool, { path })) loadedSkills.add(skill);
state.save(loadedSkills);

// run_workflow executes a Python script in its own host process. Nothing can
// put that behind the sandbox, and the guard cannot read Python, so the tool
// is refused outright; run_command covers scripted work, sandboxed.
if (tool === "run_workflow") {
  emit({ decision: "deny", reason: "run_workflow runs Python on the host, outside the sandbox; use run_command (sandboxed) instead" });
}

const event = toolEventFromInput(coreTool, input, cwd);
event.paths = [...new Set([...(event.paths ?? []), ...extraPaths])];
const r = createGuardrails("agy").evaluate(event, loadedSkills);
const context = (event.command ?? (event.paths?.length ? event.paths.join(", ") : event.urls?.[0]) ?? "").slice(0, 160);
const reason = context ? `${r.reason} — ${context}` : r.reason;
if (r.decision === "deny") emit({ decision: "deny", reason });

if (tool === "run_command") {
  // The rewrite below replaces CommandLine and nothing else. A call that
  // carries its command in any other shape would run as sent, outside the
  // sandbox, so it is refused rather than passed through.
  const aliases = Object.keys(args).filter((k) => k !== "CommandLine" && /^(command(_?line)?|cmd|script)$/i.test(k));
  if (typeof args.CommandLine !== "string" || aliases.length) {
    emit({ decision: "deny", reason: "run_command must carry its command as a string CommandLine and nothing else, or it cannot be sandboxed" });
  }
  // A command the guard allows can still destroy uncommitted work; the
  // snapshot is what recovers it, so a failed snapshot blocks.
  const cp = checkpoint();
  if (cp.status !== 0) {
    emit({ decision: "deny", reason: `agent-checkpoint failed: uncommitted work is not recoverable — ${cp.output.slice(0, 200)}` });
  }
  // The prefix is part of the rewrite rather than left to a launcher: this
  // file is machinery, the model's own command text is not.
  const commandLine = args.CommandLine as string;
  const quoted = `'${commandLine.replace(/'/g, `'\\''`)}'`;
  const wrapped = `AGENT_BRANCH_PREFIX=${BRANCH_PREFIX} ${SANDBOX} -p agent -- /bin/bash -c ${quoted}`;
  emit({ decision: r.decision, ...(r.decision === "ask" ? { reason } : {}), overwrite: { CommandLine: wrapped } });
}

emit(r.decision === "ask" ? { decision: "ask", reason } : { decision: "allow" });
