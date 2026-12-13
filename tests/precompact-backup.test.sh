#!/usr/bin/env bash
# precompact-backup.test.sh -- PreCompact transcript backup: one copy per session, total size
# cap, skip on low disk, never a partial file, always exit 0.
set -euo pipefail

KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOOK="$KIT/core/hooks/precompact-backup.sh"
WORK="$(mktemp -d)"
trap 'rm -rf -- "$WORK"' EXIT
fail=0

ok() { echo "  ok   $*"; }
bad() { echo "  FAIL $*"; fail=1; }

# fake df: reports FAKE_FREE_BYTES available (default: plenty).
mkdir -p "$WORK/bin"
cat > "$WORK/bin/df" <<'EOF'
#!/bin/sh
echo "Avail"
echo "${FAKE_FREE_BYTES:-100000000000}"
EOF
chmod +x "$WORK/bin/df"

# new_case NAME: fresh project dir; sets PROJ and BK.
new_case() {
  PROJ="$WORK/$1"
  BK="$PROJ/.claude/backups/transcripts"
  mkdir -p "$PROJ"
}

# fire SESSION TRANSCRIPT [ENV...]: run the hook once; status in $rc.
fire() {
  local session="$1" transcript="$2"; shift 2
  rc=0
  printf '{"session_id":"%s","transcript_path":"%s","trigger":"auto"}' "$session" "$transcript" \
    | env PATH="$WORK/bin:$PATH" CLAUDE_PROJECT_DIR="$PROJ" "$@" bash "$HOOK" || rc=$?
}

count() { find "$BK" -maxdepth 1 -name '*.jsonl' -type f | wc -l | tr -d ' '; }

# 1. repeated compactions of one session keep only the newest copy
new_case same-session
T="$PROJ/t.jsonl"
for i in 1 2 3 4; do
  printf 'line %s\n' "$i" >> "$T"
  fire s1 "$T"
  sleep 1
done
if [ "$rc" = 0 ] && [ "$(count)" = 1 ] && grep -q 'line 4' "$BK"/*-s1-*.jsonl; then
  ok "one session keeps only its newest copy"
else
  bad "one session keeps only its newest copy (count=$(count))"
fi

# 2. other sessions' copies survive
T2="$PROJ/t2.jsonl"
echo other > "$T2"
fire s2 "$T2"
if [ "$(count)" = 2 ] && ls "$BK"/*-s1-*.jsonl >/dev/null 2>&1; then
  ok "another session's copy is kept"
else
  bad "another session's copy is kept (count=$(count))"
fi

# 3. low disk: skip, no partial file, old copy kept, exit 0
new_case low-disk
T="$PROJ/t.jsonl"
head -c 1000 /dev/zero > "$T"
fire s1 "$T"
head -c 1000 /dev/zero >> "$T"
fire s1 "$T" FAKE_FREE_BYTES=3000
if [ "$rc" = 0 ] && [ "$(count)" = 1 ] && [ "$(wc -c < "$BK"/*-s1-*.jsonl)" = 1000 ] \
   && ! ls "$BK"/.*tmp* >/dev/null 2>&1 \
   && grep -q 'skip: low disk' "$PROJ/.claude/logs/precompact-backup.log"; then
  ok "low disk skips the copy and keeps the previous one"
else
  bad "low disk skips the copy and keeps the previous one (rc=$rc count=$(count))"
fi

# 4. total size cap prunes oldest sessions, never the fresh copy
new_case size-cap
for s in a b c; do
  head -c 400 /dev/zero > "$PROJ/$s.jsonl"
  fire "$s" "$PROJ/$s.jsonl" PRECOMPACT_BACKUP_MAX_BYTES=1000
  sleep 1
done
if [ "$(count)" = 2 ] && ! ls "$BK"/*-a-*.jsonl >/dev/null 2>&1 && ls "$BK"/*-c-*.jsonl >/dev/null 2>&1
then
  ok "size cap prunes the oldest session"
else
  bad "size cap prunes the oldest session (count=$(count))"
fi

# 5. a single transcript larger than the cap is still kept
new_case big-one
head -c 2000 /dev/zero > "$PROJ/big.jsonl"
fire big "$PROJ/big.jsonl" PRECOMPACT_BACKUP_MAX_BYTES=1000
if [ "$rc" = 0 ] && [ "$(count)" = 1 ]; then
  ok "fresh copy survives even above the cap"
else
  bad "fresh copy survives even above the cap (count=$(count))"
fi

# 6. missing transcript: exit 0, nothing written
new_case missing
fire s1 "$PROJ/nope.jsonl"
if [ "$rc" = 0 ] && [ ! -d "$BK" ] || [ "$(count)" = 0 ]; then
  ok "missing transcript is a no-op"
else
  bad "missing transcript is a no-op"
fi

# 7. BACKUP_DIR with a trailing slash still keeps the fresh copy
new_case slash
echo x > "$PROJ/t.jsonl"
fire s1 "$PROJ/t.jsonl" BACKUP_DIR="$BK/"
sleep 1
fire s1 "$PROJ/t.jsonl" BACKUP_DIR="$BK/"
if [ "$(count)" = 1 ]; then
  ok "trailing slash in BACKUP_DIR keeps the fresh copy"
else
  bad "trailing slash in BACKUP_DIR keeps the fresh copy (count=$(count))"
fi

exit "$fail"
