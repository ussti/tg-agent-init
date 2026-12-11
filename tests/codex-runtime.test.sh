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
  && ok "SessionStart and Stop hooks wired" || bad "SessionStart and Stop hooks wired"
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

exit "$fail"
