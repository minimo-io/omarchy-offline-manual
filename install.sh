#!/bin/bash
# One-time install: make the existing `omarchy launch manual` command open
# the latest offline copy instead of the website.
#
# What it does:
#   1. Installs a tiny delegate as /usr/share/omarchy/bin/omarchy-launch-manual
#      (needs sudo). The delegate calls this plugin's bin/manual-launch and
#      falls back to the stock online manual if the plugin is removed.
#   2. Installs a post-update hook that puts the delegate back after an
#      Omarchy update overwrites it, and refreshes the offline copy.
#
# Run it from the installed plugin folder:
#   ~/.config/omarchy/plugins/io.github.minimo-io.offline-manual/install.sh
#
# Undo with ./uninstall.sh. Test overrides (used by the plugin's own tests):
#   OMARCHY_OFFLINE_MANUAL_SYSTEM_LAUNCHER, OMARCHY_OFFLINE_MANUAL_HOOK

set -euo pipefail

PLUGIN_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_ID="io.github.minimo-io.offline-manual"
DEST="${OMARCHY_OFFLINE_MANUAL_SYSTEM_LAUNCHER:-/usr/share/omarchy/bin/omarchy-launch-manual}"
HOOK="${OMARCHY_OFFLINE_MANUAL_HOOK:-$HOME/.config/omarchy/hooks/post-update.d/offline-manual.hook}"
STATE_ROOT="${XDG_DATA_HOME:-$HOME/.local/share}/$PLUGIN_ID"
DELEGATE_STORE="$STATE_ROOT/omarchy-launch-manual.delegate"

install_file() {
  local src="$1" dst="$2"
  if [[ -w $(dirname -- "$dst") ]]; then
    install -m 0755 "$src" "$dst"
  else
    sudo install -m 0755 "$src" "$dst"
  fi
}

mkdir -p "$STATE_ROOT" "$(dirname -- "$HOOK")"

# --- The delegate installed as the system launcher -------------------------
LAUNCHER_PATH="$PLUGIN_DIR/bin/manual-launch"
cat >"$DELEGATE_STORE" <<EOF
#!/bin/bash

# omarchy:summary=Open the Omarchy manual in the current language
# Installed by $PLUGIN_ID: prefer the offline manual, fall back online.

MANUAL_LAUNCH=$(printf '%q' "$LAUNCHER_PATH")
if [[ -x \$MANUAL_LAUNCH ]]; then
  exec "\$MANUAL_LAUNCH" "\$@"
fi

# Stock Omarchy behaviour (plugin missing): open the manual website.
site=\$(jq -r --arg code "\$(omarchy-language)" '.\[\$code].site // empty' "\$OMARCHY_PATH/default/i18n/locales.json")
exec omarchy-launch-webapp "\${site:-https://omarchy.org/}manual/"
EOF
chmod 0755 "$DELEGATE_STORE"
install_file "$DELEGATE_STORE" "$DEST"

# --- Post-update hook: restore the delegate + refresh the copy -------------
cat >"$HOOK" <<EOF
#!/bin/bash
# Installed by $PLUGIN_ID: restore the offline-manual launcher after an
# Omarchy update, then refresh the downloaded manual in the background.

DELEGATE=$(printf '%q' "$DELEGATE_STORE")
DEST=$(printf '%q' "$DEST")
PLUGIN_DIR=$(printf '%q' "$PLUGIN_DIR")

if [[ -f \$DELEGATE ]]; then
  if [[ -w \$(dirname -- "\$DEST") ]]; then
    install -m 0755 "\$DELEGATE" "\$DEST" 2>/dev/null || true
  elif ! sudo -n install -m 0755 "\$DELEGATE" "\$DEST" 2>/dev/null; then
    if command -v omarchy-notification-send >/dev/null 2>&1; then
      omarchy-notification-send "Offline Manual" "Run \$PLUGIN_DIR/install.sh once to restore the offline manual command." >/dev/null 2>&1 || true
    fi
  fi
fi

if [[ -x \$PLUGIN_DIR/bin/manual-update ]]; then
  mkdir -p "\${XDG_DATA_HOME:-\$HOME/.local/share}/$PLUGIN_ID"
  nohup "\$PLUGIN_DIR/bin/manual-update" --if-changed >>"\${XDG_DATA_HOME:-\$HOME/.local/share}/$PLUGIN_ID/post-update.log" 2>&1 &
fi
EOF
chmod 0755 "$HOOK"

echo "Installed the offline-manual delegate as: $DEST"
echo "Installed the post-update hook as:        $HOOK"
echo
echo "Try it:  omarchy launch manual"
echo "(First launch downloads the manual while online; after that it works offline.)"
