#!/usr/bin/env bash
# precompact-backup.sh -- canonical R9 reversibility-impl hook.
# Copies the conversation transcript to off-session storage before Claude Code
# compacts it. Non-blocking (always exit 0) — backup is best-effort, never
# blocks compaction.
#
# Input: PreCompact JSON via stdin with session_id, transcript_path, trigger.
# Output: $BACKUP_DIR/$trigger-$session_id-$timestamp.jsonl
#
# Retention:
#   - one copy per session: the transcript is append-only, so an older copy of
#     the same session is a byte prefix of the newer one and adds nothing;
#   - at most RETENTION files and PRECOMPACT_BACKUP_MAX_BYTES in total (oldest
#     go first; the copy just made is never pruned);
#   - the copy is skipped when free space is below twice the transcript size,
#     so a long session can never fill the disk. Copies land via a temp file,
#     so a failed cp never leaves a partial backup.
set -euo pipefail

BACKUP_DIR="${BACKUP_DIR:-$CLAUDE_PROJECT_DIR/.claude/backups/transcripts}"
LOG_FILE="$CLAUDE_PROJECT_DIR/.claude/logs/precompact-backup.log"
RETENTION=60
DEFAULT_MAX_BYTES=$((3 * 1024 * 1024 * 1024))
MAX_BYTES="${PRECOMPACT_BACKUP_MAX_BYTES:-$DEFAULT_MAX_BYTES}"
FREE_SPACE_FACTOR=2

mkdir -p "$BACKUP_DIR" "$(dirname "$LOG_FILE")"

log() {
    echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] $*" >> "$LOG_FILE" 2>/dev/null || true
}

INPUT=$(cat)
TRANSCRIPT=$(echo "$INPUT" | jq -r '.transcript_path // empty')
SESSION=$(echo "$INPUT" | jq -r '.session_id // "unknown"')
TRIGGER=$(echo "$INPUT" | jq -r '.trigger // "unknown"')

if [ -z "$TRANSCRIPT" ] || [ ! -f "$TRANSCRIPT" ]; then
    log "skip: transcript_path missing or not a file ($TRANSCRIPT)"
    exit 0
fi

SIZE=$(wc -c < "$TRANSCRIPT" | tr -d ' ')
FREE=$(df --output=avail -B1 "$BACKUP_DIR" 2>/dev/null | tail -n 1 | tr -d ' ' || true)
case "$FREE" in
    ''|*[!0-9]*) FREE="" ;;
esac
if [ -n "$FREE" ] && [ "$FREE" -lt $((SIZE * FREE_SPACE_FACTOR)) ]; then
    log "skip: low disk (free=${FREE}B, transcript=${SIZE}B) session=$SESSION"
    exit 0
fi

TS=$(date -u +%Y%m%dT%H%M%SZ)
DEST="$BACKUP_DIR/${TRIGGER}-${SESSION}-${TS}.jsonl"
TMP="$BACKUP_DIR/.${TRIGGER}-${SESSION}-${TS}.jsonl.tmp"
DEST_NAME="$(basename "$DEST")"

if cp "$TRANSCRIPT" "$TMP" 2>/dev/null && mv -f "$TMP" "$DEST"; then
    log "ok: $TRIGGER session=$SESSION size=${SIZE}B -> $(basename "$DEST")"
else
    rm -f "$TMP"
    log "fail: cp $TRANSCRIPT -> $DEST"
    exit 0
fi

# Older copies of this session are prefixes of the new one.
if [ "$SESSION" != "unknown" ]; then
    find "$BACKUP_DIR" -maxdepth 1 -type f -name "*-${SESSION}-*.jsonl" \
        ! -name "$DEST_NAME" -delete 2>/dev/null || true
fi

# Oldest first, the fresh copy excluded; prune while over the count or size cap.
TOTAL=0
COUNT=0
while IFS=' ' read -r _ bytes path; do
    TOTAL=$((TOTAL + bytes))
    COUNT=$((COUNT + 1))
done < <(find "$BACKUP_DIR" -maxdepth 1 -name '*.jsonl' -type f -printf '%T@ %s %p\n' 2>/dev/null)

PRUNED=0
while IFS=' ' read -r _ bytes path; do
    if [ "$COUNT" -le "$RETENTION" ] && [ "$TOTAL" -le "$MAX_BYTES" ]; then
        break
    fi
    [ "$(basename "$path")" = "$DEST_NAME" ] && continue
    rm -f -- "$path"
    TOTAL=$((TOTAL - bytes))
    COUNT=$((COUNT - 1))
    PRUNED=$((PRUNED + 1))
done < <(find "$BACKUP_DIR" -maxdepth 1 -name '*.jsonl' -type f -printf '%T@ %s %p\n' 2>/dev/null \
    | sort -n)

if [ "$PRUNED" -gt 0 ]; then
    log "retention: pruned $PRUNED old transcript(s), now ${COUNT} file(s) ${TOTAL}B"
fi

exit 0
