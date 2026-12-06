#!/usr/bin/env bash
# Alert the owner when the agent's Claude login is dead or about to die.
#
# Verdicts (first match wins):
#   needs_login     the TUI pane shows "Please run /login" / "OAuth token has expired" in its
#                   last lines; or there is no setup-token and the /login credentials are
#                   missing, wiped (no accessToken), or expired and not refreshed for
#                   STALE_HOURS. Every message fails until someone logs in again.
#   token_expiring  the setup-token file (claude-auth.conf) is older than TOKEN_WARN_DAYS;
#                   `claude setup-token` tokens live about a year, so renew it early.
#                   Age = file mtime: a token pasted long after it was issued looks younger;
#                   the pane check still catches it once it dies.
#   ok              otherwise.
#   unknown         credentials unreadable and no other signal: no verdict, state untouched.
# Edge-triggered: one alert per transition into a bad state, one on recovery. The first run
# alerts too, so an agent whose login is already dead at install time is not silent.
# Deterministic checks, no model calls, never prints the token. Cron: every 6h.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"
load_agent_conf || exit 1

CRED="${CLAUDE_CONFIG_DIR:?CLAUDE_CONFIG_DIR unset}/.credentials.json"
AUTH_CONF="$(auth_conf)"
SESSION="${PLUGIN_SESSION_NAME:-agent}"
STATE_FILE="$AGENT_WS/state/auth-monitor.state"
LOG_FILE="$LOG_DIR/auth-monitor.log"
STALE_HOURS="${AUTH_STALE_HOURS:-18}"
TOKEN_WARN_DAYS="${AUTH_TOKEN_WARN_DAYS:-335}"
PANE_TAIL_LINES=15
# Only the TUI's own error line: an API failure followed by the /login hint. A chat message
# that merely quotes «Please run /login» does not match.
DEAD_PANE_RE='(Invalid API key|API Error: 401|OAuth token has expired).*Please run /login'

mkdir -p "$(dirname "$STATE_FILE")" "$LOG_DIR"
log() { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] $*" >> "$LOG_FILE"; }

# pane_dead: true when the last non-empty lines of the agent's TUI show a login error.
pane_dead() {
  tmux has-session -t "$SESSION" 2>/dev/null || return 1
  tmux capture-pane -p -J -t "$SESSION" 2>/dev/null | grep -v '^[[:space:]]*$' \
    | tail -n "$PANE_TAIL_LINES" | grep -Eq "$DEAD_PANE_RE"
}

# has_token: claude-auth.conf exists and holds a non-empty token (value is never printed).
has_token() {
  [ -n "$(conf_value "$AUTH_CONF" CLAUDE_CODE_OAUTH_TOKEN)" ]
}

# login_state: ok | needs_login | unknown for the /login credentials file.
login_state() {
  python3 - "$CRED" "$STALE_HOURS" <<'PY'
import json, os, sys, time
cred, stale_h = sys.argv[1], float(sys.argv[2])
if not os.path.exists(cred):
    print("needs_login"); sys.exit()
try:
    with open(cred) as f:
        d = json.load(f)
except Exception:
    print("unknown"); sys.exit()
o = d.get("claudeAiOauth") if isinstance(d, dict) else None
if not isinstance(o, dict) or not o.get("accessToken"):
    print("needs_login"); sys.exit()  # wiped after a failed refresh
exp = o.get("expiresAt", 0)
expired = bool(exp) and exp < time.time() * 1000
stale = (time.time() - os.path.getmtime(cred)) > stale_h * 3600
print("needs_login" if (expired and stale) else "ok")
PY
}

# token_age_days: whole days since claude-auth.conf was written.
token_age_days() {
  echo $(( ($(date +%s) - $(stat -c %Y "$AUTH_CONF")) / 86400 ))
}

prev="unknown"; [ -f "$STATE_FILE" ] && prev="$(<"$STATE_FILE")"

if pane_dead; then
  new="needs_login"; why="pane shows a login error"
elif has_token; then
  age="$(token_age_days)"
  if [ "$age" -ge "$TOKEN_WARN_DAYS" ]; then
    new="token_expiring"; why="setup-token is ${age} days old"
  else
    new="ok"; why="setup-token ${age} days old"
  fi
else
  new="$(login_state)"; why="/login credentials, no setup-token"
fi
[ -n "$new" ] || new="unknown"  # python missing or crashed
log "auth=$new (prev=$prev; $why)"
[ "$new" = "unknown" ] && exit 0

if [ "$new" != "$prev" ]; then
  text=""
  case "$new" in
    needs_login)
      text="Claude login is dead ($why); the bot fails on every message. Fix: on your computer run 'claude setup-token', put the token on the server into $AUTH_CONF as CLAUDE_CODE_OAUTH_TOKEN=\"...\" and restart the agent. Quick fallback: tmux attach -t ${SESSION}, run /login (lives about a month)." ;;
    token_expiring)
      text="Claude setup-token is ${age} days old and expires soon (about a year). Run 'claude setup-token' again, replace the token in $AUTH_CONF and restart the agent." ;;
    ok)
      [ "$prev" = "unknown" ] || text="Claude login is alive again." ;;
  esac
  if [ -n "$text" ]; then
    if ! "$HERE/notify-owner.sh" auth-monitor "$text"; then
      log "alert FAILED; state kept at $prev so the next run retries"
      exit 1
    fi
    log "alert sent: $new"
  fi
fi
echo -n "$new" > "$STATE_FILE"
