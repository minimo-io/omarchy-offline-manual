# Offline Manual for Omarchy

Read the [Omarchy manual](https://omarchy.org/manual/) **fully offline**.

This plugin downloads a copy of the manual (in your system language) to your
machine, keeps it updated when you're online, and opens the latest downloaded
copy from a bar widget — and, if you run the one-time installer, from the
existing `omarchy launch manual` command. No internet? The manual still opens.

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

3. **(Optional, recommended) Make the existing command use it**
   ```bash
   ~/.config/omarchy/plugins/io.github.minimo-io.offline-manual/install.sh
   ```
   After this, `omarchy launch manual` — from the terminal, the menu, or a
   keybinding — opens the latest offline copy. This one step uses `sudo`;
   everything else runs as your user.

That's it. Disconnect the network and open the manual — it works.

## Usage

| Action | How |
| --- | --- |
| Open the manual | Click the book icon in the bar, or run `omarchy launch manual` (after `install.sh`) |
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
- **After an OS update:** the post-update hook installed by `install.sh`
  restores the command delegate (an Omarchy update overwrites it) and
  refreshes the manual.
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
  site. The one-time installer step is manual on purpose: `omarchy plugin
  add` never executes anything, so a human runs `install.sh` to wire the
  existing `omarchy launch manual` command to the offline copy.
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
| `OMARCHY_OFFLINE_MANUAL_NO_UPDATE=1` | Launch never checks for a newer copy |
| `OMARCHY_OFFLINE_MANUAL_NO_DOWNLOAD=1` | Launch fails instead of downloading when no copy exists |
| `OMARCHY_OFFLINE_MANUAL_LANG` | Force a manual language (e.g. `de`, `pt-BR`) instead of the system language; same as `--lang` |

Commands: `bin/manual-update [--lang <code>] [--if-changed] [--force]`,
`bin/manual-update --all-languages [--force]`, `bin/manual-launch [--lang <code>]`,
`bin/manual-status`.

## Requirements

- Omarchy 4.5 / 4.6+ (shell plugins)
- `python3`, `curl`, `jq` (all ship with Omarchy), a Chromium-based browser
- Internet **once**, to make the first download

## Uninstall

```bash
cd ~/.config/omarchy/plugins/io.github.minimo-io.offline-manual
./uninstall.sh            # keep the downloaded copy, restore stock command
# ./uninstall.sh --purge  # also delete the downloaded manual and state
omarchy plugin remove io.github.minimo-io.offline-manual
```

If you remove the plugin without uninstalling first, the installed command
delegate simply falls back to opening the online manual — nothing breaks.

## Troubleshooting

- **"No downloaded manual yet"** — you launched offline before the first
  download. Connect once and launch again (or run `bin/manual-update`).
- **Port 8931 already in use** — set `OMARCHY_OFFLINE_MANUAL_PORT` to a free
  port for widget/command launches in that shell.
- **`omarchy launch manual` opened the website again** — an Omarchy update
  overwrote the delegate and the hook couldn't restore it without permission.
  Run `install.sh` once more; it explains what it installs.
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
- The local server binds to `127.0.0.1` only — the copy is never exposed to
  your network.
- `omarchy plugin add` runs nothing; review the scripts before enabling, as
  with any shell plugin. The only `sudo` use is the optional, user-run
  `install.sh` (one file copy + one hook file). No passwordless sudo rules.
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
