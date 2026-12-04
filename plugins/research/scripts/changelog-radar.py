#!/usr/bin/env python3
"""Mechanical steps of the changelog-radar skill: harvest, profile, prefilter, advance.

The judgment steps (evaluating relevance to open issues, assessing impact on repo code,
drafting the issue) stay with the model running the skill. Everything here is deterministic,
so it can be tested without network dependencies.

  harvest    fetch changelog RSS/Atom feeds and parse into normalized JSON records
  profile    build interest/technology profile from .claude/maintainerd.json, workflows,
             and dependency files
  prefilter  filter harvested records against state (dropping seen IDs and older items)
             and match against the repo profile
  advance    update the state high-water mark and remember recently seen record IDs

Standard library only. Exit status is non-zero on any failure, with the reason on stderr.
"""

import argparse
import contextlib
import datetime as dt
import email.utils
import hashlib
import http.client
import ipaddress
import json
import os
import re
import socket
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET

try:
    import fcntl
except ImportError:
    fcntl = None

try:
    import msvcrt
except ImportError:
    msvcrt = None

STATE_VERSION = 1
DEFAULT_FEED = "https://github.blog/changelog/feed/"
DEFAULT_STATE_DIR = "planning/changelog-radar"
RECENT_IDS_KEEP = 500
LOOKBACK_DAYS = 30
BACKOFF = [5, 15, 30]
MAX_FEED_PAGES = 10
FUTURE_SKEW_HOURS = 24
_ORIG_URLOPEN = urllib.request.urlopen

WORD = re.compile(r"[a-z0-9]+(?:-[a-z0-9]+)*")
STOPWORDS = frozenset({
    "a", "about", "all", "an", "and", "any", "are", "as", "at", "be", "been", "being",
    "by", "for", "from", "has", "have", "in", "is", "it", "its", "new", "now", "of",
    "on", "or", "our", "out", "over", "so", "some", "than", "that", "the", "their",
    "then", "there", "these", "they", "this", "to", "under", "up", "was", "we", "were",
    "what", "when", "where", "which", "while", "who", "will", "with", "you", "your",
})

COMMAND_STOPWORDS = STOPWORDS | {
    "run", "check", "test", "lint", "format", "build", "exec", "cmd", "sh", "bash",
    "python", "node", "cli", "gh", "set", "env", "echo", "true", "false", "all",
    "src", "dir", "path", "file", "scripts", "script", "args", "exit",
}


def die(msg):
    sys.exit(f"changelog-radar: {msg}")


def utc_now():
    """Return current UTC datetime."""
    return dt.datetime.now(dt.timezone.utc)


def parse_rfc822_or_iso(date_str):
    """Parse either RFC 822 (RSS) or ISO 8601 (Atom) into an ISO UTC datetime string."""
    if not date_str:
        return None
    date_str = date_str.strip()
    # Try RFC 822 first (standard in RSS)
    try:
        parsed_tuple = email.utils.parsedate_to_datetime(date_str)
        if parsed_tuple.tzinfo is None:
            parsed_tuple = parsed_tuple.replace(tzinfo=dt.timezone.utc)
        return parsed_tuple.astimezone(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    except Exception:
        pass
    # Try ISO 8601 (standard in Atom)
    try:
        clean = date_str.replace("Z", "+00:00")
        parsed = dt.datetime.fromisoformat(clean)
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=dt.timezone.utc)
        return parsed.astimezone(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    except Exception:
        pass
    return None


def parse_iso_dt(date_str):
    """Parse ISO UTC datetime string back into datetime object."""
    if not date_str:
        return None
    try:
        clean = date_str.replace("Z", "+00:00")
        parsed = dt.datetime.fromisoformat(clean)
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=dt.timezone.utc)
        return parsed
    except Exception:
        return None


def clean_html(text):
    """Strip basic HTML tags and collapse whitespace."""
    if not text:
        return ""
    text = re.sub(r"<[^>]+>", " ", text)
    return re.sub(r"\s+", " ", text).strip()


def extract_xhtml_text(content_elem):
    """Extract and normalize text from an ElementTree node with space delimiters."""
    if content_elem is None:
        return ""
    raw_text = " ".join(content_elem.itertext())
    return re.sub(r"\s+", " ", raw_text).strip()


def get_atom_link(entry_elem, ns="{http://www.w3.org/2005/Atom}"):
    """Extract canonical entry URL, preferring rel='alternate' or elements without rel."""
    links = entry_elem.findall(f"{ns}link") if ns else []
    if not links:
        links = entry_elem.findall("{http://www.w3.org/2005/Atom}link") or entry_elem.findall("link")
    for l in links:
        rel = l.attrib.get("rel", "alternate").strip()
        if rel == "alternate" and "href" in l.attrib:
            return l.attrib["href"].strip()
    for l in links:
        if "href" in l.attrib:
            return l.attrib["href"].strip()
    return ""


# ── state ────────────────────────────────────────────────────────────────────────────────


def read_json_file(path):
    """Read a JSON file, tolerating UTF-8, UTF-8-BOM, and UTF-16 (from PowerShell > redirects)."""
    with open(path, "rb") as f:
        raw = f.read()
    if raw.startswith(b"\xff\xfe") or raw.startswith(b"\xfe\xff"):
        text = raw.decode("utf-16")
    elif raw.startswith(b"\xef\xbb\xbf"):
        text = raw.decode("utf-8-sig")
    else:
        text = raw.decode("utf-8", errors="replace")
    return json.loads(text)


def _emit_lock_wait_signal(signal_path):
    if signal_path:
        with open(signal_path, "w", encoding="utf-8") as sf:
            sf.write("waiting")


@contextlib.contextmanager
def locked_state(state_path, wait_signal_path=None):
    """Context manager to lock shared state across read, check, and write (prevents CAS races)."""
    if not state_path:
        yield
        return
    signal_path = wait_signal_path or os.environ.get("CHANGELOG_RADAR_LOCK_WAIT_FILE")
    lock_name = f"changelog-radar-{hashlib.sha256(os.path.abspath(state_path).encode('utf-8')).hexdigest()[:16]}.lock"
    lock_path = os.path.join(tempfile.gettempdir(), lock_name)
    with open(lock_path, "a+b") as lock_f:
        if fcntl is not None:
            _emit_lock_wait_signal(signal_path)
            fcntl.flock(lock_f.fileno(), fcntl.LOCK_EX)
            try:
                yield
            finally:
                try:
                    fcntl.flock(lock_f.fileno(), fcntl.LOCK_UN)
                except OSError:
                    pass
        elif msvcrt is not None:
            lock_f.seek(0, os.SEEK_END)
            if lock_f.tell() == 0:
                lock_f.write(b" ")
                lock_f.flush()
            lock_f.seek(0)
            _emit_lock_wait_signal(signal_path)
            msvcrt.locking(lock_f.fileno(), msvcrt.LK_LOCK, 1)
            try:
                yield
            finally:
                try:
                    lock_f.seek(0)
                    msvcrt.locking(lock_f.fileno(), msvcrt.LK_UNLCK, 1)
                except OSError:
                    pass
        else:
            _emit_lock_wait_signal(signal_path)
            yield


def load_state(path):
    if not path or not os.path.exists(path):
        return None
    try:
        state = read_json_file(path)
    except (OSError, json.JSONDecodeError) as e:
        die(f"state file {path} is unreadable ({e}); fix or remove it")
    if state.get("version") != STATE_VERSION:
        die(f"state file {path} has version {state.get('version')!r}, expected {STATE_VERSION}")
    return state


def save_state(path, state):
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    tmp = f"{path}.tmp.{os.getpid()}"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(state, f, indent=2, sort_keys=True)
        f.write("\n")
    os.replace(tmp, path)


# ── harvest ──────────────────────────────────────────────────────────────────────────────


def _is_disallowed_ip(ip):
    """Return True if ip is non-public (loopback, private, link-local, reserved, multicast, unspecified)."""
    if getattr(ip, "ipv4_mapped", None) is not None:
        ip = ip.ipv4_mapped
    return (
        ip.is_private
        or ip.is_loopback
        or ip.is_link_local
        or ip.is_multicast
        or ip.is_reserved
        or ip.is_unspecified
    )


def validate_feed_url(url):
    """Ensure feed URL uses http/https and does not target non-public or loopback hosts."""
    parsed = urllib.parse.urlparse(url)
    scheme = (parsed.scheme or "").lower()
    if scheme not in ("https", "http"):
        die(f"unsupported scheme {parsed.scheme!r} for feed URL {url}")
    host = parsed.hostname
    if not host:
        die(f"missing host in feed URL {url}")
    host_lower = host.lower().rstrip(".")
    if host_lower in ("localhost", "ip6-localhost") or host_lower.endswith((".localhost", ".local", ".internal")):
        die(f"refusing non-public feed host {host!r}")
    try:
        ip = ipaddress.ip_address(host_lower)
    except ValueError:
        ip = None
    if ip is not None:
        if _is_disallowed_ip(ip):
            die(f"refusing non-public feed IP {host!r}")
        return
    try:
        infos = socket.getaddrinfo(host, None, type=socket.SOCK_STREAM)
    except socket.gaierror:
        infos = []
    for info in infos:
        addr = info[4][0].split("%", 1)[0]
        try:
            rip = ipaddress.ip_address(addr)
        except ValueError:
            continue
        if _is_disallowed_ip(rip):
            die(f"refusing feed host {host!r} resolving to non-public IP {addr}")


class _SafeRedirectHandler(urllib.request.HTTPRedirectHandler):
    """Validate redirect targets so HTTP redirects cannot reach loopback or private networks."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        resolved = urllib.parse.urljoin(req.full_url, newurl)
        validate_feed_url(resolved)
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def _parse_link_next(link_header):
    """Extract rel='next' URL from an HTTP Link header, if present."""
    if not link_header:
        return None
    for part in link_header.split(","):
        sections = [s.strip() for s in part.split(";")]
        if not sections or not (sections[0].startswith("<") and sections[0].endswith(">")):
            continue
        target = sections[0][1:-1].strip()
        for param in sections[1:]:
            if param.lower() in ('rel="next"', "rel=next", "rel='next'"):
                return target
    return None


def _with_query_param(url, key, value):
    """Return url with query parameter key set to str(value)."""
    parts = urllib.parse.urlsplit(url)
    query = [(k, v) for k, v in urllib.parse.parse_qsl(parts.query, keep_blank_values=True) if k != key]
    query.append((key, str(value)))
    return urllib.parse.urlunsplit((parts.scheme, parts.netloc, parts.path, urllib.parse.urlencode(query), parts.fragment))


def fetch_url_with_headers(url, ua, allow_not_found=False):
    """Validate URL and fetch bytes + response headers with retries on transient errors."""
    validate_feed_url(url)
    for attempt in range(len(BACKOFF) + 1):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": ua})
            if urllib.request.urlopen is not _ORIG_URLOPEN:
                resp_ctx = urllib.request.urlopen(req, timeout=30)
            else:
                opener = urllib.request.build_opener(_SafeRedirectHandler())
                resp_ctx = opener.open(req, timeout=30)
            with resp_ctx as resp:
                if resp.status != 200:
                    die(f"fetch failed for {url}: HTTP {resp.status}")
                final_url = getattr(resp, "geturl", lambda: url)()
                if final_url:
                    validate_feed_url(final_url)
                headers = {k.lower(): v for k, v in resp.headers.items()} if getattr(resp, "headers", None) else {}
                return resp.read(), headers
        except urllib.error.HTTPError as e:
            if allow_not_found and e.code in (400, 404, 410):
                return None, {}
            if e.code not in (429, 500, 502, 503, 504) or attempt == len(BACKOFF):
                die(f"fetch failed for {url}: HTTP {e.code}")
            time_delay = BACKOFF[attempt]
            print(f"HTTP {e.code} from {url}; retrying in {time_delay}s", file=sys.stderr)
            time.sleep(time_delay)
        except (urllib.error.URLError, OSError) as e:
            if attempt == len(BACKOFF):
                die(f"network error fetching {url}: {e}")
            time_delay = BACKOFF[attempt]
            print(f"network error ({e}); retrying in {time_delay}s", file=sys.stderr)
            time.sleep(time_delay)


def fetch_url(url, ua):
    """Fetch URL with retries on transient errors."""
    body, _ = fetch_url_with_headers(url, ua)
    return body


def extract_next_feed_url(content_bytes, base_url, headers=None):
    """Return the next-page URL from HTTP Link header or top-level XML rel='next' link."""
    if headers:
        hdr_next = _parse_link_next(headers.get("link"))
        if hdr_next:
            return urllib.parse.urljoin(base_url, hdr_next)
    try:
        root = ET.fromstring(content_bytes)
    except ET.ParseError:
        return None
    root_tag = root.tag.split("}", 1)[1] if "}" in root.tag else root.tag
    containers = [root]
    if root_tag == "rss":
        channel = root.find("channel")
        if channel is not None:
            containers = [channel]
    for container in containers:
        for child in container:
            local = child.tag.split("}", 1)[1] if "}" in child.tag else child.tag
            if local == "link" and child.attrib.get("rel", "").strip().lower() == "next":
                href = child.attrib.get("href", "").strip()
                if href:
                    return urllib.parse.urljoin(base_url, href)
    return None


def parse_feed_xml(content_bytes):
    """Parse RSS 2.0 or Atom XML content into a list of record dicts."""
    try:
        root = ET.fromstring(content_bytes)
    except ET.ParseError as e:
        die(f"feed XML is malformed ({e})")

    # Validate that the root is an RSS or Atom feed element
    root_tag = root.tag
    if "}" in root_tag:
        root_tag = root_tag.split("}", 1)[1]
    if root_tag not in ("rss", "feed"):
        die(f"unrecognized XML root <{root.tag}>: not an RSS or Atom feed")

    records = []

    # Check for RSS 2.0 (<rss><channel><item>...)
    channel = root.find("channel")
    if channel is not None or root_tag == "rss":
        items = root.findall(".//item")
        for it in items:
            title = clean_html(extract_xhtml_text(it.find("title")))
            link = it.findtext("link", default="").strip()
            guid = it.findtext("guid", default="").strip() or link
            pub_date = parse_rfc822_or_iso(it.findtext("pubDate", default=""))
            desc = clean_html(it.findtext("description", default=""))
            cats = [c.text.strip().lower() for c in it.findall("category") if c.text and c.text.strip()]
            if title and (link or guid):
                records.append({
                    "id": guid,
                    "title": title,
                    "link": link or guid,
                    "published": pub_date,
                    "categories": sorted(set(cats)),
                    "summary": desc,
                })
        return records

    # Check for Atom (<feed><entry>...)
    ns = ""
    if root.tag.startswith("{"):
        ns = root.tag.split("}")[0] + "}"
    entries = root.findall(f".//{ns}entry")
    for entry in entries:
        title = clean_html(extract_xhtml_text(entry.find(f"{ns}title")))
        link = get_atom_link(entry, ns)
        entry_id = entry.findtext(f"{ns}id", default="").strip() or link
        pub_date = parse_rfc822_or_iso(
            entry.findtext(f"{ns}published", default="") or entry.findtext(f"{ns}updated", default="")
        )
        content = clean_html(extract_xhtml_text(entry.find(f"{ns}summary")))
        if not content:
            content = clean_html(extract_xhtml_text(entry.find(f"{ns}content")))
        cats = [
            c.attrib.get("term", "").strip().lower()
            for c in entry.findall(f"{ns}category")
            if c.attrib.get("term")
        ]
        if title and (link or entry_id):
            records.append({
                "id": entry_id,
                "title": title,
                "link": link or entry_id,
                "published": pub_date,
                "categories": sorted(set(cats)),
                "summary": content,
            })

    return records


# ── profile ──────────────────────────────────────────────────────────────────────────────


def scan_workflows(cwd):
    """Extract action names, runner labels, and step names from .github/workflows/."""
    actions = set()
    runners = set()
    features = set()

    wf_dir = os.path.join(cwd, ".github", "workflows")
    if not os.path.isdir(wf_dir):
        return actions, runners, features

    for fname in os.listdir(wf_dir):
        if not (fname.endswith(".yml") or fname.endswith(".yaml")):
            continue
        fpath = os.path.join(wf_dir, fname)
        try:
            with open(fpath, "r", encoding="utf-8", errors="replace") as f:
                content = f.read()
        except OSError:
            continue

        # Look for actions: uses: foo/bar@...
        for m in re.finditer(r"uses:\s*([\w.-]+/[\w.-]+)@", content):
            act = m.group(1).lower()
            actions.add(act)
            # Add short name (e.g. 'checkout', 'setup-uv')
            short = act.split("/")[-1]
            features.add(short)

        # Look for runners: runs-on: ...
        for m in re.finditer(r"runs-on:\s*([^\s#]+)", content):
            runner = m.group(1).lower()
            runners.add(runner)

        # Look for key features: merge_group, concurrency, merge queue
        if "merge_group:" in content or "merge_group" in content:
            features.add("merge queue")
            features.add("merge_group")
        if "dependabot" in fname.lower():
            features.add("dependabot")

    return actions, runners, features


def scan_dependencies(cwd):
    """Scan root dependency and config files for tool and language signals."""
    tools = set()

    # Python
    if os.path.exists(os.path.join(cwd, "pyproject.toml")) or os.path.exists(os.path.join(cwd, "requirements.txt")):
        tools.add("python")
    if os.path.exists(os.path.join(cwd, "uv.lock")):
        tools.add("uv")
    if os.path.exists(os.path.join(cwd, "poetry.lock")):
        tools.add("poetry")

    # Node / JS
    if os.path.exists(os.path.join(cwd, "package.json")):
        tools.add("node")
        tools.add("npm")
    if os.path.exists(os.path.join(cwd, "pnpm-lock.yaml")):
        tools.add("pnpm")

    # Rust
    if os.path.exists(os.path.join(cwd, "Cargo.toml")):
        tools.add("rust")
        tools.add("cargo")

    # Go
    if os.path.exists(os.path.join(cwd, "go.mod")):
        tools.add("go")

    # Docker
    if os.path.exists(os.path.join(cwd, "Dockerfile")):
        tools.add("docker")

    return tools


def build_profile(cwd, config):
    """Assemble interest terms and technology profile from the repo."""
    technologies = set()
    terms = set()

    # From .claude/maintainerd.json
    lang = config.get("language")
    if lang:
        technologies.add(lang.lower())
        terms.add(lang.lower())

    cmds = config.get("commands", {}) or {}
    for cmd_str in cmds.values():
        if not cmd_str:
            continue
        for word in WORD.findall(cmd_str.lower()):
            if len(word) >= 2 and word not in COMMAND_STOPWORDS:
                terms.add(word)

    # Workflows
    wf_actions, wf_runners, wf_features = scan_workflows(cwd)
    technologies.update(wf_actions)
    technologies.update(wf_runners)
    technologies.update(wf_features)
    for act in wf_actions:
        terms.add(act)
        for part in act.split("/"):
            if len(part) >= 2 and part not in COMMAND_STOPWORDS:
                terms.add(part)
    for runner in wf_runners:
        terms.add(runner)
        for part in runner.split("-"):
            if len(part) >= 2 and part not in COMMAND_STOPWORDS:
                terms.add(part)

    # Dependencies & repo tools
    dep_tools = scan_dependencies(cwd)
    technologies.update(dep_tools)
    terms.update(dep_tools)

    # Core GitHub platform features that always matter to repo automation
    always_relevant = {
        "actions", "github actions", "workflow", "workflows", "runner", "runners",
        "dependabot", "codeql", "code scanning", "secret scanning", "security advisories",
        "merge queue", "merge queues", "lockfile", "lockfiles",
    }
    terms.update(always_relevant)

    # Explicit extra interests from config
    cr_cfg = config.get("changelogRadar")
    if cr_cfg is None:
        cr_cfg = {}
    elif not isinstance(cr_cfg, dict):
        die("config 'changelogRadar' must be an object")
    extra_interests = cr_cfg.get("interests")
    if extra_interests is None:
        extra_interests = []
    elif not isinstance(extra_interests, list):
        die("config 'changelogRadar.interests' must be a list of strings")
    for it in extra_interests:
        if not isinstance(it, str):
            die("config 'changelogRadar.interests' entries must be strings")
        term = it.strip().lower()
        if len(term) >= 2:
            terms.add(term)

    return {
        "technologies": sorted(technologies),
        "terms": sorted(terms),
    }


# ── prefilter ────────────────────────────────────────────────────────────────────────────


def score_record(rec, profile_terms):
    """Score record relevance based on title, category, and summary matches."""
    title_lower = (rec.get("title") or "").lower()
    summary_lower = (rec.get("summary") or "").lower()
    cats_lower = [c.lower() for c in rec.get("categories", [])]

    matched = set()
    score = 0

    for t in profile_terms:
        # Title match (highest weight)
        if re.search(r"\b" + re.escape(t) + r"\b", title_lower):
            matched.add(t)
            score += 10
        # Category match (exact or word boundary)
        elif any(t == c or re.search(r"\b" + re.escape(t) + r"\b", c) for c in cats_lower):
            matched.add(t)
            score += 5
        # Summary match
        elif re.search(r"\b" + re.escape(t) + r"\b", summary_lower):
            matched.add(t)
            score += 2

    return score, sorted(matched)


def resolve_feed_url(feed=None, cwd="."):
    """Resolve the target changelog feed URL from CLI argument, repo config, or default."""
    if feed:
        return feed
    if cwd:
        cfg_path = os.path.join(os.path.abspath(cwd), ".claude", "maintainerd.json")
        if os.path.exists(cfg_path):
            try:
                cfg = read_json_file(cfg_path)
            except (OSError, UnicodeDecodeError, json.JSONDecodeError) as e:
                die(f"cannot read {cfg_path}: {e}")
            if not isinstance(cfg, dict):
                die(f"{cfg_path} must contain a JSON object")
            cr_cfg = cfg.get("changelogRadar")
            if cr_cfg is not None:
                if not isinstance(cr_cfg, dict):
                    die(f"{cfg_path}: 'changelogRadar' must be an object")
                f = cr_cfg.get("feed")
                if f is not None:
                    if not isinstance(f, str) or not f.strip():
                        die(f"{cfg_path}: 'changelogRadar.feed' must be a non-empty string")
                    return f.strip()
    return DEFAULT_FEED


def get_feed_state(state, feed_url):
    """Retrieve highWater, recentIds, pending, and profileTerms for feed_url from state.

    Supports:
    - Multi-feed tracking via state["feeds"][feed_url]
    - Single-feed tracking via top-level state["feed"]
    - Legacy state without feed key

    If state recorded a specific feed and it is different from feed_url,
    returns an empty state (resetting the high-water mark, seen IDs, and pending).
    """
    if not state:
        return {"highWater": {"publishedDate": None}, "recentIds": [], "pending": [], "profileTerms": None}

    feeds = state.get("feeds")
    if isinstance(feeds, dict) and feed_url in feeds:
        entry = feeds[feed_url]
        return {
            "highWater": entry.get("highWater") or {"publishedDate": None},
            "recentIds": list(entry.get("recentIds") or []),
            "pending": list(entry.get("pending") or []),
            "profileTerms": entry.get("profileTerms"),
        }

    saved_feed = state.get("feed")
    if saved_feed and feed_url and saved_feed != feed_url:
        return {"highWater": {"publishedDate": None}, "recentIds": [], "pending": [], "profileTerms": None}

    return {
        "highWater": state.get("highWater") or {"publishedDate": None},
        "recentIds": list(state.get("recentIds") or []),
        "pending": list(state.get("pending") or []),
        "profileTerms": state.get("profileTerms"),
    }


def sanitize_pending_entry(item):
    """Keep only non-prose metadata in pending entries (never persist raw feed text)."""
    entry = {
        "id": item.get("id"),
        "link": item.get("link", ""),
        "published": item.get("published"),
    }
    if item.get("score") is not None:
        entry["score"] = item["score"]
    return entry


def prefilter(records, profile, state=None, feed_url=None, max_count=None, return_overflow=False):
    """Filter out seen/old records and score surviving records by relevance."""
    feed_state = get_feed_state(state, feed_url)
    recent_ids = set(feed_state.get("recentIds", []))
    high_water = feed_state.get("highWater", {}).get("publishedDate")
    hw_dt = parse_iso_dt(high_water) if high_water else None
    if hw_dt is not None:
        now_dt = utc_now()
        if hw_dt > now_dt:
            hw_dt = now_dt

    pending_records = [p for p in feed_state.get("pending", []) if p.get("id") and p["id"] not in recent_ids]
    pending_ids = {p["id"] for p in pending_records}

    # Merge harvested records with pending records not yet seen
    harvest_dts = [parse_iso_dt(r["published"]) for r in records if r.get("published")]
    harvest_dts = [d for d in harvest_dts if d is not None]
    if hw_dt is not None and harvest_dts:
        oldest_harvest_dt = min(harvest_dts)
        has_seen_overlap = any(r.get("id") in recent_ids for r in records)
        if oldest_harvest_dt > hw_dt and not has_seen_overlap:
            print(
                f"changelog-radar: warning: potential feed gap — oldest harvested entry "
                f"({oldest_harvest_dt.strftime('%Y-%m-%dT%H:%M:%SZ')}) is newer than highWater "
                f"({hw_dt.strftime('%Y-%m-%dT%H:%M:%SZ')}) with no seen-ID overlap",
                file=sys.stderr,
            )

    seen_in_batch = set()
    combined_records = []
    for r in records:
        rid = r.get("id")
        if rid:
            seen_in_batch.add(rid)
        combined_records.append(r)
    for p in pending_records:
        if p["id"] not in seen_in_batch:
            combined_records.append(p)

    profile_terms = set(profile.get("terms", []))
    prev_terms = feed_state.get("profileTerms")
    new_terms = profile_terms - set(prev_terms) if isinstance(prev_terms, list) else set()

    candidates = []
    for r in combined_records:
        rid = r.get("id")
        # Skip if already seen
        if rid in recent_ids:
            continue

        # Drop historical records older than the lookback window relative to high-water mark,
        # UNLESS the record is in pending OR matches newly added profile terms.
        if rid not in pending_ids and hw_dt and r.get("published"):
            pub_dt = parse_iso_dt(r["published"])
            if pub_dt and (hw_dt - pub_dt).total_seconds() > LOOKBACK_DAYS * 86400:
                if not (new_terms and "title" in r and score_record(r, new_terms)[0] > 0):
                    continue

        if "title" in r:
            score, matched = score_record(r, profile_terms)
            if score > 0:
                candidates.append({
                    **r,
                    "score": score,
                    "matchedTerms": matched,
                })
        else:
            # Pending entry whose ID scrolled off the live feed; carry forward saved score & link
            saved_score = r.get("score")
            if isinstance(saved_score, (int, float)) and saved_score > 0 and r.get("link"):
                candidates.append({
                    "id": rid,
                    "link": r["link"],
                    "published": r.get("published"),
                    "score": saved_score,
                    "matchedTerms": [],
                    "fromPending": True,
                })

    # Sort descending by score, then newest date descending (stable sort)
    candidates.sort(key=lambda x: x.get("published") or "", reverse=True)
    candidates.sort(key=lambda x: x["score"], reverse=True)
    if max_count is not None and max_count >= 0:
        survivors = candidates[:max_count]
        overflow = [sanitize_pending_entry(c) for c in candidates[max_count:]]
    else:
        survivors = candidates
        overflow = []

    if return_overflow:
        return survivors, overflow
    return survivors


# ── CLI commands ─────────────────────────────────────────────────────────────────────────


def cmd_profile(args):
    cwd = os.path.abspath(args.cwd)
    cfg_path = os.path.join(cwd, ".claude", "maintainerd.json")
    config = {}
    if os.path.exists(cfg_path):
        try:
            config = read_json_file(cfg_path)
        except Exception as e:
            die(f"cannot parse {cfg_path}: {e}")
    prof = build_profile(cwd, config)
    print(json.dumps(prof, indent=2))


def _append_unique_records(all_records, seen_ids, page_records):
    """Append records with unseen IDs and return the number of new records added."""
    added = 0
    for rec in page_records:
        rid = rec.get("id")
        if rid and rid in seen_ids:
            continue
        if rid:
            seen_ids.add(rid)
        all_records.append(rec)
        added += 1
    return added


def cmd_harvest(args):
    feed_url = resolve_feed_url(args.feed, getattr(args, "cwd", "."))
    ua = args.user_agent or "maintainerd-changelog-radar/1.0"
    all_records = []
    seen_ids = set()
    visited_urls = set()

    # Fetch page 1 (fail-closed on any HTTP or XML error)
    visited_urls.add(feed_url)
    content, headers = fetch_url_with_headers(feed_url, ua)
    _append_unique_records(all_records, seen_ids, parse_feed_xml(content))
    next_url = extract_next_feed_url(content, feed_url, headers)

    if next_url:
        # Follow explicit rel='next' links (HTTP Link header or XML <link rel="next">)
        for _ in range(MAX_FEED_PAGES - 1):
            if not next_url or next_url in visited_urls:
                break
            visited_urls.add(next_url)
            content, headers = fetch_url_with_headers(next_url, ua)
            _append_unique_records(all_records, seen_ids, parse_feed_xml(content))
            next_url = extract_next_feed_url(content, next_url, headers)
        if next_url and next_url not in visited_urls:
            print(
                f"changelog-radar: warning: reached MAX_FEED_PAGES ({MAX_FEED_PAGES}); older feed pages were not fetched",
                file=sys.stderr,
            )
    elif all_records:
        # Probe WordPress-style ?paged=N query pagination when no explicit rel='next' link exists
        for page_num in range(2, MAX_FEED_PAGES + 1):
            paged_url = _with_query_param(feed_url, "paged", page_num)
            if paged_url in visited_urls:
                break
            visited_urls.add(paged_url)
            # The probe is a guess, so it is best effort: a server or WAF that rejects the
            # unknown query (403, 429, 5xx after retries) or answers with something that is
            # not a feed (an HTML soft-404) ends pagination with a warning and keeps the pages
            # already fetched. fetch_url_with_headers and parse_feed_xml report failure through
            # die(), which raises SystemExit; http.client errors that are not OSError (a
            # malformed status line, a body cut short) escape it and are caught here too.
            try:
                content, _ = fetch_url_with_headers(paged_url, ua, allow_not_found=True)
                page_records = parse_feed_xml(content) if content is not None else []
            except (SystemExit, http.client.HTTPException) as e:
                if isinstance(e, SystemExit):
                    reason = str(e.code).removeprefix("changelog-radar: ")
                else:
                    reason = f"{type(e).__name__}: {e}"
                print(
                    f"changelog-radar: warning: stopped ?paged= probing at {paged_url} ({reason}); "
                    f"keeping {len(all_records)} records from earlier pages",
                    file=sys.stderr,
                )
                break
            if not page_records:
                break
            added = _append_unique_records(all_records, seen_ids, page_records)
            if added == 0:
                if page_num == 2:
                    print(
                        f"changelog-radar: warning: {feed_url} repeated page 1 on ?paged=2; "
                        f"feed appears capped at {len(all_records)} records",
                        file=sys.stderr,
                    )
                break
        else:
            print(
                f"changelog-radar: warning: reached MAX_FEED_PAGES ({MAX_FEED_PAGES}); older feed pages were not fetched",
                file=sys.stderr,
            )

    print(json.dumps(all_records, indent=2))


def cmd_prefilter(args):
    feed_url = resolve_feed_url(getattr(args, "feed", None), getattr(args, "cwd", "."))
    # Read harvested records from file or stdin
    if args.input:
        if not os.path.exists(args.input):
            die(f"input file {args.input} does not exist")
        if os.path.getsize(args.input) == 0:
            die(f"input file {args.input} is empty (harvest may have failed)")
        try:
            records = read_json_file(args.input)
        except Exception as e:
            die(f"cannot read input file {args.input}: {e}")
    else:
        try:
            records = json.load(sys.stdin)
        except Exception as e:
            die(f"cannot read input from stdin: {e}")

    # Read profile
    profile = read_json_file(args.profile)

    # Read state (optional)
    state = load_state(args.state) if args.state else None

    survivors, overflow = prefilter(
        records, profile, state, feed_url=feed_url, max_count=args.max, return_overflow=True
    )
    if getattr(args, "overflow", None):
        os.makedirs(os.path.dirname(os.path.abspath(args.overflow)), exist_ok=True)
        with open(args.overflow, "w", encoding="utf-8") as f:
            json.dump(overflow, f, indent=2)
            f.write("\n")
    print(json.dumps(survivors, indent=2))


def cmd_advance(args):
    state_path = args.state
    if not state_path:
        die("--state is required for advance")

    feed_url = resolve_feed_url(getattr(args, "feed", None), getattr(args, "cwd", "."))

    # Read input items before locking to avoid holding lock during stdin read
    if args.input:
        items = read_json_file(args.input)
    else:
        items = json.load(sys.stdin)

    pending_items = []
    if getattr(args, "pending", None):
        if os.path.exists(args.pending):
            try:
                pending_items = read_json_file(args.pending)
            except Exception as e:
                die(f"cannot read pending file {args.pending}: {e}")

    profile_terms = None
    if getattr(args, "profile", None):
        try:
            prof_data = read_json_file(args.profile)
        except Exception as e:
            die(f"cannot read profile file {args.profile}: {e}")
        if isinstance(prof_data, dict) and isinstance(prof_data.get("terms"), list):
            profile_terms = sorted({str(t) for t in prof_data["terms"]})

    with locked_state(state_path):
        state = load_state(state_path)

        feed_state = get_feed_state(state, feed_url)
        current_mark = feed_state.get("highWater", {}).get("publishedDate")

        # Compare-and-set mark verification (VR-1ae7cacf)
        if args.expected_mark is not None:
            expected = None if args.expected_mark in ("", "none", "null") else args.expected_mark
            if current_mark != expected:
                die(f"the state's mark is {current_mark or '(none)'} but this run started from "
                    f"{expected or '(none)'}: another run advanced it since; refusing to overwrite. "
                    "Start over from the latest state.")

        if not state:
            state = {
                "version": STATE_VERSION,
                "feed": feed_url,
                "highWater": {"publishedDate": None},
                "recentIds": [],
                "pending": [],
                "feeds": {},
            }

        seen_ids = list(feed_state.get("recentIds", []))
        now_dt = utc_now()
        skew_limit = now_dt + dt.timedelta(hours=FUTURE_SKEW_HOURS)
        latest_dt = parse_iso_dt(current_mark) if current_mark else None
        if latest_dt is not None and latest_dt > now_dt:
            latest_dt = now_dt
        processed_ids = set()

        for it in items:
            rid = it.get("id")
            if rid:
                processed_ids.add(rid)
                if rid not in seen_ids:
                    seen_ids.insert(0, rid)
            pub = it.get("published")
            pub_dt = parse_iso_dt(pub) if pub else None
            if pub_dt is not None:
                if pub_dt > skew_limit:
                    print(
                        f"changelog-radar: ignoring future-dated published timestamp {pub!r} for highWater",
                        file=sys.stderr,
                    )
                    continue
                bounded_dt = min(pub_dt, now_dt)
                if latest_dt is None or bounded_dt > latest_dt:
                    latest_dt = bounded_dt

        latest_date = (
            latest_dt.astimezone(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
            if latest_dt is not None
            else None
        )

        # Update pending items:
        # Start with existing pending items, minus items processed in this run.
        # Sanitize all pending records so raw feed text is never persisted in state.
        existing_pending = [
            sanitize_pending_entry(p) for p in feed_state.get("pending", [])
            if p.get("id") and p["id"] not in processed_ids and p["id"] not in seen_ids
        ]
        new_pending_map = {p["id"]: p for p in existing_pending}
        for p in pending_items:
            pid = p.get("id")
            if pid and pid not in processed_ids and pid not in seen_ids:
                new_pending_map[pid] = sanitize_pending_entry(p)

        updated_pending = list(new_pending_map.values())[:RECENT_IDS_KEEP]
        trimmed_ids = seen_ids[:RECENT_IDS_KEEP]

        if profile_terms is None:
            profile_terms = feed_state.get("profileTerms")

        feed_record = {
            "highWater": {"publishedDate": latest_date},
            "recentIds": trimmed_ids,
            "pending": updated_pending,
        }
        if isinstance(profile_terms, list):
            feed_record["profileTerms"] = profile_terms

        if "feeds" not in state or not isinstance(state["feeds"], dict):
            state["feeds"] = {}

        # Preserve single-feed history before switching top-level state to another feed (VR-8def2058)
        old_feed = state.get("feed")
        if old_feed and old_feed != feed_url and old_feed not in state["feeds"]:
            old_entry = {
                "highWater": state.get("highWater") or {"publishedDate": None},
                "recentIds": list(state.get("recentIds") or []),
                "pending": [sanitize_pending_entry(p) for p in (state.get("pending") or [])],
            }
            if isinstance(state.get("profileTerms"), list):
                old_entry["profileTerms"] = state["profileTerms"]
            state["feeds"][old_feed] = old_entry

        state["feeds"][feed_url] = feed_record

        # Mirror active feed at top-level for backwards compatibility
        state["version"] = STATE_VERSION
        state["feed"] = feed_url
        state["highWater"] = {"publishedDate": latest_date}
        state["recentIds"] = trimmed_ids
        state["pending"] = updated_pending
        if isinstance(profile_terms, list):
            state["profileTerms"] = profile_terms
        else:
            state.pop("profileTerms", None)

        save_state(state_path, state)

    print(f"advanced state {state_path} (feed={feed_url}): highWater={latest_date}, {len(trimmed_ids)} recentIds, {len(updated_pending)} pending")


def cmd_mark(args):
    state = load_state(args.state) if args.state else None
    if not state:
        print("")
        return
    feed_url = resolve_feed_url(getattr(args, "feed", None), getattr(args, "cwd", "."))
    feed_state = get_feed_state(state, feed_url)
    mark = feed_state.get("highWater", {}).get("publishedDate") or ""
    print(mark)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="subcommand", required=True)

    # profile
    p_prof = sub.add_parser("profile", help="Extract tech profile from the repository")
    p_prof.add_argument("--cwd", default=".", help="Repo working directory")
    p_prof.set_defaults(func=cmd_profile)

    # harvest
    p_harv = sub.add_parser("harvest", help="Fetch RSS/Atom changelog feed into JSON records")
    p_harv.add_argument("--feed", default=None, help="Feed URL (default: GitHub changelog RSS)")
    p_harv.add_argument("--cwd", default=".", help="Repo working directory (to load config)")
    p_harv.add_argument("--user-agent", default=None, help="User agent string")
    p_harv.set_defaults(func=cmd_harvest)

    # prefilter
    p_pref = sub.add_parser("prefilter", help="Filter and score records against profile and state")
    p_pref.add_argument("--profile", required=True, help="Profile JSON file path")
    p_pref.add_argument("--input", default=None, help="Harvested JSON records file (or stdin)")
    p_pref.add_argument("--state", default=None, help="State JSON file path")
    p_pref.add_argument("--feed", default=None, help="Feed URL (default: from config or GitHub changelog RSS)")
    p_pref.add_argument("--cwd", default=".", help="Repo working directory (to load config)")
    p_pref.add_argument("--max", type=int, default=None, help="Maximum number of candidates to output")
    p_pref.add_argument("--overflow", default=None, help="File to write unselected overflow candidates as JSON")
    p_pref.set_defaults(func=cmd_prefilter)

    # advance
    p_adv = sub.add_parser("advance", help="Advance state file with processed items")
    p_adv.add_argument("--state", required=True, help="State JSON file path")
    p_adv.add_argument("--input", default=None, help="JSON list of processed items (or stdin)")
    p_adv.add_argument("--pending", default=None, help="File containing pending/overflow candidate JSON records")
    p_adv.add_argument("--profile", default=None, help="Optional profile JSON file to record active terms")
    p_adv.add_argument("--expected-mark", default=None, help="Expected high-water mark timestamp for compare-and-set")
    p_adv.add_argument("--feed", default=None, help="Feed URL (default: from config or GitHub changelog RSS)")
    p_adv.add_argument("--cwd", default=".", help="Repo working directory (to load config)")
    p_adv.set_defaults(func=cmd_advance)

    # mark
    p_mark = sub.add_parser("mark", help="Print current high-water mark timestamp for compare-and-set")
    p_mark.add_argument("--state", required=True, help="State JSON file path")
    p_mark.add_argument("--feed", default=None, help="Feed URL (default: from config or GitHub changelog RSS)")
    p_mark.add_argument("--cwd", default=".", help="Repo working directory (to load config)")
    p_mark.set_defaults(func=cmd_mark)

    args = parser.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
