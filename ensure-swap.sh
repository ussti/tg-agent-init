#!/usr/bin/env bash
# ensure-swap.sh -- give the server a swap file so a memory spike does not kill the agent.
#
# Every Claude Code session on the server is its own process: the bot is one, and each chat
# opened from Claude Desktop over SSH is another. On a 4 GB server a dozen open chats use up
# the memory and the kernel kills the bot. Swap lets idle sessions move to disk instead.
#
# Run as root. prepare-server.sh calls it; on a server that already runs an agent, root (or
# the doctor) runs it from a root-owned clone. Safe to re-run: if any swap is on, it only
# reports it. It never fails the caller: when swap cannot be added it says why and exits 0.
#
# Usage: ensure-swap.sh            (size: SWAP_SIZE_MB, default 4096)
set -euo pipefail

readonly SWAP_FILE="${SWAP_FILE:-/swapfile}"
readonly SWAP_SIZE_MB="${SWAP_SIZE_MB:-4096}"
readonly SWAPPINESS=10
# Disk that must stay free after the swap file is created.
readonly DISK_RESERVE_MB=2048
readonly PROC_SWAPS="${PROC_SWAPS:-/proc/swaps}"
readonly FSTAB="${FSTAB:-/etc/fstab}"
readonly SYSCTL_FILE="${SYSCTL_FILE:-/etc/sysctl.d/99-agent-swap.conf}"

say() { echo "[swap] $*"; }
skip() { say "$* -- swap not added"; exit 0; }

case "${1:-}" in
  -h|--help) sed -n '2,13p' "$0"; exit 0 ;;
esac

[ "$(id -u)" = "0" ] || { echo "[swap] ERROR: run as root" >&2; exit 1; }
[[ "$SWAP_SIZE_MB" =~ ^[1-9][0-9]*$ ]] || { echo "[swap] ERROR: bad SWAP_SIZE_MB" >&2; exit 1; }

# /proc/swaps: a header line, then one line per active swap area.
active="$(tail -n +2 "$PROC_SWAPS" 2>/dev/null | awk '{print $1}' | paste -sd' ' -)"
if [ -n "$active" ]; then
  say "swap already on: $active"
  exit 0
fi

created=0
if [ ! -f "$SWAP_FILE" ]; then
  dir="$(dirname "$SWAP_FILE")"
  free_mb="$(df -Pm "$dir" | awk 'NR==2 {print $4}')"
  [[ "$free_mb" =~ ^[0-9]+$ ]] || skip "cannot read free disk space in $dir"
  [ "$free_mb" -ge $((SWAP_SIZE_MB + DISK_RESERVE_MB)) ] \
    || skip "only ${free_mb} MB free on disk, need $((SWAP_SIZE_MB + DISK_RESERVE_MB))"
  say "creating $SWAP_FILE (${SWAP_SIZE_MB} MB)"
  # fallocate is instant; some filesystems refuse it for swap, dd always works.
  fallocate -l "${SWAP_SIZE_MB}M" "$SWAP_FILE" 2>/dev/null \
    || dd if=/dev/zero of="$SWAP_FILE" bs=1M count="$SWAP_SIZE_MB" status=none \
    || { rm -f -- "$SWAP_FILE"; skip "could not create $SWAP_FILE"; }
  chmod 600 "$SWAP_FILE"
  mkswap "$SWAP_FILE" > /dev/null || { rm -f -- "$SWAP_FILE"; skip "mkswap failed"; }
  created=1
else
  chmod 600 "$SWAP_FILE"
  say "$SWAP_FILE exists, turning it on"
fi

# Container servers (OpenVZ, LXC) do not allow swapon; the host decides there.
if ! swapon "$SWAP_FILE" 2>/dev/null; then
  # Do not leave gigabytes of disk behind for a swap file that cannot be used.
  [ "$created" = 0 ] || rm -f -- "$SWAP_FILE"
  skip "swapon refused (a container server?)"
fi

grep -qE "^[[:space:]]*$SWAP_FILE[[:space:]]" "$FSTAB" 2>/dev/null \
  || echo "$SWAP_FILE none swap sw 0 0" >> "$FSTAB"

# Low swappiness: go to disk only when memory is really short, keep the bot fast.
echo "vm.swappiness=$SWAPPINESS" > "$SYSCTL_FILE"
sysctl -q -p "$SYSCTL_FILE" > /dev/null 2>&1 || true

say "swap on: $SWAP_FILE, ${SWAP_SIZE_MB} MB, swappiness $SWAPPINESS"
