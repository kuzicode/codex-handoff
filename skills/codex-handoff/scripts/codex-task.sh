#!/usr/bin/env bash
# codex-task.sh — one entry point for handing work to the Codex CLI from any
# "commander" agent (Claude Code, Antigravity, Gemini CLI, Cursor, ...).
#
# Subcommands:
#   check                                    verify codex is installed and logged in
#   new    --cwd DIR --slug NAME [--plan-ref REF] [--supersedes OLD_HANDOFF]
#                                            create a handoff file from the template; prints its path
#   list   --cwd DIR                         list handoff files for this repo (newest first)
#   run    --cwd DIR --brief FILE|- [opts]   start a new Codex task (workspace-write sandbox)
#   resume --cwd DIR --brief FILE|- --append-to HANDOFF [--kind fix|amend]
#                                            continue the Codex session bound to HANDOFF
#                                            (or --thread ID; --last only if explicitly asked)
#                                            fix (default): needs a "Root cause:" line; at most 2 per handoff
#                                            amend: answer a stop that changed no files; not counted
#   review --cwd DIR [--uncommitted|--base BRANCH|--commit SHA] [--focus TEXT]
#                                            second-opinion review, enforced read-only:
#                                            read-only sandbox, user config / MCP / plugins not loaded
# Options:
#   --effort low|medium|high|xhigh|max|ultra   reasoning effort (default: high; ultra lets Codex delegate internally)
#   --user-approved "WORDS"          (resume) the user's own words allowing ONE fix round past the limit
#   --worktree                       (run) let Codex work in a new managed git worktree
#   --append-to FILE                 (run/resume) handoff file to append the report to (default: --brief)
#   --no-append                      (run/resume) don't append the report anywhere
#   --thread ID | --last             (resume) session to continue; default: the ID that `run`
#                                    stored next to the handoff file (<handoff>.thread)
#   --out DIR                        where report.md / logs go (default: <handoff>.logs/<timestamp>)
#   --dry-run                        print the codex command instead of running it
#
# Handoff files live outside the repo:
#   ${CODEX_HANDOFF_HOME:-${XDG_STATE_HOME:-$HOME/.local/state}/codex-handoff}/<repo>/<date>-<ref>-<slug>.md
# Never passes --model (account default) and never uses --dangerously-* flags.
set -euo pipefail

die() { echo "codex-task: $*" >&2; exit 2; }
usage() { awk 'NR>1 && /^#/{sub(/^# ?/,"");print;next} NR>1{exit}' "$0"; }
here=$(cd "$(dirname "$0")" && pwd)
template="$here/../references/brief-template.md"

[ $# -ge 1 ] || { usage; exit 2; }
cmd=$1; shift
case "$cmd" in
  check|new|list|run|resume|review) ;;
  -h|--help|help) usage; exit 0 ;;
  *) die "unknown subcommand: $cmd (expected check|new|list|run|resume|review)" ;;
esac

cwd="" brief="" effort="high" out="" dry=0 scope="" scope_arg="" focus=""
slug="" plan_ref="" worktree=0 append=1 append_to="" thread="" use_last=0
kind=fix approved="" supersedes="" target_given=0
while [ $# -gt 0 ]; do
  case "$1" in
    --cwd) cwd=${2:?--cwd needs a value}; shift 2 ;;
    --brief) brief=${2:?--brief needs a value}; shift 2 ;;
    --effort) effort=${2:?--effort needs a value}; shift 2 ;;
    --out) out=${2:?--out needs a value}; shift 2 ;;
    --slug) slug=${2:?--slug needs a value}; shift 2 ;;
    --plan-ref) plan_ref=${2:?--plan-ref needs a value}; shift 2 ;;
    --worktree) worktree=1; shift ;;
    --no-append) append=0; shift ;;
    --append-to) append_to=${2:?--append-to needs a file}; target_given=1; shift 2 ;;
    --kind) kind=${2:?--kind needs fix or amend}; shift 2 ;;
    --user-approved) approved=${2:?--user-approved needs the words the user said}; shift 2 ;;
    --supersedes) supersedes=${2:?--supersedes needs a file}; shift 2 ;;
    --thread) thread=${2:?--thread needs an id}; shift 2 ;;
    --last) use_last=1; shift ;;
    --dry-run) dry=1; shift ;;
    --uncommitted) scope="--uncommitted"; shift ;;
    --base) scope="--base"; scope_arg=${2:?--base needs a branch}; shift 2 ;;
    --commit) scope="--commit"; scope_arg=${2:?--commit needs a sha}; shift 2 ;;
    --focus) focus=${2:?--focus needs text}; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
done

case "$effort" in
  low|medium|high|xhigh|max|ultra) ;;
  persistent) die "--effort persistent keeps working past the block; a handoff must stop and report. Use high|xhigh|max|ultra" ;;
  *) die "--effort must be low|medium|high|xhigh|max|ultra" ;;
esac
case "$kind" in fix|amend) ;; *) die "--kind must be fix|amend" ;; esac

if [ "$cmd" = check ]; then
  command -v codex >/dev/null || die "codex CLI not found (install: npm i -g @openai/codex or brew install codex)"
  codex --version
  codex login status
  exit 0
fi

[ -n "$cwd" ] || die "--cwd is required"
[ -d "$cwd" ] || die "--cwd is not a directory: $cwd"
cwd=$(cd "$cwd" && pwd)
# Group handoffs by the repo's top-level dir name (falls back to the dir itself).
repo_root=$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null || echo "$cwd")
home_dir="${CODEX_HANDOFF_HOME:-${XDG_STATE_HOME:-$HOME/.local/state}/codex-handoff}"
handoff_dir="$home_dir/$(basename "$repo_root")"
stamp=$(date +%Y%m%d-%H%M%S)

# Completed fix rounds recorded in a handoff (older files without kind= count as 0).
fix_rounds() { grep -cE '^## Result — resume .* exit=0 .*kind=fix' "$1" || true; }
# A filled-in "Root cause: ..." line; a <placeholder> does not count.
has_root_cause() { grep -qiE '^[-*#[:space:]]*(root cause|根因)[*]*(:|：)[*[:space:]]*[^*<[:space:]]' "$1"; }
# Read a top-level quoted string value from Codex config.toml (before any [section]).
cfg_top_val() {
  local cfg="${CODEX_HOME:-$HOME/.codex}/config.toml"
  [ -f "$cfg" ] || return 0
  awk -v k="$1" '/^\[/{exit} $0 ~ ("^" k "[ \t]*="){sub("^" k "[ \t]*=[ \t]*\"", ""); sub("\".*$", ""); print; exit}' "$cfg"
}
# Best-effort read-only lookup of the model recorded for a Codex thread (never fails).
thread_model() {
  local tid="$1" handoff="${2:-}" m="" db=""
  if command -v sqlite3 >/dev/null 2>&1; then
    db=$(ls -1t "${CODEX_HOME:-$HOME/.codex}"/state_*.sqlite 2>/dev/null | head -1 || true)
    if [ -n "$db" ] && [ -f "$db" ]; then
      m=$(sqlite3 -readonly "$db" "SELECT COALESCE(model,'') FROM threads WHERE id = '$tid' LIMIT 1;" 2>/dev/null || true)
    fi
  fi
  if [ -z "$m" ] && [ -n "$handoff" ] && [ -f "$handoff" ]; then
    m=$(grep '^## Result — run ' "$handoff" 2>/dev/null | grep -F " thread=$tid " | tail -1 | sed -n 's/.* model=\([^[:space:]]*\).*/\1/p' || true)
  fi
  printf '%s' "$m"
}

# Working-tree fingerprint and size relative to HEAD, untracked files included.
base_rev() { git -C "$repo_root" rev-parse -q --verify HEAD 2>/dev/null || git -C "$repo_root" hash-object -t tree /dev/null; }
is_git() { git -C "$repo_root" rev-parse --git-dir >/dev/null 2>&1; }
untracked() { (cd "$repo_root" && git ls-files -o --exclude-standard -z); }
fingerprint() {
  is_git || { echo none; return; }
  { base_rev; git -C "$repo_root" diff --binary "$(base_rev)"; untracked
    untracked | (cd "$repo_root" && xargs -0 git hash-object -- 2>/dev/null) || true; } | git hash-object --stdin
}
# Prints: files added deleted net-lines-outside-tests
diff_size() {
  is_git || { echo "0 0 0 0"; return; }
  { git -C "$repo_root" diff --numstat "$(base_rev)"
    untracked | while IFS= read -r -d '' f; do
      [ ! -f "$repo_root/$f" ] || printf '%s\t0\t%s\n' "$(wc -l < "$repo_root/$f" | tr -d ' ')" "$f"
    done; } | awk -F'\t' '{n++; a+=$1; d+=$2; if (tolower($3) !~ /test|spec|verify|fixture/) net+=$1-$2}
      END {print n+0, a+0, d+0, net+0}'
}

clean() { printf '%s' "$1" | tr -cs 'A-Za-z0-9._-' '-' | sed 's/^-*//; s/-*$//'; }

if [ "$cmd" = new ]; then
  [ -n "$slug" ] || die "--slug is required"
  [ -f "$template" ] || die "template not found: $template"
  name="$(date +%Y-%m-%d)"; [ -z "$plan_ref" ] || name="$name-$(clean "$plan_ref")"
  file="$handoff_dir/$name-$(clean "$slug").md"
  [ ! -e "$file" ] || die "already exists: $file"
  [ -z "$supersedes" ] || [ -f "$supersedes" ] || die "--supersedes file not found: $supersedes"
  mkdir -p "$handoff_dir"
  # The template's first fenced markdown block is the handoff skeleton.
  awk '/^```markdown$/{f=1;next} f&&/^```$/{exit} f' "$template" \
    | sed "s|<PLAN_REF>|${plan_ref:-<plan reference>}|; s|<REPO>|$repo_root|" > "$file"
  if [ -n "$supersedes" ]; then
    { printf '\n## Supersedes\n'
      printf 'Supersedes: %s (%s fix rounds)\n' "$supersedes" "$(fix_rounds "$supersedes")"
      printf 'Root cause: <why the old design kept failing, and what this one removes>\n'; } >> "$file"
  elif [ -n "$plan_ref" ]; then
    for f in "$handoff_dir"/*.md; do
      [ "$f" != "$file" ] && grep -qF "Plan ref: $plan_ref " "$f" && [ "$(fix_rounds "$f")" -ge 2 ] || continue
      echo "codex-task: WARNING $f already used its fix rounds for $plan_ref; recreate this handoff with --supersedes" >&2
    done
  fi
  echo "$file"
  exit 0
fi

if [ "$cmd" = list ]; then
  [ -d "$handoff_dir" ] || { echo "(no handoff files in $handoff_dir)"; exit 0; }
  ls -1t "$handoff_dir"/*.md 2>/dev/null | while read -r f; do
    n=$(grep -c '^## Result — ' "$f" || true)
    printf '%s  (%s result%s)\n' "$f" "$n" "$([ "$n" = 1 ] || echo s)"
  done
  exit 0
fi

if [ "$cmd" != review ]; then
  [ -n "$brief" ] || die "--brief FILE (or - for stdin) is required"
  [ "$brief" = - ] || [ -f "$brief" ] || die "brief file not found: $brief"
fi
[ "$cmd" != review ] || append=0
[ -n "$append_to" ] || append_to=$brief
[ "$append_to" != - ] || append=0
[ "$append" = 0 ] || [ -f "$append_to" ] || die "--append-to file not found: $append_to"
# The Codex thread bound to a handoff lives next to it, written by `run`.
thread_file=""; [ "$append" = 0 ] || thread_file="${append_to%.md}.thread"
if [ "$cmd" = resume ] && [ -z "$thread" ] && [ "$use_last" = 0 ]; then
  [ -n "$thread_file" ] && [ -s "$thread_file" ] && thread=$(cat "$thread_file")
  [ -n "$thread" ] || die "no Codex thread bound to this handoff: pass --append-to <handoff> (written by run), --thread ID, or --last"
fi
[ -z "$thread" ] || printf '%s' "$thread" | grep -qE '^[A-Za-z0-9._-]+$' || die "invalid thread id: $thread"

if [ -z "$out" ]; then
  if [ "$append" = 1 ]; then
    out="${append_to%.md}.logs/$cmd-$stamp"
  else
    out="$home_dir/_adhoc/$(basename "$repo_root")-$cmd-$stamp"
  fi
fi

effort_cfg="model_reasoning_effort=\"$effort\""
case "$cmd" in
  run)
    argv=(codex exec -C "$cwd" -s workspace-write -c "$effort_cfg")
    [ "$worktree" = 0 ] || argv+=(--worktree)
    argv+=(--json -o "$out/report.md" -) ;;
  resume)
    # `codex exec resume` has no -C / -s: run from inside the repo and set the sandbox via config.
    # Resume the thread bound to this handoff, not whatever ran last in this directory
    # (a review or another task in the same dir would otherwise be picked up).
    argv=(codex exec resume -c 'sandbox_mode="workspace-write"' -c "$effort_cfg" --json -o "$out/report.md")
    if [ -n "$thread" ]; then argv+=("$thread" -); else argv+=(--last -); fi ;;
  review)
    # Read-only is a promise of this skill, so enforce it:
    #  - `review` has no -s flag: set the sandbox via config;
    #  - --ignore-user-config drops every MCP server and plugin (their tools run outside the
    #    sandbox; plugin-provided servers can't be disabled one by one). Auth is kept.
    #  - carry over only the user's own top-level `model` and `service_tier` (speed), so the review
    #    matches the user's setup; nothing else from config.toml is loaded.
    argv=(codex exec review --ignore-user-config -c 'sandbox_mode="read-only"' -c "$effort_cfg")
    user_model=$(cfg_top_val model)
    [ -z "$user_model" ] || argv+=(-c "model=\"$user_model\"")
    user_tier=$(cfg_top_val service_tier)
    [ -z "$user_tier" ] || argv+=(-c "service_tier=\"$user_tier\"")
    argv+=(-o "$out/report.md")
    [ -n "$scope" ] || scope="--uncommitted"
    if [ -z "$focus" ]; then
      argv+=("$scope"); [ -z "$scope_arg" ] || argv+=("$scope_arg")
    else
      # codex rejects scope flags together with a custom prompt: describe the scope in the prompt instead.
      case "$scope" in
        --uncommitted) what="the uncommitted changes (staged, unstaged and untracked; see git status / git diff HEAD)" ;;
        --base) what="the changes on the current branch relative to $scope_arg (git diff $scope_arg...HEAD)" ;;
        --commit) what="the changes introduced by commit $scope_arg (git show $scope_arg)" ;;
      esac
      argv+=("Review $what. Report concrete bugs with file:line, severity (P0/P1/P2) and a failure scenario. Focus: $focus")
    fi ;;
esac

cur_model=$(cfg_top_val model)
model_warn=""
if [ "$cmd" = resume ] && [ -n "$thread" ]; then
  prev_model=$(thread_model "$thread" "${append_to:-}")
  if [ -n "$cur_model" ] && [ -n "$prev_model" ] && [ "$cur_model" != "$prev_model" ]; then
    model_warn="WARNING: resuming thread $thread recorded with model=$prev_model while config.toml sets model=$cur_model (use 'new --supersedes' to start fresh on $cur_model)"
    echo "codex-task: $model_warn" >&2
  fi
fi

if [ "$dry" = 1 ]; then
  printf 'cd %q &&' "$cwd"; printf ' %q' "${argv[@]}"
  if [ "$cmd" != review ]; then
    if [ "$brief" = - ]; then printf ' < (stdin)'; else printf ' < %q' "$brief"; fi
  fi
  printf '\n'
  exit 0
fi

command -v codex >/dev/null || die "codex CLI not found"
if [ "$cmd" = resume ]; then
  [ "$append" = 1 ] && [ "$target_given" = 1 ] || die "resume needs --append-to <handoff> so fix rounds can be counted"
fi
mkdir -p "$out"
if [ "$brief" = - ]; then cat > "$out/brief.md"; brief="$out/brief.md"; fi
if [ "$cmd" = run ] && grep -q '^Supersedes: ' "$brief"; then
  has_root_cause "$brief" || die "a superseding handoff needs a filled-in 'Root cause:' line"
fi
if [ "$cmd" = resume ] && [ "$kind" = fix ]; then
  has_root_cause "$brief" || die "fix brief needs a 'Root cause:' line: the cause, and why this fix removes the whole class"
  rounds=$(fix_rounds "$append_to")
  [ "$rounds" -lt 3 ] || die "$rounds fix rounds used, no more allowed: simplify or redesign in a new handoff (new --supersedes)"
  [ "$rounds" -lt 2 ] || [ -n "$approved" ] || die "2 fix rounds used. Stop patching: remove the mechanism, relax the requirement or redesign (new --supersedes); see SKILL.md \"Review and fixes\""
elif [ "$cmd" = resume ]; then
  last=$(grep '^## Result — ' "$append_to" | tail -1)
  case "$last" in *" tree=unchanged"*) ;; *) die "amend is only for answering a stop that changed no files; use --kind fix" ;; esac
fi
before="" size_before=""
[ "$cmd" = review ] || { before=$(fingerprint); size_before=$(diff_size); }
echo "codex-task: $cmd started; logs: $out" >&2

set +e
if [ "$cmd" = review ]; then
  (cd "$cwd" && "${argv[@]}" > "$out/events.log" 2>&1 </dev/null)
else
  (cd "$cwd" && "${argv[@]}" > "$out/events.jsonl" 2> "$out/stderr.log" < "$brief")
fi
rc=$?
set -e

if [ "$cmd" = run ] && [ -s "$out/events.jsonl" ]; then
  thread=$(sed -n 's/.*"type":"thread.started","thread_id":"\([^"]*\)".*/\1/p' "$out/events.jsonl" | head -1)
  [ -z "$thread" ] || [ -z "$thread_file" ] || printf '%s\n' "$thread" > "$thread_file"
fi

if [ -s "$out/report.md" ]; then report=$(cat "$out/report.md")
else report="(no report produced; see $out)"; fi

tree=unknown size="" note=""
if [ "$cmd" != review ]; then
  # A managed worktree is edited elsewhere, so this checkout says nothing about it.
  if [ "$worktree" = 0 ] && [ "$before" != none ]; then
    if [ "$before" = "$(fingerprint)" ]; then tree=unchanged; else tree=changed; fi
  fi
  read -r files added deleted net <<< "$(diff_size)"
  grew=$((net - ${size_before##* }))
  size="Size vs HEAD: $files files, +$added / -$deleted (untracked included); outside tests this round: $grew net lines"
  [ "$cmd" = run ] || [ "$kind" = amend ] || [ "$grew" -le 40 ] ||
    note="NOTE: this fix grew non-test code by $grew lines. Did it add a mechanism? Then it is a redesign, not a fix."
fi
if [ "$cmd" != review ] && [ "$append" = 1 ]; then
  { printf '\n## Result — %s %s exit=%s thread=%s' "$cmd" "$(date '+%Y-%m-%d %H:%M')" "$rc" "${thread:-?}"
    [ "$cmd" != run ] || [ -z "$cur_model" ] || printf ' model=%s' "$cur_model"
    [ "$cmd" = run ] || printf ' kind=%s' "$kind"
    printf ' tree=%s\n\n' "$tree"
    [ -z "$model_warn" ] || printf '%s\n\n' "$model_warn"
    [ -z "$approved" ] || printf 'User approval for an extra round: "%s"\n\n' "$approved"
    printf '%s\n' "$size" ${note:+"$note"}
    printf '\n%s\n' "$report"; } >> "$append_to"
fi

echo "===== codex-task $cmd exit=$rc ====="
printf '%s\n' "$report"
[ -s "$out/report.md" ] || tail -n 20 "$out"/stderr.log "$out"/events.log 2>/dev/null || true
echo
echo "report: $out/report.md"
[ "$cmd" = review ] || printf '%s\n' "$size" ${note:+"$note"}
[ "$cmd" = review ] || [ "$append" = 0 ] || echo "appended to: $append_to"
[ -z "$thread" ] || [ "$cmd" = review ] || echo "codex thread: $thread"
exit "$rc"
