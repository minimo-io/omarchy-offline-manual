#!/usr/bin/env python3
"""Mirror the Omarchy manual (one language site) into a local directory.

Downloads only same-origin pages/assets under /manual/, /_astro/,
/assets/ and /brand/ (logos), then rewrites links to language-prefixed
local paths so the copy works served from the combined local root.

Trust model: remote content is not trusted. Every URL path is strictly
decoded once and canonicalized before the allow-list check, every write
is containment-checked inside the staging directory, redirects must stay
same-origin HTTPS, and total/file/request/time budgets bound the whole
crawl (both the BFS phase and the template-expansion phase). Exceeding a
budget aborts the mirror non-zero so the caller keeps the previous copy.

Usage:
    _mirror.py --site https://omarchy.org/ --out <dir>

Prints a final OFFLINE_MANUAL_STATS line with file count and byte total.
"""

import argparse
import json
import os
import posixpath
import re
import sys
import threading
import time
import unicodedata
import urllib.error
import urllib.parse
import urllib.request
from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, as_completed, wait
from pathlib import Path

ALLOWED_PREFIXES = ("/manual/", "/_astro/", "/assets/", "/brand/")
USER_AGENT = "omarchy-offline-manual/1.0 (+https://github.com/minimo-io/omarchy-offline-manual)"

# Resource budgets (shared across both download phases, all attempts).
MAX_FILE_BYTES = 25 * 1024 * 1024
MAX_TOTAL_BYTES = 64 * 1024 * 1024
MAX_FILES = 600
MAX_SEEN = 4096
MAX_HTTP_REQUESTS = 3600
MAX_PARSE_BYTES = 2 * 1024 * 1024
MAX_RAW_MATCHES_PER_FILE = 20000
MAX_URLS_PER_FILE = 2048
MAX_URL_CHARS = 2048
MAX_TEMPLATE_DIRS = 64
MAX_TEMPLATE_SLUGS = 4096
MAX_REDIRECTS_PER_FETCH = 3
OVERALL_DEADLINE_SECONDS = 600
PER_FETCH_DEADLINE_SECONDS = 120
SOCKET_TIMEOUT_SECONDS = 10


class BudgetExceeded(Exception):
    """Fatal: a resource budget/deadline was exceeded. Never swallowed."""


class FetchBlocked(RuntimeError):
    """Non-retryable refusal (bad origin/redirect/path). Skips one file."""


class _Budget:
    """Thread-safe shared counters for bytes and HTTP transactions."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._bytes = 0
        self._requests = 0

    def take_bytes(self, count: int) -> None:
        with self._lock:
            if self._bytes + count > MAX_TOTAL_BYTES:
                raise BudgetExceeded("total download size limit exceeded")
            self._bytes += count

    def take_request(self) -> None:
        with self._lock:
            if self._requests >= MAX_HTTP_REQUESTS:
                raise BudgetExceeded("HTTP request limit exceeded")
            self._requests += 1

    @property
    def bytes_used(self) -> int:
        with self._lock:
            return self._bytes


def canonicalize_path(raw_path: str) -> str | None:
    """Strictly decode+normalize a URL path, or return None if unsafe.

    One strict UTF-8 decode per segment. Rejects encoded separators/dots,
    backslashes, controls, double-encoded dangerous sequences, invalid
    UTF-8, and Unicode-confusable separators. Empty segments collapse.
    """
    if "\\" in raw_path or any(ord(c) < 32 or ord(c) == 127 for c in raw_path):
        return None
    decoded_segments: list[str] = []
    for segment in raw_path.split("/"):
        if segment == "":
            continue
        lowered = segment.lower()
        # Double-encoded dangerous characters (%252e, %252f, %255c, %2500...).
        if re.search(r"%25(2e|2f|5c|00|09|0a|0d|1f|7f)", lowered):
            return None
        try:
            decoded = urllib.parse.unquote_to_bytes(segment).decode("utf-8", "strict")
        except (UnicodeDecodeError, ValueError):
            return None
        if not decoded:
            continue
        if any(ord(c) < 32 or ord(c) == 127 for c in decoded):
            return None
        if "/" in decoded or "\\" in decoded:
            return None
        if decoded in (".", ".."):
            return None
        if ";" in decoded and decoded.split(";", 1)[0] in (".", ".."):
            return None
        folded = unicodedata.normalize("NFKC", decoded)
        if folded in (".", "..") or "/" in folded or "\\" in folded:
            return None
        decoded_segments.append(decoded)
    return "/" + "/".join(decoded_segments)


def is_allowed(path: str) -> bool:
    """Allow-list test for an already-canonicalized path."""
    return path == "/manual" or path.startswith(ALLOWED_PREFIXES)


def origin_key_of_parts(parts: urllib.parse.SplitResult) -> tuple[str, str, int] | None:
    """Canonical (scheme, host, effective-port) for a parsed URL, or None.

    Rejects non-HTTPS, userinfo, and malformed ports. Hostname comes from
    urlsplit (lowercased) and is IDNA-encoded for exact comparison.
    """
    if parts.scheme.lower() != "https":
        return None
    if parts.username is not None or parts.password is not None:
        return None
    try:
        port = parts.port
    except ValueError:
        return None
    host = parts.hostname
    if not host:
        return None
    try:
        host_idna = host.encode("idna").decode("ascii").lower()
    except (UnicodeError, ValueError):
        return None
    return ("https", host_idna, port if port is not None else 443)


def origin_key_of(url: str) -> tuple[str, str, int] | None:
    return origin_key_of_parts(urllib.parse.urlsplit(url))


def expected_origin(origin_host: str) -> tuple[str, str, int] | None:
    """Expected origin tuple derived from a bare netloc string."""
    return origin_key_of_parts(urllib.parse.urlsplit(f"https://{origin_host}"))


def fetch_key(url: str) -> str:
    """Canonical dedup/request key: https origin + canonical quoted path."""
    parts = urllib.parse.urlsplit(url)
    canonical = canonicalize_path(parts.path)
    if canonical is None:
        return urllib.parse.urlunsplit((parts.scheme, parts.netloc, parts.path, "", ""))
    key = origin_key_of_parts(parts)
    if key is None:
        return urllib.parse.urlunsplit((parts.scheme, parts.netloc, parts.path, "", ""))
    _scheme, host, port = key
    authority = host if port == 443 else f"{host}:{port}"
    quoted = urllib.parse.quote(canonical, safe="/:@")
    return f"https://{authority}{quoted}"


def served_file_rel(url_path: str, canonical: str | None = None) -> str:
    """Map a canonical URL path to a relative file path below the mirror root."""
    canon = canonical if canonical is not None else canonicalize_path(url_path)
    if canon is None:
        raise ValueError(f"unsafe URL path: {url_path!r}")
    clean = canon.strip("/")
    if not clean:
        return "index.html"
    last = clean.rsplit("/", 1)[-1]
    if "." not in last:
        return f"{clean}/index.html"
    return clean


def safe_dest(root: Path, rel: str) -> Path | None:
    """Resolve rel inside root; return the destination Path or None if it escapes."""
    if "\\" in rel or rel.startswith("/") or ".." in Path(rel).parts:
        return None
    resolved_root = root.resolve()
    dest = (resolved_root / rel).resolve(strict=False)
    if dest == resolved_root or not dest.is_relative_to(resolved_root):
        return None
    return dest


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
    canonical = canonicalize_path(parts.path)
    if canonical is None:
        return None

    # Absolute, language-prefixed paths ("/en/_astro/…", "/de/manual/…") are
    # deliberate: every page must reference the same asset URL string. The
    # site's Astro ClientRouter swaps documents on navigation and dedupes
    # head elements by URL — with per-page relative hrefs (`../_astro/…` on
    # the index vs `../../_astro/…` on chapters) it drops the main
    # stylesheet on swap and the new page renders unstyled. Identical
    # absolute paths at any depth resolve and dedupe correctly, exactly
    # like the official site's root-absolute paths.
    trailing = "/" if parts.path.endswith("/") and not canonical.endswith("/") else ""
    if parts.netloc and parts.netloc != origin_host and language_sites:
        code = language_sites.get(parts.netloc)
        if not code or not (canonical == "/manual" or canonical.startswith("/manual/")):
            return None
        return f"/{code}{canonical}{trailing}" + fragment

    if parts.netloc and parts.netloc != origin_host:
        return None
    if not is_allowed(canonical):
        return None
    prefix = f"/{url_prefix}" if url_prefix else ""
    return f"{prefix}{canonical}{trailing}" + fragment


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


def extract_links(text: str, base_url: str, origin_host: str):
    """Distinct canonical same-origin HTTPS URLs found in text (budgets enforced)."""
    expected = expected_origin(origin_host)
    if expected is None:
        return []
    raw_matches = 0
    found: set[str] = set()

    def scan(pattern: re.Pattern, group: int = 2) -> None:
        nonlocal raw_matches
        for match in pattern.finditer(text):
            raw_matches += 1
            if raw_matches > MAX_RAW_MATCHES_PER_FILE:
                raise BudgetExceeded("too many links in one file")
            found.add(match.group(group))

    scan(ATTR_RE)
    for match in SRCSET_RE.finditer(text):
        raw_matches += 1
        if raw_matches > MAX_RAW_MATCHES_PER_FILE:
            raise BudgetExceeded("too many links in one file")
        for candidate in match.group(2).split(","):
            candidate = candidate.strip()
            if candidate:
                found.add(candidate.split()[0])
    for match in CSS_URL_RE.finditer(text):
        raw_matches += 1
        if raw_matches > MAX_RAW_MATCHES_PER_FILE:
            raise BudgetExceeded("too many links in one file")
        found.add(match.group(2))
    for match in META_TAG_RE.finditer(text):
        tag = match.group(0)
        if "og:image" in tag or "twitter:image" in tag:
            content_match = META_CONTENT_RE.search(tag)
            if content_match:
                found.add(content_match.group(1))
    scan(QUOTED_ABS_RE, group=1)
    scan(IMPORT_REL_RE, group=1)

    urls: set[str] = set()
    for link in found:
        if not link or len(link) > MAX_URL_CHARS:
            continue
        if link.startswith(("data:", "mailto:", "tel:", "javascript:")):
            continue
        absolute = urllib.parse.urljoin(base_url, link)
        parts = urllib.parse.urlsplit(absolute)
        if origin_key_of_parts(parts) != expected:
            continue
        canonical = canonicalize_path(parts.path)
        if canonical is None or not is_allowed(canonical):
            continue
        urls.add(fetch_key(absolute))
        if len(urls) > MAX_URLS_PER_FILE:
            raise BudgetExceeded("too many distinct URLs in one file")
    return sorted(urls)


def find_template_dirs(text: str) -> set[tuple[str, str]]:
    """(directory, extension) pairs for runtime-built asset URLs."""
    found = set()
    for directory, ext in TEMPLATE_DIR_RE.findall(text):
        canonical = canonicalize_path(directory + "/placeholder" + ext)
        if canonical is None or not is_allowed(canonical):
            continue
        found.add((canonical.rsplit("/", 1)[0] + "/", ext))
    return found


def find_slugs(text: str) -> set[str]:
    return set(SLUG_RE.findall(text))


class _SameOriginRedirectHandler(urllib.request.HTTPRedirectHandler):
    """Follow redirects only to the exact expected HTTPS origin (max 3 hops)."""

    max_redirections = MAX_REDIRECTS_PER_FETCH

    def __init__(self, expected: tuple[str, str, int], budget: _Budget) -> None:
        super().__init__()
        self._expected = expected
        self._budget = budget
        self._hops = 0

    def redirect_request(self, req, fp, code, msg, headers, newurl):  # noqa: D102
        if "\\" in newurl or any(ord(c) < 32 or ord(c) == 127 for c in newurl):
            raise FetchBlocked(f"blocked redirect with unsafe characters: {newurl!r}")
        raw_parts = urllib.parse.urlsplit(newurl)
        if raw_parts.scheme and not raw_parts.netloc:
            raise FetchBlocked(f"blocked opaque redirect: {newurl!r}")
        absolute_newurl = urllib.parse.urljoin(req.full_url, newurl)
        if origin_key_of(absolute_newurl) != self._expected:
            raise FetchBlocked(f"blocked cross-origin redirect: {absolute_newurl!r}")
        new_req = super().redirect_request(req, fp, code, msg, headers, absolute_newurl)
        if new_req is None:
            raise FetchBlocked("blocked redirect (loop or unsupported)")
        self._hops += 1
        if self._hops > MAX_REDIRECTS_PER_FETCH:
            raise FetchBlocked("too many redirects")
        self._budget.take_request()
        if origin_key_of_parts(urllib.parse.urlsplit(new_req.full_url)) != self._expected:
            raise FetchBlocked(f"blocked cross-origin redirect: {new_req.full_url!r}")
        return new_req


def fetch_to(url: str, dest: Path, expected: tuple[str, str, int] | None = None,
             budget: _Budget | None = None, deadline: float | None = None,
             root: Path | None = None) -> str:
    """Download url to dest (one retry); return the content type, or None on 404.

    Raises FetchBlocked for refused URLs/redirects/oversize, BudgetExceeded
    for budget/deadline exhaustion (both non-retryable), RuntimeError for
    ordinary failures after retries.
    """
    if expected is not None and origin_key_of(url) != expected:
        raise FetchBlocked(f"blocked non-same-origin URL: {url!r}")
    if root is not None:
        resolved_root = root.resolve()
        resolved_dest = dest.resolve(strict=False)
        if resolved_dest == resolved_root or not resolved_dest.is_relative_to(resolved_root):
            raise FetchBlocked(f"destination escapes staging root: {dest}")
    if budget is None:
        budget = _Budget()
    last_error: Exception | None = None
    for _attempt in range(2):
        started = time.monotonic()
        tmp: Path | None = None
        try:
            budget.take_request()
            handler = _SameOriginRedirectHandler(expected, budget) if expected else urllib.request.HTTPRedirectHandler()
            opener = urllib.request.build_opener(handler)
            request = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
            with opener.open(request, timeout=SOCKET_TIMEOUT_SECONDS) as response:
                final_url = response.geturl()
                if expected is not None and origin_key_of(final_url) != expected:
                    raise FetchBlocked(f"blocked final URL off-origin: {final_url!r}")
                content_length = response.headers.get("Content-Length")
                if content_length is not None:
                    try:
                        if int(content_length) > MAX_FILE_BYTES:
                            raise FetchBlocked(f"file too large by Content-Length: {url}")
                    except ValueError:
                        pass
                content_type = response.headers.get_content_type()
                dest.parent.mkdir(parents=True, exist_ok=True)
                tmp = dest.parent / f".{dest.name}.tmp{os.getpid()}-{threading.get_ident()}"
                total = 0
                with open(tmp, "wb") as handle:
                    while True:
                        if deadline is not None and time.monotonic() > deadline:
                            raise BudgetExceeded("per-fetch deadline exceeded")
                        chunk = response.read(64 * 1024)
                        if not chunk:
                            break
                        budget.take_bytes(len(chunk))
                        total += len(chunk)
                        if total > MAX_FILE_BYTES:
                            raise FetchBlocked(f"file too large: {url}")
                        handle.write(chunk)
                os.replace(tmp, dest)
                tmp = None
            return content_type
        except (FetchBlocked, BudgetExceeded):
            if tmp is not None:
                tmp.unlink(missing_ok=True)
            raise
        except urllib.error.HTTPError as error:
            if tmp is not None:
                tmp.unlink(missing_ok=True)
            if error.code == 404:
                return None  # dead link on the site; the caller skips it
            last_error = error
            time.sleep(1)
        except Exception as error:  # retry once, then give up loudly
            if tmp is not None:
                tmp.unlink(missing_ok=True)
            last_error = error
            time.sleep(1)
    raise RuntimeError(f"failed to download {url}: {last_error}")


QUOTED_URL_RE = re.compile(r"""(["'`])(https://[^"'`\s]+|/(?:manual|_astro|assets|brand)/[^"'`\s]*)\1""")


def rewrite_file(path: Path, rel: str, origin_host: str,
                 language_sites: dict | None = None, url_prefix: str = "",
                 root: Path | None = None) -> None:
    if root is not None:
        resolved_root = root.resolve()
        resolved = path.resolve(strict=False)
        if resolved == resolved_root or not resolved.is_relative_to(resolved_root):
            raise ValueError(f"rewrite target escapes staging root: {path}")
    if path.stat().st_size > MAX_PARSE_BYTES:
        return  # too large to parse safely; store verbatim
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
        # combined served root. Unsafe encoded paths are left untouched
        # here (they were never fetched); same-origin ones are canonicalized.
        quote, url = match.group(1), match.group(2)
        parts = urllib.parse.urlsplit(url)
        canonical = canonicalize_path(parts.path)
        if canonical is None:
            return match.group(0)
        suffix = ""
        if parts.query:
            suffix += "?" + parts.query
        if parts.fragment:
            suffix += "#" + parts.fragment
        trailing = "/" if parts.path.endswith("/") and not canonical.endswith("/") else ""
        if parts.netloc and parts.netloc != origin_host:
            code = (language_sites or {}).get(parts.netloc)
            if code and (canonical == "/manual" or canonical.startswith("/manual/")):
                return f"{quote}/{code}{canonical}{trailing}{suffix}{quote}"
            return match.group(0)
        if is_allowed(canonical):
            prefix = f"/{url_prefix}" if url_prefix else ""
            return f"{quote}{prefix}{canonical}{trailing}{suffix}{quote}"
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
        canonical = canonicalize_path(target_path)
        if canonical is None:
            return match.group(0)
        return f"url({quote}/{url_prefix}{canonical}{quote})"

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
        language_sites = json.loads(Path(args.language_sites).read_text(encoding="utf-8"))

    site = args.site if args.site.endswith("/") else args.site + "/"
    expected = origin_key_of(site)
    if expected is None:
        parser.error("--site must be a plain HTTPS origin (no userinfo, default port)")
    origin_host = urllib.parse.urlsplit(site).netloc
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    out_root = out.resolve()
    budget = _Budget()
    overall_deadline = time.monotonic() + OVERALL_DEADLINE_SECONDS

    def fetch_deadline() -> float:
        return min(time.monotonic() + PER_FETCH_DEADLINE_SECONDS, overall_deadline)

    seed = fetch_key(urllib.parse.urljoin(site, "manual/"))
    seen: set[str] = {seed}
    reserved_rels: set[str] = set()
    stored: dict[str, str] = {}  # fetch key -> relative file path
    total_bytes = 0

    # Parallel BFS: the site serves each file independently, and sequential
    # requests are latency-bound (~1s each), which made a full language take
    # minutes. Workers only fetch/write distinct files; all bookkeeping
    # (seen/reservations/stored) stays on the main thread, and reservations
    # are taken before submit so queued work counts against the budgets.
    pool = ThreadPoolExecutor(max_workers=workers)
    try:
        futures = {}

        def submit(url: str) -> None:
            canonical = canonicalize_path(urllib.parse.urlsplit(url).path)
            if canonical is None:
                print(f"warning: skipping unsafe URL {url}", flush=True)
                return
            rel = served_file_rel(url, canonical)
            if rel in reserved_rels:
                return  # canonical alias of an already-reserved destination
            if len(seen) > MAX_SEEN or len(reserved_rels) >= MAX_FILES:
                raise BudgetExceeded("file/URL reservation limit exceeded")
            reserved_rels.add(rel)
            dest = safe_dest(out_root, rel)
            if dest is None:
                print(f"warning: skipping escaping path for {url}", flush=True)
                return
            future = pool.submit(fetch_to, url, dest, expected, budget, fetch_deadline(), out_root)
            futures[future] = (url, rel)

        submit(seed)
        while futures:
            done, _pending = wait(futures, timeout=1, return_when=FIRST_COMPLETED)
            if not done:
                if time.monotonic() > overall_deadline:
                    raise BudgetExceeded("overall deadline exceeded")
                continue
            for future in done:
                url, rel = futures.pop(future)
                try:
                    content_type = future.result()
                except FetchBlocked as error:
                    if url == seed:
                        raise RuntimeError(f"seed fetch blocked: {error}") from error
                    print(f"warning: skipping blocked {url}: {error}", flush=True)
                    continue
                except RuntimeError:
                    if url == seed:
                        raise
                    print(f"warning: skipping unreachable {url}", flush=True)
                    continue
                if content_type is None:
                    continue  # dead link on the site; already warned enough
                stored[url] = rel
                if len(stored) % 25 == 0:
                    print(f"...{len(stored)} files, {budget.bytes_used // 1024} KiB", flush=True)
                dest = out_root / rel
                if content_type in ("text/html", "text/css", "text/javascript", "application/javascript") or rel.endswith((".html", ".css", ".js")):
                    if dest.stat().st_size > MAX_PARSE_BYTES:
                        continue
                    text = dest.read_text(encoding="utf-8", errors="ignore")
                    for next_url in extract_links(text, url, origin_host):
                        if next_url not in seen:
                            if len(seen) >= MAX_SEEN:
                                raise BudgetExceeded("seen URL limit exceeded")
                            seen.add(next_url)
                            submit(next_url)
    finally:
        pool.shutdown(wait=False, cancel_futures=True)

    if len(stored) < 10:
        print(f"error: only {len(stored)} files downloaded; refusing to publish", file=sys.stderr)
        return 1
    total_bytes = budget.bytes_used

    # Runtime-built asset URLs (`/assets/images/theme-previews/${id}.webp`):
    # harvest template directories and candidate ids from the downloaded
    # JS/HTML, then fetch each concrete file that exists. Candidates count
    # against the same seen/file/byte budgets as phase 1.
    templates: set[tuple[str, str]] = set()
    slugs: set[str] = set()
    for rel in list(stored.values()):
        if rel.endswith((".html", ".css", ".js")):
            dest = safe_dest(out_root, rel)
            if dest is None or dest.stat().st_size > MAX_PARSE_BYTES:
                continue
            text = dest.read_text(encoding="utf-8", errors="ignore")
            templates |= find_template_dirs(text)
            slugs |= find_slugs(text)
    if len(templates) > MAX_TEMPLATE_DIRS or len(slugs) > MAX_TEMPLATE_SLUGS:
        print("error: template expansion scan limits exceeded; refusing to publish", file=sys.stderr)
        return 1

    template_tasks: dict[str, str] = {}  # url -> relative file path
    for directory, ext in sorted(templates):
        for slug in sorted(slugs):
            url_path = f"{directory}{slug}{ext}"
            canonical = canonicalize_path(url_path)
            if canonical is None:
                continue
            rel = served_file_rel(url_path, canonical)
            if rel in reserved_rels:
                continue
            url = fetch_key(urllib.parse.urljoin(site, url_path.lstrip("/")))
            template_tasks[url] = rel
    if len(reserved_rels) + len(template_tasks) > MAX_FILES or len(seen) + len(template_tasks) > MAX_SEEN:
        print("error: template expansion would exceed file/URL budgets; refusing to publish", file=sys.stderr)
        return 1

    if template_tasks:
        for url, rel in template_tasks.items():
            seen.add(url)
            reserved_rels.add(rel)
        pool = ThreadPoolExecutor(max_workers=workers)
        try:
            futures = {}
            for url, rel in template_tasks.items():
                dest = safe_dest(out_root, rel)
                if dest is None:
                    continue
                future = pool.submit(fetch_to, url, dest, expected, budget, fetch_deadline(), out_root)
                futures[future] = (url, rel)
            for future in as_completed(futures):
                url, rel = futures[future]
                try:
                    content_type = future.result()
                except (FetchBlocked, RuntimeError):
                    continue
                if content_type is None:
                    continue
                stored[url] = rel
        finally:
            pool.shutdown(wait=False, cancel_futures=True)
        total_bytes = budget.bytes_used

    rewritten_bytes = 0
    for rel in stored.values():
        if rel.endswith((".html", ".css", ".js")):
            dest = safe_dest(out_root, rel)
            if dest is None:
                print(f"error: stored path escapes staging: {rel}", file=sys.stderr)
                return 1
            rewrite_file(dest, rel, origin_host, language_sites, args.url_prefix, root=out_root)
    for rel in set(stored.values()):
        rewritten_bytes += (out_root / rel).stat().st_size
    if rewritten_bytes > MAX_TOTAL_BYTES:
        print("error: rewritten copy exceeds total size limit; refusing to publish", file=sys.stderr)
        return 1

    print(f"OFFLINE_MANUAL_STATS files={len(stored)} bytes={rewritten_bytes}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
