#!/usr/bin/env bash
# codex-inbox.test.sh -- codex-inbox-watcher.sh drain against a fake `codex queue`:
# order, held until a thread exists, empty/broken files, retry backoff, dead letter.
set -euo pipefail

KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'find "$WORK" -mindepth 0 -delete 2>/dev/null || true' EXIT
fail=0
TID=01a2635c-3d9a-7631-bf09-db037c57cb23

ok() { echo "  ok   $*"; }
bad() { echo "  FAIL $*"; fail=1; }

# setup CASE: env for one watcher in $WORK/CASE; the fake codex logs each
# queued message (one line, newlines as |) to $C/queued and fails while
# $C/codex-down exists.
setup() {
  C="$WORK/$1"
  mkdir -p "$C/state/chats/42/inbox" "$C/home"
  cat > "$C/codex" <<EOF
#!/usr/bin/env bash
[ -f "$C/codex-down" ] && { echo "error: daemon unavailable" >&2; exit 1; }
[ "\$1" = queue ] && [ "\$2" = --thread ] && [ "\$4" = --message ] || exit 2
printf '%s %s\n' "\$3" "\$(printf '%s' "\$5" | tr '\n' '|')" >> "$C/queued"
n=\$(wc -l < "$C/queued")
printf 'Queued message 00000000-0000-0000-0000-%012d for thread %s.\n' "\$n" "\$3"
EOF
  chmod +x "$C/codex"
  : > "$C/queued"
  export CHAT_ID=42 MULTICHAT_STATE_DIR="$C/state" CODEX_HOME="$C/home" \
    CODEX_BIN="$C/codex" CODEX_THREAD_FILE="$C/thread" \
    MULTICHAT_ENTRYPOINT="$KIT/vendor/dashi-plugin/plugin/src/chats/hooks/multichat-entrypoint.sh" \
    CODEX_QUEUE_BASE_S=100 CODEX_QUEUE_MAX=2 MULTICHAT_ALERT_CMD="$C/alert"
  printf '#!/bin/sh\necho "$2" >> "%s/alerts"\n' "$C" > "$C/alert"
  chmod +x "$C/alert"
  IN="$C/state/chats/42/inbox"
}

# drain_once: source the watcher's functions and run one drain pass.
drain_once() {
  bash -c 'CODEX_INBOX_TEST_ONLY=1 . "$1"; drain' _ "$KIT/server/bin/codex-inbox-watcher.sh" \
    2>>"$C/watcher.log"
}

msg() { printf '{"text":"%s","user":"kris"}' "$2" > "$IN/$1.json"; }

echo "== codex-inbox"
setup order
msg 0001 first; msg 0002 second
drain_once
[ ! -s "$C/queued" ] && [ -f "$IN/0001.json" ] && ok "held while no thread is recorded" \
  || bad "held while no thread is recorded"
echo "$TID" > "$C/thread"
drain_once
if [ "$(cut -d' ' -f2- "$C/queued" | tr '\n' ';')" = "[from @kris] first;[from @kris] second;" ]; then
  ok "queued in order with the build_prompt text"
else bad "queued in order with the build_prompt text: $(cat "$C/queued")"; fi
grep -q "^$TID " "$C/queued" && ok "queued to the recorded thread" || bad "queued to the recorded thread"
[ -f "$IN/.processed/0001.json" ] && [ ! -f "$IN/0001.json" ] && ok "file moved to processed" \
  || bad "file moved to processed"
grep -q "^$TID 00000000-0000-0000-0000-000000000001$" "$IN/.processed/0001.json.queued" \
  && ok "queued id recorded" || bad "queued id recorded"
drain_once
[ "$(wc -l < "$C/queued")" -eq 2 ] && ok "second pass queues nothing again" \
  || bad "second pass queues nothing again"

setup multiline
echo "$TID" > "$C/thread"
printf '{"text":"line one\\nline two"}' > "$IN/0001.json"
drain_once
grep -qF "line one|line two" "$C/queued" && ok "multi-line text passed as one argument" \
  || bad "multi-line text passed as one argument"

setup junk
echo "$TID" > "$C/thread"
printf '{"text":"  "}' > "$IN/0001.json"
echo 'not json' > "$IN/0002.json"
msg 0003 real
drain_once
[ -f "$IN/.processed/skipped-empty-0001.json" ] && ok "empty message skipped" || bad "empty message skipped"
[ -f "$IN/.processed/parse-failed-0002.json" ] && ok "broken file set aside" || bad "broken file set aside"
[ "$(wc -l < "$C/queued")" -eq 1 ] && ok "later message still delivered" || bad "later message still delivered"

setup retry
echo "$TID" > "$C/thread"
msg 0001 first; msg 0002 second
touch "$C/codex-down"
drain_once
[ -f "$IN/0001.json" ] && [ -f "$IN/0002.json" ] && ok "failed queue keeps both files" \
  || bad "failed queue keeps both files"
read -r a _ < "$IN/.retry/0001.json.state"
[ "$a" = 1 ] && ok "attempt recorded" || bad "attempt recorded"
rm -f "$C/codex-down"
drain_once
[ ! -s "$C/queued" ] && ok "backoff holds the drain" || bad "backoff holds the drain"
echo "1 0" > "$IN/.retry/0001.json.state"
drain_once
[ "$(wc -l < "$C/queued")" -eq 2 ] && [ ! -f "$IN/.retry/0001.json.state" ] \
  && ok "retry after backoff delivers in order" || bad "retry after backoff delivers in order"

setup dead
echo "$TID" > "$C/thread"
msg 0001 first
touch "$C/codex-down"
drain_once
echo "1 0" > "$IN/.retry/0001.json.state"
drain_once
[ -f "$IN/.dead-letter/0001.json" ] && ok "dead letter after QUEUE_MAX" || bad "dead letter after QUEUE_MAX"
grep -q "0001.json" "$C/alerts" 2>/dev/null && ok "owner alerted" || bad "owner alerted"

exit "$fail"
