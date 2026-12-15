#!/bin/bash
# User-scoped setup: add an `omarchy-offline-manual` command and an
# app-menu entry that open the locally downloaded manual.
#
# This installer is deliberately boring: no privileges, no writes outside
# your own ~/.local directory, and it never touches Omarchy's own files
# (the stock `omarchy launch manual` command is left exactly as shipped).
#
# Run it from the installed plugin folder:
#   ~/.config/omarchy/plugins/io.github.minimo-io.offline-manual/install.sh
#
# Undo with ./uninstall.sh.

set -euo pipefail

if [[ ${EUID:-$(id -u)} -eq 0 && -z ${OMARCHY_OFFLINE_MANUAL_ALLOW_ROOT:-} ]]; then
  echo "install.sh: refusing to run as root (per-user plugin; run as yourself)" >&2
  exit 1
fi

PLUGIN_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_ID="io.github.minimo-io.offline-manual"

if [[ $(basename -- "$PLUGIN_DIR") != "$PLUGIN_ID" && -z ${OMARCHY_OFFLINE_MANUAL_ALLOW_DEV_CHECKOUT:-} ]]; then
  echo "install.sh: run this from the installed plugin folder" >&2
  echo "  ~/.config/omarchy/plugins/$PLUGIN_ID/install.sh" >&2
  exit 1
fi

BIN_DIR="${OMARCHY_OFFLINE_MANUAL_BIN_DIR:-$HOME/.local/bin}"
APPS_DIR="${OMARCHY_OFFLINE_MANUAL_APPS_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/applications}"
STATE_ROOT="${OMARCHY_OFFLINE_MANUAL_STATE_ROOT:-${XDG_DATA_HOME:-$HOME/.local/share}/$PLUGIN_ID}"
LEGACY_HOOK="${OMARCHY_OFFLINE_MANUAL_LEGACY_HOOK:-${XDG_CONFIG_HOME:-$HOME/.config}/omarchy/hooks/post-update.d/offline-manual.hook}"
LEGACY_DEST="${OMARCHY_OFFLINE_MANUAL_LEGACY_DEST:-/usr/share/omarchy/bin/omarchy-launch-manual}"
LEGACY_STORE="$STATE_ROOT/omarchy-launch-manual.delegate"
WRAPPER="$BIN_DIR/omarchy-offline-manual"
DESKTOP_FILE="$APPS_DIR/$PLUGIN_ID.desktop"

# --- Legacy migration guard -------------------------------------------------
# Versions ≤ 1.0.0 installed a system-wide delegate + post-update hook.
# Remove the user-owned leftovers (hook first, so nothing can reinstall
# anything), then refuse to proceed while the delegate is still present:
# a system file must be restored by its owner, following the README's
# "Migrating from versions ≤ 1.0.0" instructions.
LEGACY_MARKER=0
if [[ -f $LEGACY_DEST ]] && grep -q "Installed by $PLUGIN_ID" "$LEGACY_DEST" 2>/dev/null; then
  LEGACY_MARKER=1
fi
if [[ -e $LEGACY_HOOK || -e $LEGACY_STORE ]]; then
  rm -f "$LEGACY_HOOK" "$LEGACY_STORE"
  echo "Removed legacy offline-manual hook/delegate store."
fi
if (( LEGACY_MARKER )); then
  echo "install.sh: a legacy system-wide delegate is still installed at" >&2
  echo "  $LEGACY_DEST" >&2
  echo "Restore the stock launcher first (see 'Migrating from versions ≤ 1.0.0'" >&2
  echo "in README.md), then run install.sh again." >&2
  exit 1
fi

# --- Atomic file writer (mktemp in the target dir + rename) -----------------
write_file() {
  local path="$1" mode="$2" tmp
  tmp="$(mktemp "$(dirname -- "$path")/.offline-manual-tmp.XXXXXX")"
  cat >"$tmp"
  chmod "$mode" "$tmp"
  mv -f "$tmp" "$path"
}

desktop_quote() {
  local value="$1"
  value=${value//\\/\\\\}
  value=${value//\"/\\\"}
  printf '"%s"' "$value"
}

mkdir -p "$BIN_DIR" "$APPS_DIR"

LAUNCHER_PATH="$PLUGIN_DIR/bin/manual-launch"
write_file "$WRAPPER" 0755 <<EOF
#!/bin/bash
# Offline Manual command (user-scoped wrapper; delete with uninstall.sh).
exec $(printf '%q' "$LAUNCHER_PATH") "\$@"
EOF

if [[ -f /usr/share/omarchy/icon.png ]]; then
  ICON="/usr/share/omarchy/icon.png"
else
  ICON="text-x-generic"
fi

write_file "$DESKTOP_FILE" 0644 <<EOF
[Desktop Entry]
Type=Application
Name=Offline Manual
Comment=Open the locally downloaded Omarchy manual (works offline)
Exec=$(desktop_quote "$WRAPPER")
Icon=$ICON
Terminal=false
Categories=Utility;Documentation;
EOF

echo "Installed:"
echo "  $WRAPPER"
echo "  $DESKTOP_FILE"
echo
echo "Open the offline manual with the bar widget, the app-menu entry, or:"
echo "  omarchy-offline-manual              (add ~/.local/bin to PATH if needed)"
echo "  omarchy-offline-manual --lang es-MX # any other downloaded language"
echo "(The stock 'omarchy launch manual' command is intentionally unchanged.)"
