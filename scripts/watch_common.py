# watch_common.py — the helpers the cve-watch job's upstream watches share
# (scripts/openbao-watch.py, geekdojo/geekdojo-brain#768, and
# scripts/keycloak-watch.py, geekdojo/geekdojo-brain#1013).
#
# Not run on its own. Each watch loads this file by path, next to itself,
# because `python3 -I` does not put the script's folder on sys.path. Standard
# library only; no network, no clock, no environment.

import argparse
import html.parser
import json
import re

VERSION_RE = re.compile(r"v?([0-9]+)\.([0-9]+)\.([0-9]+)")
MD_LINK_RE = re.compile(r"\[([^\]]*)\]\([^)]*\)")
AUTOLINK_RE = re.compile(r"<(https?://[^>\s]+)>")
# Trailing sentence punctuation is not part of the URL.
BARE_URL_RE = re.compile(r"(?<![`\w])(https?://[^\s`<>]*[^\s`<>.,;:!?)])")
WS_RE = re.compile(r"\s+")

# S17's response targets.
TRIAGE = "triage within 2 working days"
TARGET_URGENT = (
    "if reachable, a dev build within 7 days and an out-of-cycle stable "
    "release within 14 days, with an operator alert; otherwise the next "
    "scheduled update, within 30 days"
)
TARGET_SCHEDULED = "the next scheduled update, within 30 days"


class Refusal(Exception):
    """An input the watch cannot trust; the message is a sentence."""


def parse_version(s):
    """X.Y.Z with an optional leading v, as an int tuple; anything else None."""
    if not isinstance(s, str):
        return None
    m = VERSION_RE.fullmatch(s)
    if m is None:
        return None
    return tuple(int(part) for part in m.groups())


def fmt_version(v):
    return ".".join(str(part) for part in v)


def patched_list(patched_versions, parse=parse_version):
    """The parseable versions of a comma-separated patched list.

    A leading `>=` on an entry is dropped: Keycloak writes `>=22.0.12` and
    `>= 22.0.3` for the version that carries the fix.
    """
    if not isinstance(patched_versions, str):
        return []
    parsed = (parse(p.strip().removeprefix(">=").strip()) for p in patched_versions.split(","))
    return [p for p in parsed if p is not None]


def affects(pin, patched_versions, parse=parse_version):
    """Whether an entry with these patched versions affects pin.

    The pin is cleared only by a patched version on its own line (every
    component but the last) at or below it, or when every patched version is
    on an older line. `vulnerable_version_range` is never consulted: upstream
    writes ranges such as `<2.7.1, <2.6.4`, which under GHSA's AND reading
    would clear a vulnerable 2.7.0. No parseable patched version means
    affected (fail closed).
    """
    patched = patched_list(patched_versions, parse)
    if not patched:
        return True
    line = pin[:-1]
    n = len(line)
    if any(p[:n] == line and p <= pin for p in patched):
        return False
    if all(p[:n] < line for p in patched):
        return False
    return True


def advisory_findings(advisories, pin, baseline):
    """One finding per affecting ghsa_id that is not baselined, in input order.

    An advisory is affected if any of its vulnerabilities[] entries is. One
    with no entries at all is affected (fail closed). An advisory is
    suppressed when its GHSA id or its CVE id is in the baseline.
    """
    by_id = {}
    for adv in advisories:
        ghsa = adv.get("ghsa_id")
        entries = adv.get("vulnerabilities") or []
        hit = not entries or any(affects(pin, e.get("patched_versions")) for e in entries)
        if ghsa in by_id:
            by_id[ghsa]["hit"] = by_id[ghsa]["hit"] or hit
            continue
        by_id[ghsa] = {"adv": adv, "hit": hit}
    findings = []
    for ghsa, rec in by_id.items():
        adv = rec["adv"]
        cve = adv.get("cve_id")
        if not rec["hit"] or ghsa in baseline or (cve and cve in baseline):
            continue
        findings.append(adv)
    return findings


def cvss_severity(score):
    """The CVSS v3 qualitative rating of a base score; None stays None."""
    if score is None:
        return None
    if score >= 9.0:
        return "critical"
    if score >= 7.0:
        return "high"
    if score >= 4.0:
        return "medium"
    return "low"


def response_target(severity):
    """S17's response target; a missing severity is treated as critical."""
    if severity in ("medium", "low"):
        return "%s; %s." % (TRIAGE, TARGET_SCHEDULED)
    return "%s; %s." % (TRIAGE, TARGET_URGENT)


def strip_links(text):
    """Links reduced to plain text, so a public issue mentions no upstream PR."""
    text = MD_LINK_RE.sub(r"\1", text)
    text = AUTOLINK_RE.sub(r"\1", text)
    return BARE_URL_RE.sub(r"`\1`", text)


def actions_escape(s):
    """Escape a workflow-command message so input cannot start a new command."""
    return s.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")


class _TableParser(html.parser.HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.tables = []
        self.heading = ""
        self._heading = None
        self._table = None
        self._row = None
        self._cell = None

    def handle_starttag(self, tag, attrs):
        if tag in ("h1", "h2", "h3", "h4", "h5", "h6"):
            self._heading = []
        elif tag == "table":
            self._table = {"heading": self.heading, "rows": []}
        elif tag == "tr" and self._table is not None:
            self._row = []
        elif tag in ("td", "th") and self._row is not None:
            self._cell = []
        elif tag == "br" and self._cell is not None:
            self._cell.append(" ")

    def handle_endtag(self, tag):
        if tag in ("h1", "h2", "h3", "h4", "h5", "h6") and self._heading is not None:
            self.heading = WS_RE.sub(" ", "".join(self._heading)).strip()
            self._heading = None
        elif tag in ("td", "th") and self._cell is not None:
            self._row.append(WS_RE.sub(" ", "".join(self._cell)).strip())
            self._cell = None
        elif tag == "tr" and self._row is not None:
            self._table["rows"].append(self._row)
            self._row = None
        elif tag == "table" and self._table is not None:
            self.tables.append(self._table)
            self._table = None

    def handle_data(self, data):
        if self._heading is not None:
            self._heading.append(data)
        if self._cell is not None:
            self._cell.append(data)


def html_tables(text):
    """Each table in an HTML page, in order, as {"heading", "rows"}.

    "heading" is the text of the last heading before the table; "rows" is a
    list of rows, each a list of cell texts with entities decoded, markup
    dropped, <br> read as a space and whitespace collapsed.
    """
    p = _TableParser()
    p.feed(text)
    p.close()
    return p.tables


def read_text(path, what):
    """The text of a file, or a Refusal naming it."""
    try:
        with open(path, encoding="utf-8") as f:
            return f.read()
    except FileNotFoundError:
        raise Refusal("The %s file %s does not exist." % (what, path)) from None
    except (OSError, UnicodeDecodeError) as e:
        raise Refusal("The %s file %s could not be read: %s." % (what, path, e)) from None


def read_baseline(path):
    """Ids from the baseline file, ignoring blank lines and '#' lines."""
    ids = set()
    for line in read_text(path, "baseline").splitlines():
        line = line.strip()
        if line and not line.startswith("#"):
            ids.add(line)
    return ids


def read_json(path, what):
    """The JSON value in path, or a Refusal naming the file."""
    text = read_text(path, what)
    try:
        return json.loads(text)
    except json.JSONDecodeError:
        raise Refusal("The %s file %s is not valid JSON." % (what, path)) from None


def read_list(path, what):
    """A JSON list from path, or a Refusal naming the file."""
    data = read_json(path, what)
    if not isinstance(data, list):
        raise Refusal("The %s file %s does not hold a JSON list." % (what, path))
    return data


class _Parser(argparse.ArgumentParser):
    def error(self, message):
        raise Refusal("The arguments are not usable: %s." % message)
