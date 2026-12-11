#!/usr/bin/env bash
# codex-config.sh: (re)write the agent's Codex config and instructions.
#
#   $CODEX_HOME/config.toml  MCP dashi-channel via codex-channel-mcp.sh, hooks
#                            via codex-hook.sh, no update check, no ChatGPT apps
#                            connectors, the plugin dir trusted.
#   $CODEX_HOME/AGENTS.md    the agent's instructions: Codex has no @-imports
#                            and reads no CLAUDE.md, so the same files Claude
#                            loads are flattened into one global AGENTS.md.
#
# run-codex-agent.sh calls this on every launch, so the files always match the
# installed kit. Codex adds its own keys (TUI notices) to config.toml; losing
# them on restart is harmless. Logins (auth.json) and sessions are untouched.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"
load_agent_conf

CODEX_HOME_DIR="$(codex_home)"
mkdir -p "$CODEX_HOME_DIR"
chmod 700 "$CODEX_HOME_DIR"

# toml_str VALUE: VALUE as a TOML basic string. agent.conf already rejects
# $ ` and ", a backslash would need escaping, so refuse it instead.
toml_str() {
  case "$1" in
    *\\*|*\"*) echo "[codex-config] FATAL: unsupported character in path '$1'" >&2; exit 1 ;;
  esac
  printf '"%s"' "$1"
}

# hook_block EVENT: one [[hooks.EVENT]] group running codex-hook.sh EVENT.
hook_block() {
  printf '\n[[hooks.%s]]\n[[hooks.%s.hooks]]\ntype = "command"\ncommand = %s\n' \
    "$1" "$1" "$(toml_str "$HERE/codex-hook.sh $1")"
}

CONFIG="$CODEX_HOME_DIR/config.toml"
{
  echo "# Written by codex-config.sh on every agent launch. Edits here are lost."
  echo 'check_for_update_on_startup = false'
  echo 'project_doc_max_bytes = 262144'
  if [ -n "${CODEX_MODEL:-}" ]; then
    echo "model = $(toml_str "$CODEX_MODEL")"
  fi
  echo
  echo '[features]'
  echo '# ChatGPT apps connectors: tools the agent was never given on Claude.'
  echo 'apps = false'
  echo 'hooks = true'
  echo
  echo '[mcp_servers.dashi-channel]'
  echo 'command = "bash"'
  echo "args = [$(toml_str "$HERE/codex-channel-mcp.sh")]"
  echo 'default_tools_approval_mode = "approve"'
  echo 'startup_timeout_sec = 60'
  echo
  echo "[projects.$(toml_str "${PLUGIN_DIR:?PLUGIN_DIR unset}")]"
  echo 'trust_level = "trusted"'
  hook_block SessionStart
  hook_block UserPromptSubmit
  hook_block Stop
} > "$CONFIG.tmp"
mv -f "$CONFIG.tmp" "$CONFIG"

# --- AGENTS.md ---------------------------------------------------------------

# expand_imports FILE: print FILE with each "@relative/path" line replaced by
# that file's content (one level, paths relative to FILE's dir), the way
# Claude Code imports them. A missing import becomes a visible note.
expand_imports() {
  local file="$1" dir line target
  dir="$(dirname "$file")"
  while IFS= read -r line || [ -n "$line" ]; do
    if [[ "$line" =~ ^@([^[:space:]]+)$ ]]; then
      target="$dir/${BASH_REMATCH[1]}"
      if [ -f "$target" ]; then
        cat "$target"
        echo
      else
        echo "(missing import: ${BASH_REMATCH[1]})"
      fi
    else
      printf '%s\n' "$line"
    fi
  done < "$file"
}

section() {
  local title="$1" file="$2"
  [ -f "$file" ] || return 0
  printf '\n\n<!-- %s: %s -->\n\n' "$title" "$file"
  expand_imports "$file"
}

AGENTS="$CODEX_HOME_DIR/AGENTS.md"
{
  cat <<'NOTE'
# Runtime note (Codex)

You run on OpenAI Codex, not Claude Code. The instructions below were written
for Claude Code; they apply unchanged with these translations:

- CLAUDE.md files mentioned below are these instructions.
- The tool called `mcp__dashi-channel__reply` is the `reply` tool of the
  `dashi-channel` MCP server; the same holds for every `mcp__dashi-channel__*`.
- Telegram messages reach you as ordinary user messages that start with a
  `<channel ...>` tag. Answer them with the reply tool, never only in the
  terminal: the user reads Telegram, not this session.
NOTE
  if [ -n "${CLAUDE_CONFIG_DIR:-}" ]; then
    section "global rules" "$CLAUDE_CONFIG_DIR/CLAUDE.md"
    for f in "$CLAUDE_CONFIG_DIR"/rules/*.md; do
      [ -f "$f" ] && section "global rule" "$f"
    done
  fi
  section "agent workspace" "${AGENT_WS:?AGENT_WS unset}/CLAUDE.md"
  section "channel runtime" "$PLUGIN_DIR/CLAUDE.md"
} > "$AGENTS.tmp"
mv -f "$AGENTS.tmp" "$AGENTS"
