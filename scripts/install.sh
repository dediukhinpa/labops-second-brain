#!/usr/bin/env bash
# install.sh — second_brain bootstrap for a fresh Ubuntu 22.04 LTS VPS.
#
# Usage:
#   sudo bash scripts/install.sh
#
# Reads configuration from .env (or environment). Idempotent: re-running is safe.
# See README.md for the full deployment guide.

set -euo pipefail
set -o pipefail

# ---------------------------------------------------------------------------
# 0. Logging helpers
# ---------------------------------------------------------------------------

# say/ok/warn/die/step/note — общий вид вывода, см. scripts/lib/ui.sh.
# shellcheck source=lib/ui.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/ui.sh"
# shellcheck source=lib/sync-repo.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/sync-repo.sh"
# shellcheck source=lib/retire-vault-folders.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/retire-vault-folders.sh"
# shellcheck source=lib/agent-os-user.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/agent-os-user.sh"

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

# ---------------------------------------------------------------------------
# 1. Platform check
# ---------------------------------------------------------------------------

say "1. Platform check"

if [ ! -r /etc/os-release ]; then
  die "cannot read /etc/os-release — this script supports Ubuntu 20.04+ LTS"
fi
# shellcheck disable=SC1091
. /etc/os-release
if [ "${ID:-}" != "ubuntu" ]; then
  die "unsupported platform: ID=${ID:-?} (need ubuntu)"
fi
MAJOR_VERSION="${VERSION_ID%.*}"
if [ "$MAJOR_VERSION" -lt 20 ]; then
  die "unsupported platform: VERSION_ID=${VERSION_ID:-?} (need ubuntu 20.04 LTS or newer)"
fi
ok "platform ok: ubuntu ${VERSION_ID}"

if [ "$(id -u)" -ne 0 ]; then
  die "must run as root (sudo bash scripts/install.sh)"
fi

# RAM sanity: the embedding model is ~1.1 GB resident inside ingest-worker
# (MemoryMax=2G) on top of Postgres + 3 MCP services. Below ~3 GB total the
# worker is likely to be OOM-killed and recall silently degrades to
# lexical-only — warn loudly up front instead of failing mysteriously later.
MEM_TOTAL_KB="$(awk '/^MemTotal:/{print $2}' /proc/meminfo 2>/dev/null || echo 0)"
# Без `:-0`: awk выше всегда что-то присваивает, а лишняя подстановка по
# умолчанию выдавала локальную переменную за настройку окружения — из-за неё
# check_env_sync требовал MEM_TOTAL_KB в .env.example, где ей не место.
if [ "$MEM_TOTAL_KB" -gt 0 ] && [ "$MEM_TOTAL_KB" -lt 3000000 ]; then
  warn "only $((MEM_TOTAL_KB / 1024)) MB RAM — ingest-worker (FastEmbed, ~1.1 GB resident) may be OOM-killed; recall would degrade to lexical-only. 4 GB+ recommended."
fi

# ---------------------------------------------------------------------------
# 2. Load .env
# ---------------------------------------------------------------------------

say "2. Loading .env"

# В .env из .env.example строка AGENT_OS_USER= пустая и затёрла бы значение из
# командной строки — а именно так его велят передать подсказки ниже.
REQUESTED_AGENT_USER="${AGENT_OS_USER:-}"
if [ -f "$REPO_ROOT/.env" ]; then
  set -a
  # shellcheck disable=SC1091
  . "$REPO_ROOT/.env"
  set +a
  ok ".env loaded"
else
  note ".env not present, falling back to environment + defaults"
fi

if [ -n "$REQUESTED_AGENT_USER" ]; then
  AGENT_OS_USER="$REQUESTED_AGENT_USER"
fi

# Canonical env var names (single source of truth).
: "${INSTALL_DIR:=/opt/second_brain}"
: "${SERVICE_USER:=second_brain}"
: "${ETC_DIR:=/etc/second_brain}"
: "${LOG_DIR:=/var/log/second_brain}"
: "${STATE_DIR:=/var/lib/second_brain}"
: "${PG_HOST:=/var/run/postgresql}"
: "${PG_PORT:=5432}"
: "${PG_DATABASE:=second_brain}"
: "${PG_USER:=second_brain}"
: "${PG_PASSWORD:=}"
: "${MCP_MEMORY_PORT:=5001}"
: "${MCP_MEMORY_ROUTER_PORT:=5002}"
: "${MCP_AGENT_ROUTER_PORT:=5000}"
: "${MCP_TASK_PORT:=5003}"
: "${VAULT_ROOT:=$INSTALL_DIR/vault}"

note "INSTALL_DIR=$INSTALL_DIR SERVICE_USER=$SERVICE_USER"
note "PG_DATABASE=$PG_DATABASE PG_USER=$PG_USER"

# Peer-auth coupling guard.
# A unix-socket PG_HOST (path starting with "/") combined with an empty
# PG_PASSWORD means Postgres *peer* authentication, where the OS user must
# match the database role. If SERVICE_USER != PG_USER under this config the
# services will fail to connect at runtime — fail fast here with guidance.
case "$PG_HOST" in
  /*)
    if [ -z "$PG_PASSWORD" ] && [ "$SERVICE_USER" != "$PG_USER" ]; then
      die "peer-auth misconfig: PG_HOST=$PG_HOST is a unix socket and PG_PASSWORD is empty (peer auth), but SERVICE_USER=$SERVICE_USER != PG_USER=$PG_USER. With Postgres peer auth the OS user MUST equal the DB role. Fix: set SERVICE_USER=PG_USER, or provide PG_PASSWORD (+ TCP PG_HOST) for password auth."
    fi
    ok "peer-auth guard ok (unix socket PG_HOST=$PG_HOST, SERVICE_USER==PG_USER or password set)"
    ;;
  *)
    note "peer-auth guard skipped (TCP PG_HOST=$PG_HOST)"
    ;;
esac

# ---------------------------------------------------------------------------
# 3. apt packages (Postgres 16 + pgvector from apt.postgresql.org)
# ---------------------------------------------------------------------------

say "3. apt packages"

export DEBIAN_FRONTEND=noninteractive

apt-get update -y

# python3.11 from deadsnakes on 22.04
if ! command -v python3.11 >/dev/null 2>&1; then
  step "installing python3.11 (deadsnakes)"
  apt-get install -y software-properties-common
  add-apt-repository -y ppa:deadsnakes/ppa
  apt-get update -y
fi

# Postgres 16 from apt.postgresql.org (Ubuntu 22.04 universe only has 14).
# pgvector for PG 16 is in the same repo as postgresql-16-pgvector.
if [ ! -f /etc/apt/sources.list.d/pgdg.list ]; then
  step "adding apt.postgresql.org repo for Postgres 16"
  apt-get install -y curl ca-certificates gnupg lsb-release
  install -d /usr/share/keyrings
  curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc \
    | gpg --dearmor -o /usr/share/keyrings/postgresql-archive-keyring.gpg
  # Кодовое имя дистрибутива — из системы, а НЕ хардкод: на noble (24.04)
  # репозиторий jammy тянет libicu70/libldap-2.5-0, которых на noble нет →
  # "postgresql-16 : Depends: libicu70 ... not installable". PGDG отдаёт свои
  # сборки под каждый LTS-codename (jammy, noble, ...), берём именно свой.
  PG_CODENAME="$(. /etc/os-release 2>/dev/null; echo "${VERSION_CODENAME:-}")"
  [ -n "$PG_CODENAME" ] || PG_CODENAME="$(lsb_release -cs 2>/dev/null || echo jammy)"
  note "PGDG codename: ${PG_CODENAME}-pgdg"
  echo "deb [signed-by=/usr/share/keyrings/postgresql-archive-keyring.gpg] https://apt.postgresql.org/pub/repos/apt ${PG_CODENAME}-pgdg main" \
    > /etc/apt/sources.list.d/pgdg.list
  apt-get update -y
fi

apt-get install -y --no-install-recommends \
  python3.11 python3.11-venv python3.11-dev \
  postgresql-16 postgresql-16-pgvector \
  git curl jq ca-certificates gettext-base build-essential libpq-dev

ok "apt install done"

# ---------------------------------------------------------------------------
# 4. Service user + directories
# ---------------------------------------------------------------------------

say "4. user + directories"

if ! id "$SERVICE_USER" >/dev/null 2>&1; then
  useradd --system --home-dir "$INSTALL_DIR" --shell /usr/sbin/nologin "$SERVICE_USER"
  ok "created system user $SERVICE_USER"
else
  note "user $SERVICE_USER already exists"
fi

mkdir -p \
  "$INSTALL_DIR" \
  "$INSTALL_DIR/services" \
  "$VAULT_ROOT" \
  "$INSTALL_DIR/migrations" \
  "$INSTALL_DIR/secrets" \
  "$INSTALL_DIR/.cache" \
  "$ETC_DIR" \
  "$LOG_DIR" \
  "$STATE_DIR" \
  "$STATE_DIR/fastembed"

chmod 700 "$INSTALL_DIR/secrets" "$ETC_DIR"

# ---------------------------------------------------------------------------
# 5. Sync repo into install dir
# ---------------------------------------------------------------------------

say "5. sync repo → $INSTALL_DIR"

# vault/, .cache/, .venv/, .env и secrets/ защищены от --delete — см. lib/sync-repo.sh.
sync_repo_to_install_dir "$REPO_ROOT" "$INSTALL_DIR" "$VAULT_ROOT"

chown -R "$SERVICE_USER":"$SERVICE_USER" "$INSTALL_DIR" "$LOG_DIR" "$STATE_DIR"

# ---------------------------------------------------------------------------
# 5b. Seed vault from vault-template + verify scope dirs (anti-false-green)
# ---------------------------------------------------------------------------

say "5b. vault seed + verify"

VAULT_TEMPLATE_DIR="$INSTALL_DIR/vault-template"
if [ -d "$VAULT_TEMPLATE_DIR" ]; then
  # Seed the live vault from the template WITHOUT clobbering existing notes
  # (idempotent: --ignore-existing / cp -n). On re-install this only fills in
  # any scope dirs that were removed.
  if command -v rsync >/dev/null 2>&1; then
    rsync -a --ignore-existing "$VAULT_TEMPLATE_DIR/" "$VAULT_ROOT/"
  else
    cp -an "$VAULT_TEMPLATE_DIR/." "$VAULT_ROOT/" 2>/dev/null || true
  fi
  # Папки, снятые миграцией 011, на уже работающем vault: заметки переезжают
  # в knowledge/ (тем же путём, что миграция пишет в базу), папки удаляются.
  if ! retire_vault_folders "$VAULT_ROOT" "$STATE_DIR/backups"; then
    warn "часть заметок из снятых папок vault осталась на месте (см. выше) — разберите вручную"
  fi
  chown -R "$SERVICE_USER":"$SERVICE_USER" "$VAULT_ROOT"
  ok "seeded vault from vault-template → $VAULT_ROOT"
else
  warn "vault-template dir missing at $VAULT_TEMPLATE_DIR — vault not seeded"
fi

# Hard verify: a broken/empty sync (wrong VAULT_ROOT, failed copy) must turn
# the install red here rather than surface later as "scope not allowed" writes.
EXPECTED_SCOPES=(knowledge decisions projects error-patterns inbox)
missing_scopes=()
for scope in "${EXPECTED_SCOPES[@]}"; do
  [ -d "$VAULT_ROOT/$scope" ] || missing_scopes+=("$scope")
done
if [ "${#missing_scopes[@]}" -ne 0 ]; then
  die "vault-sync verification FAILED: missing scope dirs under $VAULT_ROOT: ${missing_scopes[*]} — the vault-template copy did not land. Check $VAULT_TEMPLATE_DIR and VAULT_ROOT."
fi
ok "vault-sync verified: expected scope dirs present under $VAULT_ROOT"

# ---------------------------------------------------------------------------
# 6. Python venv + deps
# ---------------------------------------------------------------------------

say "6. python venv"

if [ ! -x "$INSTALL_DIR/.venv/bin/python" ]; then
  sudo -u "$SERVICE_USER" python3.11 -m venv "$INSTALL_DIR/.venv"
  ok "venv created"
else
  note "venv already exists"
fi

if [ -f "$INSTALL_DIR/requirements.txt" ]; then
  sudo -u "$SERVICE_USER" "$INSTALL_DIR/.venv/bin/pip" install --upgrade pip
  sudo -u "$SERVICE_USER" "$INSTALL_DIR/.venv/bin/pip" install -r "$INSTALL_DIR/requirements.txt"
  ok "pip install done"
else
  warn "$INSTALL_DIR/requirements.txt missing — skipping pip install"
fi

# ---------------------------------------------------------------------------
# 7. Postgres database + pgvector + password
# ---------------------------------------------------------------------------

say "7. postgres"

systemctl enable --now postgresql

# Create role if absent (idempotent)
if ! sudo -u postgres psql -tAc "SELECT 1 FROM pg_roles WHERE rolname='$PG_USER';" | grep -q 1; then
  sudo -u postgres createuser "$PG_USER"
  ok "created postgres role $PG_USER"
else
  note "role $PG_USER exists"
fi

# Generate a password if one isn't already provided (idempotent across re-runs
# by persisting the value into $ETC_DIR/secrets.env on first install).
if [ -z "$PG_PASSWORD" ] && [ -f "$ETC_DIR/secrets.env" ]; then
  # Reuse the password from a previous install if present.
  EXISTING_PW="$(grep -E '^PG_PASSWORD=' "$ETC_DIR/secrets.env" | head -1 | cut -d= -f2- || true)"
  if [ -n "$EXISTING_PW" ]; then
    PG_PASSWORD="$EXISTING_PW"
    ok "reusing PG_PASSWORD from $ETC_DIR/secrets.env"
  fi
fi
if [ -z "$PG_PASSWORD" ]; then
  PG_PASSWORD="$(openssl rand -hex 32)"
  ok "generated new PG_PASSWORD (will be written to $ETC_DIR/secrets.env)"
fi

# Always (re)apply the password to the postgres role to keep them in sync.
sudo -u postgres psql -v ON_ERROR_STOP=1 \
  -c "ALTER USER $PG_USER WITH PASSWORD '$PG_PASSWORD';" >/dev/null
ok "postgres role $PG_USER password set"

# Create DB if absent (idempotent)
if ! sudo -u postgres psql -tAc "SELECT 1 FROM pg_database WHERE datname='$PG_DATABASE';" | grep -q 1; then
  sudo -u postgres createdb -O "$PG_USER" "$PG_DATABASE"
  ok "created database $PG_DATABASE"
else
  note "database $PG_DATABASE exists"
fi

sudo -u postgres psql -d "$PG_DATABASE" -c "CREATE EXTENSION IF NOT EXISTS vector;" >/dev/null
ok "pgvector extension ready"

# ---------------------------------------------------------------------------
# 8. Write secrets.env BEFORE running migrations / issuing tokens
# ---------------------------------------------------------------------------

say "8. secrets.env"

# Single canonical EnvironmentFile consumed by all systemd units.
# Names MUST match what services/shared/config.py and the worker scripts read.
cat > "$ETC_DIR/secrets.env" <<EOF
# Generated by scripts/install.sh on $(date -u +%Y-%m-%dT%H:%M:%SZ).
# Re-running install.sh preserves existing values where safe.
PG_HOST=$PG_HOST
PG_PORT=$PG_PORT
PG_DATABASE=$PG_DATABASE
PG_USER=$PG_USER
PG_PASSWORD=$PG_PASSWORD
VAULT_ROOT=$VAULT_ROOT
LOG_DIR=$LOG_DIR
STATE_DIR=$STATE_DIR
FASTEMBED_CACHE_DIR=$STATE_DIR/fastembed
# Plain tracebacks instead of FastMCP's boxed Rich rendering: a client hitting
# a tool with a stale/invalid bearer token (e.g. a poller retrying every few
# seconds) turns every rejection into a ~30-line padded panel in syslog, since
# tool_manager.call_tool logs full exc_info on ANY tool exception regardless
# of type. Read before rsyslog's next weekly rotation, a few hours of retries
# is enough to add hundreds of MB. Must be set before the fastmcp package is
# imported (it reads this at import time), so it has to live in the process
# environment, not a runtime logging.basicConfig call.
FASTMCP_ENABLE_RICH_TRACEBACKS=false
EOF
chmod 600 "$ETC_DIR/secrets.env"
chown "$SERVICE_USER":"$SERVICE_USER" "$ETC_DIR/secrets.env"
ok "wrote $ETC_DIR/secrets.env (review and add provider API keys as needed)"

# Also write a private install-time .env so the issue-token script and other
# manual CLI tools can read PG_PASSWORD without sudo.
INSTALL_ENV="$INSTALL_DIR/.env"
cat > "$INSTALL_ENV" <<EOF
PG_HOST=$PG_HOST
PG_PORT=$PG_PORT
PG_DATABASE=$PG_DATABASE
PG_USER=$PG_USER
PG_PASSWORD=$PG_PASSWORD
VAULT_ROOT=$VAULT_ROOT
MCP_MEMORY_PORT=$MCP_MEMORY_PORT
MCP_MEMORY_ROUTER_PORT=$MCP_MEMORY_ROUTER_PORT
MCP_AGENT_ROUTER_PORT=$MCP_AGENT_ROUTER_PORT
MCP_TASK_PORT=$MCP_TASK_PORT
EOF
chmod 600 "$INSTALL_ENV"
chown "$SERVICE_USER":"$SERVICE_USER" "$INSTALL_ENV"

# ---------------------------------------------------------------------------
# 9. Run migrations
# ---------------------------------------------------------------------------

say "9. migrations"

if [ -d "$INSTALL_DIR/migrations" ] && [ -f "$INSTALL_DIR/scripts/migrate.sh" ]; then
  PG_DATABASE="$PG_DATABASE" bash "$INSTALL_DIR/scripts/migrate.sh"
else
  warn "migrations dir or migrate.sh missing — skipping"
fi

# ---------------------------------------------------------------------------
# 10. Generate admin agent token
# ---------------------------------------------------------------------------

say "10. admin token"

ADMIN_TOKEN_FILE="$INSTALL_DIR/secrets/admin.token"

if [ ! -s "$ADMIN_TOKEN_FILE" ]; then
  if [ -x "$INSTALL_DIR/.venv/bin/python" ] && [ -f "$INSTALL_DIR/scripts/issue-agent-token.py" ]; then
    # The redirect runs in this (root) shell; that's intentional since the
    # secrets dir is root-owned at this point. We chown to SERVICE_USER below.
    # Без sudo -E и без PG_* в окружении: скрипт сам читает $INSTALL_DIR/.env,
    # записанный шагом 8. -E на обычном sudo (22.04/24.04) оставлял HOME=/root,
    # а на sudo-rs (26.04) игнорируется — поведение различалось между версиями,
    # и на 24.04 из-за этого падал шаг 11 (см. комментарий там).
    # shellcheck disable=SC2024
    sudo -u "$SERVICE_USER" "$INSTALL_DIR/.venv/bin/python" \
      "$INSTALL_DIR/scripts/issue-agent-token.py" \
      --agent admin --scopes '*' \
      > "$ADMIN_TOKEN_FILE"
    chmod 600 "$ADMIN_TOKEN_FILE"
    chown "$SERVICE_USER":"$SERVICE_USER" "$ADMIN_TOKEN_FILE"
    if [ ! -s "$ADMIN_TOKEN_FILE" ]; then
      die "admin token generation produced an empty file ($ADMIN_TOKEN_FILE) — check above for errors"
    fi
    ok "admin token written to $ADMIN_TOKEN_FILE"
  else
    die "cannot issue admin token (venv or script missing)"
  fi
else
  note "admin token already exists at $ADMIN_TOKEN_FILE"
fi

# ---------------------------------------------------------------------------
# 11. Pre-download FastEmbed model (avoids first-request OOM under hardening)
# ---------------------------------------------------------------------------

say "11. FastEmbed model pre-download + embedding probe"

if [ -x "$INSTALL_DIR/.venv/bin/python" ]; then
  # Anti-false-green: a missing/broken embedding model silently degrades recall
  # to lexical-only and the rest of the install still looks green. Load the
  # model AND embed a probe string, asserting a non-empty vector, so a broken
  # embedding pipeline turns the install RED right here.
  # (We verify at the embedding layer rather than via a recall query in the
  # smoke test because the ingest-worker embeds asynchronously and may not have
  # caught up by the time the smoke test runs — a recall probe would be flaky.)
  # Модель, веса и префикс берём из services.shared.config, а не из
  # собственного дефолта: своя копия здесь однажды пережила переход на
  # mpnet и молча качала 2.1 ГБ e5-large при каждой установке.
  # FASTEMBED_MODEL/FASTEMBED_ONNX_FILE из окружения по-прежнему
  # уважаются. Прогреваем ровно те веса, что грузят сервисы: полные
  # вместо int8 сделали бы кэш бесполезным для первого запроса.
  #
  # Переменные — явно через env, НЕ через sudo -E. Обычный sudo с -E сохраняет
  # HOME=/root, и huggingface_hub под $SERVICE_USER лез за токеном в
  # /root/.cache/huggingface/token: Permission denied, модель не скачивалась,
  # установка падала здесь на чистой Ubuntu 24.04 (13.09.2026). На 26.04 это
  # не проявлялось только потому, что sudo-rs флаг -E игнорирует.
  FASTEMBED_ENV=(PYTHONPATH="$INSTALL_DIR" FASTEMBED_CACHE_DIR="$STATE_DIR/fastembed")
  [ -n "${FASTEMBED_MODEL:-}" ] && FASTEMBED_ENV+=(FASTEMBED_MODEL="$FASTEMBED_MODEL")
  [ -n "${FASTEMBED_ONNX_FILE:-}" ] && FASTEMBED_ENV+=(FASTEMBED_ONNX_FILE="$FASTEMBED_ONNX_FILE")
  if sudo -u "$SERVICE_USER" env "${FASTEMBED_ENV[@]}" \
       "$INSTALL_DIR/.venv/bin/python" - "$STATE_DIR/fastembed" <<'PY'
import os
import sys

from services.shared.config import (
    DEFAULT_FASTEMBED_MODEL,
    DEFAULT_FASTEMBED_ONNX_FILE,
    fastembed_uses_e5_prefix,
)
from services.shared.embed_model import load_text_embedding

cache_dir = sys.argv[1]
model_name = os.environ.get("FASTEMBED_MODEL", DEFAULT_FASTEMBED_MODEL)
onnx_file = os.environ.get("FASTEMBED_ONNX_FILE", DEFAULT_FASTEMBED_ONNX_FILE)

emb = load_text_embedding(model_name, onnx_file, cache_dir)
# Префикс нужен только e5-семейству; mpnet его понимать не обучался.
probe = "query: smoke probe" if fastembed_uses_e5_prefix(model_name) else "smoke probe"
vecs = list(emb.embed([probe]))
if not vecs or len(vecs[0]) == 0:
    raise SystemExit("embedding probe returned an empty vector")
print(f"fastembed model ready: {model_name} ({onnx_file}) dim={len(vecs[0])}")
PY
  then
    ok "fastembed model + embedding probe OK"
  elif [ "${SKIP_SMOKE_GATE:-0}" = "1" ]; then
    warn "fastembed pre-download/probe failed, но SKIP_SMOKE_GATE=1 — продолжаю (recall будет деградировать до lexical-only). Проверьте сеть/диск/$STATE_DIR/fastembed"
  else
    die "fastembed model pre-download/probe FAILED — embedding pipeline сломан, recall деградирует до lexical-only. Проверьте сеть/диск и $STATE_DIR/fastembed (SKIP_SMOKE_GATE=1 превратит это в предупреждение)"
  fi
else
  die "venv missing at $INSTALL_DIR/.venv — cannot verify the fastembed embedding pipeline (SKIP_SMOKE_GATE not honoured here: without a venv nothing can run)"
fi

# ---------------------------------------------------------------------------
# 12. Render + install systemd units
# ---------------------------------------------------------------------------

say "12. systemd units"

INSTALLED_UNITS=()
for tpl in "$INSTALL_DIR"/systemd/*.service.template; do
  [ -f "$tpl" ] || continue
  base="$(basename "$tpl" .service.template)"
  out="/etc/systemd/system/second_brain-${base}.service"
  sed \
    -e "s|{{INSTALL_DIR}}|$INSTALL_DIR|g" \
    -e "s|{{SERVICE_USER}}|$SERVICE_USER|g" \
    -e "s|{{ETC_DIR}}|$ETC_DIR|g" \
    -e "s|{{LOG_DIR}}|$LOG_DIR|g" \
    -e "s|{{STATE_DIR}}|$STATE_DIR|g" \
    "$tpl" > "$out"
  ok "installed $out"
  INSTALLED_UNITS+=("second_brain-${base}")
done

systemctl daemon-reload

# ---------------------------------------------------------------------------
# 13. Start services (memory-mcp, memory_router-mcp, agent_router-mcp, task-mcp, agent_router-worker, ingest-worker)
# ---------------------------------------------------------------------------

say "13. start services"

# enable --now поднимает только ОСТАНОВЛЕННЫЙ юнит: работающий процесс он не
# трогает. На повторной установке это значило, что в /opt/second_brain лежит
# новый код (шаг 5 его туда rsync-нул), а в памяти продолжает крутиться старый —
# и status ниже честно показывал «active», так что установка выглядела
# обновлённой, хотя ничего не обновила. Поэтому два шага: enable ставит
# автозапуск, restart подхватывает новый код (для остановленного юнита restart
# равносилен start).
# task-mcp в списке с 13.09.2026: шаг 12 его юнит ставил, но не включал, и доска
# задач, которую опрашивает поллер каждого агента, на свежей установке молчала —
# на живом хосте её когда-то включили руками.
systemctl enable \
  second_brain-memory-mcp \
  second_brain-memory_router-mcp \
  second_brain-agent_router-mcp \
  second_brain-task-mcp \
  second_brain-agent_router-worker \
  second_brain-ingest-worker

systemctl restart \
  second_brain-memory-mcp \
  second_brain-memory_router-mcp \
  second_brain-agent_router-mcp \
  second_brain-task-mcp \
  second_brain-agent_router-worker \
  second_brain-ingest-worker

sleep 3
systemctl --no-pager status \
  second_brain-memory-mcp \
  second_brain-memory_router-mcp \
  second_brain-agent_router-mcp \
  second_brain-task-mcp \
  second_brain-agent_router-worker \
  second_brain-ingest-worker || true

# ---------------------------------------------------------------------------
# 14. Smoke test
# ---------------------------------------------------------------------------

say "14. smoke test"

if [ -x "$INSTALL_DIR/scripts/smoke-test.sh" ]; then
  if MCP_MEMORY_PORT="$MCP_MEMORY_PORT" MCP_MEMORY_ROUTER_PORT="$MCP_MEMORY_ROUTER_PORT" \
     MCP_AGENT_ROUTER_PORT="$MCP_AGENT_ROUTER_PORT" MCP_TASK_PORT="$MCP_TASK_PORT" \
     bash "$INSTALL_DIR/scripts/smoke-test.sh"; then
    ok "smoke test passed — install verified"
  elif [ "${SKIP_SMOKE_GATE:-0}" = "1" ]; then
    warn "smoke test failed, но SKIP_SMOKE_GATE=1 — продолжаю. Проверьте journalctl -u second_brain-*"
  else
    die "smoke test FAILED — установка НЕ подтверждена. Проверьте: journalctl -u second_brain-* (SKIP_SMOKE_GATE=1 превратит это в предупреждение)"
  fi
elif [ "${SKIP_SMOKE_GATE:-0}" = "1" ]; then
  warn "smoke test script missing, SKIP_SMOKE_GATE=1 — продолжаю без подтверждения"
else
  die "smoke test script missing — не могу подтвердить установку (SKIP_SMOKE_GATE=1 чтобы пропустить)"
fi

# ---------------------------------------------------------------------------
# 15. Connect existing agents (agent-architecture installed first)
# ---------------------------------------------------------------------------

say "15. connect existing agents"

# Agents scaffolded BEFORE second_brain existed carry the CHANGE_ME bearer in
# agent.env AND .mcp.json — issue real tokens and patch both, so a sequential
# install of the two repos needs no manual token plumbing.
if [ "${SKIP_AGENT_CONNECT:-0}" = "1" ]; then
  note "SKIP_AGENT_CONNECT=1 — skipping agent auto-connect"
elif [ -x "$INSTALL_DIR/scripts/connect-agents.sh" ] || [ -f "$INSTALL_DIR/scripts/connect-agents.sh" ]; then
  SB_HOME="$INSTALL_DIR" SB_ETC="$ETC_DIR" SERVICE_USER="$SERVICE_USER" \
    bash "$INSTALL_DIR/scripts/connect-agents.sh" \
    || warn "agent auto-connect had failures — run scripts/connect-agents.sh manually"
else
  warn "connect-agents.sh missing — issue per-agent tokens manually (see Next steps)"
fi

# ---------------------------------------------------------------------------
# 15b. Token helper for the agent host (scoped sudo)
# ---------------------------------------------------------------------------

say "15b. agent token helper"

# Пользователь агента не может прочитать $INSTALL_DIR/.env (0600 second_brain),
# поэтому скилл create-agent не умел выдавать токен сам и оставлял CHANGE_ME.
# Ставим root-хелпер с проверкой аргументов и разрешаем звать только его.
TOKEN_HELPER_SRC="$INSTALL_DIR/scripts/labops-issue-agent-token.sh"
TOKEN_HELPER="/usr/local/sbin/labops-issue-agent-token"
TOKEN_HELPER_CONF="$ETC_DIR/token-helper.conf"
# Кому выдаём право — см. lib/agent-os-user.sh. Не нашли — пусто, ниже предупредим.
AGENT_OS_USER="$(resolve_agent_os_user "${AGENT_OS_USER:-}" "${SUDO_USER:-}" /etc/sudoers.d)" \
  || AGENT_OS_USER=""
TOKEN_RIGHT_GRANTED=0

if [ ! -f "$TOKEN_HELPER_SRC" ]; then
  warn "нет $TOKEN_HELPER_SRC — агентам придётся выдавать токены вручную"
else
  install -m 755 -o root -g root "$TOKEN_HELPER_SRC" "$TOKEN_HELPER"
  TOKEN_CONF_TMP="$(mktemp)"
  printf '# Автосоздано labops-second-brain/scripts/install.sh.\n' > "$TOKEN_CONF_TMP"
  printf '# Откуда %s берёт issue-agent-token.py. Меняет только root.\n' "$TOKEN_HELPER" >> "$TOKEN_CONF_TMP"
  printf 'INSTALL_DIR=%s\nSERVICE_USER=%s\n' "$INSTALL_DIR" "$SERVICE_USER" >> "$TOKEN_CONF_TMP"
  install -m 644 -o root -g root "$TOKEN_CONF_TMP" "$TOKEN_HELPER_CONF"
  rm -f "$TOKEN_CONF_TMP"
  ok "хелпер выдачи токенов: $TOKEN_HELPER"

  if [ -z "$AGENT_OS_USER" ] || [ "$AGENT_OS_USER" = "root" ] || ! id "$AGENT_OS_USER" >/dev/null 2>&1; then
    warn "пользователь агентов не определён (AGENT_OS_USER='$AGENT_OS_USER') — правило sudo не выдано"
  elif ! command -v visudo >/dev/null 2>&1; then
    warn "нет visudo — правило sudo для $AGENT_OS_USER не выдано"
  else
    SUDOERS_TOKEN_TMP="$(mktemp)"
    # Команда без аргументов: sudo разрешает любые, проверяет их сам хелпер.
    # Звёздочка в sudoers несовместима с sudo-rs (Ubuntu 26.04).
    {
      printf '# Автосоздано labops-second-brain/scripts/install.sh.\n'
      printf '# Разрешает %s выдавать Bearer-токены агентам только через хелпер.\n' "$AGENT_OS_USER"
      printf '%s ALL=(root) NOPASSWD: %s\n' "$AGENT_OS_USER" "$TOKEN_HELPER"
    } > "$SUDOERS_TOKEN_TMP"
    if visudo -cf "$SUDOERS_TOKEN_TMP" >/dev/null 2>&1; then
      install -m 440 -o root -g root "$SUDOERS_TOKEN_TMP" \
        "/etc/sudoers.d/labops-issue-agent-token-$AGENT_OS_USER"
      TOKEN_RIGHT_GRANTED=1
      ok "scoped sudo для $AGENT_OS_USER: только $TOKEN_HELPER"
    else
      warn "sudoers-файл для $AGENT_OS_USER не прошёл проверку — токены выдавайте вручную"
    fi
    rm -f "$SUDOERS_TOKEN_TMP"
  fi
fi

# ---------------------------------------------------------------------------
# 16. Done
# ---------------------------------------------------------------------------

say "16. done"

echo
ok "second_brain install complete."
cat <<EOF

Admin token (one-time print, also at $ADMIN_TOKEN_FILE mode 0600):

EOF

if [ -s "$ADMIN_TOKEN_FILE" ]; then
  cat "$ADMIN_TOKEN_FILE"
fi

cat <<EOF

Next steps:
  1. Verify services are listening:  ss -tlnp | grep -E '500[0-3]'
  2. Agent tokens: existing agents were auto-connected above (scripts/connect-agents.sh).
     Restart them to pick up tokens:  systemctl restart claude-agent-<name>
     For future/remote agents:        $INSTALL_DIR/.venv/bin/python $INSTALL_DIR/scripts/issue-agent-token.py --agent <name> --scopes 'decisions,knowledge,inbox,error-patterns,task-board,personal,projects,daily'
     From the agent's own user:       sudo -n $TOKEN_HELPER <name>   (create-agent uses this automatically)
  3. Point your local agents at:     http://<host>:$MCP_MEMORY_PORT/mcp (memory), :$MCP_MEMORY_ROUTER_PORT/mcp (memory_router), :$MCP_AGENT_ROUTER_PORT/mcp (agent_router), :$MCP_TASK_PORT/mcp (tasks)
  4. Set up the inbox-agent locally: bash $INSTALL_DIR/scripts/install-local.sh
  5. Review $ETC_DIR/secrets.env and add provider API keys you want available.

Logs:    journalctl -u second_brain-memory-mcp -f
Vault:   $VAULT_ROOT
Secrets: $INSTALL_DIR/secrets/ (mode 0600)

EOF

# Повторяем в самом конце: в середине вывода предупреждение терялось, и о
# пропущенном праве узнавали по новому агенту без общей памяти.
if [ "$TOKEN_RIGHT_GRANTED" -ne 1 ]; then
  warn "новые агенты будут создаваться БЕЗ общей памяти: их пользователю не выдано право на токены"
  warn "исправить (от root): AGENT_OS_USER=<пользователь агентов> bash scripts/install.sh"
fi
