# shellcheck shell=bash
# Claude support for agent-pane (sourced by bin/agent-pane).
#
# Claude accepts a session id up front (--session-id), so a new pane picks
# its id before launch and resurrection is just `--resume <id>`.

CLAUDE_PROJECTS="$HOME/.claude/projects"

# Flags that already pick (or don't need) a session: pass through untouched.
CLAUDE_SESSION_FLAGS=(--resume -r --continue -c --session-id --print -p --fork-session --from-pr)

claude_bin() {
  local bin="${AGENT_PANE_CLAUDE_BIN:-$(dirname -- "$SELF")/claude-auto-resume.sh}"
  [[ -x $bin ]] || die "claude launcher not found at $bin (set AGENT_PANE_CLAUDE_BIN)"
  printf '%s\n' "$bin"
}

# Claude Code names project dirs after the cwd with every non-alphanumeric
# character replaced by '-'.
claude_project_dir() { printf '%s/%s\n' "$CLAUDE_PROJECTS" "${PWD//[^a-zA-Z0-9]/-}"; }

claude_session_exists() { [[ -f "$(claude_project_dir)/$1.jsonl" ]]; }

# Session ids in this cwd, newest transcript first.
claude_sessions_here() {
  local dir
  dir=$(claude_project_dir)
  [[ -d $dir ]] || return 0
  find "$dir" -maxdepth 1 -name '*.jsonl' -type f -printf '%T@ %f\n' |
    sort -rn | sed 's/^[^ ]* //; s/\.jsonl$//'
}

run_claude() {
  local bin sid=""
  bin=$(claude_bin)
  if has_any_arg "${CLAUDE_SESSION_FLAGS[@]}"; then
    run_agent "$bin" "${ARGS[@]}"
    return
  fi
  sid=$(read_tag)
  if [[ -z $sid ]] && $RESUME_LAST; then
    sid=$(claude_sessions_here | first_claimable)
  fi
  if [[ -n $sid ]] && claude_session_exists "$sid"; then
    claim "$sid" || true
    write_tag "$sid"
    run_agent "$bin" --resume "$sid" "${ARGS[@]}"
    return
  fi
  # No transcript yet: start fresh, pinning the id so it can be resumed.
  [[ -n $sid ]] || sid=$(new_uuid)
  claim "$sid" || true
  write_tag "$sid"
  run_agent "$bin" --session-id "$sid" "${ARGS[@]}"
}
