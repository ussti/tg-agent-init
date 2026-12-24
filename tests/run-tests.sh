#!/usr/bin/env bash
# run-tests.sh -- kit test suite. No network, no systemd, no real bot.
#
#   1. leak scan (entities from LEAK_ENTITIES_FILE if set, secrets, vendor tree)
#   2. syntax of every script
#   3. ratewatch unit tests
#   4. installer end-to-end into a throwaway HOME (getMe and bun install skipped)
#      and checks on what it produced, then update.sh over that install
#   5. brain build: upstream public-gbrain-agentos + kit patches (worker tests run
#      when GBRAIN_TEST_PYTHON points at a python with the brain's deps)
#   6. install-fleet end-to-end: two agents, fake brain (token issuer + stateful
#      MCP servers), fake systemctl
#   6b. doctor: templates, list-agents, install-doctor end to end on fakes, doctor-hint
#   7. with --with-plugin: build the patched plugin, bun install, typecheck, bun test
set -euo pipefail

KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WITH_PLUGIN=0
[ "${1:-}" = "--with-plugin" ] && WITH_PLUGIN=1

pass=0
fail=0
ok() { pass=$((pass + 1)); echo "  ok   $*"; }
bad() { fail=$((fail + 1)); echo "  FAIL $*"; }
check() { local desc="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$desc"; else bad "$desc"; fi; }

WORK="$(mktemp -d)"
FAKE_BRAIN_PID=""
cleanup() {
  [ -z "$FAKE_BRAIN_PID" ] || kill "$FAKE_BRAIN_PID" 2>/dev/null || true
  # TESTS_KEEP_WORK=1 leaves the throwaway tree in place for debugging.
  if [ "${TESTS_KEEP_WORK:-0}" = 1 ]; then
    echo "work dir kept: $WORK"
  else
    find "$WORK" -mindepth 0 -delete 2>/dev/null || true
  fi
}
trap cleanup EXIT

echo "== 1. leak scan"
check "leak-scan clean" bash "$KIT/scripts/leak-scan.sh"
check "leak-scan flags an internal reference in docs/ and hides the value" bash -c "
  W='$WORK/leakdocs'; mkdir -p \"\$W/docs\" \"\$W/scripts\" \
  && cp '$KIT/scripts/leak-scan.sh' \"\$W/scripts/\" \
  && echo 'copy ~/.claude-lab/x' > \"\$W/docs/a.md\" \
  && ! out=\$(LEAK_ENTITIES_FILE=/nonexistent bash \"\$W/scripts/leak-scan.sh\" 2>&1) \
  && echo \"\$out\" | grep -q 'docs/a.md:1' && ! echo \"\$out\" | grep -q 'claude-lab'"

echo "== 2. syntax"
while IFS= read -r f; do
  check "bash -n ${f#"$KIT"/}" bash -n "$f"
done < <(find "$KIT/server" "$KIT/scripts" "$KIT/core/hooks" "$KIT/core/scripts" "$KIT/core/cron" \
           "$KIT/install-server.sh" "$KIT/install-fleet.sh" "$KIT/update.sh" \
           "$KIT/install-doctor.sh" "$KIT/prepare-server.sh" "$KIT/ensure-swap.sh" -name '*.sh' -type f | sort)
check "python syntax" python3 -m py_compile "$KIT/scripts/render-template.py" \
  "$KIT/server/hooks/silent-reply-check.py" "$KIT/server/fleet/mcp-smoke.py" \
  "$KIT/server/hooks/telegram-confirm.py" "$KIT/kit/bin/telegram-login.py" "$KIT/kit/bin/tinyqr.py" \
  "$KIT/tests/fake-brain-mcp.py" "$KIT/scripts/bump-versions.py" \
  "$KIT/scripts/migrate-ws-settings.py" \
  "$KIT/server/bin/secret-scan.py"
check "node --check cross-surface.mjs" node --check "$KIT/core/hooks/cross-surface.mjs"
find "$KIT" -name __pycache__ -type d -exec find {} -delete \; 2>/dev/null || true
if python3 -c 'import yaml' 2>/dev/null; then
  check "versions workflow parses and has the agreed shape" python3 - \
    "$KIT/.github/workflows/versions.yml" <<'PY'
import sys, yaml
w = yaml.safe_load(open(sys.argv[1]))
on = w.get("on") or w.get(True)
assert on["schedule"][0]["cron"] == "0 1 * * 1"
assert "workflow_dispatch" in on and "pull_request" in on
assert w["permissions"] == {"contents": "write", "pull-requests": "write"}
text = open(sys.argv[1]).read()
assert "--force" not in text.replace("gh label create versions-bot --color BFD4F2 --force", "")
assert "--delete-branch" not in text
PY
else
  echo "  skip workflow shape (no PyYAML)"
fi

check "prepare-server installs libatomic1 (crawl4ai's bundled node needs it)" \
  grep -qE '^ .*\blibatomic1\b' "$KIT/prepare-server.sh"
check "prepare-server --help prints usage" bash -c \
  "bash '$KIT/prepare-server.sh' --help | grep -q 'Usage: prepare-server.sh'"
if [ "$(id -u)" != "0" ]; then
  check "prepare-server refuses to run as a normal user" bash -c \
    "! out=\$(bash '$KIT/prepare-server.sh' 2>&1) && echo \"\$out\" | grep -q 'run as root'"
fi

check "second agent on a shared tmux server" bash "$KIT/tests/second-agent.test.sh"
check "notify-owner tests" bash "$KIT/tests/notify-owner.test.sh"
check "groq-voice tests" bash "$KIT/tests/groq-voice.test.sh"
check "ensure-swap tests" bash "$KIT/tests/ensure-swap.test.sh"
check "auth-monitor tests" bash "$KIT/tests/auth-monitor.test.sh"
check "update.sh pull with local edits" bash "$KIT/tests/update-pull.test.sh"
check "backup-github tests" bash "$KIT/tests/backup-github.test.sh"
check "precompact-backup hook tests" bash "$KIT/tests/precompact-backup.test.sh"
check "snapshot gc tests" bash "$KIT/tests/snapshot-gc.test.sh"
check "snapshot heavy-file tests" bash "$KIT/tests/snapshot-heavy.test.sh"

echo "== 3. ratewatch"
check "ratewatch tests" bash "$KIT/server/tests/ratewatch.test.sh"
check "agent-keys unit tests" env PYTHONDONTWRITEBYTECODE=1 \
  python3 -m unittest discover -s "$KIT/kit/tests" -p 'test_agent_keys.py'
check "agent-login unit tests" env PYTHONDONTWRITEBYTECODE=1 \
  python3 -m unittest discover -s "$KIT/kit/tests" -p 'test_agent_login.py'
check "kit skills unit tests" env PYTHONDONTWRITEBYTECODE=1 \
  python3 -m unittest discover -s "$KIT/kit/tests" -p 'test_kit_skills.py'
check "agent-selfcheck unit tests" env PYTHONDONTWRITEBYTECODE=1 \
  python3 -m unittest discover -s "$KIT/kit/tests" -p 'test_agent_selfcheck.py'
check "agent-telegram unit tests" env PYTHONDONTWRITEBYTECODE=1 \
  python3 -m unittest discover -s "$KIT/kit/tests" -p 'test_agent_telegram.py'
check "telegram QR login unit tests" env PYTHONDONTWRITEBYTECODE=1 \
  python3 -m unittest discover -s "$KIT/kit/tests" -p 'test_telegram_login.py'
check "bump-versions unit tests" env PYTHONDONTWRITEBYTECODE=1 \
  python3 -m unittest discover -s "$KIT/scripts/tests"
check "rotate-warm unit tests" env PYTHONDONTWRITEBYTECODE=1 \
  python3 -m unittest discover -s "$KIT/core/scripts/tests"
check "block-dangerous hook tests" bash "$KIT/tests/block-dangerous.test.sh"
check "cross-surface hook tests" node --test "$KIT/tests/cross-surface.test.mjs"

echo "== 4. installer end-to-end"
# Fake claude: answers --version, logs every other call with its config dir, no network.
# FAKE_CLAUDE_FAIL=1 makes plugin commands fail (offline install).
mkdir -p "$WORK/claudebin"
cat > "$WORK/claudebin/claude" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then echo "2.1.0 (Claude Code)"; exit 0; fi
echo "${CLAUDE_CONFIG_DIR:-} $*" >> "${FAKE_CLAUDE_LOG:-/dev/null}"
[ "${FAKE_CLAUDE_FAIL:-0}" = 1 ] && exit 1
exit 0
SH
chmod +x "$WORK/claudebin/claude"
export PATH="$WORK/claudebin:$PATH"
export FAKE_CLAUDE_LOG="$WORK/claude.log"
: > "$FAKE_CLAUDE_LOG"
# Fake upstream tools: log every call, no network. FAKE_TOOLS_FAIL=1 makes them fail
# (offline). A fake `git clone` leaves a checkout with the last30days SKILL.md.
mkdir -p "$WORK/bin"
for tool in npm pipx agent-browser crawl4ai-setup; do
  cat > "$WORK/bin/$tool" <<EOF
#!/usr/bin/env bash
echo "$tool \$*" >> "\${FAKE_TOOLS_LOG:-/dev/null}"
[ "\${FAKE_TOOLS_FAIL:-0}" = 1 ] && exit 1
[ "$tool \$*" = "agent-browser --version" ] && echo "agent-browser \${FAKE_AB_VERSION:-0.0.0}"
exit 0
EOF
  chmod +x "$WORK/bin/$tool"
done
# Fake git: clone leaves a checkout with the last30days SKILL.md; checkout records the
# commit (FAKE_GIT_CHECKOUT_FAIL=1 makes it fail); rev-parse HEAD answers with it
# (FAKE_GIT_HEAD overrides the answer).
cat > "$WORK/bin/git" <<'EOF'
#!/usr/bin/env bash
echo "git $*" >> "${FAKE_TOOLS_LOG:-/dev/null}"
[ "${FAKE_TOOLS_FAIL:-0}" = 1 ] && exit 1
dir=""
if [ "$1" = -C ]; then dir="$2"; shift 2; fi
case "$1" in
  clone)
    d="${@: -1}"; mkdir -p "$d/.git" "$d/skills/last30days"
    printf -- '---\nname: last30days\ndescription: upstream. Use when testing.\n---\n' \
      > "$d/skills/last30days/SKILL.md" ;;
  checkout)
    [ "${FAKE_GIT_CHECKOUT_FAIL:-0}" = 1 ] && exit 1
    echo "$2" > "$dir/.git/PINNED" ;;
  rev-parse) echo "${FAKE_GIT_HEAD:-$(cat "$dir/.git/PINNED" 2>/dev/null || echo 0000000)}" ;;
esac
exit 0
EOF
chmod +x "$WORK/bin/git"
# Fake node: reports FAKE_NODE_VERSION (default a supported one) to the installer's version
# check, everything else goes to the real node.
REAL_NODE="$(command -v node || echo node)"
cat > "$WORK/bin/node" <<EOF
#!/usr/bin/env bash
[ "\$*" = --version ] && { echo "\${FAKE_NODE_VERSION:-v24.0.0}"; exit 0; }
exec "$REAL_NODE" "\$@"
EOF
chmod +x "$WORK/bin/node"
# Fake ldconfig for the browser-libraries check: FAKE_LDCONFIG_EMPTY=1 reports none.
cat > "$WORK/bin/ldconfig" <<'EOF'
#!/usr/bin/env bash
[ "${FAKE_LDCONFIG_EMPTY:-0}" = 1 ] && exit 0
for l in libnss3.so libatk-bridge-2.0.so.0 libgbm.so.1 libxkbcommon.so.0 libasound.so.2 libatomic.so.1; do
  printf '\t%s (libc6,x86-64) => /usr/lib/%s\n' "$l" "$l"
done
EOF
chmod +x "$WORK/bin/ldconfig"
export PATH="$WORK/bin:$PATH"
export KIT_LDCONFIG="$WORK/bin/ldconfig"
export FAKE_TOOLS_LOG="$WORK/tools.log"
# The install log lands under $HOME/.local/state; a developer XDG_STATE_HOME must not move it.
unset XDG_STATE_HOME
: > "$FAKE_TOOLS_LOG"
FAKE_HOME="$WORK/home"
mkdir -p "$FAKE_HOME"
OWNER=111222333
PORT=18089
DUMMY_TOKEN="987654321:$(printf 'x%.0s' $(seq 1 35))"
if HOME="$FAKE_HOME" TG_AGENT_NONINTERACTIVE=1 TG_AGENT_TEST_SKIP_GETME=1 TG_AGENT_TEST_SKIP_BUN=1 \
   TG_AGENT_BOT_TOKEN="$DUMMY_TOKEN" TG_AGENT_KEY_CAL=cal_test_123 TG_AGENT_GROQ_KEY=gsk_test_1 \
   AGENT_NAME=testbot OWNER_CHAT_ID="$OWNER" \
   OPERATOR_NAME="Test Owner" TIMEZONE=UTC WEBHOOK_PORT="$PORT" BASE_DIR="$FAKE_HOME/agents" \
   bash "$KIT/install-server.sh" --no-systemd --no-cron --no-live-test > "$WORK/install.log" 2>&1; then
  ok "installer exits 0"
else
  bad "installer exits 0 (log below)"
  tail -20 "$WORK/install.log"
fi
check "install-server ends with the doctor step" \
  grep -q '^== Agent is up. One step left: the doctor' "$WORK/install.log"
check "install-server: doctor hint is non-fatal" bash -c \
  "tail -1 '$KIT/install-server.sh' | grep -q 'doctor-hint.sh.*|| true'"
check "installer does not ask model, folder or port" bash -c \
  "! grep -Eq 'Claude model for the agent|Model name for the identity|Where to create the agent|Local webhook port' '$KIT/install-server.sh'"
# The Claude login step offers a setup-token first; empty Enter (exit 2) falls back to /login.
check "installer: setup-token step is skippable and falls back to /login" bash -c \
  "grep -q 'set-claude-token.sh' '$KIT/install-server.sh' \
   && grep -q '\"\$rc\" = 2' '$KIT/install-server.sh' \
   && grep -q 'Fallback: log in with /login' '$KIT/install-server.sh'"
# Port not given: the installer skips a busy port and takes the next free one.
BUSY_PORT=18095
python3 -c "import socket,time; s=socket.socket(); s.bind(('127.0.0.1',$BUSY_PORT)); s.listen(); time.sleep(120)" &
BUSY_PID=$!
for _ in $(seq 1 50); do ss -ltnH "sport = :$BUSY_PORT" | grep -q . && break; sleep 0.1; done
PORT_HOME="$WORK/porthome"
mkdir -p "$PORT_HOME"
if HOME="$PORT_HOME" TG_AGENT_NONINTERACTIVE=1 TG_AGENT_TEST_SKIP_GETME=1 TG_AGENT_TEST_SKIP_BUN=1 \
   TG_AGENT_BOT_TOKEN="$DUMMY_TOKEN" AGENT_NAME=portbot OWNER_CHAT_ID="$OWNER" \
   OPERATOR_NAME="Test Owner" TIMEZONE=UTC TG_AGENT_PORT_FROM="$BUSY_PORT" \
   BASE_DIR="$PORT_HOME/agents" \
   bash "$KIT/install-server.sh" --no-systemd --no-cron --no-live-test > "$WORK/install-port.log" 2>&1; then
  check "installer picks the next free port when none is given" \
    grep -q "\"port\": $((BUSY_PORT + 1))" "$PORT_HOME/agents/portbot/.claude/state/telegram/config.json"
else
  bad "installer without WEBHOOK_PORT exits 0 (log below)"
  tail -20 "$WORK/install-port.log"
fi
kill "$BUSY_PID" 2>/dev/null || true
# Interactive: a typo in an answer or the token is asked again, not a restart.
TYPO_HOME="$WORK/typohome"
mkdir -p "$TYPO_HOME"
printf '%s\n' 'Typo Bot' typobot '' '' '' '' '' abc "$OWNER" Mars/Base UTC '' '' short "$DUMMY_TOKEN" \
  | HOME="$TYPO_HOME" TG_AGENT_TEST_SKIP_GETME=1 TG_AGENT_TEST_SKIP_BUN=1 WEBHOOK_PORT=18097 \
    BASE_DIR="$TYPO_HOME/agents" \
    bash "$KIT/install-server.sh" --no-systemd --no-cron --no-live-test > "$WORK/install-typo.log" 2>&1 \
  || true
check "typed answers that fail validation are asked again" bash -c "
  grep -q 'agent name: lowercase letters.*type it again' '$WORK/install-typo.log' \
  && grep -q 'owner ID must be a positive number -- type it again' '$WORK/install-typo.log' \
  && grep -q 'unknown timezone: Mars/Base -- type it again' '$WORK/install-typo.log' \
  && grep -q 'bot token format is wrong -- paste it again' '$WORK/install-typo.log' \
  && ! grep -q 'ERROR' '$WORK/install-typo.log' \
  && grep -q \"\\\"port\\\": 18097\" '$TYPO_HOME/agents/typobot/.claude/state/telegram/config.json'"
check "a bad answer from the environment still stops the installer" bash -c "
  ! out=\$(HOME='$WORK/badenv' TG_AGENT_NONINTERACTIVE=1 AGENT_NAME=Bad \
      bash '$KIT/install-server.sh' --no-systemd --no-cron --no-live-test 2>&1) \
  && grep -q 'ERROR: agent name' <<< \"\$out\""
# The text prepare-server.sh prints at the end: its last cat <<EOF body, expanded with
# sample values the way the script expands it, so a command elsewhere in the file (a
# comment, a dead branch) cannot satisfy the checks below.
prep_final_text() {
  local body
  body="$(awk '/^cat <<EOF$/ { buf = ""; on = 1; next }
    on && /^EOF$/ { last = buf; on = 0; next }
    on { buf = buf $0 "\n" }
    END { printf "%s", last }' "$KIT/prepare-server.sh")"
  [ -n "$body" ] || return 1
  AGENT_USER=agent DEST=/home/agent/tg-agent-init bash -c "cat <<EOF
$body
EOF"
}
prep_final_ok() {
  local text
  text="$(prep_final_text)" \
    && grep -qxF '  su - agent' <<< "$text" \
    && grep -qxF '  sudo git clone https://github.com/ussti/tg-agent-init /opt/agent-doctor/kit' \
      <<< "$text" \
    && grep -qxF '  sudo bash /opt/agent-doctor/kit/install-doctor.sh' <<< "$text" \
    && ! grep -q 'tg-agent-init/install-doctor' <<< "$text"
}
check "prepare-server final text: clone and run the root-owned doctor kit" prep_final_ok

check "installer stops on Node.js older than 24 and names prepare-server" bash -c "
  ! out=\$(HOME='$WORK/oldnode' FAKE_NODE_VERSION=v22.1.0 TG_AGENT_NONINTERACTIVE=1 \
      bash '$KIT/install-server.sh' --no-systemd --no-cron --no-live-test 2>&1) \
  && grep -q 'Node.js 24+ required, found v22.1.0' <<< \"\$out\" \
  && grep -q 'prepare-server.sh' <<< \"\$out\" && [ ! -e '$WORK/oldnode/agents' ]"

WS="$FAKE_HOME/agents/testbot/.claude"
SEC="$FAKE_HOME/.config/tg-agent/testbot"
PLUGIN="$WS/dashi-plugin/plugin"

check "no unfilled placeholders outside skills" \
  bash -c "! grep -rl '{{[A-Z_]*}}' '$WS' --exclude-dir=skills --exclude-dir=dashi-plugin"
check "agent.conf sources in bash" \
  bash -c "set -a; . '$WS/agent.conf'; [ \"\$OPERATOR_NAME\" = 'Test Owner' ] && [ \"\$OWNER_CHAT_ID\" = $OWNER ]"
check "secrets dir mode 700" test "$(stat -c %a "$SEC")" = 700
check "channel.conf mode 600" test "$(stat -c %a "$SEC/channel.conf")" = 600
check "keys.env mode 600 in the secrets dir" test "$(stat -c %a "$SEC/keys.env")" = 600
check "key from env stored once" test "$(grep -c '^CAL_API_KEY=' "$SEC/keys.env")" = 1
check "legacy TG_AGENT_GROQ_KEY lands in keys.env" grep -qx 'GROQ_API_KEY="gsk_test_1"' "$SEC/keys.env"
check "keys never in the workspace" bash -c \
  "! grep -rqE 'cal_test_123|gsk_test_1' '$FAKE_HOME/agents'"
check "keys not duplicated into channel.conf" bash -c \
  "! grep -qE 'cal_test_123|gsk_test_1|GROQ_API_KEY' '$SEC/channel.conf'"
check "keys.env sources in bash with the exact values" bash -c \
  "set -eu; . '$SEC/keys.env'; [ \"\$CAL_API_KEY\" = cal_test_123 ] && [ \"\$GROQ_API_KEY\" = gsk_test_1 ]"
check "groq key from env enables voice (config.json)" jq -e '.voice.provider == "groq"' \
  "$WS/state/telegram/config.json"
check "run-agent sources keys.env when present" grep -q 'KEYS_CONF' "$WS/bin/run-agent.sh"
check "lib.sh keys_conf points at keys.env" bash -c \
  "export SECRETS_DIR=/x; . '$WS/bin/lib.sh'; [ \"\$(keys_conf)\" = /x/keys.env ]"
check "bot token only in secrets dir" bash -c "! grep -rqF '$DUMMY_TOKEN' '$FAKE_HOME/agents'"
check "config.json valid, all IDs = owner" jq -e \
  "[.allowed_user_ids[], .allowed_chat_ids[], .owner_chat_ids[], .permission_relay.allowed_user_ids[]] \
   | all(. == $OWNER)" "$WS/state/telegram/config.json"
check "config.json bot_id from token" jq -e '.bot_id == 987654321' "$WS/state/telegram/config.json"
check "config.json webhook on port" jq -e ".webhook.enabled and .webhook.port == $PORT" \
  "$WS/state/telegram/config.json"
check "config.json typing indicator on (header «печатает…»)" jq -e \
  '.status.enabled == true and .status.simple_typing == true' "$WS/state/telegram/config.json"
check "no upstream canary IDs in agent" bash -c \
  "! grep -rqE '164795011|8507713167' '$WS/state' '$WS/agent.conf' '$PLUGIN/.claude' '$SEC'"
check "plugin settings valid JSON" jq -e '.hooks.Stop' "$PLUGIN/.claude/settings.json"
check "workspace: shared task list" test -f "$WS/core/hot/tasks.md"
check "workspace settings: cross-surface writer runs before the handoff merge" jq -e \
  '[.hooks.Stop[].hooks[].command | select(test("cross-surface\\.mjs stop; .*write-handoff\\.sh$"))]
   | length == 1' "$WS/settings.json"
check "workspace settings: cross-surface prompt hook as claude-code" jq -e \
  '[.hooks.UserPromptSubmit[].hooks[].command | select(test("cross-surface\\.mjs prompt --self claude-code$"))]
   | length == 1' "$WS/settings.json"
check "plugin settings: cross-surface prompt hook as tg" jq -e \
  '[.hooks.UserPromptSubmit[].hooks[].command | select(test("cross-surface\\.mjs prompt --self tg$"))]
   | length == 1' "$PLUGIN/.claude/settings.json"
check "plugin settings: no cross-surface writer (the plugin writes bot turns)" jq -e \
  '[.hooks.Stop[].hooks[].command | select(test("cross-surface"))] | length == 0' \
  "$PLUGIN/.claude/settings.json"
# The workspace Stop command as Claude Code runs it: the turn lands in recent.md and the
# handoff merges it with the plugin's entries in time order.
cross_surface_e2e() {
  local hot="$WS/core/hot" cmd keep="$WORK/hot-keep"
  rm -rf "$keep"; cp -a "$hot" "$keep"
  printf '\n### 2000-01-01 00:00 [tg]\n**User:** old\n**testbot:** tg-e2e-old\n' \
    >> "$hot/recent-plugin.md"
  cmd="$(jq -r '.hooks.Stop[].hooks[].command | select(test("cross-surface"))' "$WS/settings.json")"
  echo '{"session_id":"e2e00000-0000","last_assistant_message":"cc-e2e-turn"}' \
    | CLAUDE_PROJECT_DIR="$(dirname "$WS")" bash -c "$cmd"
  local ok=0
  grep -q 'cc-e2e-turn' "$hot/recent.md" \
    && [ "$(grep -n 'tg-e2e-old' "$hot/handoff.md" | cut -d: -f1)" \
         -lt "$(grep -n 'cc-e2e-turn' "$hot/handoff.md" | cut -d: -f1)" ] || ok=1
  rm -rf "$hot"; mv "$keep" "$hot"
  return "$ok"
}
check "cross-surface: Claude Code turn reaches recent.md and handoff in order" cross_surface_e2e
check "every hook command points at an executable" python3 - "$PLUGIN/.claude/settings.json" <<'PY'
import json, os, sys
d = json.load(open(sys.argv[1]))
for groups in d["hooks"].values():
    for g in groups:
        for h in g["hooks"]:
            parts = [p for p in h["command"].split() if "=" not in p.split("/")[0]]
            runner = os.path.basename(parts[0]) in ("node", "bun")
            target = parts[1] if runner else parts[0]
            assert os.path.isfile(target), target
            assert runner or os.access(target, os.X_OK), target
PY
check "channel.conf access mode is one the plugin accepts" \
  grep -qx 'TELEGRAM_ACCESS_MODE="static"' "$SEC/channel.conf"
check "plugin schema still accepts access mode 'static'" \
  grep -qF ".enum(['static', 'pairing'])" "$KIT/vendor/dashi-plugin/plugin/src/config.ts"
check "eyes hook runs clean on a prompt without channel refs" bash -c \
  "out=\"\$(echo '{\"prompt\":\"hi\"}' | bun '$WS/hooks/eyes-on-turn-start.ts')\" && [ -z \"\$out\" ]"
check "eyes hook on turn start, read receipt on stop" python3 - "$PLUGIN/.claude/settings.json" "$SEC" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
env_file = f"TELEGRAM_CHANNEL_ENV_FILE={sys.argv[2]}/channel.conf"
def cmds(event):
    return [h["command"] for g in d["hooks"][event] for h in g["hooks"]]
eyes = [c for c in cmds("UserPromptSubmit") if "eyes-on-turn-start.ts" in c]
receipt = [c for c in cmds("Stop") if "read-receipt-hook.ts" in c]
assert len(eyes) == 1 and len(receipt) == 1, (eyes, receipt)
assert all(env_file in c for c in eyes + receipt)
PY
check "eyes hook import resolves to the plugin's read-receipt hook" bash -c \
  "cd '$WS/hooks' && test -f \"\$(grep -oE \"'[.][.]/[^']*read-receipt-hook[.]ts'\" \
   eyes-on-turn-start.ts | tr -d \"'\")\""
check "secrets deny rules: Read and Edit, no redundant Write" jq -e --arg s "$SEC" \
  '.permissions.deny | (index("Read(\($s)/**)") != null) and (index("Edit(\($s)/**)") != null)
   and (index("Write(\($s)/**)") == null)' "$PLUGIN/.claude/settings.json"
check "channel rule appended to rules.md" grep -q "## Telegram channel" "$WS/core/rules.md"
check "owner's Telegram account rule appended to rules.md" \
  grep -q "^## Owner's Telegram account" "$WS/core/rules.md"
check "plugin settings: telegram-confirm PreToolUse hook" jq -e \
  '[.hooks.PreToolUse[] | select(.matcher == "mcp__telegram__.*") | .hooks[].command
    | select(test("/hooks/telegram-confirm\\.py \\|\\| .*exit 2; }$"))] | length == 1' "$PLUGIN/.claude/settings.json"
check "web-tool routing table in rules.md" bash -c \
  "grep -q '## Which internet tool' '$WS/core/rules.md' && \
   test \$(grep -cE '^\\| .* \\| (WebSearch|WebFetch|crawl4ai|agent-browser|perplexity-research|last30days)' '$WS/core/rules.md') -ge 6"
check "web-tool rule not duplicated on re-run" bash -c \
  "HOME='$FAKE_HOME' bash '$WS/kit/install-kit.sh' '$WS' '$FAKE_HOME/.claude-agent-testbot' >/dev/null 2>&1 \
   && test \$(grep -c '## Which internet tool' '$WS/core/rules.md') = 1"
check "TOOLS.md kit table has a row for every kit skill" bash -c \
  "grep -v '^#' '$WS/kit/manifest.tsv' | grep -v '^\$' | cut -f2 | \
   while read -r s; do sed -n '/^## Default kit/,\$p' '$WS/tools/TOOLS.md' | \
     grep -q \"^| \$s |\" || { echo \$s; exit 1; }; done"
check "TOOLS.md has no deep-research row, kit supersedes the base table" bash -c \
  "! grep -q '^| deep-research |' '$WS/tools/TOOLS.md' && \
   grep -q 'supersedes the .Skills installed. table' '$WS/tools/TOOLS.md'"
check "TOOLS.md has the later commands" bash -c \
  "grep -q 'agent-keys add' '$WS/tools/TOOLS.md' && grep -q 'agent-login' '$WS/tools/TOOLS.md'"
check "kit table not duplicated in TOOLS.md on re-run" bash -c \
  "HOME='$FAKE_HOME' bash '$WS/kit/install-kit.sh' '$WS' '$FAKE_HOME/.claude-agent-testbot' >/dev/null 2>&1 \
   && test \$(grep -c '^## Default kit' '$WS/tools/TOOLS.md') = 1 \
   && ! grep -q '^| deep-research |' '$WS/tools/TOOLS.md'"
check "default writing rules in rules.md" bash -c "grep -qx -- '- No emoji' '$WS/core/rules.md' && \
  grep -q '^- Living syntax: ' '$WS/core/rules.md' && \
  grep -q '^- Numbers and facts only with a source' '$WS/core/rules.md'"
check "no Russian typography rule for a non-Russian agent" \
  bash -c "! grep -q 'Russian typography' '$WS/core/rules.md'"
check "onboarding asks five questions: profile, links, goals, overrides, services" \
  python3 - "$WS" <<'PY'
import json, subprocess, sys
out = subprocess.run([sys.executable, f"{sys.argv[1]}/skills/onboard/onboard_slots.py", "list",
                      "--root", sys.argv[1]], capture_output=True, text=True, check=True).stdout
ids = [s["id"] for s in json.loads(out)]
assert ids == ["core/USER.md#profile", "core/USER.md#links", "core/USER.md#goals",
               "core/USER.md#overrides", "tools/TOOLS.md#services"], ids
PY
check "onboarding ends with the skippable self-check step" bash -c \
  "grep -q 'Проверим, что я умею' '$WS/skills/onboard/SKILL.md' && \
   grep -q 'skills/check/SKILL.md' '$WS/skills/onboard/SKILL.md' && \
   test -f '$WS/skills/check/SKILL.md' && test -x '$WS/kit/bin/agent-selfcheck'"
check "style defaults prefilled in USER.md" bash -c \
  "grep -q '^- One complete solution and the main trade-off' '$WS/core/USER.md' && \
   grep -q '^- Disagree with reasons' '$WS/core/USER.md'"
check "channel line filled by the installer" \
  grep -qx -- '- Telegram, text and voice -- primary' "$WS/core/USER.md"
check "keys folder filled by the installer" grep -qx -- "- Keys folder: $SEC" "$WS/tools/TOOLS.md"
check "kit copied into the workspace" test -f "$WS/kit/manifest.tsv"
check "every manifest skill is a symlink that resolves to SKILL.md" bash -c '
  while IFS=$'"'"'\t'"'"' read -r cat skill kind; do
    case "$cat" in ""|\#*) continue ;; esac
    [ -L "'"$WS"'/skills/$skill" ] || { echo "not a link: $skill"; exit 1; }
    [ "$kind" = upstream ] && continue
    [ -f "'"$WS"'/skills/$skill/SKILL.md" ] || { echo "no SKILL.md: $skill"; exit 1; }
  done < "'"$WS"'/kit/manifest.tsv"'
check "skill links are relative and stay inside the workspace" bash -c \
  "for l in '$WS'/skills/*; do [ -L \"\$l\" ] || continue; t=\$(readlink \"\$l\"); \
   case \"\$t\" in /*) exit 1 ;; esac; \
   case \"\$(readlink -f \"\$l\")\" in '$WS'/*) ;; *) exit 1 ;; esac; done"
check "kit has no template placeholders" bash -c "! grep -rn '{{[A-Z_]*}}' '$KIT/kit'"
check "kit skills carry no fleet paths" bash -c \
  "! grep -rnE 'claude-lab|shared/secrets' '$KIT/kit/skills'"
check "system and dev skills linked" bash -c \
  "for s in skill-finder agent-introspection learnings senior-brainstorm; do \
   test -f '$WS/skills/'\$s/SKILL.md || exit 1; done"
check "learnings ENGINE resolves to the installed engine and its tests" bash -c \
  "AGENT_WS='$WS' bash -c \"\$(grep -m1 '^ENGINE=' '$WS/skills/learnings/SKILL.md'); \
   test -f \\\"\\\$ENGINE\\\" && test -f \\\"\\\${ENGINE%.mjs}.test.mjs\\\"\""
check "agent.conf defines AGENT_WS and run-agent exports it" bash -c \
  "grep -q '^AGENT_WS=' '$KIT/server/templates/agent.conf.template' && \
   grep -qE 'set -a; \. .\\\$TG_AGENT_CONF' '$KIT/server/bin/run-agent.sh'"
check "every kit skill description says when to use it" bash -c '
  for f in '"$KIT"'/kit/skills/*/*/SKILL.md; do
    awk "/^---/{n++} n==1" "$f" | grep -qiE "use (it )?when|use for|когда" || { echo "$f"; exit 1; }
  done'
check "perplexity falls back to WebSearch without a key" \
  grep -q "WebSearch" "$KIT/kit/skills/research/perplexity-research/SKILL.md"
check "cal tool reads CAL_API_KEY from the environment" \
  grep -q "CAL_API_KEY" "$KIT/kit/skills/office/cal/cal"
check "cal tool parses (no bytecode written)" \
  python3 -c 'import ast,sys; ast.parse(open(sys.argv[1]).read())' "$KIT/kit/skills/office/cal/cal"
check "research and office skills linked" bash -c \
  "for s in perplexity-research agent-browser crawl4ai last30days gws cal; do \
   test -f '$WS/skills/'\$s/SKILL.md || exit 1; done"
V="$KIT/kit/versions.env"
vpin() { sed -n "s/^$1=//p" "$V" | tr -d '\r'; }
check "versions.env pins every third-party item" bash -c \
  "for k in AGENT_BROWSER_VERSION VERCEL_CLI_VERSION GWS_CLI_VERSION CRAWL4AI_VERSION \
   LAST30DAYS_REPO LAST30DAYS_COMMIT DOCTOR_BOT_TAG; do grep -Eq \"^\$k=.+\" '$V' || exit 1; done"
check "no stray UPSTREAM pin file" test ! -e "$KIT/kit/skills/research/last30days/UPSTREAM"
check "no version literals outside versions.env" bash -c \
  "! grep -rnE '(agent-browser@|gws-cli==|crawl4ai==|vercel@)[0-9]' \
   '$KIT/kit/install-kit.sh' '$KIT/kit/bin' '$KIT/kit/README.md'"
check "agent-browser config has the exact values" jq -e \
  '(.args | contains("--no-sandbox")) and .contentBoundaries == true
   and .maxOutput == 50000 and .idleTimeout == "15m"' "$KIT/kit/config/agent-browser.json"
check "onboard still a plain folder from core" test -f "$WS/skills/onboard/SKILL.md"
check "deep-research and the old gws wrapper are gone" bash -c \
  "[ ! -e '$WS/skills/deep-research' ] && ! grep -q GOOGLE_ACCESS_TOKEN -R '$WS/skills/' '$WS/kit/' 2>/dev/null"
check "a deep-research folder left by an older install is moved out of skills/" bash -c "
  mkdir -p '$WS/skills/deep-research/research-deep' && touch '$WS/skills/deep-research/research-deep/SKILL.md' \
  && HOME='$FAKE_HOME' bash '$WS/kit/install-kit.sh' '$WS' '$FAKE_HOME/.claude-agent-testbot' >/dev/null 2>&1 \
  && [ ! -e '$WS/skills/deep-research' ] \
  && ls -d '$WS'/skills-replaced/deep-research.* >/dev/null 2>&1"
check "re-running install-kit replaces a plain skill dir by a link and keeps the old one" bash -c "
  rm '$WS/skills/quick-reminders' && mkdir '$WS/skills/quick-reminders' \
  && HOME='$FAKE_HOME' bash '$WS/kit/install-kit.sh' '$WS' '$FAKE_HOME/.claude-agent-testbot' >/dev/null 2>&1 \
  && [ -L '$WS/skills/quick-reminders' ] && [ -f '$WS/skills/quick-reminders/SKILL.md' ] \
  && [ -n \"\$(ls -d '$WS'/skills-replaced/quick-reminders.* 2>/dev/null)\" ]"
check "agent-browser from npm, pinned, no root" \
  grep -q "npm install -g --prefix $FAKE_HOME/.local agent-browser@$(vpin AGENT_BROWSER_VERSION)" \
  "$FAKE_TOOLS_LOG"
check "agent-browser at the pinned version already there: npm not called" bash -c "
  : > '$WORK/ab.log' && FAKE_TOOLS_LOG='$WORK/ab.log' FAKE_AB_VERSION=$(vpin AGENT_BROWSER_VERSION) \
    HOME='$FAKE_HOME' bash '$WS/kit/install-kit.sh' '$WS' '$FAKE_HOME/.claude-agent-testbot' >/dev/null 2>&1 \
  && grep -q '^agent-browser --version' '$WORK/ab.log' && ! grep -q 'agent-browser@' '$WORK/ab.log'"
check "browsers download per user, never with system deps" bash -c \
  "grep -q '^agent-browser install\$' '$FAKE_TOOLS_LOG' && ! grep -q 'with-deps' '$FAKE_TOOLS_LOG'"
check "missing browser libraries: a warning naming prepare-server, install goes on" bash -c "
  out=\$(FAKE_LDCONFIG_EMPTY=1 HOME='$FAKE_HOME' bash '$WS/kit/install-kit.sh' '$WS' '$FAKE_HOME/.claude-agent-testbot' 2>&1 >/dev/null) \
  && grep -q 'system libraries missing: libnss3.so' <<< \"\$out\" \
  && grep -q 'libatomic.so.1' <<< \"\$out\" \
  && grep -q 'prepare-server.sh' <<< \"\$out\""
check "browser libraries present: no warning" bash -c "
  ! HOME='$FAKE_HOME' bash '$WS/kit/install-kit.sh' '$WS' '$FAKE_HOME/.claude-agent-testbot' 2>&1 >/dev/null \
  | grep -q 'system libraries missing'"
check "python tools from pipx, pinned" bash -c \
  "grep -q 'pipx install --force gws-cli==$(vpin GWS_CLI_VERSION)' '$FAKE_TOOLS_LOG' && \
  grep -q 'pipx install --force crawl4ai==$(vpin CRAWL4AI_VERSION)' '$FAKE_TOOLS_LOG' && \
  grep -q 'pipx install --force yt-dlp' '$FAKE_TOOLS_LOG'"
check "last30days cloned at the pinned commit and linked" bash -c \
  "grep -q 'git clone $(vpin LAST30DAYS_REPO)' '$FAKE_TOOLS_LOG' && \
   grep -q 'checkout $(vpin LAST30DAYS_COMMIT)' '$FAKE_TOOLS_LOG' && \
   grep -q 'description: upstream' '$WS/skills/last30days/SKILL.md'"
# Fakes on PATH ($WORK/bin) do not answer --version with the pin, so gates may FAIL here:
# only the report and the HOME confinement are checked (exit code ignored by design).
check "smoke-kit writes a report and stays inside its HOME" bash -c "
  R=\$(mktemp '$WORK/smoke.XXXX.md') && SH=\$(mktemp -d '$WORK/smokehome.XXXX') \
  && { SMOKE_HOME=\"\$SH\" SMOKE_SKIP_SEARCH=1 FAKE_TOOLS_LOG=\"\$SH/tools.log\" \
       bash '$KIT/scripts/smoke-kit.sh' \"\$R\" >/dev/null 2>&1 || true; } \
  && grep -q '| Check | Result | Detail |' \"\$R\" && grep -q '| kit install | ok |' \"\$R\" \
  && [ -d \"\$SH/ws/kit\" ]"
check "missing pin skips the item instead of installing it unpinned" bash -c "
  W=\$(mktemp -d '$WORK/nopin.XXXX') && mkdir -p \"\$W/ws\" \"\$W/kit\" \"\$W/home\" \
  && cp -R '$KIT/kit/.' \"\$W/kit/\" && sed -i '/^CRAWL4AI_VERSION=/d' \"\$W/kit/versions.env\" \
  && HOME=\"\$W/home\" FAKE_TOOLS_LOG=\"\$W/tools.log\" \
     bash \"\$W/kit/install-kit.sh\" \"\$W/ws\" \"\$W/cfg\" > \"\$W/log\" 2>&1 \
  && ! grep -q 'crawl4ai==' \"\$W/tools.log\" && grep -q 'pipx install --force yt-dlp' \"\$W/tools.log\" \
  && grep -q 'crawl4ai: no pinned version' \"\$W/log\""
check "browser setup steps run after install" bash -c \
  "grep -qx 'agent-browser install' '$FAKE_TOOLS_LOG' && grep -qx 'crawl4ai-setup ' '$FAKE_TOOLS_LOG'"
check "quiet steps keep their output in the install log" bash -c "
  L='$FAKE_HOME/.local/state/agent-kit/install-kit.log' \
  && grep -q '^== .* agent-browser install\$' \"\$L\" && grep -q '^== exit 0\$' \"\$L\""
check "failed quiet step: exit code in the log, warning points to it" bash -c "
  W='$WORK/faillog'; mkdir -p \"\$W/ws\" \
  && FAKE_TOOLS_FAIL=1 HOME=\"\$W/home\" \
     bash '$KIT/kit/install-kit.sh' \"\$W/ws\" \"\$W/cfg\" > \"\$W/out\" 2>&1 \
  && L=\"\$W/home/.local/state/agent-kit/install-kit.log\" \
  && grep -q '^== exit 1\$' \"\$L\" \
  && grep -q \"details of the warnings above: \$L\" \"\$W/out\""
check "agent-browser safety config installed" \
  jq -e '.contentBoundaries == true and .maxOutput == 50000' "$FAKE_HOME/.agent-browser/config.json"
check "kit plugins installed into the agent's config dir" bash -c \
  "for p in superpowers@claude-plugins-official \
   vercel@claude-plugins-official; do grep -q \"plugin install \$p\" '$FAKE_CLAUDE_LOG' || exit 1; done; \
   ! grep -q 'document-skills' '$FAKE_CLAUDE_LOG' && \
   ! grep -q 'marketplace add anthropics/skills' '$FAKE_CLAUDE_LOG'"
check "rerun on the same workspace keeps last30days upstream, no second clone" bash -c "
  n=\$(grep -c 'git clone' '$FAKE_TOOLS_LOG') \
  && HOME='$FAKE_HOME' bash '$WS/kit/install-kit.sh' '$WS' '$FAKE_HOME/.claude-agent-testbot' >/dev/null 2>&1 \
  && [ \"\$(grep -c 'git clone' '$FAKE_TOOLS_LOG')\" = \"\$n\" ] \
  && grep -q ' fetch' '$FAKE_TOOLS_LOG' \
  && grep -q 'description: upstream' '$WS/skills/last30days/SKILL.md'"
check "existing agent-browser config is preserved on rerun" bash -c "
  echo '{\"marker\":1}' > '$FAKE_HOME/.agent-browser/config.json' \
  && HOME='$FAKE_HOME' bash '$WS/kit/install-kit.sh' '$WS' '$FAKE_HOME/.claude-agent-testbot' >/dev/null 2>&1 \
  && jq -e '.marker == 1 and (has(\"maxOutput\") | not)' '$FAKE_HOME/.agent-browser/config.json'"
check "unpinned last30days is never linked; a failed attempt does not block the rerun" bash -c "
  W='$WORK/pin'; mkdir -p \"\$W/ws\" \
  && FAKE_GIT_CHECKOUT_FAIL=1 HOME='$WORK/pin-home' bash '$KIT/kit/install-kit.sh' \"\$W/ws\" \"\$W/cfg\" >/dev/null 2>&1 \
  && grep -q 'Not installed yet' \"\$W/ws/skills/last30days/SKILL.md\" \
  && [ ! -e \"\$W/ws/kit/vendor/last30days\" ] \
  && HOME='$WORK/pin-home' bash '$KIT/kit/install-kit.sh' \"\$W/ws\" \"\$W/cfg\" >/dev/null 2>&1 \
  && grep -q 'description: upstream' \"\$W/ws/skills/last30days/SKILL.md\""
check "install-kit without core/rules.md and tools/TOOLS.md warns and still succeeds" bash -c "
  W='$WORK/norules'; mkdir -p \"\$W/ws\" \
  && HOME='$WORK/norules-home' bash '$KIT/kit/install-kit.sh' \"\$W/ws\" \"\$W/cfg\" > \"\$W/log\" 2>&1 \
  && grep -q 'no .*core/rules.md: web-tool rule skipped' \"\$W/log\" \
  && grep -q 'no .*tools/TOOLS.md: kit tool map skipped' \"\$W/log\" \
  && [ ! -e \"\$W/ws/core/rules.md\" ] && [ -L \"\$W/ws/skills/quick-reminders\" ]"
check "failed clone leaves no temp dir behind" bash -c "
  ! ls -d \"$WORK/pin/ws/kit/vendor\"/.last30days.* >/dev/null 2>&1"
check "checkout ok but HEAD is not the pin: stub stays, nothing linked to vendor" bash -c "
  W='$WORK/pin2'; mkdir -p \"\$W/ws\" \
  && FAKE_GIT_HEAD=deadbeef HOME='$WORK/pin2-home' bash '$KIT/kit/install-kit.sh' \"\$W/ws\" \"\$W/cfg\" >/dev/null 2>&1 \
  && grep -q 'Not installed yet' \"\$W/ws/skills/last30days/SKILL.md\" \
  && [ ! -e \"\$W/ws/kit/vendor/last30days\" ] \
  && ! ls -d \"\$W/ws/kit/vendor\"/.last30days.* >/dev/null 2>&1"
check "rerun over a vendor checkout that moved off the pin: link falls back to the stub" bash -c "
  W='$WORK/pin3'; mkdir -p \"\$W/ws\" \
  && HOME='$WORK/pin3-home' bash '$KIT/kit/install-kit.sh' \"\$W/ws\" \"\$W/cfg\" >/dev/null 2>&1 \
  && grep -q 'description: upstream' \"\$W/ws/skills/last30days/SKILL.md\" \
  && FAKE_GIT_HEAD=deadbeef HOME='$WORK/pin3-home' bash '$KIT/kit/install-kit.sh' \"\$W/ws\" \"\$W/cfg\" >\"\$W/log\" 2>&1 \
  && grep -q 'Not installed yet' \"\$W/ws/skills/last30days/SKILL.md\" \
  && grep -q 'WARN: last30days' \"\$W/log\""
check "superpowers installed into the agent's config dir" bash -c \
  "grep -qx '$FAKE_HOME/.claude-agent-testbot plugin marketplace add anthropics/claude-plugins-official' \
     '$FAKE_CLAUDE_LOG' && \
   grep -qx '$FAKE_HOME/.claude-agent-testbot plugin install superpowers@claude-plugins-official' \
     '$FAKE_CLAUDE_LOG'"
check "plugin sees workspace skills" test -f "$PLUGIN/.claude/skills/onboard/SKILL.md"
check "language rules installed" test -f "$FAKE_HOME/.claude-agent-testbot/rules/python.md"
check "plugin CLAUDE.md has raw HTML rule" grep -q "RAW HTML" "$PLUGIN/CLAUDE.md"
check "claude config: bypass prompt skipped" jq -e '.skipDangerousModePermissionPrompt' \
  "$FAKE_HOME/.claude-agent-testbot/settings.json"
check "claude config: plugin dir trusted" jq -e \
  --arg p "$PLUGIN" '.projects[$p].hasTrustDialogAccepted' "$FAKE_HOME/.claude-agent-testbot/.claude.json"
check "claude config: external CLAUDE.md imports pre-approved" jq -e --arg p "$PLUGIN" \
  '.projects[$p] | .hasClaudeMdExternalIncludesApproved and .hasClaudeMdExternalIncludesWarningShown' \
  "$FAKE_HOME/.claude-agent-testbot/.claude.json"
# snapshot.sh turns the agent home into a git repo within the first hour; Claude Code
# then keys trust on the repo root, so it must be pre-approved too.
check "claude config: agent home (snapshot repo root) trusted" jq -e --arg p "$(dirname "$WS")" \
  '.projects[$p] | .hasTrustDialogAccepted and .hasClaudeMdExternalIncludesApproved
     and .hasClaudeMdExternalIncludesWarningShown' \
  "$FAKE_HOME/.claude-agent-testbot/.claude.json"
check "server cron dry-run" bash "$KIT/server/cron/install-cron.sh" "$WS" --dry-run
check "core cron dry-run" bash "$KIT/core/cron/install-cron.sh" "$WS" --dry-run

# Fake crontab: `-l` fails like the real one for a user who has no crontab yet.
FAKE_BIN="$WORK/fakebin"
mkdir -p "$FAKE_BIN"
cat > "$FAKE_BIN/crontab" <<'SH'
#!/usr/bin/env bash
case "$1" in
  -l) [ -f "$FAKE_CRONTAB_FILE" ] || { echo "no crontab for $(id -un)" >&2; exit 1; }
      cat "$FAKE_CRONTAB_FILE" ;;
  -) cat > "$FAKE_CRONTAB_FILE" ;;
esac
SH
chmod +x "$FAKE_BIN/crontab"
install_both_crons() {
  PATH="$FAKE_BIN:$PATH" FAKE_CRONTAB_FILE="$WORK/crontab.txt" \
    bash "$KIT/core/cron/install-cron.sh" "$WS" &&
  PATH="$FAKE_BIN:$PATH" FAKE_CRONTAB_FILE="$WORK/crontab.txt" \
    bash "$KIT/server/cron/install-cron.sh" "$WS"
}
check "cron installs into an empty crontab" install_both_crons
check "crontab got both blocks" test "$(grep -c ' START$' "$WORK/crontab.txt" 2>/dev/null)" = 2
cp "$WORK/crontab.txt" "$WORK/crontab.once" 2>/dev/null || true
check "cron re-install keeps one copy of each block" install_both_crons
check "crontab unchanged by re-install" diff -q "$WORK/crontab.once" "$WORK/crontab.txt"

for unit in agent ratewatch; do
  out="$WORK/$unit.service"
  if (set -a; . "$WS/agent.conf"; RUN_USER=u RUN_GROUP=g USER_HOME="$FAKE_HOME" \
      python3 "$KIT/scripts/render-template.py" "$KIT/server/systemd/$unit.service.template" "$out"); then
    check "$unit unit renders without placeholders" bash -c "! grep -q '{{' '$out'"
  else
    bad "$unit unit renders"
  fi
done
# The watchdog must come back on a plain start of the agent after a manual stop:
# Requires= alone leaves it dead, WantedBy=<agent>.service pulls it in again.
WATCH_UNIT="$WORK/ratewatch.service"
AGENT_UNIT_NAME="$(set -a; . "$WS/agent.conf"; echo "$AGENT_NAME-agent.service")"
check "ratewatch is wanted by the agent unit" grep -qx "WantedBy=$AGENT_UNIT_NAME" "$WATCH_UNIT"
check "ratewatch is not tied to multi-user.target" bash -c "! grep -q 'multi-user.target' '$WATCH_UNIT'"
check "ratewatch SIGTERM exit counts as success" grep -qx "SuccessExitStatus=143" "$WATCH_UNIT"
check "installer re-enables ratewatch (drops the old wants link)" \
  grep -qF 'systemctl reenable "$UNIT_WATCH"' "$KIT/install-server.sh"

# Interactive run with systemd on and no passwordless sudo: the installer must not
# stop at a sudo password prompt; it leaves the units on disk and prints the commands.
# Skipped as root: there the installer would really install the units.
if [ "$(id -u)" = "0" ]; then
  echo "  skip sudo fallback (running as root)"
else
  SUDO_HOME="$WORK/home-sudo"
  mkdir -p "$SUDO_HOME" "$WORK/sudobin"
  printf '%s\n' '#!/usr/bin/env bash' 'echo "$*" >> "$FAKE_SUDO_LOG"' 'exit 1' \
    > "$WORK/sudobin/sudo"
  chmod +x "$WORK/sudobin/sudo"
  : > "$WORK/sudo.log"
  if HOME="$SUDO_HOME" PATH="$WORK/sudobin:$PATH" FAKE_SUDO_LOG="$WORK/sudo.log" \
     TG_AGENT_TEST_SKIP_GETME=1 TG_AGENT_TEST_SKIP_BUN=1 TG_AGENT_BOT_TOKEN="$DUMMY_TOKEN" \
     AGENT_NAME=sudobot OWNER_CHAT_ID="$OWNER" TIMEZONE=UTC WEBHOOK_PORT=$((PORT + 2)) \
     BASE_DIR="$SUDO_HOME/agents" timeout 120 bash "$KIT/install-server.sh" --no-cron --no-live-test \
     < /dev/null > "$WORK/install-sudo.log" 2>&1; then
    ok "installer without passwordless sudo exits 0"
  else
    bad "installer without passwordless sudo exits 0 (log below)"
    tail -20 "$WORK/install-sudo.log"
  fi
  SUDO_UNITS="$SUDO_HOME/agents/sudobot/.claude/systemd"
  check "sudo only probed non-interactively" bash -c \
    "test -s '$WORK/sudo.log' && ! grep -qv '^-n ' '$WORK/sudo.log'"
  check "units kept in the workspace" test -f "$SUDO_UNITS/sudobot-agent.service" -a \
    -f "$SUDO_UNITS/sudobot-ratewatch.service"
  check "printed install command points at the kept units" \
    grep -qF "$SUDO_UNITS/sudobot-agent.service" "$WORK/install-sudo.log"
fi

echo "== 4c. keys: re-install, invalid and empty values"
# keys_install HOME LOG [VAR=value ...]: installer run into HOME with the extra env.
keys_install() {
  local home="$1" log="$2"; shift 2
  mkdir -p "$home"
  env "$@" HOME="$home" TG_AGENT_NONINTERACTIVE=1 TG_AGENT_TEST_SKIP_GETME=1 \
    TG_AGENT_TEST_SKIP_BUN=1 TG_AGENT_BOT_TOKEN="$DUMMY_TOKEN" AGENT_NAME=keysbot \
    OWNER_CHAT_ID="$OWNER" OPERATOR_NAME="Test Owner" TIMEZONE=UTC WEBHOOK_PORT=18091 \
    BASE_DIR="$home/agents" \
    bash "$KIT/install-server.sh" --no-systemd --no-cron --no-live-test > "$log" 2>&1
}
KH="$WORK/keyshome"
check "keys install: first run" keys_install "$KH" "$WORK/keys1.log" \
  TG_AGENT_KEY_CAL=cal_test_123 TG_AGENT_KEY_BRAVE=brave_test_1
check "keys install: re-run with a new brave value and an empty jina" keys_install "$KH" \
  "$WORK/keys2.log" TG_AGENT_KEY_BRAVE=brave_new_2 TG_AGENT_KEY_JINA=
KSEC="$KH/.config/tg-agent/keysbot"
check "re-install keeps the earlier key, one line per name" bash -c \
  "[ \"\$(grep -c '^CAL_API_KEY=' '$KSEC/keys.env')\" = 1 ] && grep -qx 'CAL_API_KEY=\"cal_test_123\"' '$KSEC/keys.env'"
check "re-install: env value wins per name, once" bash -c \
  "[ \"\$(grep -c '^BRAVE_API_KEY=' '$KSEC/keys.env')\" = 1 ] && grep -qx 'BRAVE_API_KEY=\"brave_new_2\"' '$KSEC/keys.env'"
check "re-install: keys.env mode 600" test "$(stat -c %a "$KSEC/keys.env")" = 600
check "empty TG_AGENT_KEY_* is skipped" bash -c "! grep -q '^JINA_API_KEY' '$KSEC/keys.env'"
BAD_VALUE='bad$value'
keys_install_fails() { ! keys_install "$@"; }
check "invalid TG_AGENT_KEY_* fails the installer" keys_install_fails "$WORK/badhome" \
  "$WORK/keysbad.log" "TG_AGENT_KEY_CAL=$BAD_VALUE"
check "invalid key value never printed" bash -c "! grep -qF 'bad\$value' '$WORK/keysbad.log' && \
  grep -q 'TG_AGENT_KEY_CAL' '$WORK/keysbad.log'"

# TG_AGENT_KEY_* is derived from the service id; the old TRANSCRIPT name stays an alias.
keys_install "$WORK/trhome" "$WORK/keystr.log" TG_AGENT_KEY_TRANSCRIPTAPI=tr_test_1 \
  TG_AGENT_KEY_GROQ=gsk_derived_1 || true
check "TG_AGENT_KEY_TRANSCRIPTAPI lands as TRANSCRIPT_API_KEY" \
  grep -qx 'TRANSCRIPT_API_KEY="tr_test_1"' "$WORK/trhome/.config/tg-agent/keysbot/keys.env"
check "TG_AGENT_KEY_GROQ lands as GROQ_API_KEY" \
  grep -qx 'GROQ_API_KEY="gsk_derived_1"' "$WORK/trhome/.config/tg-agent/keysbot/keys.env"
keys_install "$WORK/tralias" "$WORK/keystr2.log" TG_AGENT_KEY_TRANSCRIPT=tr_alias_1 || true
check "old TG_AGENT_KEY_TRANSCRIPT alias still accepted" \
  grep -qx 'TRANSCRIPT_API_KEY="tr_alias_1"' "$WORK/tralias/.config/tg-agent/keysbot/keys.env"
# A bad value is caught in preflight, before the existing workspace is moved aside.
baks_before="$(ls -d "$KH"/agents/keysbot.bak_* "$KH"/.config/tg-agent/keysbot.bak_* 2>/dev/null | wc -l)"
keys_install_fails "$KH" "$WORK/keysbad2.log" "TG_AGENT_KEY_CAL=$BAD_VALUE" || true
check "bad key on a reinstall leaves the workspace and secrets in place" bash -c \
  "[ -f '$KH/agents/keysbot/.claude/agent.conf' ] && [ -f '$KSEC/keys.env' ] && \
   [ \"\$(ls -d '$KH'/agents/keysbot.bak_* '$KH'/.config/tg-agent/keysbot.bak_* 2>/dev/null | wc -l)\" = $baks_before ]"
check "bad key on a reinstall is refused with its variable name" \
  grep -q 'TG_AGENT_KEY_CAL' "$WORK/keysbad2.log"
# An agent installed before keys.env kept the Groq key in channel.conf: carry it over.
GH_OLD="$WORK/groqhome"
keys_install "$GH_OLD" "$WORK/groq1.log" || true
GSEC="$GH_OLD/.config/tg-agent/keysbot"
printf 'GROQ_API_KEY="gsk_old_conf"\n' >> "$GSEC/channel.conf"
keys_install "$GH_OLD" "$WORK/groq2.log" || true
check "reinstall migrates GROQ_API_KEY from the old channel.conf into keys.env" \
  grep -qx 'GROQ_API_KEY="gsk_old_conf"' "$GSEC/keys.env"
check "migrated groq key enables voice" jq -e '.voice.provider == "groq"' \
  "$GH_OLD/agents/keysbot/.claude/state/telegram/config.json"
keys_install "$GH_OLD" "$WORK/groq3.log" TG_AGENT_KEY_GROQ=gsk_fresh_9 || true
check "an explicit groq key beats the old channel.conf one" bash -c \
  "grep -qx 'GROQ_API_KEY=\"gsk_fresh_9\"' '$GSEC/keys.env' && \
   [ \"\$(grep -c '^GROQ_API_KEY=' '$GSEC/keys.env')\" = 1 ]"
# A second agent takes the owner answers and the skill keys from the first one.
SB="$WORK/siblinghome"
sib_install() {  # sib_install LOG [VAR=value ...]
  local log="$1"; shift
  mkdir -p "$SB"
  env "$@" HOME="$SB" TG_AGENT_NONINTERACTIVE=1 TG_AGENT_TEST_SKIP_GETME=1 \
    TG_AGENT_TEST_SKIP_BUN=1 TG_AGENT_BOT_TOKEN="$DUMMY_TOKEN" BASE_DIR="$SB/agents" \
    bash "$KIT/install-server.sh" --no-systemd --no-cron --no-live-test > "$log" 2>&1
}
check "sibling: first agent installed" sib_install "$WORK/sib1.log" AGENT_NAME=firstbot \
  OWNER_CHAT_ID="$OWNER" OPERATOR_NAME="Test Owner" OPERATOR_ADDRESS="Boss" \
  TIMEZONE=Asia/Makassar LANGUAGE=Russian VOICE_LANG=ru WEBHOOK_PORT=18092 \
  TG_AGENT_KEY_CAL=cal_sib_1 TG_AGENT_KEY_GROQ=gsk_sib_1
check "sibling: second agent needs only its own answers" sib_install "$WORK/sib2.log" \
  AGENT_NAME=secondbot TG_AGENT_FROM_AGENT=firstbot WEBHOOK_PORT=18093
S2="$SB/agents/secondbot/.claude"
check "sibling: owner, Telegram ID and timezone taken" bash -c \
  "grep -qx 'OWNER_CHAT_ID=\"$OWNER\"' '$S2/agent.conf' && grep -qx 'OPERATOR_NAME=\"Test Owner\"' '$S2/agent.conf' \
   && grep -qx 'TZ=\"Asia/Makassar\"' '$S2/agent.conf'"
check "sibling: address and language taken into USER.md" bash -c \
  "grep -qx '\*\*Address as:\*\* Boss' '$S2/core/USER.md' && grep -q '^\*\*Language:\*\* Russian to operator' '$S2/core/USER.md'"
check "sibling: voice language and groq voice taken" jq -e \
  '.voice.language == "ru" and .voice.provider == "groq"' "$S2/state/telegram/config.json"
check "sibling: keys.env copied, mode 600, values never printed" bash -c \
  "cmp -s '$SB/.config/tg-agent/firstbot/keys.env' '$SB/.config/tg-agent/secondbot/keys.env' \
   && [ \"\$(stat -c %a '$SB/.config/tg-agent/secondbot/keys.env')\" = 600 ] \
   && ! grep -qE 'cal_sib_1|gsk_sib_1' '$WORK/sib2.log' && grep -q 'taking the skill keys from firstbot' '$WORK/sib2.log'"
check "sibling: an env value still wins over the first agent" sib_install "$WORK/sib3.log" \
  AGENT_NAME=thirdbot TG_AGENT_FROM_AGENT=firstbot TIMEZONE=UTC WEBHOOK_PORT=18094
check "sibling: env timezone kept" grep -qx 'TZ="UTC"' "$SB/agents/thirdbot/.claude/agent.conf"
sib_fails() { ! sib_install "$@"; }
check "sibling: unknown TG_AGENT_FROM_AGENT stops the installer" sib_fails "$WORK/sib4.log" \
  AGENT_NAME=fourthbot TG_AGENT_FROM_AGENT=nosuchbot WEBHOOK_PORT=18095
check "sibling: the stop names the variable" grep -q "TG_AGENT_FROM_AGENT: no other agent 'nosuchbot'" "$WORK/sib4.log"
check "sibling: TG_AGENT_FROM_AGENT=none takes nothing" sib_fails "$WORK/sib5.log" \
  AGENT_NAME=fifthbot TG_AGENT_FROM_AGENT=none WEBHOOK_PORT=18096
check "sibling: unattended run without TG_AGENT_FROM_AGENT takes nothing" sib_fails "$WORK/sib6.log" \
  AGENT_NAME=sixthbot WEBHOOK_PORT=18097
check "sibling: nothing taken means the owner ID is missing" bash -c \
  "grep -q 'owner ID must be a positive number' '$WORK/sib5.log' && grep -q 'owner ID must be a positive number' '$WORK/sib6.log'"
check "sibling: reinstalling the second agent keeps its own keys" sib_install "$WORK/sib7.log" \
  AGENT_NAME=secondbot TG_AGENT_FROM_AGENT=firstbot WEBHOOK_PORT=18093 TG_AGENT_KEY_CAL=cal_own_2
check "sibling: own keys.env from .bak_ wins over the first agent's" bash -c \
  "grep -qx 'CAL_API_KEY=\"cal_own_2\"' '$SB/.config/tg-agent/secondbot/keys.env' \
   && grep -q 'carrying keys.env over' '$WORK/sib7.log' && ! grep -q 'taking the skill keys' '$WORK/sib7.log'"
check "sibling: a path in TG_AGENT_FROM_AGENT is refused" sib_fails "$WORK/sib8.log" \
  AGENT_NAME=eighthbot TG_AGENT_FROM_AGENT=../agents/firstbot WEBHOOK_PORT=18098
# Interactive: the question finds the first agent, a .bak_ leftover is skipped,
# and a login the Linux user already has is not offered again.
cp -a "$SB/agents/firstbot" "$SB/agents/aaa.bak_20000101_000000"
sed -i 's/^OPERATOR_NAME=.*/OPERATOR_NAME="Wrong Owner"/' "$SB/agents/aaa.bak_20000101_000000/.claude/agent.conf"
cat > "$WORK/fake-agent-login" <<'PYEOF'
import sys
if sys.argv[1:] == ["status"]:
    print("google  logged in\ngithub  -\nvercel  -")
PYEOF
# sib_interactive NAME FIRST_ANSWER LOG: installer with answers on stdin, no NONINTERACTIVE.
sib_interactive() {
  { printf '%s\n' "$2"; printf '\n%.0s' {1..60}; } | env -u TG_AGENT_NONINTERACTIVE HOME="$SB" \
    TG_AGENT_TEST_SKIP_GETME=1 TG_AGENT_TEST_SKIP_BUN=1 TG_AGENT_BOT_TOKEN="$DUMMY_TOKEN" \
    TG_AGENT_TEST_AGENT_LOGIN="$WORK/fake-agent-login" BASE_DIR="$SB/agents" AGENT_NAME="$1" \
    WEBHOOK_PORT="$4" bash "$KIT/install-server.sh" --no-systemd --no-cron --no-live-test > "$3" 2>&1
}
check "sibling: interactive Enter on [Y/n] installs" sib_interactive interbot "" "$WORK/sib9.log" 18099
check "sibling: interactive run takes from the first agent, skips the .bak_ leftover" bash -c \
  "grep -qx 'OPERATOR_NAME=\"Test Owner\"' '$SB/agents/interbot/.claude/agent.conf' \
   && grep -q 'taken from firstbot' '$WORK/sib9.log'"
check "installer skips logins the Linux user already has" bash -c \
  "grep -q 'google: already logged in' '$WORK/sib9.log' && grep -q 'later: .*agent-login github' '$WORK/sib9.log' \
   && ! grep -q 'later: .*agent-login google' '$WORK/sib9.log'"
check "sibling: Telegram account question defaults to No" \
  grep -q 'later: .*agent-telegram setup' "$WORK/sib9.log"
sib_interactive ninthbot no "$WORK/sib10.log" 18100 || true
check "sibling: interactive answer 'no' takes nothing" bash -c "! grep -q 'taken from' '$WORK/sib10.log'"
check "--no-systemd banner: no systemctl hint, manual start shown" bash -c \
  "! grep -q 'systemctl status' '$WORK/keys1.log' && grep -q 'run-agent.sh' '$WORK/keys1.log'"
check "banner prints add-keys with the SECRETS_DIR prefix" \
  grep -q "SECRETS_DIR='$KSEC' AGENT_NAME='keysbot'" "$WORK/keys2.log"
# run-agent's LAUNCH_CMD prefix, run for real: keys.env must reach the pane's environment.
launch_prefix_env() {
  local dir="$1" with_keys="$2"
  mkdir -p "$dir"
  printf 'AGENT_X=from_conf\n' > "$dir/agent.conf"; : > "$dir/channel.conf"
  [ "$with_keys" = 1 ] && printf 'CAL_API_KEY="cal_behaviour_1"\n' > "$dir/keys.env"
  bash -c "
    keys_conf() { echo '$dir/keys.env'; }
    TG_AGENT_CONF='$dir/agent.conf'; CHANNEL_CONF='$dir/channel.conf'
    $(sed -n '/^KEYS_CONF=/,/^LAUNCH_CMD+=\"; set +a\"/p' "$KIT/server/bin/run-agent.sh")
    env -i PATH=\"\$PATH\" bash -c \"\$LAUNCH_CMD; env\"" 
}
check "run-agent LAUNCH_CMD exports keys.env values" bash -c \
  "KIT='$KIT'; $(declare -f launch_prefix_env); launch_prefix_env '$WORK/launch1' 1 | grep -qx 'CAL_API_KEY=cal_behaviour_1'"
check "run-agent LAUNCH_CMD still exports agent.conf" bash -c \
  "KIT='$KIT'; $(declare -f launch_prefix_env); launch_prefix_env '$WORK/launch2' 1 | grep -qx 'AGENT_X=from_conf'"
check "run-agent LAUNCH_CMD works without keys.env" bash -c \
  "KIT='$KIT'; $(declare -f launch_prefix_env); launch_prefix_env '$WORK/launch3' 0 | grep -qx 'AGENT_X=from_conf'"
# DM inbox mode is exported to the plugin only when the watchers can run, and
# a watcher that cannot start makes run-agent exit instead of running unwatched.
dm_mode_env() {  # dm_mode_env WATCHER_PATH DM_CHAT_IDS -> pane env after LAUNCH_CMD
  local watcher="$1" ids="$2"
  bash -c "
    WATCHER='$watcher'; DM_CHAT_IDS='$ids'; DM_STATE_DIR=/x; DM_INBOX=0; LAUNCH_CMD=':'
    $(sed -n '/^log() {/p; /^dm_chat_list() {/p; /^dm_inbox_preflight() {/,/^}/p; /^if dm_inbox_preflight; then/,/^fi/p' \
        "$KIT/server/bin/run-agent.sh")
    echo DM_INBOX=\$DM_INBOX
    env -i PATH=\"\$PATH\" bash -c \"\$LAUNCH_CMD; env\"" 2>&1
}
touch "$WORK/fake-watcher.sh"
check "run-agent: inbox mode exported when the watcher and chat ids exist" bash -c \
  "KIT='$KIT'; $(declare -f dm_mode_env); out=\$(dm_mode_env '$WORK/fake-watcher.sh' '111,222'); \
   grep -qx DM_INBOX=1 <<<\"\$out\" && grep -qx TELEGRAM_DM_DELIVERY_MODE=inbox <<<\"\$out\""
check "run-agent: no inbox mode when the watcher file is missing" bash -c \
  "KIT='$KIT'; $(declare -f dm_mode_env); out=\$(dm_mode_env '$WORK/no-such-watcher.sh' '111'); \
   grep -qx DM_INBOX=0 <<<\"\$out\" && ! grep -q TELEGRAM_DM_DELIVERY_MODE <<<\"\$out\" \
   && grep -q 'DM inbox mode off' <<<\"\$out\""
check "run-agent: no inbox mode when no valid chat id is configured" bash -c \
  "KIT='$KIT'; $(declare -f dm_mode_env); out=\$(dm_mode_env '$WORK/fake-watcher.sh' ' , '); \
   grep -qx DM_INBOX=0 <<<\"\$out\" && ! grep -q TELEGRAM_DM_DELIVERY_MODE <<<\"\$out\""
check "run-agent: a failed watcher start is fatal, never swallowed" bash -c \
  "! grep -qE 'start_watchers \|\| (true|WATCHER_PIDS=)' '$KIT/server/bin/run-agent.sh' \
   && [ \"\$(grep -c 'start_watchers || { log \"FATAL' '$KIT/server/bin/run-agent.sh')\" = 2 ]"
check "run-agent: watchers get the owner alert command" \
  grep -q 'MULTICHAT_ALERT_CMD="\$ALERT_CMD"' "$KIT/server/bin/run-agent.sh"
check "installer puts ~/.local/bin on PATH before the login step" bash -c \
  "awk '/export PATH=\"\\\$HOME\\/.local\\/bin:\\\$PATH\"/{p=NR} /Log in to \\\$svc now/{l=NR} END{exit !(p && l && p<l)}' '$KIT/install-server.sh'"

echo "== 4d. update.sh"
# Owner data that an update must never touch, and a stale plugin file it must replace.
echo "UPDATE-MARKER-USER" >> "$WS/core/USER.md"
echo "UPDATE_MARKER_KEY=keep" >> "$SEC/keys.env"
echo "stale" > "$PLUGIN/STALE-FILE"
echo "local" > "$PLUGIN/.env"
# Servers added after install (install-fleet, skill packs, by hand) must survive an update;
# the kit's own dashi-channel entry is always taken from the new build.
jq '.mcpServers += {"gbrain-recall": {"type": "http", "url": "http://127.0.0.1:1/mcp"},
    "notebooklm": {"command": "nlm"}} | .mcpServers["dashi-channel"].args = ["stale"]' \
  "$PLUGIN/.mcp.json" > "$WORK/mcp.tmp" && mv "$WORK/mcp.tmp" "$PLUGIN/.mcp.json"
user_sum="$(sha256sum "$WS/core/USER.md" | cut -d' ' -f1)"
# An agent installed before cross-surface memory: old workspace settings with an owner's
# own key, no task list.
jq '(.hooks.Stop[].hooks[] | select(.command | test("cross-surface"))).command
      = "$CLAUDE_PROJECT_DIR/.claude/hooks/write-handoff.sh"
    | .hooks.UserPromptSubmit[].hooks |= map(select(.command | test("cross-surface") | not))
    | .env.OWNER_MARK = "keep"' "$WS/settings.json" > "$WORK/ws-settings.tmp" \
  && mv "$WORK/ws-settings.tmp" "$WS/settings.json"
rm -f "$WS/core/hot/tasks.md"
echo "- owner task" > "$WORK/owner-tasks.md"
run_update() {  # run_update LOG ARGS...
  local log="$1"; shift
  HOME="$FAKE_HOME" TG_AGENT_TEST_SKIP_BUN=1 KIT_SKIP_DEPS=1 bash "$KIT/update.sh" "$@" > "$log" 2>&1
}
if run_update "$WORK/update1.log" --no-pull --no-restart --ws "$WS"; then
  ok "update.sh runs"
else
  bad "update.sh runs (log below)"; tail -5 "$WORK/update1.log"
fi
check "update: plugin rebuilt" test ! -e "$PLUGIN/STALE-FILE"
check "update: workspace settings migrated to cross-surface hooks" jq -e \
  '([.hooks.Stop[].hooks[].command | select(test("cross-surface"))] | length == 1)
   and ([.hooks.UserPromptSubmit[].hooks[].command | select(test("cross-surface"))] | length == 1)' \
  "$WS/settings.json"
check "update: owner's own settings kept" jq -e '.env.OWNER_MARK == "keep"' "$WS/settings.json"
check "update: old workspace settings in the backup" bash -c \
  "ls '$WS'/backups/update_*/ws/settings.json"
check "update: task list created when missing" test -f "$WS/core/hot/tasks.md"
cp "$WORK/owner-tasks.md" "$WS/core/hot/tasks.md"
check "update: local plugin env file carried over" grep -qx local "$PLUGIN/.env"
check "update: added MCP servers carried over" jq -e \
  '.mcpServers["gbrain-recall"].url == "http://127.0.0.1:1/mcp" and .mcpServers.notebooklm.command == "nlm"' \
  "$PLUGIN/.mcp.json"
check "update: dashi-channel entry comes from the new build" jq -e \
  '.mcpServers["dashi-channel"].args != ["stale"]' "$PLUGIN/.mcp.json"
check "update: skills symlink in the new plugin" \
  bash -c "[ \"\$(readlink '$PLUGIN/.claude/skills')\" = ../../../skills ]"
check "update: plugin settings rendered, no placeholders" bash -c \
  "python3 -m json.tool '$PLUGIN/.claude/settings.json' >/dev/null && ! grep -q '{{' '$PLUGIN/.claude/settings.json'"
check "update: USER.md untouched" test "$(sha256sum "$WS/core/USER.md" | cut -d' ' -f1)" = "$user_sum"
check "update: keys file untouched" grep -qx UPDATE_MARKER_KEY=keep "$SEC/keys.env"
check "update: previous plugin kept in backups" bash -c \
  "ls -d '$WS'/backups/update_*/plugin-old/plugin/STALE-FILE"
check "update: run-agent.sh executable" test -x "$WS/bin/run-agent.sh"
check "update: kit version recorded" test -s "$WS/state/kit-version"
check "update: kit location recorded for /update" grep -qxF "$KIT" "$WS/state/kit-dir"
check "update: self-update wrapper installed" test -x "$WS/bin/self-update.sh"
# /update and /restart from Telegram run bin/self-update.sh; it reports through
# state/self-update.json. A stub kit stands in for the real update.sh.
self_update_ok() {
  local kit="$WORK/kit-stub" res="$WS/state/self-update.json"
  mkdir -p "$kit"
  printf '#!/usr/bin/env bash\necho "args=$* tmux=${TMUX:-none}" > "%s/stub.args"\nexit "${STUB_RC:-0}"\n' \
    "$WORK" > "$kit/update.sh"
  echo "$kit" > "$WS/state/kit-dir"
  rm -f "$res"
  TMUX=/tmp/fake,1,0 SELF_UPDATE_CHAT_ID=42 bash "$WS/bin/self-update.sh" update > "$WORK/su1.log" 2>&1
  jq -e '.action == "update" and .rc == 0 and .chat_id == "42" and (.version | length > 0)' \
    "$res" >/dev/null || return 1
  grep -qF -- "--ws $WS" "$WORK/stub.args" && grep -q 'tmux=none' "$WORK/stub.args" || return 1
  rm -f "$res"
  STUB_RC=5 bash "$WS/bin/self-update.sh" update > "$WORK/su2.log" 2>&1
  jq -e '.rc == 5 and (has("chat_id") | not)' "$res" >/dev/null || return 1
  echo "$WORK/nowhere" > "$WS/state/kit-dir"; rm -f "$res"
  bash "$WS/bin/self-update.sh" update > "$WORK/su3.log" 2>&1
  jq -e '.rc == 3' "$res" >/dev/null
}
cp "$WS/state/kit-dir" "$WORK/kit-dir.real"
check "self-update: update runs update.sh outside tmux and records the result" self_update_ok
cp "$WORK/kit-dir.real" "$WS/state/kit-dir"
self_restart_ok() {
  local bin="$WORK/su-bin" res="$WS/state/self-update.json" victim rc=0
  mkdir -p "$bin"
  sleep 300 & victim=$!
  # While the victim lives it is the main PID; once killed, a new PID appears.
  printf '#!/usr/bin/env bash\nif kill -0 %s 2>/dev/null; then echo %s; else echo 999999; fi\n' \
    "$victim" "$victim" > "$bin/systemctl"
  chmod +x "$bin/systemctl"
  rm -f "$res"
  PATH="$bin:$PATH" SELF_UPDATE_RESTART_WAIT_S=15 bash "$WS/bin/self-update.sh" restart \
    > "$WORK/su4.log" 2>&1 || rc=1
  wait "$victim" 2>/dev/null || true
  [ "$rc" = 0 ] && jq -e '.action == "restart" and .rc == 0' "$res" >/dev/null
}
check "self-update: restart stops the main process and waits for the new one" self_restart_ok
rm -f "$WS/state/self-update.json"
check "self-update: unknown action refused" bash -c "! bash '$WS/bin/self-update.sh' bogus 2>/dev/null"
ws_settings_sum="$(sha256sum "$WS/settings.json" | cut -d' ' -f1)"
check "update: finds the only agent without --ws" run_update "$WORK/update2.log" --no-pull --no-restart
check "update: owner's task list not overwritten" grep -qx -- '- owner task' "$WS/core/hot/tasks.md"
check "update: second run leaves migrated settings as they are" \
  test "$(sha256sum "$WS/settings.json" | cut -d' ' -f1)" = "$ws_settings_sum"
mkdir -p "$WORK/rootbin"
printf '#!/usr/bin/env bash\necho 0\n' > "$WORK/rootbin/id"
chmod +x "$WORK/rootbin/id"
check "update: refuses root" bash -c \
  "! PATH='$WORK/rootbin':\"\$PATH\" HOME='$FAKE_HOME' bash '$KIT/update.sh' --no-pull --no-restart \
     > '$WORK/update-root.log' 2>&1 && grep -q 'not root' '$WORK/update-root.log'"
check "update: unknown flag refused" bash -c \
  "HOME='$FAKE_HOME' bash '$KIT/update.sh' --bogus 2>&1 | grep -q 'unknown flag'"
# A broken build leaves the live plugin as it was.
touch "$PLUGIN/LIVE-MARK"
broken_build() {
  local kit="$WORK/kit-broken"
  rm -rf "$kit"; mkdir -p "$kit"
  cp -a "$KIT/update.sh" "$KIT/scripts" "$KIT/server" "$KIT/core" "$KIT/kit" "$kit/"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$kit/scripts/build-plugin.sh"
  ! HOME="$FAKE_HOME" TG_AGENT_TEST_SKIP_BUN=1 KIT_SKIP_DEPS=1 \
    bash "$kit/update.sh" --no-pull --no-restart --ws "$WS" > "$WORK/update3.log" 2>&1 \
    && grep -q 'keeps running the old version' "$WORK/update3.log" && test -e "$PLUGIN/LIVE-MARK"
}
check "update: failed build changes nothing" broken_build
rm -rf "$WORK/kit-broken"
# A failure after the swap rolls the workspace settings back to the owner's old file.
settings_rollback() {
  local kit="$WORK/kit-broken" before
  rm -rf "$kit"; mkdir -p "$kit"
  cp -a "$KIT/update.sh" "$KIT/scripts" "$KIT/server" "$KIT/core" "$KIT/kit" "$kit/"
  ln -s "$KIT/vendor" "$kit/vendor"; ln -s "$KIT/patches" "$kit/patches"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$kit/kit/install-kit.sh"
  jq '.hooks.UserPromptSubmit[].hooks |= map(select(.command | test("cross-surface") | not))
      | .env.ROLLBACK_MARK = "old"' "$WS/settings.json" > "$WORK/rb.tmp"
  cp "$WS/settings.json" "$WORK/rb-current.json"
  mv "$WORK/rb.tmp" "$WS/settings.json"
  before="$(sha256sum "$WS/settings.json" | cut -d' ' -f1)"
  ! HOME="$FAKE_HOME" TG_AGENT_TEST_SKIP_BUN=1 KIT_SKIP_DEPS=1 \
    bash "$kit/update.sh" --no-pull --no-restart --ws "$WS" > "$WORK/update-rb.log" 2>&1 \
    && grep -q 'previous version is back' "$WORK/update-rb.log" \
    && test "$(sha256sum "$WS/settings.json" | cut -d' ' -f1)" = "$before"
  local rc=$?
  mv "$WORK/rb-current.json" "$WS/settings.json"
  rm -rf "$kit"
  return "$rc"
}
check "update: rollback puts the old workspace settings back" settings_rollback
keeps_three() {
  local i
  for i in 1 2 3; do
    run_update "$WORK/update-n$i.log" --no-pull --no-restart --ws "$WS" \
      || { tail -5 "$WORK/update-n$i.log" > "$WORK/keeps3.diag"; return 1; }
    sleep 1
  done
  find "$WS/backups" -maxdepth 1 -name 'update_*' -type d > "$WORK/keeps3.diag"
  [ "$(wc -l < "$WORK/keeps3.diag")" -le 3 ]
}
if keeps_three > /dev/null 2>&1; then
  ok "update: keeps at most 3 backups"
else  # show why: CI keeps only this output
  bad "update: keeps at most 3 backups"
  sed 's/^/    /' "$WORK/keeps3.diag" 2> /dev/null || true
fi
# Two updates within one second must not share a backup dir (CI hit this on a fast runner).
same_second() {
  local bin="$WORK/fixed-date"
  mkdir -p "$bin"
  printf '#!/bin/sh\necho 20990101_000000\n' > "$bin/date"
  chmod 755 "$bin/date"
  local i
  for i in 1 2; do
    PATH="$bin:$PATH" run_update "$WORK/update-same$i.log" --no-pull --no-restart --ws "$WS" \
      || { tail -5 "$WORK/update-same$i.log" > "$WORK/same.diag"; return 1; }
  done
  [ -d "$WS/backups/update_20990101_000000" ] && [ -d "$WS/backups/update_20990101_000000_2" ]
}
if same_second > /dev/null 2>&1; then
  ok "update: two runs in one second get separate backups"
else
  bad "update: two runs in one second get separate backups"
  sed 's/^/    /' "$WORK/same.diag" 2> /dev/null || true
fi

echo "== 5. brain build"
GB_BUILD="$WORK/gbrain-build"
if bash "$KIT/scripts/build-gbrain.sh" "$GB_BUILD" > "$WORK/gbrain-build.log" 2>&1; then
  ok "build-gbrain applies every patch"
else
  bad "build-gbrain (log below)"
  tail -5 "$WORK/gbrain-build.log"
fi
check "worker no longer sends agentId" \
  bash -c "! grep -q '\"agentId\": to_agent' '$GB_BUILD/services/swarm_mcp/worker.py'"
check "no .orig/.rej left in the build" \
  bash -c "[ -z \"\$(find '$GB_BUILD' -name '*.orig' -o -name '*.rej')\" ]"
if [ -n "${GBRAIN_TEST_PYTHON:-}" ]; then
  (cd "$GB_BUILD" && PYTHONDONTWRITEBYTECODE=1 "$GBRAIN_TEST_PYTHON" -m pytest -q -p no:cacheprovider \
     tests/test_swarm_worker_hmac.py tests/test_memory_mcp.py > "$WORK/gbrain-pytest.log" 2>&1) \
    && ok "upstream worker and memory tests ($(grep -oE '[0-9]+ passed' "$WORK/gbrain-pytest.log"))" \
    || { bad "upstream worker and memory tests"; tail -5 "$WORK/gbrain-pytest.log"; }
else
  echo "  skip upstream worker and memory tests (set GBRAIN_TEST_PYTHON)"
fi

echo "== 6. install-fleet end-to-end"
# Second agent next to testbot from section 4.
if HOME="$FAKE_HOME" TG_AGENT_NONINTERACTIVE=1 TG_AGENT_TEST_SKIP_GETME=1 TG_AGENT_TEST_SKIP_BUN=1 FAKE_TOOLS_FAIL=1 \
   TG_AGENT_BOT_TOKEN="$DUMMY_TOKEN" AGENT_NAME=helper-two AGENT_ROLE="Research helper" \
   OWNER_CHAT_ID="$OWNER" OPERATOR_NAME="Test Owner" TIMEZONE=UTC WEBHOOK_PORT=18090 LANGUAGE=Russian \
   BASE_DIR="$FAKE_HOME/agents" FAKE_CLAUDE_FAIL=1 \
   bash "$KIT/install-server.sh" --no-systemd --no-cron --no-live-test > "$WORK/install2.log" 2>&1; then
  ok "second agent installed (npm, pipx, git and plugin installs all fail; the install still finishes)"
else
  bad "second agent installed"; tail -10 "$WORK/install2.log"
fi
check "offline: install still finishes, kit skills linked" \
  test -L "$FAKE_HOME/agents/helper-two/.claude/skills/gws"
check "offline: last30days keeps the stub" grep -q "Not installed yet" \
  "$FAKE_HOME/agents/helper-two/.claude/skills/last30days/SKILL.md"
# No npm/pipx at all: the rest of the kit must still install.
NT="$WORK/notools"; mkdir -p "$NT/bin" "$NT/ws"
for t in bash env sed cp rm find chmod mkdir ln mv date dirname ls cat mktemp rmdir; do
  ln -sf "$(command -v "$t")" "$NT/bin/$t"
done
check "no npm/pipx: other kit items still installed" bash -c \
  "HOME='$NT/home' PATH='$NT/bin' CLAUDE_BIN='$WORK/claudebin/claude' \
     bash '$KIT/kit/install-kit.sh' '$NT/ws' '$NT/cfg' >/dev/null 2>&1 \
   && test -f '$NT/ws/skills/gws/SKILL.md' && grep -q '$NT/cfg plugin install superpowers' '$FAKE_CLAUDE_LOG'"
check "offline plugin install only warns" grep -q "WARN: marketplace .* unreachable" "$WORK/install2.log"
check "Russian agent gets the typography rule inside Response format" python3 - \
  "$FAKE_HOME/agents/helper-two/.claude/core/rules.md" <<'PY'
import sys
text = open(sys.argv[1], encoding="utf-8").read()
section = text.split("## Response format", 1)[1].split("\n## ", 1)[0]
assert section.count("- Russian typography: ") == 1, section
PY
# A reinstall leftover must be ignored by agent discovery.
cp -a "$FAKE_HOME/agents/testbot" "$FAKE_HOME/agents/testbot.bak_20000101_000000"

FL="$WORK/fleet"
GB="$FL/gbrain"
FAKEBIN="$FL/bin"
mkdir -p "$GB/.venv/bin" "$GB/scripts" "$GB/services/swarm_mcp" "$FL/etc" "$FL/systemd" \
         "$FL/cron" "$FL/lib" "$FAKEBIN"
: > "$GB/scripts/issue-agent-token.py"
cp "$GB_BUILD/services/swarm_mcp/worker.py" "$GB/services/swarm_mcp/worker.py"
# Fake token issuer: one deterministic token per agent, every call logged.
cat > "$GB/.venv/bin/python" <<EOF
#!/usr/bin/env bash
name=""
while [ "\$#" -gt 0 ]; do [ "\$1" = "--agent" ] && name="\$2"; shift; done
echo "\$name" >> "$FL/issued.log"
echo "# issued agent=\$name sha=abc" >&2
token="\$(printf 'FLEETTESTTOKEN%sXXXXXXXXXXXXXXXXXXXXXXXXXXXX' "\${name//-/_}")"
echo "\$token" >> "$FL/valid-tokens"
echo "\$token"
EOF
cat > "$FAKEBIN/systemctl" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$FL/systemctl.log"
EOF
chmod +x "$GB/.venv/bin/python" "$FAKEBIN/systemctl"
# Fake brain MCP servers on 8766-8768 + offset; the smoke is pointed there.
SMOKE_OFFSET=$((20000 + RANDOM % 20000))
mkfifo "$FL/brain.ready"
python3 "$KIT/tests/fake-brain-mcp.py" "$FL/valid-tokens" $((8767 + SMOKE_OFFSET)) \
  $((8768 + SMOKE_OFFSET)) $((8766 + SMOKE_OFFSET)) > "$FL/brain.ready" 2> "$FL/brain.log" &
FAKE_BRAIN_PID=$!
read -r -t 10 _ < "$FL/brain.ready" || bad "fake brain started"
touch "$FL/systemd/testbot-agent.service"

# run_fleet LOG [flags]: install-fleet against the fakes; env extras via FLEET_ENV_EXTRA.
run_fleet() {
  local log="$1"; shift
  env HOME="$FAKE_HOME" PATH="$FAKEBIN:$PATH" TG_AGENT_NONINTERACTIVE=1 TG_FLEET_NO_SUDO=1 \
    BASE_DIR="$FAKE_HOME/agents" GBRAIN_DIR="$GB" GBRAIN_ETC_DIR="$FL/etc" \
    GBRAIN_LOG_DIR="$FL/log" SYSTEMD_DIR="$FL/systemd" CRON_DIR="$FL/cron" LIB_DIR="$FL/lib" \
    BACKUP_DIR="$FL/backups" TG_FLEET_TEST_SMOKE_PORT_OFFSET="$SMOKE_OFFSET" ${FLEET_ENV_EXTRA:-} \
    bash "$KIT/install-fleet.sh" "$@" > "$log" 2>&1
}
issued() { [ -f "$FL/issued.log" ] && wc -l < "$FL/issued.log" || echo 0; }
# refused LOG PATTERN [flags]: install-fleet must fail, and say why.
refused() { local log="$1" why="$2"; shift 2; ! run_fleet "$log" "$@" && grep -q "$why" "$log"; }

check "refuses a brain it did not install" refused "$FL/nomarker.log" "not installed by this kit" --coordinator testbot
check "nothing issued on refusal" test "$(issued)" = 0
echo "installed by test" > "$FL/etc/tg-agent-fleet.marker"

if run_fleet "$FL/run1.log" --coordinator testbot; then
  ok "install-fleet exits 0"
else
  bad "install-fleet exits 0 (log below)"; tail -15 "$FL/run1.log"
fi
SEC1="$FAKE_HOME/.config/tg-agent/testbot"
SEC2="$FAKE_HOME/.config/tg-agent/helper-two"
WS2="$FAKE_HOME/agents/helper-two/.claude"
PLUGIN2="$WS2/dashi-plugin/plugin"
check "backup copy not treated as an agent" bash -c "! grep -q 'bak_' '$FL/issued.log'"
check "one token per agent" test "$(issued)" = 2
check "token stored in channel.conf" grep -q '^GBRAIN_BEARER="FLEETTESTTOKENtestbot' "$SEC1/channel.conf"
check "token stored for dashed name" grep -q '^GBRAIN_BEARER="FLEETTESTTOKENhelper_two' "$SEC2/channel.conf"
check "channel.conf still mode 600" test "$(stat -c %a "$SEC1/channel.conf")" = 600
check "channel.conf still sources in bash" bash -c \
  "set -a; . '$SEC1/channel.conf'; [ -n \"\$TELEGRAM_BOT_TOKEN\" ] && [ -n \"\$GBRAIN_BEARER\" ]"
check "brain tokens never printed" bash -c "! grep -q FLEETTESTTOKEN '$FL/run1.log'"
check "brain tokens only in secrets dirs" bash -c \
  "! grep -rq FLEETTESTTOKEN '$FAKE_HOME/agents' '$FL/etc' '$FL/systemd' '$FL/cron'"
check ".mcp.json keeps dashi-channel, adds 3 brain servers" jq -e \
  '.mcpServers as $s | $s["dashi-channel"] and ([$s["gbrain-memory"], $s["gbrain-recall"],
    $s["gbrain-swarm"]] | map(.headers.Authorization) | all(. == "Bearer ${GBRAIN_BEARER}"))' \
  "$PLUGIN2/.mcp.json"
check ".mcp.json brain ports" jq -e \
  '.mcpServers["gbrain-memory"].url == "http://127.0.0.1:8767/mcp"
   and .mcpServers["gbrain-swarm"].url == "http://127.0.0.1:8766/mcp"' "$PLUGIN2/.mcp.json"
check "settings.local.json enables all four" jq -e \
  '.enabledMcpjsonServers | contains(["dashi-channel","gbrain-memory","gbrain-recall","gbrain-swarm"])' \
  "$PLUGIN2/.claude/settings.local.json"
check "team block in rules.md" grep -q 'team-layer:start' "$WS2/core/rules.md"
check "team block names both agents" bash -c \
  "grep -q '^- \*\*testbot\*\* — .* (coordinator)$' '$WS2/core/rules.md' \
   && grep -q '^- \*\*helper-two\*\* — Research helper$' '$WS2/core/rules.md'"
check "team block has no placeholders" bash -c "! grep -q '{{' '$WS2/core/rules.md'"
check "channel rule kept above team block" grep -q "## Telegram channel" "$WS2/core/rules.md"
check "fleet.conf records team" bash -c \
  "set -a; . '$FAKE_HOME/.config/tg-agent/fleet.conf'; [ \"\$FLEET_AGENTS\" = 'helper-two testbot' ] \
   && [ \"\$FLEET_COORDINATOR\" = testbot ]"
check "fleet.env mode 600" test "$(stat -c %a "$FL/etc/fleet.env")" = 600
# fleet_env_ok: the worker's env file maps every agent to its port and webhook secret.
fleet_env_ok() (
  set -a
  . "$FL/etc/fleet.env"
  set +a
  python3 - "$SEC1/channel.conf" "$SEC2/channel.conf" "$OWNER" <<'PY'
import json, os, sys
gw = json.loads(os.environ["AGENT_GATEWAYS"])
auth = json.loads(os.environ["AGENT_GATEWAY_AUTH"])
assert gw == {"helper-two": "http://127.0.0.1:18090/hooks/agent",
              "testbot": "http://127.0.0.1:18089/hooks/agent"}, gw
for agent, conf in zip(["testbot", "helper-two"], sys.argv[1:3]):
    var = auth[agent].split(":", 2)[2]
    want = [l.split("=", 1)[1].strip().strip('"') for l in open(conf)
            if l.startswith("TELEGRAM_WEBHOOK_TOKEN=")][0]
    assert want and os.environ[var] == want, agent
assert os.environ["COORDINATOR_AGENT"] == "testbot"
assert os.environ["OWNER_CHAT_ID"] == sys.argv[3]
PY
)
check "fleet.env: gateways + auth resolve to webhook tokens" fleet_env_ok
check "worker drop-in loads fleet.env" grep -qx "EnvironmentFile=$FL/etc/fleet.env" \
  "$FL/systemd/gbrain-swarm-worker.service.d/tg-agent-fleet.conf"
check "worker restarted" grep -qx 'restart gbrain-swarm-worker.service' "$FL/systemctl.log"
check "agent with a unit restarted" grep -qx 'restart testbot-agent.service' "$FL/systemctl.log"
check "backup script + cron installed" bash -c \
  "[ -x '$FL/lib/gbrain-backup.sh' ] && grep -q '^17 3 \* \* \* root $FL/lib/gbrain-backup.sh' \
   '$FL/cron/tg-agent-gbrain-backup'"
check "smoke covered 2 agents x 3 servers" test "$(grep -c ' ok$' "$FL/run1.log")" = 6
# smoke_rejects TOKEN: mcp-smoke.py must fail and name the reason, never echo the token.
smoke_rejects() {
  local out
  ! out="$(printf '%s\n' "$1" | python3 "$KIT/server/fleet/mcp-smoke.py" \
      "http://127.0.0.1:$((8767 + SMOKE_OFFSET))/mcp" slot_list '{"limit":1}')" \
    && grep -q "unknown bearer token" <<<"$out" && ! grep -q "$1" <<<"$out"
}
check "smoke rejects an unknown token" smoke_rejects BOGUSTOKENBOGUSTOKENBOGUSTOKEN0000000
# Without the session handshake the fake answers 400, like the live brain.
no_session_400() {
  python3 - "http://127.0.0.1:$((8766 + SMOKE_OFFSET))/mcp" <<'PY'
import json, sys, urllib.error, urllib.request
req = urllib.request.Request(sys.argv[1], method="POST", data=json.dumps(
    {"jsonrpc": "2.0", "id": 1, "method": "tools/list"}).encode(),
    headers={"Content-Type": "application/json"})
try:
    urllib.request.urlopen(req, timeout=5)
except urllib.error.HTTPError as exc:
    sys.exit(0 if exc.code == 400 else 1)
sys.exit(1)
PY
}
check "fake brain is stateful (400 without session)" no_session_400

cp "$WS2/core/rules.md" "$FL/rules.first"
cp "$FL/etc/fleet.env" "$FL/fleet.env.first"
if run_fleet "$FL/run2.log"; then ok "re-run exits 0 (coordinator from fleet.conf)"; else
  bad "re-run exits 0"; tail -10 "$FL/run2.log"; fi
check "re-run issues no new tokens" test "$(issued)" = 2
check "re-run leaves rules.md unchanged" cmp -s "$FL/rules.first" "$WS2/core/rules.md"
check "re-run leaves fleet.env unchanged" cmp -s "$FL/fleet.env.first" "$FL/etc/fleet.env"
check "exactly one team block" test "$(grep -c 'team-layer:start' "$WS2/core/rules.md")" = 1
rotated() { run_fleet "$FL/run3.log" --rotate-tokens && [ "$(issued)" = 4 ]; }
check "--rotate-tokens re-issues both" rotated
check "unknown coordinator refused" refused "$FL/run4.log" "is not one of" --coordinator nobody
echo "EnvironmentFile=/etc/other.env" > "$FL/systemd/gbrain-swarm-worker.service.d/webhook.conf"
check "foreign worker drop-in refused" refused "$FL/run5.log" "did not write" --rotate-tokens
rm -f "$FL/systemd/gbrain-swarm-worker.service.d/webhook.conf"
check "foreign drop-in: nothing rotated" test "$(issued)" = 4
check "rotation refused under --no-restart" refused "$FL/run7.log" "cannot be combined" \
  --rotate-tokens --no-restart
mv "$WS2/core/rules.md" "$FL/rules.moved"
check "missing rules.md refused" refused "$FL/run8.log" "missing core/rules.md" --rotate-tokens
mv "$FL/rules.moved" "$WS2/core/rules.md"
check "refusals issued no tokens" test "$(issued)" = 4
# A dead token (brain reinstalled, database reset) must fail the smoke.
cp "$FL/valid-tokens" "$FL/valid-tokens.keep"
: > "$FL/valid-tokens"
check "smoke fails on dead tokens" refused "$FL/run9.log" "unknown bearer token"
cp "$FL/valid-tokens.keep" "$FL/valid-tokens"
# --use-existing-brain adopts the brain: marker written, tokens rotated once.
mv "$FL/etc/tg-agent-fleet.marker" "$FL/marker.first"
adopted() {
  run_fleet "$FL/run10.log" --use-existing-brain && [ "$(issued)" = 6 ] \
    && grep -q '^adopted by' "$FL/etc/tg-agent-fleet.marker" \
    && run_fleet "$FL/run11.log" && [ "$(issued)" = 6 ]
}
check "--use-existing-brain adopts, re-run keeps tokens" adopted
# A half-present brain dir is not a fresh server: never install over it.
mv "$GB/.venv/bin/python" "$FL/python.moved"
check "half-present brain refused" refused "$FL/run12.log" "exists but"
mv "$FL/python.moved" "$GB/.venv/bin/python"
sed -i 's/^    body = {$/    body = {\n        "agentId": to_agent,/' "$GB/services/swarm_mcp/worker.py"
check "unpatched brain refused" refused "$FL/run6.log" "lacks patch 0001"

echo "== 6b. doctor"
# shellcheck source=tests/doctor.test.sh
source "$KIT/tests/doctor.test.sh"

if [ "$WITH_PLUGIN" = "1" ]; then
  echo "== 7. plugin build + tests"
  bash "$KIT/scripts/build-plugin.sh" "$WORK/plugin-build" > "$WORK/build.log" 2>&1 \
    && ok "build-plugin" || bad "build-plugin"
  (cd "$WORK/plugin-build/plugin" && bun install --frozen-lockfile > "$WORK/bun.log" 2>&1) \
    && ok "bun install" || bad "bun install"
  (cd "$WORK/plugin-build/plugin" && bunx tsc --noEmit > "$WORK/tsc.log" 2>&1) \
    && ok "typecheck" || bad "typecheck"
  # The plugin must accept the env the installer wrote (clean env: no host TELEGRAM_*).
  check "installer channel.conf passes the plugin's RuntimeEnvSchema" \
    env -i PATH="$PATH" HOME="$FAKE_HOME" bash -c "set -a; . '$SEC/channel.conf'; set +a; \
      cd '$WORK/plugin-build/plugin' && bun -e \
      \"const { RuntimeEnvSchema } = await import('./src/config.ts'); RuntimeEnvSchema.parse(process.env)\""
  (cd "$WORK/plugin-build/plugin" && bun test > "$WORK/test.log" 2>&1) \
    && ok "bun test ($(grep -oE '[0-9]+ pass' "$WORK/test.log" | tail -1))" \
    || { bad "bun test"; grep -E ' fail|✗' "$WORK/test.log" | head -10; }
fi

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
