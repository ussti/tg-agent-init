#!/usr/bin/env bash
# update-pull.test.sh -- update.sh pull step: a hand-edited kit file no longer blocks
# the update; the edit is kept in git stash and the new version is pulled.
set -euo pipefail

KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'find "$WORK" -mindepth 0 -delete 2>/dev/null || true' EXIT
fail=0

ok() { echo "  ok   $*"; }
bad() { echo "  FAIL $*"; fail=1; }

g() { git -c user.name=t -c user.email=t@localhost -c init.defaultBranch=main "$@"; }

# origin repo with update.sh and one server script
g init -q "$WORK/origin"
cp "$KIT/update.sh" "$WORK/origin/update.sh"
mkdir -p "$WORK/origin/server/bin"
echo "v1" > "$WORK/origin/server/bin/auth-monitor.sh"
g -C "$WORK/origin" add -A
g -C "$WORK/origin" commit -qm v1

# install = clone; then a hand hotfix on the server and a new version upstream
g clone -q "$WORK/origin" "$WORK/kit"
echo "hotfix" > "$WORK/kit/server/bin/auth-monitor.sh"
echo "v2" > "$WORK/origin/server/bin/auth-monitor.sh"
g -C "$WORK/origin" commit -qam v2
new_head="$(git -C "$WORK/origin" rev-parse HEAD)"

# HOME with no agent: after the pull, update.sh --no-pull stops on "no agent found".
# A clean git config (no identity) proves stash works without user.email set.
mkdir -p "$WORK/home"
out="$(cd "$WORK/kit" && HOME="$WORK/home" GIT_CONFIG_NOSYSTEM=1 \
  bash ./update.sh 2>&1 || true)"

if [ "$(git -C "$WORK/kit" rev-parse HEAD)" = "$new_head" ]; then
  ok "pull went through despite the local edit"
else
  bad "kit still on the old version: $out"
fi
if [ "$(cat "$WORK/kit/server/bin/auth-monitor.sh")" = "v2" ]; then
  ok "file has the new version"
else
  bad "file content: $(cat "$WORK/kit/server/bin/auth-monitor.sh")"
fi
if git -C "$WORK/kit" stash show -p 2>/dev/null | grep -q '^+hotfix'; then
  ok "hand edit kept in git stash"
else
  bad "hand edit not found in stash"
fi
if grep -q "server/bin/auth-monitor.sh" <<<"$out"; then
  ok "log names the stashed file"
else
  bad "log does not name the file: $out"
fi

# clean kit: no stash entry is created
g clone -q "$WORK/origin" "$WORK/kit2"
(cd "$WORK/kit2" && HOME="$WORK/home" bash ./update.sh >/dev/null 2>&1 || true)
if [ -z "$(git -C "$WORK/kit2" stash list)" ]; then
  ok "clean kit: no stash"
else
  bad "clean kit got a stash entry"
fi

exit "$fail"
