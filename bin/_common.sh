#!/bin/bash
# Shared helpers for the Offline Manual scripts. Sourced, not executed.

PLUGIN_ID="io.github.minimo-io.offline-manual"
PLUGIN_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"

# Defence in depth: this plugin is per-user software. Refuse to run as root
# so downloaded/state files are never written as root and user-writable
# code is never executed with elevated privileges.
if [[ ${EUID:-$(id -u)} -eq 0 && -z ${OMARCHY_OFFLINE_MANUAL_ALLOW_ROOT:-} ]]; then
  echo "offline-manual: refusing to run as root (per-user plugin; run as yourself)" >&2
  exit 1
fi

state_root() {
  printf '%s' "${OMARCHY_OFFLINE_MANUAL_STATE_ROOT:-${XDG_DATA_HOME:-$HOME/.local/share}/$PLUGIN_ID}"
}

# Only the exact value "1" enables a NO_* switch (0/empty/other = off).
env_is_1() {
  [[ ${1:-} == "1" ]]
}

current_language() {
  local lang=""
  if [[ -n ${OMARCHY_OFFLINE_MANUAL_LANG:-} ]]; then
    lang="$OMARCHY_OFFLINE_MANUAL_LANG"
  elif command -v omarchy-language >/dev/null 2>&1; then
    lang="$(OMARCHY_PATH="${OMARCHY_PATH:-/usr/share/omarchy}" omarchy-language 2>/dev/null || true)"
  fi
  # Keep only sane language codes (en, pt-BR, zh-CN, ...).
  if [[ $lang =~ ^[A-Za-z][A-Za-z-]*$ ]]; then
    printf '%s' "$lang"
  else
    printf 'en'
  fi
}

# A language code is valid when it exists in Omarchy's locale list (when that
# file is available), else when it merely looks like a code. Prevents fake
# copies under bogus prefixes (e.g. --lang zz silently mirroring English).
validate_lang_code() {
  local code="$1" locales="${OMARCHY_PATH:-/usr/share/omarchy}/default/i18n/locales.json"
  [[ $code =~ ^[A-Za-z][A-Za-z-]*$ ]] || return 1
  if [[ -f $locales ]] && command -v jq >/dev/null 2>&1; then
    jq -e --arg c "$code" 'has($c)' "$locales" >/dev/null 2>&1
    return $?
  fi
  return 0
}

site_for_language() {
  local lang="$1" locales="${OMARCHY_PATH:-/usr/share/omarchy}/default/i18n/locales.json" site=""
  if [[ -f $locales ]] && command -v jq >/dev/null 2>&1; then
    site="$(jq -r --arg code "$lang" '.[$code].site // empty' "$locales" 2>/dev/null || true)"
  fi
  site="${site%/}/"
  # Only plain HTTPS origins are trusted: no http, userinfo, non-443 ports,
  # or other schemes (fall back to the canonical English site instead).
  if [[ ! $site =~ ^https://([A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?\.)+[A-Za-z]{2,}(:443)?/$ ]]; then
    site="https://omarchy.org/"
  fi
  printf '%s' "$site"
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

# (Re)build the combined served root: one symlink per downloaded language,
# a generated index, and placeholder pages for languages not yet downloaded
# (so the manual's language picker always lands somewhere local). Called by
# both manual-launch and manual-update (after a successful download), so a
# terminal-only update is reflected in the picker without a relaunch.
refresh_served_root() {
  local root_dir="$1"
  local served="$root_dir/served"
  local locales="${OMARCHY_PATH:-/usr/share/omarchy}/default/i18n/locales.json"
  mkdir -p "$served"

  # Drop stale language links (e.g. a language copy that was deleted).
  local link
  for link in "$served"/*; do
    [[ -L $link ]] || continue
    [[ -e $link ]] || rm -f "$link"
  done

  local dir code
  for dir in "$root_dir"/*/; do
    [[ -d $dir ]] || continue
    code="$(basename "$dir")"
    [[ $code == "served" ]] && continue
    if [[ -f $dir/current/manual/index.html ]]; then
      if [[ -d $served/$code && ! -L $served/$code ]]; then
        rm -rf "$served/$code"  # placeholder -> real copy
      fi
      ln -sfn "../$code/current" "$served/$code"
    fi
  done

  if [[ -f $locales ]] && command -v jq >/dev/null 2>&1; then
    local list_items="" name esc_name
    while IFS=$'\t' read -r code name; do
      [[ $code =~ ^[A-Za-z][A-Za-z-]*$ ]] || continue
      esc_name=${name//&/\&amp;}
      esc_name=${esc_name//</\&lt;}
      esc_name=${esc_name//>/\&gt;}
      if [[ -L $served/$code && -f $served/$code/manual/index.html ]]; then
        list_items+="    <li><a href=\"/$code/manual/\">$esc_name</a> — downloaded</li>"
      else
        if [[ ! -L $served/$code ]]; then
          mkdir -p "$served/$code/manual"
          cat >"$served/$code/manual/index.html" <<EOF
<!DOCTYPE html><html lang="$code"><head><meta charset="utf-8">
<title>$esc_name — Omarchy Manual</title></head>
<body style="font-family:monospace;background:#16161e;color:#c0caf5;padding:2rem">
<h1>$esc_name ($code)</h1>
<p>This language of the manual is not downloaded yet.</p>
<p>While online, run:<br><code>$PLUGIN_DIR/bin/manual-update --lang $code</code></p>
<p><a href="/" style="color:#9ece6a">Back to language list</a></p>
</body></html>
EOF
        fi
        list_items+="    <li>$esc_name — not downloaded (run: manual-update --lang $code)</li>"
      fi
      list_items+=$'\n'
    done < <(jq -r 'to_entries[] | [.key, .value.name] | @tsv' "$locales" 2>/dev/null)

    cat >"$served/index.html" <<EOF
<!DOCTYPE html><html lang="en"><head><meta charset="utf-8">
<title>Omarchy Manual — Offline</title></head>
<body style="font-family:monospace;background:#16161e;color:#c0caf5;padding:2rem">
<h1>Omarchy Manual (offline)</h1>
<ul>
$list_items</ul>
</body></html>
EOF
  fi
}
