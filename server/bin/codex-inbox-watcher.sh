#!/usr/bin/env bash
# codex-inbox-watcher.sh: DM inbox -> Codex thread, for RUNTIME=codex.
#
# The plugin writes every private message as a JSON file into
# $MULTICHAT_STATE_DIR/chats/$CHAT_ID/inbox/. On Claude a watcher pastes it into
# the TUI; on Codex the turns run in the app-server daemon, and `codex queue`
# hands a message to the thread directly: durable (sqlite in CODEX_HOME),
# ordered, held until the running turn ends, delivered even while no TUI is
# attached. No readiness gate, no paste, no Enter.
#
# Per file, in name (= arrival) order:
#   prompt text   build_prompt from the plugin's multichat-entrypoint.sh, so
#                 both runtimes see the same text.
#   queue         `codex queue --thread <id> --message <text>`; the printed
#                 queued id goes to inbox/.processed/<name>.queued.
#   failure       file stays, retry with backoff, the drain stops (order);
#                 after QUEUE_MAX attempts -> inbox/.dead-letter + owner alert.
#
# Env: CHAT_ID, MULTICHAT_STATE_DIR, CODEX_HOME, CODEX_BIN, CODEX_THREAD_FILE,
#      MULTICHAT_ENTRYPOINT (path of multichat-entrypoint.sh),
#      optional MULTICHAT_ALERT_CMD, WATCH_PARENT_PID (exit when it dies),
#      CODEX_QUEUE_BASE_S / CODEX_QUEUE_MAX / CODEX_WATCH_POLL_S (tests).
set -euo pipefail

: "${CHAT_ID:?CHAT_ID unset}"
: "${MULTICHAT_STATE_DIR:?MULTICHAT_STATE_DIR unset}"
: "${CODEX_HOME:?CODEX_HOME unset}"
: "${CODEX_BIN:?CODEX_BIN unset}"
: "${CODEX_THREAD_FILE:?CODEX_THREAD_FILE unset}"
: "${MULTICHAT_ENTRYPOINT:?MULTICHAT_ENTRYPOINT unset}"
export CODEX_HOME

QUEUE_BASE_S="${CODEX_QUEUE_BASE_S:-15}"
QUEUE_MAX="${CODEX_QUEUE_MAX:-6}"
POLL_S="${CODEX_WATCH_POLL_S:-1}"
QUEUE_TIMEOUT_S=60
UUID_RE='^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'

# build_prompt only: the entrypoint's test seam stops it before any watcher
# or exec, and defines no state we depend on.
# shellcheck disable=SC1090
MULTICHAT_ENTRYPOINT_TEST_ONLY=1 . "$MULTICHAT_ENTRYPOINT"
set -euo pipefail

INBOX="$MULTICHAT_STATE_DIR/chats/$CHAT_ID/inbox"
PROCESSED="$INBOX/.processed"
RETRY_DIR="$INBOX/.retry"
DEAD_DIR="$INBOX/.dead-letter"
mkdir -p "$INBOX" "$PROCESSED" "$RETRY_DIR"

log() { printf '[%s] [codex-inbox %s] %s\n' "$(date -Is)" "$CHAT_ID" "$*" >&2; }

# thread_id: the recorded thread, empty until the first SessionStart.
thread_id() {
  local t=""
  [ -f "$CODEX_THREAD_FILE" ] && t="$(head -1 "$CODEX_THREAD_FILE" | tr -d '[:space:]')"
  [[ "$t" =~ $UUID_RE ]] && printf '%s' "$t"
  return 0
}

parent_alive() {
  [ -z "${WATCH_PARENT_PID:-}" ] || kill -0 "$WATCH_PARENT_PID" 2>/dev/null
}

alert() {
  [ -n "${MULTICHAT_ALERT_CMD:-}" ] || return 0
  timeout 30 "$MULTICHAT_ALERT_CMD" dm-inbox "$1" >/dev/null 2>&1 \
    || log "owner alert failed"
}

# queue_one TEXT THREAD: queue TEXT, print the queued id. Non-zero on failure.
queue_one() {
  local out qid
  out="$(timeout "$QUEUE_TIMEOUT_S" "$CODEX_BIN" queue --thread "$2" --message "$1" 2>&1)" \
    || { log "codex queue failed: $(printf '%s' "$out" | tail -1)"; return 1; }
  qid="$(printf '%s' "$out" | sed -nE 's/^Queued message ([0-9a-fA-F-]+) .*/\1/p' | head -1)"
  [ -n "$qid" ] || { log "codex queue: no queued id in output: $(printf '%s' "$out" | tail -1)"; return 1; }
  printf '%s' "$qid"
}

# drain: queue every pending inbox file in order. Returns at the first file
# that cannot go now (no thread yet, backoff, failure), keeping order.
drain() {
  local f name rc text st attempts next_at now tid qid delay
  while IFS= read -r -d '' f; do
    [ -f "$f" ] || continue
    name="$(basename "$f")"
    rc=0
    text="$(build_prompt "$f")" || rc=$?
    if [ "$rc" -eq 3 ]; then
      mv "$f" "$PROCESSED/skipped-empty-$name"; continue
    elif [ "$rc" -ne 0 ] || [ -z "$text" ]; then
      mv "$f" "$PROCESSED/parse-failed-$name"; rm -f "$RETRY_DIR/$name.state"; continue
    fi

    tid="$(thread_id)"
    [ -n "$tid" ] || return 0

    st="$RETRY_DIR/$name.state"
    attempts=0; next_at=0
    if [ -f "$st" ]; then
      read -r attempts next_at <"$st" || true
      [[ "$attempts" =~ ^[0-9]+$ ]] || attempts=0
      [[ "$next_at" =~ ^[0-9]+$ ]] || next_at=0
    fi
    now="$(date +%s)"
    (( now >= next_at )) || return 0

    if qid="$(queue_one "$text" "$tid")"; then
      printf '%s %s\n' "$tid" "$qid" >"$PROCESSED/$name.queued"
      mv "$f" "$PROCESSED/$name"
      rm -f "$st"
      log "$name queued as $qid"
      continue
    fi

    attempts=$((attempts + 1))
    if (( attempts >= QUEUE_MAX )); then
      mkdir -p "$DEAD_DIR"
      mv "$f" "$DEAD_DIR/$name"
      rm -f "$st"
      log "ERROR: $name not queued after $attempts attempts - moved to $DEAD_DIR"
      alert "Message $name (chat $CHAT_ID) could not be handed to the Codex session after $attempts attempts. It is in the dead-letter folder; check the agent and resend it by hand."
      continue
    fi
    delay=$((QUEUE_BASE_S * (1 << (attempts - 1))))
    printf '%s %s\n' "$attempts" "$((now + delay))" >"$st"
    log "$name: attempt $attempts/$QUEUE_MAX failed, retry in ${delay}s"
    return 0
  done < <(find "$INBOX" -maxdepth 1 -name '*.json' -print0 | sort -z)
}

if [ "${CODEX_INBOX_TEST_ONLY:-}" = 1 ]; then
  return 0 2>/dev/null || exit 0
fi

log "watching $INBOX"
while parent_alive; do
  drain
  if command -v inotifywait >/dev/null 2>&1; then
    inotifywait -q -t 10 -e create,moved_to --include '\.json$' "$INBOX" >/dev/null 2>&1 || true
  else
    sleep "$POLL_S"
  fi
done
log "parent gone - exiting"
