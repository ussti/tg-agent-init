#!/usr/bin/env bash
# Store a long-lived Claude token for this agent.
#
# Get the token on any computer with Claude Code: `claude setup-token` (lives about a
# year, unlike /login which lives about a month). Then on the server:
#     bash <agent>/.claude/bin/set-claude-token.sh
# paste the token (input is hidden) and restart the agent. Also accepts the token on stdin.
# Writes $SECRETS_DIR/claude-auth.conf (mode 600) atomically; never prints the value.
# A rejected token leaves the previous file untouched.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"
load_agent_conf

TARGET="$(auth_conf)"
# setup-token tokens start with sk-ant-oat; a token cut by a wrapped paste is far shorter.
TOKEN_RE='^sk-ant-oat[0-9]{2}-[A-Za-z0-9_-]{60,}$'

# A narrow terminal wraps the token, and the copy keeps the break: the first line alone can
# still look valid while the tail runs as a shell command. Take every line and glue them.
PASTE_TAIL_WAIT_S=0.5
if [ -t 0 ]; then
  read -r -s -p "Paste the token from 'claude setup-token' (hidden): " token || token=""
  # The rest of a pasted token is already buffered; drain it before the shell can see it.
  # Read by character (non-canonical): a tail pasted without its own newline is not a line
  # yet, so a line read would leave it for the shell. A newline arrives as an empty char.
  while IFS= read -r -s -n 1 -t "$PASTE_TAIL_WAIT_S" ch; do token+="$ch"; done
  echo
else
  token="$(cat)"
fi
token="$(printf '%s' "$token" | tr -d '\r\n\t ')"

if [ -z "$token" ]; then
  echo "[set-claude-token] no token entered; nothing changed" >&2
  exit 2  # the installer reads 2 as «skip, use /login»
fi
if ! [[ "$token" =~ $TOKEN_RE ]]; then
  echo "[set-claude-token] token looks wrong (not sk-ant-oat..., cut short, spaces or quotes); nothing changed" >&2
  exit 1
fi

mkdir -p -m 700 "$(dirname "$TARGET")"
tmp="$(umask 077; mktemp "$TARGET.XXXXXX")"
trap 'rm -f -- "$tmp"' EXIT
printf 'CLAUDE_CODE_OAUTH_TOKEN="%s"\n' "$token" > "$tmp"
chmod 600 "$tmp"
mv -f "$tmp" "$TARGET"
unset token
echo "[set-claude-token] saved. Restart the agent so it picks the token up:"
echo "    sudo systemctl restart ${AGENT_NAME:-<agent>}-agent"
