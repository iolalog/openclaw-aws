#!/bin/bash
set -eu
exec > /var/log/openclaw-bootstrap.log 2>&1

echo "[bootstrap] Starting at $(date)"

# ── 1. Install SSM agent ──────────────────────────────────────────────────────
# EC2 + instance profile: SSM works natively — no hybrid activation registration needed.
snap install amazon-ssm-agent --classic || true

sleep 5

systemctl enable snap.amazon-ssm-agent.amazon-ssm-agent.service
systemctl start  snap.amazon-ssm-agent.amazon-ssm-agent.service

echo "[bootstrap] SSM agent installed and started"

# ── 2. Install Node.js v24 via NodeSource ─────────────────────────────────────
# OpenClaw 2.0+ (v2026.8.1+) requires Node >=24.16 <25 or >=26.1. On an older
# Node, `npm install -g openclaw` silently resolves to the highest compatible
# pre-2.0 release instead of erroring — it will NOT tell you it skipped 2.0.
apt-get update -qq
apt-get install -y -qq curl gnupg jq gitleaks

curl -fsSL https://deb.nodesource.com/setup_24.x | bash -
apt-get install -y -qq nodejs

echo "[bootstrap] Node.js $(node --version) installed"

# ── 3. Install OpenClaw CLI ───────────────────────────────────────────────────
npm install -g openclaw --no-fund --no-audit

echo "[bootstrap] OpenClaw $(openclaw --version 2>/dev/null || echo '(version check failed)') installed"

# As of 2026.5.22 Slack is an installable plugin, no longer bundled.
openclaw plugins install @openclaw/slack
echo "[bootstrap] @openclaw/slack plugin installed"

# ── 4. Generate Ed25519 SSH keys ─────────────────────────────────────────────
mkdir -p /root/.ssh
chmod 700 /root/.ssh

# deploy key: read/write access to openclaw-memory (workspace) repo
if [ ! -f /root/.ssh/openclaw_deploy ]; then
  ssh-keygen -t ed25519 -f /root/.ssh/openclaw_deploy -N "" -C "openclaw-memory-deploy"
fi

# infra key: read-only access to openclaw-aws (infra) repo
if [ ! -f /root/.ssh/openclaw_infra ]; then
  ssh-keygen -t ed25519 -f /root/.ssh/openclaw_infra -N "" -C "openclaw-infra-readonly"
fi

# Pre-populate GitHub's published SSH host keys (avoids TOFU on first connect)
cat >> /root/.ssh/known_hosts <<'KNOWNHOSTS'
github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl
github.com ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBEmKSENjQEezOmxkZMy7opKgwFB9nkt5YRrYMjNuG5N87uRgg6CLrbo5wAdT/y6v0mKV0U2w0WZ2YB/++Tpockg=
github.com ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQCj7ndNxQowgcQnjshh1lmVE0eHZBFHvWMnq5lzd1jEJhEJHjLBSfY+1VGR+fGxEzLNMkIWjEVyAe3TGa0BPeGfvzwPjQKPkG8F8cJxqjgPiMOWHDq9J2jqGnkPjzpbN0CbhDOy1z8p8+1XHwEr1vP3a/2/aWvX6dKJR5KuqQgFwBqxB5z6E2K/2ZpIk1oVCi0Qn1LpUg3bXwuDkGk4e/bHH2rNnCR5P1L9gU0t7FQYF4r3EKuMQh0BIH0UiPgM38GhqRDIrVBHj0+HgzrGVPjKXhWdxZF2rqLMXNc3q4wBdCRibZlXA5PzXk3fS1vmpzQqLJNt4Gu2Nkk4mTXj/4CxKLtbp6EHaL7kxiPdlZ4KM4MNHRCc04B8i/Hp8zHtlT4pZA2FVz1O+SX/JOJRSMrHXGqz8WZXEkWFgH6lBTUH8PY81yiMd0T3MgzNb7M1WLKWkrAP+BqHHDKM7tJoH/d1EAmMxsMnBxUQaC3MH5y0FhS7FNq2Q8PBTZ+bCHRzM=
KNOWNHOSTS
chmod 600 /root/.ssh/known_hosts

cat > /root/.ssh/config <<'SSHCONFIG'
Host github.com
  IdentityFile /root/.ssh/openclaw_deploy
  StrictHostKeyChecking yes

Host github-infra
  HostName github.com
  IdentityFile /root/.ssh/openclaw_infra
  StrictHostKeyChecking yes
SSHCONFIG

chmod 600 /root/.ssh/config

echo "[bootstrap] SSH keys generated"
echo "[bootstrap] MEMORY DEPLOY KEY (add to YOUR_USERNAME/openclaw-memory as deploy key, write access):"
cat /root/.ssh/openclaw_deploy.pub
echo "[bootstrap] INFRA READ KEY (add to YOUR_USERNAME/openclaw-aws as deploy key, read-only):"
cat /root/.ssh/openclaw_infra.pub

# ── 5. Configure OpenClaw via its native CLI ──────────────────────────────────
# AWS credentials are provided automatically by the EC2 instance role via IMDS.
# All secrets are fetched from SSM Parameter Store — none are in user_data or Terraform state.

# ── Fetch all secrets from Parameter Store ────────────────────────────────────
# Instance role has ssm:GetParameter on /openclaw/*
_ssm() { aws ssm get-parameter --name "$1" --with-decryption \
  --query Parameter.Value --output text --region "${aws_region}" 2>/dev/null || echo ""; }
SLACK_BOT_TOKEN=$(_ssm /openclaw/slack-bot-token)
SLACK_APP_TOKEN=$(_ssm /openclaw/slack-app-token)
OPENROUTER_API_KEY=$(_ssm /openclaw/openrouter-api-key)
GEMINI_API_KEY=$(_ssm /openclaw/gemini-api-key)
ANTHROPIC_API_KEY=$(_ssm /openclaw/anthropic-api-key)
for v in SLACK_BOT_TOKEN SLACK_APP_TOKEN OPENROUTER_API_KEY GEMINI_API_KEY ANTHROPIC_API_KEY; do
  [ -z "$${!v}" ] && echo "[bootstrap] WARNING: could not fetch SSM param for $v"
done

# ── Slack tokens: SecretRefs resolved from Parameter Store, never in openclaw.json ─
# openclaw.json is copied around (known-good, workspace backups committed to the
# memory repo), so it must not hold credentials. The gateway resolves the Slack
# tokens at startup and on `openclaw secrets reload` through an exec SecretRef
# provider that reads /openclaw/<id> from SSM. Scripts use openclaw-secret.
# Rotation: put-parameter --overwrite, then `openclaw secrets reload` (see
# docs/openclaw-operations.md).
unset SLACK_BOT_TOKEN SLACK_APP_TOKEN  # fetched above only to check they exist

cat > /usr/local/bin/openclaw-ssm-secrets <<'RESOLVER'
#!/usr/bin/python3
"""OpenClaw exec SecretRef resolver backed by SSM Parameter Store.

Protocol v1: reads {"protocolVersion":1,"provider":...,"ids":[...]} on stdin and
prints {"protocolVersion":1,"values":{id: value},"errors":{id:{"code":...}}}.
A ref id "slack-bot-token" maps to the parameter /openclaw/slack-bot-token.
Credentials come from the EC2 instance role (IMDS); nothing is cached on disk.
"""
import json
import re
import subprocess
import sys

PREFIX = "/openclaw/"
REGION = "${aws_region}"
AWS = "/usr/local/bin/aws"
ID_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,62}$")


def main():
    req = json.load(sys.stdin)
    ids = [i for i in req.get("ids", []) if isinstance(i, str)]
    values, errors = {}, {}
    valid = [i for i in ids if ID_RE.match(i)]
    for i in ids:
        if i not in valid:
            errors[i] = {"code": "INVALID_ID"}
    if valid:
        try:
            out = subprocess.run(
                [AWS, "ssm", "get-parameters", "--region", REGION, "--with-decryption", "--output", "json", "--names", *[PREFIX + i for i in valid]],
                capture_output=True, text=True, timeout=20, check=True,
            )
            found = {p["Name"]: p["Value"] for p in json.loads(out.stdout).get("Parameters", [])}
        except Exception:
            found = None
        for i in valid:
            if found is None:
                errors[i] = {"code": "RESOLVER_ERROR"}
            elif found.get(PREFIX + i):
                values[i] = found[PREFIX + i]
            else:
                errors[i] = {"code": "NOT_FOUND"}
    resp = {"protocolVersion": 1, "values": values}
    if errors:
        resp["errors"] = errors
    json.dump(resp, sys.stdout)


if __name__ == "__main__":
    main()
RESOLVER

cat > /usr/local/bin/openclaw-secret <<'SECRETHELPER'
#!/bin/bash
# Print one secret from SSM Parameter Store: openclaw-secret slack-bot-token
# Maps to /openclaw/<name>; uses the EC2 instance role. For scripts and cron jobs.
set -euo pipefail
[[ "$${1:-}" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || { echo "usage: openclaw-secret <name>" >&2; exit 2; }
exec /usr/local/bin/aws ssm get-parameter --region ${aws_region} --name "/openclaw/$1" --with-decryption --query Parameter.Value --output text
SECRETHELPER
chown root:root /usr/local/bin/openclaw-ssm-secrets /usr/local/bin/openclaw-secret
chmod 755 /usr/local/bin/openclaw-ssm-secrets /usr/local/bin/openclaw-secret

# Owner DM helper for scripts (memory-backup alerts etc.); token via openclaw-secret.
cat > /usr/local/bin/openclaw-slack-dm <<'SLACKDM'
#!/bin/bash
# Send a Slack DM to the owner: openclaw-slack-dm "message"
# Bot token from SSM (openclaw-secret); owner = first U-prefixed id in channels.slack.allowFrom.
set -euo pipefail
msg="$${1:?usage: openclaw-slack-dm <message>}"
token=$(/usr/local/bin/openclaw-secret slack-bot-token)
owner=$(jq -r '[.channels.slack.allowFrom[]? | select(startswith("U"))][0] // empty' /root/.openclaw/openclaw.json)
[ -n "$owner" ] || { echo "openclaw-slack-dm: no owner id in channels.slack.allowFrom" >&2; exit 1; }
payload=$(jq -n --arg c "$owner" --arg t "$msg" '{channel: $c, text: $t}')
resp=$(curl -sf -X POST https://slack.com/api/chat.postMessage -H "Authorization: Bearer $token" -H "Content-Type: application/json; charset=utf-8" -d "$payload")
[ "$(jq -r .ok <<<"$resp")" = true ] || { echo "openclaw-slack-dm: Slack error: $(jq -r .error <<<"$resp")" >&2; exit 1; }
SLACKDM
chmod 755 /usr/local/bin/openclaw-slack-dm

openclaw config set --batch-json '[
 {"path":"secrets.providers.awsssm","value":{"source":"exec","command":"/usr/local/bin/openclaw-ssm-secrets","jsonOnly":true,"timeoutMs":20000,"noOutputTimeoutMs":20000,"passEnv":["PATH","HOME"],"trustedDirs":["/usr/local/bin"]}},
 {"path":"channels.slack.accounts.default.botToken","value":{"source":"exec","provider":"awsssm","id":"slack-bot-token"}},
 {"path":"channels.slack.accounts.default.appToken","value":{"source":"exec","provider":"awsssm","id":"slack-app-token"}}
]'
# Anthropic key for OpenClaw itself: same SSM-backed SecretRef, so it is never
# stored as a plaintext auth profile in state/openclaw.sqlite.
openclaw config set models.providers.anthropic.apiKey --ref-provider awsssm --ref-source exec --ref-id anthropic-api-key
openclaw config set channels.slack.mode socket
# groupPolicy starts open so the first DM from the owner triggers the pairing prompt.
# openclaw pairing approve slack <CODE> writes the owner's user ID to:
#   /root/.openclaw/credentials/slack-default-allowFrom.json
# To tighten immediately after pairing:
#   openclaw config set channels.slack.groupPolicy allowlist
#   openclaw config set channels.slack.allowFrom '["<OWNER_SLACK_USER_ID>", "<OTHER_BOT_USER_ID>"]'
# channels.slack.allowFrom is required for bot-to-bot channel messages: the plugin checks
# that at least one "owner" (U-prefixed ID) from allowFrom is a member of the channel before
# accepting a bot message. The credentials file (slack-default-allowFrom.json) is only used
# for DM pairing — it has no effect on channel-level bot authorization.
openclaw config set channels.slack.groupPolicy open
# Allow bot messages in channels (needed for bot-to-bot communication e.g. with Hermes).
openclaw config set channels.slack.allowBots true
# Reply in threads for channel messages (valid values: off, first, all).
# "first" = only the opening reply is threaded; "all" = every reply is threaded.
openclaw config set channels.slack.replyToModeByChatType.channel all
openclaw config set gateway.mode local
# Model must be a flat string; "primary"/"fallback" sub-keys are not valid here.
openclaw config set agents.defaults.model "anthropic/claude-sonnet-4-6"
# Enable memory search, keyword-only (SQLite FTS, no embeddings API).
# Switched from Gemini embeddings on 2026-11-18 after the Gemini credits ran out:
# with an explicit provider and no working key, memory indexing stops entirely.
# Keyword recall is adequate for this memory size (~170 files, <1 MB). To go
# back to semantic search, set provider to gemini (or another embeddings
# provider with a funded key), then — with the gateway stopped — run:
#   openclaw memory index --force --agent main
# As of OpenClaw 2.0 (v2026.8.1) this key moved from agents.defaults.memorySearch
# to memory.search — a fresh install must use the current path directly.
openclaw config set memory.search.enabled true
openclaw config set memory.search.provider none

# ── Heartbeat: OpenClaw LLM heartbeat is deliberately disabled ────────────────
# Health monitoring is handled by the deterministic openclaw-heartbeat-check.sh
# script (installed below) which uses Slack API directly — no LLM involved.
# Never re-enable the LLM heartbeat: it sends 168K tokens every 30 minutes
# regardless of lightContext, costing ~$48/day with no diagnostic value.
# Since 2026.11.x the heartbeat is an ordinary automation (heartbeat-main), not
# a config key — `agents.defaults.heartbeat` is retired and makes the config
# invalid. It is disabled after the gateway starts (section 7), because
# `openclaw system heartbeat disable` needs a running gateway.

# ── OpenClaw 2.0 default-on background LLM features: disabled ────────────────
# v2026.8.1 ("OpenClaw 2.0") introduced two features that make background model
# calls with no opt-in prompt. Same failure class as the heartbeat above — see
# docs/openclaw-costs.md. Disabled until deliberately evaluated and re-enabled.
#
# "Grounded Dreaming" — memory-core plugin creates a daily 3am cron job
# (declaration: memory-core:memory-dreaming-promotion) that runs a model-backed
# memory consolidation pass. Retired in 2026.12.22: doctor removes the
# dreaming config and state, and the path is now unknown, so setting it would
# abort bootstrap under set -e. Nothing to disable any more.
#
# Skill Workshop autonomous self-learning — creates a weekly cron job
# (declaration: skill-collection-review:<agent>) that runs a full `agentTurn`
# with exec/write/edit tool access against the workspace skills directory,
# fully unsupervised, with no human review step.
# This is exactly the "agentTurn cron job" red flag this repo already watches
# for, except OpenClaw creates it itself rather than something we asked it to
# write. `openclaw automations disable` refuses to touch it (system-owned) —
# it must be turned off via this config, not the cron/automations CLI.
# (skills.workshop.approvalPolicy was removed in 2026.11.x and is now invalid.)
# 2026.12.13 moved the switch from skills.workshop.autonomous.mode to the
# plugin entry; the old path is unknown and would abort bootstrap under set -e.
openclaw config set plugins.entries.skill-workshop.config.autonomous.mode off
#
# Prompt-cache keep-warm (on unless explicitly false): after a conversation it
# pings the model to keep the prompt cache alive, up to ~9 pings / 12 h per
# series. Mostly wasted on a Slack DM agent where replies come hours apart.
openclaw config set agents.defaults.promptCacheKeepWarm false

# ── Bundled plugins this host can't use ───────────────────────────────────────
# Headless, Slack-only, Anthropic/OpenRouter models. Less surface (cua-computer
# is computer use). Measured 2026-12-16: no meaningful memory saving.
for p in llama-cpp ollama cua-computer talk-voice xai geolocation canvas; do
  openclaw config set "plugins.entries.$p.enabled" false
done

# ── Model allowlist ───────────────────────────────────────────────────────────
# Set agents.defaults.models to restrict which models can be used and provide
# short aliases for /model switching. Only EU/US-hosted providers are included.
#
# After deploy, apply via: openclaw config set agents.defaults.models '{...}'
# or edit ~/.openclaw/openclaw.json directly. Current allowlist (as of 2026-03-08):
#
#   sonnet  → anthropic/claude-sonnet-4-6                     (default: chat + coding)
#   codex   → openrouter/openai/gpt-5.3-codex                (agentic coding)
#   opus    → anthropic/claude-opus-4-6                       (deep research, design)
#   gemini  → openrouter/google/gemini-3.1-pro-preview       (document parsing, multimodal)
#   flash   → openrouter/google/gemini-3.1-flash-lite-preview (simple/cheap tasks)
#
# openclaw config set does not support nested JSON objects well — edit the JSON directly:
#   ~/.openclaw/openclaw.json → agents.defaults.models
# See: YOUR_USERNAME/openclaw-memory MEMORY.md for the current allowlist.

# Write systemd EnvironmentFile — non-secret values only in the heredoc.
# Secrets are appended from shell variables fetched above from Parameter Store.
# AWS credentials are NOT written here — they come from the instance role via IMDS.
mkdir -p /etc/openclaw /var/tmp/openclaw-compile-cache
cat > /etc/openclaw/env <<ENVFILE
OPENCLAW_INFRA_REPO=${github_infra_repo}
OPENCLAW_MEMORY_REPO=${github_memory_repo}
NODE_COMPILE_CACHE=/var/tmp/openclaw-compile-cache
OPENCLAW_NO_RESPAWN=1
ENVFILE
# Append secrets from shell variables (not exposed in user_data or Terraform state)
printf 'OPENROUTER_API_KEY=%s\nGEMINI_API_KEY=%s\nANTHROPIC_API_KEY=%s\n' \
  "$OPENROUTER_API_KEY" "$GEMINI_API_KEY" "$ANTHROPIC_API_KEY" >> /etc/openclaw/env
chmod 600 /etc/openclaw/env

echo "[bootstrap] OpenClaw config written"

# ── 5b. Config snapshots and recovery scripts ────────────────────────────────
# Save a "safe" copy of the bootstrap config (never overwritten after this point)
# and an initial "known-good" copy (refreshed by cron when service is healthy).
mkdir -p /var/lib/openclaw
cp /root/.openclaw/openclaw.json /root/.openclaw/openclaw.safe.json
cp /root/.openclaw/openclaw.json /root/.openclaw/openclaw.known-good.json
chmod 600 /root/.openclaw/openclaw.safe.json /root/.openclaw/openclaw.known-good.json

# Model ID normalizer: convert dot-notation version suffixes to dash.
# e.g. "anthropic/claude-sonnet-4.6" -> "anthropic/claude-sonnet-4-6"
# Anchored to end-of-string so Gemini names (gemini-3.1-flash) and
# OpenAI names (gpt-5.3-codex) are untouched — only trailing -N.M is fixed.
cat > /usr/local/bin/openclaw-normalize-models <<'NORMALIZE'
#!/usr/bin/env python3
import json, re, sys, shutil

def normalize(s):
    if '/' not in s:
        return s
    return re.sub(r'(-\d+)\.(\d+)$', r'\1-\2', s)

def walk(obj):
    if isinstance(obj, str): return normalize(obj)
    if isinstance(obj, list): return [walk(i) for i in obj]
    if isinstance(obj, dict): return {k: walk(v) for k, v in obj.items()}
    return obj

path = sys.argv[1]
with open(path) as f:
    cfg = json.load(f)
out = walk(cfg)
if out != cfg:
    shutil.copy(path, path + '.prenorm-bak')
    with open(path, 'w') as f:
        json.dump(out, f, indent=2)
    print(f'[openclaw-prestart] Normalized dot-notation model IDs in {path}')
NORMALIZE
chmod +x /usr/local/bin/openclaw-normalize-models

# ExecStartPre hook: normalizes model IDs, counts consecutive failures, restores known-good after 3.
cat > /usr/local/bin/openclaw-prestart <<'PRESTART'
#!/bin/bash
FAIL_COUNT_FILE=/var/lib/openclaw/fail-count
KNOWN_GOOD=/root/.openclaw/openclaw.known-good.json
LIVE=/root/.openclaw/openclaw.json

# ── Model ID normalization ────────────────────────────────────────────────────
# Runs on every start so openclaw self-upgrades that change API format cannot break us.
normalize_model_ids() {
  local cfg="$1"
  [ -f "$cfg" ] || return 0
  python3 /usr/local/bin/openclaw-normalize-models "$cfg"
}

normalize_model_ids "$LIVE"

# ── Fail count and known-good restoration ─────────────────────────────────────
count=0
if [ -f "$FAIL_COUNT_FILE" ]; then
  count=$(cat "$FAIL_COUNT_FILE" 2>/dev/null || echo 0)
fi

if [ "$count" -ge 3 ]; then
  echo "[openclaw-prestart] 3+ failures — restoring known-good config"
  if [ -f "$KNOWN_GOOD" ]; then
    cp "$KNOWN_GOOD" "$LIVE"
    echo "[openclaw-prestart] Restored $KNOWN_GOOD -> $LIVE"
    # Normalize the restored config too — known-good may pre-date a format change
    normalize_model_ids "$LIVE"
  else
    echo "[openclaw-prestart] WARNING: known-good not found, cannot restore"
  fi
  echo 0 > "$FAIL_COUNT_FILE"
else
  echo $((count + 1)) > "$FAIL_COUNT_FILE"
  echo "[openclaw-prestart] fail-count now $((count + 1))"
fi

exit 0
PRESTART
chmod +x /usr/local/bin/openclaw-prestart

# Manual recovery: openclaw-recover [known-good|safe]
cat > /usr/local/bin/openclaw-recover <<'RECOVER'
#!/bin/bash
MODE="$${1:-known-good}"
LIVE=/root/.openclaw/openclaw.json
FAIL_COUNT_FILE=/var/lib/openclaw/fail-count

case "$MODE" in
  known-good) BACKUP=/root/.openclaw/openclaw.known-good.json ;;
  safe)       BACKUP=/root/.openclaw/openclaw.safe.json ;;
  *)
    echo "Usage: openclaw-recover [known-good|safe]" >&2
    exit 1
    ;;
esac

if [ ! -f "$BACKUP" ]; then
  echo "ERROR: backup not found: $BACKUP" >&2
  exit 1
fi

echo "[openclaw-recover] Restoring $MODE config..."
cp "$BACKUP" "$LIVE"
echo 0 > "$FAIL_COUNT_FILE"
echo "[openclaw-recover] Restarting openclaw-gateway..."
systemctl restart openclaw-gateway
sleep 3
echo "[openclaw-recover] Last 40 journal lines:"
journalctl -u openclaw-gateway -n 40 --no-pager
RECOVER
chmod +x /usr/local/bin/openclaw-recover

# Diagnostics: service state, fail counter, config file inventory, recent logs
cat > /usr/local/bin/openclaw-status <<'STATUS'
#!/bin/bash
FAIL_COUNT_FILE=/var/lib/openclaw/fail-count

echo "=== Service state ==="
systemctl is-active openclaw-gateway && echo "STATUS: active" || echo "STATUS: $(systemctl is-failed openclaw-gateway 2>/dev/null || echo inactive)"
systemctl status openclaw-gateway --no-pager -l 2>/dev/null | head -5

echo ""
echo "=== Fail counter ==="
if [ -f "$FAIL_COUNT_FILE" ]; then
  echo "fail-count: $(cat $FAIL_COUNT_FILE)"
else
  echo "fail-count: 0 (file not found)"
fi

echo ""
echo "=== Config files ==="
for f in /root/.openclaw/openclaw.json \
          /root/.openclaw/openclaw.known-good.json \
          /root/.openclaw/openclaw.safe.json; do
  if [ -f "$f" ]; then
    echo "  EXISTS  $(stat -c '%y' "$f" | cut -d. -f1)  $f"
  else
    echo "  MISSING $f"
  fi
done

echo ""
echo "=== Last 30 journal lines ==="
journalctl -u openclaw-gateway -n 30 --no-pager
STATUS
chmod +x /usr/local/bin/openclaw-status

# Promote current live config to known-good (only when service is proven healthy)
cat > /usr/local/bin/openclaw-save-known-good <<'SAVESCRIPT'
#!/bin/bash
LIVE=/root/.openclaw/openclaw.json
KNOWN_GOOD=/root/.openclaw/openclaw.known-good.json
FAIL_COUNT_FILE=/var/lib/openclaw/fail-count
MIN_UPTIME_SECS=90

if ! systemctl is-active --quiet openclaw-gateway; then
  echo "ERROR: openclaw-gateway is not active — refusing to promote a potentially broken config" >&2
  exit 1
fi

# ── Health gate: require proof the current config actually works ───────────────
# "Active" only means the process is running — it doesn't mean requests succeed.
# After upgrades the service can appear healthy while every primary-model request
# silently falls back to the last-resort fallback (seen twice: OOM recovery and
# 2026.3.24 upgrade). We require two signals before promoting:
#
#   1. At least one Slack dialogue was processed since this process started.
#      (Confirms the Slack integration is live and a real message was handled.)
#
#   2. Zero model_not_found errors since start.
#      (model_not_found means the primary model is broken; requests fall through
#      to the last fallback. This is the exact failure mode we've seen.)
#
# Newer OpenClaw builds no longer emit the old Slack dialogue marker reliably.
# We therefore use a layered gate:
#
#   - Prefer explicit "real traffic" markers when present.
#   - Otherwise, allow promotion after a short stable window if there are no
#     known bad signals (model_not_found, overloads, stuck typing TTL).

START_TS=$(systemctl show openclaw-gateway --property=ActiveEnterTimestamp --value 2>/dev/null \
  | sed 's/ UTC$//')
ACTIVE_ENTER_SECS=$(systemctl show openclaw-gateway --property=ActiveEnterTimestampMonotonic --value 2>/dev/null || echo 0)
NOW_SECS=$(cut -d. -f1 /proc/uptime 2>/dev/null || echo 0)

if [ -z "$START_TS" ]; then
  echo "ERROR: could not determine service start time — skipping promotion" >&2
  exit 1
fi

LOG_SINCE_START=$(journalctl -u openclaw-gateway --since "$START_TS" --no-pager -q 2>/dev/null || true)
UPTIME_SECS=0
if [ -n "$${ACTIVE_ENTER_SECS:-}" ] && [ "$${ACTIVE_ENTER_SECS:-0}" -gt 0 ] 2>/dev/null; then
  UPTIME_SECS=$((NOW_SECS - (ACTIVE_ENTER_SECS / 1000000)))
fi

SLACK_ACTIVITY=$(
  printf '%s\n' "$LOG_SINCE_START" \
    | grep -E -c 'lane=session:agent:main:slack:channel:|embedded run agent end|typing TTL reached' || true
)

MODEL_NOT_FOUND=$(printf '%s\n' "$LOG_SINCE_START" | grep -c 'reason=model_not_found' || true)
OVERLOADED=$(printf '%s\n' "$LOG_SINCE_START" | grep -c 'overloaded_error\|error=The AI service is temporarily overloaded' || true)
TYPING_TTL=$(printf '%s\n' "$LOG_SINCE_START" | grep -c 'typing TTL reached' || true)

if [ "$${MODEL_NOT_FOUND:-0}" -gt 0 ]; then
  echo "[openclaw-save-known-good] Skipping: $MODEL_NOT_FOUND model_not_found error(s) since start — primary model is broken"
  exit 0
fi

if [ "$${OVERLOADED:-0}" -gt 0 ]; then
  echo "[openclaw-save-known-good] Skipping: $OVERLOADED overload error(s) since start"
  exit 0
fi

if [ "$${SLACK_ACTIVITY:-0}" -eq 0 ]; then
  if [ "$${UPTIME_SECS:-0}" -lt "$MIN_UPTIME_SECS" ]; then
    echo "[openclaw-save-known-good] Skipping: no explicit Slack activity markers yet and uptime is only $${UPTIME_SECS}s"
    exit 0
  fi
  echo "[openclaw-save-known-good] No explicit Slack activity markers found; promoting after $${UPTIME_SECS}s of stable uptime with zero known model errors"
elif [ "$${TYPING_TTL:-0}" -gt 0 ]; then
  echo "[openclaw-save-known-good] Skipping: saw $TYPING_TTL typing TTL event(s) since start — at least one Slack run stalled"
  exit 0
fi

cp "$LIVE" "$KNOWN_GOOD"
echo 0 > "$FAIL_COUNT_FILE"
echo "[openclaw-save-known-good] Promoted live config to known-good (slack_activity=$SLACK_ACTIVITY, model_errors=0, overload_errors=0, uptime=$${UPTIME_SECS}s)"
SAVESCRIPT
chmod +x /usr/local/bin/openclaw-save-known-good

echo "[bootstrap] Recovery scripts installed"

# Upgrade wrapper: stop → install → doctor --fix → validate → update plugins → start.
# OpenClaw must always use this instead of running npm install -g directly — upgrading
# in-flight corrupts the package because node holds the module files open while npm
# tries to replace them.
#
# Order matters: a new release can reject old config keys, and every other
# openclaw command (including plugin updates) refuses to run on an invalid
# config. So doctor --fix runs straight after the install, with the service
# stopped. If the config is still invalid afterwards, the service is left
# STOPPED — starting it would only crash-loop (2026-11-18: 699 restarts in 4h).
# openclaw-heartbeat-check DMs the owner while it is down.
cat > /usr/local/bin/openclaw-upgrade <<'UPGRADE'
#!/bin/bash
set -uo pipefail
export HOME=/root
# Our systemd unit is hand-authored, not created by OpenClaw's own installer, so
# doctor's service-ownership check can't classify it as "owned" or "absent" and
# refuses to run maintenance ("Gateway service ownership or shutdown could not
# be verified"). This is the documented escape hatch for externally-managed
# services — found in dist/doctor-service-repair-policy-*.mjs.
export OPENCLAW_SERVICE_REPAIR_POLICY=external

log() { echo "[openclaw-upgrade] $*"; }

log "stopping service..."
if ! systemctl stop openclaw-gateway.service || systemctl is-active --quiet openclaw-gateway.service; then
  log "ERROR: could not stop the gateway — aborting before touching the install"
  exit 1
fi
log "cleaning stale npm temp dirs..."
rm -rf /usr/lib/node_modules/.openclaw-*
log "installing latest openclaw..."
if ! npm install -g openclaw; then
  log "ERROR: npm install failed — restarting service with existing install"
  systemctl reset-failed openclaw-gateway.service || true
  systemctl start openclaw-gateway.service
  exit 1
fi
log "version: $(openclaw --version 2>&1 | head -1)"

# Reset the prestart fail-safe counter so a slow first start can't trigger a
# revert to the pre-upgrade known-good config mid-migration.
echo 0 > /var/lib/openclaw/fail-count

# Plain `doctor --fix` with no TTY, not `--non-interactive --yes`: the
# non-interactive mode deliberately leaves retired keys such as
# agents.defaults.heartbeat in place, which keeps the config invalid.
log "running doctor --fix for state/config migrations..."
openclaw doctor --fix </dev/null || log "WARNING: doctor --fix exited non-zero"

log "validating config..."
if ! openclaw config validate; then
  log "ERROR: config still invalid after doctor --fix — leaving service STOPPED."
  log "Fix manually (see docs/openclaw-operations.md), then: systemctl start openclaw-gateway"
  exit 1
fi

log "updating plugins..."
openclaw plugins update slack || log "WARNING: slack plugin update failed — check: openclaw plugins list"
log "cleaning npm cache..."
npm cache clean --force
log "starting service..."
# Clears a previous start-limit-hit state (see StartLimit* in the unit).
systemctl reset-failed openclaw-gateway.service || true
if ! systemctl start openclaw-gateway.service; then
  log "ERROR: gateway failed to start — check: journalctl -u openclaw-gateway -n 80"
  exit 1
fi
log "done."
UPGRADE
chmod +x /usr/local/bin/openclaw-upgrade

# Async upgrade launcher: safe to call from inside the gateway.
# Runs openclaw-upgrade in a detached systemd transient unit so the wrapper
# survives the gateway stopping (stopping the gateway sends SIGTERM to all
# child processes, which would kill the wrapper before npm install runs).
cat > /usr/local/bin/openclaw-upgrade-async <<'ASYNC'
#!/bin/bash
LOG=/var/log/openclaw-upgrade.log
echo "[$(date -u +%FT%TZ)] upgrade requested" >> "$LOG"
systemd-run --no-block --unit=openclaw-upgrade-job \
  --property="StandardOutput=append:$LOG" \
  --property="StandardError=append:$LOG" \
  /usr/local/bin/openclaw-upgrade
echo "[openclaw-upgrade-async] Upgrade queued. Log: $LOG"
ASYNC
chmod +x /usr/local/bin/openclaw-upgrade-async

echo "[bootstrap] Upgrade wrapper installed"

# ── 5c. gitleaks pre-commit hook for every repo root commits to ──────────────
# The memory repo is committed and pushed unattended every night
# (memory-backup.sh); until 2026-11 that leaked Slack and gateway tokens into
# its history. A global hooks path (like the dev machine's) covers re-clones
# too. The agent can bypass it with --no-verify: guard rail, not enforcement.
mkdir -p /usr/local/lib/openclaw-git-hooks
cat > /usr/local/lib/openclaw-git-hooks/dispatch <<'GITHOOK'
#!/bin/bash
# Global git hooks for root on the OpenClaw instance (core.hooksPath points here).
# Every hook name is a symlink to this file. pre-commit scans staged changes with
# gitleaks; then every hook runs the repo's own .git/hooks/<name>, which a global
# core.hooksPath would otherwise skip.
set -euo pipefail
hook="$(basename "$0")"
if [ "$hook" = pre-commit ]; then
  if ! command -v gitleaks >/dev/null 2>&1; then
    echo "pre-commit: gitleaks not installed (apt-get install gitleaks); commit blocked." >&2
    exit 1
  fi
  if ! gitleaks protect --staged --redact --no-banner; then
    echo "pre-commit: gitleaks found a possible secret in the staged changes; commit blocked." >&2
    exit 1
  fi
fi
repo_hook="$(git rev-parse --git-common-dir)/hooks/$hook"
if [ -x "$repo_hook" ]; then
  exec "$repo_hook" "$@"
fi
GITHOOK
chmod 755 /usr/local/lib/openclaw-git-hooks/dispatch
for h in pre-commit commit-msg prepare-commit-msg post-commit pre-push post-checkout post-merge pre-rebase post-rewrite; do ln -sf dispatch /usr/local/lib/openclaw-git-hooks/$h; done
HOME=/root git config --global core.hooksPath /usr/local/lib/openclaw-git-hooks

# ── 6. Clone openclaw-memory repo ────────────────────────────────────────────
mkdir -p /root/.openclaw

if [ ! -d /root/.openclaw/workspace/.git ]; then
  # First-time clone — will fail until deploy key is added to GitHub.
  # After adding the key, run: git clone <repo> /root/.openclaw/workspace && systemctl start openclaw-gateway
  git clone "${github_memory_repo}" /root/.openclaw/workspace 2>&1 \
    && echo "[bootstrap] Memory repo cloned to /root/.openclaw/workspace" \
    || echo "[bootstrap] WARNING: Memory repo clone failed — add deploy key to GitHub, then: git clone ${github_memory_repo} /root/.openclaw/workspace && systemctl start openclaw-gateway"
else
  echo "[bootstrap] Memory repo already present, pulling latest"
  git -C /root/.openclaw/workspace pull
fi

# ── 7. Create and enable openclaw-gateway systemd service ─────────────────────
cat > /etc/systemd/system/openclaw-gateway.service <<SERVICE
[Unit]
Description=OpenClaw Gateway
After=network-online.target
Wants=network-online.target
# Give up after 10 starts in 10 min instead of crash-looping forever
# (2026-11-18: 699 restarts in 4 h on an invalid config). With RestartSec=10
# that is ~3-4 min, including two known-good restores by openclaw-prestart.
# openclaw-heartbeat-check keeps alerting while it is down. To start again:
#   systemctl reset-failed openclaw-gateway && systemctl start openclaw-gateway
StartLimitIntervalSec=600
StartLimitBurst=10

[Service]
Type=simple
WorkingDirectory=/root/.openclaw/workspace
Environment=HOME=/root
Environment=OPENCLAW_SERVICE_REPAIR_POLICY=external
ExecStartPre=/usr/local/bin/openclaw-prestart
ExecStart=/usr/bin/node --max-old-space-size=1500 /usr/bin/openclaw gateway run
Restart=always
RestartSec=10
EnvironmentFile=-/etc/openclaw/env
StandardOutput=journal
StandardError=journal
# From OpenClaw's own systemd policy (dist/systemd-service-files-*.mjs).
# Delegate + DelegateSubgroup let the gateway put agent exec commands in their
# own cgroup (agent-exec, IO/CPU-limited, memory.high-throttled) instead of a
# sampled memory guard that kills them. OOMPolicy=continue: a kernel OOM kill
# of a child must not stop the whole gateway (the default is OOMPolicy=stop).
Delegate=yes
DelegateSubgroup=gateway
OOMPolicy=continue
KillMode=mixed

[Install]
WantedBy=multi-user.target
SERVICE

systemctl daemon-reload
systemctl enable openclaw-gateway
systemctl start  openclaw-gateway

echo "[bootstrap] openclaw-gateway service enabled and started"

# Disable the default heartbeat automation that setup may create (see the
# heartbeat note in section 5). Needs a reachable gateway, so retry for ~3 min.
# The off state is required, not best-effort: if it can't be confirmed, stop the
# gateway rather than leave a possible 30-minute paid agentTurn running. (On a
# fresh install the gateway usually isn't up yet because the memory-repo clone
# needs the deploy key — docs/setup.md covers disabling it on first start.)
heartbeat_off=false
for _ in $(seq 1 18); do
  if openclaw system heartbeat disable >/dev/null 2>&1 && openclaw health 2>/dev/null | grep -qi 'heartbeat interval: disabled'; then
    heartbeat_off=true
    break
  fi
  sleep 10
done
if [ "$heartbeat_off" = true ]; then
  echo "[bootstrap] Default heartbeat automation disabled (confirmed via openclaw health)"
else
  systemctl stop openclaw-gateway || true
  echo "[bootstrap] WARNING: could not confirm heartbeat is disabled — gateway STOPPED. After adding the deploy key: systemctl start openclaw-gateway && HOME=/root openclaw system heartbeat disable && HOME=/root openclaw health | grep -i heartbeat"
fi

# ── 7b. Watchdog cron: refresh known-good every 5 min when service is healthy ─
cat > /etc/cron.d/openclaw-watchdog <<'CRON'
*/5 * * * * root /usr/local/bin/openclaw-save-known-good
CRON
chmod 644 /etc/cron.d/openclaw-watchdog

echo "[bootstrap] Watchdog cron job installed"

# ── 7c. Deterministic gateway health check (no LLM) ──────────────────────────
# Runs every 10 minutes. On failure: 3 attempts with exponential backoff
# (0s / 60s / 120s between tries), then alerts via Slack API if all fail.
# Sends a recovery notification when the service comes back up.
# Never uses the OpenClaw LLM — Slack API only.
cat > /usr/local/bin/openclaw-heartbeat-check <<'HEARTBEAT'
#!/bin/bash
set -uo pipefail

STATE_DIR=/var/lib/openclaw
ALERT_SENT_FILE="$STATE_DIR/heartbeat-alert-sent"
LOCK_FILE=/var/lock/openclaw-heartbeat.lock
LOG=/var/log/openclaw-heartbeat.log
GATEWAY_PORT=18789
ALERT_REPEAT_SECS=3600

log() { echo "[$(date -u +%FT%TZ)] $*" >> "$LOG"; }

get_slack_token() {
  /usr/local/bin/openclaw-secret slack-bot-token 2>/dev/null
}

get_owner_id() {
  python3 -c "
import json, sys
try:
    cfg = json.load(open('/root/.openclaw/openclaw.json'))
    ids = cfg['channels']['slack'].get('allowFrom', [])
    # First U-prefixed entry is the human owner (not a bot U0A... pattern shared with bots)
    for uid in ids:
        if uid.startswith('U'):
            print(uid)
            sys.exit(0)
    sys.exit(1)
except Exception:
    sys.exit(1)
" 2>/dev/null
}

slack_dm() {
  local msg="$1"
  local token owner payload resp ok
  token=$(get_slack_token) || { log "ERROR: cannot read Slack token"; return 1; }
  owner=$(get_owner_id)    || { log "ERROR: cannot determine owner Slack ID"; return 1; }
  payload=$(python3 -c "import json,sys; print(json.dumps({'channel':sys.argv[1],'text':sys.argv[2]}))" \
    "$owner" "$msg")
  resp=$(curl -sf -X POST https://slack.com/api/chat.postMessage \
    -H "Authorization: Bearer $token" \
    -H "Content-Type: application/json" \
    -d "$payload" 2>/dev/null) || { log "ERROR: curl failed"; return 1; }
  ok=$(python3 -c "import json,sys; print(json.load(sys.stdin).get('ok',False))" <<< "$resp" 2>/dev/null || echo False)
  [ "$ok" = "True" ] && log "Slack DM sent" || log "ERROR: Slack DM failed: $resp"
}

check_gateway() {
  systemctl is-active --quiet openclaw-gateway || return 1
  timeout 3 bash -c "</dev/tcp/127.0.0.1/$${GATEWAY_PORT}" 2>/dev/null || return 1
}

probed_check() {
  local delays=(0 60 120)
  for i in 0 1 2; do
    [ "$${delays[$i]}" -gt 0 ] && { log "Waiting $${delays[$i]}s before retry..."; sleep "$${delays[$i]}"; }
    if check_gateway; then
      log "Attempt $((i+1))/3: healthy"
      return 0
    fi
    log "Attempt $((i+1))/3: failed (service=$(systemctl is-active openclaw-gateway 2>/dev/null || echo unknown))"
  done
  return 1
}

exec 9>"$LOCK_FILE"
flock -n 9 || { log "Another check running — skipping"; exit 0; }

mkdir -p "$STATE_DIR"

if probed_check; then
  if [ -f "$ALERT_SENT_FILE" ]; then
    log "Service recovered — notifying"
    slack_dm "✅ OpenClaw gateway recovered ($(date -u +%FT%TZ))."
    rm -f "$ALERT_SENT_FILE"
  fi
  exit 0
fi

# All 3 attempts failed
now=$(date +%s)
if [ -f "$ALERT_SENT_FILE" ]; then
  last=$(stat -c %Y "$ALERT_SENT_FILE" 2>/dev/null || echo 0)
  elapsed=$((now - last))
  if [ "$elapsed" -lt "$ALERT_REPEAT_SECS" ]; then
    log "Still down — alert suppressed (last sent $${elapsed}s ago, cooldown $${ALERT_REPEAT_SECS}s)"
    exit 0
  fi
  log "Still down — re-alerting after $${elapsed}s"
else
  log "Confirmed down after 3 attempts — alerting"
fi

slack_dm "🔴 OpenClaw gateway DOWN ($(date -u +%FT%TZ)). All 3 checks failed. Run: journalctl -u openclaw-gateway -n 50"
touch "$ALERT_SENT_FILE"
HEARTBEAT
chmod +x /usr/local/bin/openclaw-heartbeat-check

cat > /etc/cron.d/openclaw-heartbeat <<'CRON'
# Deterministic gateway health check — no LLM. Alerts via Slack API after 3 failed probes.
*/10 * * * * root /usr/local/bin/openclaw-heartbeat-check
CRON
chmod 644 /etc/cron.d/openclaw-heartbeat

echo "[bootstrap] Deterministic heartbeat check installed"

# Weekly npm cache clean — prevents disk buildup between openclaw upgrades
printf '# Weekly npm cache clean to prevent disk buildup between openclaw upgrades\n0 3 * * 0  root  npm cache clean --force\n' > /etc/cron.d/npm-cache-clean
chmod 644 /etc/cron.d/npm-cache-clean

echo "[bootstrap] npm cache clean cron installed"

# ── 8. Harden OS ──────────────────────────────────────────────────────────────
# Disable SSH password auth (access is via SSM Session Manager only)
if ! grep -q "^PasswordAuthentication no" /etc/ssh/sshd_config; then
  echo "PasswordAuthentication no" >> /etc/ssh/sshd_config
fi

# Enable UFW: deny all inbound, allow all outbound
# All connections are outbound (SSM, Slack Socket Mode, OpenRouter, GitHub)
ufw --force reset
ufw default deny incoming
ufw default allow outgoing
ufw --force enable

echo "[bootstrap] OS hardening applied (UFW active, SSH password auth disabled)"
echo "[bootstrap] Done at $(date)"
