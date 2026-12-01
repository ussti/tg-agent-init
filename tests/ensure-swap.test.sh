#!/usr/bin/env bash
# ensure-swap.test.sh -- ensure-swap.sh on fake system commands: creates, skips, never fails.
set -euo pipefail

KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$KIT/ensure-swap.sh"
WORK="$(mktemp -d)"
trap 'rm -rf -- "$WORK"' EXIT
fail=0

ok() { echo "  ok   $*"; }
bad() { echo "  FAIL $*"; fail=1; }

# fake_bin DIR: id (root), df (FAKE_FREE_MB free), fallocate, mkswap, swapon (refused when
# FAKE_SWAPON_FAIL=1, else records the file in PROC_SWAPS), sysctl.
fake_bin() {
  local b="$1"
  mkdir -p "$b"
  printf '#!/bin/sh\necho 0\n' > "$b/id"
  cat > "$b/df" <<'EOF'
#!/bin/sh
echo "Filesystem 1048576-blocks Used Available Capacity Mounted"
echo "/dev/vda1 80000 1000 ${FAKE_FREE_MB:-60000} 2% /"
EOF
  printf '#!/bin/sh\n: > "$3"\n' > "$b/fallocate"
  printf '#!/bin/sh\necho "$1" >> "$FAKE_LOG"\n' > "$b/mkswap"
  cat > "$b/swapon" <<'EOF'
#!/bin/sh
[ "${FAKE_SWAPON_FAIL:-0}" = 1 ] && exit 1
echo "$1 file 4194300 0 -2" >> "$PROC_SWAPS"
EOF
  printf '#!/bin/sh\nexit 0\n' > "$b/sysctl"
  chmod +x "$b"/*
}

# run CASE [ENV...]: run the script in a fresh case dir, output in $out, status in $rc.
run() {
  local c="$WORK/$1"; shift
  mkdir -p "$c/etc"
  fake_bin "$c/bin"
  [ -f "$c/swaps" ] || echo "Filename Type Size Used Priority" > "$c/swaps"
  touch "$c/etc/fstab" "$c/log"
  rc=0
  out="$(env PATH="$c/bin:$PATH" SWAP_FILE="$c/swapfile" PROC_SWAPS="$c/swaps" \
    FSTAB="$c/etc/fstab" SYSCTL_FILE="$c/etc/99-swap.conf" FAKE_LOG="$c/log" "$@" \
    bash "$SCRIPT" 2>&1)" || rc=$?
  C="$c"
}

run fresh
if [ "$rc" = 0 ] && [ -f "$C/swapfile" ] && [ "$(stat -c %a "$C/swapfile")" = 600 ] \
   && grep -q "swapfile" "$C/log" && grep -q "swapfile none swap sw 0 0" "$C/etc/fstab" \
   && grep -qx "vm.swappiness=10" "$C/etc/99-swap.conf" && grep -q "swap on:" <<< "$out"; then
  ok "no swap: creates a 600 file, mkswap, swapon, fstab line, swappiness 10"
else bad "fresh server: rc=$rc $out"; fi

# Re-run on the same case: swap is now active, nothing more is written.
run fresh
if [ "$rc" = 0 ] && grep -q "already on" <<< "$out" \
   && [ "$(grep -c swapfile "$C/etc/fstab")" = 1 ]; then
  ok "re-run: reports active swap, fstab line not duplicated"
else bad "re-run: rc=$rc $out"; fi

mkdir -p "$WORK/hasswap"
printf 'Filename Type Size Used Priority\n/dev/vda2 partition 2097148 0 -2\n' > "$WORK/hasswap/swaps"
run hasswap
if [ "$rc" = 0 ] && grep -q "already on: /dev/vda2" <<< "$out" && [ ! -e "$C/swapfile" ] \
   && [ ! -s "$C/etc/fstab" ]; then
  ok "a swap partition already on: nothing created"
else bad "existing partition: rc=$rc $out"; fi

run lowdisk FAKE_FREE_MB=3000
if [ "$rc" = 0 ] && grep -q "swap not added" <<< "$out" && [ ! -e "$C/swapfile" ]; then
  ok "too little disk: skips with a reason, exit 0"
else bad "low disk: rc=$rc $out"; fi

run container FAKE_SWAPON_FAIL=1
if [ "$rc" = 0 ] && grep -q "swapon refused" <<< "$out" && [ ! -s "$C/etc/fstab" ] \
   && [ ! -e "$C/swapfile" ]; then
  ok "swapon refused (container): skips, removes its file, no fstab line, exit 0"
else bad "container: rc=$rc $out"; fi

run badsize SWAP_SIZE_MB=4g
if [ "$rc" != 0 ] && grep -q "bad SWAP_SIZE_MB" <<< "$out"; then
  ok "bad size: refused"
else bad "bad size: rc=$rc $out"; fi

printf '#!/bin/sh\necho 1000\n' > "$WORK/id"; chmod +x "$WORK/id"
rc=0; out="$(PATH="$WORK:$PATH" bash "$SCRIPT" 2>&1)" || rc=$?
if [ "$rc" != 0 ] && grep -q "run as root" <<< "$out"; then
  ok "not root: refused"
else bad "not root: rc=$rc $out"; fi

exit "$fail"
