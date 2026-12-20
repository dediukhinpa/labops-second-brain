# Setup — manual install

If you want to deploy this without handing `AGENT.md` to an agent (Claude Code or Codex), follow these steps yourself. They mirror what the agent does, written for a human who already knows SSH and Postgres.

The steps assume:

- A fresh Ubuntu 22.04 LTS VPS with SSH access and sudo.
- A local Mac / Linux / WSL workstation with Python 3.11+, `crontab`, and the `claude` CLI installed.
- This repo cloned locally at `~/public-second_brain-agentos/` (or wherever).

Estimated time: 30–45 minutes including waiting for `apt`.

---

## Step 0: pre-flight on your local machine

```bash
cd ~/public-second_brain-agentos
bash scripts/sanitize-check.sh
```

If sanitize-check exits 0, the repo is clean. If not, re-clone and try again. Do not edit by hand to make it pass.

Confirm you can SSH to the VPS:

```bash
ssh <USER>@<VPS_IP> "uname -a && lsb_release -a"
```

You should see `Ubuntu 22.04`. Anything else — stop. Provision a fresh 22.04 VPS first.

---

## Step 1: push the repo to the VPS

From your local machine:

```bash
rsync -avz --delete \
  --exclude '.git' \
  --exclude '.venv' \
  --exclude '__pycache__' \
  ~/public-second_brain-agentos/ <USER>@<VPS_IP>:/opt/second_brain/
```

Verify:

```bash
ssh <USER>@<VPS_IP> "ls /opt/second_brain/"
```

You should see `AGENT.md`, `README.md`, `services/`, `migrations/`, `scripts/`, etc.

---

## Step 2: run the installer

SSH to the VPS and run the install script:

```bash
ssh <USER>@<VPS_IP>
cd /opt/second_brain
sudo bash scripts/install.sh
```

The script is idempotent and takes 10–15 minutes. Watch the output. It will:

1. `apt update` and install `python3.11` (from the deadsnakes PPA), `postgresql-16`, `postgresql-16-pgvector`.
2. Create system user `second_brain` and group `second_brain`.
3. Create Postgres role `second_brain` with a generated password.
4. Create Postgres database `second_brain` owned by `second_brain`.
5. Enable the `vector` extension.
6. Run all SQL files in `migrations/` in order.
7. Create `${VAULT_ROOT}` (default `/opt/second_brain/vault/`) and seed from `vault-template/`.
8. Create a Python virtualenv at `/opt/second_brain/.venv/` and `pip install -r requirements.txt`.
9. Install systemd unit files from `systemd/*.service.template` into `/etc/systemd/system/`, substituting `${INSTALL_DIR}` etc.
10. `systemctl daemon-reload && systemctl enable --now second_brain-memory-mcp second_brain-memory_router-mcp second_brain-agent_router-mcp second_brain-ingest-worker`.
11. Generate an initial **admin agent token**. **This is printed once.** Capture it now.

Expected last lines of output:

```
==== INSTALL COMPLETE ====
Admin agent token (save this, you will not see it again):
  <64-char-hex>

Services running:
  second_brain-memory-mcp     active
  second_brain-memory_router-mcp     active
  second_brain-agent_router-mcp      active
  second_brain-ingest-worker  active

Next: run scripts/smoke-test.sh to verify auth and tools.
```

If the script exits with anything other than that — stop and read `docs/troubleshooting.md`.

---

## Step 3: verify services are healthy

```bash
systemctl status second_brain-memory-mcp second_brain-memory_router-mcp second_brain-agent_router-mcp second_brain-ingest-worker --no-pager
```

All four must say `active (running)`. If any says `failed`:

```bash
journalctl -u <service-name> -n 100 --no-pager
```

The most common causes:

- **Postgres not ready when service started** — `systemctl restart <service>` once Postgres is up.
- **Port already in use** — another service grabbed ports 5000–5003. Find it: `ss -tlnp | grep -E '500[0-3]'`. Kill or reconfigure.
- **Permission denied on vault** — the `second_brain` user must own `${VAULT_ROOT}`. `chown -R second_brain:second_brain /opt/second_brain/vault`.

---

## Step 4: run smoke test

Still on the VPS:

```bash
cd /opt/second_brain
bash scripts/smoke-test.sh
```

This should print:

```
✓ memory OK (http://127.0.0.1:5001/mcp)
✓ memory_router OK (http://127.0.0.1:5002/mcp)
✓ agent_router OK (http://127.0.0.1:5000/mcp)
✓ all 3 services healthy
```

A `✗` line means that service did not answer the MCP `initialize` handshake within
the polling window (~80 s): check `journalctl -u second_brain-<service>`. The smoke
test proves liveness only; authenticated `tools/list` is covered by
`bash scripts/verify.sh`.

If step 5 fails, the AuthCaptureMiddleware is not loaded. Verify `services/memory_mcp/server.py` and `services/memory_router_mcp/server.py` both wrap `mcp.http_app()` in `AuthCaptureMiddleware` and use `uvicorn.run(...)`.

---

## Step 5: issue agent tokens

Decide which agents will use the brain. At minimum:

- **coordinator-agent** — your main agent (Claude Code or Codex). Full scope set.
- **inbox-agent** — the local Telegram bot. Restricted scopes.

On the VPS:

```bash
cd /opt/second_brain
sudo -u second_brain python scripts/issue-agent-token.py \
  --agent coordinator-agent \
  --scopes 'daily,decisions,knowledge,error-patterns,inbox'

sudo -u second_brain python scripts/issue-agent-token.py \
  --agent inbox-agent \
  --scopes 'decisions,knowledge,inbox'
```

Each command prints the token once. Copy both to your password manager immediately.

### From the agent's own user

`issue-agent-token.py` reads `$INSTALL_DIR/.env` (mode 0600, owned by
`second_brain`), so the OS user an agent runs as cannot call it. That is why the
`create-agent` skill used to leave `CHANGE_ME` in a new agent's `agent.env` and
the agent came up with no shared memory.

`install.sh` therefore installs a root helper and a scoped sudo rule for it:

```bash
sudo -n /usr/local/sbin/labops-issue-agent-token <agent-id> [scopes]
```

The helper takes the brain's paths from `/etc/second_brain/token-helper.conf`
(written by root), accepts only canonical scopes and rejects `*`, so the rule
cannot be turned into an admin token. `create-agent` calls it automatically.

The rule is granted to `AGENT_OS_USER`. When it is empty, the installer takes the
swarm user recorded by the agent-architecture installer
(`/etc/sudoers.d/labops-agent-systemd-<user>`), so running as plain root works
too; with no swarm on the host yet, it takes the user who ran `sudo`. If there is
no user to pick, or several, the rule is skipped and the installer ends with a
warning. Then run, as root: `AGENT_OS_USER=<user> bash scripts/install.sh`.

To add more agents later (e.g. `coder-agent`, `reviewer-agent`, a research bot), re-run with the appropriate scopes.

> **External HTTPS access.** `install.sh` does not install or configure a reverse proxy. The MCP services are reachable only on `127.0.0.1:<port>` by default. If you need to reach the brain from outside the VPS (a remote agent, a different machine) without Tailscale, front the three ports with a reverse proxy of your choice and TLS — see the note in `docs/architecture.md` for details. That setup is entirely on you.

---

## Step 6: install inbox-agent locally

On your local workstation (not the VPS):

```bash
cd ~/public-second_brain-agentos
bash scripts/install-local.sh
```

The script:

- creates `${INBOX_AGENT_HOME}` (default `~/.claude-lab/inbox-agent`)
- copies `inbox-agent/` skeleton in
- renders `.mcp.json` from `inbox-agent/config/.mcp.json.template`, substituting your VPS URL and the inbox-agent token
- writes `.env` with the values you provided, `chmod 600`
- pings the recall endpoint with the token to verify reachability

If reachability fails — fix that before continuing. The local box must be able to reach the brain over HTTPS (or Tailscale, or SSH tunnel).

---

## Step 8: create the Telegram bot

If you do not already have a bot:

1. Open Telegram, search for `@BotFather`.
2. `/newbot`.
3. Pick a display name (e.g. `My Inbox`).
4. Pick a username (must end in `bot`, e.g. `my_inbox_bot`).
5. Copy the token BotFather returns. Format: `123456:ABCdef...`.
6. `/setprivacy` → choose your bot → `Enable`. Privacy ON means the bot only sees DMs and replies — recommended.

Write the token into `${INBOX_AGENT_HOME}/.env` AND the digest token file expected by `daily-digest.sh`:

```bash
echo 'TELEGRAM_BOT_TOKEN=123456:ABCdef...' >> ${INBOX_AGENT_HOME}/.env
chmod 600 ${INBOX_AGENT_HOME}/.env

mkdir -p ${INBOX_AGENT_HOME}/secrets/telegram
echo '123456:ABCdef...' > ${INBOX_AGENT_HOME}/secrets/telegram-bot-token
chmod 600 ${INBOX_AGENT_HOME}/secrets/telegram-bot-token
```

Get your own Telegram user_id (the bot ignores everyone else). Easiest way: message `@userinfobot`, it replies with your id. Write it to `.env`:

```bash
echo 'BOSS_CHAT_ID=<your-user-id>' >> ${INBOX_AGENT_HOME}/.env
```

`bot.py` reads `BOSS_CHAT_ID` for the allowlist — only messages from that user reach the hook.

Now start the bot daemon:

```bash
${INBOX_AGENT_HOME}/.venv/bin/pip install -r ${INBOX_AGENT_HOME}/requirements.txt
nohup ${INBOX_AGENT_HOME}/.venv/bin/python ${INBOX_AGENT_HOME}/bot.py \
  >> ${INBOX_AGENT_HOME}/logs/bot.log 2>&1 &
```

For long-running setups, wire `bot.py` into systemd or launchd instead of `nohup`. Verify:

```bash
curl -sS "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/getMe" | jq .
tail -20 ${INBOX_AGENT_HOME}/logs/bot.log   # expect "Application started"
```

---

## Step 9: install crontab

```bash
(crontab -l 2>/dev/null; cat ${INBOX_AGENT_HOME}/scripts/crontab.example) | crontab -
crontab -l
```

You should see two entries:

```
*/15 * * * * /bin/bash -lc "$INBOX_AGENT_HOME/scripts/compile.sh >> $INBOX_AGENT_HOME/logs/compile.log 2>&1"
0 9 * * *    /bin/bash -lc "$INBOX_AGENT_HOME/scripts/daily-digest.sh >> $INBOX_AGENT_HOME/logs/digest.log 2>&1"
```

The compile job processes new raw forwards. The digest job sends yesterday's recap to Telegram.

---

## Step 10: end-to-end smoke

On your phone or desktop Telegram:

1. Send `/start` to your bot. It should reply with a brief help message within 2 seconds.
2. Send a URL (YouTube, article, anything). It should ack within ~2 seconds: `Got it` (the exact text lives in `inbox-agent/bot.py`).
3. From your agent (configured with the coordinator-agent token: in `.claude/.mcp.json` on Claude Code, in `AGENT_BEARER` of `agent.env` on Codex), call:

   ```
   recall.recent(scope="knowledge", limit=5)
   ```

4. The URL must appear with `agent: inbox-agent` and a recent `created_at`.

If yes — done. The brain is live.

If no — read `docs/troubleshooting.md` in this order: bot not responding → ingest worker not embedding → recall returns empty.

---

## Step 11 (Path B only): generate a personal agent workspace

This step is **optional**. Skip it if you only want the brain + inbox-agent (that is Path A — you are already done at step 10).

If you want one or more personal agents (Claude Code or Codex) that share this brain (a coordinator, a coder, a marketer, a researcher), use the `agent-template/` generator. Run it once per agent.

```bash
cd ~/public-second_brain-agentos
bash agent-template/install.sh
```

The script is interactive. It will ask:

- **agent id** — slug, lowercase, hyphenated (e.g. `coordinator-agent`, `coder-agent`). Becomes the workspace directory name and the `agent` row in `agent_tokens`.
- **role description** — 1 line. E.g. "main coordinator and brainstorm partner".
- **owner name** — your name. Goes into `core/USER.md` of the new workspace.
- **MCP host** — the VPS IP address. The template fills in the direct port for each of the three services: `http://<VPS_IP>:5001/mcp` (memory), `http://<VPS_IP>:5002/mcp` (memory_router), `http://<VPS_IP>:5000/mcp` (agent_router). If you later add your own reverse proxy for external HTTPS access, update `.mcp.json` manually — see docs/architecture.md.
- **agent bearer token** — leave blank for now. You will fill it in step 13.
- **model** — `claude-sonnet-4.6` for most roles, `claude-opus-4.7` for a coordinator.
- **install dir** — default `~/.claude-lab/<agent-id>`. Confirm.

The script creates `~/.claude-lab/<agent-id>/.claude/` with the full skeleton: `CLAUDE.md`, `core/USER.md`, `core/rules.md`, `core/MEMORY.md`, `core/LEARNINGS.md`, `core/AGENTS.md`, `core/passive/decisions.md`, `core/active/handoff.md`, `core/active/episodic.md`, `tools/TOOLS.md`, `settings.json`, plus `hooks/` (stop / session-start / pre-compact) and `scripts/` (memory rotation). All template files are rendered with your answers using a `sed_i` helper that works on both macOS and Linux.

Run it again for each additional agent you want.

Verify the skeleton:

```bash
WORKSPACE=~/.claude-lab/<agent-id>/.claude
ls -la "$WORKSPACE"
test -f "$WORKSPACE/CLAUDE.md"
test -f "$WORKSPACE/core/rules.md"
test -f "$WORKSPACE/.mcp.json"
test -x "$WORKSPACE/hooks/stop-hook.sh"
test -x "$WORKSPACE/scripts/active-writer.sh"
test -x "$WORKSPACE/scripts/task-poller.sh"
test -f "$WORKSPACE/AGENT_ROUTER.md"
```

All checks must pass. If any fails, read the install.sh output for which template did not render and re-run.

---

## Step 12 (Path B only): issue a per-agent Bearer token

For each personal agent, on the VPS:

```bash
sudo -u second_brain python /opt/second_brain/scripts/issue-agent-token.py \
  --agent <agent-id> \
  --scopes '<comma-separated-scopes>'
```

Default scope sets per role:

- `coordinator-agent`: `daily,decisions,knowledge,error-patterns,inbox`
- `coder-agent`: `decisions,knowledge,error-patterns,inbox`
- `marketer-agent`: `daily,knowledge,inbox`
- `researcher-agent` (recall-only): `--scopes ''` (empty — recall always works, but no writes)

The script prints the token **once**. Save it to your password manager. **Do not reuse tokens across agents** — each one has its own identity row for audit purposes.

---

## Step 13 (Path B only): wire the Bearer into `.mcp.json`

Open `~/.claude-lab/<agent-id>/.claude/.mcp.json` and replace the `<AGENT_BEARER>` placeholder (left in by step 11) with the token from step 12. The file should end up looking like:

```json
{
  "mcpServers": {
    "second_brain-memory": {
      "url": "http://<VPS_IP>:5001/mcp",
      "headers": { "Authorization": "Bearer <actual-token>" }
    },
    "second_brain-memory_router": {
      "url": "http://<VPS_IP>:5002/mcp",
      "headers": { "Authorization": "Bearer <actual-token>" }
    },
    "second_brain-agent_router": {
      "url": "http://<VPS_IP>:5000/mcp",
      "headers": { "Authorization": "Bearer <actual-token>" }
    }
  }
}
```

`chmod 600` the file.

**No memory-rotation cron is needed.** It used to be an optional block printed here as advice; if you skipped it, nothing bounded memory growth. Rotation and consolidation now run from the workspace itself — housekeeping (`decay-sweep.sh` + `archive-roll.sh`) from `stop-hook.sh` at most once a day, consolidation via `reflect-nudge.sh` on a turn checkpoint and on watchdog idle.

Check it is alive rather than adding cron lines:

```bash
WORKSPACE=~/.claude-lab/<agent-id>/.claude
cat "$WORKSPACE/core/passive/.consolidated-at"   # watermark, not ancient
tail -5 "$WORKSPACE/logs/hooks.log"              # expect "notify queued"
```

---

## Step 14 (Path B only): verify the workspace launches and recalls

```bash
claude --project ~/.claude-lab/<agent-id>/.claude
```

(Adapt to whatever invocation your `claude` CLI version uses for project-scoped runs.)

Expected behaviour:

1. The CLI opens cleanly.
2. The SessionStart hook runs (you can confirm via `tail ~/.claude-lab/<agent-id>/.claude/logs/session-start.log`).
3. Ask the agent: "What is your role?" — it should respond with the role you set in step 11.
4. Ask the agent: "Recall recent entries from scope knowledge." — it should call `second_brain-memory_router.recent` and return results (at minimum, the URL you forwarded in step 10 of Path A).

If recall returns 0 results despite the brain having data:

- Re-check the Bearer in `.mcp.json` — it must be the token issued in step 12, not the placeholder, not the inbox-agent's, not another agent's.
- Test the brain directly: `curl -sS -H "Authorization: Bearer <token>" http://<VPS_IP>:5002/mcp` (from the VPS itself or via Tailscale/tunnel). Expect 406 with an MCP error body (live upstream). 401 → wrong token. Connection refused → firewall or services bound to 127.0.0.1 and you are connecting remotely without a tunnel.
- Check the token is alive: `psql -U second_brain -d second_brain -c "SELECT agent, can_write_scopes, revoked_at FROM agent_tokens WHERE agent='<agent-id>';"`. `revoked_at` should be `NULL`.

Repeat steps 11–14 for every additional agent the user wants. Each one is independent — a failure in one workspace does not affect the others.

---

## Ongoing operations

**Adding an agent.** `python scripts/issue-agent-token.py --agent <name> --scopes '...'`. Add the token to that agent's `.mcp.json`. From the agent's own user: `sudo -n /usr/local/sbin/labops-issue-agent-token <name>` (see "From the agent's own user" above).

**Revoking an agent.** `python scripts/issue-agent-token.py --agent <name> --revoke`.

**Backing up the vault.** The vault is `${VAULT_ROOT}`. `rsync` it to wherever you keep backups, daily. You can ignore Postgres — it is recomputable from markdown.

**Backing up Postgres.** Optional. `pg_dump -U second_brain second_brain > backup.sql` if you want to skip re-embedding on restore.

**Upgrading services.** Pull a newer commit, `rsync` to VPS, run `sudo bash scripts/install.sh` again (idempotent). Services restart automatically. The repo sync (`scripts/lib/sync-repo.sh`) excludes `vault/`, `.cache/`, `.venv/`, `.env` and `secrets/` from its `rsync --delete`, so re-running the installer no longer wipes the live vault. If the upgrade includes migration `011_retire_unused_scopes.sql`, the installer also moves any files still sitting in the retired vault folders (`strategy`, `system`, `metrics`, `external`, `tasks`) into `knowledge/`, backing them up first — see `docs/troubleshooting.md` "Retired scopes".

**Re-embedding the vault** (after model change or vault rebuild). Stop the worker, clear the chunks (and their queue), re-enqueue every document, restart the worker:

```bash
sudo systemctl stop second_brain-ingest-worker
psql -U second_brain -d second_brain <<'SQL'
TRUNCATE chunks;
TRUNCATE embedding_jobs;
INSERT INTO embedding_jobs (doc_id, status) SELECT id, 'pending' FROM documents ON CONFLICT DO NOTHING;
SQL
sudo systemctl start second_brain-ingest-worker
```

The worker re-chunks and re-embeds every document. Takes 1–10 minutes per 10k documents on a 4-vCPU box. `documents.body` is the canonical source — no markdown re-read needed.

**Rotating tokens.** Issue a new token, update the agent's `.mcp.json`, then revoke the old one. Never the reverse — you will lock out the agent.

**Log rotation.** systemd journal handles VPS logs (`journalctl --vacuum-time=30d` to enforce retention). Local inbox-agent logs grow in `${INBOX_AGENT_HOME}/logs/`. Rotate with `logrotate` or a daily `truncate -s 0`.
