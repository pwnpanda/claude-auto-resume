# shellcheck shell=bash
# Session bookkeeping for agent-pane (sourced by bin/agent-pane).
#
# tags/<TAG>   — the session id a pane last ran; read on resurrection.
# claims/<ID>/ — held by the live inner agent-pane running session ID, so
#                --resume-last and the codex watcher never pick a session
#                another pane already has open.

# --- tag → session id map -------------------------------------------------

read_tag() {
  local f="$TAG_DIR/$TAG"
  if [[ -f $f ]]; then
    head -n1 "$f"
  fi
}

write_tag() {
  log DEBUG "tag → $1"
  printf '%s\n' "$1" >"$TAG_DIR/$TAG"
}

# --- claims: one live pane per session -------------------------------------
# A claim is a directory named after the session id holding the pid of the
# inner agent-pane that owns it. mkdir is atomic, so two panes racing for
# the same session cannot both win. Claims of dead pids are taken over.

claim() {
  local dir="$CLAIM_DIR/$1" owner
  if mkdir "$dir" 2>/dev/null; then
    printf '%s\n' "$$" >"$dir/pid"
    return 0
  fi
  owner=$(cat "$dir/pid" 2>/dev/null || true)
  [[ $owner == "$$" ]] && return 0
  # An empty pid file means another pane is between mkdir and write.
  if [[ -z $owner ]] || kill -0 "$owner" 2>/dev/null; then
    log DEBUG "session $1 is held by pid ${owner:-?}"
    return 1
  fi
  printf '%s\n' "$$" >"$dir/pid"
}

release_claims() {
  local d
  for d in "$CLAIM_DIR"/*/; do
    [[ -f $d/pid ]] || continue
    if [[ $(cat "$d/pid" 2>/dev/null) == "$$" ]]; then
      rm -f "$d/pid"
      rmdir "$d" 2>/dev/null || true
    fi
  done
}

# First session id on stdin that we can claim.
first_claimable() {
  local id
  while IFS= read -r id; do
    if claim "$id"; then
      printf '%s\n' "$id"
      return 0
    fi
  done
}
