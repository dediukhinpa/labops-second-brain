#!/usr/bin/env bash
# Тест resolve_agent_os_user: кому установщик выдаёт право на выдачу токенов.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=agent-os-user.sh
. "$HERE/agent-os-user.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $1"; exit 1; }

# Системные учётки есть на любой Ubuntu; сам тест прав не требует.
AGENT_A="daemon"; AGENT_B="nobody"
EMPTY="$TMP/empty"; ONE="$TMP/one"; TWO="$TMP/two"; STALE="$TMP/stale"
mkdir -p "$EMPTY" "$ONE" "$TWO" "$STALE"
touch "$ONE/labops-agent-systemd-$AGENT_A" "$ONE/README"
touch "$TWO/labops-agent-systemd-$AGENT_A" "$TWO/labops-agent-systemd-$AGENT_B"
touch "$STALE/labops-agent-systemd-no-such-user-x" "$STALE/labops-agent-systemd-root"

# check <что> <ожидание или -> <explicit> <invoker> <каталог>
check() {
  local got
  got="$(resolve_agent_os_user "$3" "$4" "$5")" || got="-"
  [ "$got" = "$2" ] || fail "$1: ожидали «$2», получили «$got»"
}

check "запуск из-под root, рой один"           "$AGENT_A" ""         ""         "$ONE"
check "sudo от root"                           "$AGENT_A" ""         "root"     "$ONE"
check "явный пользователь важнее найденного"   "$AGENT_B" "$AGENT_B" ""         "$ONE"
check "sudo от админа, агенты под другим"      "$AGENT_A" ""         "$AGENT_B" "$ONE"
check "роя ещё нет, запуск через sudo"         "$AGENT_B" ""         "$AGENT_B" "$EMPTY"
check "роёв два, запустил один из них"         "$AGENT_B" ""         "$AGENT_B" "$TWO"
check "роёв два, запуск из-под root"           "-"        ""         ""         "$TWO"
check "роя нет, запуск из-под root"            "-"        ""         ""         "$EMPTY"
check "удалённый пользователь и root не в счёт" "-"       ""         ""         "$STALE"

echo "OK: agent-os-user.sh — 9 проверок пройдено"
