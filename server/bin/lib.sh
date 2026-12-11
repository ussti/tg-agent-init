# shellcheck shell=bash
# Shared helpers for the tg-agent server scripts. Source, do not execute.
#
# Every script finds the agent through one non-secret file, agent.conf,
# written by install-server.sh into the agent workspace (<AGENT_HOME>/.claude).
# Scripts are installed into <AGENT_HOME>/.claude/bin, so the default is the
# parent of this directory; TG_AGENT_CONF overrides it (tests, cron, systemd).
# Secrets never live in agent.conf — only in files under $SECRETS_DIR.

TG_AGENT_BIN="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# load_agent_conf: export every key of agent.conf into the environment.
load_agent_conf() {
  local conf="${TG_AGENT_CONF:-$TG_AGENT_BIN/../agent.conf}"
  if [ ! -f "$conf" ]; then
    echo "[tg-agent] FATAL: agent.conf not found at $conf" >&2
    return 1
  fi
  set -a
  # shellcheck disable=SC1090
  . "$conf"
  set +a
  export TG_AGENT_CONF="$conf"
}

# conf_value FILE KEY: print the value of KEY=... from a KEY=VALUE file without
# sourcing it (secrets files are read, never executed). Strips one layer of
# surrounding quotes. Prints nothing when the file or key is missing.
conf_value() {
  local file="$1" key="$2" line
  [ -r "$file" ] || return 0
  line="$(grep -m1 -E "^${key}=" "$file" 2>/dev/null || true)"
  line="${line#*=}"
  line="${line%\"}"; line="${line#\"}"
  line="${line%\'}"; line="${line#\'}"
  printf '%s' "$line"
}

# channel_conf / auth_conf: paths of the two secret files for this agent.
channel_conf() { printf '%s/channel.conf' "${SECRETS_DIR:?SECRETS_DIR unset}"; }
auth_conf()    { printf '%s/claude-auth.conf' "${SECRETS_DIR:?SECRETS_DIR unset}"; }
# keys_conf: optional skill keys written by agent-keys (may not exist).
keys_conf()    { printf '%s/keys.env' "${SECRETS_DIR:?SECRETS_DIR unset}"; }

# scan_git_patch GIT_ARGS...: run `git GIT_ARGS` (a patch: diff or log -p) through
# secret-scan.py; prints the paths with a likely secret, never the values. Returns 0 when
# clean, 1 on hits, 2 when git or the scanner itself failed (callers treat 2 as "not
# checked", never as clean). Run from inside the snapshot repo.
scan_git_patch() {
  local tmp rc=0
  tmp="$(mktemp "${TMPDIR:-/tmp}/snapscan.XXXXXX")" || return 2
  if ! git "$@" > "$tmp"; then rm -f "$tmp"; return 2; fi
  python3 "$TG_AGENT_BIN/secret-scan.py" < "$tmp" || rc=$?
  rm -f "$tmp"
  # secret-scan.py exits 3 on hits; 1 there is a Python crash, so it maps to 2 here.
  case "$rc" in 0) return 0 ;; 3) return 1 ;; *) return 2 ;; esac
}

# Patch flags for the scan: -a shows "binary" files as text so tokens in them are seen.
SCAN_PATCH_FLAGS=(-a -U0 --no-color --no-ext-diff --no-renames)

# github_slug URL: print OWNER/NAME for an https://github.com/OWNER/NAME[.git] URL;
# returns 1 for any other remote.
github_slug() {
  local rest="${1#https://github.com/}"
  [ "$rest" != "$1" ] || return 1
  rest="${rest%.git}"
  [[ "$rest" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 1
  printf '%s' "$rest"
}

# github_private SLUG: print true/false from GitHub; returns 1 when it could not be
# checked (no gh, no login, no network).
github_private() {
  local gh
  gh="$(PATH="$PATH:$HOME/.local/bin" command -v gh)" || return 1
  "$gh" repo view "$1" --json isPrivate --jq .isPrivate 2>/dev/null
}

# agent_runtime: the harness this agent runs on, from RUNTIME in agent.conf.
# Missing means claude (every install before the Codex option). Anything else
# than claude|codex is an error, so a typo never silently picks a harness.
agent_runtime() {
  local rt="${RUNTIME:-claude}"
  case "$rt" in
    claude|codex) printf '%s' "$rt" ;;
    *) echo "[tg-agent] FATAL: unknown RUNTIME '$rt' in agent.conf (claude|codex)" >&2; return 1 ;;
  esac
}

# codex_home: per-agent CODEX_HOME (config, login, sessions). Never ~/.codex,
# so two agents of one user do not share threads or logins.
codex_home() { printf '%s' "${CODEX_HOME:-${AGENT_WS:?AGENT_WS unset}/codex-home}"; }

# codex_thread_file: where the SessionStart hook records the live thread id.
codex_thread_file() { printf '%s/state/codex-thread' "${AGENT_WS:?AGENT_WS unset}"; }
