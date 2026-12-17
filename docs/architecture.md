# Architecture

How the system works, in enough detail that you can debug it and extend it without guessing.

---

## Overview

Three MCP services on a VPS, a local Telegram bot on your workstation, a markdown vault as the source of truth, Postgres + pgvector as a recomputable index, and an ingest worker that keeps the index in sync with the vault.

```
                              local                      VPS
                  +---------------------+   +-----------------------------+
                  |  inbox-agent        |   |  memory_mcp         :5001   |
  Telegram -----> |  Telegram bot       |-->|  memory_router_mcp  :5002   |
  forwards        |  dual-write hook    |   |  agent_router_mcp   :5000   |
                  |  cron: compile,     |   |                             |
                  |        daily-digest |   |  memory_mcp   memory_router_mcp    |
                  |  raw/  (local fs)   |   |  agent_router_mcp    ingest-worker |
                  +---------------------+   |                             |
                                            |  Postgres 16 + pgvector     |
                                            |    agent_tokens             |
                                            |    audit_log                |
                                            |    delivery_outbox          |
                                            |    documents (body + tsv)   |
                                            |    chunks (content + vec)   |
                                            |    embedding_jobs           |
                                            |                             |
                                            |  /opt/second_brain/vault/  (md)   |
                                            +-----------------------------+
```

Markdown stays canonical. Everything else is rebuildable from markdown + the auth table.

> **External HTTPS access.** `install.sh` does not install or manage a reverse
> proxy — each MCP service is reachable only on `127.0.0.1:<port>` by default,
> which is all a colocated agent needs. If you want to reach second_brain from
> outside the VPS (remote agents, a different machine) without Tailscale, you
> need to front the three ports yourself with a reverse proxy of your choice
> (Caddy, nginx, etc.) and TLS — that setup is on you, and out of scope for
> this repo.

---

## The three MCP services

All three speak MCP over HTTP using FastMCP's `streamable-http` transport. They each have their own systemd unit, their own port, and their own scope of behaviour. They share `services/shared/` for auth, DB, and audit logging.

### `memory_mcp` (port 5001)

**Purpose:** the only path through which new markdown files are written into the vault and registered in Postgres.

**Tools exposed (write only):**

| Tool | Scope | What it writes |
|---|---|---|
| `create_decision_note` | `decisions` | Decision records (context, decision, consequences, alternatives) |
| `create_error_pattern_note` | `error-patterns` | Recurring failure modes (symptom, root cause, fix) |
| `create_knowledge_note` | `knowledge` | Reference knowledge: how-tos, tool facts, external-source digests (optional `source_url`) |
| `create_handoff` | `inbox` | Inter-session handoff notes; several per day get `-2`, `-3`, ... |
| `append_daily_log` | `daily` | Daily journal entry append |
| `supersede_decision` | `decisions` | Mark an old decision as superseded, link to the new one |
| `update_document` | (caller's scope) | Patch an existing file by path |
| `update_index` | `inbox` | Rebuild an index page from its children |

**Auth contract:** every call requires `Authorization: Bearer <token>`. The token's sha256 is looked up in `agent_tokens`; the `agent` and `can_write_scopes` columns determine identity and what folders the call may write into. Attempting to write outside your scopes returns 403.

**AuthCaptureMiddleware:** see "Auth model" below. The middleware reads the header per-request and stashes it in a `ContextVar` that the tool handler retrieves. Do not "simplify" this by reading the header inside `_extract_token` — under FastMCP's stateless-HTTP mode the headers do not propagate to the tool context.

### `memory_router_mcp` (port 5002)

**Purpose:** the only path agents use to search and read from the vault.

**Tools exposed (read only):**

| Tool | Behaviour |
|---|---|
| `recall(query, scope?, limit=10)` | Hybrid search — vector + FTS + RRF + temporal decay + source_weights |
| `recent(scope?, limit=20)` | Recently created/modified vault entries, optionally scoped |
| `related(path_or_id, limit=10)` | Find entries similar to a known one (vector-only) |
| `get(path_or_id)` | Fetch one file's full body + metadata |
| `reindex_check()` | Sanity check — count of files in vault vs rows in `documents`, drift report |
| `stats()` | Per-scope counts, last-updated timestamps, vault size |

**No writes ever.** A compromised recall token leaks data (bad) but cannot corrupt the vault. A compromised memory token can write garbage (worse). Issue recall-only tokens to research agents that should not be allowed to write.

### `agent_router_mcp` (port 5000)

**Purpose:** an event bus for inter-agent messaging. One agent can dispatch a task to another, ack it, broadcast to many, or escalate.

**Tools exposed:**

| Tool | Behaviour |
|---|---|
| `notify(to_agent, payload)` | Enqueue a task in `outbox` table for the recipient |
| `ack(task_id, result?)` | Mark a task as completed |
| `escalate(task_id, reason)` | Bump priority; re-route to a designated escalation agent |
| `broadcast(to_agents[], payload)` | Fan-out notify |
| `list_my_pending()` | Caller's pending tasks (filtered by `to_agent = me`) |
| `list_recent_deliveries(limit=20)` | Recent outbox rows the caller can see |
| `get_delivery(task_id)` | One row by id |
| `stats()` | Per-agent counts of pending/acked/escalated |

Tasks are at-least-once: a worker re-delivers if no ack arrives within `next_retry_at`. Idempotency is the recipient's responsibility (use the `task_id`).

---

## The vault

Plain markdown on a filesystem, mounted at `${VAULT_ROOT}` (default `/opt/second_brain/vault/`). 7 folders, each with its own purpose:

| Folder | Purpose |
|---|---|
| `personal/` | Notes about the person: name, skills, experience, life situations |
| `daily/` | One file per day, append-only |
| `decisions/` | One file per architectural or product decision |
| `projects/` | Per-project working notes (status, blockers, deliverables) |
| `knowledge/` | Curated explanations of topics, including step-by-step procedures (deploy, restore, on-call) |
| `error-patterns/` | Recurring problems with their resolutions |
| `inbox/` | Triage area for items not yet classified |

`strategy/`, `system/`, `metrics/`, `external/` and `tasks/` used to be
separate folders. No core-set tool ever wrote to them, so migration
`011_retire_unused_scopes.sql` folded them into `knowledge/` (`services/shared/scopes.py`
aliases the old names) and `scripts/install.sh` moves any files an upgrade
still finds there — see `docs/troubleshooting.md` "Retired scopes".

**Why markdown?** Three reasons. (1) Human-editable in any text editor without depending on this stack. (2) Re-indexable — if Postgres dies, you re-run the ingest worker and the index rebuilds from markdown. (3) Diffable — `git` works natively, you can review your agents' writes the same way you review code.

**File naming:** `YYYY-MM-DD-<slug>.md` is the convention but not enforced. The agent name and write timestamp are also in YAML frontmatter at the top of each file.

**Frontmatter:**

```yaml
---
title: "Decision: pin embedding model to multilingual-e5-large"
agent: coordinator-agent
scope: decisions
created_at: 2026-05-16T12:34:56Z
tags: [embeddings, vector-search]
---
```

The ingest worker reads frontmatter; recall returns it in result metadata.

---

## Auth model

**`agent_tokens` table:**

```sql
agent_tokens (
  agent              text primary key,
  token_sha256       text not null unique,
  can_write_scopes   text[] not null default '{}',
  can_read_scopes    text[] not null default '{*}',
  rate_limit_per_min integer not null default 60,
  created_at         timestamptz not null default now(),
  last_rotated       timestamptz not null default now(),
  revoked_at         timestamptz
)
```

**Token lifecycle:**

1. `python scripts/issue-agent-token.py --agent coordinator-agent --scopes 'decisions,knowledge,...'` generates a random 32-byte token, stores its sha256 in `agent_tokens`, and prints the raw token to stdout once.
2. The user stores the raw token in a password manager.
3. The agent's `.mcp.json` includes `Authorization: Bearer <token>` in every MCP server config.
4. To revoke, set `revoked_at = now()` on the row; the auth check excludes revoked tokens.

**Request flow:**

```
HTTP request --> AuthCaptureMiddleware --> FastMCP HTTP app --> tool handler
                  |                                                |
                  | reads Authorization header                     | calls _extract_token()
                  | writes to _REQUEST_AUTH ContextVar             | reads ContextVar
                  v                                                v
                  (ContextVar lives for the duration of the request)
```

**Why the middleware?** Under FastMCP's stateless-HTTP transport, the `ctx.request_context.request.headers` mapping is empty inside the tool handler. The headers are visible only at the ASGI layer. The middleware captures them at the ASGI layer and puts them in a `ContextVar` that tool handlers can read.

**Why no env fallback?** Earlier versions had an `MCP-FALLBACK-TOKEN` env variable used when no Authorization header was present. This silently misattributed every unauthenticated request to a single fallback agent — every other agent looked like the fallback. Identity is a security boundary. A missing header now returns 401 explicitly. No silent attribution.

---

## Recall — hybrid search, RRF, decay, source_weights

`recall(query, scope?, limit=10)` executes the following pipeline:

### Step 1: two parallel candidate sets

**Vector candidates:** embed the query with the same FastEmbed model used for ingestion (`paraphrase-multilingual-mpnet-base-v2`, 768 dims). Cosine search against `chunks.embedding` (one row per chunk, vector(768)) using the HNSW index, joined back to `documents` by `chunks.doc_id`. Take top 50 documents (deduped on doc_id, keeping the best-scoring chunk).

**Lexical candidates:** convert the query to a `tsquery` (`websearch_to_tsquery`). Match against `documents.body_tsv` (and/or `chunks.content_tsv`) using the GIN index. Rank by `ts_rank_cd`. Take top 50.

### Step 2: Reciprocal Rank Fusion

For each candidate present in either set, compute:

```
rrf_score = sum over each list:  1 / (k + rank_in_list)
```

with `k = 60`. RRF rewards items that appear in both lists; lone vector hits or lone lexical hits both contribute but at lower weight.

### Step 3: temporal decay

Multiply the RRF score by an exponential decay based on `updated_at`:

```
decay = exp(-age_days / half_life_days)
```

Default `half_life_days = 180`. Older notes are not erased but ranked lower for ties.

### Step 4: source_weights

Multiply by a per-scope weight from `services/memory_router_mcp/source_weights.py`:

| Scope | Default weight |
|---|---|
| `error-patterns` | 3.0 |
| `decisions` | 1.2 |
| `knowledge` | 1.1 |
| `projects` | 1.1 |
| `daily` | 0.0 (excluded) |
| `inbox` | 0.5 |

Rationale: a query like "how do we redeploy the recall service" should preferentially surface a knowledge write-up over a daily-log mention. A query about a past failure mode should bias toward error-patterns. The weights are a default — tune them in `source_weights.py` for your usage.

`strategy`, `system`, `metrics`, `external` and `tasks` no longer appear here:
migration `011_retire_unused_scopes.sql` folded them into `knowledge`, so a
recall scoped to any of the old names now resolves to `knowledge`'s weight.

### Step 5: scope filter and limit

If `scope=` was passed, drop everything outside the requested scopes. Return the top `limit` rows with their frontmatter, body excerpt, and final score.

---

## Ingest worker

A separate process (`second_brain-ingest-worker.service`) that consumes the `embedding_jobs` queue and keeps `chunks.embedding` in sync with `documents.body`.

**Loop:**

1. Poll `embedding_jobs` where `status = 'pending'` using `FOR UPDATE SKIP LOCKED`.
2. For each job, look up the matching `documents` row (`doc_id`).
3. Parse frontmatter (`agent`, `scope`, `title`, `created_at`) — already stored as `documents.frontmatter` JSONB.
4. Chunk the body — current implementation splits the body into word-windows (defaults: `WINDOW_SIZE_DEFAULT=500` words, `OVERLAP_DEFAULT=50`). Token-level chunking via FastEmbed's tokenizer is a known follow-up.
5. Embed each chunk with FastEmbed `paraphrase-multilingual-mpnet-base-v2` (768 dims).
6. Upsert into `chunks` keyed by `(doc_id, position)`; store `chunk_hash` to make re-runs idempotent.
7. Mark the job `status = 'done'` and sleep until the next poll.

**Where do jobs come from?** Today, only `memory_mcp` writes them: every successful `create_*_note` / `update_document` call performs `_queue_embedding(doc_id)`. Files dropped directly into `${VAULT_ROOT}` on the filesystem are **not** automatically picked up — there is no inotify watcher in this distro. If you want to index a file you wrote by hand, call `memory_mcp.update_document(path=...)` or insert an `embedding_jobs` row manually.

**Idempotency:** the sha256 check makes the worker safe to restart, safe to run on a freshly restored vault, and safe to point at an existing populated DB.

**Failure handling:** embedding failures (e.g. model not downloaded, OOM) are logged and the file is skipped — the next loop retries. Postgres failures retry with exponential backoff.

**FastEmbed model:** `sentence-transformers/paraphrase-multilingual-mpnet-base-v2`, 768 dims, runs on CPU (switched from `multilingual-e5-large` — see the "pin embedding model" decision note above; e5-large's ~2.9GB resident sat at the service's MemoryMax ceiling within minutes of a cold start, mpnet-base-v2 needs ~1.0GB). First start downloads the model into the FastEmbed cache. Subsequent starts are instant.

---

## Inbox-agent — dual-write pattern

The local Telegram bot daemon (`inbox-agent/bot.py`, python-telegram-bot polling) is the only ingestion path you actively touch. On each inbound message it calls the hook (`inbox-agent/hooks/save-to-raw.sh`) synchronously, replies with a short ack, and exits the handler. The hook executes:

1. Write the raw message (text + metadata) to a local file under `${INBOX_AGENT_HOME}/raw/YYYY/MM/DD/<timestamp>-<source>.md`.
2. Immediately attempt to mirror the same content into the shared vault under scope `knowledge`, agent `inbox-agent`. (`memory_mcp.create_external_note` and the `external` scope it wrote were retired in migration `011_retire_unused_scopes.sql` — see docs/troubleshooting.md "Retired scopes"; the step now calls `memory_mcp.create_knowledge_note` with the source URL in `source_url`.)

**Both writes attempt in parallel.** If the network is down or the brain is unreachable, the local raw write still succeeds. The compile cron job (`*/15 * * * *`) re-tries any raw files that still have `compiled: false` in their frontmatter.

**Why dual-write?**

- Resilience: a single network blip does not lose a forward.
- Reviewability: the raw folder is a chronological audit trail you can read independently of the brain.
- Migration safety: you can reset the brain DB and re-ingest from raw.

**Compile cycle:** every 15 minutes, `inbox-agent/scripts/compile.sh` walks `raw/` for files with `compiled: false`, classifies them by content type (URL → fetch + extract; voice → Whisper transcribe; image → describe), enriches the markdown, writes a structured note via memory MCP, and flips the flag to `compiled: true`. The original raw file stays in place as an audit trail.

**Daily digest:** at 09:00 UTC, `inbox-agent/scripts/daily-digest.sh` recalls the last ~26h of `knowledge` writes, asks Sonnet for an HTML digest using `inbox-agent/prompts/digest.prompt.md` + `inbox-agent/config/digest-template.html`, and sends it to the user's Telegram via the Bot API.

---

## Skill bundle

The `skills/` folder is a vendored set of optional ingestion skills your agents can invoke per content type. Each skill is self-contained:

| Skill | Triggers on | What it does |
|---|---|---|
| `transcript/` | YouTube URLs | Fetches transcript via TranscriptAPI |
| `markdown-new/` | Generic web URLs | Clean markdown extraction via readability |
| `groq-voice/` | Audio attachments | Whisper transcription via Groq |
| `twitter/` | x.com / twitter.com URLs | Thread reading via SocialData |
| `instagram-superpower/` | instagram.com URLs | Caption + metadata via HikerAPI |
| `perplexity-research/` | Explicit `/research` command | Sonar web research |
| `agent-browser/` | Explicit invocation | Headless Chrome via CDP for sites the others miss |
| `mcp-builder/` | Explicit invocation | Helper for building new MCP servers |

**Adding a skill:** create a directory under `skills/<your-skill>/` with a `SKILL.md` (the prompt the agent reads to understand when and how to use it), an optional `scripts/` folder for shell helpers, and reference the skill from `inbox-agent/config/classifier.yaml` so the bot routes the right content to it. See `skills/README.md` for the contract details.

---

## Agent workspace layer (Path B)

This section covers the **optional** per-agent workspace layer produced by `agent-template/install.sh`. If you installed Path A only (brain + inbox-agent), you can skip this section. If you installed Path B (brain + N personal agents, Claude Code or Codex), this is how each of those agents is structured and how they talk to the brain.

### What an agent workspace is

A workspace is a self-contained agent home directory at `~/.claude-lab/<agent-id>/.claude/` (the agent runs in Claude Code or Codex — one harness for the whole swarm, `HARNESS` in `~/.claude-lab/shared/swarm.env`). It contains the agent's SOUL (its identity prompt), its operational rules, its layered memory, its hooks, and its MCP config wired to the shared brain: `.mcp.json` on Claude Code, `~/.claude-lab/<agent-id>/.codex/config.toml` on Codex (`[mcp_servers.<name>]` with `url` and `bearer_token_env_var = "AGENT_BEARER"`; the token itself lives in `agent.env`, not in `config.toml`). One workspace = one agent identity. Multiple workspaces share **one** brain — that is the design.

The skeleton:

```
~/.claude-lab/<agent-id>/.claude/
├── CLAUDE.md              # SOUL — identity, role, style, boundaries (always loaded)
├── settings.json          # env vars, hooks registration, permissions
├── .mcp.json              # MCP config — memory/memory_router/agent_router/tasks + Bearer
├── SECONDBRAIN_WRITE_RULES.md  # Write policy for the shared brain (always loaded)
├── AGENT_ROUTER.md        # How to take and close tasks from the board (always loaded)
├── core/
│   ├── USER.md            # Owner profile (always loaded via @include)
│   ├── rules.md           # Operational rules (always loaded via @include)
│   ├── AGENTS.md          # Agent directory (Read tool, NOT loaded at startup)
│   ├── MEMORY.md          # Cold memory, lessons index (Read on demand)
│   ├── LEARNINGS.md       # Lesson archive from mistakes (Read on demand)
│   ├── passive/
│   │   ├── decisions.md   # Key decisions (always loaded)
│   │   ├── errors.md      # Error patterns distilled by consolidation
│   │   ├── insights.md    # Generalisations worth keeping
│   │   └── .consolidated-at   # Watermark: how far consolidation has got
│   ├── active/
│   │   ├── handoff.md     # Continuity between sessions (always loaded)
│   │   ├── working-set.md # Materialised recall, rebuilt at every session start
│   │   ├── episodic.md    # Full turn log, append-only (NOT loaded into session)
│   │   ├── requests/      # Pending consolidation requests (created on demand)
│   │   └── pre-compact/   # Snapshots taken before auto-compaction
│   └── archived/
│       ├── episodic/      # Monthly rolls of episodic.md (archive-roll.sh)
│       └── superseded/    # Notes replaced by a newer decision
├── tools/
│   └── TOOLS.md           # Tool/service directory (Read on demand)
├── skills/                # Skills bundle (symlink to the repo's `skills/`)
├── hooks/                 # Shell scripts triggered by Claude Code events
│   ├── stop-hook.sh
│   ├── session-start-hook.sh
│   ├── precompact-hook.sh
│   ├── user-prompt-submit-hook.sh
│   └── heartbeat-hook.sh
├── scripts/               # Memory + delivery scripts (driven by hooks and the watchdog)
│   ├── active-writer.sh   # Salience-tagged append into episodic.md
│   ├── working-set-build.sh   # Rebuilds working-set.md from recall
│   ├── reflect-nudge.sh   # Asks the session to consolidate active → passive
│   ├── brain-flush.sh     # Safety-net dual-write before compaction
│   ├── decay-sweep.sh     # Ages out low-salience entries
│   ├── archive-roll.sh    # Rolls oversized layers into core/archived/
│   ├── mcp-call.sh        # MCP handshake helper (initialize → call → DELETE)
│   ├── task-poller.sh     # Thin supervisor for the board poller
│   └── task_poller.py     # Long-lived daemon: one MCP session, 5s polling
├── state/                 # heartbeat, housekeeping markers
└── logs/                  # Per-script log files (chmod 600)
```

Every file in `templates/` is rendered with the user's answers at install time (agent id, role, owner name, MCP host, bearer, model). The hooks and scripts are copied verbatim and `chmod +x`ed.

### The 4-layer local memory model

Within a workspace, memory lives in four tiers from fastest to slowest. The split matters because Claude Code's working window is bounded and not every memory file should occupy permanent context space.

```
IDENTITY ───── always in context  (CLAUDE.md + core/USER.md + core/rules.md)
PASSIVE ────── always in context  (core/passive/decisions.md)
ACTIVE ─────── at startup         (core/active/handoff.md + core/active/working-set.md)
COLD ───────── Read tool on demand (core/MEMORY.md, core/LEARNINGS.md, tools/TOOLS.md)
SHARED BRAIN ─ MCP on demand     (second_brain via .mcp.json — memory_router.*, memory.*, agent_router.*, tasks.*)
```

- **IDENTITY** — who the agent is, who its owner is, what its operational rules are. Small (~6–8 KB total), loaded via `@include` at every session start. Includes `SECONDBRAIN_WRITE_RULES.md` and `AGENT_ROUTER.md`, copied into the workspace at scaffold time.
- **PASSIVE (`core/passive/`)** — what consolidation distilled out of raw turns: `decisions.md`, `errors.md`, `insights.md`. Only `decisions.md` is always loaded; the rest are read on demand. A `.consolidated-at` watermark records how far consolidation has got, so a restarted session does not redo old work.
- **ACTIVE (`core/active/`)** — the current working set. `episodic.md` is the full append-only turn log and is **never** loaded whole; `handoff.md` carries continuity between sessions; `working-set.md` is materialised recall, rebuilt at every session start.
- **COLD** — `MEMORY.md`, `LEARNINGS.md`, `TOOLS.md`, `AGENTS.md`. Not loaded automatically. The agent reads them with the `Read` tool when relevant. This keeps the startup payload under ~3% of a typical 400k working window.
- **SHARED BRAIN** — everything in the second_brain vault. Accessed via the 3 MCP servers in `.mcp.json`. The agent calls `memory_router.recall("query")` to find anything across history, or `memory.create_decision_note(...)` to write a new entry into the shared brain alongside its local `decisions.md`.

The agent does not "choose" which layer to use — the layers are wired so the right one is in front of it at the right time. CLAUDE.md is always in context. `handoff.md` and `working-set.md` are in context after SessionStart. `decisions.md` is in context always. `MEMORY.md` is one Read away. Second_brain is one `recall` call away.

### How workspaces consume the shared brain (MCP)

The `.mcp.json` rendered at install time registers four MCP servers — memory, memory_router, agent_router and tasks (the task board):

```json
{
  "mcpServers": {
    "second_brain-memory": {
      "url": "https://<MCP_HOST>/memory/mcp",
      "headers": { "Authorization": "Bearer <AGENT_BEARER>" }
    },
    "second_brain-memory_router": {
      "url": "https://<MCP_HOST>/memory_router/mcp",
      "headers": { "Authorization": "Bearer <AGENT_BEARER>" }
    },
    "second_brain-agent_router": {
      "url": "https://<MCP_HOST>/agent_router/mcp",
      "headers": { "Authorization": "Bearer <AGENT_BEARER>" }
    },
    "second_brain-tasks": {
      "url": "https://<MCP_HOST>/tasks/mcp",
      "headers": { "Authorization": "Bearer <AGENT_BEARER>" }
    }
  }
}
```

The bearer is per-agent (issued by `scripts/issue-agent-token.py --agent <agent-id> --scopes '...'`). The scope set the token has determines what the agent can write. A `coordinator-agent` token typically holds the full write set; a `researcher-agent` token might have an empty write set (recall only).

Inside the agent (Claude Code or Codex), this surfaces as four groups of tools the agent can call: `second_brain-memory.create_decision_note(...)`, `second_brain-memory_router.recall(...)`, `second_brain-agent_router.notify(...)`, `second_brain-tasks.task_claim(...)`, etc. No HTTP plumbing — the harness handles the JSON-RPC and the Bearer (Claude Code takes it from the `Authorization` header in `.mcp.json`, Codex from the `AGENT_BEARER` environment variable). The brain sees the same `Authorization: Bearer` header either way.

The default scope set an agent is issued is `decisions,knowledge,inbox,error-patterns,task-board,personal,projects,daily`. `personal`, `projects` and `daily` back the core-set tools `create_personal_note`, `create_project_note` and `append_daily_log`, which were refused without them. `task-board` and `error-patterns` are not optional in practice: `task-board` gates every write on the board (`task_mcp/server.py::TASKS_WRITE_SCOPE`), and the agent's own `CLAUDE.md` instructs it to write `decisions/error-patterns` into shared memory.

### How hooks glue local memory to the shared brain

Five hooks live in each workspace's `hooks/` and are registered in `settings.json`. They fire on Claude Code lifecycle events:

| Hook | Trigger | What it does |
|---|---|---|
| `session-start-hook.sh` | Claude Code session opens | Rebuilds `core/active/working-set.md` via `scripts/working-set-build.sh` — materialised recall that fuses shared-brain results with local passive lexical recall. Self-gates the shared half: with no credentials it still does the local half. Never edits `episodic.md`. |
| `stop-hook.sh` | Session ends (Claude Code emits Stop event) | Appends a salience-tagged entry to `core/active/episodic.md` via `scripts/active-writer.sh`, plus a raw JSON line to `logs/verbose-<date>.jsonl`. This is **the** capture step. It also counts turns and nudges consolidation every N turns, and runs housekeeping (`decay-sweep.sh` + `archive-roll.sh`) at most once a day. |
| `precompact-hook.sh` | Claude Code is about to auto-compact context | Snapshots `episodic.md` into `core/active/pre-compact/` (keeps the newest N) and calls `scripts/brain-flush.sh` — a safety-net dual-write to the shared brain **before** compaction can drop context. |
| `user-prompt-submit-hook.sh` | Operator sends a prompt | Records the incoming turn so the delivery side can tell a real message from text merely drawn in the pane. |
| `heartbeat-hook.sh` | Any tool event | Writes an epoch timestamp to `state/heartbeat` so the watchdog can tell a live session from a hung one. |

Every hook short-circuits (exit 0, no side effects) when invoked as an Agent SDK child — `CLAUDE_SDK_CHILD=1`, or `entrypoint=sdk-ts` on stdin for the Stop hook. Without that guard a spawned child would write memory on the parent's behalf and re-trigger the hooks. Regression-guarded by `agent-template/hooks/sdk-guard.test.sh`.

The Stop hook is the critical one. If it fails silently, nothing is captured and the agent's memory drifts. Verify its output lands in `core/active/episodic.md` after every session by tailing the file or watching its `mtime`.

Rotation is **not** cron any more — it is wired into the Stop hook's housekeeping, so it is a default rather than advice the installer prints:

- `decay-sweep.sh` — ages out entries whose salience no longer justifies their place in the active tier.
- `archive-roll.sh` — rolls oversized layers into `core/archived/`.
- `reflect-nudge.sh` — asks the live session to consolidate `active → passive`. Fired on a turn checkpoint by the Stop hook, and on idle by the watchdog (`MEMORY_IDLE_CONSOLIDATE_MIN`, default 10 min).

All of these talk to the brain through `scripts/mcp-call.sh`, which performs the MCP handshake (`initialize` → `mcp-session-id` → call → `DELETE`). A bare POST is rejected with `400 Bad Request: Missing session ID`, and a session left unclosed leaks server-side memory.

### Multi-agent scenarios

The whole point of Path B is that you can run multiple workspaces against one brain. The pattern:

- Each personal agent has its own `~/.claude-lab/<agent-id>/.claude/`.
- Each has its own Bearer in `agent_tokens`. `audit_log` attributes every write to the correct agent — never to a shared identity.
- Each has its own write scopes. `coordinator-agent` writes decisions; `marketer-agent` writes knowledge notes; `researcher-agent` writes nothing.
- All read the **same** vault. A decision written by `coordinator-agent` shows up in `researcher-agent`'s recall the next time it queries.
- All can use `agent_router_mcp` to notify each other: `coordinator-agent` calls `second_brain-agent_router.notify(to_agent='coder-agent', payload={...})`, `coder-agent` polls `list_my_pending()` and acks when done.

What multiple workspaces do **not** share locally: their own hot/warm/cold tiers. `coordinator-agent`'s `handoff.md` is private to its workspace. If two agents need to share a piece of state, it goes into the brain via `second_brain-memory`, not via the local memory layer.

The global `~/.claude/CLAUDE.md` (user-level conventions) is read by **all** workspaces — it is the "house style" shared by every agent the user runs. Per-agent specifics live in the workspace's own `CLAUDE.md` (the SOUL).

For deeper coverage of multi-agent patterns (per-agent Telegram bots, role boundaries, escalation paths), see `agent-template/docs/MULTI-AGENT.md`.

---

## Data flow — end to end example

You forward a YouTube URL to your Telegram bot at 14:00:

1. **14:00:00** — Bot receives the message. `save-to-raw.sh` runs.
2. **14:00:00.1** — Raw file written to `${INBOX_AGENT_HOME}/raw/2026/05/16/1716470400-telegram-fwd.md`.
3. **14:00:00.2** — Hook calls `memory_mcp.create_knowledge_note` with the forwarded text and `source_url`, scope `knowledge`. Brain returns `second_brain_id`. (This step used to call `memory_mcp.create_external_note`, scope `external`; both were retired in migration `011_retire_unused_scopes.sql` — see docs/troubleshooting.md "Retired scopes".)
4. **14:00:00.3** — Hook writes `second_brain_id` back into the raw file's frontmatter.
5. **14:05:00** — Compile cron runs. Sees the raw file is compiled (`second_brain_id` present), skips.
6. **14:05:01** — Another raw file from a different forward (a voice note) is found. Classifier routes it to `groq-voice`. Transcript is generated and written as a fresh `knowledge` note via memory MCP.
7. **VPS, async** — The write inserts the new file row into `documents` and enqueues an `embedding_jobs` row. The ingest worker picks the job up within a few seconds, chunks the body, embeds each chunk, and upserts rows into `chunks`. The note is now recallable.
8. **15:00** — From your coordinator agent's MCP context, you call `memory_router.recent(scope='knowledge', limit=10)`. The YouTube URL appears with `agent: inbox-agent`, score reflecting recency and scope weight.
9. **Next morning 07:00** — Daily digest cron runs. Builds yesterday's recap. Bot sends it to you on Telegram.

Total moving parts the user touches: forward a Telegram message. Everything else is automated.
