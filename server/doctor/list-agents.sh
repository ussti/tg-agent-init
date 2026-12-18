#!/usr/bin/env bash
# list-agents.sh -- the agents on this server: name, Linux user, unit states, workspace.
# Read-only. Agents are found at run time (every agent.conf under /home), never from a
# list written at install, so an agent added later is seen too.
# Two kinds: Claude agents (<home>/.../.claude/agent.conf, system units <name>-agent and
# <name>-ratewatch) and Codex agents from codex-agent-init
# (<home>/.local/share/codex-agent-init/agent.conf, systemd --user unit krotov-telegram).
# Usage: list-agents.sh [--conf-paths]   (--conf-paths: only the agent.conf paths)
# Run it with sudo: other users' homes are not readable otherwise.
set -euo pipefail

usage() { echo "usage: list-agents.sh [--conf-paths]" >&2; }
case "${1:-}" in
  "" | --conf-paths) ;;
  *) usage; exit 2 ;;
esac

R="${TG_DOCTOR_ROOT:-}"          # test root prefix; empty on a server
readonly MAX_DEPTH=6             # /home/<user>/agents/<name>/.claude/agent.conf is 5
readonly CODEX_CONF_REL=.local/share/codex-agent-init/agent.conf
readonly CODEX_UNIT=krotov-telegram.service

# Value of KEY="value" (quotes and CR optional) from a conf file; never sourced.
conf_get() { sed -n "s/^$2=\"\{0,1\}\([^\"]*\)\"\{0,1\}\r\{0,1\}$/\1/p" "$1" | head -1; }

unit_state() {
  command -v systemctl > /dev/null || { echo "?"; return 0; }
  systemctl is-active "$1" 2> /dev/null || true
}

# A Codex agent's unit lives in its user's systemd manager (needs root and lingering).
user_unit_state() {  # user_unit_state <user> <unit>
  command -v systemctl > /dev/null || { echo "?"; return 0; }
  systemctl is-active --user -M "$1@" "$2" 2> /dev/null || true
}

find_confs() {
  [ -d "$R/home" ] || return 0
  {
    find "$R/home" -mindepth 3 -maxdepth "$MAX_DEPTH" -path '*/.claude/agent.conf' \
      -not -path '*.bak_*' -not -path '*/backups/*' 2> /dev/null || true
    local h
    for h in "$R"/home/*/; do
      [ -f "$h$CODEX_CONF_REL" ] && echo "$h$CODEX_CONF_REL"
    done
  } | sort
}

# Without root a home that is not readable hides its agents: say so on stderr.
note_unreadable() {
  local h
  [ "$(id -u)" -ne 0 ] && [ -d "$R/home" ] || return 0
  for h in "$R"/home/*/; do
    [ -d "$h" ] || continue
    if ! [ -r "$h" ] || ! [ -x "$h" ]; then
      echo "note: cannot read ${h%/}; run with sudo to see all agents" >&2
    fi
  done
}

note_unreadable
mapfile -t confs < <(find_confs)

if [ "${1:-}" = "--conf-paths" ]; then
  [ "${#confs[@]}" -eq 0 ] || printf '%s\n' ${confs[@]+"${confs[@]}"}
  exit 0
fi

rows=()
seen=" "
# ${a[@]+"${a[@]}"}: an empty array is "unbound" under set -u in bash before 4.4
for c in ${confs[@]+"${confs[@]}"}; do
  rel="${c#"$R"/home/}"
  user="${rel%%/*}"
  name="$(conf_get "$c" AGENT_NAME)"
  if [ "${c%"/$CODEX_CONF_REL"}" != "$c" ]; then
    rows+=("$(printf '%-16s %-12s %-10s %-10s %s' "$name" "$user" \
      "$(user_unit_state "$user" "$CODEX_UNIT")" "-" "$(conf_get "$c" AGENT_HOME) (codex)")")
    continue
  fi
  ws="$(conf_get "$c" AGENT_WS)"
  seen+="$name "
  rows+=("$(printf '%-16s %-12s %-10s %-10s %s' "$name" "$user" \
    "$(unit_state "$name-agent.service")" "$(unit_state "$name-ratewatch.service")" "$ws")")
done

if command -v systemctl > /dev/null; then
  while read -r unit _; do
    name="${unit%-agent.service}"
    case "$seen" in *" $name "*) continue ;; esac
    rows+=("$(printf '%-16s %-12s %-10s %-10s %s' "$name" "?" \
      "$(unit_state "$unit")" "$(unit_state "$name-ratewatch.service")" "(no agent.conf)")")
  done < <(systemctl list-units '*-agent.service' --all --no-legend --plain 2> /dev/null || true)
fi

if [ "${#rows[@]}" -eq 0 ]; then
  echo "no agents found"
  exit 0
fi
printf '%-16s %-12s %-10s %-10s %s\n' NAME USER AGENT RATEWATCH WORKSPACE
printf '%s\n' ${rows[@]+"${rows[@]}"}
