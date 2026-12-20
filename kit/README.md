# Default kit

The skills and tools every agent gets after `install-server.sh`. The kit is a folder of
skills grouped by category plus a few helper programs. It lives outside `core/` on
purpose: `core/` is synced from the core source repo and overwritten, the kit is owned
here.

```
kit/
  manifest.tsv         category, skill, kind -- the single list of kit skills
  skills/<category>/<skill>/SKILL.md
  bin/agent-keys       add API keys (hidden input, live check)
  bin/agent-login      Google / GitHub / Vercel logins
  rules/web-tools.md   internet-tool routing rule, appended to core/rules.md
  TOOLS-kit.md         tool map, appended to tools/TOOLS.md
  config/              agent-browser safety config
  install-kit.sh       the installer
```

`install-kit.sh <AGENT_WS> <CLAUDE_CONFIG_DIR>` copies the kit to `$AGENT_WS/kit`, links
every manifest skill into `$AGENT_WS/skills/`, appends the routing rule and the tool map
(each once, a heading guards a rerun), then installs upstream tools and plugins. A network
failure only warns; the install never dies on an optional item.

## Skills

Categories: system, research, office, media, dev. Key or login column: every one is
optional, Enter skips, add it later with the command shown.

| Category | Skill | Key or login | Later command |
|---|---|---|---|
| system | superpowers (plugin) | none | |
| system | skill-creator | none | |
| system | skill-finder | none | |
| system | agent-introspection | none | |
| system | learnings | none | |
| system | quick-reminders | none | |
| system | onboard | none | |
| system | check (`/check`, `agent-selfcheck`) | none | |
| research | perplexity-research | `PERPLEXITY_API_KEY` (paid) | `agent-keys add perplexity` |
| research | agent-browser | none | |
| research | markdown-new | optional `JINA_API_KEY` | `agent-keys add jina` |
| research | crawl4ai | none | |
| research | last30days | optional `BRAVE_API_KEY`, `SCRAPECREATORS_API_KEY` | `agent-keys add brave` / `scrapecreators` |
| office | gws | Google login (own OAuth client) | `agent-login google` |
| office | cal | `CAL_API_KEY` | `agent-keys add cal` |
| office | finance | Google login (same as gws) | `agent-login google` |
| media | groq-voice | `GROQ_API_KEY` (free) | `agent-keys add groq` |
| media | youtube-transcript | optional `TRANSCRIPT_API_KEY` (paid) | `agent-keys add transcriptapi` |
| dev | senior-brainstorm | none | |
| dev | GitHub | optional login | `agent-login github` |
| dev | Vercel (plugin) | optional login | `agent-login vercel` |

## Sources and licenses

Third-party programs come only from their official source, at the pinned version.

| Item | Source | License |
|---|---|---|
| superpowers | plugin `superpowers@claude-plugins-official` | MIT |
| skill-creator | bundled copy, anthropics/skills | Apache-2.0 (`skills/system/skill-creator/LICENSE.txt`) |
| agent-browser | npm `agent-browser` (Vercel Labs), version in `versions.env` | Apache-2.0 |
| crawl4ai | pipx `crawl4ai`, version in `versions.env` | Apache-2.0 |
| last30days | git `mvanhorn/last30days-skill` at the commit pinned in `versions.env` | MIT |
| telegram-mcp (optional, `agent-telegram setup`) | git `chigwell/telegram-mcp` at the commit pinned in `versions.env`, dependencies hash-locked from its `uv.lock` | Apache-2.0 |
| gws | pipx `gws-cli`, version in `versions.env` | MIT |
| Vercel | plugin `vercel@claude-plugins-official`, CLI `vercel`, version in `versions.env` | see upstream |
| GitHub | `gh`, install per https://github.com/cli/cli#installation | see upstream |
| senior-brainstorm | our skill, `skills/dev/senior-brainstorm/LICENSE` | MIT |
| skill-finder, agent-introspection, learnings, quick-reminders, onboard, check, perplexity-research, markdown-new, groq-voice, youtube-transcript, cal | our skills (some with an upstream base; no separate license file) | see upstream |

yt-dlp (for youtube-transcript) is installed with pipx from the official package.

All pins live in `kit/versions.env`. A weekly GitHub Actions job
(`.github/workflows/versions.yml`) checks for newer releases and opens a PR with the
bump and the results of a clean install; merge it only after checking on a real server.

## Add a skill

1. Create `kit/skills/<category>/<skill>/SKILL.md` (frontmatter with `name` and a
   `description` that does not overlap with its neighbours).
2. Add a row to `kit/manifest.tsv`: `<category><TAB><skill><TAB>bundled`.
3. Add the skill to `TOOLS-kit.md` and the table above. `tests/run-tests.sh` fails when a
   manifest skill is missing from the tool map.
4. If the skill needs a key, add the service to `SERVICES` in `kit/bin/agent-keys`.
5. Run `scripts/leak-scan.sh` and `tests/run-tests.sh`.
