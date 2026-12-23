# Architecture

## Runtime

```
systemd: <name>-agent.service ── bin/run-agent.sh (main process, health loop)
                                   └─ tmux session <name>-agent
                                        └─ claude TUI  (--dangerously-load-development-channels
                                             │           server:dashi-channel)
                                             └─ bun MCP server = dashi-channel plugin
                                                  ├─ Telegram long polling / sendMessage
                                                  ├─ webhook 127.0.0.1:<port> (hooks → plugin)
                                                  └─ DM file inbox + one watcher per chat
systemd: <name>-ratewatch.service ── bin/ratewatch.sh (watches the tmux pane)
cron: auth-monitor, snapshot, cleanup-media, learnings-lint, memory rotation
```

- The TUI needs a PTY, hence tmux. `run-agent.sh` exits when bun, the webhook port or
  the tmux session disappears; `Restart=always` respawns the whole stack.
- Private messages use the file inbox (patch 0007): the plugin commits each DM to disk
  and a watcher pastes it into the pane with a verified Enter, so a message cannot be
  lost to a dropped MCP notification.
- Swarm tasks arriving on `/hooks/agent` for an inbox-mode chat take the same path
  (patch 0012). The plugin answers 200 only after the file is fsync'd, so «acked» on the
  sender means durably queued on this host, not yet read by the model.
- `ratewatch.sh` handles the two silent freezes: the rate-limit menu (answers «wait»)
  and a stuck composer (presses Enter once the pending text is stable across two polls
  with no active turn).

## Layout on the server

```
~/agents/<name>/.claude/            AGENT_WS
  CLAUDE.md, core/                  identity + memory (hot/warm/cold), from core/
  hooks/, scripts/, skills/         core hooks + server hooks, memory scripts
  bin/                              server scripts (run-agent, ratewatch, crons)
  agent.conf                        non-secret settings, KEY="value"
  dashi-plugin/plugin/              built plugin; the Claude session's project dir
    .claude/settings.json           hooks + permissions for the plugin session
  state/telegram/config.json        plugin config (mode 600)
  logs/
~/.config/tg-agent/<name>/          secrets (700): channel.conf, claude-auth.conf
~/.claude-agent-<name>/             CLAUDE_CONFIG_DIR, one per agent
```

The Claude session runs in the plugin dir, so `~/agents/<name>/.claude/CLAUDE.md` loads
as an ancestor and core hooks are called with `CLAUDE_PROJECT_DIR=<agent home>`.

## Default kit (kit/)

`kit/` holds the skills every agent gets (grouped by category, listed in
`kit/manifest.tsv`), the helper programs `agent-keys` and `agent-login`, the web-tool
routing rule and the tool map. It sits outside `core/` because `core/` is synced from the
core source repo and overwritten by `scripts/sync-core.sh`; anything the kit appends to
`core/rules.md` or `tools/TOOLS.md` is therefore added by `kit/install-kit.sh`, once, with
a heading as the idempotency guard. The installer copies the kit to `$AGENT_WS/kit`, links
each skill into `$AGENT_WS/skills/`, and installs pinned upstream tools and plugins;
optional items only warn on failure. Keys go to `keys.env` in the secrets directory, never
into the agent home. See `kit/README.md`.

## Configuration

Plugin precedence: env > `state/telegram/config.json` > built-in defaults. Upstream
defaults contain the upstream author's bot and user IDs; both layers override them, and
the installer test asserts no upstream ID survives. `webhook.enabled`, `owner_chat_ids`
and `permission_relay` exist only in config.json.

`agent.conf` and `channel.conf` are plain `KEY="value"` lines readable by both bash
`source` and systemd `EnvironmentFile`; the installer rejects `"`, `$`, backticks and
backslashes in values.

## Hooks in the plugin session

| Event | Hooks |
|---|---|
| PreToolUse | block-dangerous (Bash), protect-files (Edit/Write) |
| PostToolUse | log-commands |
| UserPromptSubmit | post-to-webhook, inject-channel-reminder, local-recall, correction-detector, cross-surface prompt (tg) |
| Stop | write-handoff, post-to-webhook |
| PreCompact | precompact-backup |

The plugin writes the last `reply` text into `core/hot/recent-plugin.md`;
`write-handoff` merges hot files into `core/hot/handoff.md`, which CLAUDE.md includes.
That is how context survives `/compact` and restarts.

## Shared memory across surfaces

The owner also opens Claude Code sessions in the agent folder (`~/agents/<name>`: Claude
Desktop over SSH, a terminal, Claude Code on the phone). Claude Code reads project
`settings.json` only from the session's cwd, so these sessions load the workspace
`settings.json` and the bot (cwd = the plugin dir) loads only the plugin's.

| Surface | Writes its turns to | Gets the other surface's turns |
|---|---|---|
| Telegram bot | `core/hot/recent-plugin.md` (the plugin) | `cross-surface.mjs prompt --self tg` |
| Claude Code sessions | `core/hot/recent.md` (`cross-surface.mjs stop`, workspace settings only) | `cross-surface.mjs prompt --self claude-code` |

- Entries share the plugin's format (`### YYYY-MM-DD HH:MM [tag]`, local time); Claude Code
  entries are tagged `claude-code` and carry `<!-- s:<session> -->`, so two Claude Code
  sessions (mac and phone) see each other but not themselves.
- Local time means the agent's zone: the bot gets `TZ` from `agent.conf` at launch, SSH
  sessions run in the server's zone, so the hook sets `TZ` from `agent.conf` itself.
- The workspace Stop command is `cross-surface.mjs stop; write-handoff.sh` in one command:
  hooks of one group run in parallel, and the merge must see the new entry.
- On each prompt the hook injects what the other surface wrote since this session last
  looked (state in `state/cross-surface/<session>.json`, at most 8 entries), and
  `core/hot/tasks.md` (absolute path: the bot's cwd is the plugin dir) when it changed. The
  first prompt of a session starts from the newest entry of `handoff.md`, which is already in
  its context, and gets the other surface's turns the handoff has not caught up with yet.
- Claude Code entries are appended under `recent.md.lock`; prompts in the state files are
  stored redacted and cut, mode 0600.
- `update.sh` migrates an installed workspace `settings.json` with
  `scripts/migrate-ws-settings.py` (adds the two commands, keeps everything else, backed up
  and restored on rollback) and creates `tasks.md` when it is missing.

## Team layer (install-fleet.sh)

```
                 ┌──────────── G-Brain (upstream public-gbrain-agentos + patches) ────────────┐
agent A ─ MCP ──▶│ gbrain-memory :8767   gbrain-recall :8768   gbrain-swarm :8766 ── Postgres  │
agent B ─ MCP ──▶│                                   gbrain-swarm-worker ─┐                   │
                 └────────────────────────────────────────────────────────┼───────────────────┘
                     webhook 127.0.0.1:<agent port>/hooks/agent (bearer)  ▼
                                                    agent B's dashi-channel plugin → TUI prompt
```

- One brain per server, one bearer token per agent (`issue-agent-token.py`), stored as
  `GBRAIN_BEARER` in the agent's `channel.conf`. The pane sources that file, so
  `${GBRAIN_BEARER}` in the plugin's `.mcp.json` resolves at session start; the token
  never lands in the agent tree. `settings.local.json` enables the three servers.
- The swarm worker reads `/etc/gbrain/fleet.env` through the drop-in
  `gbrain-swarm-worker.service.d/tg-agent-fleet.conf`: `AGENT_GATEWAYS` (agent → webhook
  URL), `AGENT_GATEWAY_AUTH` (agent → `bearer:env:FLEET_<NAME>_WEBHOOK_TOKEN`, the
  plugin's webhook secret), `OWNER_CHAT_ID`, `COORDINATOR_AGENT`. Tasks sent to the
  coordinator are ack-only; other agents execute, report to the owner and notify the
  coordinator.
- Patch 0001 removes `agentId` from the worker's webhook body; without it every delivery
  to a dashi webhook gets 404. install-fleet refuses a brain that lacks it.
- Patch 0002 makes upstream's first install start on a clean server and sets
  `GBRAIN_TOOLS=all`: upstream's default `core` hides tools the team rules rely on.
  Patch 0003 keeps notes with non-Latin titles in separate files.
- `/etc/gbrain/tg-agent-fleet.installing` marks an unfinished first install, so a plain
  re-run resumes it instead of refusing the half-built folder.
- `core/rules.md` of each agent gets a block between `team-layer:start/end` markers,
  rendered from `server/templates/team-rules.md`; a re-run replaces it in place.
- Team state: `~/.config/tg-agent/fleet.conf` (`FLEET_AGENTS`, `FLEET_COORDINATOR`).
  `/etc/gbrain/tg-agent-fleet.marker` records that the kit installed the brain; a brain
  without it needs `--use-existing-brain`, which also rotates tokens.
- Backup: `server/fleet/gbrain-backup.sh`, cron 03:17 as root, `pg_dump -Fc` + vault
  tarball into `/var/backups/gbrain`, 14 days kept. Restore steps are in the script header.
- Smoke: `server/fleet/mcp-smoke.py` does what Claude Code does on each server
  (`initialize`, keep `Mcp-Session-Id`, `notifications/initialized`) and then calls one
  read-only tool with the agent's token: `slot_list`, `recent`, `stats`. Upstream runs
  the servers in stateful streamable-http mode, so a bare `tools/list` without a session
  gets 400; and the bearer is checked only inside tool handlers, so `tools/list` would
  pass with any token. Any failure stops the run.
- Guards run before the first token is issued, because issuing revokes the agent's
  previous token: foreign worker drop-ins, missing `.mcp.json` / `core/rules.md`, an
  unknown coordinator. Rotation together with `--no-restart` is refused (live agents
  would keep dead tokens). A brain dir without the brain's python or token script is
  refused instead of installed over. Ports 8766-8768 are fixed by upstream's units.
- Swarm delivery: the dashi webhook commits a swarm task to the agent's inbox as a file
  before answering 200 (patches 0012, 0013), and the watcher pastes it into the session
  and proves the submit. An unconfirmed submit is retried with backoff and ends in
  `inbox/.dead-letter/` with an owner alert, so a task is no longer lost silently when
  the session is busy or restarting.
- Known limits: if the watcher is killed after the short anchor of a split message was
  pasted but before the rest, the retry presses Enter and submits only the anchor. If the
  composer is never found (a modal that stays open), delivery is deferred without an
  attempt count or an alert; the watcher log shows `injection deferred`.

## Build

`vendor/dashi-plugin/` is an untouched `git archive` of the pinned upstream commit.
`scripts/build-plugin.sh` copies it and applies `patches/dashi-plugin/*.patch` in order;
the installer runs this at install time. `core/` is synced from the core source repo by
`scripts/sync-core.sh` (version in `core/CORE_VERSION`). The brain follows the same
pattern: `vendor/public-gbrain-agentos/` + `patches/public-gbrain-agentos/` →
`scripts/build-gbrain.sh`, run by install-fleet.

## Tests

`tests/run-tests.sh`: leak scan, `bash -n` on every script, ratewatch detector tests,
and a full non-interactive install into a throwaway HOME (network and `bun install`
skipped) with checks on file modes, placeholders, IDs, hook targets and unit rendering.
Then the brain build (worker tests when `GBRAIN_TEST_PYTHON` is set) and an install-fleet
run over two agents against a fake token issuer, fake `systemctl` and
`tests/fake-brain-mcp.py` (stateful like upstream: 400 without a session, bad token →
tool error): tokens, `.mcp.json`, rules block, `fleet.env`, drop-in, cron, smoke with
live and dead tokens, idempotent re-run, rotation, adoption of an existing brain and
every refusal, including that refusals issue no tokens.
`--with-plugin` adds the plugin build, typecheck and its test suite.

`tests/live/fleet-live.sh` (workflow `fleet-live`, CI runners only) runs install-fleet for
real on Ubuntu 22.04 and 24.04: apt, Postgres, systemd, the embedding model, two stub
agents, a broken install and its re-run, recall across agents, task delivery, backup.
