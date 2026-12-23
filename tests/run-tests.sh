#!/usr/bin/env bash
# Behaviour tests for bin/agent-pane and bin/zellij-resurrect-hook.
#
# Runs with stub claude/codex binaries in a throwaway HOME; touches nothing
# real. Requires: bash, sqlite3, setsid, ps.
#
#   tests/run-tests.sh

set -euo pipefail

REPO="$(cd -- "$(dirname -- "$0")/.." && pwd)"
AGENT_PANE="$REPO/bin/agent-pane"
HOOK="$REPO/bin/zellij-resurrect-hook"
PASS=0
FAIL=0

WORK=$(mktemp -d)
cleanup() {
  pkill -P $$ 2>/dev/null || true
  find "$WORK" -mindepth 1 -delete
  rmdir "$WORK"
}
trap cleanup EXIT

export HOME="$WORK/home"
export CODEX_HOME="$HOME/.codex"
export AGENT_PANE_CLAUDE_BIN="$WORK/stub-claude"
export AGENT_PANE_CODEX_BIN="$WORK/stub-codex"
export AGENT_PANE_CODEX_WATCH_SECS=1
export STUB_OUT="$WORK/stub.out"
unset XDG_STATE_HOME LOG_LEVEL
STATE="$HOME/.local/state/agent-pane"
PROJECT="$WORK/project"

# --- helpers ----------------------------------------------------------------

check() {
  local name=$1 expected=$2 actual=$3
  if [[ $expected == "$actual" ]]; then
    PASS=$((PASS + 1))
    printf 'ok   %s\n' "$name"
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL %s\n     expected: %s\n     actual:   %s\n' "$name" "$expected" "$actual"
  fi
}

reset_state() {
  find "$WORK" -mindepth 1 -delete
  mkdir -p "$HOME/.claude/projects" "$CODEX_HOME" "$PROJECT"
  # The stubs record their arguments, then optionally run $STUB_ACTION and
  # sleep $STUB_SLEEP seconds so tests can inspect the live process tree.
  local stub
  for stub in stub-claude stub-codex; do
    cat >"$WORK/$stub" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >"$STUB_OUT"
if [[ -n ${STUB_ACTION:-} ]]; then eval "$STUB_ACTION"; fi
sleep "${STUB_SLEEP:-0}"
EOF
    chmod +x "$WORK/$stub"
  done
  printf '#!/bin/sh\ntouch "%s/shell-ran"\n' "$WORK" >"$WORK/stub-shell"
  chmod +x "$WORK/stub-shell"
}

claude_project_dir() { printf '%s/.claude/projects/%s\n' "$HOME" "${PROJECT//[^a-zA-Z0-9]/-}"; }

make_codex_db() {
  sqlite3 "$CODEX_HOME/state_5.sqlite" "create table threads (id text primary key,
    cwd text, originator text, source text, archived integer, created_at integer,
    updated_at integer);"
}

add_thread() { # id updated_at [cwd]
  sqlite3 "$CODEX_HOME/state_5.sqlite" "insert into threads values ('$1', '${3:-$PROJECT}',
    'codex-tui', 'cli', 0, $2, $2);"
}

run_pane() { (cd "$PROJECT" && bash "$AGENT_PANE" "$@"); }

only_tag_value() { cat "$STATE"/tags/*; }

hook() { RESURRECT_COMMAND=$1 SHELL=/bin/zsh AGENT_PANE=/ap sh "$HOOK"; }

# --- zellij-resurrect-hook --------------------------------------------------

test_hook() {
  check "hook keeps agent-pane panes" "bash /ap codex --pane-tag T -s x" \
    "$(hook "bash /ap codex --pane-tag T -s x")"
  check "hook drops serena MCP children" "/bin/zsh" \
    "$(hook "/home/u/.local/bin/uv tool uvx serena start-mcp-server --project-from-cwd")"
  check "hook drops powershell clipboard helper" "/bin/zsh" "$(hook "[powershell.exe] <defunct>")"
  check "hook wraps native codex" "bash /ap codex --resume-last --sandbox x" \
    "$(hook "/n/codex-linux-x64/vendor/x86_64-unknown-linux-musl/bin/codex --sandbox x")"
  check "hook wraps node codex launcher" "bash /ap codex --resume-last -a never" \
    "$(hook "node /home/u/.nvm/versions/node/v24/bin/codex -a never")"
  check "hook wraps claude-auto-resume" "bash /ap claude --resume-last --foo" \
    "$(hook "bash /home/u/.claude/auto-resume/claude-auto-resume.sh --foo")"
  check "hook wraps bare claude" "bash /ap claude --resume-last --resume abc" \
    "$(hook "/home/u/.local/bin/claude --resume abc")"
  check "hook leaves other commands alone" "vim /tmp/claude notes" "$(hook "vim /tmp/claude notes")"
  check "hook leaves empty command alone" "" "$(hook "")"
}

# --- claude -----------------------------------------------------------------

test_claude_new_pane_pins_session_id() {
  reset_state
  run_pane claude --model opus
  local sid
  sid=$(only_tag_value)
  check "claude new pane starts with pinned id" "--session-id $sid --model opus" \
    "$(cat "$STUB_OUT")"
}

test_claude_resurrected_pane_resumes() {
  reset_state
  mkdir -p "$STATE/tags" "$(claude_project_dir)"
  echo sid-1 >"$STATE/tags/T1"
  touch "$(claude_project_dir)/sid-1.jsonl"
  run_pane claude --pane-tag T1 --model opus
  check "claude resurrected pane resumes" "--resume sid-1 --model opus" "$(cat "$STUB_OUT")"
}

test_claude_tag_without_transcript_restarts_same_id() {
  reset_state
  mkdir -p "$STATE/tags"
  echo sid-2 >"$STATE/tags/T2"
  run_pane claude --pane-tag T2
  check "claude tag without transcript reuses id" "--session-id sid-2" "$(cat "$STUB_OUT")"
}

test_claude_resume_last_skips_claimed() {
  reset_state
  local dir
  dir=$(claude_project_dir)
  mkdir -p "$dir" "$STATE/claims/newest"
  touch -d '-3 hours' "$dir/oldest.jsonl"
  touch -d '-2 hours' "$dir/older.jsonl"
  touch -d '-1 hours' "$dir/newest.jsonl"
  sleep 60 &
  echo $! >"$STATE/claims/newest/pid"
  run_pane claude --resume-last
  check "claude --resume-last skips sessions held by live panes" "--resume older" \
    "$(cat "$STUB_OUT")"
  kill %1
}

test_claude_passthrough() {
  reset_state
  run_pane claude -p hello
  check "claude -p passes through" "-p hello" "$(cat "$STUB_OUT")"
}

# --- codex ------------------------------------------------------------------

test_codex_resurrected_pane_resumes() {
  reset_state
  make_codex_db
  add_thread th-1 100
  mkdir -p "$STATE/tags"
  echo th-1 >"$STATE/tags/C1"
  run_pane codex --pane-tag C1 -s danger-full-access
  check "codex resurrected pane resumes" "resume th-1 -s danger-full-access" "$(cat "$STUB_OUT")"
}

test_codex_new_pane_learns_thread() {
  reset_state
  make_codex_db
  add_thread old-thread 1
  cat >"$WORK/curl" <<'EOF'
#!/usr/bin/env bash
while [[ $# -gt 0 ]]; do
  if [[ $1 == -d ]]; then
    printf '%s\n' "$2" >"$PRESTART_EVENT_FILE"
    exit 0
  fi
  shift
done
exit 1
EOF
  chmod +x "$WORK/curl"
  STUB_SLEEP=3 STUB_ACTION="sqlite3 '$CODEX_HOME/state_5.sqlite' \"insert into threads values
    ('new-thread', '$PROJECT', 'codex-tui', 'cli', 0, \$(date +%s), \$(date +%s));\"" \
    PRESTART_EVENT_FILE="$WORK/prestart-event.json" ZELLIJ_SESSION_NAME=ai ZELLIJ_PANE_ID=24 \
    PATH="$WORK:$PATH" \
    run_pane codex -s x
  check "codex new pane starts fresh" "-s x" "$(cat "$STUB_OUT")"
  check "codex new pane records its new thread" "new-thread" "$(only_tag_value)"
  check "codex new pane announces its session before a prompt" \
    "prestart new-thread ai 24" \
    "$(jq -r '[.kind,.session_id,.zellij_session,.zellij_pane_id] | join(" ")' \
      "$WORK/prestart-event.json" 2>/dev/null || true)"
}

test_codex_resume_last_picks_newest_unclaimed() {
  reset_state
  make_codex_db
  add_thread a 100
  add_thread b 300
  add_thread c 200
  add_thread elsewhere 400 /somewhere/else
  mkdir -p "$STATE/claims/b"
  sleep 60 &
  echo $! >"$STATE/claims/b/pid"
  run_pane codex --resume-last
  check "codex --resume-last picks newest unclaimed thread in cwd" "resume c" "$(cat "$STUB_OUT")"
  kill %1
}

test_codex_passthrough() {
  reset_state
  run_pane codex exec "do it"
  check "codex exec passes through" "exec do it" "$(cat "$STUB_OUT")"
}

# --- zellij discovery -------------------------------------------------------

# Zellij records the child of a pane's first process. Start agent-pane as a
# session leader (what a resurrected pane looks like) and check that its
# only child carries the same command line.
test_resurrected_pane_child_is_stable() {
  reset_state
  (
    cd "$PROJECT"
    STUB_SLEEP=3 SHELL="$WORK/stub-shell" setsid bash "$AGENT_PANE" codex --pane-tag Z -s x
  ) &
  local outer="" tries=0 children
  while [[ -z $outer && $tries -lt 50 ]]; do
    sleep 0.1
    outer=$(pgrep -f -- "agent-pane codex --pane-tag Z" | head -n1 || true)
    tries=$((tries + 1))
  done
  sleep 0.5
  children=$(ps -o args= --ppid "$outer")
  check "resurrected pane's child is agent-pane with identical args" \
    "bash $AGENT_PANE codex --pane-tag Z -s x" "$children"
  wait
  check "resurrected pane leaves a shell when the agent exits" "yes" \
    "$([[ -f $WORK/shell-ran ]] && echo yes || echo no)"
}

test_launched_pane_returns_to_caller() {
  reset_state
  SHELL="$WORK/stub-shell" run_pane codex -s x
  check "pane launched from a shell starts no extra shell" "no" \
    "$([[ -f $WORK/shell-ran ]] && echo yes || echo no)"
}

test_codex_found_in_nvm_without_path() {
  reset_state
  mkdir -p "$HOME/.nvm/versions/node/v9.0.0/bin" "$HOME/.nvm/versions/node/v24.1.0/bin"
  cp "$WORK/stub-codex" "$HOME/.nvm/versions/node/v9.0.0/bin/codex"
  # shellcheck disable=SC2016 # expands inside the stub, not here
  printf '#!/bin/sh\necho "v24 $*" >"$STUB_OUT"\n' >"$HOME/.nvm/versions/node/v24.1.0/bin/codex"
  chmod +x "$HOME/.nvm/versions/node/v24.1.0/bin/codex"
  AGENT_PANE_CODEX_BIN="" PATH=/usr/bin:/bin run_pane codex --version
  check "codex falls back to newest nvm install" "v24 --version" "$(cat "$STUB_OUT")"
}

test_unknown_agent_fails() {
  reset_state
  local status=0
  run_pane gemini 2>/dev/null || status=$?
  check "unknown agent exits 2" "2" "$status"
}

test_hook
test_claude_new_pane_pins_session_id
test_claude_resurrected_pane_resumes
test_claude_tag_without_transcript_restarts_same_id
test_claude_resume_last_skips_claimed
test_claude_passthrough
test_codex_resurrected_pane_resumes
test_codex_new_pane_learns_thread
test_codex_resume_last_picks_newest_unclaimed
test_codex_passthrough
test_resurrected_pane_child_is_stable
test_launched_pane_returns_to_caller
test_codex_found_in_nvm_without_path
test_unknown_agent_fails

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]]
