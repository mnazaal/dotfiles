---
name: dev-verification
description: "Use before claiming work is complete, fixed, passing, ready, merged, reviewed or verified, AND before starting work whose premise is unverified; evidence-before-completion gate, check the premise before building on it, fresh checks, command output, status proof."
---

# Skill: Dev Verification

## Rules

- Follow AGENTS.md “Shell Output Capture”: long/background verification writes full output and exit status to files; add unbuffered output only when the command supports it and you need live log checks. Never rely on `cmd | tail`/`head` evidence.
- A wrapper's exit status is not the command's. `{ cmd; echo $?; } > log`, a pipeline, and the harness's own completion notification all report the WRAPPER's success, so a failed build reads as green. Read the status line recorded inside the log, and treat a reported exit code for anything but the bare command as no evidence at all.
- An instrument that reports the same value whether or not the event happened
  cannot measure that event. Before running a probe, say what its output would
  look like under each outcome; if the two are identical the probe is
  unreadable, and any reading of it is invention. Redesign it so the channel
  can tell the outcomes apart — ask for the branch that reports, such as a
  refusal or a failure — or have whoever can observe the outcome report it.
- Evidence before claims.
- Verify the premise BEFORE building on it, not only the result before claiming
  it. A fact taken from an index, a summary, a memory line or someone's report
  is unverified until opened: quoting a figure whose own source file marks it
  superseded is the cheap version of this, and designing a fix around a
  mechanism nobody ran is the expensive one. Cost is asymmetric — checking costs
  one command, and being wrong costs the work built on top. Whether something
  was run is read from its results directory, not from a sentence in a log.
  Before recommending, open the record the recommendation rests on: the
  decision-log entry that introduced what you would keep or drop, the config
  of a banked result you would quote or set aside, and the code path the
  results' own records were produced by rather than a reference beside it.
- No completion, fixed, passing, ready, reviewed, or verified claim without fresh verification evidence.
- Run the verification that proves the claim or state why blocked. A check counts only if it exercises the change: a test, a type-check, a build, or running the changed command. A syntax-only parse, and a check that failed to start (command not found, import error before collection), are no evidence; name the skipped check and why instead of claiming done.
- Install a missing declared dependency with the project's own package manager and lockfile, never via `sudo` or the system package manager.
- To tell whether a backgrounded job is actually working vs. stalled, compare accumulated CPU time (`ps -o time`) to wall-clock elapsed — near-zero CPU growth over minutes means blocked/hung, not busy. In a per-command sandbox `ps` cannot see another command's processes, so an empty `ps` says nothing: trust the harness's completion notice and the log's own exit line.
- Read full relevant output, including exit status and failures.
- Do not extrapolate from partial checks.
- A multi-case test stops at its first failing assertion, so every case after it is UNEXECUTED — not passing, and not uncovered either. A red run undercounts defects, and "no test covers X" read off that run is wrong whenever the test covering X sits below the failure. Fix the first, re-run, then count.
- Do not trust delegated-agent reports without checking produced artifacts/diffs.
- A failure trace ending in worker/plugin teardown (e.g. xdist `OSError: cannot send`, `PluggyTeardownRaisedWarning`) with no `FAILED` line is harness/infra flake, not a regression — rerun once plain before treating it as real.
- Resource-shaped parallel-test failures (worker death, process/thread creation failures, near-zero worker CPU growth while memory is exhausted) are infrastructure evidence first, not code evidence; rerun with lower/no parallelism before debugging application code.
- Prevent oversubscription before it freezes an interactive machine: before a heavy local check (JAX/numpy/pytorch tests, probes, smoke runs), cap library thread pools (`OMP_NUM_THREADS`/`OPENBLAS_NUM_THREADS`/`MKL_NUM_THREADS=1`, XLA single-thread) and never run two core-saturating jobs concurrently — library-threads × cores × stacked process pools can pin the whole workstation, not just slow the check.
- To certify a numerical result is *correct* (not merely stable), check it against an independently-derived reference that shares no code path with the implementation (textbook formula in numpy/scipy, autodiff vs. analytic, a second library, brute-force enumeration) — and write that reference before reading the code's own tests, so their assertions don't anchor it. A test that asserts the code's own output proves stability, not correctness. A port may claim only “matches the reference implementation” from recorded replay/parity evidence; independent numerical correctness needs a separate oracle.
- A passing correctness check certifies only the input regime it exercised. When the cheap gate runs at a benign scale (tiny values, short sequences, small deltas) but deployment runs orders of magnitude larger, add a check in the deployment-magnitude regime — sign/scale/overflow bugs hide where the gate never looks. The same holds when the check itself is conditional: an input that makes a guard skip the body leaves the body certified by nothing while the test still reports green. Pick the input that makes the guard ADMIT.
- A hand-written probe input is systematically cleaner than the real corpus. For a rule that branches on real-world data (extracted text, scraped identifiers, provider responses), draw the probe from that corpus and measure the error rate *before* designing the rule — a synthetic case shows the mechanism runs, only the corpus shows how often it is wrong, and that rate is what decides whether to ship. When the data is unreachable from the agent's environment, hand the user a read-only measurement script and wait for the number rather than implementing against a guess.
- Before saving a write-up, walk its quantitative content: every number, table,
  figure reference, improvement claim and dataset size maps to a URL, a note, an
  artifact path or a script, or it comes out. A claim with no source is not
  softened, it is removed, and the write-up ends with a "Removed unsupported
  claims" section only when something was actually cut. This is the gate that
  stops a plausible number from becoming a cited one.
- Apply corrections at the scale of the damage. One to three localized fixes are
  edits; a section rewrite, a table rewrite, or more than three substantive
  fixes to one file means read the file and write the corrected whole. Many
  small edits to one file drift out of step with each other, and the failure
  shows only when the next reader finds two versions of one sentence.
- A repair is done when a review has looked at the repair, not when the code changes. The pass that writes a fix may only mark the finding repaired and pending review; clearing it needs a read by a pass that did not write it (a fresh subagent, or a later session reading it cold). A fix can introduce a worse defect than the one it removed, and the agent holding the fix in context is the worst-placed reader to notice — the same asymmetry that makes `session-handoff`'s cold-read check a separate step.
- Re-review the code, not the finding list. Verifying only the items a reviewer raised certifies those lines and nothing else; a repair's new defect is by construction absent from the list that prompted it.
- Verify a review claim before accepting it, and push back with evidence when feedback is stale, unsafe, or contradicts current requirements. Agreement is not a response.
- Before defending a change, name the single fact it is safe because of, then run something that fails loudly if that fact is false. Most changes that look risky are safe because of one fact; find it and the rest of the scary cases fall at once. A safety writeup reads convincing whether or not it is true.
- Grade each load-bearing fact — every fact a recommendation, explanation, or defence rests on, not only safety facts — and say where it stopped: asserted / cited at `file:line` / failure path walked and shown unreachable / executed against the real code / reproduced in a full run. Below "executed", report it as unproven rather than settled. Executed usually means one short script importing the same code the experiment imports and calling the exact function in doubt, not a suite pass. The grade goes inline in the sentence that makes the claim; never add a separate evidence section or status table to a reply.
- A search that found nothing is a stated result, not silence — one line, not a section of cleared items.
- Verify against an input the system has never seen when it caches by input. A repeat of an earlier command returns the cached, pre-fix artifact, so a real fix reads as broken and a real regression reads as fixed.
- A "checked and clear" result inherits the scope of the search that produced it. When the property is semantic — a qualifier that must be attached, a condition that must be stated — grepping for the words that carry it finds the sites already complying and cannot find the site that omits them. Enumerate where the property must hold (statements, headings, tables), read those, and report the enumeration as the scope.

## Gate

1. Identify the exact claim.
2. Identify command/check/artifact that proves it.
3. Run or inspect it fresh.
4. Report actual result with evidence.
5. Only then make the claim.

## Evidence Table

This table is what to run, not what to print: report the command and its result,
and leave the row here.

| Claim | Requires |
|-------|----------|
| tests pass | focused/full test command output with zero failures |
| a test file guards a behaviour | the gate's own collection lists the file's tests (the runner's collect-only/list mode through the gate's command). Running the file by explicit path collects names the gate's discovery pattern skips |
| lint clean | configured lint command output with zero errors |
| types clean | configured type checker (`ty check`, or project's own) output with zero errors — required alongside tests/lint for non-trivial Python changes |
| build works | configured build command exits zero |
| bug fixed | original symptom or regression test now passes |
| requirement met | checklist against requirement text, not only tests |
| computation numerically correct | independent from-scratch reference (no shared code path) agrees to expected precision — not a golden snapshot of the code's own output |
| port matches reference implementation | recorded replay/parity evidence against the reference implementation, with scope and tolerances stated |
| experiment pipeline works | e2e smoke run through the real entry point on tiny synthetic data — loss drops, metrics/artifacts logged (`dev-ml-infra`); unit-green alone is insufficient |
| agent completed | inspect changed files/artifacts, then verify independently |
| flag/option behaves as documented | resolved default read from source or a runtime probe — `--help` and docstrings go stale, and a default decides whether config is needed at all |
| rename/repath complete | the OLD name has zero hits across every relevant file type (`.py` **and** `.md`/`.rst`/`.ipynb`/config), searched whitespace-tolerantly — a line-anchored `grep`/`sed` sweep reports false-clean on references wrapped across lines (docstrings, RST `:class:`/`:mod:` links) |
| review finding resolved | the repair re-read by a pass that did not write it; the pass that wrote the fix may only mark it pending review |
| a mechanism explains an observed magnitude | that mechanism's own size measured directly, in isolation — arithmetic that reconstructs the observed number from published constants is a story fitted to it, and the direct measurement routinely lands a factor away. The residual is then the real finding |
| A is faster than B | both timings from one interleaved run (separate runs drift), best-of-N, and every timed run asserted to have produced its expected artifact — a run that failed early is the fastest run. A difference smaller than the spread between repeats of the *same* input is noise, not a result. For compiled/JIT code discard a warm-up iteration before timing: first-call compilation can dominate a short measurement and invert the ranking, and a per-unit cost that RISES as the problem gets smaller is the tell |
| a mechanism claim holds of the runs | the claim evaluated at the parameter values actually used, not only argued in general — a claim can be true and *vacuous* (a containment that holds because no arm ever approaches the boundary), and the proof is exactly what hides it |
| safe to remove an item from a cross-referenced corpus | inbound references to it counted and shown to be zero — its own size, emptiness or content cannot establish this, because in a linked corpus (notes, modules, docs) a stub earns its place by being pointed at |

## Anti-Patterns

- "Should pass".
- "Probably", "seems", or satisfaction before evidence.
- Previous run as current evidence.
- Linter passing used as build/test evidence.
- Code changed used as bug-fixed evidence.
- Partial checks presented as full proof.
- Golden-snapshot or self-referential test (reuses the code's own helpers/output) treated as correctness evidence — it guards regressions, it does not prove correctness.
- Re-deriving a property of an existing run from *assumed* or *default* inputs and trusting the result — the run's own recorded config (`params.json`, resolved config, manifest) is the source of truth; recomputing with a guessed upstream parameter launders an assumption into apparent evidence.
- Recommending configuration from a truncated `--help`/docs read — dump the full option surface and read all of it before advising which flags to set.
- Closing a finding you repaired in the same pass, or treating the reviewer's finding list as the scope of the re-review.
- Timing a command without asserting it did the work — a broken run is the fastest run, so a surprisingly fast variant is a failure until proven otherwise.
- Treating an impossible measurement (removing work made it *slower*) as a result rather than as a readout of your noise floor.
- Rounding a safety fact up a rung: writing up an argument that stopped at "the failure path looks unreachable" as though it had been executed.
- Narrating a DIAGNOSIS with no grade at all: "the download failed because the cache backend duplicated the model" and "the download failed, and here is the command that shows why" read identically and differ entirely in worth. When the check is available, run it instead of narrating the cause; when it is not, say "hypothesis" and give the command that would settle it. This is the most frequent way the grading rule above gets skipped, because chat prose has no slot for the grade.
- Writing the conclusion into a probe's own output (`echo "...no X occurred"`),
  so the transcript asserts the finding whether or not it is true. A command
  prints what it observed, never what you expect it to mean.

## Related Skills

- `dev-tdd` for red-green behavior.
- `debug-root-cause` if verification fails unexpectedly.
- `dev-worktree` for PATH/venv gotchas when the verified command runs inside a git worktree.
