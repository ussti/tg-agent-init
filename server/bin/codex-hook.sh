#!/usr/bin/env bash
# codex-hook.sh EVENT: Codex hook entry for a tg-agent on RUNTIME=codex.
# Codex passes the hook payload as JSON on stdin (session_id, turn_id,
# transcript_path, hook_event_name, ...).
#
#   SessionStart  record session_id (== thread id) in state/codex-thread, so a
#                 restart resumes this exact thread instead of a fresh one.
#   Stop          Codex parses Stop stdout as JSON; print {} and nothing else.
#
# Never fails the turn: every error is swallowed and logged to LOG_DIR.
set -uo pipefail

EVENT="${1:-}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"
if ! load_agent_conf 2>/dev/null; then
  [ "$EVENT" = Stop ] && echo '{}'
  exit 0
fi

PAYLOAD="$(cat)"
HOOK_LOG="${LOG_DIR:-/tmp}/codex-hook.log"

log() { printf '[%s] [codex-hook] %s\n' "$(date -Is)" "$*" >>"$HOOK_LOG" 2>/dev/null || true; }

# json_field KEY: top-level string field of the payload, empty when absent.
json_field() {
  printf '%s' "$PAYLOAD" | python3 -c '
import json, sys
try:
    v = json.load(sys.stdin).get(sys.argv[1])
except Exception:
    v = None
print(v if isinstance(v, str) else "", end="")
' "$1" 2>/dev/null
}

UUID_RE='^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'

case "$EVENT" in
  SessionStart)
    sid="$(json_field session_id)"
    if [[ "$sid" =~ $UUID_RE ]]; then
      f="$(codex_thread_file)"
      mkdir -p "$(dirname "$f")"
      # Atomic replace: the launcher may read it at any moment.
      printf '%s\n' "$sid" > "$f.tmp.$$" && mv -f "$f.tmp.$$" "$f"
      log "thread $sid recorded (source $(json_field source))"
    else
      log "SessionStart without a valid session_id - thread not recorded"
    fi
    ;;
  Stop)
    echo '{}'
    ;;
  *)
    log "ignored event '$EVENT'"
    ;;
esac
exit 0
