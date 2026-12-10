#!/bin/bash
# Smoke tests: syntax, manifest, mirror link rewriting, and the
# install -> simulated-update -> hook-restore cycle against temp paths.
# Run from anywhere: bash tests/smoke.sh

set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

echo "== bash syntax"
for f in install.sh uninstall.sh bin/manual-launch bin/manual-update bin/manual-status bin/_common.sh; do
  bash -n "$f"
done

echo "== python syntax + link rewriting"
python3 -m py_compile bin/_mirror.py
python3 - <<'PY'
import importlib.util
spec = importlib.util.spec_from_file_location("mirror", "bin/_mirror.py")
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
assert m.is_allowed("/manual/foo/")
assert m.is_allowed("/brand/omarchy-logo.svg")
assert not m.is_allowed("/news/")
assert m.served_file_rel("/manual/foo/") == "manual/foo/index.html"
assert m.served_file_rel("/_astro/x.js") == "_astro/x.js"
assert m.link_target_rel("/manual/bar/", "manual/foo/index.html", "omarchy.org", None, "en") == "/en/manual/bar/"
assert m.link_target_rel("/manual/bar/", "manual/index.html", "omarchy.org", None, "en") == "/en/manual/bar/"
assert m.link_target_rel("/_astro/x.js", "manual/foo/index.html", "omarchy.org", None, "en") == "/en/_astro/x.js"
assert m.link_target_rel("https://example.com/manual/", "manual/index.html", "omarchy.org") is None
meta = m.extract_links('<meta property="og:image" content="https://omarchy.org/brand/social/x.png">', "https://omarchy.org/manual/", "omarchy.org")
assert "https://omarchy.org/brand/social/x.png" in meta, meta
islands = m.extract_links('<astro-island component-url="/_astro/SiteHeader.abc.js">', "https://omarchy.org/manual/", "omarchy.org")
assert "https://omarchy.org/_astro/SiteHeader.abc.js" in islands, islands
imports = m.extract_links('import("./client.def.js")', "https://omarchy.org/_astro/ManualIsland.ghi.js", "omarchy.org")
assert "https://omarchy.org/_astro/client.def.js" in imports, imports
assert m.find_template_dirs('`/assets/images/theme-previews/${e}.webp`') == {("/assets/images/theme-previews/", ".webp")}
assert m.find_slugs('{id:`tokyo-night`,name:`Tokyo Night`} slug:"rose-pine"') == {"tokyo-night", "rose-pine"}
cross = m.link_target_rel("https://omarchy.dk/manual/", "manual/index.html", "omarchy.org", {"omarchy.dk": "da"}, "en")
assert cross == "/da/manual/", cross
import tempfile
from pathlib import Path
with tempfile.TemporaryDirectory() as td:
    js = Path(td) / "x.js"
    js.write_text("const a=`/assets/images/theme-previews/${e}.webp`; const b=\"/brand/omarchy-wordmark.svg\"; const c=\"https://omarchy.dk/manual/\"; const d=\"mask-image:url(/brand/omarchy-wordmark.svg)\";")
    m.rewrite_file(js, "_astro/x.js", "omarchy.org", {"omarchy.dk": "da"}, "en")
    out = js.read_text()
    assert "/en/assets/images/theme-previews/${e}.webp" in out, out
    assert "/en/brand/omarchy-wordmark.svg" in out, out
    assert "url(/en/brand/omarchy-wordmark.svg)" in out, out
    assert "/da/manual/" in out, out
print("link rewriting OK")
PY

echo "== manifest"
jq -e '.schemaVersion == 1 and .id == "io.github.minimo-io.offline-manual"
       and (.id | startswith("omarchy.") | not)
       and (.kinds | index("bar-widget"))' manifest.json >/dev/null

echo "== install / simulated update / hook restore / uninstall"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export XDG_DATA_HOME="$TMP/data"
export OMARCHY_OFFLINE_MANUAL_SYSTEM_LAUNCHER="$TMP/bin/omarchy-launch-manual"
export OMARCHY_OFFLINE_MANUAL_HOOK="$TMP/hooks/post-update.d/offline-manual.hook"
mkdir -p "$(dirname "$OMARCHY_OFFLINE_MANUAL_SYSTEM_LAUNCHER")"

./install.sh >/dev/null
grep -q "manual-launch" "$OMARCHY_OFFLINE_MANUAL_SYSTEM_LAUNCHER"
grep -q "PLUGIN_ID\|io.github.minimo-io.offline-manual" "$OMARCHY_OFFLINE_MANUAL_HOOK"

# Simulate an Omarchy update overwriting the launcher with the stock file.
printf '#!/bin/bash\n# stock\n' >"$OMARCHY_OFFLINE_MANUAL_SYSTEM_LAUNCHER"
bash "$OMARCHY_OFFLINE_MANUAL_HOOK"
grep -q "manual-launch" "$OMARCHY_OFFLINE_MANUAL_SYSTEM_LAUNCHER"

./uninstall.sh >/dev/null
grep -q "omarchy-launch-webapp" "$OMARCHY_OFFLINE_MANUAL_SYSTEM_LAUNCHER"
[[ ! -e $OMARCHY_OFFLINE_MANUAL_HOOK ]]

echo "== launch notification (only when a copy is already downloaded)"
unset XDG_DATA_HOME
STATE_EN="$HOME/.local/share/io.github.minimo-io.offline-manual/en"
if [[ -f $STATE_EN/current/manual/index.html ]]; then
  STUBS="$TMP/stubbin"
  mkdir -p "$STUBS"
  printf '#!/bin/bash\necho "$@" >>"%s/notify.log"\n' "$TMP" >"$STUBS/omarchy-notification-send"
  printf '#!/bin/bash\nexit 0\n' >"$STUBS/omarchy-launch-webapp"
  chmod +x "$STUBS"/*
  PATH="$STUBS:$PATH" OMARCHY_OFFLINE_MANUAL_NO_UPDATE=1 "$ROOT/bin/manual-launch" >/dev/null
  grep -q "Offline copy" "$TMP/notify.log"
  grep -q "updated" "$TMP/notify.log"
else
  echo "skipped: no downloaded en copy in $STATE_EN"
fi

echo "All smoke tests passed."
