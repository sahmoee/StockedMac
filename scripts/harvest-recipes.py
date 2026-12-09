#!/usr/bin/env python3
"""
harvest-recipes.py — Batch recipe URL harvester for Stocked Mac.

Reads source definitions from default-sources.json (auto-located relative to
this script), fetches each source's sitemaps, verifies page-level Recipe JSON-LD rather than treating sitemap listings as
recipes, and writes queue candidates to a plain-text file for Stocked Mac.
This tool never imports or publishes; Stocked still reviews each candidate,
its contents, actual photo and redistribution permissions.

Features
--------
- Loads every priority-ordered source defined in default-sources.json automatically.
- Resolves sitemap indexes recursively (sitemap index → child sitemaps → URLs).
- Filters by recipeURLPatterns; excludes by excludedURLPatterns.
- Respects minimumDelaySeconds between requests.
- Graceful Ctrl-C: saves a checkpoint on interrupt so the next run resumes.
- Checkpoint resume: already-harvested sources are skipped on restart.
- Per-source daily-request-limit guard (no more than N HTTP requests per run).
- Bounded gzip-aware downloads with a declared StockedBot user agent.
- Only configured publisher hosts; HTTPS, robots checks and no redirects.
- Automatically quarantines sources returning 401/402/403/429/451 in a local
  harvest-source-health.json file, without rewriting the shipped source catalog.
- Dry-run mode: prints what would be fetched without making any network calls.

Usage
-----
    # Harvest all enabled sources
    python3 harvest-recipes.py

    # Harvest specific sources by id
    python3 harvest-recipes.py --sources allrecipes seriouseats

    # List available sources and exit
    python3 harvest-recipes.py --list

    # Resume from a previous checkpoint
    python3 harvest-recipes.py --resume

    # Dry run (no network calls, no output files written)
    python3 harvest-recipes.py --dry-run

    # Custom output file
    python3 harvest-recipes.py --output ~/Desktop/recipe-urls.txt

    # Limit total URLs collected per source
    python3 harvest-recipes.py --limit 200

    # Show verbose progress
    python3 harvest-recipes.py --verbose
"""

import argparse
import gzip
import http.client
import io
import ipaddress
import socket
import ssl
from html.parser import HTMLParser
from urllib.parse import urlsplit, urlunsplit
from urllib.robotparser import RobotFileParser
import json
import os
import sys
import time
import signal
import urllib.request
import urllib.error
import xml.etree.ElementTree as ET
from pathlib import Path
from datetime import datetime

# ---------------------------------------------------------------------------
# Locate project files relative to this script
# ---------------------------------------------------------------------------

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent
SOURCES_FILE = REPO_ROOT / "default-sources.json"
DEFAULT_OUTPUT = REPO_ROOT / "harvested-urls.txt"
CHECKPOINT_FILE = REPO_ROOT / "harvest-checkpoint.json"
HEALTH_FILE = REPO_ROOT / "harvest-source-health.json"

# ---------------------------------------------------------------------------
# XML namespace helpers for sitemap parsing
# ---------------------------------------------------------------------------

SITEMAP_NS = {
    "sm": "http://www.sitemaps.org/schemas/sitemap/0.9",
    "image": "http://www.google.com/schemas/sitemap-image/1.1",
    "news": "http://www.google.com/schemas/sitemap-news/0.9",
}

USER_AGENT = "StockedBot/1.0"
MAX_BYTES = 2 * 1024 * 1024
MAX_ROBOTS = 128 * 1024
SOURCE_SECONDS = 90
RUN_SECONDS = 300
MAX_REQUESTS_PER_SOURCE = 150
CHECKPOINT_FORMAT = "verified-recipe-v1"

# ---------------------------------------------------------------------------
# Interrupt handler — set when Ctrl-C is pressed
# ---------------------------------------------------------------------------

_interrupted = False


def _handle_sigint(sig, frame):
    global _interrupted
    if not _interrupted:
        print("\n[!] Interrupt received — finishing current source then saving checkpoint …", flush=True)
        _interrupted = True


signal.signal(signal.SIGINT, _handle_sigint)


# ---------------------------------------------------------------------------
# HTTP helpers
# ---------------------------------------------------------------------------

class PublicHTTPS(http.client.HTTPSConnection):
    """Use the checked numeric address, retaining TLS validation of the real host."""
    def __init__(self, host, address, timeout):
        super().__init__(host, timeout=timeout, context=ssl.create_default_context())
        self.address = address
        self.deadline = time.monotonic() + timeout

    def connect(self):
        raw = socket.create_connection((self.address, 443), self.timeout)
        try:
            self.sock = self._context.wrap_socket(raw, server_hostname=self.host)
        except BaseException:
            raw.close()
            raise


def _public_address(host):
    results = socket.getaddrinfo(host, 443, type=socket.SOCK_STREAM)
    addresses = [row[4][0] for row in results]
    parsed = [ipaddress.ip_address(a) for a in addresses]
    if not parsed or any(not a.is_global or a.is_multicast or a.is_reserved or a.is_private
                         or a.is_loopback or a.is_link_local or a.is_unspecified for a in parsed):
        raise ValueError("publisher DNS is not exclusively public")
    return addresses[0]


def _url_on_hosts(value, hosts):
    if not isinstance(value, str) or len(value) > 2048 or any(ord(c) <= 32 for c in value):
        return None
    try:
        u = urlsplit(value)
        if (u.scheme != "https" or u.hostname not in hosts or u.port not in (None, 443)
                or u.username is not None or u.password is not None or "\\" in value
                or u.query or u.fragment or not u.hostname):
            return None
        if not u.path.startswith("/") and u.path:
            return None
        return urlunsplit(("https", u.hostname, u.path or "/", "", ""))
    except ValueError:
        return None


class SourceReader:
    """Per run, a bounded and paced HTTP session for one configured publisher."""
    def __init__(self, source, run_deadline=float("inf")):
        hosts = {str(h).lower() for h in source.get("domains", []) if isinstance(h, str)}
        try:
            home = urlsplit(source.get("baseURL", "")).hostname
            if home:
                hosts.add(home)
        except ValueError:
            pass
        self.hosts = hosts | {("www." + h if not h.startswith("www.") else h[4:]) for h in hosts}
        self.delay = min(20, max(1, float(source.get("minimumDelaySeconds", 1))))
        self.remaining = max(0, min(MAX_REQUESTS_PER_SOURCE, int(source.get("dailyRequestLimit", 100))))
        self.deadline = min(run_deadline, time.monotonic() + SOURCE_SECONDS)
        self.last_request = {}
        self.robots = {}
        self.seen_maps = set()
        self.verified = {}
        self.candidates = []

    def normalize(self, url):
        return _url_on_hosts(url, self.hosts)

    @property
    def available(self):
        return not _interrupted and self.remaining > 0 and time.monotonic() < self.deadline

    def _request(self, url, cap):
        url = self.normalize(url)
        if not url or not self.available:
            raise ValueError("unsupported URL or publisher budget reached")
        u = urlsplit(url)
        rules = self.robots.get(u.hostname)
        publisher_delay = rules.crawl_delay("StockedBot") if rules else None
        publisher_rate = rules.request_rate("StockedBot") if rules else None
        rate_delay = publisher_rate.seconds / publisher_rate.requests if publisher_rate and publisher_rate.requests else 0
        delay = max(self.delay, publisher_delay or 0, rate_delay)
        wait = max(0, self.last_request.get(u.hostname, 0) + delay - time.monotonic())
        if time.monotonic() + wait >= self.deadline:
            raise ValueError("publisher pacing exceeds this run")
        if wait:
            time.sleep(wait)
        self.remaining -= 1
        self.last_request[u.hostname] = time.monotonic()
        connection = PublicHTTPS(u.hostname, _public_address(u.hostname),
                                 max(0.1, min(12, self.deadline - time.monotonic())))
        try:
            connection.request("GET", u.path, headers={"User-Agent": USER_AGENT,
                    "Accept": "text/html,application/xml,text/xml,text/plain", "Accept-Encoding": "gzip"})
            with connection.getresponse() as response:
                if response.status in {401, 402, 403, 429, 451}:
                    raise SourceAccessLimited(url, response.status)
                # No redirects (including robots) and no alternate access paths.
                if response.status != 200:
                    raise urllib.error.HTTPError(url, response.status, "publisher response", None, None)
                data = bytearray()
                while True:
                    if time.monotonic() >= min(self.deadline, connection.deadline):
                        raise TimeoutError("publisher response timed out")
                    chunk = response.read1(min(65536, cap + 1 - len(data)))
                    if not chunk:
                        break
                    data += chunk
                    if len(data) > cap:
                        raise ValueError("publisher response exceeds its size limit")
                if response.getheader("Content-Encoding", "").lower() == "gzip" or data[:2] == b"\x1f\x8b":
                    with gzip.GzipFile(fileobj=io.BytesIO(data)) as stream:
                        data = stream.read(cap + 1)
                    if len(data) > cap:
                        raise ValueError("expanded publisher response exceeds its size limit")
                return bytes(data), response.getheader("Content-Type", "").lower()
        finally:
            connection.close()

    def allowed(self, url):
        host = urlsplit(url).hostname
        if host not in self.robots:
            parser = RobotFileParser()
            try:
                data, _ = self._request("https://" + host + "/robots.txt", MAX_ROBOTS)
                if b"<html" in data[:256].lower():
                    self.robots[host] = None
                    return False
                parser.parse(data.decode("utf-8-sig").splitlines())
            except urllib.error.HTTPError as exc:
                if exc.code not in (404, 410):
                    self.robots[host] = None
                    return False
                parser.parse([])
            except (ValueError, OSError, http.client.HTTPException):
                self.robots[host] = None
                return False
            self.robots[host] = parser
        rules = self.robots[host]
        return bool(rules and rules.can_fetch("StockedBot", url))

    def fetch(self, url):
        url = self.normalize(url)
        if not url or not self.allowed(url):
            raise ValueError("publisher or path is not approved by robots policy")
        return self._request(url, MAX_BYTES)


class RecipeScripts(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=False)
        self.active = False
        self.chunks = []
        self.scripts = []
        self.canonical = []

    def handle_starttag(self, tag, attrs):
        values = dict(attrs)
        if tag == "link" and "canonical" in (values.get("rel") or "").lower().split():
            self.canonical.append(values.get("href"))
        if tag == "script":
            self.active = (values.get("type") or "").lower().strip() == "application/ld+json"
            self.chunks = []

    def handle_data(self, data):
        if self.active:
            self.chunks.append(data)

    def handle_endtag(self, tag):
        if tag == "script" and self.active:
            self.active = False
            self.scripts.append("".join(self.chunks))


def _types(node):
    value = node.get("@type", [])
    values = [value] if isinstance(value, str) else value if isinstance(value, list) else []
    return {v.removeprefix("https://schema.org/").removeprefix("http://schema.org/")
            for v in values if isinstance(v, str)}


def _matching_url(value, current):
    if isinstance(value, dict):
        value = value.get("@id") or value.get("url")
    if not isinstance(value, str):
        return False
    if value.startswith("#"):
        return True  # explicit same-page node
    candidate = _url_on_hosts(value.split("#", 1)[0], {urlsplit(current).hostname})
    return bool(candidate and candidate.rstrip("/") == current.rstrip("/"))


def _has_step(value, depth=0):
    if depth > 4:
        return False
    if isinstance(value, str):
        return bool(value.strip())
    if isinstance(value, list):
        return any(_has_step(v, depth + 1) for v in value)
    if isinstance(value, dict):
        if "HowToStep" in _types(value):
            return _has_step(value.get("text"), depth + 1)
        if "HowToSection" in _types(value):
            return _has_step(value.get("itemListElement"), depth + 1)
    return False


def _has_photo_hint(value, depth=0):
    if depth > 3:
        return False
    if isinstance(value, list):
        return any(_has_photo_hint(v, depth + 1) for v in value)
    if isinstance(value, dict):
        return _has_photo_hint(value.get("contentUrl") or value.get("url"), depth + 1)
    if not isinstance(value, str) or len(value) > 2048:
        return False
    try:
        u = urlsplit(value)
        return (u.scheme == "https" and bool(u.hostname) and "." in u.hostname
                and u.username is None and u.password is None)
    except ValueError:
        return False


def page_is_recipe(data, url):
    """Accept page-level Recipe objects, never cards hidden inside a list."""
    if len(data) > MAX_BYTES:
        return False
    parser = RecipeScripts()
    parser.feed(data.decode("utf-8", errors="replace"))
    if parser.canonical and not all(_matching_url(v, url) for v in parser.canonical):
        return False
    nodes = []
    top_level = []
    for block in parser.scripts[:32]:
        try:
            parsed = json.loads(block)
        except (ValueError, RecursionError):
            continue
        entries = parsed if isinstance(parsed, list) else [parsed]
        for entry in entries[:200]:
            if not isinstance(entry, dict):
                continue
            nodes.append(entry)
            top_level.append(entry)
            graph = entry.get("@graph")
            if isinstance(graph, list):
                nodes.extend(v for v in graph[:200] if isinstance(v, dict))

    if any(_types(n) & {"CollectionPage", "ItemList", "SearchResultsPage"} for n in nodes):
        return False
    webpage_entities = [n["mainEntity"] for n in nodes
                        if "WebPage" in _types(n) and "mainEntity" in n]
    direct = [v for v in webpage_entities if isinstance(v, dict) and "Recipe" in _types(v)]
    references = [v.get("@id", "") if isinstance(v, dict) else v for v in webpage_entities]
    for n in nodes + direct:
        if "Recipe" not in _types(n) or not isinstance(n.get("name"), str) or not n["name"].strip():
            continue
        ingredients = n.get("recipeIngredient")
        if not isinstance(ingredients, list) or not any(isinstance(v, str) and v.strip() for v in ingredients):
            continue
        if not _has_step(n.get("recipeInstructions")) or not _has_photo_hint(n.get("image")):
            continue
        hints = [n[k] for k in ("url", "@id", "mainEntityOfPage") if n.get(k)]
        if hints and not all(_matching_url(v, url) for v in hints):
            continue
        if n in direct or (n.get("@id") and n["@id"] in references) or hints:
            return True
    # A single top-level Recipe on the original canonical page is common.
    recipes = [n for n in nodes if "Recipe" in _types(n)]
    if len(recipes) == 1 and recipes[0] in top_level and not webpage_entities:
        n = recipes[0]
        return (not any(n.get(k) for k in ("url", "@id", "mainEntityOfPage"))
                and isinstance(n.get("name"), str) and bool(n["name"].strip())
                and isinstance(n.get("recipeIngredient"), list)
                and any(isinstance(i, str) and i.strip() for i in n["recipeIngredient"])
                and _has_step(n.get("recipeInstructions")) and _has_photo_hint(n.get("image")))
    return False


# ---------------------------------------------------------------------------
# Sitemap parsing
# ---------------------------------------------------------------------------

def _tag(element: ET.Element) -> str:
    """Return the local tag name, stripping any namespace."""
    tag = element.tag
    if "}" in tag:
        return tag.split("}", 1)[1]
    return tag


def _is_sitemap_index(root: ET.Element) -> bool:
    return _tag(root) == "sitemapindex"


def _extract_locs(root: ET.Element) -> list:
    """Return all <loc> text values from a sitemap or sitemap index element."""
    locs = []
    for child in root:
        for grandchild in child:
            if _tag(grandchild) == "loc" and grandchild.text:
                locs.append(grandchild.text.strip())
    return locs


def harvest_sitemap(reader, sitemap_url, include, exclude, limit, verbose, depth=0):
    """Follow only configured publisher sitemap paths, within one shared budget."""
    sitemap_url = reader.normalize(sitemap_url)
    if not sitemap_url or sitemap_url in reader.seen_maps or depth > 6 or not reader.available:
        return []
    reader.seen_maps.add(sitemap_url)
    if verbose:
        print(f"  Checking sitemap: {sitemap_url}", file=sys.stderr)
    try:
        data, _ = reader.fetch(sitemap_url)
        # Sitemaps do not need entity declarations or external resources.
        if b"<!DOCTYPE" in data.upper() or b"<!ENTITY" in data.upper():
            return []
        root = ET.fromstring(data)
    except (OSError, ValueError, ET.ParseError, http.client.HTTPException):
        return []
    found = []
    for raw in _extract_locs(root):
        if not reader.available or len(found) >= limit:
            break
        url = reader.normalize(raw)
        if not url:
            continue
        if _is_sitemap_index(root):
            found.extend(harvest_sitemap(reader, url, include, exclude, limit - len(found), verbose, depth + 1))
        elif _tag(root) == "urlset" and _matches(url, include, exclude) and url not in reader.verified:
            try:
                data, kind = reader.fetch(url)
                verified = ("html" in kind and page_is_recipe(data, url))
            except (OSError, ValueError, http.client.HTTPException):
                verified = False
            reader.verified[url] = verified
            if verified:
                reader.candidates.append(url)
                found.append(url)
    return found


def _matches(url: str, include_patterns: list, exclude_patterns: list) -> bool:
    """
    Return True if *url* should be kept.

    If *include_patterns* is empty every URL passes the include check.
    The URL is then rejected if it matches any exclude pattern.
    """
    if include_patterns:
        if not any(p in url for p in include_patterns):
            return False
    if any(p in url for p in exclude_patterns):
        return False
    return True


class SourceAccessLimited(RuntimeError):
    """The site explicitly refused or limited automated recipe access."""

    def __init__(self, url: str, status: int):
        super().__init__(f"HTTP {status} from {url}")
        self.url = url
        self.status = status


# ---------------------------------------------------------------------------
# Checkpoint helpers
# ---------------------------------------------------------------------------

def load_checkpoint() -> dict:
    if CHECKPOINT_FILE.exists():
        try:
            with open(CHECKPOINT_FILE) as f:
                return json.load(f)
        except (json.JSONDecodeError, OSError):
            pass
    return {"completed": [], "urls": {}}


def save_checkpoint(checkpoint: dict) -> None:
    try:
        with open(CHECKPOINT_FILE, "w") as f:
            json.dump(checkpoint, f, indent=2)
        print(f"[✓] Checkpoint saved to {CHECKPOINT_FILE}", file=sys.stderr, flush=True)
    except OSError as exc:
        print(f"[warn] Could not save checkpoint: {exc}", file=sys.stderr)


def clear_checkpoint() -> None:
    if CHECKPOINT_FILE.exists():
        CHECKPOINT_FILE.unlink()


# ---------------------------------------------------------------------------
# Source loading
# ---------------------------------------------------------------------------

def load_sources(sources_file: Path) -> list:
    if not sources_file.exists():
        print(f"Error: sources file not found: {sources_file}", file=sys.stderr)
        sys.exit(1)
    with open(sources_file) as f:
        return json.load(f)


def filter_sources(sources: list, ids: list, only_enabled: bool) -> list:
    if ids:
        wanted = set(ids)
        sources = [s for s in sources if s.get("id") in wanted]
        missing = wanted - {s.get("id") for s in sources}
        if missing:
            print(f"[warn] Unknown source ids: {', '.join(sorted(missing))}", file=sys.stderr)
    if only_enabled:
        sources = [s for s in sources if s.get("enabled", True) and s.get("discoveryEnabled", True)]
    return sources


# ---------------------------------------------------------------------------
# Harvest one source
# ---------------------------------------------------------------------------

def harvest_source(source, limit, verbose, dry_run, run_deadline=float("inf")):
    reader = SourceReader(source, run_deadline)
    for raw in source.get("sitemapURLs", []):
        url = reader.normalize(raw)
        if not url:
            continue
        if dry_run:
            print(f"  [dry-run] would check publisher policy and sitemap: {url}")
            continue
        if not reader.available or len(reader.candidates) >= limit:
            break
        try:
            harvest_sitemap(reader, url, source.get("recipeURLPatterns", []),
                            source.get("excludedURLPatterns", []), limit - len(reader.candidates), verbose)
        except SourceAccessLimited as exc:
            source["discoveryEnabled"] = False
            source["health"] = "paused" if exc.status == 429 else "blocked"
            print(f"  [limited] HTTP {exc.status}; paused {source.get('id', 'publisher')}.", file=sys.stderr)
            break
    return reader.candidates


def load_source_health(sources: list) -> None:
    """Apply local access-limit decisions without editing the shipped catalog."""
    if not HEALTH_FILE.exists():
        return
    try:
        states = json.loads(HEALTH_FILE.read_text())
    except (OSError, json.JSONDecodeError):
        return
    for source in sources:
        if source.get("id") in states:
            source.update(states[source["id"]])


def persist_source_health(sources: list) -> None:
    states = {
        source.get("id"): {
            "discoveryEnabled": source.get("discoveryEnabled", True),
            "health": source.get("health", "unknown"),
            "notes": source.get("notes"),
        }
        for source in sources
        if source.get("id") and source.get("health") in {"paused", "blocked"}
    }
    with open(HEALTH_FILE, "w") as handle:
        json.dump(states, handle, indent=2, ensure_ascii=False)
        handle.write("\n")


# ---------------------------------------------------------------------------
# Output
# ---------------------------------------------------------------------------

def write_output(all_urls: dict, output_path: Path, append: bool) -> None:
    """Write a flat newline-separated list of all URLs to *output_path*."""
    mode = "a" if append else "w"
    with open(output_path, mode) as f:
        if not append:
            f.write(f"# Harvested by harvest-recipes.py — {datetime.now().strftime('%Y-%m-%d %H:%M')}\n")
            f.write("# Add these verified candidate URLs to Stocked Mac Queue. Review photo and rights before importing.\n\n")
        for source_id, urls in all_urls.items():
            if urls:
                f.write(f"## {source_id}\n")
                for url in urls:
                    f.write(url + "\n")
                f.write("\n")
    total = sum(len(v) for v in all_urls.values())
    print(f"\n[✓] Wrote {total} URLs to {output_path}")


def print_flat(all_urls: dict) -> None:
    """Print just the URLs to stdout — useful for piping."""
    for urls in all_urls.values():
        for url in urls:
            print(url)


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------

def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    p.add_argument(
        "--sources", "-s",
        nargs="+",
        metavar="ID",
        help="Harvest only these source IDs (default: all enabled sources).",
    )
    p.add_argument(
        "--list", "-l",
        action="store_true",
        help="List available sources and exit.",
    )
    p.add_argument(
        "--output", "-o",
        type=Path,
        default=DEFAULT_OUTPUT,
        metavar="FILE",
        help=f"Output file (default: {DEFAULT_OUTPUT.name}).",
    )
    p.add_argument(
        "--stdout",
        action="store_true",
        help="Print URLs to stdout instead of writing a file.",
    )
    p.add_argument(
        "--limit", "-n",
        type=int,
        default=500,
        metavar="N",
        help="Maximum URLs to collect per source (default: 500).",
    )
    p.add_argument(
        "--resume",
        action="store_true",
        help="Resume from a previous checkpoint (skip already-harvested sources).",
    )
    p.add_argument(
        "--reset",
        action="store_true",
        help="Delete the checkpoint file and start fresh.",
    )
    p.add_argument(
        "--dry-run",
        action="store_true",
        help="Print what would be fetched without making network calls.",
    )
    p.add_argument(
        "--verbose", "-v",
        action="store_true",
        help="Show detailed progress.",
    )
    p.add_argument(
        "--all",
        action="store_true",
        help=argparse.SUPPRESS,
    )
    return p


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()

    # Load sources
    sources = load_sources(SOURCES_FILE)
    load_source_health(sources)

    if args.list:
        print(f"{'ID':<30} {'Name':<35} {'Enabled':<8} {'Sitemaps'}")
        print("-" * 90)
        for s in sources:
            enabled = "yes" if s.get("enabled", True) and s.get("discoveryEnabled", True) else "no"
            sitemap_count = len(s.get("sitemapURLs", []))
            print(f"{s.get('id','?'):<30} {s.get('name','?'):<35} {enabled:<8} {sitemap_count}")
        print(f"\nTotal: {len(sources)} sources")
        return 0

    if args.all and not args.list:
        parser.error("disabled and access-limited sources cannot be crawled")
    if args.reset and args.dry_run:
        parser.error("--reset cannot be combined with a no-write dry run")
    if args.reset:
        clear_checkpoint()
        print("[✓] Checkpoint cleared.", file=sys.stderr)

    # Handle checkpoint resume
    checkpoint = load_checkpoint() if args.resume else {"completed": [], "urls": {}}
    if checkpoint.get("urls") and checkpoint.get("format") != CHECKPOINT_FORMAT:
        parser.error("old checkpoint contains unverified URLs; start fresh with --reset without --resume")
    already_done = set(checkpoint.get("completed", []))
    all_collected: dict = dict(checkpoint.get("urls", {}))

    # Filter to requested sources
    work_sources = filter_sources(sources, args.sources, True)

    if args.resume:
        work_sources = [s for s in work_sources if s.get("id") not in already_done]
        if already_done:
            print(f"[resume] Skipping {len(already_done)} already-completed source(s).", file=sys.stderr)

    if not work_sources:
        print("No sources to harvest. Use --list to see available sources.")
        return 0

    print(f"Checking {len(work_sources)} source(s). Ctrl-C to pause and save checkpoint.\n", file=sys.stderr)

    run_deadline = time.monotonic() + RUN_SECONDS
    attempted = 0
    for source in work_sources:
        if _interrupted or time.monotonic() >= run_deadline:
            break
        source_id = source.get("id", "?")
        urls = harvest_source(source, min(500, max(1, args.limit)), args.verbose, args.dry_run, run_deadline)
        all_collected[source_id] = urls
        if not _interrupted:
            already_done.add(source_id)
            attempted += 1

    if not args.dry_run and any(not source.get("discoveryEnabled", True) and source.get("health") in {"paused", "blocked"}
           for source in work_sources):
        persist_source_health(sources)
        print(f"[✓] Saved access-limited source removals to {HEALTH_FILE.name}.", file=sys.stderr)

    # Save checkpoint if interrupted or explicitly resuming
    unfinished = _interrupted or attempted < len(work_sources)
    if not args.dry_run and (unfinished or args.resume):
        save_checkpoint({"format": CHECKPOINT_FORMAT, "completed": list(already_done), "urls": all_collected})

    if not all_collected:
        print("No URLs collected.")
        return 0

    total = sum(len(v) for v in all_collected.values())

    if args.dry_run:
        print(f"\n[dry-run] Would have written {total} URLs.")
        return 0

    if args.stdout:
        print_flat(all_collected)
    else:
        write_output(all_collected, args.output, append=False)

    if unfinished:
        print("\n[!] Run again with --resume to continue from where you left off.", file=sys.stderr)
        return 1

    # Clean up checkpoint on success
    if not args.resume:
        pass  # keep any existing checkpoint untouched
    else:
        clear_checkpoint()
        print("[✓] All sources complete — checkpoint cleared.", file=sys.stderr)

    return 0


if __name__ == "__main__":
    sys.exit(main())
