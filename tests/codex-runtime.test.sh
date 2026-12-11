#!/usr/bin/env bash
# codex-runtime.test.sh -- RUNTIME=codex launcher pieces on a throwaway agent:
# agent_runtime dispatch, codex-config.sh output, codex-hook.sh thread record.
# No codex binary, no network.
set -euo pipefail

KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'find "$WORK" -mindepth 0 -delete 2>/dev/null || true' EXIT
fail=0
UUID=01a2633d-a7af-7be3-b478-580640b52d8f

ok() { echo "  ok   $*"; }
bad() { echo "  FAIL $*"; fail=1; }

# setup CASE [RUNTIME]: fresh agent tree in $WORK/CASE with the kit's bin/; sets $C.
setup() {
  C="$WORK/$1"
  mkdir -p "$C/bin" "$C/cfg/rules" "$C/ws/core" "$C/ws/state" "$C/logs" "$C/plugin"
  cp "$KIT/server/bin/lib.sh" "$KIT/server/bin/codex-config.sh" \
    "$KIT/server/bin/codex-hook.sh" "$KIT/server/bin/codex-channel-mcp.sh" "$C/bin/"
  chmod +x "$C/bin"/*.sh
  cat > "$C/agent.conf" <<EOF
CLAUDE_CONFIG_DIR=$C/cfg
AGENT_WS=$C/ws
LOG_DIR=$C/logs
PLUGIN_DIR=$C/plugin
LIBRARY_DIR=$C/ws
${2:+RUNTIME=$2}
EOF
  echo "global rules" > "$C/cfg/CLAUDE.md"
  echo "py rule" > "$C/cfg/rules/python.md"
  printf 'workspace soul\n@core/USER.md\n@core/missing.md\n' > "$C/ws/CLAUDE.md"
  echo "user profile" > "$C/ws/core/USER.md"
  echo "plugin channel rule" > "$C/plugin/CLAUDE.md"
  export TG_AGENT_CONF="$C/agent.conf"
}

echo "== agent_runtime"
setup rt
if [ "$(bash -c ". '$C/bin/lib.sh'; load_agent_conf; agent_runtime")" = claude ]; then
  ok "default runtime is claude"
else bad "default runtime is claude"; fi
setup rt2 codex
if [ "$(bash -c ". '$C/bin/lib.sh'; load_agent_conf; agent_runtime")" = codex ]; then
  ok "RUNTIME=codex is read"
else bad "RUNTIME=codex is read"; fi
setup rt3 gemini
if ! bash -c ". '$C/bin/lib.sh'; load_agent_conf; agent_runtime" >/dev/null 2>&1; then
  ok "unknown runtime fails"
else bad "unknown runtime fails"; fi

echo "== codex-config"
setup cfg codex
if CODEX_MODEL=test-model bash "$C/bin/codex-config.sh" >/dev/null 2>&1; then
  ok "codex-config runs"
else bad "codex-config runs"; fi
T="$C/ws/codex-home/config.toml"
A="$C/ws/codex-home/AGENTS.md"
grep -q '^\[mcp_servers.dashi-channel\]' "$T" && ok "config has dashi-channel" \
  || bad "config has dashi-channel"
grep -q "codex-channel-mcp.sh" "$T" && ok "MCP runs through the wrapper" \
  || bad "MCP runs through the wrapper"
grep -q '^model = "test-model"' "$T" && ok "CODEX_MODEL lands in config" \
  || bad "CODEX_MODEL lands in config"
grep -q '^\[\[hooks.SessionStart\]\]' "$T" && grep -q '^\[\[hooks.Stop\]\]' "$T" \
  && grep -q '^\[\[hooks.UserPromptSubmit\]\]' "$T" \
  && ok "SessionStart, UserPromptSubmit and Stop hooks wired" \
  || bad "SessionStart, UserPromptSubmit and Stop hooks wired"
grep -q '^apps = false' "$T" && ok "apps connectors off" || bad "apps connectors off"
if python3 -c 'import sys,tomllib; tomllib.load(open(sys.argv[1],"rb"))' "$T" 2>/dev/null; then
  ok "config.toml parses"
else bad "config.toml parses"; fi
for s in "global rules" "py rule" "workspace soul" "user profile" "plugin channel rule"; do
  grep -qF "$s" "$A" && ok "AGENTS.md has '$s'" || bad "AGENTS.md has '$s'"
done
grep -q '^@core/USER.md' "$A" && bad "@-import left unexpanded" || ok "@-import expanded"
grep -q 'missing.md' "$A" && ok "missing import is marked" || bad "missing import is marked"
[ "$(stat -c %a "$C/ws/codex-home")" = 700 ] && ok "codex home is 700" || bad "codex home is 700"
setup cfgbad codex
sed -i "s|^PLUGIN_DIR=.*|PLUGIN_DIR=$C/pl\"ugin|" "$C/agent.conf"
if ! bash "$C/bin/codex-config.sh" >/dev/null 2>&1; then
  ok "quote in a path is refused"
else bad "quote in a path is refused"; fi

echo "== codex-hook"
setup hook codex
out="$(printf '{"session_id":"%s","source":"startup"}' "$UUID" \
  | bash "$C/bin/codex-hook.sh" SessionStart)"
[ "$(cat "$C/ws/state/codex-thread" 2>/dev/null)" = "$UUID" ] \
  && ok "SessionStart records the thread" || bad "SessionStart records the thread"
[ -z "$out" ] && ok "SessionStart prints nothing" || bad "SessionStart prints nothing"
printf '{"session_id":"../../etc"}' | bash "$C/bin/codex-hook.sh" SessionStart
[ "$(cat "$C/ws/state/codex-thread")" = "$UUID" ] \
  && ok "invalid session_id ignored" || bad "invalid session_id ignored"
echo 'not json' | bash "$C/bin/codex-hook.sh" SessionStart && ok "garbage payload exits 0" \
  || bad "garbage payload exits 0"
[ "$(echo '{}' | bash "$C/bin/codex-hook.sh" Stop)" = '{}' ] && ok "Stop prints {}" \
  || bad "Stop prints {}"
[ "$(TG_AGENT_CONF=/nonexistent bash "$C/bin/codex-hook.sh" Stop </dev/null)" = '{}' ] \
  && ok "Stop prints {} without agent.conf" || bad "Stop prints {} without agent.conf"

echo "== codex-hook memory sub-hooks"
setup subhooks codex
H="$C/ws/hooks"
mkdir -p "$H" "$C/ws/dashi-plugin/plugin/scripts" "$C/fakebin"
# stub FILE NAME BODY: logs "NAME silent=.. home=.. <payload>" to $C/calls, then runs BODY.
stub() {
  cat > "$1" <<EOF
#!/usr/bin/env bash
echo "$2 silent=\${SILENT_REPLY_CHECK:-} home=\${CLAUDE_PROJECT_DIR:-} \$(tr -d '\n')" >> "$C/calls"
$3
EOF
  chmod +x "$1"
}
stub "$H/post-to-webhook.sh" webhook 'echo WEBHOOK-NOISE'
stub "$H/write-handoff.sh" handoff 'echo HANDOFF-NOISE'
stub "$H/correction-detector.sh" correction 'echo "plain correction note"'
stub "$C/fakebin/node" node 'case "$1" in
  *local-recall.mjs) echo "{\"hookSpecificOutput\":{\"hookEventName\":\"UserPromptSubmit\",\"additionalContext\":\"RECALL-HIT\"}}";;
  *cross-surface.mjs) [ "$2 $3 $4" = "prompt --self tg" ] && echo "CROSS-SURFACE";;
esac'
stub "$C/fakebun" bun "echo BUN-NOISE; echo \"\$1\" >> '$C/bun-args'"
touch "$H/local-recall.mjs" "$H/cross-surface.mjs" "$H/eyes-on-turn-start.ts" \
  "$C/ws/dashi-plugin/plugin/scripts/read-receipt-hook.ts"
echo "AGENT_HOME=$C/home" >> "$C/agent.conf"
export BUN_BIN="$C/fakebun"
PROMPT_JSON='{"hook_event_name":"UserPromptSubmit","prompt":"<channel chat_id=\"4242\" message_id=\"7\"> hi </channel>"}'
out="$(printf '%s' "$PROMPT_JSON" | PATH="$C/fakebin:$PATH" bash "$C/bin/codex-hook.sh" UserPromptSubmit)"
ctx="$(printf '%s' "$out" | python3 -c '
import json, sys
o = json.load(sys.stdin)["hookSpecificOutput"]
assert o["hookEventName"] == "UserPromptSubmit"
print(o["additionalContext"])' 2>/dev/null)" || ctx=""
[ -n "$ctx" ] && ok "UserPromptSubmit emits one hookSpecificOutput JSON" \
  || bad "UserPromptSubmit emits one hookSpecificOutput JSON"
[[ "$ctx" == *"chat_id=4242"* && "$ctx" == *"dashi-channel"* ]] \
  && ok "reply reminder names the chat" || bad "reply reminder names the chat"
[[ "$ctx" == *RECALL-HIT* && "$ctx" == *"plain correction note"* && "$ctx" == *CROSS-SURFACE* ]] \
  && ok "recall, correction and cross-surface context merged" \
  || bad "recall, correction and cross-surface context merged"
[[ "$out" != *NOISE* ]] && ok "webhook and receipt stdout kept out of context" \
  || bad "webhook and receipt stdout kept out of context"
grep -q '^webhook .*message_id' "$C/calls" && ok "webhook gets the prompt payload" \
  || bad "webhook gets the prompt payload"
grep -q 'eyes-on-turn-start.ts' "$C/bun-args" && ok "turn-start read receipt runs" \
  || bad "turn-start read receipt runs"

out="$(printf '{"prompt":"plain text"}' | PATH="$C/fakebin:$PATH" \
  bash "$C/bin/codex-hook.sh" UserPromptSubmit)"
[[ "$out" != *"HARD RULE"* ]] && ok "no reminder without a channel block" \
  || bad "no reminder without a channel block"

: > "$C/calls"
out="$(printf '{"hook_event_name":"Stop","turn_id":"t1"}' | bash "$C/bin/codex-hook.sh" Stop)"
[ "$out" = '{}' ] && ok "Stop prints only {} despite sub-hook output" \
  || bad "Stop prints only {} despite sub-hook output"
[ "$(grep -v '^bun ' "$C/calls" | cut -d' ' -f1 | tr '\n' ' ')" = "webhook handoff " ] \
  && ok "Stop runs webhook, then handoff" || bad "Stop runs webhook, then handoff"
grep -q '^webhook silent=0 .*"turn_id":"t1"' "$C/calls" \
  && ok "Stop webhook gets the payload, silent check off" \
  || bad "Stop webhook gets the payload, silent check off"
grep -q "^handoff silent= home=$C/home " "$C/calls" \
  && ok "handoff runs in the agent home" || bad "handoff runs in the agent home"
grep -q 'read-receipt-hook.ts' "$C/bun-args" && ok "Stop read receipt runs" \
  || bad "Stop read receipt runs"
find "$H" -mindepth 1 -delete
out="$(echo '{}' | bash "$C/bin/codex-hook.sh" Stop)"
[ "$out" = '{}' ] && ok "Stop prints {} with no hooks installed" \
  || bad "Stop prints {} with no hooks installed"
unset BUN_BIN

# ratewatch on Codex: idle, never reaches the key-pressing loop
RW="$WORK/rw"
mkdir -p "$RW/bin"
printf '#!/bin/sh\necho "sleep $*" >> "%s/calls"\n' "$RW" > "$RW/bin/sleep"
printf '#!/bin/sh\necho "tmux $*" >> "%s/calls"\n' "$RW" > "$RW/bin/tmux"
chmod +x "$RW/bin/sleep" "$RW/bin/tmux"
PATH="$RW/bin:$PATH" AGENT_RUNTIME=codex RATEWATCH_LOG="$RW/log" \
  timeout 5 bash "$KIT/server/bin/ratewatch.sh" >/dev/null 2>&1 || true
grep -qx 'sleep infinity' "$RW/calls" && ! grep -q '^tmux' "$RW/calls" \
  && ok "ratewatch idles on codex, no tmux keys" \
  || bad "ratewatch idles on codex, no tmux keys"
grep -q 'codex runtime: watchdog idle' "$RW/log" \
  && ok "ratewatch logs why it idles" || bad "ratewatch logs why it idles"

exit "$fail"
