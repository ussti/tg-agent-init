#!/usr/bin/env bash
# groq-voice — transcribe audio via Groq Whisper. Requires GROQ_API_KEY.
#   transcribe.sh <audio-file> [model]
#   GROQ_VOICE_LANG: spoken language, default ru; "auto" lets Whisper detect it
#   (auto-detection often misfires on short voice notes).
set -euo pipefail

FILE="${1:?usage: transcribe.sh <audio-file> [model]}"
MODEL="${2:-whisper-large-v3-turbo}"
LANG_CODE="${GROQ_VOICE_LANG:-ru}"
[ -f "$FILE" ] || { echo "no such file: $FILE" >&2; exit 1; }
if [ -z "${GROQ_API_KEY:-}" ]; then
  echo "no Groq key: the owner adds it in the server terminal with «agent-keys add groq»" \
    "(free key at https://console.groq.com/keys)" >&2
  exit 1
fi

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

# Groq picks the format from the upload's extension. Telegram saves voice notes as .oga,
# which Groq rejects, though it accepts the same Ogg/Opus bytes named .ogg. The file is
# uploaded through a link with a plain name, so a comma or semicolon in the real name
# never reaches curl's form syntax; the file itself is not touched.
name="${FILE##*/}"
ext=""
case "$name" in *.*) ext="$(printf '%s' "${name##*.}" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9')" ;; esac
[ "$ext" = oga ] && ext=ogg
upload="$TMP/audio.${ext:-ogg}"
ln -s "$(cd -- "$(dirname -- "$FILE")" && pwd)/$name" "$upload"

# The key goes to curl through a 0600 header file, never argv.
hdr="$TMP/auth.hdr"
( umask 077; printf 'Authorization: Bearer %s\n' "$GROQ_API_KEY" > "$hdr" )

args=(-F "file=@$upload" --form-string "model=${MODEL}" --form-string "response_format=text")
[ "$LANG_CODE" = auto ] || args+=(--form-string "language=${LANG_CODE}")

curl -sS --fail --max-time 120 https://api.groq.com/openai/v1/audio/transcriptions \
  -H "@$hdr" "${args[@]}" || { echo "Groq request failed" >&2; exit 1; }
