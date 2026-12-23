# Vendored components

## dashi-plugin

- Upstream: https://github.com/qwwiwi/dashi-plugin-claude-code
- Pinned commit: see `UPSTREAM_COMMIT`
- License: Apache License 2.0 (`dashi-plugin/LICENSE`); copyright stays with the upstream authors
- `vendor/dashi-plugin/` is an unmodified `git archive` of the pinned commit.
  Do not edit files there — every change lives in `patches/dashi-plugin/`.

### Statement of changes (Apache-2.0 §4b)

`scripts/build-plugin.sh` copies the upstream tree and applies these patches in order:

| Patch | Change |
|---|---|
| 0001 memory-read-reply-tool-args | Hot memory records the text of the last `reply` tool call instead of the last assistant text block; fixes an off-by-one when a turn ends on a tool call. Synthetic `tool_result` user messages no longer count as a turn boundary. |
| 0002 status-simple-typing-option | `status.simple_typing` / `TELEGRAM_STATUS_SIMPLE_TYPING`: collapse activity status into a plain «typing…» indicator. |
| 0003 redact-keep-html-closing-tags | Redactor no longer swallows closing HTML tags adjacent to a masked value. |
| 0004 telegram-flood-window-latch | Rate limiter latches an active flood window per chat and refuses retries beyond the wait budget instead of probing the API inside the ban. |
| 0005 telegram-flood-deadline-persists | Flood deadlines are persisted in the state dir and restored on boot, so a restart does not extend the ban. |
| 0006 tests-simple-typing-fixtures | Test fixtures carry the new `simple_typing` field. |
| 0007 dm-file-inbox-delivery | `TELEGRAM_DM_DELIVERY_MODE=inbox`: private messages are committed as files and pasted into the TUI by the multichat watcher with a verified Enter, instead of an MCP notification that can be lost. |
| 0008 memory-hot-filename-from-config | `HOT_MEMORY_FILENAME` is resolved once at bootstrap and passed to the memory writer as config (`hotFilename`), so the hot file name (e.g. `recent-plugin.md`) actually takes effect. |
| 0009 tests-memory-fixtures-and-fake-api | Memory tests use reply-tool fixtures (follows 0001); fake Telegram API implements `editRichMessage`. |
| 0010 tests-redact-regressions | Regression tests: Drive file IDs, hyphenated IDs and URL slugs stay unmasked. |
| 0011 claude-md-raw-html-reply-rule | `plugin/CLAUDE.md`: rule to pass raw HTML tags to `reply` and escape only literal `& < >`. |
| 0012 webhook-file-inbox-delivery | `POST /hooks/agent` messages to a chat in DM inbox mode (0007) are committed as inbox files (fsync + rename) before the 200, and a failed commit answers 503 so the sender retries. Each one carries a unique `delivery_id` that the watcher uses as its submit fingerprint. Other chats keep the MCP notification. |
| 0013 inbox-confirm-retry-dedupe | Attach-mode watcher: the paste echo and the submit must be proven by a delta against a pre-paste snapshot (a stale `[Pasted text #N]` placeholder no longer counts), and a unique fingerprint is pasted as a separate short anchor so it stays visible in a collapsed paste. An unconfirmed message stays queued with exponential backoff and in order (`inbox/.retry/`), is retried without re-pasting a body that may already be in the TUI, and after `MULTICHAT_REDELIVER_MAX` attempts moves to `inbox/.dead-letter/` with an ERROR line and an owner alert via `MULTICHAT_ALERT_CMD`. Webhook: a retried POST of the same swarm task nonce is deduped (`webhook-seen/`, 7-day TTL) and answers 200 `duplicate:true`; the nonce marker is two-phase (`pending <id>` until the inbox file is durable), and a retry that finds it pending gets 503, never an early 200. The composer is only a column-0 `❯` under a `───` frame, so a `❯` inside a pasted body or a menu pointer is not mistaken for it. The retry record is written before the paste and carries the tmux pane token: a killed watcher does not paste twice, and a restarted TUI gets a fresh paste (an unknown token on either side keeps the phase). A retry presses Enter only on its own placeholder. The webhook removes a nonce marker only while it still holds its own claim. |
| 0014 watcher-queued-confirm | Attach-mode watcher: Claude Code shows a submitted `<channel source="X" …>` prompt above the composer only as `← X: <first body line…>`, so the fingerprint never appears there, and a message queued behind a running turn adds no new generating indicator. The snapshot now counts lines that start with this message's own preview (`← X: ` plus the first 16 chars of the first body line, `preview_needle`); with a unique fingerprint, a cleared composer plus more such lines than in the pre-paste snapshot confirms the submit. Another message's preview and indented agent output do not count. Redelivery is unchanged: a preview that scrolled off before the check still ends in dead-letter, as before. Fixes false dead-letters for messages that did reach the session. |
| 0015 menu-onboard-check | The bot's «/» menu lists the kit's `/onboard` and `/check` after the plugin commands (`AGENT_MENU_COMMANDS`, `MENU_COMMANDS`). They are not in `KNOWN_COMMANDS`, so a tap reaches the agent session as an ordinary message, like typing the command. The menu stays owner-only. |
| 0016 update-restart-commands | `/update` and `/restart` in Telegram: the bare command sends a confirm card (like `/new`); a tap runs `$AGENT_WS/bin/self-update.sh` detached (setsid, no TMUX) so it survives the restart it triggers. The script writes its result to `state/self-update.json`, and the plugin reports it to the owner once. Owner DM only, card expires in 2 minutes, a double tap runs once, a lock file blocks parallel runs (stale after 20 minutes). Without `self-update.sh` the command explains a one-time manual update is needed. |
| 0017 strip-upstream-internal-notes | Upstream's internal working notes are removed from the built tree: the HTML migration plans in `artifacts/`, `docs/dev/goals/tmux-channel-migration/` and `ops/sudoers/thrall.sudoers`. Nothing references them. Two code comments and a test phrase that named the upstream author's internal projects are reworded; executable code is unchanged. The README attribution stays. |

Refreshing upstream: `scripts/update-vendor.sh` (keeps the old tree if any patch stops applying).

## public-gbrain-agentos

- Upstream: https://github.com/qwwiwi/public-gbrain-agentos
- Pinned commit: see `GBRAIN_UPSTREAM_COMMIT`
- License: Apache License 2.0 (`public-gbrain-agentos/LICENSE`); copyright stays with the upstream authors
- `vendor/public-gbrain-agentos/` is an unmodified tree of the pinned commit, checked by
  `GBRAIN_TREE_SHA256` in the leak scan. Do not edit files there — every change lives in
  `patches/public-gbrain-agentos/`.

### Statement of changes (Apache-2.0 §4b)

`scripts/build-gbrain.sh` copies the upstream tree and applies these patches in order;
`install-fleet.sh` runs upstream's `scripts/install.sh` from the result.

| Patch | Change |
|---|---|
| 0001 swarm-worker-drop-agentid | The swarm worker no longer sends `agentId` in the webhook body: the dashi-plugin webhook treats it as a routing key and answers 404 for any value but its own. The worker test asserts the field is absent. |
| 0002 installer-first-start | The installer keeps `vault/` and the model cache on re-runs, downloads the model as the service user into the folder the services read, enables all MCP tools, installs Caddy only when `DOMAIN` is set, and drops a smoke test that always failed. |
| 0003 memory-non-latin-titles | A note title with non-Latin letters gets a short hash in its file name; before, such notes shared one path and overwrote each other. Tests added. |
