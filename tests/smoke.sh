#!/bin/bash
# Hermetic smoke tests: no network, no real $HOME state, no fixed ports
# (except a free test port for the launch stub checks).
# Run from anywhere: bash tests/smoke.sh

set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

TMP="$(mktemp -d)"
cleanup() {
  [[ -f $TMP/state/server-18931.pid ]] && kill "$(cat "$TMP/state/server-18931.pid")" 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT

echo "== bash + python syntax"
for f in install.sh uninstall.sh bin/manual-launch bin/manual-update bin/manual-status bin/_common.sh; do
  bash -n "$f"
done
python3 -m py_compile bin/_mirror.py
rm -rf bin/__pycache__

echo "== mirror canonicalization / containment / redirects / budgets"
python3 - <<'PY'
import importlib.util
import tempfile
import urllib.request
from pathlib import Path

spec = importlib.util.spec_from_file_location("mirror", "bin/_mirror.py")
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)

# --- canonicalization: rejects ---
reject = [
    "/manual/%2e%2e/secret", "/manual/%2E%2E%2Fsecret.txt", "/manual/.%2e/secret",
    "/manual/%2e./secret", "/manual/foo%2f..%2f..%2fsecret.txt",
    "/manual/..%2fsecret.txt", "/manual/x%3f%2f..%2f..%2fsecret.txt",
    "/manual/x%23%2f..%2fsecret", "/manual/%2e%2e", "/manual/%2e",
    "/manual/../secret", "/manual//../secret",
    "/manual/%252e%252e%252fsecret.txt", "/manual/%5c..%5c..%5csecret.txt",
    "/manual/\\..\\..\\secret.txt", "/manual/foo%00.txt", "/manual/%0a.txt",
    "/manual/%c0%2e%c0%2e%c0%afsecret", "/manual/%ff.txt",
    "/manual/%ef%bc%8fsecret", "/manual/%2e%2e;param/secret",
    "/manual/%2e%2e/_astro/x.js",
]
for path in reject:
    assert m.canonicalize_path(path) is None, path

# --- canonicalization: allows ---
allow = {
    "/manual/foo/": "/manual/foo",
    "/manual/foo": "/manual/foo",
    "/manual": "/manual",
    "/_astro/x.js": "/_astro/x.js",
    "/manual/a%20b.txt": "/manual/a b.txt",
    "/manual/caf%C3%A9.txt": "/manual/café.txt",
    "/manual/foo.html": "/manual/foo.html",
}
for raw, canonical in allow.items():
    assert m.canonicalize_path(raw) == canonical, (raw, m.canonicalize_path(raw))

assert m.is_allowed("/manual/foo")
assert m.is_allowed("/brand/omarchy-logo.svg")
assert not m.is_allowed("/news/")
assert m.served_file_rel("/manual/foo/") == "manual/foo/index.html"
assert m.served_file_rel("/_astro/x.js") == "_astro/x.js"
try:
    m.served_file_rel("/manual/%2e%2e/secret.txt")
    raise AssertionError("traversal was not rejected")
except ValueError:
    pass

# links: same-origin + cross-language become language-prefixed absolutes
assert m.link_target_rel("/manual/bar/", "manual/index.html", "omarchy.org", None, "en") == "/en/manual/bar/"
assert m.link_target_rel("/manual/bar/", "manual/foo/index.html", "omarchy.org", None, "en") == "/en/manual/bar/"
assert m.link_target_rel("/_astro/x.js", "manual/foo/index.html", "omarchy.org", None, "en") == "/en/_astro/x.js"
assert m.link_target_rel("https://example.com/manual/", "manual/index.html", "omarchy.org") is None
assert m.link_target_rel("/manual/%2e%2e/secret", "manual/index.html", "omarchy.org", None, "en") is None
cross = m.link_target_rel("https://omarchy.dk/manual/", "manual/index.html", "omarchy.org", {"omarchy.dk": "da"}, "en")
assert cross == "/da/manual/", cross

# origin canonicalization
expected = m.origin_key_of("https://omarchy.org/")
assert expected == ("https", "omarchy.org", 443)
assert m.origin_key_of("https://OMARCHY.ORG:443/x") == expected
assert m.origin_key_of("http://omarchy.org/x") is None
assert m.origin_key_of("https://omarchy.org@evil.example/x") is None
assert m.origin_key_of("https://user:pass@omarchy.org/x") is None
assert m.origin_key_of("https://omarchy.org:8443/x") != expected
assert m.origin_key_of("https://omarchy.org:abc/x") is None

# extract_links: https same-origin only, traversal dropped, happy paths kept
base = "https://omarchy.org/manual/"
assert m.extract_links('<a href="http://omarchy.org/manual/x">', base, "omarchy.org") == []
assert m.extract_links('<a href="/manual/%2e%2e/evil.txt">', base, "omarchy.org") == []
assert m.extract_links('<a href="https://omarchy.org@evil.example/manual/x">', base, "omarchy.org") == []
meta = m.extract_links('<meta property="og:image" content="https://omarchy.org/brand/social/x.png">', base, "omarchy.org")
assert "https://omarchy.org/brand/social/x.png" in meta, meta
islands = m.extract_links('<astro-island component-url="/_astro/SiteHeader.abc.js">', base, "omarchy.org")
assert "https://omarchy.org/_astro/SiteHeader.abc.js" in islands, islands
imports = m.extract_links('import("./client.def.js")', "https://omarchy.org/_astro/ManualIsland.ghi.js", "omarchy.org")
assert "https://omarchy.org/_astro/client.def.js" in imports, imports

# templates: traversal dir rejected, legit dir kept; slugs strict
assert m.find_template_dirs('`/assets/%2e%2e/%2e%2e/evil/${id}.webp`') == set()
assert m.find_template_dirs('`/assets/images/theme-previews/${e}.webp`') == {("/assets/images/theme-previews/", ".webp")}
assert m.find_slugs('{id:`tokyo-night`,name:`Tokyo Night`} slug:"rose-pine"') == {"tokyo-night", "rose-pine"}

# containment
with tempfile.TemporaryDirectory() as td:
    root = Path(td) / "staging"
    outside = Path(td) / "outside"
    root.mkdir(); outside.mkdir()
    (outside / "victim.txt").write_text("sentinel")
    assert m.safe_dest(root, "../victim.txt") is None
    assert m.safe_dest(root, "manual/../../victim.txt") is None
    assert m.safe_dest(root, "manual/ok.txt") == (root.resolve() / "manual/ok.txt")
    (root / "manual").mkdir()
    (root / "manual" / "link").symlink_to(outside, target_is_directory=True)
    assert m.safe_dest(root, "manual/link/victim.txt") is None
    assert (outside / "victim.txt").read_text() == "sentinel"

# redirect handler: same-origin HTTPS only
budget = m._Budget()
handler = m._SameOriginRedirectHandler(expected, budget)
def try_redirect(newurl):
    req = urllib.request.Request("https://omarchy.org/manual/")
    return handler.redirect_request(req, None, 302, "Found", {}, newurl)
assert try_redirect("https://omarchy.org/manual/final/").full_url == "https://omarchy.org/manual/final/"
assert m.origin_key_of(try_redirect("https://OMARCHY.ORG:443/manual/x").full_url) == expected
for bad in [
    "http://omarchy.org/manual/x",
    "https://omarchy.org@evil.example/manual/x",
    "https://user:pass@omarchy.org/manual/x",
    "//evil.example/manual/x",
    "https://omarchy.org:8443/manual/x",
    "https://sub.omarchy.org/manual/x",
    "ftp://evil.example/x",
    "https:evil.example/x",
    "/manual/\\evil",
]:
    try:
        try_redirect(bad)
        raise AssertionError(f"redirect not blocked: {bad}")
    except m.FetchBlocked:
        pass

# budgets are cumulative and fatal
b = m._Budget()
b.take_bytes(m.MAX_TOTAL_BYTES - 10)
try:
    b.take_bytes(11)
    raise AssertionError("byte budget not enforced")
except m.BudgetExceeded:
    pass

# rewrite: runtime strings prefixed, traversal strings left alone, root enforced
with tempfile.TemporaryDirectory() as td:
    js = Path(td) / "x.js"
    js.write_text("const a=`/assets/images/theme-previews/${e}.webp`; const b=\"/brand/omarchy-wordmark.svg\"; const c=\"https://omarchy.dk/manual/\"; const d=\"mask-image:url(/brand/omarchy-wordmark.svg)\";")
    m.rewrite_file(js, "_astro/x.js", "omarchy.org", {"omarchy.dk": "da"}, "en", root=Path(td))
    out = js.read_text()
    assert "/en/assets/images/theme-previews/${e}.webp" in out, out
    assert "/en/brand/omarchy-wordmark.svg" in out, out
    assert "url(/en/brand/omarchy-wordmark.svg)" in out, out
    assert "/da/manual/" in out, out
    try:
        m.rewrite_file(Path(td) / ".." / "evil.js", "../evil.js", "omarchy.org", None, "en", root=Path(td))
        raise AssertionError("rewrite outside root not refused")
    except (ValueError, FileNotFoundError):
        pass
print("mirror hardening OK")
PY

echo "== manifest"
jq -e '.schemaVersion == 1 and .id == "io.github.minimo-io.offline-manual"
       and (.id | startswith("omarchy.") | not)
       and (.kinds | index("bar-widget"))' manifest.json >/dev/null

echo "== no privilege surface in scripts"
if grep -n "sudo" install.sh uninstall.sh bin/manual-launch bin/manual-update bin/_common.sh bin/_mirror.py bin/manual-status; then
  echo "FAIL: sudo found in plugin scripts" >&2
  exit 1
fi

echo "== user-scoped install / legacy migration / uninstall (temp HOME)"
export HOME="$TMP/home"
export XDG_DATA_HOME="$HOME/.local/share"
export XDG_CONFIG_HOME="$HOME/.config"
mkdir -p "$HOME" "$XDG_DATA_HOME" "$XDG_CONFIG_HOME"
PLUGIN_COPY="$TMP/plugins/io.github.minimo-io.offline-manual"
mkdir -p "$(dirname "$PLUGIN_COPY")"
cp -r "$ROOT"/. "$PLUGIN_COPY"/
rm -rf "$PLUGIN_COPY/.git" "$PLUGIN_COPY/bin/__pycache__" "$PLUGIN_COPY/tests/__pycache__"
LEGACY_DEST="$TMP/system/omarchy-launch-manual"
LEGACY_HOOK="$XDG_CONFIG_HOME/omarchy/hooks/post-update.d/offline-manual.hook"
mkdir -p "$(dirname "$LEGACY_DEST")" "$(dirname "$LEGACY_HOOK")"
printf '#!/bin/bash\n# Installed by io.github.minimo-io.offline-manual\nMANUAL_LAUNCH=/somewhere/manual-launch\n' >"$LEGACY_DEST"
printf '#!/bin/bash\n# legacy hook\n' >"$LEGACY_HOOK"
mkdir -p "$XDG_DATA_HOME/io.github.minimo-io.offline-manual"
touch "$XDG_DATA_HOME/io.github.minimo-io.offline-manual/omarchy-launch-manual.delegate"

export OMARCHY_OFFLINE_MANUAL_LEGACY_DEST="$LEGACY_DEST"
export OMARCHY_OFFLINE_MANUAL_LEGACY_HOOK="$LEGACY_HOOK"

if "$PLUGIN_COPY/install.sh" >"$TMP/install-legacy.log" 2>&1; then
  echo "FAIL: install.sh should refuse while legacy delegate present" >&2
  exit 1
fi
[[ ! -e $LEGACY_HOOK ]] || { echo "FAIL: legacy hook not removed first" >&2; exit 1; }
[[ ! -e $XDG_DATA_HOME/io.github.minimo-io.offline-manual/omarchy-launch-manual.delegate ]] || { echo "FAIL: delegate store not removed" >&2; exit 1; }
grep -q "Installed by" "$LEGACY_DEST" || { echo "FAIL: installer touched system file" >&2; exit 1; }

# Simulate the user restoring stock content, then install must succeed.
printf '#!/bin/bash\n# stock launcher\nexec omarchy-launch-webapp "https://omarchy.org/manual/"\n' >"$LEGACY_DEST"
"$PLUGIN_COPY/install.sh" >/dev/null
WRAPPER="$HOME/.local/bin/omarchy-offline-manual"
DESKTOP_FILE="$XDG_DATA_HOME/applications/io.github.minimo-io.offline-manual.desktop"
[[ -x $WRAPPER ]] || { echo "FAIL: wrapper missing/not executable" >&2; exit 1; }
[[ -f $DESKTOP_FILE ]] || { echo "FAIL: desktop entry missing" >&2; exit 1; }
grep -q "$PLUGIN_COPY/bin/manual-launch" "$WRAPPER" || { echo "FAIL: wrapper does not exec plugin launcher" >&2; exit 1; }
grep -q "$WRAPPER" "$DESKTOP_FILE" || { echo "FAIL: desktop Exec does not point at wrapper" >&2; exit 1; }
[[ ! -e $LEGACY_HOOK ]] || { echo "FAIL: install recreated the hook" >&2; exit 1; }

# Wrapper passes args through (stub the plugin launcher inside the copy).
printf '#!/bin/bash\necho "LAUNCHED:$@"\n' >"$PLUGIN_COPY/bin/manual-launch"
chmod +x "$PLUGIN_COPY/bin/manual-launch"
[[ $($WRAPPER --lang de) == "LAUNCHED:--lang de" ]] || { echo "FAIL: wrapper arg passthrough" >&2; exit 1; }

"$PLUGIN_COPY/uninstall.sh" >/dev/null
[[ ! -e $WRAPPER && ! -e $DESKTOP_FILE ]] || { echo "FAIL: uninstall left wiring behind" >&2; exit 1; }
grep -q "stock launcher" "$LEGACY_DEST" || { echo "FAIL: uninstall clobbered stock launcher" >&2; exit 1; }
touch "$XDG_DATA_HOME/io.github.minimo-io.offline-manual/state-dummy"
"$PLUGIN_COPY/uninstall.sh" --purge >/dev/null
[[ ! -e $XDG_DATA_HOME/io.github.minimo-io.offline-manual ]] || { echo "FAIL: --purge left state" >&2; exit 1; }

echo "== launch language matrix (stubbed update/notify/webapp, temp state)"
STUBBIN="$TMP/stubbin"
mkdir -p "$STUBBIN"
cat >"$STUBBIN/omarchy-language" <<EOF
#!/bin/bash
echo "\${STUB_SYSTEM_LANG:-de}"
EOF
printf '#!/bin/bash\necho "$@" >>"%s/notify.log"\n' "$TMP" >"$STUBBIN/omarchy-notification-send"
printf '#!/bin/bash\necho "$@" >>"%s/webapp.log"\n' "$TMP" >"$STUBBIN/omarchy-launch-webapp"
chmod +x "$STUBBIN"/*

FIXTURE_OMARCHY="$TMP/omarchy-fixture"
mkdir -p "$FIXTURE_OMARCHY/default/i18n"
cat >"$FIXTURE_OMARCHY/default/i18n/locales.json" <<'EOF'
{"en":{"name":"English","site":"https://en.example.test/"},"de":{"name":"Deutsch","site":"https://de.example.test/"},"fr":{"name":"Français","site":"https://fr.example.test/"}}
EOF

STATE_ROOT="$TMP/state"
mkdir -p "$STATE_ROOT"
make_copy() {
  local code="$1" version="20260101000000"
  mkdir -p "$STATE_ROOT/$code/versions/$version/manual"
  printf '<html><body>%s manual</body></html>\n' "$code" >"$STATE_ROOT/$code/versions/$version/manual/index.html"
  printf 'downloaded_at=2026-01-01T00:00:00+00:00\nsite=https://%s.example.test/manual/\n' "$code" >"$STATE_ROOT/$code/$version.meta"
  ln -sfn "versions/$version" "$STATE_ROOT/$code/current"
}

# manual-update stub: logs argv, then materializes the requested copy.
cat >"$PLUGIN_COPY/bin/manual-update" <<EOF
#!/bin/bash
echo "\$@" >>"$TMP/update.log"
lang="\${OMARCHY_OFFLINE_MANUAL_LANG:-de}"
prev=""
for arg in "\$@"; do
  [[ \$prev == "--lang" ]] && lang="\$arg"
  prev="\$arg"
done
mkdir -p "$STATE_ROOT/\$lang/versions/20260101000000/manual"
printf '<html><body>stub</body></html>\n' >"$STATE_ROOT/\$lang/versions/20260101000000/manual/index.html"
printf 'downloaded_at=2026-01-01T00:00:00+00:00\n' >"$STATE_ROOT/\$lang/20260101000000.meta"
ln -sfn "versions/20260101000000" "$STATE_ROOT/\$lang/current"
EOF
chmod +x "$PLUGIN_COPY/bin/manual-update"
# Restore the real launcher stub replaced above.
printf '#!/bin/bash\necho "LAUNCHED:$@"\n' >"$PLUGIN_COPY/bin/manual-launch"
chmod +x "$PLUGIN_COPY/bin/manual-launch"
# The matrix below calls the real manual-launch from the repo, but with the
# stubbed manual-update from the plugin copy: point PLUGIN_DIR at the copy by
# invoking its manual-launch with a stubbed body is not enough, so instead
# copy the real launcher in and replace only manual-update (done above).
cp "$ROOT/bin/manual-launch" "$PLUGIN_COPY/bin/manual-launch"
cp "$ROOT/bin/_common.sh" "$PLUGIN_COPY/bin/_common.sh"
chmod +x "$PLUGIN_COPY/bin/manual-launch"

run_launch() {
  local -a launch_env=() launch_args=()
  while (( $# )); do
    case "$1" in
      *=*) launch_env+=("$1"); shift ;;
      *) break ;;
    esac
  done
  launch_args=("$@")
  env -i HOME="$HOME" PATH="$STUBBIN:/usr/bin:/bin" \
    OMARCHY_PATH="$FIXTURE_OMARCHY" \
    OMARCHY_OFFLINE_MANUAL_STATE_ROOT="$STATE_ROOT" \
    OMARCHY_OFFLINE_MANUAL_PORT=18931 \
    "${launch_env[@]}" "$PLUGIN_COPY/bin/manual-launch" "${launch_args[@]}"
}

reset_logs() { : >"$TMP/update.log"; : >"$TMP/webapp.log"; : >"$TMP/notify.log"; }

make_copy en
make_copy de

# a) automatic, both present, NO_UPDATE: opens system (de), no update calls
reset_logs
run_launch STUB_SYSTEM_LANG=de OMARCHY_OFFLINE_MANUAL_NO_UPDATE=1
grep -q "/de/manual/" "$TMP/webapp.log" || { echo "FAIL a: did not open de" >&2; exit 1; }
[[ ! -s $TMP/update.log ]] || { echo "FAIL a: unexpected update call: $(cat "$TMP/update.log")" >&2; exit 1; }
grep -q "Offline copy" "$TMP/notify.log" || { echo "FAIL a: no offline notification" >&2; exit 1; }

# b) explicit --lang fr missing: exactly one --lang fr update, opens fr
reset_logs
run_launch OMARCHY_OFFLINE_MANUAL_NO_UPDATE=1 --lang fr
grep -q "/fr/manual/" "$TMP/webapp.log" || { echo "FAIL b: did not open fr" >&2; exit 1; }
grep -qx -- "--lang fr" "$TMP/update.log" || { echo "FAIL b: update argv $(cat "$TMP/update.log")" >&2; exit 1; }

# c) NO_DOWNLOAD with copy missing: fails, no update attempts
rm -rf "$STATE_ROOT/fr"
reset_logs
if run_launch OMARCHY_OFFLINE_MANUAL_NO_DOWNLOAD=1 --lang fr 2>/dev/null; then
  echo "FAIL c: should have failed" >&2; exit 1
fi
[[ ! -s $TMP/update.log ]] || { echo "FAIL c: update attempted despite NO_DOWNLOAD" >&2; exit 1; }

# d) explicit fr present, en absent, NO_DOWNLOAD: opens fr, no downloads at all
make_copy fr
rm -rf "$STATE_ROOT/en"
reset_logs
run_launch OMARCHY_OFFLINE_MANUAL_NO_DOWNLOAD=1 --lang fr
grep -q "/fr/manual/" "$TMP/webapp.log" || { echo "FAIL d: did not open fr" >&2; exit 1; }
[[ ! -s $TMP/update.log ]] || { echo "FAIL d: unexpected update: $(cat "$TMP/update.log")" >&2; exit 1; }

# e) automatic de present, en absent, NO_UPDATE: opens de immediately, no sync en download
reset_logs
run_launch STUB_SYSTEM_LANG=de OMARCHY_OFFLINE_MANUAL_NO_UPDATE=1
grep -q "/de/manual/" "$TMP/webapp.log" || { echo "FAIL e: did not open de" >&2; exit 1; }
[[ ! -s $TMP/update.log ]] || { echo "FAIL e: unexpected sync update: $(cat "$TMP/update.log")" >&2; exit 1; }

# f) unknown language code is rejected
if run_launch --lang zz 2>/dev/null; then
  echo "FAIL f: unknown language accepted" >&2; exit 1
fi

echo "All smoke tests passed."
