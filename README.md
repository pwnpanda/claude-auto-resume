# claude-auto-resume

A foreground wrapper around `claude` that detects rate-limit exits, waits
until the reset time, and resumes the same session automatically — built
to be safe when running 10+ concurrent Claude Code sessions in parallel
tmux panes / terminals.

This is a multi-instance-safe fork of [karthiknitt/smart_resume](https://github.com/karthiknitt/smart_resume).

It also ships `agent-pane`, a launcher for `claude` **and** `codex` that
makes [zellij](https://zellij.dev) session resurrection reopen the same
conversation in each pane. See
[Zellij session resurrection](#zellij-session-resurrection).

## What's different from smart_resume

| Concern | smart_resume | claude-auto-resume |
|---|---|---|
| `claude` binary path | Hardcoded to `/home/karthik/.local/bin/claude` | Auto-detected; honors `$CLAUDE_BIN` |
| Session pinning | Latest-mtime `.jsonl` in cwd | Diff of `*.jsonl` set before/after launch — exact UUID, race-free for two wrappers in the same cwd |
| Per-session visibility | None | `~/.claude/auto-resume/sessions/<uuid>.json` updated on every state change |
| Status command | None | `claude-resume-status` with table / `-w` watch / `--gc` / `--json` modes |
| Strictness | Mixed | `set -euo pipefail` |
| Naming collisions | Possible (date + cwd-slug) | Suffixed with first 6 chars of session UUID |
| `--dangerously-skip-permissions` | User must add manually | Injected by default; opt out with `CLAUDE_AUTO_RESUME_SAFE=1` |

What was kept as-is from upstream because it works:

- The `.rl_warn` flag-file fast path. Rate-limit values are account-global,
  so concurrent statusline ticks don't fight over the file's contents.
- The "claude in foreground, watcher in background" model — avoids the
  job-control gymnastics that backgrounded `claude` would need.
- The `tail | grep 'resets …('` JSONL detector. Reliable, cheap, terminator-free.

## Architecture

```
~/.claude/
  settings.json                     ← statusLine hook → statusline.sh
  .rl_warn                          ← shared, account-global, written by statusline
  auto-resume/                      ← install dir (symlinks → repo bin/)
    claude-auto-resume.sh
    statusline.sh
    claude-resume-status
    sessions/<uuid>.json            ← one file per active wrapper
  projects/<encoded-cwd>/<uuid>.jsonl   ← Claude Code's session transcripts
```

Per-wrapper lifecycle:

1. `claude-auto-resume.sh` snapshots the set of `*.jsonl` files in the
   current cwd's projects dir.
2. Launches `claude` in the foreground with a background watcher.
3. The watcher waits for `claude`'s PID to appear, then polls the
   *new* `.jsonl` file (the one that wasn't in the snapshot) every 5 s.
4. When it spots a `resets …(timestamp)` line, it sends `SIGINT` to claude.
5. Wrapper computes wake epoch from `.rl_warn` (fast path) or the JSONL
   line itself (fallback), writes `sessions/<uuid>.json`, sleeps until
   the reset, then re-execs `claude --resume <uuid>` with a continue
   prompt. Loop.
6. On exit (EXIT trap), the per-session state file is removed.

## Install

```bash
git clone git@github.com:pwnpanda/claude-auto-resume.git ~/git/priv/claude-auto-resume
cd ~/git/priv/claude-auto-resume
./install.sh

# Add to ~/.bashrc, ~/.zshrc, or ~/.zsh_alias:
alias claude="$HOME/.claude/auto-resume/agent-pane claude"
alias claude-safe="CLAUDE_AUTO_RESUME_SAFE=1 $HOME/.claude/auto-resume/agent-pane claude"
alias codex="$HOME/.claude/auto-resume/agent-pane codex --sandbox danger-full-access --ask-for-approval never"
export PATH="$HOME/.claude/auto-resume:$PATH"
```

`agent-pane claude` runs `claude-auto-resume.sh`, so you get rate-limit
resume and zellij resurrection together. If you don't use zellij, alias
`claude` straight to `claude-auto-resume.sh` instead; it works the same
apart from resurrection.

For zellij, add this to `~/.config/zellij/config.kdl` (zellij runs it with
`sh -c`, so `$HOME` expands):

```kdl
post_command_discovery_hook "$HOME/.claude/auto-resume/zellij-resurrect-hook"
```

Reload your shell, then `claude` and `codex` are the wrapped versions.

Requirements: bash 4.4+, `jq` (installer), GNU coreutils/findutils, `ps`,
and `sqlite3` for codex panes (reads codex's thread index).

## Usage

Run `claude` as usual — the wrapper is a drop-in. All flags pass through
(`-c`, `--resume <id>`, `-p "..."`, …).

Check status of all your concurrent sessions:

```
$ claude-resume-status
STATUS    ETA       NAME                              PID         CWD
------------------------------------------------------------------------------------------------
running   —         ar-2026-05-09-priv-thing-9f1e30   12345       ~/git/priv/some-repo
waiting   +00:42:18 ar-2026-05-09-cve-foo-a47c20      12389       ~/Hacking/CVE/Foo
resuming  —         ar-2026-05-09-bb-bar-b81d05       12612       ~/Hacking/Bugbounty/Bar
exited    —         ar-2026-05-09-priv-baz-c30f99     12707       ~/git/priv/baz
```

`claude-resume-status -w` watches; `--gc` cleans up state files for
wrappers whose PIDs are gone; `--json` dumps raw JSONL for piping.

## Zellij session resurrection

### The problem

When zellij serializes a session it does not record the program you
started in a pane. It records the command line of the **child of the pane's
first process** (`ps -ao ppid,args`, keyed by parent pid). That works once:

| Pane's process tree | What zellij records |
|---|---|
| `zsh` → `claude` | `claude …` |
| resurrected pane: `claude` → `uv tool uvx serena …` | serena (claude's MCP child) |
| resurrected pane: `node codex` → `codex` binary → `powershell.exe` | the bare codex binary, or its clipboard helper |

After one resurrection the agent *is* the pane's first process, so every
later save records one of its MCP servers instead. Codex has a second
problem: it is recorded without a session id, so even a correct restore
opens a new conversation.

### How agent-pane fixes it

```
agent-pane <claude|codex> [--pane-tag TAG] [--resume-last] [agent args...]
```

1. **Tag on the command line.** On first launch `agent-pane` re-execs itself
   with `--pane-tag <uuid>`, so the tag is part of whatever zellij records.
2. **One stable child.** It then runs an inner copy of itself with identical
   arguments as its only child. Whether the pane's first process is your
   shell (normal launch) or `agent-pane` itself (resurrected pane), zellij
   records `bash ~/.claude/auto-resume/agent-pane <agent> --pane-tag TAG …`.
3. **Tag → session.** The inner copy keeps
   `${XDG_STATE_HOME:-~/.local/state}/agent-pane/tags/TAG` pointing at the
   pane's session id:
   - **claude:** a new pane picks its id up front (`--session-id <uuid>`);
     a resurrected pane runs `--resume <uuid>`.
   - **codex:** codex can't take an id at launch, so a background watcher
     reads codex's thread index (`threads` in `~/.codex/state_5.sqlite`,
     the index `codex resume` uses) and records the first interactive
     thread created in this cwd after launch. In Zellij, the watcher also
     announces that id to the local Matrix bridge so its thread is ready
     before the first prompt. A resurrected pane runs
     `codex resume <id> <your flags>`.
4. **Claims.** `agent-pane/claims/<session-id>/pid` marks a session as open in
   a live pane, so two panes never pick the same session.
5. **Shell afterwards.** When a resurrected pane's agent exits, `agent-pane`
   execs your `$SHELL`, so the pane stays usable.

Arguments that already choose a session pass straight through: claude's
`--resume/-r/--continue/-c/--session-id/--print/-p/--fork-session/--from-pr`,
and any codex subcommand (`resume`, `exec`, `review`, …).

### The zellij hook

`bin/zellij-resurrect-hook` is zellij's `post_command_discovery_hook`. It
runs once per process on every save and handles panes started before
agent-pane existed:

| Discovered command | Recorded as |
|---|---|
| `bash …/agent-pane …` | unchanged |
| `claude …`, `bash …/claude-auto-resume.sh …` | `bash …/agent-pane claude --resume-last …` |
| `codex …` (native binary or `node …/bin/codex`) | `bash …/agent-pane codex --resume-last …` |
| `… start-mcp-server …`, `… mcp-server …`, `powershell.exe` | `$SHELL` (zellij restores a plain shell pane) |
| anything else | unchanged |

`--resume-last` resumes the newest session in the pane's cwd that no live
pane has claimed. A pane already recorded as serena can't be traced back to
its session, so it comes back as a shell; use `airesume` or
`codex resume` to pick the conversation by hand.

Zellij splits the hook's output on whitespace, so recorded arguments can't
contain spaces. That limit comes from zellij and applied before agent-pane
too.

### Limitations

- **Initial prompt is replayed:** `claude "fix the bug"` or `codex "…"` is
  recorded with the prompt, and a resurrected pane sends it again.
- **New sessions inside a pane:** the tag keeps the session the pane
  started with. If you switch to another one from inside the agent (codex
  `/new`, for example), resurrection reopens the original.
- **Two codex panes in one directory** started within the same couple of
  seconds may swap threads. Codex runs threads in a shared app-server
  process, so there is no pid to tell them apart.
- **Resurrected panes start suspended** ("press ENTER to run") unless you
  attach with `zellij attach --force-run-commands`. That is zellij's default.
- **Tag files** untouched for 60 days are deleted on the next launch.

Logs: `${XDG_STATE_HOME:-~/.local/state}/agent-pane/agent-pane.log`
(`LOG_LEVEL=DEBUG` for detail; the hook writes `resurrect-hook.log` only at
DEBUG).

## Relocating a session to a different directory

`claude --resume <id>` looks for the transcript at
`~/.claude/projects/<encoded-cwd>/<id>.jsonl`, where encoded-cwd comes from
the cwd of the shell that originally launched `claude`. To move a recorded
conversation under a different working directory, use the
[claude-session-organizer](https://github.com/pwnpanda/claude-session-organizer)
companion repo's `move` subcommand:

```
~/.claude/skills/resume-session/scripts/session_registry.py move \
    <session-name> <new-cwd>
```

**Run this AFTER you've exited the live claude session.** A live session
rebinds the transcript to its launch-cwd and recreates the file at the
original path on the very next turn — any move you do mid-session is undone
within seconds. The `move` command enforces an mtime guard (refuses if the
transcript was modified in the last 300 s; override with `--live-mtime-secs`
or `--force`).

## Troubleshooting

**"cannot locate the real 'claude' binary"** — set `CLAUDE_BIN`
explicitly in your shell rc, e.g. `export CLAUDE_BIN=/usr/local/bin/claude`.

**Statusline not updating rate-limit info** — make sure
`~/.claude/settings.json` has `statusLine.command` pointing at
`~/.claude/auto-resume/statusline.sh`. The installer patches this for
you unless you already had a custom statusline.

**Rate limit hits but the wrapper does nothing / just waits** — modern
Claude Code (2.1.x+) shows an interactive `[wait | api key]` menu on a
rate limit instead of exiting; SIGINT is treated as a UI-cancel and
ignored, so the wrapper used to sit idle while claude waited on the
prompt. Current behaviour: when the rate-limit signal is detected the
wrapper tries to auto-pick "wait for limit" by injecting Enter, in
fallback order:

1. **Zellij** — if `$ZELLIJ_PANE_ID` was set at launch, focus that pane
   and `zellij action write 13`. Kernel-independent. This is the path
   your setup uses. Parallel-safe: the focus + write sequence is
   serialized across concurrent wrappers via a per-user flock at
   `${XDG_RUNTIME_DIR:-/tmp/claude-auto-resume-$UID}/zellij.lock`, so 10
   wrappers all hitting the rate limit at the same instant each press
   Enter in the correct pane.
2. **TIOCSTI ioctl** — direct kernel inject into claude's pty. Disabled
   by default on WSL2 + many distros via `dev.tty.legacy_tiocsti=0`
   (security hardening). Enable with `sudo sysctl dev.tty.legacy_tiocsti=1`
   if you want this path on a non-zellij setup.
3. **Force-kill chain** — SIGINT, then SIGTERM after 2 s, then SIGKILL
   after 5 s more. Wrapper takes over with its own countdown +
   `claude --resume <id>` resume. Always works but kills claude's UX.

Set `CLAUDE_AUTO_RESUME_NO_INJECT=1` to skip steps 1–2 and go straight
to the kill chain.

**Custom statusline + rate-limit auto-resume** — if you keep your own
statusline, the wrapper falls back to grepping the JSONL for the
rate-limit banner, which still works but is slower and less robust
than the `~/.claude/.rl_warn` flag-file fast path. To get both your
statusline AND the fast path, append this to your statusline script
(it reads the same stdin JSON Claude Code already passes you, so it
adds no extra cost):

```bash
# --- claude-auto-resume rate-limit flag (paste at the END of your statusline) ---
# Rewinds stdin so this works whether your script consumed $(cat) or not.
RL_WARN_FLAG="${HOME}/.claude/.rl_warn"
WARN_THRESHOLD_PCT=90
if command -v jq >/dev/null 2>&1 && [ -n "${stdin_data:-}" ]; then
    rl5p=$(echo "$stdin_data" | jq -r '.rate_limits.five_hour.used_percentage // empty')
    rl5r=$(echo "$stdin_data" | jq -r '.rate_limits.five_hour.resets_at        // empty')
    rl7p=$(echo "$stdin_data" | jq -r '.rate_limits.seven_day.used_percentage  // empty')
    rl7r=$(echo "$stdin_data" | jq -r '.rate_limits.seven_day.resets_at        // empty')
    if [ -n "$rl5p" ] && { [ "${rl5p%.*}" -ge "$WARN_THRESHOLD_PCT" ] \
                        || [ "${rl7p%.*}" -ge "$WARN_THRESHOLD_PCT" ]; }; then
        tmp="${RL_WARN_FLAG}.tmp.$$"
        printf '5h_pct=%s\n5h_reset=%s\n7d_pct=%s\n7d_reset=%s\nwritten_at=%s\n' \
            "${rl5p%.*}" "${rl5r:-0}" "${rl7p%.*}" "${rl7r:-0}" "$(date +%s)" \
            > "$tmp" && mv -f "$tmp" "$RL_WARN_FLAG"
    else
        rm -f "$RL_WARN_FLAG"
    fi
fi
```

Replace `stdin_data` with whatever variable holds your statusline's
captured JSON input. After adding it, the wrapper picks the wake
epoch directly from `~/.claude/.rl_warn` instead of parsing the JSONL.

**A waiting wrapper never resumed** — check that the wake epoch in
`~/.claude/auto-resume/sessions/<uuid>.json` is sane. If your system
clock or the timezone parsing was off, the countdown may have completed
silently. Run `claude-resume-status --gc` to clear, then start fresh.

**Two terminals in the same project resumed the wrong sessions** — that
was the upstream bug this fork fixes. If you still see it, run with
`bash -x ~/.claude/auto-resume/claude-auto-resume.sh` and check the
diff-snapshot output: `snapshot_jsonl` should show the pre-launch set,
and the new `.jsonl` post-launch should be unambiguous.

**A resurrected codex pane says "codex not found"** — restored panes get
the zellij server's environment, whose `PATH` may predate nvm's lazy-load.
`agent-pane` falls back to the newest `~/.nvm/versions/node/*/bin/codex`;
set `AGENT_PANE_CODEX_BIN=/path/to/codex` if codex lives elsewhere.

**A pane resumed the wrong session** — check the log and the tag:
`cat ~/.local/state/agent-pane/tags/<tag>` (the tag is in the pane's
command line: `ps -o args= --ppid <pane pid>`). Fix it by writing the
right session id into that file.

## Testing

```bash
tests/run-tests.sh
```

Behaviour tests for `agent-pane` and `zellij-resurrect-hook`: stub
`claude`/`codex` binaries, a throwaway `HOME` and a scratch sqlite thread
index, so nothing real is touched. One test starts `agent-pane` as a session
leader and checks the `ps` view zellij sees. Needs `sqlite3` and `setsid`.
`claude-auto-resume.sh` itself has no automated tests.

Lint: `shellcheck -x bin/* lib/agent-pane/*.sh tests/*.sh install.sh`.

## License

MIT. Original work © Karthikeyan N (smart_resume).

## Claude Sessions

| Session | Summary | Date |
|---------|---------|------|
| `matrix-codex-prestart` | Announced new Codex TUI sessions to the Matrix bridge as soon as the thread index records their IDs. | 2026-12-23 |
| `zellij-agent-resume` | Added agent-pane + zellij-resurrect-hook so zellij resurrection resumes the same claude/codex session; fixed cwd encoding and resume pinning in claude-auto-resume.sh | 2026-12-17 |
