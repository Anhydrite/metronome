#!/usr/bin/env bash
# e2e.sh — One end-to-end scenario on a throwaway repository.
#
# Usage:
#   ./scripts/e2e.sh [--keep] [--help]
#
# What it does:
#   1. creates a throwaway git repo, a bare remote and a fake `gh`;
#   2. runs tests/e2e/driver.lua inside maki's Lua host, which composes the
#      real modules: init, submit, questions, analyze, schedule, implement,
#      checks, converge, review, PR, merge, deploy, resume and the protected
#      path guard;
#   3. judges the driver's result, the remote's main branch and the journal.
#
# `--keep` leaves the temporary directory in place for inspection.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
KEEP=false

usage() {
  cat <<EOF
Usage: $0 [--keep] [--help]

  --keep   Keep the temporary repository for inspection.
  --help   Show this help.
EOF
}

for arg in "$@"; do
  case "$arg" in
    --keep) KEEP=true ;;
    --help|-h) usage; exit 0 ;;
    *)
      echo "error: unknown option: $arg" >&2
      usage >&2
      exit 2
      ;;
  esac
done

TMP="$(mktemp -d)"
cleanup() {
  if [[ "$KEEP" == true ]]; then
    echo "kept: $TMP"
  else
    rm -rf "$TMP"
  fi
}
trap cleanup EXIT

E2E_DIR="$TMP/e2e"
E2E_REPO="$E2E_DIR/repo"
E2E_REMOTE="$E2E_DIR/remote.git"
E2E_STATE="$E2E_DIR/state"
E2E_NEG_STATE="$E2E_DIR/negative"
E2E_TASKS="$E2E_DIR/tasks"
E2E_WORKTREES="$E2E_DIR/worktrees"
E2E_RUNS="$E2E_DIR/runs"
E2E_CONFIG="$E2E_DIR/config.toml"
E2E_RESULT="$E2E_DIR/result.txt"
E2E_GH_MERGED="$E2E_DIR/gh-merged"
E2E_ERRFILE="${XDG_STATE_HOME:-$HOME/.local/state}/maki/metronome-e2e-error.txt"

# A free port for the deploy plan's real server. The driver's cleanup is only
# proven if the plan actually binds a socket, so the scenario picks a port the
# kernel reports as free and asserts it is released afterwards.
E2E_PORT="$(python3 -c 'import socket
s = socket.socket()
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()')"
if ! [[ "$E2E_PORT" =~ ^[0-9]+$ ]]; then
  echo "FAIL: cannot allocate a free port for the deploy scenario" >&2
  exit 1
fi

mkdir -p "$E2E_DIR/bin" "$E2E_STATE" "$E2E_NEG_STATE" "$E2E_TASKS" "$E2E_WORKTREES" "$E2E_RUNS"

# A fake `gh`: create prints a URL, view reports the state, merge really pushes
# the branch to main so the post-merge checks see the change.
cat >"$E2E_DIR/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
cmd="${1:-} ${2:-}"
case "$cmd" in
  "pr create")
    echo "https://github.com/example/e2e/pull/7"
    ;;
  "pr view")
    if [[ -f "${E2E_GH_MERGED:?}" ]]; then
      echo '{"number":7,"url":"https://github.com/example/e2e/pull/7","state":"MERGED"}'
    else
      echo '{"number":7,"url":"https://github.com/example/e2e/pull/7","state":"OPEN"}'
    fi
    ;;
  "pr merge")
    git push origin HEAD:main >/dev/null
    touch "${E2E_GH_MERGED:?}"
    ;;
  *)
    exit 0
    ;;
esac
GH
chmod +x "$E2E_DIR/bin/gh"

# A fake `metronome` engine: the plugin owns no convergence diff, so the driver
# asks the binary and reads its verdict. The real engine proves that logic in
# tests/engine-skill.sh; here the fake proves the bridge's command shape and the
# verdict it parses.
cat >"$E2E_DIR/bin/metronome" <<'ENGINE'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"${E2E_ENGINE_LOG:?}"
if [[ "${1:-} ${2:-}" == "run --task" ]]; then
  shift
  task=""; state=""; repo=""; base="main"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --task) task="$2"; shift 2 ;;
      --state-dir) state="$2"; shift 2 ;;
      --repo) repo="$2"; shift 2 ;;
      --base-ref) base="$2"; shift 2 ;;
      *) shift ;;
    esac
  done
  wt="$state/worktrees/$task"
  branch="metronome/$task"
  mkdir -p "$state/worktrees"
  if [[ ! -d "$wt" ]]; then
    if git -C "$repo" rev-parse --verify --quiet "refs/heads/$branch" >/dev/null; then
      git -C "$repo" worktree add "$wt" "$branch" >/dev/null
    else
      git -C "$repo" worktree add -b "$branch" "$wt" "origin/$base" >/dev/null
    fi
  fi
  printf 'hello from metronome\n' >"$wt/app.txt"
  git -C "$wt" -c user.name=E2E -c user.email=e2e@example.com add -A
  if ! git -C "$wt" -c user.name=E2E -c user.email=e2e@example.com diff --cached --quiet; then
    git -C "$wt" -c user.name=E2E -c user.email=e2e@example.com commit -qm "feat: app"
  fi
  sha="$(git -C "$wt" rev-parse HEAD)"
  printf '%s done tokens=0 log=- checks=green commit=%s worktree=%s\n' "$task" "$sha" "$wt"
  exit 0
fi
if [[ "${1:-} ${2:-}" == "converge check" ]]; then
  printf 'converged changed=1 missing=0 unexpected=0 unchanged=0 optional=0\n'
  exit 0
fi
if [[ "${1:-} ${2:-}" == "checks run" ]]; then
  shift 2
  task=""; state=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --task) task="$2"; shift 2 ;;
      --state-dir) state="$2"; shift 2 ;;
      --cwd|--timeout-secs|--plan) shift 2 ;;
      *) shift ;;
    esac
  done
  mkdir -p "$state/checks"
  report="$state/checks/$task.json"
  printf '{"task":"%s","ok":true,"ran":1,"failed":[],"results":[{"command":"true","code":0,"ok":true,"duration_ms":1,"timed_out":false,"stdout":"","stderr":""}],"ran_at":1}\n' "$task" >"$report"
  echo "$task green 1 check(s) report=$report"
  exit 0
fi
echo "unexpected: $*" >&2
exit 2
ENGINE
chmod +x "$E2E_DIR/bin/metronome"

# Throwaway repository and bare remote.
git init -q -b main "$E2E_REPO"
git -C "$E2E_REPO" config user.email "e2e@example.com"
git -C "$E2E_REPO" config user.name "E2E"
printf '# e2e\n' >"$E2E_REPO/README.md"
printf '# Review rules\n\n- No secrets in the diff.\n' >"$E2E_REPO/review-rules.md"
# A real deploy plan: the driver runs this block for real (`script = true`), so
# the scenario launches a server on a declared port and the deploy cleanup has
# something concrete to stop and release. The port is baked in because the plan
# text is what the cleanup reads to learn which port it owns.
cat >"$E2E_REPO/deploy.md" <<'PLAN'
# Deploy

Serve the site on port: __PORT__.

```sh
nohup python3 -m http.server __PORT__ --bind 127.0.0.1 >/dev/null 2>&1 </dev/null &
python3 -c 'import socket, sys, time
for _ in range(100):
    sock = socket.socket()
    if sock.connect_ex(("127.0.0.1", __PORT__)) == 0:
        sock.close()
        print("serving")
        sys.exit(0)
    time.sleep(0.05)
sys.exit("server did not start")'
echo deployed
```
PLAN
sed -i "s/__PORT__/$E2E_PORT/g" "$E2E_REPO/deploy.md"
git -C "$E2E_REPO" add -A
git -C "$E2E_REPO" commit -q -m "chore: init"
git init -q --bare "$E2E_REMOTE"
git -C "$E2E_REPO" remote add origin "$E2E_REMOTE"
git -C "$E2E_REPO" push -q -u origin main

# Config: the shipped template, pointed at the throwaway repo and main.
sed -e "s|/absolute/path/to/your/repo|$E2E_REPO|" \
  -e 's|base_ref = "master"|base_ref = "main"|' \
  "$ROOT/templates/config.toml" >"$E2E_CONFIG"

export E2E_DIR E2E_REPO E2E_STATE E2E_TASKS E2E_WORKTREES E2E_RUNS
export E2E_CONFIG E2E_RESULT E2E_GH_MERGED
export E2E_NEG_STATE E2E_PORT
export E2E_ENGINE="$E2E_DIR/bin/metronome"
export E2E_ENGINE_LOG="$E2E_DIR/engine.log"
export METRONOME_E2E_DRIVER="$ROOT/tests/e2e/driver.lua"
export PATH="$E2E_DIR/bin:$PATH"

rm -f "$E2E_ERRFILE" "$E2E_RESULT"

echo "Metronome end-to-end"
echo "  repo:   $E2E_REPO"
echo "  remote: $E2E_REMOTE"
echo "  state:  $E2E_STATE"
echo ""

# `maki index` exits non-zero for reasons unrelated to plugins, so the driver's
# result file is the judge, not the exit code.
(cd "$ROOT" && maki --trust index "$ROOT/README.md" >/dev/null 2>&1) || true

if [[ -f "$E2E_ERRFILE" ]]; then
  echo "FAIL: the E2E driver could not run:" >&2
  cat "$E2E_ERRFILE" >&2
  exit 1
fi

if [[ ! -f "$E2E_RESULT" ]]; then
  echo "FAIL: the E2E driver produced no result at $E2E_RESULT" >&2
  exit 1
fi

cat "$E2E_RESULT"

if grep -q '^FAIL' "$E2E_RESULT"; then
  echo "FAIL: at least one E2E check failed" >&2
  exit 1
fi

if ! grep -q '^PASS$' "$E2E_RESULT"; then
  echo "FAIL: the E2E driver did not finish" >&2
  exit 1
fi

# The merge must really have landed on the remote, not only in the journal.
if ! git --git-dir="$E2E_REMOTE" show main:app.txt 2>/dev/null | grep -q "hello from metronome"; then
  echo "FAIL: the remote main does not contain the implemented change" >&2
  exit 1
fi
echo "ok[remote]: main contains app.txt"

if ! grep -q '"status":"deployed"' "$E2E_STATE/state.jsonl"; then
  echo "FAIL: the journal never records the deployed status" >&2
  exit 1
fi
echo "ok[journal]: the task reached deployed"

# The autonomy proof: a transient failure must have been repaired on its own.
# Match the exact prefix the guard accepts, not a bare substring: a note worded
# `task <id>: automatic retry …` would pass a loose search and never count.
if ! grep -q 'automatic retry: cause=' "$E2E_STATE/state.jsonl"; then
  echo "FAIL: the journal has no automatic retry record" >&2
  exit 1
fi
echo "ok[journal]: an automatic retry was attempted"

# The retry is driven by the typed failure the engine leaves, not by a message
# classifier: the note must name the injected cause and a positive wait, so a
# retry with `cause=unknown` or `delay=0s` cannot pass as the autonomy proof.
RETRY_NOTE="$(grep -o 'automatic retry: cause=[^"]*' "$E2E_STATE/state.jsonl" | head -n 1)"
case "$RETRY_NOTE" in
  *cause=network*) ;;
  *)
    echo "FAIL: the automatic retry does not carry the typed cause: ${RETRY_NOTE:-none}" >&2
    exit 1
    ;;
esac
if [[ "$RETRY_NOTE" == *delay=0s* ]]; then
  echo "FAIL: the automatic retry waits no time: $RETRY_NOTE" >&2
  exit 1
fi
echo "ok[journal]: the automatic retry carries the typed cause and a planned wait"

# Deploy cleanup: no git lock or interrupted rebase may survive the run.
if [[ -e "$E2E_REPO/.git/index.lock" ]]; then
  echo "FAIL: the run left a git index.lock behind" >&2
  exit 1
fi
if [[ -e "$E2E_REPO/.git/REBASE_HEAD" ]]; then
  echo "FAIL: the run left an interrupted rebase behind" >&2
  exit 1
fi
echo "ok[cleanup]: no git lock or interrupted rebase is left behind"

# The plan really launched a server (the driver's deploy would not have
# succeeded otherwise), and the cleanup named the process group and the port.
if ! grep -q '## Cleanup' "$E2E_STATE"/deploy/*.log 2>/dev/null; then
  echo "FAIL: the deploy log records no cleanup summary" >&2
  exit 1
fi
if ! grep -q "ports: .*$E2E_PORT" "$E2E_STATE"/deploy/*.log 2>/dev/null; then
  echo "FAIL: the deploy cleanup did not report the port it released" >&2
  exit 1
fi
echo "ok[cleanup]: the deploy log records the released port $E2E_PORT"

# ... and the socket is really gone: no listener and no orphan process.
if [[ -n "$(ss -ltnH "sport = :$E2E_PORT" 2>/dev/null)" ]]; then
  echo "FAIL: the deploy server's port $E2E_PORT is still held after the run" >&2
  exit 1
fi
if pgrep -f "http.server $E2E_PORT" >/dev/null 2>&1; then
  echo "FAIL: the deploy server process is still running after the run" >&2
  pgrep -af "http.server $E2E_PORT" >&2 || true
  exit 1
fi
echo "ok[cleanup]: the deploy server's port and process are gone"

# No worktree may outlive the run: only the main checkout remains registered.
leftover_worktrees="$(git -C "$E2E_REPO" worktree list --porcelain \
  | grep '^worktree ' | grep -vxF "worktree $E2E_REPO" || true)"
if [[ -n "$leftover_worktrees" ]]; then
  echo "FAIL: the run left a git worktree behind:" >&2
  echo "$leftover_worktrees" >&2
  exit 1
fi
echo "ok[cleanup]: no leftover worktree is registered"

# The guard: no task may finish failed without an automatic retry attempted.
if ! "$ROOT/tests/retry-proof.sh" "$E2E_STATE/state.jsonl"; then
  echo "FAIL: the journal has a task that ended failed with no retry attempted" >&2
  exit 1
fi
echo "ok[retry-proof]: every failed task was retried automatically"

# The failing verdict on data the scenario really produced: the driver journaled
# a terminal credentials failure that no automatic retry can clear. The guard
# must turn red and name that task and its cause.
NEG_OUT="$TMP/neg.err"
if "$ROOT/tests/retry-proof.sh" "$E2E_NEG_STATE/state.jsonl" >/dev/null 2>"$NEG_OUT"; then
  echo "FAIL: the guard accepted a journal with an unrecovered failure" >&2
  exit 1
fi
if ! grep -q 'T-20261114-e900' "$NEG_OUT"; then
  echo "FAIL: the guard did not name the unrecovered task" >&2
  cat "$NEG_OUT" >&2
  exit 1
fi
if ! grep -qi 'auth' "$NEG_OUT"; then
  echo "FAIL: the guard did not name the unrecovered task's cause" >&2
  cat "$NEG_OUT" >&2
  exit 1
fi
echo "ok[retry-proof]: an unrecovered failure turns the guard red"

echo "PASS"
