#!/usr/bin/env bash
# codex-channel-mcp.sh: start the dashi-channel MCP server for Codex.
#
# Codex spawns stdio MCP servers itself, from config.toml, with its own cwd
# and environment. This wrapper gives the server what run-agent.sh gives it on
# the Claude path: agent.conf, the channel secrets and skill keys (read here,
# never written into config.toml), the DM file-inbox mode, and the plugin dir
# as cwd (bun_pids in the launchers matches on that cwd).
#
# Codex has no channel notifications, so on this runtime every DM MUST go
# through the file inbox: the mode is forced, not optional.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"
load_agent_conf

CHANNEL_CONF="$(channel_conf)"
KEYS_CONF="$(keys_conf)"
[ -f "$CHANNEL_CONF" ] || { echo "[codex-channel-mcp] FATAL: missing channel config" >&2; exit 1; }
[ -d "${PLUGIN_DIR:?PLUGIN_DIR unset}" ] || { echo "[codex-channel-mcp] FATAL: missing $PLUGIN_DIR" >&2; exit 1; }

set -a
# shellcheck disable=SC1090
. "$CHANNEL_CONF"
if [ -f "$KEYS_CONF" ]; then
  # shellcheck disable=SC1090
  . "$KEYS_CONF"
fi
set +a

export TELEGRAM_DM_DELIVERY_MODE=inbox
export TELEGRAM_DM_DELIVERY_STATE_DIR="${DM_STATE_DIR:-$AGENT_WS/state/dm-inbox}"
export TELEGRAM_DM_DELIVERY_CHAT_IDS="${DM_CHAT_IDS:-${OWNER_CHAT_ID:?OWNER_CHAT_ID unset}}"

BUN="$(command -v bun || true)"
[ -n "$BUN" ] || BUN="$HOME/.bun/bin/bun"
[ -x "$BUN" ] || { echo "[codex-channel-mcp] FATAL: bun not found" >&2; exit 1; }

cd "$PLUGIN_DIR"
exec "$BUN" ./src/server.ts
