#!/usr/bin/env bash
# snapshot-gc.test.sh -- snapshot.sh packs loose objects at most once a week.
set -euo pipefail

KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf -- "$WORK"' EXIT
fail=0

ok() { echo "  ok   $*"; }
bad() { echo "  FAIL $*"; fail=1; }

HOME_DIR="$WORK/agent"
mkdir -p "$HOME_DIR"
cat > "$WORK/agent.conf" <<EOF
AGENT_HOME=$HOME_DIR
AGENT_NAME=test
LOG_DIR=$WORK/logs
EOF

snap() { TG_AGENT_CONF="$WORK/agent.conf" bash "$KIT/server/bin/snapshot.sh"; }
loose() { git -C "$HOME_DIR" count-objects | awk '{print $1}'; }

echo one > "$HOME_DIR/a.txt"
snap
STAMP="$HOME_DIR/.git/snapshot-last-gc"
if [ -s "$STAMP" ] && [ "$(loose)" = 0 ]; then
  ok "first snapshot packs and stamps"
else
  bad "first snapshot packs and stamps (loose=$(loose))"
fi

echo two > "$HOME_DIR/b.txt"
snap
if [ "$(loose)" != 0 ]; then
  ok "no repack within the week"
else
  bad "no repack within the week"
fi

echo 0 > "$STAMP"
echo three > "$HOME_DIR/c.txt"
snap
if [ "$(loose)" = 0 ] && [ "$(cat "$STAMP")" != 0 ]; then
  ok "repack after the interval"
else
  bad "repack after the interval (loose=$(loose))"
fi

if git -C "$HOME_DIR" rev-parse --verify --quiet refs/heads/auto-snapshots >/dev/null \
   && [ "$(git -C "$HOME_DIR" rev-list --count auto-snapshots)" = 3 ]; then
  ok "snapshot history intact"
else
  bad "snapshot history intact"
fi

exit "$fail"
