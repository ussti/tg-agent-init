#!/usr/bin/env bash
# snapshot-heavy.test.sh -- snapshot.sh leaves video, model weights and big files out.
set -euo pipefail

KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf -- "$WORK"' EXIT
fail=0

ok() { echo "  ok   $*"; }
bad() { echo "  FAIL $*"; fail=1; }

HOME_DIR="$WORK/agent"
mkdir -p "$HOME_DIR/clients/cam" "$HOME_DIR/docs"
cat > "$WORK/agent.conf" <<EOF
AGENT_HOME=$HOME_DIR
AGENT_NAME=test
LOG_DIR=$WORK/logs
SNAPSHOT_MAX_FILE_MB=1
EOF

snap() { TG_AGENT_CONF="$WORK/agent.conf" bash "$KIT/server/bin/snapshot.sh"; }
in_tree() { git -C "$HOME_DIR" ls-tree -r --name-only auto-snapshots | grep -qxF -- "$1"; }

echo notes > "$HOME_DIR/docs/notes.md"
echo small > "$HOME_DIR/docs/photo.jpg"
echo clip > "$HOME_DIR/clients/cam/rec-001.mp4"
echo clip > "$HOME_DIR/clients/cam/IMG_0001.MOV"
echo weights > "$HOME_DIR/clients/cam/best.pt"
head -c 2000000 /dev/urandom > "$HOME_DIR/clients/cam/big dump.bin"
head -c 2000000 /dev/urandom > "$HOME_DIR/clients/cam/[raw]#1.bin"
BIG_SHA="$(git hash-object "$HOME_DIR/clients/cam/big dump.bin")"
snap

for f in docs/notes.md docs/photo.jpg; do
  if in_tree "$f"; then ok "keeps $f"; else bad "keeps $f"; fi
done
for f in clients/cam/rec-001.mp4 clients/cam/IMG_0001.MOV clients/cam/best.pt \
         "clients/cam/big dump.bin" "clients/cam/[raw]#1.bin"; do
  if in_tree "$f"; then bad "skips $f"; else ok "skips $f"; fi
done
if git -C "$HOME_DIR" cat-file -e "$BIG_SHA" 2>/dev/null; then
  bad "big file is never written into .git"
else
  ok "big file is never written into .git"
fi
if [ -f "$HOME_DIR/clients/cam/big dump.bin" ] && [ -f "$HOME_DIR/clients/cam/rec-001.mp4" ]; then
  ok "working tree untouched"
else
  bad "working tree untouched"
fi
if grep -q "skipped 2 file(s) over 1 MB" "$WORK/logs/snapshot.log"; then
  ok "log counts the skipped big files"
else
  bad "log counts the skipped big files"
fi

# 0 turns the size limit off; video stays out.
cat > "$WORK/agent.conf" <<EOF
AGENT_HOME=$HOME_DIR
AGENT_NAME=test
LOG_DIR=$WORK/logs
SNAPSHOT_MAX_FILE_MB=0
EOF
echo more > "$HOME_DIR/docs/more.md"
snap
if in_tree "clients/cam/big dump.bin" && ! in_tree clients/cam/rec-001.mp4; then
  ok "SNAPSHOT_MAX_FILE_MB=0 keeps big files, still skips video"
else
  bad "SNAPSHOT_MAX_FILE_MB=0 keeps big files, still skips video"
fi

exit "$fail"
