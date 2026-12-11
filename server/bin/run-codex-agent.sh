#!/usr/bin/env bash
# run-codex-agent.sh: the RUNTIME=codex counterpart of run-agent.sh. Called by
# run-agent.sh (exec) when agent.conf says RUNTIME="codex"; systemd still runs
# run-agent.sh, so the unit does not change.
#
# Codex TUI in a tmux pane; Codex itself spawns the dashi-channel MCP server
# (bun, via codex-channel-mcp.sh) from $CODEX_HOME/config.toml. Like the Claude
# path, this script holds the unit's main process and exits non-zero when bun,
# the webhook port or the tmux session disappears, so Restart=always respawns
# the whole stack.
#
# The thread survives restarts: codex-hook.sh records the thread id on
# SessionStart and the next launch resumes that thread. A resume that never
# brings the MCP server up parks the id (codex-thread.bad) before exiting, so
# the respawn starts a fresh thread instead of failing the same way forever.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"
load_agent_conf

SESSION="${PLUGIN_SESSION_NAME:?PLUGIN_SESSION_NAME unset}"
WORKDIR="${PLUGIN_DIR:?PLUGIN_DIR unset}"
LIBRARY_DIR="${LIBRARY_DIR:?LIBRARY_DIR unset}"
LOG_DIR="${LOG_DIR:?LOG_DIR unset}"
WEBHOOK_PORT="${TELEGRAM_WEBHOOK_PORT:-8089}"
REAP_GRACE_S="${CODEX_REAP_GRACE_S:-5}"  # seconds before SIGKILL of leftovers
CHANNEL_CONF="$(channel_conf)"
KEYS_CONF="$(keys_conf)"
CODEX_HOME_DIR="$(codex_home)"
THREAD_FILE="$(codex_thread_file)"
RUN_USER="$(id -un)"

BUN_TIMEOUT_S=90
PORT_TIMEOUT_S=30
MONITOR_INTERVAL_S=10
PANE_COLS=200
PANE_ROWS=50
# No quotes or backslashes: it is embedded in a single-quoted shell word.
BOOTSTRAP_PROMPT="Session started by the launcher. Telegram messages will arrive as channel blocks. Do not call any tool and do not message anyone now; answer with one word: ready."
UUID_RE='^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'

# Same DM inbox contract as run-agent.sh, but mandatory: Codex has no channel
# notifications, so without the file inbox and its watchers no message would
# ever reach the agent.
DM_STATE_DIR="${DM_STATE_DIR:-$AGENT_WS/state/dm-inbox}"
DM_CHAT_IDS="${DM_CHAT_IDS:-${OWNER_CHAT_ID:?OWNER_CHAT_ID unset}}"
ENTRYPOINT="$WORKDIR/src/chats/hooks/multichat-entrypoint.sh"
WATCHER="$HERE/codex-inbox-watcher.sh"
WATCHER_LOG="$LOG_DIR/dm-inbox-watcher.log"
WATCHER_PIDS=""
ALERT_CMD="$HERE/notify-owner.sh"

mkdir -p "$LOG_DIR" "$DM_STATE_DIR" "$(dirname "$THREAD_FILE")"

log() { printf '[%s] [run-codex-agent] %s\n' "$(date -Is)" "$*"; }

dm_chat_list() { printf '%s' "$DM_CHAT_IDS" | tr ', ' '\n\n' | grep -E '^-?[0-9]+$' || true; }

# codex_bin: CODEX_BIN from agent.conf, else codex on PATH.
codex_bin() {
  if [ -n "${CODEX_BIN:-}" ]; then printf '%s' "$CODEX_BIN"; return; fi
  command -v codex || true
}

start_watchers() {
  WATCHER_PIDS=""
  local chat_id pid
  for chat_id in $(dm_chat_list); do
    mkdir -p "$DM_STATE_DIR/chats/$chat_id/inbox"
    CHAT_ID="$chat_id" \
    MULTICHAT_STATE_DIR="$DM_STATE_DIR" \
    MULTICHAT_ENTRYPOINT="$ENTRYPOINT" \
    MULTICHAT_ALERT_CMD="$ALERT_CMD" \
    CODEX_HOME="$CODEX_HOME_DIR" \
    CODEX_BIN="$CODEX" \
    CODEX_THREAD_FILE="$THREAD_FILE" \
    WATCH_PARENT_PID="$$" \
      bash "$WATCHER" >>"$WATCHER_LOG" 2>&1 &
    pid=$!
    WATCHER_PIDS="$WATCHER_PIDS $pid"
    log "dm inbox watcher started (chat $chat_id, PID $pid)"
  done
  [ -n "$WATCHER_PIDS" ]
}

cleanup() {
  local pid
  for pid in $WATCHER_PIDS; do kill "$pid" 2>/dev/null || true; done
  log "cleanup: killing tmux session $SESSION"
  tmux kill-session -t "$SESSION" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

# bun_pids: plugin servers of THIS agent (same rule as run-agent.sh).
bun_pids() {
  local pid
  for pid in $(ps -eo pid,user,comm,args 2>/dev/null \
      | awk -v u="$RUN_USER" '$2 == u && $3 == "bun" && $0 ~ /server\.ts/ {print $1}'); do
    [ "$(readlink "/proc/$pid/cwd" 2>/dev/null)" = "$WORKDIR" ] && printf '%s\n' "$pid"
  done
  return 0
}

# codex_pids: Codex processes of THIS agent: our user, codex in the command,
# and our CODEX_HOME in the environment (other agents have their own).
codex_pids() {
  local pid
  for pid in $(ps -eo pid,user,args 2>/dev/null \
      | awk -v u="$RUN_USER" '$2 == u && $0 ~ /codex/ {print $1}'); do
    # 2>/dev/null first: a process gone since ps makes the < redirect itself fail.
    tr '\0' '\n' 2>/dev/null < "/proc/$pid/environ" \
      | grep -qxF "CODEX_HOME=$CODEX_HOME_DIR" && printf '%s\n' "$pid"
  done
  return 0
}

port_listening() {
  ss -ltn 2>/dev/null | awk '{print $4}' | grep -qE ":${WEBHOOK_PORT}\$"
}

dump_pane() {
  log "--- last 30 lines of tmux pane ---"
  tmux capture-pane -t "$SESSION" -p -S -30 2>/dev/null | tail -30 \
    | while IFS= read -r line; do log "TUI: $line"; done
}

CODEX="$(codex_bin)"

# 1. Sanity checks
[ -f "$CHANNEL_CONF" ] || { log "FATAL: missing channel config in SECRETS_DIR"; exit 1; }
[ -n "$CODEX" ] && [ -x "$CODEX" ] || { log "FATAL: codex binary not found (CODEX_BIN)"; exit 1; }
[ -d "$WORKDIR" ]      || { log "FATAL: missing $WORKDIR"; exit 1; }
[ -d "$LIBRARY_DIR" ]  || { log "FATAL: missing $LIBRARY_DIR"; exit 1; }
[ -f "$WATCHER" ]      || { log "FATAL: watcher missing at $WATCHER"; exit 1; }
[ -f "$ENTRYPOINT" ]   || { log "FATAL: plugin entrypoint missing at $ENTRYPOINT"; exit 1; }
[ -n "$(dm_chat_list)" ] || { log "FATAL: no valid DM chat ids (required on codex)"; exit 1; }
[ -f "$CODEX_HOME_DIR/auth.json" ] || log "WARNING: no Codex login in CODEX_HOME - the TUI will ask to sign in"
command -v tmux >/dev/null || { log "FATAL: tmux not installed"; exit 1; }

# 2. Reap leftovers of a crashed run (two bun servers fight over the token).
log "reaping leftover plugin processes"
for pid in $(bun_pids) $(codex_pids); do kill "$pid" 2>/dev/null || true; done
tmux kill-session -t "$SESSION" 2>/dev/null || true
sleep 2
# An orphaned plugin whose MCP stdin closed can spin and ignore SIGTERM; left
# alive it keeps polling Telegram next to the new one. Escalate after a grace.
for _ in $(seq "$REAP_GRACE_S"); do
  [ -z "$(bun_pids)$(codex_pids)" ] && break
  sleep 1
done
for pid in $(bun_pids) $(codex_pids); do
  log "reap: pid $pid ignored SIGTERM - SIGKILL"
  kill -9 "$pid" 2>/dev/null || true
done

# 3. Config and instructions from the installed kit.
bash "$HERE/codex-config.sh"

# 4. Resume the recorded thread, or start a fresh one.
THREAD_ID=""
if [ -f "$THREAD_FILE" ]; then
  THREAD_ID="$(head -1 "$THREAD_FILE" | tr -d '[:space:]')"
  [[ "$THREAD_ID" =~ $UUID_RE ]] || { log "WARNING: bad thread id in state - starting fresh"; THREAD_ID=""; }
fi

log "starting tmux session $SESSION"
tmux new-session -d -s "$SESSION" -c "$WORKDIR" -x "$PANE_COLS" -y "$PANE_ROWS"

# Approvals and the sandbox are bypassed: the bwrap sandbox does not run on
# these VPSes, and the Claude path runs with bypassPermissions as well. Hook
# trust is bypassed because the hooks are the kit's own, rewritten above.
LAUNCH_CMD="set -a; . '$TG_AGENT_CONF'; . '$CHANNEL_CONF'"
[ -f "$KEYS_CONF" ] && LAUNCH_CMD+="; . '$KEYS_CONF'"
LAUNCH_CMD+="; set +a; export CODEX_HOME='$CODEX_HOME_DIR'"
LAUNCH_CMD+="; exec '$CODEX'"
[ -n "$THREAD_ID" ] && LAUNCH_CMD+=" resume '$THREAD_ID'"
LAUNCH_CMD+=" --dangerously-bypass-approvals-and-sandbox --dangerously-bypass-hook-trust"
LAUNCH_CMD+=" --add-dir '$LIBRARY_DIR'"
# A TUI without a first prompt saves no thread, and `codex queue` needs one:
# a fresh start opens the thread with a short bootstrap turn.
[ -n "$THREAD_ID" ] || LAUNCH_CMD+=" '$BOOTSTRAP_PROMPT'"
if [ -n "$THREAD_ID" ]; then log "launching Codex TUI (resume $THREAD_ID)"; else log "launching Codex TUI (new thread)"; fi
tmux send-keys -t "$SESSION" "$LAUNCH_CMD" Enter

# 5. Wait for the bun MCP server (Codex starts it during TUI startup).
for i in $(seq 1 "$BUN_TIMEOUT_S"); do
  if [ -n "$(bun_pids)" ]; then
    log "bun started (PID $(bun_pids | head -1) after ${i}s)"
    break
  fi
  sleep 1
done
if [ -z "$(bun_pids)" ]; then
  log "FATAL: bun did not start within ${BUN_TIMEOUT_S}s"
  dump_pane
  if [ -n "$THREAD_ID" ]; then
    mv -f "$THREAD_FILE" "$THREAD_FILE.bad"
    log "thread $THREAD_ID parked as codex-thread.bad - next start is a fresh thread"
  fi
  exit 1
fi

# 5b. Webhook port: hooks post there and hot memory is written from it.
for i in $(seq 1 "$PORT_TIMEOUT_S"); do
  if port_listening; then
    log "webhook port $WEBHOOK_PORT listening after ${i}s"
    break
  fi
  sleep 1
done
if ! port_listening; then
  log "FATAL: webhook port $WEBHOOK_PORT not listening within ${PORT_TIMEOUT_S}s"
  dump_pane
  exit 1
fi

# 5c. Watchers: the only inbound path on Codex. They hold messages until the
# thread id is recorded (the bootstrap turn on a fresh start).
start_watchers || { log "FATAL: no DM inbox watcher started - exiting for respawn"; exit 1; }

# 6. Monitor loop.
log "monitoring; exit non-zero on bun / port / tmux loss"
while true; do
  down=0
  for pid in $WATCHER_PIDS; do kill -0 "$pid" 2>/dev/null || down=1; done
  if [ "$down" -eq 1 ]; then
    log "dm inbox watcher gone - restarting the set"
    for pid in $WATCHER_PIDS; do kill "$pid" 2>/dev/null || true; done
    start_watchers || { log "FATAL: dm inbox watchers cannot restart - exiting for respawn"; exit 1; }
  fi
  [ -n "$(bun_pids)" ] || { log "bun process gone - exiting for respawn"; exit 1; }
  port_listening || { log "webhook port $WEBHOOK_PORT gone - exiting for respawn"; exit 1; }
  tmux has-session -t "$SESSION" 2>/dev/null || { log "tmux session lost - exiting for respawn"; exit 1; }
  sleep "$MONITOR_INTERVAL_S"
done
