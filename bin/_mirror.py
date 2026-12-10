#!/usr/bin/env python3
"""Mirror the Omarchy manual (one language site) into a local directory.

Downloads only same-origin pages/assets under /manual/, /_astro/,
/assets/ and /brand/ (logos), then rewrites absolute links to relative
ones so the copy works
served from any local root. Usage:

    _mirror.py --site https://omarchy.org/ --out <dir>

Prints a final OFFLINE_MANUAL_STATS line with file count and byte total.
"""

import argparse
import posixpath
import re
import shutil
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from collections import deque
from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, as_completed, wait
from pathlib import Path

ALLOWED_PREFIXES = ("/manual/", "/_astro/", "/assets/", "/brand/")
USER_AGENT = "omarchy-offline-manual/1.0 (+https://github.com/minimo-io/omarchy-offline-manual)"
MAX_FILE_BYTES = 25 * 1024 * 1024

ATTR_RE = re.compile(r"""((?:href|src|action)\s*=\s*["'])([^"']+)(["'])""", re.IGNORECASE)
SRCSET_RE = re.compile(r"""(srcset\s*=\s*["'])([^"']+)(["'])""", re.IGNORECASE)
CSS_URL_RE = re.compile(r"""url\(\s*(['"]?)([^)'"]+)\1\s*\)""")
META_TAG_RE = re.compile(r"<meta\b[^>]*>", re.IGNORECASE)
META_CONTENT_RE = re.compile(r"""content\s*=\s*["']([^"']+)["']""", re.IGNORECASE)
# Astro islands reference their JS via component-url attributes and dynamic
# import("/_astro/...") calls, not via src=. Catch every quoted absolute
# path, plus relative JS import specifiers (./chunk.js, ../foo.css).
QUOTED_ABS_RE = re.compile(r"""["'](/[^"'\s]+)["']""")
IMPORT_REL_RE = re.compile(r"""(?:from|import)\s*\(?\s*["'](\.[^"']+)["']""")
# Runtime-built asset URLs such as `/assets/images/theme-previews/${id}.webp`.
TEMPLATE_DIR_RE = re.compile(r"""`([^`\s]+?)/\$\{[^}]+\}(\.[a-zA-Z0-9]+)`""")
# Candidate ${id} values live in JS data objects: {id:`tokyo-night`, ...}.
SLUG_RE = re.compile(r"""(?:id|slug)\s*:\s*[`"']([a-z0-9][a-z0-9_-]{1,40})[`"']""")
CSS_URL_ABS_RE = re.compile(r"""url\(\s*(['"]?)(/(?:manual|_astro|assets|brand)/[^)'"\s]*)\1\s*\)""")
ANALYTICS_SCRIPT_RE = re.compile(
    r"""<script\b[^>]*src=["']https://(?:plausible\.io|static\.cloudflareinsights\.com)[^>]*>.*?</script>\s*""",
    re.IGNORECASE | re.DOTALL,
)


def is_allowed(path: str) -> bool:
    return path == "/manual" or path.startswith(ALLOWED_PREFIXES)


def fetch_key(url: str) -> str:
    parts = urllib.parse.urlsplit(url)
    return urllib.parse.urlunsplit((parts.scheme, parts.netloc, parts.path, "", ""))


def served_file_rel(url_path: str) -> str:
    """Map a URL path to the on-disk relative file path below the mirror root."""
    path = urllib.parse.unquote(url_path)
    if path == "/manual":
        path = "/manual/"
    clean = path.strip("/")
    if not clean:
        return "index.html"
    last = clean.rsplit("/", 1)[-1]
    if path.endswith("/") or "." not in last:
        return f"{clean}/index.html"
    return clean


def link_target_rel(url: str, current_file_rel: str, origin_host: str,
                    language_sites: dict | None = None, url_prefix: str = "") -> str | None:
    """Convert an absolute same-origin link to a language-prefixed local path, or None to leave it.

    Links to another language's manual site (host -> language code in
    language_sites) are rewritten to the corresponding local path under the
    combined multi-language served root: <code>/manual/... .
    """
    fragment = ""
    if "#" in url:
        url, frag = url.split("#", 1)
        fragment = "#" + frag if frag else ""
    parts = urllib.parse.urlsplit(url)
    path = parts.path

    # Absolute, language-prefixed paths ("/en/_astro/…", "/de/manual/…") are
    # deliberate: every page must reference the same asset URL string. The
    # site's Astro ClientRouter swaps documents on navigation and dedupes
    # head elements by URL — with per-page relative hrefs (`../_astro/…` on
    # the index vs `../../_astro/…` on chapters) it drops the main
    # stylesheet on swap and the new page renders unstyled. Identical
    # absolute paths at any depth resolve and dedupe correctly, exactly
    # like the official site's root-absolute paths.
    if parts.netloc and parts.netloc != origin_host and language_sites:
        code = language_sites.get(parts.netloc)
        if not code or not (path == "/manual" or path.startswith("/manual/")):
            return None
        return f"/{code}{path}" + fragment

    if parts.netloc and parts.netloc != origin_host:
        return None
    if not is_allowed(path):
        return None
    prefix = f"/{url_prefix}" if url_prefix else ""
    return f"{prefix}{path}" + fragment


def extract_links(text: str, base_url: str, origin_host: str):
    found = []
    for match in ATTR_RE.finditer(text):
        found.append(match.group(2))
    for match in SRCSET_RE.finditer(text):
        for candidate in match.group(2).split(","):
            candidate = candidate.strip()
            if candidate:
                found.append(candidate.split()[0])
    for match in CSS_URL_RE.finditer(text):
        found.append(match.group(2))
    for tag_match in META_TAG_RE.finditer(text):
        tag = tag_match.group(0)
        if "og:image" in tag or "twitter:image" in tag:
            content_match = META_CONTENT_RE.search(tag)
            if content_match:
                found.append(content_match.group(1))
    for match in QUOTED_ABS_RE.finditer(text):
        if "${" not in match.group(1):
            found.append(match.group(1))
    for match in IMPORT_REL_RE.finditer(text):
        found.append(match.group(1))
    urls = []
    for link in found:
        if not link or link.startswith(("data:", "mailto:", "tel:", "javascript:")):
            continue
        absolute = urllib.parse.urljoin(base_url, link)
        parts = urllib.parse.urlsplit(absolute)
        if parts.netloc != origin_host or parts.scheme not in ("http", "https"):
            continue
        if is_allowed(parts.path):
            urls.append(fetch_key(absolute))
    return urls


def find_template_dirs(text: str) -> set[tuple[str, str]]:
    """(directory, extension) pairs for runtime-built asset URLs."""
    found = set()
    for directory, ext in TEMPLATE_DIR_RE.findall(text):
        if is_allowed(directory + "x" + ext):
            found.add((directory + "/", ext))
    return found


def find_slugs(text: str) -> set[str]:
    return set(SLUG_RE.findall(text))


def fetch_to(url: str, dest: Path) -> str:
    """Download url to dest (with one retry); return the content type."""
    last_error = None
    for attempt in range(2):
        try:
            request = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
            with urllib.request.urlopen(request, timeout=30) as response:
                content_type = response.headers.get_content_type()
                dest.parent.mkdir(parents=True, exist_ok=True)
                total = 0
                with open(dest, "wb") as handle:
                    while True:
                        chunk = response.read(64 * 1024)
                        if not chunk:
                            break
                        total += len(chunk)
                        if total > MAX_FILE_BYTES:
                            raise ValueError(f"file too large: {url}")
                        handle.write(chunk)
            return content_type
        except urllib.error.HTTPError as error:
            if error.code == 404:
                return None  # dead link on the site; the caller skips it
            last_error = error
            if attempt == 0:
                time.sleep(1)
        except Exception as error:  # retry once, then give up loudly
            last_error = error
            if attempt == 0:
                time.sleep(1)
    raise RuntimeError(f"failed to download {url}: {last_error}")


QUOTED_URL_RE = re.compile(r"""(["'`])(https://[^"'`\s]+|/(?:manual|_astro|assets|brand)/[^"'`\s]*)\1""")


def rewrite_file(path: Path, rel: str, origin_host: str,
                 language_sites: dict | None = None, url_prefix: str = "") -> None:
    text = path.read_text(encoding="utf-8", errors="ignore")

    def target(url: str) -> str | None:
        return link_target_rel(url, rel, origin_host, language_sites, url_prefix)

    def attr_repl(match: re.Match) -> str:
        relative = target(match.group(2))
        return f"{match.group(1)}{relative}{match.group(3)}" if relative is not None else match.group(0)

    def srcset_repl(match: re.Match) -> str:
        def token_repl(token: re.Match) -> str:
            relative = target(token.group(0))
            return relative if relative is not None else token.group(0)

        value = re.sub(r"(?<=[\s,])/(?:manual|_astro|assets|brand)/[^\s\"',]+", token_repl, match.group(2))
        return f"{match.group(1)}{value}{match.group(3)}"

    def css_repl(match: re.Match) -> str:
        relative = target(match.group(2))
        if relative is None:
            return match.group(0)
        quote = match.group(1)
        return f"url({quote}{relative}{quote})"

    def quoted_repl(match: re.Match) -> str:
        # Runtime strings (dynamic imports, component-url, JS data URLs,
        # template literals like `/assets/images/theme-previews/${id}.webp`).
        # Attr values were already relativized above. These strings are used
        # both as module specifiers and as DOM URLs from pages at varying
        # depths, so make them language-prefixed absolute paths
        # (/en/assets/...) which resolve correctly in both roles under the
        # combined served root.
        quote, url = match.group(1), match.group(2)
        parts = urllib.parse.urlsplit(url)
        suffix = ""
        if parts.query:
            suffix += "?" + parts.query
        if parts.fragment:
            suffix += "#" + parts.fragment
        if parts.netloc and parts.netloc != origin_host:
            code = (language_sites or {}).get(parts.netloc)
            if code and (parts.path == "/manual" or parts.path.startswith("/manual/")):
                return f"{quote}/{code}{parts.path}{suffix}{quote}"
            return match.group(0)
        if is_allowed(parts.path):
            prefix = f"/{url_prefix}" if url_prefix else ""
            return f"{quote}{prefix}{parts.path}{suffix}{quote}"
        return match.group(0)

    def meta_repl(match: re.Match) -> str:
        tag = match.group(0)
        if "og:image" not in tag and "twitter:image" not in tag:
            return tag

        def content_repl(content_match: re.Match) -> str:
            relative = target(content_match.group(1))
            return f'content="{relative}"' if relative is not None else content_match.group(0)

        return META_CONTENT_RE.sub(content_repl, tag, count=1)

    text = ANALYTICS_SCRIPT_RE.sub("", text)
    text = ATTR_RE.sub(attr_repl, text)
    text = META_TAG_RE.sub(meta_repl, text)
    text = SRCSET_RE.sub(srcset_repl, text)
    if path.suffix == ".css":
        text = CSS_URL_RE.sub(css_repl, text)

    def css_abs_repl(match: re.Match) -> str:
        # Inline-style / JS-string url(/brand/...) references: prefix them
        # like other runtime strings (see quoted_repl).
        if not url_prefix:
            return match.group(0)
        quote, target_path = match.group(1), match.group(2)
        return f"url({quote}/{url_prefix}{target_path}{quote})"

    text = CSS_URL_ABS_RE.sub(css_abs_repl, text)
    text = QUOTED_URL_RE.sub(quoted_repl, text)
    path.write_text(text, encoding="utf-8")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--site", required=True, help="language site root, e.g. https://omarchy.org/")
    parser.add_argument("--out", required=True, help="output directory (served root)")
    parser.add_argument("--url-prefix", default="", help="language code used as served-root prefix (cross-language links)")
    parser.add_argument("--language-sites", default="", help="JSON file mapping host -> language code")
    parser.add_argument("--workers", type=int, default=8, help="parallel downloads (default 8)")
    args = parser.parse_args()
    workers = max(1, min(16, args.workers))

    language_sites: dict = {}
    if args.language_sites:
        import json
        language_sites = json.loads(Path(args.language_sites).read_text(encoding="utf-8"))

    site = args.site if args.site.endswith("/") else args.site + "/"
    origin = urllib.parse.urlsplit(site)
    origin_host = origin.netloc
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)

    seed = fetch_key(urllib.parse.urljoin(site, "manual/"))
    seen = {seed}
    stored: dict[str, str] = {}  # fetch key -> relative file path
    total_bytes = 0

    # Parallel BFS: the site serves each file independently, and sequential
    # requests are latency-bound (~1s each), which made a full language take
    # minutes. Workers only fetch/write distinct files; all bookkeeping
    # (seen/stored/total) stays on the main thread.
    with ThreadPoolExecutor(max_workers=workers) as pool:
        futures = {}

        def submit(url: str) -> None:
            rel = served_file_rel(urllib.parse.urlsplit(url).path)
            futures[pool.submit(fetch_to, url, out / rel)] = (url, rel)

        submit(seed)
        while futures:
            done, _pending = wait(futures, return_when=FIRST_COMPLETED)
            for future in done:
                url, rel = futures.pop(future)
                try:
                    content_type = future.result()
                except RuntimeError:
                    if url == seed:
                        raise
                    print(f"warning: skipping unreachable {url}", flush=True)
                    continue
                if content_type is None:
                    continue  # dead link on the site; already warned enough
                stored[url] = rel
                total_bytes += (out / rel).stat().st_size
                if len(stored) % 25 == 0:
                    print(f"...{len(stored)} files, {total_bytes // 1024} KiB", flush=True)
                if content_type in ("text/html", "text/css", "text/javascript", "application/javascript") or rel.endswith((".html", ".css", ".js")):
                    text = (out / rel).read_text(encoding="utf-8", errors="ignore")
                    for next_url in extract_links(text, url, origin_host):
                        if next_url not in seen:
                            seen.add(next_url)
                            submit(next_url)

    if len(stored) < 10:
        print(f"error: only {len(stored)} files downloaded; refusing to publish", file=sys.stderr)
        return 1

    # Runtime-built asset URLs (`/assets/images/theme-previews/${id}.webp`):
    # harvest template directories and candidate ids from the downloaded
    # JS/HTML, then fetch each concrete file that exists.
    templates: set[tuple[str, str]] = set()
    slugs: set[str] = set()
    for rel in list(stored.values()):
        if rel.endswith((".html", ".css", ".js")):
            text = (out / rel).read_text(encoding="utf-8", errors="ignore")
            templates |= find_template_dirs(text)
            slugs |= find_slugs(text)
    template_tasks: dict[str, str] = {}  # url -> relative file path
    for directory, ext in sorted(templates):
        for slug in sorted(slugs)[:300]:
            url_path = f"{directory}{slug}{ext}"
            url = fetch_key(urllib.parse.urljoin(site, url_path.lstrip("/")))
            if url not in stored:
                template_tasks[url] = served_file_rel(url_path)
    if template_tasks:
        with ThreadPoolExecutor(max_workers=workers) as pool:
            futures = {
                pool.submit(fetch_to, url, out / rel): (url, rel)
                for url, rel in template_tasks.items()
            }
            for future in as_completed(futures):
                url, rel = futures[future]
                try:
                    content_type = future.result()
                except RuntimeError:
                    continue
                if content_type is None:
                    continue
                stored[url] = rel
                total_bytes += (out / rel).stat().st_size

    for rel in stored.values():
        if rel.endswith((".html", ".css", ".js")):
            rewrite_file(out / rel, rel, origin_host, language_sites, args.url_prefix)

    print(f"OFFLINE_MANUAL_STATS files={len(stored)} bytes={total_bytes}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
