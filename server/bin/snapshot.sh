#!/usr/bin/env bash
# Hourly snapshot of the agent workspace into a local git repository.
#
# The workspace (<AGENT_HOME>) gets its own repo on first run. Each snapshot is
# a commit on the `auto-snapshots` branch built from a private index, so HEAD,
# the working tree and any branch a human uses are never touched. Skips when the
# tree did not change. Off-host copy is opt-in: backup-github.sh setup creates a
# private GitHub repo and sets SNAPSHOT_REMOTE in agent.conf; the branch is then
# pushed there every run (also when nothing changed, so a failed push is retried).
# With a remote set, each new snapshot is checked by secret-scan.py first: a
# likely token or key file blocks the snapshot, and the owner gets one alert.
# Before each push every snapshot not yet checked (since refs/snapshot-meta/scanned)
# is scanned too, the GitHub repo must still be private, and the checked commit is
# pushed by sha. A scan that cannot run counts as a block, never as clean. Runs are
# serialized with flock.
#
# Excluded (see the .gitignore written below): the built plugin and its
# node_modules, logs, runtime state, backups. Secrets live outside AGENT_HOME.
# Also left out on every run: video, model weights and any file over
# SNAPSHOT_MAX_FILE_MB (agent.conf, default 50, 0 = no limit).
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"
load_agent_conf
# backup-github.sh setup takes one local-only snapshot before it writes the remote.
[ "${SNAPSHOT_LOCAL_ONLY:-0}" != 1 ] || SNAPSHOT_REMOTE=""

REPO="${AGENT_HOME:?AGENT_HOME unset}"
BRANCH="${SNAPSHOT_BRANCH:-auto-snapshots}"
LOG_FILE="$LOG_DIR/snapshot.log"
mkdir -p "$LOG_DIR"
log() { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] $*" >> "$LOG_FILE"; }
alert() {
  NOTIFY_THROTTLE_S="${SNAPSHOT_ALERT_THROTTLE_S:-86400}" bash "$HERE/notify-owner.sh" \
    snapshot "$1" || true
}

# One run at a time: cron and "backup-github.sh now" must not race on the branch.
exec 9>"$LOG_DIR/snapshot.lock"
flock -w 600 9 || { log "fail: another snapshot run holds the lock"; exit 1; }

cd "$REPO"
if [ ! -d .git ]; then
  git init -q
  git config user.name "${AGENT_NAME:-agent} snapshot"
  git config user.email "snapshot@localhost"
  log "initialized local snapshot repo in $REPO"
fi
if [ ! -f .gitignore ]; then
  cat > .gitignore <<'EOF'
.claude/dashi-plugin/
node_modules/
.claude/logs/
.claude/state/
.claude/backups/
*.log
.env
.env.*
*.key
*.pem
secrets/
EOF
fi

WORK_DIR="$(mktemp -d)"
trap 'find "$WORK_DIR" -mindepth 0 -delete 2>/dev/null || true' EXIT
export GIT_INDEX_FILE="$WORK_DIR/index"

# Video, model weights and files over SNAPSHOT_MAX_FILE_MB (default 50, 0 = no limit)
# stay out: they barely compress and are kept elsewhere, and one camera dump once grew
# a snapshot history to 20 GB and filled the disk. A per-run exclude file applies this
# also to workspaces whose .gitignore predates the rule; the files themselves stay put.
SKIP_FILE="$WORK_DIR/exclude"
# core.excludesFile below replaces the user's global excludes: carry them over.
GLOBAL_EXCLUDES="$(git config --path --get core.excludesFile 2>/dev/null \
  || echo "${XDG_CONFIG_HOME:-$HOME/.config}/git/ignore")"
if [ -f "$GLOBAL_EXCLUDES" ]; then cat "$GLOBAL_EXCLUDES" > "$SKIP_FILE"; else : > "$SKIP_FILE"; fi
cat >> "$SKIP_FILE" <<'EOF'
*.[mM][pP]4
*.[mM][oO][vV]
*.[mM][kK][vV]
*.[aA][vV][iI]
*.[wW][eE][bB][mM]
*.[mM]4[vV]
*.pt
*.pth
*.onnx
*.safetensors
*.ckpt
EOF
MAX_MB="${SNAPSHOT_MAX_FILE_MB:-50}"
case "$MAX_MB" in ''|*[!0-9]*) MAX_MB=50 ;; esac
MAX_MB=$((10#$MAX_MB))
if [ "$MAX_MB" -gt 0 ]; then
  BIG_N=0
  BIG_FIRST=""
  # A name with a newline cannot be written as one ignore line; such a file stays in.
  # An unreadable directory must not stop the snapshot, hence the error swallow.
  while IFS= read -r -d '' f; do
    case "$f" in *$'\n'*) continue ;; esac
    # Anchored path, with glob characters, '#', '!' and spaces escaped for gitignore.
    printf '%s\n' "${f#.}" | sed 's/[][*?\\#! ]/\\&/g' >> "$SKIP_FILE"
    BIG_N=$((BIG_N + 1))
    [ -n "$BIG_FIRST" ] || BIG_FIRST="${f#./}"
  done < <(find . -path ./.git -prune -o -type f -size +"$((MAX_MB * 1024))"k -print0 2>/dev/null || true)
  [ "$BIG_N" = 0 ] || log "skipped $BIG_N file(s) over $MAX_MB MB, e.g. $BIG_FIRST"
fi

git -c core.excludesFile="$SKIP_FILE" add -A
TREE="$(git write-tree)"

PARENT_ARGS=()
CHANGED=1
if PARENT="$(git rev-parse --verify --quiet "refs/heads/$BRANCH")"; then
  [ "$TREE" != "$(git rev-parse "$PARENT^{tree}")" ] || CHANGED=0
  PARENT_ARGS=(-p "$PARENT")
fi

if [ "$CHANGED" = 0 ] && [ -z "${SNAPSHOT_REMOTE:-}" ]; then
  log "no change, skip"
  exit 0
fi

if [ "$CHANGED" = 1 ] && [ -n "${SNAPSHOT_REMOTE:-}" ]; then
  # Checked before it is committed, so the local history stays clean too and removing
  # the file is enough to go on. Paths only in the log and the alert, never values.
  BASE="${PARENT:-$(git hash-object -t tree /dev/null)}"
  rc=0
  HITS="$(scan_git_patch diff "${SCAN_PATCH_FLAGS[@]}" "$BASE" "$TREE")" || rc=$?
  if [ "$rc" = 2 ]; then log "fail: secret scan did not run"; exit 1; fi
  if [ "$rc" = 1 ]; then
    HITS="$(printf '%s' "$HITS" | head -n 5 | tr '\n' ' ')"
    log "blocked: possible secret in: $HITS"
    alert "Backup paused: possible secret in $HITS. Move it to the secrets folder or add it \
to $REPO/.gitignore; the next hourly run goes on by itself."
    exit 1
  fi
fi

if [ "$CHANGED" = 1 ]; then
  COMMIT="$(echo "auto-snapshot $(date -u +%Y-%m-%dT%H:%M:%SZ)" \
              | git commit-tree "$TREE" "${PARENT_ARGS[@]}")"
  git update-ref "refs/heads/$BRANCH" "$COMMIT" "${PARENT:-}"
  log "ok: snapshot $COMMIT"

# commit-tree is plumbing and never triggers auto-gc, so loose objects pile up
# forever. Pack them once a week.
GC_STAMP=".git/snapshot-last-gc"
GC_INTERVAL_S=$((7 * 24 * 3600))
NOW="$(date +%s)"
LAST_GC="$(cat "$GC_STAMP" 2>/dev/null || echo 0)"
case "$LAST_GC" in ''|*[!0-9]*) LAST_GC=0 ;; esac
if [ $((NOW - LAST_GC)) -ge "$GC_INTERVAL_S" ]; then
  if (unset GIT_INDEX_FILE; git gc --quiet) 2>>"$LOG_FILE"; then
    echo "$NOW" > "$GC_STAMP"
    log "gc: packed"
  else
    log "fail: git gc"
  fi
fi
else
  log "no change"
fi

[ -n "${SNAPSHOT_REMOTE:-}" ] || exit 0

# Everything not yet checked goes through the scan before the push: snapshots taken
# before the backup was switched on, or while it was off. SCANNED marks the newest
# commit whose whole history passed.
TIP="$(git rev-parse "refs/heads/$BRANCH")"
SCANNED_REF="refs/snapshot-meta/scanned"
SCANNED="$(git rev-parse --verify --quiet "$SCANNED_REF" || true)"
if [ "$SCANNED" != "$TIP" ]; then
  RANGE="$TIP"
  if [ -n "$SCANNED" ] && git merge-base --is-ancestor "$SCANNED" "$TIP" 2>/dev/null; then
    RANGE="$SCANNED..$TIP"
  fi
  rc=0
  HITS="$(scan_git_patch log -p "${SCAN_PATCH_FLAGS[@]}" --format= "$RANGE")" || rc=$?
  if [ "$rc" = 2 ]; then log "fail: secret scan of the history did not run"; exit 1; fi
  if [ "$rc" = 1 ]; then
    HITS="$(printf '%s' "$HITS" | head -n 5 | tr '\n' ' ')"
    log "blocked: older snapshots hold a possible secret in: $HITS"
    alert "Backup paused: older local snapshots hold a possible secret in $HITS. Run \
$HERE/backup-github.sh setup --fresh to start a clean history."
    exit 1
  fi
  git update-ref "$SCANNED_REF" "$TIP"
fi

# A GitHub repo must still be private at every push, not only at setup.
if SLUG="$(github_slug "$SNAPSHOT_REMOTE")"; then
  if ! PRIVATE="$(github_private "$SLUG")"; then
    log "fail: could not check that $SLUG is private; not pushed"
    alert "Backup paused: could not check that GitHub repo $SLUG is private. Check the GitHub \
login: agent-login github"
    exit 1
  fi
  if [ "$PRIVATE" != true ]; then
    log "blocked: $SLUG is not private"
    alert "Backup paused: GitHub repo $SLUG is not private. Make it private again on github.com."
    exit 1
  fi
fi

# Push the commit that was checked, not whatever the branch points at by now.
if git push --quiet "$SNAPSHOT_REMOTE" "$TIP:refs/heads/$BRANCH" 2>>"$LOG_FILE"; then
  log "pushed to remote"
else
  log "fail: push to remote"
  alert "Backup push to GitHub is failing. Details: backup-github.sh status and $LOG_FILE"
  exit 1
fi
