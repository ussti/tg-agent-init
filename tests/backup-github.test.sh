#!/usr/bin/env bash
# backup-github.test.sh -- snapshot.sh + backup-github.sh + secret-scan.py on a throwaway
# agent. Fake gh; "GitHub" is a local bare repo reached through git's insteadOf, so no
# network. Fake notify-owner appends alerts to a file.
set -euo pipefail

KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf -- "$WORK"' EXIT
fail=0

ok() { echo "  ok   $*"; }
bad() { echo "  FAIL $*"; fail=1; }
expect() { local desc="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$desc"; else bad "$desc"; fi; }

# Token-shaped test values are built at run time so the kit's own leak scan stays clean.
FAKE_TG_TOKEN="12345678""9:A""A$(printf 'x%.0s' $(seq 1 34))"
FAKE_ANT_KEY="sk-""ant-$(printf 'y%.0s' $(seq 1 30))"
SCAN="$KIT/server/bin/secret-scan.py"

echo "-- secret-scan.py"
patch() { printf 'diff --git a/%s b/%s\n+++ b/%s\n+%s\n' "$1" "$1" "$1" "$2"; }
expect "clean patch passes" bash -c "$(declare -f patch); patch notes.md hello | python3 '$SCAN'"
out="$(patch notes.md "token $FAKE_TG_TOKEN" | python3 "$SCAN" || true)"
expect "telegram token flagged by path" test "$out" = notes.md
expect "hits exit 3, not a crash's 1" bash -c "$(declare -f patch); \
  patch n.md '$FAKE_TG_TOKEN' | python3 '$SCAN' >/dev/null; [ \$? = 3 ]"
expect "matched value never printed" bash -c "! printf '%s' '$out' | grep -q xxxx"
out="$(patch a/b.md "$FAKE_ANT_KEY" | python3 "$SCAN" || true)"
expect "anthropic key flagged" test "$out" = a/b.md
out="$(printf 'diff --git a/srv.pem b/srv.pem\nBinary files differ\n' | python3 "$SCAN" || true)"
expect "key file flagged by name even without text" test "$out" = srv.pem
out="$(printf 'diff --git "a/my dir/secrets/x" "b/my dir/secrets/x"\n' | python3 "$SCAN" || true)"
expect "quoted path under secrets/ flagged" test "$out" = "my dir/secrets/x"
envx=".e""nv.example"
expect "example env file allowed" bash -c "$(declare -f patch); patch '$envx' A=1 | python3 '$SCAN'"
out="$(printf 'diff --git a/x b/x\n+++ /dev/null\n-%s\n' "$FAKE_TG_TOKEN" | python3 "$SCAN" || true)"
expect "removed lines are not hits" test -z "$out"
out="$(printf 'diff --git a/n.md b/n.md\n--- a/n.md\n+++ b/n.md\n@@ -0,0 +1 @@\n+++ %s\n' \
  "$FAKE_TG_TOKEN" | python3 "$SCAN" || true)"
expect "content line starting with ++ is still scanned" test "$out" = n.md
out="$(patch o.md "sk-""proj-$(printf 'z%.0s' $(seq 1 30))" | python3 "$SCAN" || true)"
expect "openai project key flagged" test "$out" = o.md

# setup CASE: agent tree in $WORK/CASE with the real scripts; sets $C and $H (agent home).
setup() {
  C="$WORK/$1"; H="$C/home"
  mkdir -p "$C/bin" "$C/fakebin" "$C/logs" "$C/secrets" "$C/gh" "$H/.claude/core"
  cp "$KIT/server/bin/snapshot.sh" "$KIT/server/bin/backup-github.sh" \
     "$KIT/server/bin/secret-scan.py" "$KIT/server/bin/lib.sh" "$C/bin/"
  printf '#!/bin/sh\necho "$2" >> "%s/alerts"\n' "$C" > "$C/bin/notify-owner.sh"
  cat > "$C/fakebin/gh" <<EOF
#!/usr/bin/env bash
# fake gh: one account "tester"; repo state in $C/gh/<name> holds "true"/"false"
case "\$1 \$2" in
  "auth status"|"auth setup-git") exit 0 ;;
  "api user") echo tester ;;
  "repo view") n="\${3#tester/}"; [ -f "$C/gh/\$n" ] || exit 1; cat "$C/gh/\$n" ;;
  "repo create") n="\${3#tester/}"; echo true > "$C/gh/\$n"
                 git init -q --bare "$C/remote/tester/\$n.git" ;;
  *) echo "fake gh: \$*" >&2; exit 9 ;;
esac
EOF
  chmod +x "$C/bin"/*.sh "$C/fakebin/gh"
  printf '[url "file://%s/remote/"]\n\tinsteadOf = https://github.com/\n' "$C" > "$C/gitconfig"
  cat > "$C/agent.conf" <<EOF
AGENT_NAME="t"
AGENT_HOME="$H"
AGENT_WS="$H/.claude"
LOG_DIR="$C/logs"
SECRETS_DIR="$C/secrets"
EOF
  echo "memory" > "$H/.claude/core/notes.md"
  : > "$C/alerts"
}
run() {
  TG_AGENT_CONF="$C/agent.conf" GIT_CONFIG_GLOBAL="$C/gitconfig" HOME="$C" \
    PATH="$C/fakebin:$PATH" bash "$C/bin/$@"
}
fails() { ! run "$@"; }
local_tip() { git -C "$H" rev-parse refs/heads/auto-snapshots; }
remote_tip() { git -C "$C/remote/tester/t-agent-backup.git" rev-parse refs/heads/auto-snapshots; }
remote_conf() { grep -c '^SNAPSHOT_REMOTE=' "$C/agent.conf" || true; }

echo "-- no remote: local snapshot only"
setup local; run snapshot.sh
expect "local snapshot made" local_tip
expect "no push attempted" bash -c "! grep -q pushed '$C/logs/snapshot.log'"

echo "-- setup creates a private repo and pushes"
setup fresh; run backup-github.sh setup > "$C/out" 2>&1 || bad "setup failed: $(cat "$C/out")"
expect "repo created private" grep -qx true "$C/gh/t-agent-backup"
expect "agent.conf points at the repo" grep -qx \
  'SNAPSHOT_REMOTE="https://github.com/tester/t-agent-backup.git"' "$C/agent.conf"
expect "remote has the local snapshot" test "$(remote_tip)" = "$(local_tip)"
echo "more" >> "$H/.claude/core/notes.md"; run snapshot.sh
expect "next hourly snapshot pushed" test "$(remote_tip)" = "$(local_tip)"
tip="$(local_tip)"; run snapshot.sh
expect "no change: no new commit, push still runs" bash -c \
  "[ '$(local_tip)' = '$tip' ] && tail -n 1 '$C/logs/snapshot.log' | grep -q pushed"
expect "status shows the remote" bash -c \
  "TG_AGENT_CONF='$C/agent.conf' HOME='$C' PATH='$C/fakebin:$PATH' \
   bash '$C/bin/backup-github.sh' status | grep -q 'tester/t-agent-backup'"

echo "-- a secret in a new file blocks the snapshot"
echo "bot $FAKE_TG_TOKEN" > "$H/.claude/core/leak.md"
tip="$(local_tip)"
expect "snapshot.sh exits non-zero" fails snapshot.sh
expect "no commit with the secret" test "$(local_tip)" = "$tip"
expect "remote unchanged" test "$(remote_tip)" = "$tip"
expect "owner alerted with the path" grep -q 'core/leak.md' "$C/alerts"
expect "alert and log carry no token" bash -c \
  "! grep -rq xxxx '$C/alerts' '$C/logs'"
rm "$H/.claude/core/leak.md"; echo "fixed" >> "$H/.claude/core/notes.md"; run snapshot.sh
expect "after removal the backup goes on" test "$(remote_tip)" = "$(local_tip)"

echo "-- an existing public repo is refused"
setup public; echo false > "$C/gh/t-agent-backup"
expect "setup refuses" fails backup-github.sh setup
expect "agent.conf untouched" test "$(remote_conf)" = 0

echo "-- a secret in the old local history"
setup history; echo "key $FAKE_ANT_KEY" > "$H/.claude/core/old.md"; run snapshot.sh
rm "$H/.claude/core/old.md"; run snapshot.sh
expect "plain setup refuses" fails backup-github.sh setup
expect "nothing configured" test "$(remote_conf)" = 0
run backup-github.sh setup --fresh > "$C/out" 2>&1 || bad "setup --fresh: $(cat "$C/out")"
expect "old history kept locally" bash -c \
  "git -C '$H' for-each-ref --format='%(refname)' | grep -q auto-snapshots-old-"
expect "pushed history is clean" bash -c "git -C '$C/remote/tester/t-agent-backup.git' \
  log -p -U0 --format= auto-snapshots | python3 '$SCAN'"
run backup-github.sh off >/dev/null
expect "off removes the remote" test "$(remote_conf)" = 0

echo "-- a token inside a binary file"
setup binary; run backup-github.sh setup >/dev/null 2>&1 || bad "setup (binary case)"
tip="$(local_tip)"
printf 'SQLite\0\0%s\0' "$FAKE_TG_TOKEN" > "$H/.claude/core/store.db"
expect "binary file with a token blocks the snapshot" fails snapshot.sh
expect "binary: remote unchanged" test "$(remote_tip)" = "$tip"

echo "-- upgrade: remote already set, old local history holds a secret"
setup upgrade; echo "key $FAKE_ANT_KEY" > "$H/.claude/core/old.md"; run snapshot.sh
rm "$H/.claude/core/old.md"; run snapshot.sh
echo true > "$C/gh/t-agent-backup"; git init -q --bare "$C/remote/tester/t-agent-backup.git"
echo 'SNAPSHOT_REMOTE="https://github.com/tester/t-agent-backup.git"' >> "$C/agent.conf"
expect "push refused" fails snapshot.sh
expect "nothing reached the remote" bash -c "! git -C '$C/remote/tester/t-agent-backup.git' \
  rev-parse --verify -q refs/heads/auto-snapshots"
expect "owner told to run setup --fresh" grep -q 'setup --fresh' "$C/alerts"

echo "-- the repo turns public later"
setup turned; run backup-github.sh setup >/dev/null 2>&1 || bad "setup (turned case)"
tip="$(local_tip)"; echo false > "$C/gh/t-agent-backup"
echo "new" >> "$H/.claude/core/notes.md"
expect "push refused while public" fails snapshot.sh
expect "public: remote unchanged" test "$(remote_tip)" = "$tip"
expect "public: owner alerted" grep -q 'not private' "$C/alerts"

echo "-- a scanner that cannot run is never treated as clean"
setup broken; echo 'raise RuntimeError("scanner crashed")' > "$C/bin/secret-scan.py"
expect "setup fails" fails backup-github.sh setup
expect "broken scanner: nothing configured" test "$(remote_conf)" = 0
expect "broken scanner: nothing pushed" test ! -e "$C/remote/tester/t-agent-backup.git/refs/heads/auto-snapshots"

echo "-- a failing re-run of setup keeps the working backup"
setup rerun; run backup-github.sh setup >/dev/null 2>&1 || bad "setup (rerun case)"
echo 'raise RuntimeError("scanner crashed")' > "$C/bin/secret-scan.py"
expect "re-run fails" fails backup-github.sh setup
expect "remote still configured" test "$(remote_conf)" = 1

echo "-- the repo already holds another snapshot history"
setup other; echo true > "$C/gh/t-agent-backup"
git init -q --bare "$C/remote/tester/t-agent-backup.git"
git -C "$C" init -q other-src && git -C "$C/other-src" -c user.name=t -c user.email=t@t.invalid commit -q --allow-empty -m x \
  && git -C "$C/other-src" push -q "$C/remote/tester/t-agent-backup.git" HEAD:refs/heads/auto-snapshots
other="$(remote_tip)"
expect "setup refuses a different history" fails backup-github.sh setup
expect "other history: nothing configured" test "$(remote_conf)" = 0
expect "other history: remote untouched" test "$(remote_tip)" = "$other"

echo "-- a failing first push leaves agent.conf as it was"
setup reject; echo true > "$C/gh/t-agent-backup"
git init -q --bare "$C/remote/tester/t-agent-backup.git"
printf '#!/bin/sh\nexit 1\n' > "$C/remote/tester/t-agent-backup.git/hooks/pre-receive"
chmod +x "$C/remote/tester/t-agent-backup.git/hooks/pre-receive"
expect "setup fails" fails backup-github.sh setup
expect "rejected push: nothing configured" test "$(remote_conf)" = 0
expect "rejected push: owner alerted" grep -q 'push to GitHub is failing' "$C/alerts"

[ "$fail" = 0 ] && echo "backup-github tests passed"
exit "$fail"
