#!/usr/bin/env bash
# notify-owner.test.sh -- SENT only when Telegram confirmed the message. Fake curl, no network.
set -euo pipefail

KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf -- "$WORK"' EXIT
fail=0

ok() { echo "  ok   $*"; }
bad() { echo "  FAIL $*"; fail=1; }

# run CASE BODY CURL_RC: one alert against a fake curl; sets $C and $rc.
run() {
  C="$WORK/$1"; rc=0
  mkdir -p "$C/bin" "$C/fakebin" "$C/logs" "$C/conf"
  cp "$KIT/server/bin/notify-owner.sh" "$KIT/server/bin/lib.sh" "$C/bin/"
  printf 'AGENT_NAME=tbot\nOWNER_CHAT_ID=1\nLOG_DIR=%s\nSECRETS_DIR=%s\n' "$C/logs" "$C/conf" > "$C/agent.conf"
  echo 'TELEGRAM_BOT_TOKEN=fake-token' > "$C/conf/channel.conf"
  printf '%s' "$2" > "$C/body"
  # honours -o like the real curl, so a discarded body stays discarded
  cat > "$C/fakebin/curl" <<FAKE
#!/bin/bash
cat > /dev/null
out=/dev/stdout
while [ \$# -gt 0 ]; do [ "\$1" = -o ] && out="\$2"; shift; done
cat "$C/body" > "\$out"
exit $3
FAKE
  chmod +x "$C/fakebin/curl"
  TG_AGENT_CONF="$C/agent.conf" PATH="$C/fakebin:$PATH" \
    bash "$C/bin/notify-owner.sh" src "hello" > "$C/out" 2>&1 || rc=$?
}

run good '{"ok":true,"result":{"message_id":1,"text":"hello"}}' 0
[ "$rc" = 0 ] && grep -q 'SENT: src hello' "$C/logs/notify-owner.log" && [ -s "$C/logs/notify-owner.history" ] \
  && ok "ok:true is SENT and throttled" || bad "ok:true (rc $rc)"

# expect_failed LABEL: exit 1, FAILED in the log, no SENT, no throttle entry (a retry must go out)
expect_failed() {
  [ "$rc" = 1 ] && grep -q 'FAILED: src hello' "$C/logs/notify-owner.log" \
    && ! grep -q SENT "$C/logs/notify-owner.log" && [ ! -s "$C/logs/notify-owner.history" ] \
    && ok "$1" || bad "$1 (rc $rc)"
}
run blocked '{"ok":false,"error_code":403,"description":"Forbidden: bot was blocked by the user"}' 0
expect_failed "ok:false is FAILED"
grep -q 'bot was blocked by the user' "$C/logs/notify-owner.log" && ok "reason is logged" || bad "reason is logged"
run html '<html>502 Bad Gateway "ok":true</html>' 0
expect_failed "non-JSON answer is FAILED"
run empty '' 0
expect_failed "empty answer is FAILED"
run network '' 28
expect_failed "curl error is FAILED"
! grep -rq 'fake-token' "$WORK"/*/logs "$WORK"/*/out && ok "token never logged" || bad "token leaked"

exit "$fail"
