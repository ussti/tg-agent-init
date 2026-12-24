#!/usr/bin/env bash
# second-agent.test.sh -- two agents of one user share a tmux server: every window of the
# second agent must see its own TG_AGENT_CONF, not the one the server was started with.
set -euo pipefail

KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUN="$KIT/server/bin/run-agent.sh"
WORK="$(mktemp -d)"
# a private tmux server: the real one is never touched
export TMUX_TMPDIR="$WORK"
unset TMUX TMUX_PANE
trap 'tmux kill-server 2>/dev/null || true; rm -rf -- "$WORK"' EXIT
fail=0

ok() { echo "  ok   $*"; }
bad() { echo "  FAIL $*"; fail=1; }

# wait_file FILE: up to 10s for a non-empty file.
wait_file() {
  for _ in $(seq 1 100); do [ -s "$1" ] && return 0; sleep 0.1; done
  return 1
}

for a in first second; do
  mkdir -p "$WORK/$a"
  printf 'AGENT_NAME=%s\n' "$a" > "$WORK/$a/agent.conf"
  : > "$WORK/$a/channel.conf"
done

# the first agent starts the server, so its conf lands in the global environment
TG_AGENT_CONF="$WORK/first/agent.conf" tmux -f /dev/null new-session -d -s first
[ "$(tmux show-environment -g TG_AGENT_CONF)" = "TG_AGENT_CONF=$WORK/first/agent.conf" ] \
  && ok "setup: global environment holds the first agent" || bad "setup: global environment"

# run-agent's own lines for the second agent: session start and LAUNCH_CMD prefix
SESSION=second WORKDIR="$WORK/second" PANE_COLS=200 PANE_ROWS=50
TG_AGENT_CONF="$WORK/second/agent.conf" CHANNEL_CONF="$WORK/second/channel.conf"
export TG_AGENT_CONF
keys_conf() { echo "$WORK/no-keys"; }
eval "$(sed -n '/^tmux new-session/p; /^tmux set-environment/p; /^KEYS_CONF=/p; /^LAUNCH_CMD="/p; /^LAUNCH_CMD+="; set +a"/p' "$RUN")"

tmux send-keys -t second "$LAUNCH_CMD; echo \"\$TG_AGENT_CONF\" > '$WORK/pane'" Enter
wait_file "$WORK/pane" && [ "$(cat "$WORK/pane")" = "$TG_AGENT_CONF" ] \
  && ok "agent pane sees its own TG_AGENT_CONF" || bad "agent pane: $(cat "$WORK/pane" 2>/dev/null)"

tmux new-window -t second: "echo \"\$TG_AGENT_CONF\" > '$WORK/window'"
wait_file "$WORK/window" && [ "$(cat "$WORK/window")" = "$TG_AGENT_CONF" ] \
  && ok "new window sees its own TG_AGENT_CONF" || bad "new window: $(cat "$WORK/window" 2>/dev/null)"

exit "$fail"
