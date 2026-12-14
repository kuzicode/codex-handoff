# Commander review checklist

For risky blocks (money, trading, data writes, auth, deletion), go through this after `run` / `resume` and before committing. For other blocks, run the acceptance commands and read the diff; that is enough. While you review, don't edit Codex's block. The only exception is a one- or two-line obvious typo.

1. **Read the report, then distrust it.**
   - Rerun the acceptance suite locally, plus the **full cross-module regression suite** that Codex skipped in its fast inner-loop.
   - Run everything the sandbox could not: production build, HTTP / port-binding tests, browser tests, network checks, repo health / lint checks.
   - For UI blocks, check the project's viewports in the browser, in light and dark (e.g. 1440 / 375). Make sure no core field (title, date, status, amount) is truncated.
2. **Isolation.** Hash local runtime / data / config files before and after the suite. They must be identical, and no stray files may appear.
3. **Read the diff & audit new risk surfaces.**
   - `git diff --stat` first, then the critical hunks.
   - Read money / trading / auth / write / delete paths line by line.
   - Inventory every **newly added or modified state field, lock/gate, queue, backoff, cache, clock comparison, or schema column**, and check:
     - **Failure branches**: timeout, 429 / rate limit, 5xx, partial success, invalid response. State must stay conservative (no double spend, nothing left untracked, no silent zero).
     - **Blast radius**: does a new lock/backoff block healthy sibling operations or starve other accounts/tenants via shared queues?
     - **Clock & cache purity**: are remote/venue timestamps kept separate from local lifecycle/grace clocks? Can transient lag samples poison a durable fallback cache?
4. **Check scope and deviations.**
   - Were the stop conditions and file-length caps respected?
   - Did any change land outside Scope, or in files marked "do not touch"?
   - Is each deviation and unverified item acceptable? Watch especially for tests weakened to get around the sandbox.
5. **Grade by trigger, not by worst case.** For each finding write: what has to happen, how many independent faults that takes, what is lost, how it recovers.
   - **P0**: normal use or a single fault causes wrong behaviour, data or money loss, a broken safety check, or a test was weakened to pass.
   - **P1**: normal use or a single fault causes a real bug on a less critical path, starves healthy siblings, or leaves a changed failure branch untested. Scope violations too.
   - **Known limit**: needs two or more independent faults or a millisecond coincidence, and recovery is bounded. Log it, don't fix it. An unrecoverable loss from a single fault can never be downgraded to this.
   - **P2**: style, naming, telemetry. Record it.
   - A large loss the user hasn't accepted goes to the user, not into another loop.
6. **Second opinion when risky.** Run `review --uncommitted --focus "…"`; its grades are advice, regrade them yourself. Build `--focus` from Step 3's inventory in neutral engineering words (attack phrasing can trip content filters).
7. **Root-cause gate, fix, closed recheck.** See SKILL.md "Review and fixes".
   - Put a mechanism tag on every P0/P1 (e.g. "cache key", "lease renewal") and compare with earlier rounds. A repeated tag ends patching.
   - Read the `Size vs HEAD` line: a fix that grows non-test code is usually new machinery.
   - Recheck = previous findings + regressions in the fix diff. A new finding outside that goes to the backlog, unless it is a P0. After a fix under 15 lines with a regression test, verify locally and close.
8. **Close out.**
   - Commit one block per commit, with a conventional prefix. Refactors go in a separate `refactor:` commit. Update the changelog if the project keeps one.
   - For public repos, scan the outgoing diff for secrets, hostnames, emails and wallet addresses before pushing.
   - Update the plan of record: a one-line outcome plus the commit hash. Add issue-log entries from Codex's "Issue candidates", and log tech debt from its "Out-of-scope findings".
   - Append to the handoff file: `Review outcome: P0 n / P1 n / P2 n · fix rounds n · mechanism tags · cause commander-context | codex-execution | sandbox | spec-change | over-scoped` (one cause per finding). After about ten handoffs these lines show which side the rework comes from.
9. **Deploy.** Only committed versions, and only on the user's word. Record the commit hash in the deploy log.
