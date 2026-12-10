#!/usr/bin/env bash
# Off-host backup of the agent: the hourly snapshot branch goes to a private GitHub repo.
#
#   backup-github.sh setup [--fresh] [REPO]   create (or reuse) a private repo, check the
#                                             local snapshot history for secrets, write
#                                             SNAPSHOT_REMOTE into agent.conf, push now
#   backup-github.sh status                   remote, last snapshot, last push result
#   backup-github.sh now                      take a snapshot and push it right away
#   backup-github.sh off                      stop pushing (remote repo is kept)
#
# Needs a GitHub login first: agent-login github. REPO defaults to
# <AGENT_NAME>-agent-backup under the logged-in account. A repo that exists and is
# not private is refused. --fresh: when the old local history holds a secret, keep it
# under auto-snapshots-old-<date> (never pushed) and start a clean branch.
# Secrets never enter agent.conf: the remote is a plain https URL, git gets the
# GitHub login through gh's credential helper.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"
load_agent_conf

BRANCH="${SNAPSHOT_BRANCH:-auto-snapshots}"
CONF="$TG_AGENT_CONF"
LOG_FILE="${LOG_DIR:?LOG_DIR unset}/snapshot.log"
REPO_NAME_RE='^[A-Za-z0-9._-]{1,100}$'
export PATH="$HOME/.local/bin:$PATH"

die() { echo "backup-github: $*" >&2; exit 1; }
say() { echo "backup-github: $*"; }

need_gh() {
  GH="$(command -v gh || true)"
  [ -n "$GH" ] || die "gh (GitHub CLI) not found. Install it, then: agent-login github"
  "$GH" auth status >/dev/null 2>&1 || die "not logged in to GitHub. First: agent-login github"
}

# set_conf_remote VALUE: replace the SNAPSHOT_REMOTE line of agent.conf (empty VALUE
# removes it). Written through a temp copy, so a crash leaves the old file whole.
set_conf_remote() {
  local tmp="$CONF.tmp.$$"
  cp -p "$CONF" "$tmp"
  grep -v '^SNAPSHOT_REMOTE=' "$CONF" > "$tmp" || true
  [ -z "$1" ] || printf 'SNAPSHOT_REMOTE="%s"\n' "$1" >> "$tmp"
  mv "$tmp" "$CONF"
}

# history_hits: paths in the local snapshot history that look like secrets. Dies when
# the scan could not run: an unchecked history is never treated as clean.
history_hits() {
  local rc=0
  git -C "$AGENT_HOME" rev-parse --verify --quiet "refs/heads/$BRANCH" >/dev/null || return 0
  (cd "$AGENT_HOME" && scan_git_patch log -p "${SCAN_PATCH_FLAGS[@]}" --format= \
     "refs/heads/$BRANCH") || rc=$?
  [ "$rc" != 2 ] || die "the secret scan of the snapshot history failed; nothing changed"
}

cmd_setup() {
  local fresh=0 name=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --fresh) fresh=1 ;;
      -*) die "unknown option $1" ;;
      *) name="$1" ;;
    esac
    shift
  done
  name="${name:-${AGENT_NAME:?AGENT_NAME unset}-agent-backup}"
  [[ "$name" =~ $REPO_NAME_RE ]] || die "bad repo name: $name"
  need_gh

  local user full private
  user="$("$GH" api user --jq .login)" || die "could not read the GitHub account"
  full="$user/$name"
  if private="$("$GH" repo view "$full" --json isPrivate --jq .isPrivate 2>/dev/null)"; then
    say "repo $full exists, reusing it"
  else
    "$GH" repo create "$full" --private \
      --description "Hourly backup of the ${AGENT_NAME:-agent} agent" >/dev/null \
      || die "could not create $full"
    say "created private repo $full"
    private="$("$GH" repo view "$full" --json isPrivate --jq .isPrivate)"
  fi
  [ "$private" = true ] || die "$full is not private. Make it private on github.com or pick another name"
  "$GH" auth setup-git >/dev/null || die "gh auth setup-git failed"

  # A local-only snapshot first: the repo then exists and the whole history is checked
  # before agent.conf changes. A backup that is already on stays on if this fails.
  SNAPSHOT_LOCAL_ONLY=1 bash "$HERE/snapshot.sh" || die "local snapshot failed; see $LOG_FILE"

  local hits
  hits="$(history_hits)"
  if [ -n "$hits" ] && [ "$fresh" = 1 ]; then
    local old
    old="$BRANCH-old-$(date -u +%Y%m%d%H%M%S)"
    git -C "$AGENT_HOME" branch -m "$BRANCH" "$old"
    say "old snapshot history kept locally as $old (never pushed)"
    SNAPSHOT_LOCAL_ONLY=1 bash "$HERE/snapshot.sh" || die "local snapshot failed; see $LOG_FILE"
    hits="$(history_hits)"
  fi
  if [ -n "$hits" ]; then
    echo "backup-github: possible secrets in the snapshot history:" >&2
    printf '%s\n' "$hits" | sed 's/^/  /' >&2
    if [ "$fresh" = 1 ]; then
      die "they are in the current files: move them to $SECRETS_DIR or add them to" \
          "$AGENT_HOME/.gitignore, then run: backup-github.sh setup --fresh"
    fi
    die "nothing pushed. Move them to $SECRETS_DIR or add them to $AGENT_HOME/.gitignore," \
        "then run: backup-github.sh setup --fresh"
  fi

  # The repo may already hold snapshots: fine when they are ours (a re-run), refused when
  # they are another history (an older --fresh, another agent): no force pushes here.
  local url="https://github.com/$full.git" remote_tip
  remote_tip="$(git -C "$AGENT_HOME" ls-remote "$url" "refs/heads/$BRANCH")" \
    || die "could not reach $full"
  remote_tip="${remote_tip%%[[:space:]]*}"
  if [ -n "$remote_tip" ] && ! git -C "$AGENT_HOME" merge-base --is-ancestor \
       "$remote_tip" "refs/heads/$BRANCH" 2>/dev/null; then
    die "$full already holds a different snapshot history. Use a new repo:" \
        "backup-github.sh setup $([ "$fresh" = 1 ] && echo '--fresh ')$name-2"
  fi

  # agent.conf changes only now; a failed first push puts the old value back.
  local prev
  prev="$(conf_value "$CONF" SNAPSHOT_REMOTE)"
  set_conf_remote "$url"
  if ! bash "$HERE/snapshot.sh"; then
    set_conf_remote "$prev"
    die "first push failed, backup settings left as they were; see $LOG_FILE"
  fi
  say "done: the agent is backed up to https://github.com/$full every hour"
}

cmd_status() {
  local remote last
  remote="$(conf_value "$CONF" SNAPSHOT_REMOTE)"
  echo "remote:   ${remote:-off}"
  last="$(git -C "$AGENT_HOME" log -1 --format=%cI "refs/heads/$BRANCH" 2>/dev/null || true)"
  echo "snapshot: ${last:-none yet}"
  last="$(grep -E '\] (pushed|fail|blocked)' "$LOG_FILE" 2>/dev/null | tail -n 1 || true)"
  echo "push:     ${last:-none yet}"
}

cmd_now() {
  [ -n "$(conf_value "$CONF" SNAPSHOT_REMOTE)" ] || die "backup is off. First: backup-github.sh setup"
  bash "$HERE/snapshot.sh" || die "failed; see $LOG_FILE"
  say "ok: $(tail -n 1 "$LOG_FILE")"
}

case "${1:-}" in
  setup) shift; cmd_setup "$@" ;;
  status) cmd_status ;;
  now) cmd_now ;;
  off) set_conf_remote ""; say "off: snapshots stay local; the GitHub repo is kept" ;;
  *) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
