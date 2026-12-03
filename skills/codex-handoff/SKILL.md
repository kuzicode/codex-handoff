---
name: codex-handoff
description: Hand a scoped implementation task to the OpenAI Codex CLI and review what comes back. Use when you (the commander agent) have an approved plan and want Codex to implement one block of it, when sending review findings back to Codex for a fix, or when you want a read-only Codex second-opinion review of risky changes. Works from any agent that can run shell commands (Claude Code, Antigravity, Gemini CLI, Cursor, ...).
---

# Codex handoff

You are the **commander**: you plan, the user approves, **Codex implements**, you review and commit.
Codex is the **executor**: it runs in a sandbox, edits files, and reports back.
At any moment there is **one writer**. While Codex runs, you don't edit the repo. While you review, Codex is idle.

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

After `run` / `resume`, the script appends Codex's report to the handoff file under `## Result — …` and prints it.
- **Session binding.** `run` stores the Codex thread ID next to the handoff (`<handoff>.thread`), and `resume` continues exactly that thread.
  It never uses "the most recent session in this directory": a review or another task run in between would otherwise be resumed by mistake.
  `--thread ID` overrides; `--last` only if you explicitly want the old behaviour.
- **Read-only review is enforced, not promised.**
  - `review` runs with a read-only sandbox and `--ignore-user-config`, so no MCP servers or plugins are loaded (their tools act outside the sandbox).
  - Only your top-level `model` from `~/.codex/config.toml` is carried over. Login is unaffected.
It never passes `--model` (the account default is used) and never uses `--dangerously-*` flags.

## Where things live

The script assumes the project's own rules decide where plans and state go. It does not invent a second plan.

| What | Where | Who writes it |
|---|---|---|
| Long-lived rules | `AGENTS.md`. Codex reads it too; `CLAUDE.md` / `GEMINI.md` should be symlinks to it | commander, with the user |
| **Plan of record** (goal, approach, files, acceptance) | wherever the project's rules say: e.g. `docs/plan.md`, or the Issue / PR description | commander, before handoff |
| **Handoff file**: work order for one block, plus Codex results | outside the repo: `~/.local/state/codex-handoff/<repo>/` (via `new`) | commander writes it; the script appends results |
| Issue log / tech debt / plan checkboxes | the project's docs (e.g. `docs/issues.md`, `docs/plan.md`) | **commander only**. Codex lists candidates in its report |
| Code, tests, changelog | repo | Codex |

Why the handoff file stays out of the repo:
- It is an execution artifact, not the authority, so it never competes with the plan.
- It can never leak into a public repo.
- It still survives across sessions: a new commander session runs `list` and reads the file to pick up where things stand.

Durable outcomes go back into the plan of record: a short summary plus the commit hash on the plan's checkbox, and the issue log if a non-trivial bug was found.

## When not to hand off

A change of a few lines that existing tests can prove, and that doesn't touch money, trading or data-write paths, is cheaper to do yourself than one handoff round trip.
Hand off blocks with clear boundaries and runnable acceptance commands.

## Workflow

1. **Plan first.** The block must exist in the plan of record and be approved by the user.
   Slice by module (e.g. dashboard → alerts → trading). One handoff = one block, never a whole milestone.
   For risky blocks (money, state machines, concurrency, clocks, shared quotas), first settle **how good is good enough** with the user, in plain words:
   - How do you actually use this: what scale, is someone watching, what do you already do by hand? What is the simplest behaviour you'd accept, and which delays or gaps are fine?
   - Then write the failure/retry matrix and invariants. Each must be **achievable with the primitives you have**: without an atomic operation, write "gap ≤ X, recovered by Y", never "under no circumstances".
   - External behaviour the docs don't settle: probe it minimally, or stop safely on anything unrecognised. Don't build branches for guesses.
2. **Write the handoff.** Run `new`, then fill in the skeleton from `references/brief-template.md`:
   - scope (outcomes and constraints; avoid over-prescribing internal concurrency unless required), **fit & accepted limits**, **invariants & failure/retry matrix**, **must-prove boundary cases**, files not to touch, **stop conditions**, hard limits, and two-tier acceptance commands;
   - **ground the brief in the code; reference the plan, don't copy it; use the user's language.** Most remaining rework starts here, on the commander's side.
     - For every existing constant, status enum, shared aggregator or payload field the brief names, grep its writers and consumers.
     - State whether Codex should reuse it or build a new one, and how old caches or rows that lack a new field fall back.
     - Expected values in must-prove cases must be **measured** from real data or code. Mark any value you guessed as *assumed*, so a mismatch gets reported instead of forced;
   - pre-check line counts of target test files if the repo enforces file-length caps, and direct Codex to create a new focused test file when near the cap;
3. **Run.** `run --effort medium|high|xhigh`: medium for small, well-specified blocks, high by default, xhigh for cross-module work or hard diagnosis.
   Add `--worktree` only for destructive changes, or when you need the main checkout during the run; see the worktree caveats below.
   Tasks can take 10–60 minutes; see "Waiting".
4. **Review. Don't trust the report.** Follow `references/review-checklist.md`:
   - rerun tests locally (including full cross-module regressions Codex skipped), check isolation hashes, read the critical diff;
   - audit every newly added/modified state field, lock, queue, backoff, cache, clock comparison, or schema column;
   - **the first review is open-ended, once. Every later one is closed**: check the previous list and regressions in the fix diff; anything else goes to the backlog unless it is a P0;
   - grade by trigger (checklist step 5). Don't fix Codex's block yourself, except one- or two-line obvious typos.
5. **Root-cause gate, then at most 2 fix rounds.** Before writing any fix brief, group P0/P1 by **mechanism**, not by file.
   - **≥ 2 findings on one mechanism, or a mechanism fixed last round is broken again → no point patches.** Take the first that works: delete the mechanism → relax the requirement or leave it to the user → a simpler design → keep it and log the known limit.
   - A fix brief needs a `Root cause:` line: the cause, and why this change removes the whole class. Check the fix instructions against the project's rules too: commanders introduce bugs.
   - A fix that adds a state, timer, mode, lock or special-case branch **is a redesign**: start a fresh `run` with consolidated invariants (`new --supersedes`), don't `resume`.
   - The script enforces the cap: the third fix needs the user's own words (`--user-approved`), the fourth is refused. `--kind amend` only answers a stop that changed no files. Renaming the block or fixing it yourself to dodge the count is cheating.
   - **At the cap or a stop condition, go to the user** with the cause in one plain sentence and these options: do less / simpler design / commit with the known limit. Never recommend "one more round". Ask how they really work if you haven't.
6. **Second opinion** for risky changes: money, trading, data writes, auth, deletion, and read-only views that drive money decisions (balances, positions, PnL, risk state).
   - `review --uncommitted --focus "<risk surfaces, neutral wording>"`, read-only (enforced). Its grades are advice: regrade by trigger.
   - On a recheck, put the previous findings in `--focus` and say "verify only these and regressions from the fix". It is safe between `run` and `resume`.
7. **Close out.** You commit, one block per commit, with refactors in their own commit. Codex's sandbox usually cannot write `.git`.
   - Record the outcome and the commit hash in the plan of record, and add issue-log entries from Codex's candidates.
   - Append one `Review outcome` line to the handoff file (format in `references/review-checklist.md` step 8), so rework causes can be counted across handoffs.
   - Push, PR and deploy happen only on the user's word. Deploy only committed versions.

## Waiting for long tasks

Pick the first one your harness supports:
- **Background with completion notification** (e.g. Claude Code `run_in_background`): start it and stop. Don't poll, and don't restart a task that is still running.
- **Foreground with a long timeout** (≥ 60 min).
- **Fallback:** `nohup $S run ... > run.log 2>&1 &`, then check at low frequency for the `===== codex-task` line.

## Sandbox and worktree limits

- Codex's `workspace-write` sandbox usually **cannot write `.git`**, **cannot listen on ports**, and **may have no network**.
  - You do those steps locally: commits, HTTP and browser tests, network checks.
  - Every handoff says: put anything the sandbox prevented under "Unverified", and never rewrite or weaken tests to get around it.
  - **Two-tier acceptance**: Codex runs a **fast inner-loop** — lint, typecheck, and only the offline tests directly covering the block; the commander runs the **full gate** once locally — cross-module regressions, builds, HTTP / browser / port-listening tests, external tools, and runtime file hashes. Asking Codex to run unrelated suites or sandbox-blocked commands only wastes time and still has to be rerun locally.
- `--worktree` isolates files only: ports, databases and caches are shared, and one branch can't be checked out twice. Don't run parallel tasks that touch them.
  - Review and commit inside the worktree Codex reports, then merge.

## One commander per task

Only one agent orchestrates a given task. Don't let two commanders schedule the same work, and don't let a commander's built-in orchestrator or sub-agents act as a second executor next to Codex. See `references/commanders.md`.
