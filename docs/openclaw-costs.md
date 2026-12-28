# OpenClaw LLM cost traps

Two recurring patterns have caused unexpected Anthropic API credit burn on this instance. Both are documented here as a reference for future upgrades and new OpenClaw-written features.

---

## Pattern 1: OpenClaw uses LLM for tasks that don't need one

When asked to implement a periodic task, OpenClaw consistently reaches for an LLM `agentTurn` even when a deterministic shell script is the correct tool. This has been observed multiple times and should be treated as a known default behaviour to push back on.

**Canonical example — Hermes health check (May 2026):**
The request was: "add a heartbeat to check the Hermes instance." A correct implementation reads a heartbeat JSON file via SSM and checks whether the gateway process is running — two shell commands. OpenClaw instead created a cron job with `"kind": "agentTurn"` that sent the full question to Sonnet 4.6 every 30 minutes. This burned ~$91 in 1.5 days before being caught.

**What to check when OpenClaw proposes a new cron job or script:**
- Is the payload type `agentTurn`? If the task is purely informational (read a file, check a process, compare a timestamp), it should be a shell script, not an agent turn.
- Does any script call `openclaw` CLI, or make HTTP requests to an LLM API? If yes, question whether the LLM is actually needed.
- Could a `systemEvent` (fires a message into the main session) be replaced with a plain Slack webhook call for notifications?

**The fix pattern:** Replace `agentTurn` cron jobs with shell scripts that use the Slack API directly for alerts. See `infra/scripts/hermes-health-check.sh` and `openclaw-heartbeat-check` as reference implementations.

---

## Pattern 2: OpenClaw 2026.5.22 introduced default-on LLM features

The upgrade from 2026.4.15 → 2026.5.22 (performed 2026-05-25) silently enabled two new features that make real inference calls without asking for consent or documenting an off-switch.

### `agents.defaults.heartbeat` — DISABLED

A built-in agent heartbeat that sends a full Sonnet turn every 30 minutes to check gateway liveness. Neither feature existed in 2026.4.15; both appeared immediately after the upgrade.

**Cost at Sonnet 4.6 rates:** roughly $60/day if undetected. Combined with the Hermes health check above, the instance was burning ~$60/day until credits were exhausted.

**Current state (2026.11.x and later):** the heartbeat is an ordinary automation, `heartbeat-main` ("Heartbeat (main)"), every 30 min, `agentTurn` — and it is **disabled**. The config key `agents.defaults.heartbeat` is retired: its presence makes the config invalid and the gateway refuses to start. `doctor --fix` converts the old key into the automation and preserves its disabled state (verified 2026-11-18).

After every upgrade, confirm it is still off (via SSM, `HOME=/root`, gateway running):

```bash
openclaw health | grep -i heartbeat        # must say: Heartbeat interval: disabled (main)
```

If it is enabled: `openclaw system heartbeat disable` (only touches the setup/doctor-created heartbeat jobs). With the gateway stopped, read the state DB instead: `sqlite3 -readonly /root/.openclaw/state/openclaw.sqlite "select name, enabled from cron_jobs"`.

**History (2026-05-27 → 2026-11-18):** disabled via `agents.defaults.heartbeat.every: "0m"`. Removing the key did **not** disable it — OpenClaw fell back to the 30-minute default when the key was absent (this kept it running between 19:13 May 26 and the fix on May 27). `{ "enabled": false }` and a bare `false` were invalid schema.

### `sidecars.model-prewarm` — startup sidecar, probably not recurring

The `sidecars.model-prewarm` phase (~2.6s) appeared in liveness logs and was initially suspected to be a separate recurring 30-minute cost driver. Based on upstream GitHub issues this is more likely a **one-time gateway startup sidecar** — a synchronous model warmup that runs shortly after each restart, not on a recurring schedule.

The liveness log entries that appeared ~30 minutes apart on May 25 are explained by the gateway restarting multiple times during the upgrade process that day; `recentPhases` reports what ran in the last liveness cycle, so a startup prewarm would show up in every post-restart liveness report.

**Likely cost:** A one-off small inference call per gateway restart. Not a recurring cost driver.

**Validation:** After re-enabling the Anthropic API key, monitor with:
```bash
journalctl -u openclaw-gateway -f | grep -Ei 'heartbeat|prewarm|embedded run agent'
```
If `model-prewarm` only appears within a few minutes of restarts and 30-minute LLM calls have stopped, the heartbeat fix was the complete solution.

---

## Pattern 2b: OpenClaw 2.0 (v2026.8.1) added more default-on LLM features

Both arrived default-on with OpenClaw 2.0 ("the largest update"), auto-creating their cron jobs on first start after upgrade with no opt-in prompt — same pattern as the heartbeat incident, at lower frequency.

| Feature | Cost | Status |
|---|---|---|
| `plugins.entries.memory-core.config.dreaming` — "Grounded Dreaming", daily 3am model-backed memory consolidation cron job (`memory-core:memory-dreaming-promotion`) | Unmeasured, 1x/day | **Retired upstream in 2026.12.22.** Was disabled in config from 2026-09-12; doctor removed the config key and the dreaming state rows on upgrade. |
| `plugins.entries.skill-workshop.config.autonomous.mode` (was `skills.workshop.autonomous.mode` before 2026.12.13) — weekly `agentTurn` cron job (`skill-collection-review:<agent>`) with `exec`/`write`/`edit` tool access against the workspace, unsupervised | Unmeasured, 1x/week; unattended write/exec is also a safety concern | **Disabled** in config (2026-09-12): `autonomous.mode=off`. (`approvalPolicy=pending` was also set until 2026.11.x removed the key with Skill Workshop proposals.) |

`openclaw automations disable` refuses to touch either job (`system-owned monitor jobs cannot be edited by cron clients`); they must be turned off via `openclaw config set`, which is why bootstrap sets them at install time (see `infra/scripts/bootstrap.sh.tpl`). After any major-version upgrade, re-check both keys survived migration, the same way the heartbeat key is re-checked.

---

### Evaluated 2026-12-16 (new in 2026.12.13)

- **`agents.defaults.promptCacheKeepWarm` — DISABLED** (set to `false` on the instance and in bootstrap). The feature is on unless the key is explicitly `false` (`dist/prompt-cache-keep-warm-*.mjs`). After a conversation it pings the model to keep the prompt cache alive. Pings per series are capped from model pricing at about half the cost of rewriting the cache (about 9 pings with Anthropic's 1-hour cache, 5 with the 5-minute cache, hard cap 24), and a series stops after 12 h. Cron, subagent and ACP sessions are excluded. No session had been pinged on this host yet. It was turned off anyway because replies in a Slack DM usually come hours apart, so the pings would mostly be wasted. Idle compaction (`compaction.idle`) depends on it.
- **`gateway.controlUi.sessionObserver` — on by default, unused.** While a Control UI tab is open, it has each agent's utility model write live session digests. Turn it off before using the UI (see `openclaw-operations.md#control-ui-web-app--not-in-use`).
- **`agents.defaults.systemAgent` — no action.** It only selects which agent's model and credentials own "ambient system-agent and Custodian" inference. Custodian appears only in Control UI assets and never in 14 days of gateway logs.

---

## Pattern 3: URL-free search fallback causes link hallucination

**Observed:** 2026-05-28, Daily AI News Brief, session `da8480d9`.

OpenClaw's default `web_search` provider is Kimi (via OpenRouter). Kimi does not support a `freshness` parameter. When the model passes `freshness: "day"`, Kimi returns `unsupported_freshness` and OpenClaw automatically falls back to Gemini. Gemini's native grounding returns narrative summaries with no per-article URLs.

The model had genuine story content from those summaries but no links to attach to it. Rather than omitting stories it couldn't verify, Haiku fabricated plausible-looking URLs — correct Slack format, wrong destinations.

**Fix applied to `ai-news-brief-update.sh`:**
1. Explicit prompt instruction not to pass a `freshness` parameter (use date strings in query text instead)
2. Mandatory URL verification gate: every story must be confirmed via `web_fetch` before inclusion; stories with unverified URLs must be dropped, not fabricated
3. Count changed from exactly 10 to 5–10 verified stories — removes the structural pressure to invent links to hit a hard target

**What to check if links are broken again:**
- Session events: did searches route to `gemini` instead of `kimi`? If so, the freshness instruction is being ignored or a new model is reintroducing it
- Did the model skip `web_fetch` calls? Count `web_fetch` tool calls in the session — should be at least as many as the number of stories in the brief
- Check `tools.web.search.provider` (`openclaw config get tools.web.search.provider`) — if blank, the coding-profile default (Kimi) is in use; Brave or Perplexity would be more reliable alternatives and both support freshness filtering natively

---

## Monitoring recommendations

- Watch the Anthropic usage dashboard after every upgrade. Any new per-30-minute entries are a red flag.
- The `openclaw-heartbeat-check` script (runs every 10 min via `/etc/cron.d/openclaw-heartbeat`) is deterministic and does not use any LLM. It is safe.
- The `hermes-health-check.sh` script (runs hourly via root crontab) is deterministic and does not use any LLM. It is safe.
- The daily AI news brief (`91737c31` in OpenClaw cron) uses `anthropic/claude-haiku-4-5` explicitly and runs once daily. This is expected and intentional spend.
