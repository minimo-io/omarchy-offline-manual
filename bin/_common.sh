#!/bin/bash
# Shared helpers for the Offline Manual scripts. Sourced, not executed.

PLUGIN_ID="io.github.minimo-io.offline-manual"
PLUGIN_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"

state_root() {
  printf '%s' "${OMARCHY_OFFLINE_MANUAL_STATE_ROOT:-${XDG_DATA_HOME:-$HOME/.local/share}/$PLUGIN_ID}"
}

current_language() {
  local lang=""
  if [[ -n ${OMARCHY_OFFLINE_MANUAL_LANG:-} ]]; then
    lang="$OMARCHY_OFFLINE_MANUAL_LANG"
  elif command -v omarchy-language >/dev/null 2>&1; then
    lang="$(omarchy-language 2>/dev/null || true)"
  fi
  # Keep only sane language codes (en, pt-BR, zh-CN, ...).
  if [[ $lang =~ ^[A-Za-z][A-Za-z-]*$ ]]; then
    printf '%s' "$lang"
  else
    printf 'en'
  fi
}

site_for_language() {
  local lang="$1" locales="${OMARCHY_PATH:-/usr/share/omarchy}/default/i18n/locales.json" site=""
  if [[ -f $locales ]] && command -v jq >/dev/null 2>&1; then
    site="$(jq -r --arg code "$lang" '.[$code].site // empty' "$locales" 2>/dev/null || true)"
  fi
  printf '%s' "${site:-https://omarchy.org/}"
}

state_dir() {
  printf '%s/%s' "$(state_root)" "$(current_language)"
}

current_version_dir() {
  local state="$1"
  if [[ -e $state/current ]]; then
    readlink -f "$state/current" 2>/dev/null || printf '%s' "$state/current"
  fi
}

notify() {
  local title="$1" body="$2" urgency="${3:-normal}"
  if command -v omarchy-notification-send >/dev/null 2>&1; then
    omarchy-notification-send -u "$urgency" "$title" "$body" >/dev/null 2>&1 || true
  elif command -v notify-send >/dev/null 2>&1; then
    notify-send -u "$urgency" "$title" "$body" >/dev/null 2>&1 || true
  fi
}
