#!/usr/bin/env bash
# install-server.sh -- stand up one Telegram agent on a Linux server.
#
# Result: <BASE_DIR>/<name>/.claude holds the agent (identity + 4-layer memory
# from core/, the server scripts, the patched dashi plugin); secrets go to
# ~/.config/tg-agent/<name>/ (mode 600, outside the workspace); two systemd
# units keep the agent and its rate-limit watchdog alive; cron runs memory
# maintenance, auth checks, snapshots, media cleanup and a weekly review.
# Ends with a live test: the agent must send the owner a message.
#
# Interactive by default. For unattended runs set TG_AGENT_NONINTERACTIVE=1 and
# pass every answer as an env var (names in the prompts below; the bot token as
# TG_AGENT_BOT_TOKEN). Settings a first-time owner never needs to change are not
# asked; override them with env vars: AGENT_MODEL, PRIMARY_MODEL, BASE_DIR,
# WEBHOOK_PORT (default: first free port from 8089), TG_AGENT_CLAUDE_OAUTH (a
# 'claude setup-token' token instead of the interactive login).
# Flags: --no-systemd, --no-cron, --no-live-test.
# Re-running with an existing agent name moves the old workspace and secrets
# aside (*.bak_<timestamp>); nothing is deleted.
# A second agent: when another agent already lives in BASE_DIR, one question
# takes the owner's name, address, Telegram ID, timezone, languages and skill
# keys from it (TG_AGENT_FROM_AGENT=<name> does it unattended, =none never), and
# logins this Linux user already has are not offered again.
set -euo pipefail

KIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly KIT_DIR
readonly LIVE_TEST_TIMEOUT_S=240
readonly PORT_WAIT_S=90
readonly NODE_MAJOR_MIN=24  # agent-browser engines
readonly DEFAULT_WEBHOOK_PORT=8089
readonly MAX_PORT=65535

DO_SYSTEMD=1
DO_CRON=1
DO_LIVE_TEST=1
for arg in "$@"; do
  case "$arg" in
    --no-systemd) DO_SYSTEMD=0 ;;
    --no-cron) DO_CRON=0 ;;
    --no-live-test) DO_LIVE_TEST=0 ;;
    -h|--help) sed -n '2,23p' "$0"; exit 0 ;;
    *) echo "unknown flag: $arg" >&2; exit 2 ;;
  esac
done

say() { echo "[install] $*"; }
die() { echo "[install] ERROR: $*" >&2; exit 1; }
NONINTERACTIVE="${TG_AGENT_NONINTERACTIVE:-0}"

# Validators: print the problem and fail, stay silent on a good value.
# Values go into KEY="value" files read by bash and systemd: no expansion chars.
plain_problem() {
  case "$1" in
    *'"'*|*'$'*|*'`'*|*'\'*) echo "must not contain \" \$ \` or \\"; return 1 ;;
  esac
}
check_plain() {
  local err
  err="$(plain_problem "$2")" || die "$1 $err"
}
valid_plain() { local err; err="$(plain_problem "$1")" || { echo "the answer $err"; return 1; }; }
valid_agent_name() {
  [[ "$1" =~ ^[a-z][a-z0-9-]{1,30}$ ]] \
    || { echo "agent name: lowercase letters, digits, dash; 2-31 chars"; return 1; }
}
valid_owner_id() {
  [[ "$1" =~ ^[1-9][0-9]{4,14}$ ]] || { echo "owner ID must be a positive number"; return 1; }
}
valid_timezone() {
  [ -f "/usr/share/zoneinfo/$1" ] || { echo "unknown timezone: $1"; return 1; }
}

# ask VAR "prompt" "default" [validator]: env var wins, then the prompt, then the default.
# A typed answer the validator rejects is asked again, so a typo never restarts the
# installer; a bad env value or a closed input stops it.
ask() {
  local var="$1" prompt="$2" def="$3" valid="${4:-}" val="${!1:-}" typed=0 err
  while :; do
    if [ -z "${!var:-}" ] && [ "$NONINTERACTIVE" != "1" ]; then
      typed=1
      read -r -p "$prompt [$def]: " val || typed=0
    fi
    val="${val:-$def}"
    if [ -z "$valid" ] || err="$("$valid" "$val")"; then
      printf -v "$var" '%s' "$val"
      return 0
    fi
    [ "$typed" = 1 ] || die "$err"
    echo "[install] $err -- type it again"
    val=""
  done
}

# ---------------------------------------------------------------- preflight
say "preflight"
missing=()
for cmd in bun tmux jq claude patch python3 ss curl node npm git crontab openssl; do
  command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
done
[ "${#missing[@]}" -eq 0 ] \
  || die "missing commands: ${missing[*]} (as root: ./prepare-server.sh $(id -un), see README)"
# agent-browser needs Node.js 24+; Ubuntu's own nodejs package is older.
node_ver="$(node --version 2>/dev/null || true)"
node_major="${node_ver#v}"; node_major="${node_major%%.*}"
[[ "$node_major" =~ ^[0-9]+$ ]] && [ "$node_major" -ge "$NODE_MAJOR_MIN" ] \
  || die "Node.js $NODE_MAJOR_MIN+ required, found ${node_ver:-none} (as root: ./prepare-server.sh $(id -un))"
[ "$(uname -s)" = "Linux" ] || die "Linux only (systemd + ss)"

# ---------------------------------------------------------------- answers
echo "== tg-agent installer =="
ask AGENT_NAME "Agent name (lowercase, used for folders and units)" "assistant" valid_agent_name
BASE_DIR="${BASE_DIR:-$HOME/agents}"

# A second agent on this server: offer the owner answers and the skill keys of an agent
# that is already here, so only the new agent's own answers are asked. Env vars still win;
# a value that cannot be read or fails its check is simply asked as usual.
SIBLING=""
SIBLING_KEYS=""
SIBLING_CHANNEL_CONF=""
# conf_val FILE KEY: value of KEY="value" in a kit-written file, never sourced.
conf_val() { sed -n "s/^$2=\"\(.*\)\"\$/\1/p" "$1" 2>/dev/null | head -1 || true; }
# md_val FILE LABEL: the text after **LABEL:** in USER.md.
md_val() { sed -n "s/^\*\*$2:\*\* *//p" "$1" 2>/dev/null | head -1 || true; }
# take VAR VALUE VALIDATOR: set VAR when it is still unset and VALUE passes.
take() {
  [ -z "${!1:-}" ] && [ -n "$2" ] || return 0
  "$3" "$2" >/dev/null || return 0
  printf -v "$1" '%s' "$2"
}
# TG_AGENT_FROM_AGENT=<name> takes from that agent without asking (also unattended);
# TG_AGENT_FROM_AGENT=none never offers it.
FROM_AGENT="${TG_AGENT_FROM_AGENT:-}"
if [ -n "$FROM_AGENT" ] && [ "$FROM_AGENT" != "none" ]; then
  valid_agent_name "$FROM_AGENT" >/dev/null && [ "$FROM_AGENT" != "$AGENT_NAME" ] \
    && [ -f "$BASE_DIR/$FROM_AGENT/.claude/agent.conf" ] \
    || die "TG_AGENT_FROM_AGENT: no other agent '$FROM_AGENT' in $BASE_DIR"
  SIBLING="$FROM_AGENT"
elif [ -z "$FROM_AGENT" ] && [ "$NONINTERACTIVE" != "1" ]; then
  for conf in "$BASE_DIR"/*/.claude/agent.conf; do
    [ -f "$conf" ] || continue
    name="$(conf_val "$conf" AGENT_NAME)"
    # Skip reinstall leftovers (<name>.bak_<stamp>): the folder must carry the agent's name.
    [ -n "$name" ] && [ "$name" != "$AGENT_NAME" ] && [ "$conf" = "$BASE_DIR/$name/.claude/agent.conf" ] || continue
    read -r -p "Agent '$name' already lives here. Take your name, Telegram ID, timezone, language and skill keys from it? [Y/n] " yn || yn=n
    case "$yn" in [nN]*) ;; *) SIBLING="$name" ;; esac
    break
  done
fi
if [ -n "$SIBLING" ]; then
  conf="$BASE_DIR/$SIBLING/.claude/agent.conf"
  user_md="$BASE_DIR/$SIBLING/.claude/core/USER.md"
  take OPERATOR_NAME "$(conf_val "$conf" OPERATOR_NAME)" valid_plain
  take OPERATOR_ADDRESS "$(md_val "$user_md" 'Address as')" valid_plain
  take OWNER_CHAT_ID "$(conf_val "$conf" OWNER_CHAT_ID)" valid_owner_id
  take TIMEZONE "$(conf_val "$conf" TZ)" valid_timezone
  lang="$(md_val "$user_md" Language)"
  take LANGUAGE "${lang%% to operator*}" valid_plain
  tg_state="$(conf_val "$conf" TELEGRAM_STATE_DIR)"
  [ -z "$tg_state" ] \
    || take VOICE_LANG "$(jq -r '.voice.language // empty' "$tg_state/config.json" 2>/dev/null || true)" valid_plain
  sib_secrets="$(conf_val "$conf" SECRETS_DIR)"
  if [ -n "$sib_secrets" ]; then
    [ ! -f "$sib_secrets/keys.env" ] || SIBLING_KEYS="$sib_secrets/keys.env"
    [ ! -f "$sib_secrets/channel.conf" ] || SIBLING_CHANNEL_CONF="$sib_secrets/channel.conf"
  fi
  say "taken from $SIBLING; the rest of the questions are about the new agent"
fi
ask AGENT_ROLE "Agent role (short)" "Personal assistant" valid_plain
ask ROLE_DESCRIPTION "Role description" "Personal assistant, strategist and coach." valid_plain
ask CHARACTER "Character / tone" "Direct, concrete, no flattery." valid_plain
ask OPERATOR_NAME "Your name" "Owner" valid_plain
ask OPERATOR_ADDRESS "How should the agent address you" "$OPERATOR_NAME" valid_plain
ask OWNER_CHAT_ID "Your Telegram numeric user ID (ask @userinfobot)" "" valid_owner_id
ask TIMEZONE "Timezone (IANA, e.g. Europe/Berlin)" "UTC" valid_timezone
ask LANGUAGE "Language the agent speaks to you" "English" valid_plain
ask VOICE_LANG "Voice transcription language code" "en" valid_plain
# Not asked: defaults fit every first install; env vars override them.
AGENT_MODEL="${AGENT_MODEL:-opus}"
PRIMARY_MODEL="${PRIMARY_MODEL:-Claude Opus}"
if [ -z "${WEBHOOK_PORT:-}" ]; then
  WEBHOOK_PORT="${TG_AGENT_PORT_FROM:-$DEFAULT_WEBHOOK_PORT}"
  while ss -ltnH "sport = :$WEBHOOK_PORT" | grep -q . && [ "$WEBHOOK_PORT" -lt "$MAX_PORT" ]; do
    WEBHOOK_PORT=$((WEBHOOK_PORT + 1))
  done
fi
[[ "$WEBHOOK_PORT" =~ ^[0-9]+$ ]] && [ "$WEBHOOK_PORT" -ge 1024 ] && [ "$WEBHOOK_PORT" -le "$MAX_PORT" ] \
  || die "port must be 1024-65535"
if ss -ltnH "sport = :$WEBHOOK_PORT" | grep -q .; then
  die "port $WEBHOOK_PORT is already in use"
fi
for v in AGENT_ROLE ROLE_DESCRIPTION CHARACTER OPERATOR_NAME OPERATOR_ADDRESS LANGUAGE \
         VOICE_LANG AGENT_MODEL PRIMARY_MODEL BASE_DIR; do
  check_plain "$v" "${!v}"
done

# Env only: the guided install logs in to Claude interactively after the install.
OAUTH="${TG_AGENT_CLAUDE_OAUTH:-}"
check_plain OAUTH "$OAUTH"

# Sets TOKEN_ERR to the problem with BOT_TOKEN (empty when Telegram accepts it) and GETME.
check_bot_token() {
  TOKEN_ERR=""
  if ! [[ "$BOT_TOKEN" =~ ^[0-9]+:[A-Za-z0-9_-]{30,}$ ]]; then
    TOKEN_ERR="bot token format is wrong"
  elif [ "${TG_AGENT_TEST_SKIP_GETME:-0}" = "1" ]; then
    # test-only: no network; trust the id in the token
    GETME="$(jq -n --arg id "${BOT_TOKEN%%:*}" '{ok:true,result:{id:($id|tonumber),username:"test_bot"}}')"
  else
    say "checking the bot token with Telegram (getMe)"
    GETME="$(printf 'url = "https://api.telegram.org/bot%s/getMe"\n' "$BOT_TOKEN" | curl -sS -m 20 -K - || true)"
    [ "$(jq -r '.ok // false' <<<"$GETME" 2>/dev/null)" = "true" ] || TOKEN_ERR="Telegram rejected the token"
  fi
}

# ---------------------------------------------------------------- bot check
# A token pasted wrong is asked again; a bad TG_AGENT_BOT_TOKEN or closed input stops here.
BOT_TOKEN="${TG_AGENT_BOT_TOKEN:-}"
while :; do
  typed=0
  if [ -z "${TG_AGENT_BOT_TOKEN:-}" ] && [ "$NONINTERACTIVE" != "1" ]; then
    typed=1
    read -r -s -p "Bot token from @BotFather (hidden): " BOT_TOKEN || typed=0
    echo
  fi
  check_bot_token
  [ -n "$TOKEN_ERR" ] || break
  [ "$typed" = 1 ] || die "$TOKEN_ERR"
  echo "[install] $TOKEN_ERR -- paste it again"
done
BOT_ID="$(jq -r '.result.id' <<<"$GETME")"
BOT_USERNAME="$(jq -r '.result.username' <<<"$GETME")"
[ "$BOT_ID" = "${BOT_TOKEN%%:*}" ] || die "getMe id does not match the token"
say "bot: @$BOT_USERNAME"

# ---------------------------------------------------------------- layout
AGENT_HOME="$BASE_DIR/$AGENT_NAME"
AGENT_WS="$AGENT_HOME/.claude"
SECRETS_DIR="$HOME/.config/tg-agent/$AGENT_NAME"
CLAUDE_CONFIG_DIR="$HOME/.claude-agent-$AGENT_NAME"
CLAUDE_BIN="$(command -v claude)"
BUN_BIN="$(command -v bun)"
PLUGIN_DIR="$AGENT_WS/dashi-plugin/plugin"
RUN_USER="$(id -un)"
RUN_GROUP="$(id -gn)"
USER_HOME="$HOME"
WEBHOOK_TOKEN="$(openssl rand -hex 24)"
VOICE_PROVIDER="none"  # becomes "groq" in the keys step when a Groq key is known
STAMP="$(date +%Y%m%d_%H%M%S)"

# Skill keys: service id -> env name the skills read. The unattended variable is
# TG_AGENT_KEY_<SERVICE ID upper-cased> (TG_AGENT_KEY_TRANSCRIPT is the old name for
# transcriptapi, TG_AGENT_GROQ_KEY the old name for groq; both stay accepted).
KEY_SERVICES="groq:GROQ_API_KEY perplexity:PERPLEXITY_API_KEY cal:CAL_API_KEY brave:BRAVE_API_KEY
scrapecreators:SCRAPECREATORS_API_KEY transcriptapi:TRANSCRIPT_API_KEY jina:JINA_API_KEY"
key_var() { printf 'TG_AGENT_KEY_%s' "$(tr '[:lower:]' '[:upper:]' <<<"$1")"; }
# Fill the derived variable from an old alias when it is empty.
for pair in $KEY_SERVICES; do
  svc="${pair%%:*}"; envname="$(key_var "$svc")"
  [ -z "${!envname:-}" ] || continue
  case "$svc" in
    groq) [ -z "${TG_AGENT_GROQ_KEY:-}" ] || printf -v "$envname" '%s' "$TG_AGENT_GROQ_KEY" ;;
    transcriptapi) [ -z "${TG_AGENT_KEY_TRANSCRIPT:-}" ] \
      || printf -v "$envname" '%s' "$TG_AGENT_KEY_TRANSCRIPT" ;;
  esac
done
# Check every value now, before anything is moved aside: a typo must not cost a
# working agent. The value travels in the environment, never in argv (readable in /proc).
ak_py() {  # ak_py check|save ENVNAME KEYNAME FILE
  AK_MODE="$1" AK_ENV="$2" AK_NAME="$3" AK_VALUE="${!2}" AGENT_KEYS_FILE="$4" \
    python3 - "$KIT_DIR/kit/bin/agent-keys" <<'PY'
import importlib.machinery, importlib.util, os, sys
from pathlib import Path

loader = importlib.machinery.SourceFileLoader("agent_keys", sys.argv[1])
spec = importlib.util.spec_from_loader("agent_keys", loader)
module = importlib.util.module_from_spec(spec)
sys.modules["agent_keys"] = module
loader.exec_module(module)
try:
    value = module.clean_value(os.environ["AK_VALUE"])
    if os.environ["AK_MODE"] == "save":
        module.save_key(Path(os.environ["AGENT_KEYS_FILE"]), os.environ["AK_NAME"], value)
except ValueError as err:
    sys.exit(f"{os.environ['AK_ENV']}: {err}")
PY
}
for pair in $KEY_SERVICES; do
  envname="$(key_var "${pair%%:*}")"
  [ -z "${!envname:-}" ] || ak_py check "$envname" "${pair#*:}" /dev/null \
    || die "$envname: not a valid key"
done

for d in "$AGENT_HOME" "$SECRETS_DIR"; do
  if [ -e "$d" ]; then
    say "'$d' exists -> moving to $d.bak_$STAMP"
    mv "$d" "$d.bak_$STAMP"
  fi
done

# ---------------------------------------------------------------- keys (optional)
# Skill keys live in $SECRETS_DIR/keys.env (mode 600), sourced by run-agent.sh. Unattended:
# TG_AGENT_KEY_<SERVICE> (TG_AGENT_GROQ_KEY is the legacy name for Groq). Interactive: the
# agent-keys walkthrough, hidden input, Enter skips. Runs before VOICE_PROVIDER is used.
KEYS_FILE="$SECRETS_DIR/keys.env"
( umask 077; mkdir -p "$SECRETS_DIR" )
# A re-install moved the old secrets dir to .bak_<stamp>: carry the keys over so keys added
# later with agent-keys survive. TG_AGENT_KEY_* values below win per name.
if [ -f "$SECRETS_DIR.bak_$STAMP/keys.env" ]; then
  say "carrying keys.env over from $SECRETS_DIR.bak_$STAMP"
  ( umask 077; cp "$SECRETS_DIR.bak_$STAMP/keys.env" "$KEYS_FILE" )
  chmod 600 "$KEYS_FILE"
elif [ -n "$SIBLING_KEYS" ]; then
  say "taking the skill keys from $SIBLING"
  ( umask 077; cp "$SIBLING_KEYS" "$KEYS_FILE" )
  chmod 600 "$KEYS_FILE"
fi
# Pre-keys.env installs kept the Groq key in channel.conf: carry it over unless keys.env has one.
OLD_CHANNEL_CONF="$SECRETS_DIR.bak_$STAMP/channel.conf"
# A first agent from before keys.env keeps its Groq key only there.
[ -f "$OLD_CHANNEL_CONF" ] || OLD_CHANNEL_CONF="$SIBLING_CHANNEL_CONF"
if [ -n "$OLD_CHANNEL_CONF" ] && [ -f "$OLD_CHANNEL_CONF" ] && ! grep -q '^GROQ_API_KEY=' "$KEYS_FILE" 2>/dev/null; then
  old_groq="$(sed -n 's/^GROQ_API_KEY="\([A-Za-z0-9._:\/+=-]*\)"$/\1/p' "$OLD_CHANNEL_CONF" | head -1)"
  if [ -n "$old_groq" ]; then
    say "carrying the Groq key over from $OLD_CHANNEL_CONF into keys.env"
    TG_AGENT_KEY_GROQ_OLD="$old_groq" ak_py save TG_AGENT_KEY_GROQ_OLD GROQ_API_KEY "$KEYS_FILE" \
      || say "WARN: the old Groq key could not be carried over"
  fi
  unset old_groq TG_AGENT_KEY_GROQ_OLD
fi
for pair in $KEY_SERVICES; do
  envname="$(key_var "${pair%%:*}")"
  [ -z "${!envname:-}" ] || ak_py save "$envname" "${pair#*:}" "$KEYS_FILE" \
    || die "$envname: not a valid key"
done
if [ "$NONINTERACTIVE" != "1" ]; then
  say "keys for skills -- paste each key you prepared; Enter skips one you do not have (add it later: agent-keys add <service>)"
  AGENT_KEYS_FILE="$KEYS_FILE" AGENT_NAME="$AGENT_NAME" \
    python3 "$KIT_DIR/kit/bin/agent-keys" setup || true
fi
[ ! -f "$KEYS_FILE" ] || chmod 600 "$KEYS_FILE"
# Keep the key values out of every later child process.
unset AK_VALUE TG_AGENT_GROQ_KEY TG_AGENT_KEY_TRANSCRIPT
for pair in $KEY_SERVICES; do unset "$(key_var "${pair%%:*}")"; done
if grep -q '^GROQ_API_KEY=' "$KEYS_FILE" 2>/dev/null; then VOICE_PROVIDER="groq"; fi

export AGENT_NAME AGENT_ROLE ROLE_DESCRIPTION CHARACTER OPERATOR_NAME OPERATOR_ADDRESS \
  TIMEZONE LANGUAGE PRIMARY_MODEL OWNER_CHAT_ID AGENT_HOME AGENT_WS SECRETS_DIR \
  CLAUDE_CONFIG_DIR CLAUDE_BIN BUN_BIN AGENT_MODEL WEBHOOK_PORT BOT_ID RUN_USER RUN_GROUP USER_HOME \
  VOICE_PROVIDER
export LANGUAGE_CODE="$VOICE_LANG"

# render SRC DST: fill {{KEY}} from the environment; unknown placeholders fail.
render() {
  python3 "$KIT_DIR/scripts/render-template.py" "$1" "$2"
}

# ---------------------------------------------------------------- core
say "scaffolding the agent core in $AGENT_WS"
C="$KIT_DIR/core"
T="$C/templates"
mkdir -p "$AGENT_WS"/core/warm "$AGENT_WS"/core/hot "$AGENT_WS"/core/learnings \
         "$AGENT_WS"/core/archive "$AGENT_WS"/tools "$AGENT_WS"/hooks "$AGENT_WS"/scripts \
         "$AGENT_WS"/skills "$AGENT_WS"/agents "$AGENT_WS"/logs/activity "$AGENT_WS"/backups \
         "$AGENT_WS"/bin "$AGENT_WS"/state/telegram "$AGENT_WS"/state/dm-inbox \
         "$AGENT_HOME"/library
cp "$T/CLAUDE.md.template"              "$AGENT_WS/CLAUDE.md"
cp "$T/settings.json.template"          "$AGENT_WS/settings.json"
cp "$T/core/USER.md.template"           "$AGENT_WS/core/USER.md"
cp "$T/core/rules.md.template"          "$AGENT_WS/core/rules.md"
cp "$T/core/MEMORY.md.template"         "$AGENT_WS/core/MEMORY.md"
cp "$T/core/LEARNINGS.md.template"      "$AGENT_WS/core/LEARNINGS.md"
cp "$T/core/warm/decisions.md.template" "$AGENT_WS/core/warm/decisions.md"
cp "$T/core/hot/recent.md.template"     "$AGENT_WS/core/hot/recent.md"
cp "$T/core/hot/handoff.md.template"    "$AGENT_WS/core/hot/handoff.md"
cp "$T/core/hot/tasks.md.template"      "$AGENT_WS/core/hot/tasks.md"
cp "$T/tools/TOOLS.md.template"         "$AGENT_WS/tools/TOOLS.md"
: > "$AGENT_WS/core/learnings/episodes.jsonl"
cp "$C"/hooks/* "$AGENT_WS/hooks/"
cp "$C"/scripts/*.sh "$C"/scripts/*.mjs "$AGENT_WS/scripts/"
cp -R "$C"/skills/onboard "$AGENT_WS/skills/"
python3 "$KIT_DIR/scripts/render-template.py" --tree "$AGENT_WS"

# Russian-speaking agent: typography rule goes into Response format, after the defaults.
case "$LANGUAGE" in
  Russian*|russian*|Русск*|русск*|ru|RU)
    python3 - "$AGENT_WS/core/rules.md" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
anchor = "- Summary after each task\n"
rule = "- Russian typography: long dash «—», quotes «ёлочки», е instead of ё\n"
text = path.read_text(encoding="utf-8")
if anchor not in text:
    raise SystemExit("install-server: Response format anchor missing in core/rules.md")
path.write_text(text.replace(anchor, anchor + rule, 1), encoding="utf-8")
PY
    ;;
esac

# Channel rule on top of the core identity: the owner only reads Telegram.
cat "$KIT_DIR/server/templates/channel-rules.md" >> "$AGENT_WS/core/rules.md"

# ---------------------------------------------------------------- server layer
say "installing server scripts and hooks"
cp "$KIT_DIR"/server/bin/* "$AGENT_WS/bin/"
cp "$KIT_DIR"/server/hooks/* "$AGENT_WS/hooks/"
chmod +x "$AGENT_WS"/bin/*.sh "$AGENT_WS"/hooks/*.sh "$AGENT_WS"/hooks/*.py "$AGENT_WS"/scripts/*.sh
render "$KIT_DIR/server/templates/agent.conf.template" "$AGENT_WS/agent.conf"
# Kit location and version, for /update and /restart from Telegram.
mkdir -p "$AGENT_WS/state"
printf '%s\n' "$KIT_DIR" > "$AGENT_WS/state/kit-dir"
git -C "$KIT_DIR" rev-parse --short HEAD > "$AGENT_WS/state/kit-version" 2>/dev/null || true

say "writing secrets to $SECRETS_DIR (mode 600)"
(
  umask 077
  mkdir -p "$SECRETS_DIR"
  export BOT_TOKEN WEBHOOK_TOKEN
  render "$KIT_DIR/server/templates/channel.conf.template" "$SECRETS_DIR/channel.conf"
  if [ -n "$OAUTH" ]; then
    printf 'CLAUDE_CODE_OAUTH_TOKEN="%s"\n' "$OAUTH" > "$SECRETS_DIR/claude-auth.conf"
  fi
)
chmod 700 "$SECRETS_DIR"
chmod 600 "$SECRETS_DIR"/*.conf

# ---------------------------------------------------------------- plugin
say "building the Telegram plugin (upstream + patches)"
bash "$KIT_DIR/scripts/build-plugin.sh" "$AGENT_WS/dashi-plugin"
if [ "${TG_AGENT_TEST_SKIP_BUN:-0}" != "1" ]; then
  (cd "$PLUGIN_DIR" && bun install --frozen-lockfile)
fi
mkdir -p "$PLUGIN_DIR/.claude"
# the agent runs in the plugin dir: point its project skills at the workspace skills
ln -sfn ../../../skills "$PLUGIN_DIR/.claude/skills"
render "$KIT_DIR/server/templates/plugin-settings.json.template" "$PLUGIN_DIR/.claude/settings.json"
(umask 077; render "$KIT_DIR/server/templates/config.json.template" "$AGENT_WS/state/telegram/config.json")

# ---------------------------------------------------------------- claude config
say "preparing Claude Code config dir $CLAUDE_CONFIG_DIR"
mkdir -p "$CLAUDE_CONFIG_DIR"
python3 - "$CLAUDE_CONFIG_DIR" "$PLUGIN_DIR" "$("$CLAUDE_BIN" --version | awk '{print $1}')" \
  "$AGENT_HOME" <<'PY'
import json
import pathlib
import sys

cfg_dir, plugin_dir, version = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3]
agent_home = sys.argv[4]


def merge(path: pathlib.Path, patch: dict) -> None:
    data = json.loads(path.read_text()) if path.exists() else {}
    for key, val in patch.items():
        if isinstance(val, dict):
            data.setdefault(key, {})
            for k2, v2 in val.items():
                data[key].setdefault(k2, {}).update(v2)
        else:
            data[key] = val
    path.write_text(json.dumps(data, indent=2) + "\n")


merge(cfg_dir / "settings.json", {"skipDangerousModePermissionPrompt": True, "theme": "dark"})
merge(cfg_dir / ".claude.json", {
    "hasCompletedOnboarding": True,
    "lastOnboardingVersion": version,
    # The workspace CLAUDE.md @-imports files outside the plugin dir; pre-approve them
    # so the first start does not stop at the external-imports prompt. The hourly
    # snapshot.sh makes the agent home a git repo, and Claude Code then keys trust on
    # the repo root instead of the plugin dir, so trust both.
    "projects": {d: {
        "hasTrustDialogAccepted": True,
        "hasClaudeMdExternalIncludesApproved": True,
        "hasClaudeMdExternalIncludesWarningShown": True,
    } for d in (plugin_dir, agent_home)},
})
PY
if [ ! -f "$CLAUDE_CONFIG_DIR/CLAUDE.md" ]; then
  render "$T/global-CLAUDE.md.template" "$CLAUDE_CONFIG_DIR/CLAUDE.md"
fi
mkdir -p "$CLAUDE_CONFIG_DIR/rules"
for f in bash python typescript; do
  [ -f "$CLAUDE_CONFIG_DIR/rules/$f.md" ] || cp "$T/global-rules/$f.md" "$CLAUDE_CONFIG_DIR/rules/"
done

# Default kit: skills by category, upstream tools, plugins (kit/README.md). Runs once the
# config dir is prepared, because plugins install into it.
export CLAUDE_BIN
KIT_SKIP_DEPS="${KIT_SKIP_DEPS:-0}" bash "$KIT_DIR/kit/install-kit.sh" "$AGENT_WS" "$CLAUDE_CONFIG_DIR"
find -L "$AGENT_WS/skills" -name '*.sh' -exec chmod +x {} +

# Optional logins (Google needs gws-cli from the kit install above). Interactive only.
# pipx and npm --prefix put the tools in ~/.local/bin, often not on this shell's PATH yet.
export PATH="$HOME/.local/bin:$PATH"
if [ "$NONINTERACTIVE" != "1" ]; then
  say "logins -- optional, each can be done later"
  # Logins belong to this Linux user, so a second agent already has the first one's.
  AGENT_LOGIN="${TG_AGENT_TEST_AGENT_LOGIN:-$KIT_DIR/kit/bin/agent-login}"
  login_status="$(timeout 90 python3 "$AGENT_LOGIN" status 2>/dev/null || true)"
  for svc in google github vercel; do
    if grep -Eq "^$svc +logged in" <<<"$login_status"; then
      say "$svc: already logged in"
      continue
    fi
    read -r -p "Log in to $svc now? [y/N] " yn || yn=n
    case "$yn" in
      y|Y) python3 "$AGENT_LOGIN" "$svc" \
             || say "WARN: $svc login not finished; later: $AGENT_WS/kit/bin/agent-login $svc" ;;
      *) say "later: $AGENT_WS/kit/bin/agent-login $svc" ;;
    esac
  done
  # Off-host backup needs the GitHub login above; the hourly snapshot then also goes
  # to a private repo (server/bin/backup-github.sh).
  if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
    read -r -p "Back up the agent to a private GitHub repo every hour? [Y/n] " yn || yn=n
    case "$yn" in
      n|N) say "later: $AGENT_WS/bin/backup-github.sh setup" ;;
      *) bash "$AGENT_WS/bin/backup-github.sh" setup \
           || say "WARN: backup not set up; later: $AGENT_WS/bin/backup-github.sh setup" ;;
    esac
  fi
  # The owner's personal Telegram account (telegram-mcp). Off by default; never taken
  # from another agent on this server: each agent logs in on its own.
  AGENT_TELEGRAM="${TG_AGENT_TEST_AGENT_TELEGRAM:-$AGENT_WS/kit/bin/agent-telegram}"
  read -r -p "Connect your personal Telegram account to the agent (it can read and send messages as you)? [y/N] " yn || yn=n
  case "$yn" in
    y|Y) python3 "$AGENT_TELEGRAM" setup \
           || say "WARN: Telegram account not connected; later: $AGENT_WS/kit/bin/agent-telegram setup" ;;
    *) say "later: $AGENT_WS/kit/bin/agent-telegram setup" ;;
  esac
fi

# Claude login. Preferred: a 'claude setup-token' token (lives about a year). /login works
# too but lives about a month and then every message fails with "Please run /login";
# auth-monitor alerts the owner in both cases.
SET_TOKEN="$AGENT_WS/bin/set-claude-token.sh"
if [ -z "$OAUTH" ] && [ ! -f "$SECRETS_DIR/claude-auth.conf" ]; then
  echo
  echo "Claude Code needs a login for this agent. Recommended: a long-lived token."
  echo "On any computer with Claude Code run:  claude setup-token"
  echo "and paste the token below (hidden). It lasts about a year."
  echo "Empty Enter = use /login instead (lasts about a month, then the bot stops)."
  if [ "$NONINTERACTIVE" != "1" ] && [ -t 0 ]; then
    while :; do
      rc=0; bash "$SET_TOKEN" >/dev/null || rc=$?
      [ "$rc" = 0 ] && { say "Claude token saved"; break; }
      [ "$rc" = 2 ] && break  # empty Enter: go on with /login
      read -r -p "Try the token again? [Y/n] " yn || yn=n
      case "$yn" in n|N) break ;; esac
    done
  fi
fi
if [ -z "$OAUTH" ] && [ ! -f "$SECRETS_DIR/claude-auth.conf" ] \
   && [ ! -f "$CLAUDE_CONFIG_DIR/.credentials.json" ]; then
  echo
  echo "Fallback: log in with /login. In another terminal run:"
  echo "    CLAUDE_CONFIG_DIR=\"$CLAUDE_CONFIG_DIR\" claude"
  echo "then type /login, finish the login, exit with /exit."
  echo "This login lasts about a month. To switch to a year-long token later:"
  echo "    bash $SET_TOKEN"
  if [ "$NONINTERACTIVE" != "1" ]; then
    read -r -p "Press Enter when done (or Ctrl-C to stop here) " _ || true
  fi
  [ -f "$CLAUDE_CONFIG_DIR/.credentials.json" ] || say "WARN: still no credentials; the agent will not answer until you log in"
fi

# ---------------------------------------------------------------- systemd
UNIT_AGENT="$AGENT_NAME-agent.service"
UNIT_WATCH="$AGENT_NAME-ratewatch.service"
if [ "$DO_SYSTEMD" = "1" ]; then
  say "installing systemd units $UNIT_AGENT, $UNIT_WATCH"
  # Rendered units stay in the workspace so a manual install can point at them.
  UNIT_DIR="$AGENT_WS/systemd"
  mkdir -p "$UNIT_DIR"
  render "$KIT_DIR/server/systemd/agent.service.template" "$UNIT_DIR/$UNIT_AGENT"
  render "$KIT_DIR/server/systemd/ratewatch.service.template" "$UNIT_DIR/$UNIT_WATCH"
  # Root or passwordless sudo only: a password prompt would stall the install.
  CAN_ROOT=1
  if [ "$(id -u)" = "0" ]; then
    as_root() { "$@"; }
  elif sudo -n true 2>/dev/null; then
    as_root() { sudo -n "$@"; }
  else
    CAN_ROOT=0
  fi
  if [ "$CAN_ROOT" = "1" ]; then
    as_root install -m 644 "$UNIT_DIR/$UNIT_AGENT" "$UNIT_DIR/$UNIT_WATCH" /etc/systemd/system/
    as_root systemctl daemon-reload
    as_root systemctl enable "$UNIT_AGENT"
    # reenable drops a wants link left by an older [Install] section.
    as_root systemctl reenable "$UNIT_WATCH"
    as_root systemctl start "$UNIT_AGENT" "$UNIT_WATCH"
  else
    say "no passwordless sudo; install the units yourself (as root or with sudo):"
    echo "    sudo install -m 644 $UNIT_DIR/$UNIT_AGENT $UNIT_DIR/$UNIT_WATCH /etc/systemd/system/"
    echo "    sudo systemctl daemon-reload && sudo systemctl enable $UNIT_AGENT"
    echo "    sudo systemctl reenable $UNIT_WATCH && sudo systemctl start $UNIT_AGENT $UNIT_WATCH"
    DO_LIVE_TEST=0
  fi
fi

# ---------------------------------------------------------------- cron
if [ "$DO_CRON" = "1" ]; then
  say "installing cron jobs"
  bash "$C/cron/install-cron.sh" "$AGENT_WS"
  bash "$KIT_DIR/server/cron/install-cron.sh" "$AGENT_WS"
fi

# ---------------------------------------------------------------- live test
if [ "$DO_LIVE_TEST" = "1" ] && [ "$DO_SYSTEMD" = "1" ]; then
  say "live test: waiting for the plugin to listen on 127.0.0.1:$WEBHOOK_PORT"
  waited=0
  until ss -ltnH "sport = :$WEBHOOK_PORT" | grep -q .; do
    [ "$waited" -lt "$PORT_WAIT_S" ] || die "plugin did not come up; see $AGENT_WS/logs/"
    sleep 3
    waited=$((waited + 3))
  done
  HOT="$AGENT_WS/core/hot/recent-plugin.md"
  before="$(stat -c %Y "$HOT" 2>/dev/null || echo 0)"
  SESSION="$AGENT_NAME-agent"
  sleep 10
  tmux send-keys -t "$SESSION" C-u
  tmux send-keys -t "$SESSION" -l -- "Installation self-test: send the owner one short line via mcp__dashi-channel__reply to chat_id $OWNER_CHAT_ID saying that you are online and ready."
  sleep 0.5
  tmux send-keys -t "$SESSION" Enter
  say "live test: waiting up to ${LIVE_TEST_TIMEOUT_S}s for the reply"
  waited=0
  while [ "$(stat -c %Y "$HOT" 2>/dev/null || echo 0)" = "$before" ]; do
    if [ "$waited" -ge "$LIVE_TEST_TIMEOUT_S" ]; then
      die "no reply recorded; check 'tmux attach -t $SESSION' (login? prompt?)"
    fi
    sleep 5
    waited=$((waited + 5))
  done
  say "live test passed: the agent replied (check Telegram)"
fi

echo
echo "== Done. Agent '$AGENT_NAME' (@$BOT_USERNAME)"
echo "  workspace:  $AGENT_HOME"
if [ "$DO_SYSTEMD" = "1" ]; then
  echo "  watch it:   tmux attach -t $AGENT_NAME-agent   (detach: Ctrl-b d)"
  echo "  services:   systemctl status $UNIT_AGENT $UNIT_WATCH"
else
  echo "  start it:   '$AGENT_WS/bin/run-agent.sh'   (--no-systemd: no units were installed;"
  echo "              keep it running in tmux or nohup; then: tmux attach -t $AGENT_NAME-agent)"
fi
echo "  add keys:   SECRETS_DIR='$SECRETS_DIR' AGENT_NAME='$AGENT_NAME' \\"
echo "              '$AGENT_WS/kit/bin/agent-keys' add <service>   (list | setup; then restart the agent)"
echo "  logins:     '$AGENT_WS/kit/bin/agent-login' google | github | vercel | status"
echo "  telegram:   '$AGENT_WS/kit/bin/agent-telegram' setup | status | remove   (your own account, optional)"
echo "  next:       write /onboard to the bot -- it asks about you and fills the profile"
bash "$KIT_DIR/server/doctor/doctor-hint.sh" || true
