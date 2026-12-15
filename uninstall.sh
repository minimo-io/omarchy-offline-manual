#!/bin/bash
# Undo install.sh (user-scoped): remove the wrapper command and app-menu
# entry. Downloaded manual data is kept unless --purge.
#
#   ./uninstall.sh           Remove wiring, keep downloaded copies.
#   ./uninstall.sh --purge   Also stop the local server and delete all data.
#
# Machines upgraded from versions ≤ 1.0.0 may still have a legacy
# system-wide delegate: this script removes the legacy hook and delegate
# store, and restores the stock launcher when it can write it directly.
# Otherwise it prints where the manual restore steps are (README:
# "Migrating from versions ≤ 1.0.0") and exits non-zero.
# Run this BEFORE `omarchy plugin remove io.github.minimo-io.offline-manual`.

set -euo pipefail

if [[ ${EUID:-$(id -u)} -eq 0 && -z ${OMARCHY_OFFLINE_MANUAL_ALLOW_ROOT:-} ]]; then
  echo "uninstall.sh: refusing to run as root (per-user plugin; run as yourself)" >&2
  exit 1
fi

PLUGIN_ID="io.github.minimo-io.offline-manual"
BIN_DIR="${OMARCHY_OFFLINE_MANUAL_BIN_DIR:-$HOME/.local/bin}"
APPS_DIR="${OMARCHY_OFFLINE_MANUAL_APPS_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/applications}"
STATE_ROOT="${OMARCHY_OFFLINE_MANUAL_STATE_ROOT:-${XDG_DATA_HOME:-$HOME/.local/share}/$PLUGIN_ID}"
LEGACY_HOOK="${OMARCHY_OFFLINE_MANUAL_LEGACY_HOOK:-${XDG_CONFIG_HOME:-$HOME/.config}/omarchy/hooks/post-update.d/offline-manual.hook}"
LEGACY_DEST="${OMARCHY_OFFLINE_MANUAL_LEGACY_DEST:-/usr/share/omarchy/bin/omarchy-launch-manual}"
LEGACY_STORE="$STATE_ROOT/omarchy-launch-manual.delegate"

PURGE=0
for arg in "$@"; do
  case "$arg" in
    --purge) PURGE=1 ;;
    *) echo "uninstall.sh: unknown argument: $arg (usage: uninstall.sh [--purge])" >&2; exit 2 ;;
  esac
done

INCOMPLETE=0

# Legacy hook and delegate store first, so nothing can reinstall anything.
rm -f "$LEGACY_HOOK" "$LEGACY_STORE"

# Remove user-scoped wiring.
rm -f "$BIN_DIR/omarchy-offline-manual" "$APPS_DIR/$PLUGIN_ID.desktop"

# Restore the stock system launcher if a legacy delegate is still present.
if [[ -f $LEGACY_DEST ]] && grep -q "Installed by $PLUGIN_ID" "$LEGACY_DEST" 2>/dev/null; then
  if [[ -w $(dirname -- "$LEGACY_DEST") ]]; then
    TMP="$(mktemp "$(dirname -- "$LEGACY_DEST")/.offline-manual-tmp.XXXXXX")"
    cat >"$TMP" <<'EOF'
#!/bin/bash

# omarchy:summary=Open the Omarchy manual in the current language

# Each language's manual lives on that language's own site (locales.json).
site=$(jq -r --arg code "$(omarchy-language)" '.[$code].site // empty' "$OMARCHY_PATH/default/i18n/locales.json")
exec omarchy-launch-webapp "${site:-https://omarchy.org/}manual/"
EOF
    chmod 0755 "$TMP"
    mv -f "$TMP" "$LEGACY_DEST"
    echo "Restored the stock system launcher: $LEGACY_DEST"
  else
    echo "A legacy system delegate is still installed at: $LEGACY_DEST" >&2
    echo "Restore it following 'Migrating from versions ≤ 1.0.0' in README.md," >&2
    echo "then this uninstall is complete." >&2
    INCOMPLETE=1
  fi
fi

if (( PURGE )); then
  # Stop the local server (current root-level and legacy per-language
  # pidfiles), verifying each PID really is our http.server first.
  for pid_file in "$STATE_ROOT"/server-*.pid "$STATE_ROOT"/*/server-*.pid; do
    [[ -f $pid_file ]] || continue
    pid="$(cat "$pid_file" 2>/dev/null || true)"
    if [[ $pid =~ ^[0-9]+$ ]] && [[ -r /proc/$pid/cmdline ]] &&
      tr '\0' ' ' <"/proc/$pid/cmdline" | grep -q "http.server"; then
      kill "$pid" 2>/dev/null || true
    fi
  done
  rm -rf "$STATE_ROOT"
  echo "Removed downloaded manual data: $STATE_ROOT"
fi

if (( INCOMPLETE )); then
  exit 1
fi

echo "Removed user-scoped offline-manual wiring."
echo "Now safe to run: omarchy plugin remove $PLUGIN_ID"
