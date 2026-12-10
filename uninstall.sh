#!/bin/bash
# Undo install.sh: remove the post-update hook and restore the stock
# Omarchy manual launcher. Downloaded manual data is kept unless --purge.
#
#   ./uninstall.sh           Restore stock online behaviour, keep the copy.
#   ./uninstall.sh --purge   Also delete the downloaded manual and state.
#
# Run this BEFORE `omarchy plugin remove io.github.minimo-io.offline-manual`.

set -euo pipefail

PLUGIN_ID="io.github.minimo-io.offline-manual"
DEST="${OMARCHY_OFFLINE_MANUAL_SYSTEM_LAUNCHER:-/usr/share/omarchy/bin/omarchy-launch-manual}"
HOOK="${OMARCHY_OFFLINE_MANUAL_HOOK:-$HOME/.config/omarchy/hooks/post-update.d/offline-manual.hook}"
STATE_ROOT="${XDG_DATA_HOME:-$HOME/.local/share}/$PLUGIN_ID"

PURGE=0
[[ ${1:-} == "--purge" ]] && PURGE=1

install_file() {
  local src="$1" dst="$2"
  if [[ -w $(dirname -- "$dst") ]]; then
    install -m 0755 "$src" "$dst"
  else
    sudo install -m 0755 "$src" "$dst"
  fi
}

rm -f "$HOOK"

TMP="$(mktemp)"
trap 'rm -f "$TMP"' EXIT
cat >"$TMP" <<'EOF'
#!/bin/bash

# omarchy:summary=Open the Omarchy manual in the current language

# Each language's manual lives on that language's own site (locales.json).
site=$(jq -r --arg code "$(omarchy-language)" '.[$code].site // empty' "$OMARCHY_PATH/default/i18n/locales.json")
exec omarchy-launch-webapp "${site:-https://omarchy.org/}manual/"
EOF
install_file "$TMP" "$DEST"

if (( PURGE )); then
  for pid_file in "$STATE_ROOT"/*/server-*.pid; do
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

echo "Restored the stock manual launcher: $DEST"
echo "Now safe to run: omarchy plugin remove $PLUGIN_ID"
