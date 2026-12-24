#!/usr/bin/env bash
# groq-voice.test.sh -- transcribe.sh sends .oga (Telegram voice) under an .ogg name:
# Groq answers 400 to the .oga extension. Fake curl, no network.
set -euo pipefail

KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$KIT/kit/skills/media/groq-voice/scripts/transcribe.sh"
WORK="$(mktemp -d)"
trap 'rm -rf -- "$WORK"' EXIT
fail=0

ok() { echo "  ok   $*"; }
bad() { echo "  FAIL $*"; fail=1; }

mkdir -p "$WORK/bin" "$WORK/tmp"
# records the uploaded path and its bytes, exits with FAKE_RC
cat > "$WORK/bin/curl" <<'FAKE'
#!/bin/bash
for a in "$@"; do
  case "$a" in file=@*) f="${a#file=@}"; echo "$f" > "$REC.name"; cat "$f" > "$REC.bytes" ;; esac
done
echo transcript
exit "${FAKE_RC:-0}"
FAKE
chmod +x "$WORK/bin/curl"

# run FILE: transcribe FILE; sets $rc, $name, $REC.
run() {
  rc=0
  export REC="$WORK/rec"; rm -f "$REC".*
  GROQ_API_KEY=x TMPDIR="$WORK/tmp" PATH="$WORK/bin:$PATH" bash "$SCRIPT" "$1" > "$WORK/out" 2>&1 || rc=$?
  name="$(cat "$REC.name")"
}

for f in voice.oga VOICE.OGA; do
  echo "bytes of $f" > "$WORK/$f"
  run "$WORK/$f"
  [ "$rc" = 0 ] && [[ "$name" == *.ogg ]] && cmp -s "$WORK/$f" "$REC.bytes" \
    && ok "$f goes out as .ogg, same bytes" || bad "$f sent as $name (rc $rc)"
done
echo mp3 > "$WORK/a.mp3"; run "$WORK/a.mp3"
[ "$name" = "$WORK/a.mp3" ] && ok "other formats sent as is" || bad "mp3 sent as $name"
export FAKE_RC=22; run "$WORK/voice.oga"
[ "$rc" = 22 ] && ok "curl error is kept" || bad "curl error lost (rc $rc)"
[ -z "$(ls -A "$WORK/tmp")" ] && [ -f "$WORK/voice.oga" ] && ok "no temp files left, original kept" || bad "temp files"

exit "$fail"
