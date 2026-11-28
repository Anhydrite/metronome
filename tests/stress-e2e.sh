#!/usr/bin/env bash
# T-20261128-0010 — full-scale CI gate for the 16-task stress harness.
#
# This test runs the real harness (scripts/e2e-stress.sh) at FULL scale: no
# `--tasks` reduction, 16 intentions, project.max_parallel = 16 and
# max_parallel_qualifiers = 4 on a green throwaway base, with unattended merge
# and deploy. It then judges the harness from two independent angles:
#
#   1. the harness's own contract: exact `PASS`, no `FAIL: TASK ...` line, and
#      the expected per-task report lines;
#   2. the artifacts the harness left behind (`--keep`): the journal
#      (state.jsonl), the fake gh journal and PR states, the post-merge check
#      reports, the final expectations written by the driver, the throwaway
#      repository's git metadata, and the live process table.
#
# The artifacts are the point: a harness that printed PASS without really
# merging 16 PRs, without a green base after every merge, or while leaving a
# git residue / an orphan process behind must fail here, by task id and cause.
#
# Bounds and determinism (q2): one 20-minute wall clock (WALL below) covers the
# whole harness -- base phase and run phase together, with the harness drawing
# a shorter per-task bound from it -- and an outer `timeout` guards against a
# hung script. On expiry the harness names the phase and this test names every
# task still active with its status and phase. The fixture is seeded, no model
# is called, and the only network-shaped dependency is the fake `gh` created by
# the harness. A complete run takes well under a minute on a normal machine.
#
# The test is written red first: it fails until the harness is complete, then
# passes without any of its assertions being relaxed.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HARNESS="$ROOT/scripts/e2e-stress.sh"

# Full scale, never reduced.
TASKS=16
# q2: 20 minutes of wall clock for the 16 tasks. The harness owns the per-phase
# and per-task bounds; this is the single budget it may not exceed.
WALL=1200
OUTER=$((WALL + 60))

WORK="$(mktemp -d)"
# Pin the harness's mktemp root inside our own directory so the evidence can be
# found even if the outer timeout kills the harness before its EXIT trap runs.
export TMPDIR="$WORK/tmp"
mkdir -p "$TMPDIR"
LOG="$WORK/harness.log"

cleanup() {
  # A watcher or the harness itself must never outlive the test.
  local pid
  for pid in $(jobs -p 2>/dev/null); do
    kill "$pid" 2>/dev/null || true
  done
  rm -rf "$WORK"
}
trap cleanup EXIT

# Relay every `FAIL: TASK <id>: <cause>` line the harness produced, verbatim,
# before reporting the test's own (never more lenient) verdict.
relay_harness_fails() {
  [[ -f "$LOG" ]] || return 0
  grep -E '^FAIL: ' "$LOG" >&2 || true
}

fail() {
  relay_harness_fails
  echo "FAIL: $*" >&2
  exit 1
}

ok() {
  echo "ok[$*]"
}

[[ -f "$HARNESS" ]] || fail "$HARNESS is missing"
command -v timeout >/dev/null 2>&1 || fail "timeout(1) is required to bound the harness"
command -v git >/dev/null 2>&1 || fail "git(1) is required to read the evidence"
command -v tar >/dev/null 2>&1 || fail "tar(1) is required to check the merged base"
command -v ps >/dev/null 2>&1 || fail "ps(1) is required to prove no process survived"

# Name every task that is not in a terminal status yet, with its phase. Used
# when the harness hits the wall clock, so the failure identifies who was still
# running instead of a bare timeout.
report_active() {
  local evidence="$1"
  local journal="$evidence/state/state.jsonl"
  if [[ ! -f "$journal" ]]; then
    echo "FAIL: TASK (global): no journal to name the tasks still active at the ${WALL}s wall clock" >&2
    return 0
  fi
  awk '/"kind":"status"/ {
      id = ""; st = ""; ph = "";
      if (match($0, /"task_id":"[^"]*"/)) id = substr($0, RSTART + 11, RLENGTH - 12);
      if (match($0, /"status":"[^"]*"/)) st = substr($0, RSTART + 10, RLENGTH - 11);
      if (match($0, /"phase":"[^"]*"/)) ph = substr($0, RSTART + 9, RLENGTH - 10);
      if (id != "") { s[id] = st; p[id] = ph; if (!(id in seen)) { seen[id] = 1; order[++n] = id } }
    }
    END { for (i = 1; i <= n; i++) print order[i] "\t" s[order[i]] "\t" p[order[i]] }' \
    "$journal" >"$WORK/active.tsv"
  awk -F'\t' -v w="$WALL" '
    $2 != "merged" && $2 != "deployed" && $2 != "failed" &&
    $2 != "stalled" && $2 != "abandoned" {
      ph = $3; if (ph == "") ph = "unknown";
      print "FAIL: TASK " $1 ": still active at the " w "s wall clock (status=" $2 ", phase=" ph ")"
    }' "$WORK/active.tsv" >&2
}

# --- Run the real harness at full scale ---------------------------------------

echo "stress-e2e: full scale, $TASKS tasks, ${WALL}s wall clock"
rc=0
(cd "$ROOT" && timeout --kill-after=5 "$OUTER" \
  bash "$HARNESS" --keep --timeout "$WALL") >"$LOG" 2>&1 || rc=$?

# Locate the evidence directory: the `--keep` marker first, then the pinned
# mktemp root (the harness may have been killed before it printed the marker).
evidence=""
kept="$(sed -n 's/^kept: //p' "$LOG" | tail -n 1)"
if [[ -n "$kept" && -d "$kept/e2e" ]]; then
  evidence="$kept/e2e"
else
  evidence="$(find "$TMPDIR" -maxdepth 5 -type d -path '*/e2e' -print -quit 2>/dev/null || true)"
fi

if (( rc != 0 )); then
  if (( rc == 124 || rc == 137 )); then
    echo "FAIL: TASK (global): the harness exceeded the ${OUTER}s outer guard" >&2
  fi
  [[ -n "$evidence" ]] && report_active "$evidence"
  fail "the stress harness exited $rc at full scale ($TASKS tasks, ${WALL}s wall clock)"
fi

# --- The harness's own contract -----------------------------------------------

grep -qx 'PASS' "$LOG" || fail "the harness printed no exact PASS line"
if grep -q '^FAIL' "$LOG"; then
  fail "the harness printed a FAIL line yet still exited 0"
fi
ok "harness: exit 0 with PASS at full scale"

[[ -n "$evidence" && -d "$evidence" ]] \
  || fail "the harness left no evidence directory to judge (--keep artifacts)"
ok "evidence: $evidence"

# Per-task report lines: exactly 16 distinct tasks, each merged or deployed.
grep -E '^TASK T-[0-9]{8}-[a-z0-9]{4} ' "$LOG" \
  | sed -E 's/^TASK ([^ ]+) (.+)$/\1\t\2/' >"$WORK/tasks.tsv"
count="$(awk 'END { print NR }' "$WORK/tasks.tsv")"
[[ "$count" -eq "$TASKS" ]] \
  || fail "the harness reported $count task lines, expected exactly $TASKS"
distinct="$(cut -f1 "$WORK/tasks.tsv" | sort -u | wc -l | tr -d ' ')"
[[ "$distinct" -eq "$TASKS" ]] \
  || fail "the harness reported $distinct distinct task ids, expected exactly $TASKS"
if ! awk -F'\t' '$2 != "merged" && $2 != "deployed" {
    print "FAIL: TASK " $1 ": reported status \x27" $2 "\x27 instead of merged/deployed"; bad = 1
  } END { exit bad ? 1 : 0 }' "$WORK/tasks.tsv" >&2; then
  fail "at least one task did not reach merged or deployed"
fi
ok "reported: $TASKS/$TASKS merged or deployed"

# --- Full-scale configuration is what actually ran ----------------------------

cfg="$evidence/config.toml"
[[ -f "$cfg" ]] || fail "no generated config in the evidence"
grep -qE '^max_parallel = 16$' "$cfg" \
  || fail "the run did not use max_parallel = 16"
awk -F'=' '/^max_parallel_qualifiers[[:space:]]*=/ {
    v = $2; gsub(/[^0-9]/, "", v); if (v + 0 >= 4) found = 1
  } END { exit found ? 0 : 1 }' "$cfg" \
  || fail "the run did not use max_parallel_qualifiers >= 4"
for expected in 'auto_merge = true' 'auto_deploy = true' 'confirm = false'; do
  grep -qF "$expected" "$cfg" \
    || fail "the run did not use '$expected' (unattended merge/deploy)"
done
ok "config: max_parallel=16, qualifiers>=4, unattended merge/deploy"

# --- Journal: terminal statuses, no failure, no max_parallel overrun ----------

journal="$evidence/state/state.jsonl"
[[ -s "$journal" ]] || fail "no non-empty state.jsonl in the evidence"

# Every status event, in order, then the last status per task.
awk '/"kind":"status"/ {
    id = ""; st = ""; ph = "";
    if (match($0, /"task_id":"[^"]*"/)) id = substr($0, RSTART + 11, RLENGTH - 12);
    if (match($0, /"status":"[^"]*"/)) st = substr($0, RSTART + 10, RLENGTH - 11);
    if (match($0, /"phase":"[^"]*"/)) ph = substr($0, RSTART + 9, RLENGTH - 10);
    if (id != "") print id "\t" st "\t" ph
  }' "$journal" >"$WORK/journal-events.tsv"
awk -F'\t' '{ s[$1] = $2; p[$1] = $3; if (!($1 in seen)) { seen[$1] = 1; order[++n] = $1 } }
  END { for (i = 1; i <= n; i++) print order[i] "\t" s[order[i]] "\t" p[order[i]] }' \
  "$WORK/journal-events.tsv" >"$WORK/journal-final.tsv"

# The journal must know exactly the reported tasks.
cut -f1 "$WORK/journal-final.tsv" | sort >"$WORK/journal-ids.txt"
cut -f1 "$WORK/tasks.tsv" | sort >"$WORK/reported-ids.txt"
if ! diff -u "$WORK/reported-ids.txt" "$WORK/journal-ids.txt" >/dev/null 2>&1; then
  echo "FAIL: TASK (global): the journal and the report disagree on the task set" >&2
  diff -u "$WORK/reported-ids.txt" "$WORK/journal-ids.txt" >&2 || true
  exit 1
fi

# Each task must end merged or deployed; anything else is named with the status
# the journal recorded.
if ! awk -F'\t' '$2 != "merged" && $2 != "deployed" {
    print "FAIL: TASK " $1 ": state.jsonl ends at \x27" $2 "\x27 instead of merged/deployed"; bad = 1
  } END { exit bad ? 1 : 0 }' "$WORK/journal-final.tsv" >&2; then
  fail "the journal shows a task that did not end merged or deployed"
fi
for status in failed stalled abandoned; do
  n="$(awk -F'\t' -v s="$status" '$2 == s { c++ } END { print c + 0 }' "$WORK/journal-final.tsv")"
  [[ "$n" -eq 0 ]] \
    || fail "the journal ends $n task(s) as '$status', expected 0"
done
ok "journal: $TASKS/$TASKS terminal as merged/deployed, 0 failed, 0 stalled, 0 abandoned"

peak="$(awk -F'\t' '
  BEGIN { split("running verifying reviewing merging deploying", a, " "); for (i in a) active[a[i]] = 1 }
  {
    id = $1; st = $2
    if (st in active) {
      if (!on[id]) { on[id] = 1; c++; if (c > peak) peak = c }
    } else if (on[id]) { delete on[id]; c-- }
  }
  END { print peak + 0 }' "$WORK/journal-events.tsv")"
[[ "$peak" -le "$TASKS" ]] \
  || fail "max_parallel 16 was exceeded: the journal shows $peak tasks active at once"
[[ "$peak" -eq "$TASKS" ]] \
  || fail "only $peak of $TASKS tasks were active at once: the run was not fully parallel"
ok "concurrency: $peak tasks active at once, max_parallel 16 never exceeded"

# --- Fake gh: every PR really created, really merged --------------------------

prs="$evidence/gh-prs.log"
calls="$evidence/gh-calls.log"
[[ -f "$prs" ]] || fail "no fake gh merge journal in the evidence"
[[ -f "$calls" ]] || fail "no fake gh call journal in the evidence"

merged_prs="$(grep -c ' MERGED$' "$prs" || true)"
[[ "$merged_prs" -eq "$TASKS" ]] \
  || fail "the fake gh logged $merged_prs merged PRs, expected exactly $TASKS"
merged_tasks="$(awk '$NF == "MERGED" { print $3 }' "$prs" | sort -u | wc -l | tr -d ' ')"
[[ "$merged_tasks" -eq "$TASKS" ]] \
  || fail "the fake gh merged $merged_tasks distinct tasks, expected exactly $TASKS"
merged_numbers="$(grep -oE '#[0-9]+' "$prs" | sort -u | wc -l | tr -d ' ')"
[[ "$merged_numbers" -eq "$TASKS" ]] \
  || fail "the fake gh merged $merged_numbers distinct PR numbers, expected exactly $TASKS"

# Each merged PR must exist as a real gh PR state file and be MERGED, and every
# merged task must be one the harness reported.
while read -r kind num id state; do
  [[ "$kind" == "pr" ]] || continue
  n="${num#\#}"
  [[ "$state" == "MERGED" ]] \
    || fail "TASK $id: PR #$n did not end MERGED (fake gh reports '$state')"
  f="$evidence/gh-state/$n.state"
  [[ -f "$f" ]] || fail "TASK $id: PR #$n has no persisted state"
  [[ "$(cat "$f")" == "MERGED" ]] \
    || fail "TASK $id: PR #$n is not really merged (state file says '$(cat "$f")')"
  grep -qxF "$id" "$WORK/reported-ids.txt" \
    || fail "TASK $id: a PR was merged for a task the harness did not report"
  grep -qxF "$id" <(awk '$NF == "MERGED" { print $3 }' "$prs") \
    || fail "TASK $id: the reported task never appears in the merge journal"
done <"$prs"

# Every merge must match a create for the same PR number and the same task, and
# every created PR must really have been merged: an extra create with no merge is
# residue the merge journal alone would hide.
awk '$1 == "pr" && $2 == "create" { created[$4] = $3; next }
  $1 == "pr" && $2 == "merge" {
    n = $4
    if (created[n] != $3) {
      print "FAIL: TASK " $3 ": PR " n " merged but created for " (created[n] == "" ? "nobody" : created[n]); bad = 1
    }
    merged[n] = 1
  }
  END {
    for (n in created) {
      if (!(n in merged)) {
        print "FAIL: TASK " created[n] ": PR " n " was created but never merged (residue)"; bad = 1
      }
    }
    exit bad ? 1 : 0
  }' "$calls" >&2 \
  || fail "a merged PR does not match its create call, or a created PR was never merged"

# Exactly one PR create per task, no retries or stray creations.
created_calls="$(awk '$1 == "pr" && $2 == "create"' "$calls" | wc -l | tr -d ' ')"
[[ "$created_calls" -eq "$TASKS" ]] \
  || fail "the fake gh recorded $created_calls PR create calls, expected exactly $TASKS"

# No OPEN or leftover PR state may survive: every persisted PR must be MERGED,
# and there must be exactly one state file per task.
shopt -s nullglob
state_files=0
for f in "$evidence"/gh-state/*.state; do
  n="$(basename "$f" .state)"
  st="$(cat "$f")"
  [[ "$st" == "MERGED" ]] \
    || fail "PR #$n was left '$st' (not MERGED): an unmerged pull request remains"
  state_files=$((state_files + 1))
done
shopt -u nullglob
[[ "$state_files" -eq "$TASKS" ]] \
  || fail "the fake gh persisted $state_files PR state files, expected exactly $TASKS"
ok "fake gh: $merged_tasks merged tasks / $merged_numbers distinct PRs, $created_calls creates, $state_files states all MERGED"

# --- Green base after every merge ---------------------------------------------

[[ -d "$evidence/state/checks" ]] || fail "no post-merge checks directory in the evidence"
checks=0
while IFS= read -r id; do
  report="$evidence/state/checks/$id.json"
  [[ -f "$report" ]] \
    || fail "TASK $id: no post-merge check report (the base was not re-checked after its merge)"
  grep -q '"ok":true' "$report" \
    || fail "TASK $id: the base was not green after its merge"
  checks=$((checks + 1))
done <"$WORK/reported-ids.txt"
[[ "$checks" -eq "$TASKS" ]] \
  || fail "only $checks of $TASKS post-merge check reports are present"
base_green_lines="$(grep -c 'merged and the base is green\]' "$LOG" || true)"
[[ "$base_green_lines" -eq "$TASKS" ]] \
  || fail "the harness reported $base_green_lines green bases after merge, expected $TASKS"
ok "checks: $checks/$TASKS post-merge reports green and $base_green_lines green-base lines"

# --- Overlapping files: conflicts repaired without a human --------------------

repairs="$(grep -c 'conflict repaired on the fresh base' "$LOG" || true)"
[[ "$repairs" -ge 4 ]] \
  || fail "TASK (global): only $repairs automatic merge repairs; the overlapping tasks did not really conflict"
grep -q '^ok\[merge conflicts repaired automatically: [1-9]' "$LOG" \
  || fail "TASK (global): the harness never claimed to repair merge conflicts automatically"
grep -qi 'human\|escalat\|manual' "$LOG" \
  && fail "TASK (global): the run mentions human intervention (escalation) despite overlapping files"
ok "conflicts: $repairs automatic repairs, no escalation"

# --- Final base on the remote carries every task's bytes ----------------------

expect="$evidence/base-expect.tsv"
[[ -s "$expect" ]] || fail "the driver wrote no final-base expectations"
remote="$evidence/remote.git"
[[ -d "$remote" ]] || fail "no bare remote in the evidence"

private_rows=0
shared_rows=0
while IFS=$'\t' read -r kind id path; do
  [[ -n "${kind:-}" ]] || continue
  if ! content="$(git --git-dir="$remote" show "main:$path" 2>/dev/null)"; then
    fail "TASK $id: missing from the merged remote main: $path"
  fi
  case "$kind" in
    shared)
      grep -qF "written by $id" <<<"$content" \
        || fail "TASK $id: the remote main lost this task's bytes in the shared file $path"
      shared_rows=$((shared_rows + 1))
      ;;
    private)
      grep -qF "owned by $id" <<<"$content" \
        || fail "TASK $id: the remote main does not carry this task's bytes in $path"
      private_rows=$((private_rows + 1))
      ;;
    *)
      fail "TASK $id: unknown final-base expectation '$kind'"
      ;;
  esac
done <"$expect"
(( private_rows > 0 && shared_rows > 0 )) \
  || fail "the final-base expectations cover no private and/or no shared file"
ok "remote main: $private_rows private files and $shared_rows shared-file markers verified"

# The merged base itself, checked out from the remote, must be green.
final="$WORK/final-base"
mkdir -p "$final"
if ! git --git-dir="$remote" archive main | tar -x -C "$final"; then
  fail "TASK (global): cannot extract the merged remote main"
fi
if ! (cd "$final" && sh check.sh >/dev/null 2>&1); then
  fail "TASK (global): the merged remote main is not green (check.sh fails)"
fi
ok "remote main: check.sh is green on the merged base"

# --- No git residue -----------------------------------------------------------

repo="$evidence/repo"
gitdir="$repo/.git"
[[ -d "$gitdir" ]] || fail "no throwaway repository in the evidence"
for marker in REBASE_HEAD MERGE_HEAD CHERRY_PICK_HEAD BISECT_LOG index.lock HEAD.lock; do
  [[ -e "$gitdir/$marker" ]] \
    && fail "TASK (global): git residue present after the run: $marker"
done
for dir in rebase-merge rebase-apply; do
  [[ -d "$gitdir/$dir" ]] \
    && fail "TASK (global): git residue present after the run: $dir/"
done
status="$(git -C "$repo" status --porcelain 2>&1)" \
  || fail "TASK (global): cannot read the throwaway repository status: $status"
[[ -z "$status" ]] \
  || fail "TASK (global): the throwaway repository is dirty after the run: $status"
stash="$(git -C "$repo" stash list 2>/dev/null || true)"
[[ -z "$stash" ]] \
  || fail "TASK (global): a stash survived the run: $stash"
worktrees="$(git -C "$repo" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p')"
wt_count="$(printf '%s\n' "$worktrees" | grep -c . || true)"
[[ "$wt_count" -eq 1 ]] \
  || fail "TASK (global): $wt_count worktrees remain registered, expected only the main one: $worktrees"
leftover_wt="$(find "$evidence/worktrees" -mindepth 1 -print -quit 2>/dev/null || true)"
[[ -z "$leftover_wt" ]] \
  || fail "TASK (global): a task worktree survived the run: $leftover_wt"
ok "git: no residue (markers, locks, worktrees, stash) and a clean repository"

# --- No orphan process --------------------------------------------------------

ps_out="$(ps -eo pid=,ppid=,args= 2>/dev/null || true)"
[[ -n "$ps_out" ]] \
  || fail "TASK (global): cannot read the process table to prove no process survived"
leftover=0
while IFS= read -r line; do
  [[ -n "$line" ]] || continue
  pid="${line%% *}"
  [[ "$pid" == "$$" ]] && continue
  case "$line" in
    *"$TMPDIR"*|*"$evidence"*)
      echo "FAIL: TASK (global): orphan process $pid survived the run: $line" >&2
      leftover=1
      ;;
  esac
done <<<"$ps_out"
(( leftover == 0 )) || fail "processes from the stress run survived it"

# The harness's `exec`ed maki process is identified by its pid file, whose
# command line carries no temporary path, so it is checked separately.
pidfile="$evidence/maki.pid"
if [[ -f "$pidfile" ]]; then
  maki_pid="$(cat "$pidfile" 2>/dev/null || true)"
  if [[ -n "$maki_pid" ]]; then
    survivor="$(awk -v p="$maki_pid" '$1 == p && /maki/ { print }' <<<"$ps_out")"
    [[ -z "$survivor" ]] \
      || fail "TASK (global): the maki process $maki_pid survived the run: $survivor"
  fi
fi
ok "processes: no orphan maki, git or gh process survived"

echo "PASS"
