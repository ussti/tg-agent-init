#!/usr/bin/env bash
# codex-hook.sh EVENT: Codex hook entry for a tg-agent on RUNTIME=codex.
# Codex passes the hook payload as JSON on stdin (session_id, turn_id,
# transcript_path, hook_event_name, ...).
#
#   SessionStart  record session_id (== thread id) in state/codex-thread, so a
#                 restart resumes this exact thread instead of a fresh one.
#   UserPromptSubmit  the Claude-side prompt hooks (read receipt, webhook,
#                 local recall, correction detector, cross-surface memory) plus a
#                 Codex reply reminder; their context goes out as one
#                 hookSpecificOutput.additionalContext.
#   Stop          webhook (the plugin writes recent-plugin.md from the rollout),
#                 handoff merge, read receipt. Codex parses Stop stdout as JSON:
#                 sub-hook output is discarded and only {} is printed.
#
# Codex runs hooks in its background daemon, whose environment may predate the
# launch: agent.conf and channel.conf are re-read here on every call.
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

CHANNEL_CONF_FILE="$(channel_conf 2>/dev/null)"
if [ -r "$CHANNEL_CONF_FILE" ]; then
  set -a
  # shellcheck disable=SC1090
  . "$CHANNEL_CONF_FILE" 2>/dev/null || true
  set +a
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

HOOKS_DIR="${CODEX_HOOKS_DIR:-${AGENT_WS:-/nonexistent}/hooks}"
BUN="${BUN_BIN:-$(command -v bun 2>/dev/null || echo "$HOME/.bun/bin/bun")}"
SUB_TIMEOUT_S="${CODEX_SUBHOOK_TIMEOUT_S:-10}"
# The bun read-receipt hooks find the route and their dedup log through these.
export TELEGRAM_CHANNEL_ENV_FILE="$CHANNEL_CONF_FILE"
export TELEGRAM_STATE_DIR="${AGENT_WS:-/nonexistent}/state/telegram"

# sub PROG ARGS...: run one sub-hook on the payload; print its stdout. A missing
# program or a failure is logged and skipped.
sub() {
  local prog="$1"
  if [ ! -e "$prog" ] && ! command -v "$prog" >/dev/null 2>&1; then
    log "skip missing $prog"
    return 0
  fi
  printf '%s' "$PAYLOAD" | CLAUDE_PROJECT_DIR="${AGENT_HOME:-}" \
    timeout "$SUB_TIMEOUT_S" "$@" 2>>"$HOOK_LOG" || log "$(basename "$prog") rc=$?"
}

# context_of: stdin is one sub-hook's stdout; print the context it carries,
# whether it came as hookSpecificOutput JSON or as plain text.
context_of() {
  python3 -c '
import json, sys
raw = sys.stdin.read()
if not raw.strip():
    sys.exit(0)
try:
    v = json.loads(raw)
except Exception:
    print(raw.strip())
    sys.exit(0)
ctx = v.get("hookSpecificOutput", {}).get("additionalContext") if isinstance(v, dict) else None
if isinstance(ctx, str) and ctx.strip():
    print(ctx.strip())
'
}

# reply_reminder: the Codex form of inject-channel-reminder.sh for a prompt that
# carries a <channel> block (DM inbox blocks have no source attribute).
reply_reminder() {
  local prompt chat
  prompt="$(json_field prompt)"
  [[ "$prompt" == *'<channel '* ]] || return 0
  chat="$(printf '%s' "$prompt" | grep -oP 'chat_id="\K-?[0-9]+' | head -1)"
  [ -n "$chat" ] || chat="${OWNER_CHAT_ID:-}"
  cat <<EOF
[HARD RULE reminder] The answer to this <channel> block reaches the user ONLY through the reply tool of the dashi-channel MCP server, with chat_id=${chat}. The turn must not end without that call: text in the terminal is NOT visible to the user. Self-check: was reply called at least once with the real answer (not "on it")? If not, call it now.
EOF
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
  UserPromptSubmit)
    sub "$BUN" "$HOOKS_DIR/eyes-on-turn-start.ts" >/dev/null
    sub "$HOOKS_DIR/post-to-webhook.sh" >/dev/null
    ctx="$(
      reply_reminder
      sub node "$HOOKS_DIR/local-recall.mjs" | context_of
      sub "$HOOKS_DIR/correction-detector.sh" | context_of
      sub node "$HOOKS_DIR/cross-surface.mjs" prompt --self tg | context_of
    )"
    if [ -n "$ctx" ]; then
      printf '%s' "$ctx" | python3 -c '
import json, sys
print(json.dumps({"hookSpecificOutput": {"hookEventName": "UserPromptSubmit",
                                         "additionalContext": sys.stdin.read()}}))
'
    fi
    ;;
  Stop)
    # Webhook first: the plugin appends this turn to recent-plugin.md, then the
    # handoff merge picks it up in the same Stop.
    SILENT_REPLY_CHECK=0 sub "$HOOKS_DIR/post-to-webhook.sh" >/dev/null
    sub "$HOOKS_DIR/write-handoff.sh" >/dev/null
    sub "$BUN" "${AGENT_WS:-/nonexistent}/dashi-plugin/plugin/scripts/read-receipt-hook.ts" >/dev/null
    echo '{}'
    ;;
  *)
    log "ignored event '$EVENT'"
    ;;
esac
exit 0
