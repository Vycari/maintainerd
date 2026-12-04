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
import json
import os
import re
import sys
import tempfile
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


def fetch_url(url, ua):
    """Fetch URL with retries on transient errors."""
    for attempt in range(len(BACKOFF) + 1):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": ua})
            with urllib.request.urlopen(req, timeout=30) as resp:
                if resp.status != 200:
                    die(f"fetch failed for {url}: HTTP {resp.status}")
                return resp.read()
        except urllib.error.HTTPError as e:
            if e.code not in (429, 500, 502, 503, 504) or attempt == len(BACKOFF):
                die(f"fetch failed for {url}: HTTP {e.code}")
            time_delay = BACKOFF[attempt]
            print(f"HTTP {e.code} from {url}; retrying in {time_delay}s", file=sys.stderr)
            import time
            time.sleep(time_delay)
        except (urllib.error.URLError, OSError) as e:
            if attempt == len(BACKOFF):
                die(f"network error fetching {url}: {e}")
            time_delay = BACKOFF[attempt]
            print(f"network error ({e}); retrying in {time_delay}s", file=sys.stderr)
            import time
            time.sleep(time_delay)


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
            title = it.findtext("title", default="").strip()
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
        title = entry.findtext(f"{ns}title", default="").strip()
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
    extra_interests = config.get("changelogRadar", {}).get("interests", [])
    for it in extra_interests:
        terms.add(it.lower())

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
                f = cfg.get("changelogRadar", {}).get("feed")
                if f:
                    return f
            except Exception:
                pass
    return DEFAULT_FEED


def get_feed_state(state, feed_url):
    """Retrieve highWater, recentIds, and pending candidates for feed_url from state.

    Supports:
    - Multi-feed tracking via state["feeds"][feed_url]
    - Single-feed tracking via top-level state["feed"]
    - Legacy state without feed key

    If state recorded a specific feed and it is different from feed_url,
    returns an empty state (resetting the high-water mark, seen IDs, and pending).
    """
    if not state:
        return {"highWater": {"publishedDate": None}, "recentIds": [], "pending": []}

    feeds = state.get("feeds")
    if isinstance(feeds, dict) and feed_url in feeds:
        entry = feeds[feed_url]
        return {
            "highWater": entry.get("highWater") or {"publishedDate": None},
            "recentIds": list(entry.get("recentIds") or []),
            "pending": list(entry.get("pending") or []),
        }

    saved_feed = state.get("feed")
    if saved_feed and feed_url and saved_feed != feed_url:
        return {"highWater": {"publishedDate": None}, "recentIds": [], "pending": []}

    return {
        "highWater": state.get("highWater") or {"publishedDate": None},
        "recentIds": list(state.get("recentIds") or []),
        "pending": list(state.get("pending") or []),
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

    pending_records = [p for p in feed_state.get("pending", []) if p.get("id") and p["id"] not in recent_ids]
    pending_ids = {p["id"] for p in pending_records}

    # Merge harvested records with pending records not yet seen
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

    candidates = []
    for r in combined_records:
        rid = r.get("id")
        # Skip if already seen
        if rid in recent_ids:
            continue

        # Drop historical records older than the lookback window relative to high-water mark,
        # UNLESS the record is currently in pending (overflow from a previous run).
        if rid not in pending_ids and hw_dt and r.get("published"):
            pub_dt = parse_iso_dt(r["published"])
            if pub_dt and (hw_dt - pub_dt).total_seconds() > LOOKBACK_DAYS * 86400:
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


def cmd_harvest(args):
    feed_url = resolve_feed_url(args.feed, getattr(args, "cwd", "."))
    ua = args.user_agent or "maintainerd-changelog-radar/1.0"
    content = fetch_url(feed_url, ua)
    records = parse_feed_xml(content)
    print(json.dumps(records, indent=2))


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
        latest_date = current_mark
        processed_ids = set()

        for it in items:
            rid = it.get("id")
            if rid:
                processed_ids.add(rid)
                if rid not in seen_ids:
                    seen_ids.insert(0, rid)
            pub = it.get("published")
            if pub and (not latest_date or pub > latest_date):
                latest_date = pub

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

        feed_record = {
            "highWater": {"publishedDate": latest_date},
            "recentIds": trimmed_ids,
            "pending": updated_pending,
        }

        if "feeds" not in state or not isinstance(state["feeds"], dict):
            state["feeds"] = {}
        state["feeds"][feed_url] = feed_record

        # Mirror active feed at top-level for backwards compatibility
        state["version"] = STATE_VERSION
        state["feed"] = feed_url
        state["highWater"] = {"publishedDate": latest_date}
        state["recentIds"] = trimmed_ids
        state["pending"] = updated_pending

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
