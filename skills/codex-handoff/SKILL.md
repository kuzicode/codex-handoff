---
name: codex-handoff
description: Optionally hand a scoped implementation block to the OpenAI Codex CLI, send it a fix, or get a read-only Codex second-opinion review. Use when a well-bounded block is worth running in the background in parallel, when the user asks for Codex, or for a second opinion on money / trading / data-write / auth changes. Works from any agent that can run shell commands (Claude Code, Antigravity, Gemini CLI, Cursor, ...).
---

# Codex handoff

Codex is an optional executor, not the default. Implement the work yourself unless a handoff clearly pays for its round trip:
- a well-bounded block with runnable acceptance commands that can run in the background while you do something else;
- the user asks for Codex;
- a read-only second opinion on risky changes: money, trading, data writes, auth, deletion, or read-only views that drive money decisions.

Keep one writer at a time on the same code. If Codex and you both edit it, you overwrite each other's work.

All Codex calls go through one script:

```bash
S=<this skill dir>/scripts/codex-task.sh
$S check                                                  # codex installed + logged in?
$S new    --cwd <repo> --slug <name> --plan-ref <M3-2> [--supersedes <old.md>]   # create a handoff file, prints its path
$S list   --cwd <repo>                                    # handoff files for this repo (resume context)
$S run    --cwd <repo> --brief <handoff.md> [--effort high] [--worktree]
$S resume --cwd <repo> --brief <fix.md> --append-to <handoff.md> [--kind amend]   # continues the bound thread; fix rounds are counted
$S review --cwd <repo> [--uncommitted|--base main|--commit SHA] [--focus "state transitions, retry budgets"]   # enforced read-only
$S <run|resume|review> ... --dry-run                      # print the exact codex command
```

- `run` / `resume` append Codex's report to the handoff file under `## Result — …`.
- `resume` continues the thread stored in `<handoff>.thread`, never just "the latest session".
- `review` uses a read-only sandbox and `--ignore-user-config`, so no MCP servers or plugins load.

## Where things live

- **Rules**: `AGENTS.md`. Codex reads it too, so don't repeat the rules in the brief.
- **Plan of record**: wherever the project says (e.g. `docs/plan.md`). The handoff references it, never copies it.
- **Handoff file**: outside the repo, in `~/.local/state/codex-handoff/<repo>/`, so it can't leak into a public repo. A new session picks up where things stand with `list`.
- **Plan checkboxes, issue log, commits**: you write these. Codex lists issue candidates in its report.

## Writing the brief

Use `references/brief-template.md`. Every block needs:
- scope;
- files not to touch;
- stop conditions;
- acceptance commands.

For risky blocks (money, state machines, concurrency, clocks, shared quotas), first ask the user how they really use the feature. Then add:
- invariants a failure has to keep, achievable with the primitives at hand ("gap ≤ X, recovered by Y", not "never");
- a failure / retry matrix;
- boundary cases with measured expected values.

Most rework comes from a brief that doesn't match the code. Before the brief names a constant, enum or payload field, grep who writes and reads it.

Effort (GPT-6.3 Astra): `medium` for a small, well-specified block, `high` by default, `xhigh` or `max` for cross-module work or hard diagnosis. `ultra` lets Codex delegate to its own sub-agents, which costs more; use it when a risky review or a large block warrants it, not by default. The script refuses `persistent`: it keeps working past the block, and a handoff has to stop and report. Use `--worktree` only for destructive changes.

## Sandbox limits → two-tier acceptance

The Codex sandbox usually can't write `.git`, can't listen on ports, and may have no network. So:
- **Codex** runs lint, typecheck and the offline tests that cover the block, and lists anything the sandbox blocked under "Unverified".
- **You** run the rest once locally: build, HTTP / browser tests, cross-module regressions, runtime-file hashes, and the commit.

## Review and fixes

Check the result against the acceptance criteria, then read the diff. Read money and trading paths line by line. `references/review-checklist.md` has the detail for risky blocks.

- **Fix rounds: at most 2.** The script enforces this: a third round needs `--user-approved`.
- **Same cause twice → stop patching.** If two findings share a cause, or a fix breaks again, prefer deleting the mechanism, relaxing the requirement, or a simpler design.
- **A fix that adds a state, timer, lock or special case is a redesign.** Start a fresh `run` (`new --supersedes`) instead of `resume`.
- **At the cap, go to the user.** State the cause in one sentence and offer: do less, a simpler design, or commit with the known limit.

## Close out

- Commit one block per commit.
- Record the outcome and commit hash in the plan of record.
- Append a `Review outcome:` line to the handoff file.
- Push, PR and deploy only on the user's word.

## Waiting

- Run it in the background with a completion notification (e.g. Claude Code `run_in_background`).
- Don't poll, and don't restart a task that is still running.
