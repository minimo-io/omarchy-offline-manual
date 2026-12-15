# Offline Manual for Omarchy

Read the [Omarchy manual](https://omarchy.org/manual/) **fully offline**.

This plugin downloads a copy of the manual (English plus your system
language) to your machine, keeps it updated when you're online, and opens
the latest downloaded copy from a bar widget. No internet? The manual still
opens.

[![Marketplace: published and verified](https://img.shields.io/badge/Omarchy%20Marketplace-published%20%26%20verified-2ea44f)](https://plugins.omarchy.org/plugin.html?id=io.github.minimo-io.offline-manual)

Marketplace review: [submission and maintainer review](https://github.com/omacom/omarchy-plugin-marketplace/issues/17749#issuecomment-7574377354).

```
omarchy plugin add https://github.com/minimo-io/omarchy-offline-manual.git --enable
```

![The offline manual, served from localhost](docs/offline-manual.png)
*The locally downloaded manual — served from your own machine, visually
identical to the official site.*

## Quick start

1. **Install the plugin**
   ```bash
   omarchy plugin add https://github.com/minimo-io/omarchy-offline-manual.git --enable
   ```
   Or from *Setup > Plugins > Add Plugin* in the Omarchy menu (`Super + Space`),
   and place the **Offline Manual** widget on the bar.

2. **Download the manual once** (needs internet, takes a moment):
   - Click the book icon in the bar, or run:
     ```bash
     ~/.config/omarchy/plugins/io.github.minimo-io.offline-manual/bin/manual-update
     ```
   - First launch of the widget/command downloads automatically too.

3. **(Optional) Add a command + app-menu entry**
   ```bash
   ~/.config/omarchy/plugins/io.github.minimo-io.offline-manual/install.sh
   ```
   This user-scoped step (no `sudo`, nothing outside your own
   `~/.local` directory) adds an `omarchy-offline-manual` command and an
   **Offline Manual** app-menu entry. Omarchy's own
   `omarchy launch manual` command is intentionally left unchanged — a
   system-wide launcher must never delegate to user-writable code — so use
   the bar widget, the new command, or the app-menu entry for the offline
   copy.

That's it. Disconnect the network and open the manual — it works.

## Usage

| Action | How |
| --- | --- |
| Open the manual | Click the book icon in the bar, or run `omarchy-offline-manual` (after `install.sh`) |
| Manual options | Right-click the bar icon: *Open* / *Update manual now* |
| Update the copy now | `bin/manual-update` (in the plugin folder) |
| Check what's downloaded | `bin/manual-status` |
| Remove everything | `./uninstall.sh --purge`, then `omarchy plugin remove io.github.minimo-io.offline-manual` |

## Languages: every local version, completely offline

The manual is published in **50 languages**, and every one of them can be
downloaded and read locally — nothing is fetched at reading time.

- **Automatic:** first launch (and the widget's *Update manual now*)
  downloads/refreshes **English plus your system language** — and nothing
  else. No disk is spent on languages you didn't ask for.
- **Any other language (optional):**
  ```bash
  bin/manual-update --lang de        # German, for example
  bin/manual-launch --lang pt-BR     # download (once, online) + open
  ```
  Language codes are the ones in Omarchy's locale list (`en`, `de`, `pt-BR`,
  `zh-CN`, …). One language is roughly 20 MB.
- **All languages at once:**
  ```bash
  bin/manual-update --all-languages  # ~50 × 20 MB ≈ 1 GB disk — only if you really want every language
  bin/manual-update --all-languages --force   # re-download everything
  ```
  Already-current languages are skipped (ETag check), so re-running is cheap.
- **Inside the manual:** the language picker (globe icon) links between the
  local copies — switching language stays offline. Languages you haven't
  downloaded yet open a small local page telling you the one command that
  fetches them, and the local index page at the server root
  (`http://127.0.0.1:8931/`) lists every language and its download state.
- **Images are local too:** page images, CSS/JS assets, logos, theme
  previews, and social-card images are all mirrored and rewritten to local
  paths (including URLs built at runtime by the site's JavaScript and CSS
  `mask-image` references). The only things not downloaded are the site's
  external analytics beacons, which are stripped from the copy.

When online, each downloaded language refreshes itself in the background at
most once a day (on launch), or on demand with `bin/manual-update --lang <code> --if-changed`.

### Updates: always the latest copy

- **On launch (online):** the manual opens instantly from disk; in the
  background it checks once a day whether the site changed (ETag /
  Last-Modified) and downloads a new version if so. The *next* launch opens
  the newest copy.
- **After an OS update:** nothing to restore — the plugin never modifies
  system files, so updates can't break it. The next launch's background
  check refreshes the copy if the site changed.
- **Manually:** right-click → *Update manual now*, or `bin/manual-update`.

You'll always know what's happening: a manual update sends a notification
when it **starts**, when it **succeeds** ("Manual updated — `<code>` … You
now have the latest version.") and if it **fails** (your existing copy keeps
working). Background checks stay silent unless they download something new.
Every launch also shows a short notification identifying what you opened —
**"Offline copy — English (en), updated 9 Dec 2026 23:36"** — so you can
tell the local version from the website at a glance.

Downloads are staged and swapped in atomically: a failed or partial download
never breaks the copy that already works, and the previous version is kept as
a fallback.

## How it works

- The manual site is static, so `bin/_mirror.py` (Python 3 standard library
  only — no extra dependencies) mirrors just the `/manual/` section plus its
  CSS/JS/images (including runtime-built URLs such as theme previews and
  CSS-mask images), and rewrites links and asset strings to local paths:
  everything becomes a language-prefixed absolute path (`/en/…`, `/de/…`) —
  the same URL string on every page, so the site's client-side router swaps
  pages (and keeps their stylesheets) exactly as it does on the official
  site. `install.sh` is manual on purpose (`omarchy plugin add` never
  executes anything) and strictly user-scoped: it only writes a command
  wrapper and a desktop entry under `~/.local`, never system files.
- Copies live *outside* the plugin folder so `omarchy plugin update` never
  trips over downloaded data, one directory per language:
  - `~/.local/share/io.github.minimo-io.offline-manual/<language>/versions/…`
  - `…/<language>/current` → symlink to the newest good version
- `bin/manual-launch` serves one combined local root on
  `http://127.0.0.1:8931` (localhost only) with Python's built-in HTTP server:
  downloaded languages appear under `/<code>/manual/`, there is a generated
  language index at `/`, and languages not yet downloaded show a local
  placeholder page. It opens the requested language as a Chromium web app
  and reuses the server while it's current.
- The widget is a standard Omarchy shell plugin (`bar-widget` kind, QML).
  Plugin code runs in the shell as your user; the downloaded HTML is only
  displayed in the browser, never executed by the plugin.

## Configuration

| Environment variable | Effect |
| --- | --- |
| `OMARCHY_OFFLINE_MANUAL_PORT` | Local server port (default `8931`) |
| `OMARCHY_OFFLINE_MANUAL_NO_UPDATE=1` | Launch never checks for a newer copy (only the exact value `1` enables these switches) |
| `OMARCHY_OFFLINE_MANUAL_NO_DOWNLOAD=1` | Launch never downloads: fails fast when no copy exists, and suppresses background downloads when one does |
| `OMARCHY_OFFLINE_MANUAL_LANG` | Force a manual language (e.g. `de`, `pt-BR`) instead of the system language; same as `--lang` |

Commands: `bin/manual-update [--lang <code>] [--if-changed] [--force]`,
`bin/manual-update --all-languages [--force]`, `bin/manual-launch [--lang <code>]`,
`bin/manual-status`.

## Requirements

- Omarchy 4.5 / 4.6+ (shell plugins)
- `python3`, `curl`, `jq` (all ship with Omarchy), a Chromium-based browser
- Internet **once**, to make the first download

## Migrating from versions ≤ 1.0.0

Old versions optionally replaced the system launcher
(`/usr/share/omarchy/bin/omarchy-launch-manual`) with a delegate and
installed a post-update hook. That system-wide delegation was removed for
security reasons: a system launcher must never execute user-writable code.
`uninstall.sh` removes the hook and delegate store for you; the system
file itself must be restored once by hand:

```bash
rm -f ~/.config/omarchy/hooks/post-update.d/offline-manual.hook
rm -f ~/.local/share/io.github.minimo-io.offline-manual/omarchy-launch-manual.delegate
sudo rm /usr/share/omarchy/bin/omarchy-launch-manual
sudo ln -s /usr/bin/omarchy-launch-manual /usr/share/omarchy/bin/omarchy-launch-manual
ls -l /usr/share/omarchy/bin/omarchy-launch-manual   # should show a symlink
```

(If `/usr/bin/omarchy-launch-manual` doesn't exist on your install instead
reinstall the `omarchy` package with your distro's tooling.) After that,
run the new `./install.sh` for the user-scoped command/app-menu entry. The
new installer refuses to run while a legacy delegate is still present.

## Uninstall

```bash
cd ~/.config/omarchy/plugins/io.github.minimo-io.offline-manual
./uninstall.sh            # remove command + app-menu entry, keep downloads
# ./uninstall.sh --purge  # also stop the local server and delete all data
omarchy plugin remove io.github.minimo-io.offline-manual
```

Without `--purge` your downloaded copies stay on disk (and the already
running local server keeps serving them) until you remove the state
directory yourself. Removing the plugin without uninstalling first just
leaves unused files in `~/.local/bin` / `~/.local/share/applications` —
nothing breaks.

## Troubleshooting

- **"No downloaded manual yet"** — you launched offline before the first
  download. Connect once and launch again (or run `bin/manual-update`).
- **Port 8931 already in use** — set `OMARCHY_OFFLINE_MANUAL_PORT` to a free
  port for widget/command launches in that shell.
- **`omarchy launch manual` opened the website** — that's now intentional:
  the stock command is never modified (see *Migrating from versions
  ≤ 1.0.0* if an old delegate is still installed). Use the bar widget,
  `omarchy-offline-manual`, or the app-menu entry for the offline copy.
- **Wrong language** — the manual follows your Omarchy language
  (`omarchy-language`). Override with `OMARCHY_OFFLINE_MANUAL_LANG=de` or
  `bin/manual-launch --lang de`.
- **A language picker link shows a placeholder page** — that language isn't
  downloaded yet. Run `bin/manual-update --lang <code>` once while online;
  the list of all languages and their state is at `http://127.0.0.1:8931/`
  and in `bin/manual-status` output.

## Security & privacy

- Downloads come from one fixed HTTPS source: your language's official
  Omarchy site (`omarchy.org` or your locale's domain), path `/manual/` only.
  The mirror strictly decodes/canonicalizes every path before checking it
  against the allow-list, verifies every write stays inside its staging
  directory, only follows redirects to the same HTTPS origin, and enforces
  total size/file/request/time budgets across the whole crawl — a failed
  or over-budget download never replaces your previous working copy.
- The local server binds to `127.0.0.1` only — the copy is never exposed to
  your network. The scripts also refuse to run as root.
- `omarchy plugin add` runs nothing; review the scripts before enabling, as
  with any shell plugin. Nothing in this plugin uses `sudo` or writes
  outside your own `~/.local` directory (migrating from ≤ 1.0.0 is the one
  manual exception documented above).
- No telemetry beyond the manual site's own assets, which are downloaded
  once and served locally afterwards.

## Development

```bash
omarchy plugin validate .                                   # manifest checks
qmllint -I "$OMARCHY_PATH/shell" BarWidget.qml              # QML lint
omarchy agent look plugin .                                 # render the widget
bash tests/smoke.sh                                         # script/install tests
```

Layout: `BarWidget.qml` (UI) · `bin/manual-launch` · `bin/manual-update` ·
`bin/_mirror.py` · `bin/manual-status` · `install.sh` / `uninstall.sh` ·
`i18n/en.json` (widget strings; missing languages fall back to English).

## License

Code: MIT (see `LICENSE`). The downloaded manual content belongs to Omarchy
(https://omarchy.org) and is fetched from its official site at runtime.
