#!/usr/bin/env bash
# Определяет, под каким пользователем живут агенты: ему install.sh выдаёт право
# звать labops-issue-agent-token.
#
# Раньше брали только AGENT_OS_USER или SUDO_USER. При установке прямо из-под
# root оба пусты, право молча не выдавалось, и каждый новый агент поднимался с
# CHANGE_ME вместо токена.
#
# Ищем по файлам, которые пишет root (установщик agent-architecture), а не по
# ~/.claude-lab: такую папку любой пользователь создал бы сам и получил бы право.

# shellcheck shell=bash

AGENT_SUDOERS_PREFIX="labops-agent-systemd-"

# swarm_os_users <каталог sudoers.d> — пользователи роя, по одному на строку.
swarm_os_users() {
  local file user
  for file in "$1/$AGENT_SUDOERS_PREFIX"*; do
    [ -f "$file" ] || continue
    user="${file##*/"$AGENT_SUDOERS_PREFIX"}"
    [ "$user" != "root" ] && id "$user" >/dev/null 2>&1 || continue
    printf '%s\n' "$user"
  done
}

# resolve_agent_os_user <AGENT_OS_USER> <SUDO_USER> <каталог sudoers.d>
# Печатает пользователя; код 1 — не найден или найдено несколько.
# Порядок: явно заданный → запустивший sudo, если он из роя или рой ещё не
# ставился → единственный пользователь роя.
resolve_agent_os_user() {
  local explicit="$1" invoker="$2" users
  if [ -n "$explicit" ]; then
    printf '%s\n' "$explicit"
    return 0
  fi
  users="$(swarm_os_users "$3")"
  if [ -n "$invoker" ] && [ "$invoker" != "root" ]; then
    if [ -z "$users" ] || printf '%s\n' "$users" | grep -qxF -- "$invoker"; then
      printf '%s\n' "$invoker"
      return 0
    fi
  fi
  [ -n "$users" ] && [ "$(printf '%s\n' "$users" | wc -l)" -eq 1 ] || return 1
  printf '%s\n' "$users"
}
