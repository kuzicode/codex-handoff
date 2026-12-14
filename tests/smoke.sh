#!/usr/bin/env bash
# Offline self-test. Never calls the real Codex: a fake `codex` on PATH records its argv
# and writes a canned report, so run/resume/append behaviour is tested end to end.
set -u
S="$(cd "$(dirname "$0")/.." && pwd)/skills/codex-handoff/scripts/codex-task.sh"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
export CODEX_HANDOFF_HOME="$tmp/state"
export CODEX_HOME="$tmp/empty-codex-home"
repo="$tmp/repo"; mkdir -p "$repo"; git -C "$repo" init -q
echo "do something" > "$tmp/brief.md"

# fake codex: log argv, write "-o FILE" report, emit a thread.started event
mkdir -p "$tmp/bin"
cat > "$tmp/bin/codex" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_CODEX_LOG"
[ -z "${FAKE_EDIT:-}" ] || seq 1 "${FAKE_LINES:-3}" >> "$FAKE_EDIT"
out=""; prev=""
for a in "$@"; do [ "$prev" = "-o" ] && out=$a; prev=$a; done
[ -z "$out" ] || echo "fake report for: $1 $2" > "$out"
n=$(wc -l < "$FAKE_CODEX_LOG" | tr -d ' ')
echo '{"type":"thread.started","thread_id":"fake-thread-'"$n"'"}'
cat >/dev/null 2>&1 || true
exit 0
EOF
chmod +x "$tmp/bin/codex"
export FAKE_CODEX_LOG="$tmp/codex.log"; : > "$FAKE_CODEX_LOG"
export PATH="$tmp/bin:$PATH"   # every call below sees the fake codex, never the real one

fails=0
ok()   { echo "  ok   $1"; }
bad()  { echo "  FAIL $1"; fails=$((fails+1)); }
expect_out() { # name, pattern, cmd...
  local name=$1 pat=$2; shift 2
  local o; o=$("$@" 2>&1); if printf '%s' "$o" | grep -qF -- "$pat"; then ok "$name"; else bad "$name: got [$o]"; fi
}
expect_fail() { local name=$1; shift; if "$@" >/dev/null 2>&1; then bad "$name (should fail)"; else ok "$name"; fi; }

echo "dry-run command shapes"
expect_out  "run uses workspace-write"          "-s workspace-write"               bash "$S" run --cwd "$repo" --brief "$tmp/brief.md" --dry-run
expect_out  "run sets effort"                   'model_reasoning_effort=\"medium\"' bash "$S" run --cwd "$repo" --brief "$tmp/brief.md" --effort medium --dry-run
expect_out  "run allows max effort"             'model_reasoning_effort=\"max\"'    bash "$S" run --cwd "$repo" --brief "$tmp/brief.md" --effort max --dry-run
expect_out  "run allows ultra effort"           'model_reasoning_effort=\"ultra\"'  bash "$S" run --cwd "$repo" --brief "$tmp/brief.md" --effort ultra --dry-run
expect_out  "run reads brief from file"         "< $tmp/brief.md"                  bash "$S" run --cwd "$repo" --brief "$tmp/brief.md" --dry-run
expect_out  "run --worktree passes through"     "--worktree"                       bash "$S" run --cwd "$repo" --brief "$tmp/brief.md" --worktree --dry-run
o=$(bash "$S" run --cwd "$repo" --brief "$tmp/brief.md" --dry-run); printf '%s' "$o" | grep -q -- '--worktree' && bad "no --worktree by default" || ok "no --worktree by default"
expect_fail "resume refuses without a bound thread" bash "$S" resume --cwd "$repo" --brief - --dry-run
expect_out  "resume --last only when asked"     "--last"                           bash "$S" resume --cwd "$repo" --brief - --last --dry-run
expect_out  "resume --thread uses that id"      "abc-123 -"                        bash "$S" resume --cwd "$repo" --brief - --thread abc-123 --dry-run
expect_fail "resume rejects odd thread id"      bash "$S" resume --cwd "$repo" --brief - --thread 'a;b' --dry-run
expect_out  "resume sets sandbox via config"    'sandbox_mode=\"workspace-write\"' bash "$S" resume --cwd "$repo" --brief - --last --dry-run
expect_out  "review sandbox is read-only"       'sandbox_mode=\"read-only\"'      bash "$S" review --cwd "$repo" --dry-run
expect_out  "review ignores user config (no MCP / plugins)" "--ignore-user-config"   bash "$S" review --cwd "$repo" --dry-run
mkdir -p "$tmp/codexhome"; printf 'model = "user-model"\nservice_tier = "fast"\n[profiles.x]\nmodel = "other"\nservice_tier = "flex"\n' > "$tmp/codexhome/config.toml"
expect_out  "review carries the user's top-level model" 'model=\"user-model\"'  env CODEX_HOME="$tmp/codexhome" bash "$S" review --cwd "$repo" --dry-run
expect_out  "review carries the user's top-level service_tier" 'service_tier=\"fast\"' env CODEX_HOME="$tmp/codexhome" bash "$S" review --cwd "$repo" --dry-run
o=$(env CODEX_HOME="$tmp/codexhome" bash "$S" review --cwd "$repo" --dry-run 2>&1); printf '%s' "$o" | grep -q 'other\|flex' && bad "review ignores profile model/tier" || ok "review ignores profile model/tier"
o=$(env CODEX_HOME="$tmp/none" bash "$S" review --cwd "$repo" --dry-run 2>&1); printf '%s' "$o" | grep -q 'model=\|service_tier=' && bad "no model/tier when user sets none" || ok "no model/tier when user sets none"
expect_out  "review --uncommitted default"      "--uncommitted"                    bash "$S" review --cwd "$repo" --dry-run
expect_out  "review --base"                     "--base main"                      bash "$S" review --cwd "$repo" --base main --dry-run
expect_out  "review --focus folds scope"        "relative\\ to\\ main"             bash "$S" review --cwd "$repo" --base main --focus "money paths" --dry-run
o=$(bash "$S" review --cwd "$repo" --focus x --dry-run 2>&1); printf '%s' "$o" | grep -q -- ' --uncommitted' && bad "review --focus drops scope flag" || ok "review --focus drops scope flag"
expect_out  "help works"                        "Subcommands"                      bash "$S" --help

echo "argument validation"
expect_fail "unknown subcommand"                bash "$S" frobnicate
expect_fail "missing --cwd"                     bash "$S" run --brief "$tmp/brief.md" --dry-run
expect_fail "missing --brief"                   bash "$S" run --cwd "$repo" --dry-run
expect_fail "missing brief file"                bash "$S" run --cwd "$repo" --brief "$tmp/nope.md" --dry-run
expect_fail "bad effort"                        bash "$S" run --cwd "$repo" --brief "$tmp/brief.md" --effort bogus --dry-run
expect_fail "persistent effort refused"         bash "$S" run --cwd "$repo" --brief "$tmp/brief.md" --effort persistent --dry-run
expect_out  "persistent effort message"         "keeps working past the block"     bash "$S" run --cwd "$repo" --brief "$tmp/brief.md" --effort persistent --dry-run
expect_fail "bad cwd"                           bash "$S" run --cwd "$tmp/nope" --brief "$tmp/brief.md" --dry-run
expect_fail "new needs --slug"                  bash "$S" new --cwd "$repo"
expect_fail "missing --append-to file"          bash "$S" resume --cwd "$repo" --brief "$tmp/brief.md" --append-to "$tmp/nope.md" --dry-run

echo "handoff files (fake codex)"
h=$(bash "$S" new --cwd "$repo" --slug "alerts block" --plan-ref "M3-2")
case "$h" in "$CODEX_HANDOFF_HOME/repo/"*-M3-2-alerts-block.md) ok "new path under state dir" ;; *) bad "new path: $h" ;; esac
[ -f "$h" ] && grep -q '^## Stop conditions' "$h" && grep -q 'Plan ref: M3-2' "$h" && ok "new fills skeleton" || bad "new skeleton"
expect_fail "new refuses to overwrite"          bash "$S" new --cwd "$repo" --slug "alerts block" --plan-ref "M3-2"
[ -z "$(git -C "$repo" status --porcelain)" ] && ok "new leaves repo clean" || bad "new wrote into repo"

bash "$S" run --cwd "$repo" --brief "$h" --effort low >/dev/null 2>&1 && ok "run exit 0" || bad "run exit"
grep -q '^## Result — run ' "$h" && grep -q 'fake report for: exec -C' "$h" && ok "run appends Result" || bad "run append"
tid=$(cat "${h%.md}.thread" 2>/dev/null)
[ -n "$tid" ] && grep -q "thread=$tid" "$h" && ok "run binds thread id to handoff ($tid)" || bad "thread not stored"
bash "$S" review --cwd "$repo" >/dev/null 2>&1   # an unrelated session in the same dir, newer than run
printf 'Root cause: stale cache key; keying by date removes the class\n1. fix this\n' > "$tmp/fix.md"
bash "$S" resume --cwd "$repo" --brief "$tmp/fix.md" --append-to "$h" >/dev/null 2>&1
tail -1 "$FAKE_CODEX_LOG" | grep -q -- "exec resume .* $tid -\$" && ok "resume continues the bound thread, not the newer review" || bad "resume thread: $(tail -1 "$FAKE_CODEX_LOG")"
! tail -1 "$FAKE_CODEX_LOG" | grep -q -- '--last' && ok "resume did not use --last" || bad "resume used --last"
[ "$(grep -c '^## Result — ' "$h")" = 2 ] && ok "resume appends to handoff via --append-to" || bad "resume append"
! grep -q 'Result' "$tmp/fix.md" && ok "fix file untouched" || bad "fix file modified"
bash "$S" run --cwd "$repo" --brief "$h" --no-append >/dev/null 2>&1
[ "$(cat "${h%.md}.thread")" = "$tid" ] && ok "--no-append run keeps the bound thread" || bad "--no-append overwrote thread"
[ "$(grep -c '^## Result — ' "$h")" = 2 ] && ok "--no-append respected" || bad "--no-append"
[ -d "${h%.md}.logs" ] && ok "logs beside handoff file" || bad "logs dir"
expect_out  "list shows handoff with results"   "(2 results)"                      bash "$S" list --cwd "$repo"
[ -z "$(git -C "$repo" status --porcelain)" ] && ok "repo still clean after run/resume" || bad "repo dirtied"

echo "convergence rules (fake codex)"
repo2="$tmp/repo2"; mkdir -p "$repo2"; git -C "$repo2" init -q
g=$(bash "$S" new --cwd "$repo2" --slug loop --plan-ref "M9-1")
runs() { wc -l < "$FAKE_CODEX_LOG" | tr -d ' '; }
R() { bash "$S" resume --cwd "$repo2" --append-to "$g" "$@"; }
bash "$S" run --cwd "$repo2" --brief "$g" >/dev/null 2>&1
grep -q '^## Result — run .* tree=unchanged$' "$g" && ok "stopped run is marked tree=unchanged" || bad "tree=unchanged"
echo "use option B" > "$tmp/amend.md"
FAKE_EDIT="$repo2/app.js" R --brief "$tmp/amend.md" --kind amend >/dev/null 2>&1 && ok "amend allowed after a no-change stop" || bad "amend"
grep -q 'kind=amend tree=changed$' "$g" && grep -q 'Size vs HEAD: 1 files, +3 / -0' "$g" && ok "size counts untracked files" || bad "size line"
expect_fail "amend refused once files changed" R --brief "$tmp/amend.md" --kind amend
n=$(runs); expect_out "fix without Root cause refused" "Root cause" R --brief "$tmp/amend.md"
echo "Root cause: <why>" > "$tmp/ph.md"; expect_fail "placeholder Root cause refused" R --brief "$tmp/ph.md"
[ "$n" = "$(runs)" ] && ok "refusals never start codex" || bad "refusal started codex"
R --brief "$tmp/fix.md" >/dev/null 2>&1 && ok "fix 1 (amend was not counted)" || bad "fix 1"
printf '**根因**：锁放错层级，移到入口后整类消失\n' > "$tmp/zh.md"
o=$(FAKE_EDIT="$repo2/app.js" FAKE_LINES=60 R --brief - < "$tmp/zh.md" 2>&1) && ok "fix 2 (Chinese label, stdin)" || bad "fix 2: $o"
printf '%s' "$o" | grep -q 'grew non-test code by 60 lines' && ok "growing fix prints a note" || bad "growth note: $o"
expect_out "fix 3 refused" "Stop patching" R --brief "$tmp/fix.md"
R --brief "$tmp/fix.md" --user-approved "fix only the typo" >/dev/null 2>&1 && grep -q 'extra round: "fix only the typo"' "$g" && ok "one approved extra round, words recorded" || bad "approved round"
expect_out "fix 4 refused even with approval" "no more allowed" R --brief "$tmp/fix.md" --user-approved "again"
expect_fail "resume --no-append cannot dodge the count" R --brief "$tmp/fix.md" --no-append
expect_fail "resume --thread without --append-to cannot dodge the count" bash "$S" resume --cwd "$repo2" --brief "$tmp/fix.md" --thread abc
expect_out "same plan ref without --supersedes warns" "WARNING" bash "$S" new --cwd "$repo2" --slug again --plan-ref "M9-1"
v=$(bash "$S" new --cwd "$repo2" --slug v2 --plan-ref "M9-1" --supersedes "$g" 2>"$tmp/err")
grep -q "^Supersedes: .*(3 fix rounds)" "$v" && [ ! -s "$tmp/err" ] && ok "--supersedes recorded, no warning" || bad "--supersedes"
expect_fail "superseding run needs a filled Root cause" bash "$S" run --cwd "$repo2" --brief "$v"
printf 'Root cause: two owners of one state; now one\n' >> "$v"
bash "$S" run --cwd "$repo2" --brief "$v" >/dev/null 2>&1 && ok "superseding run with Root cause" || bad "superseding run"
old="$tmp/old.md"; printf '## Result — resume 2026-01-01 10:00 exit=0 thread=t1\n%.0s' 1 2 3 4 > "$old"; echo t1 > "$tmp/old.thread"
bash "$S" resume --cwd "$repo2" --brief "$tmp/fix.md" --append-to "$old" >/dev/null 2>&1 && ok "older handoffs without kind= still resume" || bad "old handoff"

echo "model mismatch warning (fake codex)"
mhome="$tmp/mhome"; mkdir -p "$mhome"
printf 'model = "model-a"\n' > "$mhome/config.toml"
mh=$(bash "$S" new --cwd "$repo2" --slug model-check --plan-ref "M10-1")
env CODEX_HOME="$mhome" bash "$S" run --cwd "$repo2" --brief "$mh" >/dev/null 2>&1
grep -q '^## Result — run .* model=model-a ' "$mh" && ok "run records model from config.toml" || bad "run did not record model"
printf 'model = "model-b"\n' > "$mhome/config.toml"
mo=$(env CODEX_HOME="$mhome" bash "$S" resume --cwd "$repo2" --brief "$tmp/fix.md" --append-to "$mh" 2>&1)
printf '%s' "$mo" | grep -q 'recorded with model=model-a while config.toml sets model=model-b' && ok "resume warns on model switch (stderr)" || bad "resume model warn stderr: $mo"
grep -q 'recorded with model=model-a while config.toml sets model=model-b' "$mh" && ok "resume records model switch warning in handoff" || bad "resume model warn in handoff"

echo "safety"
grep -v '^#' "$S" | grep -q -- '--dangerously' && bad "no --dangerously-* flags" || ok "no --dangerously-* flags"
grep -v '^#' "$S" | grep -qE -- '(-m|--model) ' && bad "no --model passed" || ok "no --model passed"
grep -q -- '--model\| -m ' "$FAKE_CODEX_LOG" && bad "fake codex saw --model" || ok "fake codex never saw --model"

echo; [ $fails -eq 0 ] && echo "OK" || echo "FAIL $fails"
exit $fails
