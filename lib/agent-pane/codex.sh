# shellcheck shell=bash
# Codex support for agent-pane (sourced by bin/agent-pane).
#
# Codex cannot be told a session id up front, so a new pane watches codex's
# thread index (the `threads` table in $CODEX_HOME/state_5.sqlite, the same
# index `codex resume` reads) and claims the first thread for this cwd that
# appears after launch. Codex creates that row about a second after the TUI
# starts. Two codex panes started in the same directory within the same
# couple of seconds may swap threads.

CODEX_DB="${CODEX_HOME:-$HOME/.codex}/state_5.sqlite"
CODEX_WATCH_SECS="${AGENT_PANE_CODEX_WATCH_SECS:-2}"
CODEX_WATCH_TRIES=60

# Subcommands and info flags: pass through untouched.
CODEX_PASSTHROUGH=(exec e review login logout mcp mcp-server plugin app-server remote-control
  completion update doctor sandbox debug resume fork queue archive delete unarchive
  migrate-rollouts migrate-nfs-db exec-server features help agents
  --help -h --version -V)

# Resurrected panes inherit the zellij server's PATH, which may predate
# nvm's lazy-load; fall back to the newest nvm-installed codex.
codex_bin() {
  local bin="${AGENT_PANE_CODEX_BIN:-}"
  [[ -n $bin ]] || bin=$(command -v codex || true)
  if [[ -z $bin ]]; then
    bin=$(find "$HOME/.nvm/versions/node" -mindepth 3 -maxdepth 3 -path '*/bin/codex' 2>/dev/null |
      sort -V | tail -n1)
  fi
  [[ -n $bin && -x $bin ]] || die "codex not found on PATH (set AGENT_PANE_CODEX_BIN)"
  printf '%s\n' "$bin"
}

codex_sql() {
  if [[ ! -f $CODEX_DB ]]; then
    log DEBUG "no codex thread index at $CODEX_DB"
    return 0
  fi
  command -v sqlite3 >/dev/null || die "sqlite3 is required for codex panes"
  sqlite3 -readonly -cmd '.timeout 2000' "$CODEX_DB" "$1"
}

sql_quote() { printf "'%s'" "${1//\'/\'\'}"; }

# Interactive codex threads for this cwd (TUI only, no subagents), most
# recently used first. $1 restricts to threads created at or after an epoch.
codex_threads_here() {
  local since=${1:-0}
  codex_sql "select id from threads
    where cwd = $(sql_quote "$PWD") and originator = 'codex-tui'
      and source not like '{%' and archived = 0 and created_at >= $since
    order by updated_at desc;"
}

codex_thread_exists() {
  [[ -n "$(codex_sql "select 1 from threads where id = $(sql_quote "$1") and archived = 0;")" ]]
}

announce_codex_thread() {
  local sid=$1 payload
  if [[ -z ${ZELLIJ_SESSION_NAME:-} || -z ${ZELLIJ_PANE_ID:-} ]]; then
    return 0
  fi
  if ! command -v jq >/dev/null || ! command -v curl >/dev/null; then
    log WARN "cannot announce Codex thread $sid: jq or curl is unavailable"
    return 0
  fi
  payload=$(jq -n --arg sid "$sid" --arg cwd "$PWD" \
    --arg zs "$ZELLIJ_SESSION_NAME" --arg zp "$ZELLIJ_PANE_ID" \
    '{v:1,kind:"prestart",session_id:$sid,agent:"codex",cwd:$cwd,
      zellij_session:$zs,zellij_pane_id:$zp}')
  if ! curl -fsS --max-time 5 -H 'content-type: application/json' \
    -d "$payload" "http://127.0.0.1:${SLACKBOT_PORT:-8787}/event" >/dev/null 2>&1; then
    log WARN "could not announce Codex thread $sid to the Matrix bridge"
  fi
}

watch_new_codex_thread() {
  local since=$1 try id
  for ((try = 0; try < CODEX_WATCH_TRIES; try++)); do
    sleep "$CODEX_WATCH_SECS"
    id=$(codex_threads_here "$since" | first_claimable)
    if [[ -n $id ]]; then
      write_tag "$id"
      announce_codex_thread "$id"
      return 0
    fi
  done
  log INFO "no new codex thread for $PWD after $((CODEX_WATCH_SECS * CODEX_WATCH_TRIES))s"
}

run_codex() {
  local bin sid="" watcher status=0
  bin=$(codex_bin)
  if has_any_arg "${CODEX_PASSTHROUGH[@]}"; then
    run_agent "$bin" "${ARGS[@]}"
    return
  fi
  sid=$(read_tag)
  if [[ -z $sid ]] && $RESUME_LAST; then
    sid=$(codex_threads_here | first_claimable)
  fi
  if [[ -n $sid ]] && codex_thread_exists "$sid"; then
    claim "$sid" || true
    write_tag "$sid"
    run_agent "$bin" resume "$sid" "${ARGS[@]}"
    return
  fi
  watch_new_codex_thread "$(($(date +%s) - 1))" &
  watcher=$!
  run_agent "$bin" "${ARGS[@]}" || status=$?
  kill "$watcher" 2>/dev/null || true
  wait "$watcher" 2>/dev/null || true
  return "$status"
}
