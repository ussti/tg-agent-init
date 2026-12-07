#!/usr/bin/env bash
# auth-monitor.test.sh -- auth-monitor.sh on a throwaway agent: wiped login, dead pane,
# ageing setup-token, recovery. Fake tmux and notify-owner; no network.
set -euo pipefail

KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf -- "$WORK"' EXIT
fail=0
DAY_S=86400

ok() { echo "  ok   $*"; }
bad() { echo "  FAIL $*"; fail=1; }

# setup CASE: fresh agent tree in $WORK/CASE; sets $C. bin/ holds the real auth-monitor and
# lib.sh plus a fake notify-owner.sh that appends its text to $C/alerts.
setup() {
  C="$WORK/$1"
  mkdir -p "$C/bin" "$C/fakebin" "$C/cfg" "$C/ws/state" "$C/logs" "$C/secrets"
  cp "$KIT/server/bin/auth-monitor.sh" "$KIT/server/bin/lib.sh" "$C/bin/"
  printf '#!/bin/sh\necho "$2" >> "%s/alerts"\n' "$C" > "$C/bin/notify-owner.sh"
  # fake tmux: has-session succeeds when FAKE_PANE exists; capture-pane prints it
  cat > "$C/fakebin/tmux" <<'EOF'
#!/bin/sh
[ -f "${FAKE_PANE:-/nonexistent}" ] || exit 1
[ "$1" = capture-pane ] && cat "$FAKE_PANE"
exit 0
EOF
  chmod +x "$C/bin"/*.sh "$C/fakebin/tmux"
  cat > "$C/agent.conf" <<EOF
CLAUDE_CONFIG_DIR=$C/cfg
AGENT_WS=$C/ws
LOG_DIR=$C/logs
SECRETS_DIR=$C/secrets
PLUGIN_SESSION_NAME=agent-test
EOF
  : > "$C/alerts"
}

# creds EXPIRES_MS: write a /login credentials file with this expiresAt.
creds() {
  printf '{"claudeAiOauth":{"accessToken":"x","refreshToken":"y","expiresAt":%s}}\n' "$1" \
    > "$C/cfg/.credentials.json"
}

# token AGE_DAYS: write a setup-token auth file aged AGE_DAYS.
token() {
  printf 'CLAUDE_CODE_OAUTH_TOKEN="t"\n' > "$C/secrets/claude-auth.conf"
  touch -d "@$(( $(date +%s) - $1 * DAY_S ))" "$C/secrets/claude-auth.conf"
}

run() {
  TG_AGENT_CONF="$C/agent.conf" PATH="$C/fakebin:$PATH" bash "$C/bin/auth-monitor.sh"
}
state() { cat "$C/ws/state/auth-monitor.state" 2>/dev/null || echo none; }
alerts() { wc -l < "$C/alerts" | tr -d ' '; }
future_ms() { echo $(( ($(date +%s) + DAY_S) * 1000 )); }

echo "-- live /login, no token: ok, no alert"
setup live; creds "$(future_ms)"; run
[ "$(state)" = ok ] && [ "$(alerts)" = 0 ] && ok "live login is ok" || bad "live: $(state) $(alerts)"

echo "-- wiped credentials (the Raketa case): alert on the very first run"
setup wiped; echo '{}' > "$C/cfg/.credentials.json"; run
[ "$(state)" = needs_login ] && [ "$(alerts)" = 1 ] && ok "empty credentials -> needs_login + alert" \
  || bad "wiped: $(state) $(alerts)"
grep -q 'setup-token' "$C/alerts" && ok "alert points to claude setup-token" || bad "alert text"
run
[ "$(alerts)" = 1 ] && ok "no repeat alert while still dead" || bad "repeat: $(alerts)"

echo "-- no credentials file and no token"
setup missing; run
[ "$(state)" = needs_login ] && [ "$(alerts)" = 1 ] && ok "missing login -> needs_login" \
  || bad "missing: $(state) $(alerts)"

echo "-- empty token file does not count as a login"
setup emptytoken; printf 'CLAUDE_CODE_OAUTH_TOKEN=""\n' > "$C/secrets/claude-auth.conf"; run
[ "$(state)" = needs_login ] && ok "empty token -> needs_login" || bad "emptytoken: $(state)"

echo "-- pane says Please run /login although the file looks fine"
setup pane; creds "$(future_ms)"
printf 'some chat\n  ⎿  Invalid API key · Please run /login\n' > "$C/pane"
FAKE_PANE="$C/pane" run
[ "$(state)" = needs_login ] && [ "$(alerts)" = 1 ] && ok "dead pane -> needs_login" \
  || bad "pane: $(state) $(alerts)"

echo "-- a chat message quoting the phrase does not alarm"
setup quoted; creds "$(future_ms)"
printf 'Kris: what does Please run /login mean?\n' > "$C/pane"
FAKE_PANE="$C/pane" run
[ "$(state)" = ok ] && ok "quoted phrase ignored" || bad "quoted: $(state)"

echo "-- failed alert is retried on the next run"
setup retry; echo '{}' > "$C/cfg/.credentials.json"
printf '#!/bin/sh\nexit 1\n' > "$C/bin/notify-owner.sh"; run || true
[ "$(state)" = none ] && ok "state not advanced after a failed send" || bad "retry: $(state)"
printf '#!/bin/sh\necho "$2" >> "%s/alerts"\n' "$C" > "$C/bin/notify-owner.sh"; run
[ "$(alerts)" = 1 ] && [ "$(state)" = needs_login ] && ok "alert delivered on retry" \
  || bad "retry2: $(state) $(alerts)"

echo "-- old pane line scrolled away does not alarm"
setup scrolled; creds "$(future_ms)"
{ echo 'Invalid API key · Please run /login'; for i in $(seq 1 40); do echo "line $i"; done; } > "$C/pane"
FAKE_PANE="$C/pane" run
[ "$(state)" = ok ] && ok "line above the tail ignored" || bad "scrolled: $(state)"

echo "-- recovery after /login: one 'alive' alert"
setup recover; echo '{}' > "$C/cfg/.credentials.json"; run; creds "$(future_ms)"; run
[ "$(state)" = ok ] && [ "$(alerts)" = 2 ] && tail -1 "$C/alerts" | grep -qi alive \
  && ok "recovery alert" || bad "recover: $(state) $(alerts)"

echo "-- fresh setup-token without credentials: ok"
setup fresh; token 10; run
[ "$(state)" = ok ] && [ "$(alerts)" = 0 ] && ok "token covers a missing /login" \
  || bad "fresh: $(state) $(alerts)"

echo "-- ageing setup-token: one early warning"
setup ageing; token 340; run
[ "$(state)" = token_expiring ] && [ "$(alerts)" = 1 ] && grep -q 'setup-token' "$C/alerts" \
  && ok "token past warn age -> warning" || bad "ageing: $(state) $(alerts)"
run
[ "$(alerts)" = 1 ] && ok "warning not repeated" || bad "ageing repeat: $(alerts)"
token 1; run
[ "$(state)" = ok ] && [ "$(alerts)" = 2 ] && ok "renewed token clears the warning" \
  || bad "renewed: $(state) $(alerts)"

echo "-- dead pane wins over an ageing token"
setup both; token 340; echo '  ⎿  API Error: 401 · Please run /login' > "$C/pane"; FAKE_PANE="$C/pane" run
[ "$(state)" = needs_login ] && ok "needs_login beats token_expiring" || bad "both: $(state)"

echo "-- unreadable credentials: no verdict, no alert"
setup corrupt; echo 'not json' > "$C/cfg/.credentials.json"; run
[ "$(alerts)" = 0 ] && [ "$(state)" = none ] && ok "corrupt file stays silent" \
  || bad "corrupt: $(state) $(alerts)"

echo "-- the token value never reaches the log"
setup leak; printf 'CLAUDE_CODE_OAUTH_TOKEN="sk-ant-oat01-SECRETVALUE"\n' > "$C/secrets/claude-auth.conf"
run
! grep -rq SECRETVALUE "$C/logs" "$C/alerts" "$C/ws" && ok "no token in logs" || bad "token leaked"

echo "-- set-claude-token.sh: stores a piped token with mode 600, prints no value"
setup settoken; cp "$KIT/server/bin/set-claude-token.sh" "$C/bin/"
setter() { TG_AGENT_CONF="$C/agent.conf" bash "$C/bin/set-claude-token.sh"; }
# Fake token assembled at runtime so leak-scan never sees a token-shaped literal.
TOK_PFX="sk-ant-"
FAKE_TOK="${TOK_PFX}oat01-PIPEDVALUE$(printf 'x%.0s' $(seq 1 70))"
out="$(printf '%s\n' "$FAKE_TOK" | setter 2>&1)"
[ "$(cat "$C/secrets/claude-auth.conf")" = "CLAUDE_CODE_OAUTH_TOKEN=\"$FAKE_TOK\"" ] \
  && ok "token written in run-agent format" || bad "settoken content"
[ "$(stat -c %a "$C/secrets/claude-auth.conf")" = 600 ] && ok "mode 600" || bad "settoken mode"
! echo "$out" | grep -q PIPEDVALUE && ok "token not echoed" || bad "token echoed"
run
[ "$(state)" = ok ] && ok "monitor sees the new token" || bad "settoken monitor: $(state)"

echo "-- set-claude-token.sh rejects junk and keeps the old token"
for junk in '' 'has space' 'quote"inside' "${TOK_PFX}oat01-cutbyawrappedpaste"; do
  if printf '%s\n' "$junk" | setter >/dev/null 2>&1; then bad "accepted junk '$junk'"
  else ok "rejects '$junk'"; fi
done
grep -q PIPEDVALUE "$C/secrets/claude-auth.conf" && ok "old token kept" || bad "old token lost"

echo "-- set-claude-token.sh glues a token wrapped over several lines"
WRAP_TOK="${TOK_PFX}oat01-WRAPPED$(printf 'y%.0s' $(seq 1 70))"
printf '%s\r\n%s\n' "${WRAP_TOK:0:40}" "${WRAP_TOK:40}" | setter >/dev/null 2>&1 \
  && [ "$(cat "$C/secrets/claude-auth.conf")" = "CLAUDE_CODE_OAUTH_TOKEN=\"$WRAP_TOK\"" ] \
  && ok "wrapped paste stored whole" || bad "wrapped paste cut"

exit "$fail"
