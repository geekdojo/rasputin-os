#!/usr/bin/env python3
#
# keycloak-watch.py — the identity-service half of the weekly cve-watch job
# (geekdojo/geekdojo-brain#1013).
#
#   keycloak-watch.py --keycloak-pin X.Y.Z --temurin-pin F[.I[.U[.P]]]+B \
#       --postgresql-pin X.Y --kc-advisories FILE --kc-releases FILE \
#       --temurin-releases FILE --openjdk-advisories DIR --pg-security FILE \
#       --pg-versions FILE --baseline FILE --out FILE
#
# The identity service is Keycloak on the Temurin JRE with its own
# PostgreSQL, all pinned in package/*.mk. pkg-stats sees none of their
# advisories, so the workflow fetches each upstream's own source and hands the
# files to this script, which reports:
#
#   - each keycloak/keycloak repository advisory that affects the Keycloak pin;
#   - each Keycloak release-note security item that affects it: the items of
#     a "Security fixes" section, and every CVE id a release newer than the pin
#     names anywhere else, so a renamed heading still reports;
#   - each Temurin GA release newer than the JRE pin;
#   - each OpenJDK Vulnerability Group advisory that affects the JRE pin.
#     Adoptium publishes no advisories of its own; Temurin is built from
#     OpenJDK, so the OpenJDK group's advisories are the JRE's source. Only the
#     JDK risk matrix is read, never the OpenJFX one;
#   - each postgresql.org security-table entry that affects the PostgreSQL
#     pin, and a newer minor on the pin's major.
#
# "Affected" is decided from patched or listed versions, failing closed. Ids
# in the baseline file are suppressed. Detect-only: it never bumps anything.
# Standard library only; no network, no clock, no environment.
#
# Output: the issue section on --out (an empty file when nothing is new), the
# count of new findings on stdout, one summary line on stderr. Exit 0, or 2 on
# a refusal, which is one `::error::` sentence on stderr and no --out file.

import html.parser
import importlib.util
import os
import re
import sys

# Loading the shared module must not leave a __pycache__ in scripts/.
sys.dont_write_bytecode = True


def _load_common():
    """scripts/watch_common.py, loaded by path: `python3 -I` does not put
    this script's folder on sys.path."""
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "watch_common.py")
    spec = importlib.util.spec_from_file_location("watch_common", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


common = _load_common()
Refusal = common.Refusal

CVE_RE = re.compile(r"CVE-\d{4}-\d+")
ISSUE_RE = re.compile(r"^\s*#(\d+)\s*")
ISSUE_REF_RE = re.compile(r"#(\d+)")
SECURITY_FIXES_RE = re.compile(r"security fixes\s*:?", re.IGNORECASE)
TEMURIN_RE = re.compile(r"(?:jdk-)?([0-9]+(?:\.[0-9]+){0,3})\+([0-9]+)")
XY_RE = re.compile(r"([0-9]+)\.([0-9]+)")
DATE_RE = re.compile(r"(20[0-9]{2}-[0-9]{2}-[0-9]{2})(?:\.html)?")
AFFECTED_RE = re.compile(r"The affected versions are (.*?),?\s+and earlier", re.IGNORECASE)
LEADING_NUMBER_RE = re.compile(r"[0-9]+")
SCORE_RE = re.compile(r"(?<![\w.])([0-9]{1,2}\.[0-9])(?![\w.])")
WS_RE = re.compile(r"\s+")

JDK_MATRIX_HEADING = "openjdk risk matrix"
OPENJDK_URL = "https://openjdk.org/groups/vulnerability/advisories/"
PG_SECURITY_URL = "https://www.postgresql.org/support/security/"
RELEASE_TARGET = "%s; %s." % (common.TRIAGE, common.TARGET_SCHEDULED)
OUT_OF_SECTION = "named outside a Security fixes section"


# --- versions ---------------------------------------------------------------

def parse_temurin(s):
    """A Temurin name `[jdk-]F[.I[.U[.P]]]+B` as (F, I, U, P, B); else None.

    The components are padded to four, then the build number follows, so
    25.0.5.1+2 > 25.0.5+8 > 25.0.4.1+1 > 25+36.
    """
    if not isinstance(s, str):
        return None
    m = TEMURIN_RE.fullmatch(s.strip())
    if m is None:
        return None
    parts = [int(p) for p in m.group(1).split(".")]
    return tuple(parts + [0] * (4 - len(parts))) + (int(m.group(2)),)


def openjdk_of(temurin):
    """The OpenJDK version of a Temurin version: its four components padded
    to six. The +build is Temurin's own build number, not an OpenJDK
    component, so it never takes part."""
    return temurin[:4] + (0, 0)


def fmt_temurin(t):
    parts = list(t[:4])
    while len(parts) > 1 and parts[-1] == 0:
        parts.pop()
    return "%s+%d" % (".".join(str(p) for p in parts), t[4])


def parse_xy(s):
    """X.Y as an int pair; anything else None (PostgreSQL's version form)."""
    if not isinstance(s, str):
        return None
    m = XY_RE.fullmatch(s.strip())
    if m is None:
        return None
    return (int(m.group(1)), int(m.group(2)))


# --- HTML -------------------------------------------------------------------

class _BlockParser(html.parser.HTMLParser):
    """An HTML body as a flat list of blocks, in order:

    ("h", level, text) for a heading, ("li", 0, text) for a list item (a
    nested list folds into its outer item) and ("text", 0, text) for any
    other text. Markup is dropped and entities decoded.
    """

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.blocks = []
        self._heading = None
        self._li = None
        self._li_depth = 0

    def handle_starttag(self, tag, attrs):
        if len(tag) == 2 and tag[0] == "h" and tag[1] in "123456":
            self._heading = (int(tag[1]), [])
        elif tag == "li":
            if self._li_depth == 0:
                self._li = []
            self._li_depth += 1

    def handle_endtag(self, tag):
        if len(tag) == 2 and tag[0] == "h" and tag[1] in "123456" and self._heading:
            level, parts = self._heading
            self.blocks.append(("h", level, _clean("".join(parts))))
            self._heading = None
        elif tag == "li" and self._li_depth:
            self._li_depth -= 1
            if self._li_depth == 0:
                self.blocks.append(("li", 0, _clean("".join(self._li))))
                self._li = None

    def handle_data(self, data):
        if self._heading is not None:
            self._heading[1].append(data)
        elif self._li is not None:
            self._li.append(data)
        elif data.strip():
            self.blocks.append(("text", 0, data))


def _clean(text):
    return WS_RE.sub(" ", text).strip()


def html_blocks(text):
    p = _BlockParser()
    p.feed(text or "")
    p.close()
    return p.blocks


# --- Keycloak release notes ---------------------------------------------------

def release_records(releases, pin):
    """Release-note ids and the versions of the releases that record them.

    Returns (records, has_heading). records maps an id to {"versions": the
    set of release versions recording it, "text": the item text, or None when
    only out-of-section mentions record it}. An in-section item's id is its
    first CVE id, or keycloak-issue-N. A CVE named anywhere else, outside a
    Security fixes section or in a non-item block inside one (a paragraph or
    a table cell), is recorded only for a release newer than pin. has_heading says
    whether any release has a Security fixes heading at all.
    """
    records = {}
    has_heading = False

    def record(rid, version, text):
        rec = records.setdefault(rid, {"versions": set(), "text": None})
        rec["versions"].add(version)
        if rec["text"] is None and text is not None:
            rec["text"] = text

    for rel in releases:
        if not isinstance(rel, dict) or rel.get("draft") or rel.get("prerelease"):
            continue
        version = common.parse_version(rel.get("tag_name"))
        if version is None:
            continue
        section = None
        for kind, level, text in html_blocks(rel.get("body")):
            if kind == "h":
                if section is not None and level <= section:
                    section = None
                if SECURITY_FIXES_RE.fullmatch(text):
                    section = level
                    has_heading = True
                    continue
            if section is not None and kind == "li":
                cves = CVE_RE.findall(text)
                issue = ISSUE_RE.match(text)
                if cves:
                    rid = cves[0]
                elif issue:
                    rid = "keycloak-issue-" + issue.group(1)
                else:
                    raise Refusal(
                        "A Security fixes item in the Keycloak %s release notes has "
                        "neither a CVE id nor an issue number." % common.fmt_version(version))
                record(rid, version, item_text(text, rid))
            elif version > pin:
                for cve in CVE_RE.findall(text):
                    record(cve, version, None)
    return records, has_heading


def item_text(text, rid):
    """An item's text for a public issue: no leading #N anchor, no other #N
    token GitHub would link to this repository, no links, and the item's own
    CVE id (shown beside it) not repeated."""
    text = ISSUE_RE.sub("", text, count=1)
    text = re.sub(r"\[?%s\]?:?\s*" % re.escape(rid), "", text, count=1)
    text = ISSUE_REF_RE.sub(r"upstream issue \1", text)
    return common.strip_links(text)


def release_note_findings(records, pin, advisories, adv_found, baseline):
    """Release-note findings, after the advisory fold.

    A record is affected by common.affects() on the versions recording it.
    A CVE that equals an advisory's cve_id takes that advisory's severity; if
    that advisory is itself a finding, the record folds into its row (the
    returned `folds` maps ghsa_id to the release versions) and is not listed
    again. A record is suppressed by its own id, or by its advisory's GHSA id.
    """
    by_cve = {}
    for adv in advisories:
        cve = adv.get("cve_id")
        if cve and cve not in by_cve:
            by_cve[cve] = adv
    found_ghsa = {a.get("ghsa_id") for a in adv_found}
    findings = []
    folds = {}
    for rid, rec in records.items():
        versions = sorted(rec["versions"])
        patched = ", ".join(common.fmt_version(v) for v in versions)
        if not common.affects(pin, patched):
            continue
        adv = by_cve.get(rid)
        if rid in baseline or (adv is not None and adv.get("ghsa_id") in baseline):
            continue
        if adv is not None and adv.get("ghsa_id") in found_ghsa:
            folds.setdefault(adv.get("ghsa_id"), set()).update(versions)
            continue
        findings.append({
            "id": rid,
            "versions": versions,
            "text": rec["text"],
            "severity": adv.get("severity") if adv is not None else None,
            "advisory": adv.get("ghsa_id") if adv is not None else None,
        })
    findings.sort(key=lambda f: f["id"])
    return findings, folds


# --- Temurin and OpenJDK ------------------------------------------------------

def temurin_names(data, path):
    if not isinstance(data, dict) or not isinstance(data.get("releases"), list):
        raise Refusal("The Temurin releases file %s does not hold a releases list." % path)
    parsed = [(n, parse_temurin(n)) for n in data["releases"]]
    parsed = [(n, t) for n, t in parsed if t is not None]
    if not parsed:
        raise Refusal(
            "The Temurin releases file %s has no release name of the form "
            "jdk-F.I.U+B." % path)
    return parsed


def temurin_findings(names, pin, baseline):
    found = []
    for name, version in names:
        rid = "temurin-" + name
        if version > pin and rid not in baseline:
            found.append({"id": rid, "name": name, "version": version})
    found.sort(key=lambda f: f["version"], reverse=True)
    return found


def jdk_matrix(page):
    """The rows of the page's JDK risk matrix, never the OpenJFX one, as
    (header, rows): header is the row that starts "CVE ID"."""
    for table in common.html_tables(page):
        if table["heading"].lower() != JDK_MATRIX_HEADING:
            continue
        header = None
        rows = []
        for row in table["rows"]:
            if header is None:
                if row and row[0] == "CVE ID":
                    header = row
                continue
            rows.append(row)
        if header is not None:
            return header, rows
    return None, []


def openjdk_page(date, page, pin):
    """One OpenJDK advisory page against the Temurin pin.

    Returns None when the page clears the pin, else the finding. The page's
    "The affected versions are …, and earlier" sentence is read; only entries
    on the pin's feature release count, and each must be F(.N){0,5}. The pin
    is affected when its OpenJDK version is at or below the listed one, so a
    tie is affected. A page naming no version for the feature is cleared
    unless its JDK matrix marks that feature's column, which is a refusal.
    """
    feature = pin[0]
    text = _clean(" ".join(t for _, _, t in html_blocks(page)))
    m = AFFECTED_RE.search(text)
    if m is None:
        raise Refusal(
            'The OpenJDK advisory %s has no "The affected versions are" sentence.' % date)
    listed = []
    for entry in (e.strip() for e in m.group(1).split(",")):
        lead = LEADING_NUMBER_RE.match(entry)
        if lead is None or int(lead.group(0)) != feature:
            continue
        if not re.fullmatch(r"%d(\.[0-9]+){0,5}" % feature, entry):
            raise Refusal(
                'The OpenJDK advisory %s lists "%s", which is not a %d version of '
                "the form %d.N.N." % (date, entry, feature, feature))
        parts = [int(p) for p in entry.split(".")]
        listed.append((entry, tuple(parts + [0] * (6 - len(parts)))))
    header, rows = jdk_matrix(page)
    column = header.index(str(feature)) if header and str(feature) in header else None
    marked = []
    for row in rows:
        if column is None or len(row) <= column or not row[column]:
            continue
        cve = CVE_RE.search(row[0])
        if cve is None:
            continue
        score = SCORE_RE.search(row[2]) if len(row) > 2 else None
        score = float(score.group(1)) if score else None
        marked.append({
            "cve": cve.group(0),
            "component": re.sub(r"/\s+", "/", row[1]) if len(row) > 1 else "",
            "score": score,
            "severity": common.cvss_severity(score),
        })
    if not listed:
        if marked:
            raise Refusal(
                "The OpenJDK advisory %s marks %d in its risk matrix but lists no "
                "%d version as affected." % (date, feature, feature))
        return None
    entry, version = max(listed, key=lambda e: e[1])
    if openjdk_of(pin) > version:
        return None
    return {"id": "openjdk-advisory-" + date, "date": date, "listed": entry, "rows": marked}


def read_openjdk_dir(path):
    try:
        names = sorted(os.listdir(path))
    except OSError as e:
        raise Refusal("The OpenJDK advisories folder %s could not be read: %s." % (path, e)) from None
    if not names:
        raise Refusal("The OpenJDK advisories folder %s is empty." % path)
    pages = []
    for name in names:
        m = DATE_RE.fullmatch(name)
        if m is None:
            raise Refusal(
                "The OpenJDK advisories folder %s holds %s, which is not named "
                "for a date." % (path, name))
        pages.append((m.group(1), common.read_text(os.path.join(path, name), "OpenJDK advisory")))
    return pages


def openjdk_findings(pages, pin, baseline):
    found = []
    for date, page in pages:
        f = openjdk_page(date, page, pin)
        if f is not None and f["id"] not in baseline:
            found.append(f)
    found.sort(key=lambda f: f["date"], reverse=True)
    return found


# --- PostgreSQL -----------------------------------------------------------------

def pg_rows(page, path):
    """The security table's rows with a CVE id in the Reference cell."""
    rows = []
    for table in common.html_tables(page):
        header = None
        for row in table["rows"]:
            if header is None:
                if "Reference" in row and "Fixed" in row:
                    header = row
                continue
            ref = row[header.index("Reference")] if len(row) > header.index("Reference") else ""
            cve = CVE_RE.search(ref)
            if cve is None:
                continue
            cells = dict(zip(header, row))
            score_cell = next((v for k, v in cells.items() if "CVSS" in k), "")
            score = SCORE_RE.search(score_cell)
            score = float(score.group(1)) if score else None
            rows.append({
                "cve": cve.group(0),
                "fixed": cells.get("Fixed", ""),
                "score": score,
                "severity": common.cvss_severity(score),
                "summary": common.strip_links(_clean(cells.get("Description", "")).removesuffix(" more details")),
            })
    if not rows:
        raise Refusal("The PostgreSQL security page %s has no row with a CVE id." % path)
    return rows


def pg_findings(rows, pin, baseline):
    return [r for r in rows
            if r["cve"] not in baseline and common.affects(pin, r["fixed"], parse=parse_xy)]


def pg_minor(versions, pin, path):
    """The latest minor of the pin's major, or a Refusal."""
    for entry in versions:
        if isinstance(entry, dict) and str(entry.get("major")) == str(pin[0]):
            try:
                return int(str(entry.get("latestMinor")))
            except ValueError:
                break
    raise Refusal(
        "The PostgreSQL versions file %s has no usable entry for major %d." % (path, pin[0]))


# --- render ---------------------------------------------------------------------

def _sev(severity):
    return severity or "severity not set"


def render(pins, f):
    kc, jre, pg = pins
    kc_v, jre_v, pg_v = common.fmt_version(kc), fmt_temurin(jre), common.fmt_version(pg)
    out = ["### Identity service: Keycloak %s, Temurin %s, PostgreSQL %s" % (kc_v, jre_v, pg_v), ""]
    out.append(
        "The identity service's upstreams, checked against the pins in "
        "`package/keycloak/keycloak.mk`, `package/temurin-jre/temurin-jre.mk` "
        "and `package/rasputin-postgresql/rasputin-postgresql.mk`. A finding "
        "affects a pin unless a fixed version is on the pin's line at or below "
        "it, or every fixed version is on an older line.")
    out.append("")
    if f["adv"]:
        out += ["#### Keycloak advisories affecting %s" % kc_v, ""]
        out.append("| Advisory | CVE | Severity | Published | Fixed in | Summary |")
        out.append("|---|---|---|---|---|---|")
        for a in f["adv"]:
            summary = a.get("summary") or ""
            also = f["folds"].get(a.get("ghsa_id"))
            if also:
                summary += " (also in the release notes of %s)" % ", ".join(
                    common.fmt_version(v) for v in sorted(also))
            patched = "; ".join(str(e.get("patched_versions")) for e in a.get("vulnerabilities") or []
                                if e.get("patched_versions")) or "none listed"
            out.append("| [%s](%s) | %s | %s | %s | %s | %s |" % (
                a.get("ghsa_id"), a.get("html_url") or "", a.get("cve_id") or "none",
                _sev(a.get("severity")), (a.get("published_at") or "")[:10], patched, summary))
        out.append("")
        out.append("S17 response target, the clock starting at publication:")
        out.append("")
        for a in f["adv"]:
            out.append("- %s (%s): %s" % (
                a.get("ghsa_id"), _sev(a.get("severity")), common.response_target(a.get("severity"))))
        out.append("")
    if f["notes"]:
        out += ["#### Keycloak release-note security items affecting %s" % kc_v, ""]
        for n in f["notes"]:
            where = ", ".join(common.fmt_version(v) for v in n["versions"])
            sev = n["severity"]
            source = " from advisory %s" % n["advisory"] if n["advisory"] else ""
            out.append("- `%s` (%s%s): %s. In the release notes of %s. S17: %s" % (
                n["id"], _sev(sev), source, n["text"] or OUT_OF_SECTION, where,
                common.response_target(sev)))
        out.append("")
    if f["temurin"]:
        out += ["#### Temurin releases newer than %s" % jre_v, ""]
        for t in f["temurin"]:
            out.append("- %s (`%s`). S17: %s" % (t["name"], t["id"], RELEASE_TARGET))
        out.append("")
    if f["openjdk"]:
        out += ["#### OpenJDK Vulnerability Group advisories affecting Temurin %s" % jre_v, ""]
        out.append(
            "Adoptium publishes no advisories; Temurin is built from OpenJDK, so "
            "these are the JRE's. The pin's OpenJDK version is %s (the `+build` "
            "is Temurin's own and takes no part)." % ".".join(str(p) for p in openjdk_of(jre)))
        out.append("")
        for o in f["openjdk"]:
            out.append("- [%s](%s%s) (`%s`): affects %s and earlier." % (
                o["date"], OPENJDK_URL, o["date"], o["id"], o["listed"]))
            if not o["rows"]:
                out.append("  - The JDK risk matrix marks no CVE for %d." % jre[0])
            for r in o["rows"]:
                score = "CVSS %.1f" % r["score"] if r["score"] is not None else "no CVSS score"
                out.append("  - %s, %s, %s (%s). S17: %s" % (
                    r["cve"], r["component"], score, _sev(r["severity"]),
                    common.response_target(r["severity"])))
        out.append("")
    if f["pg"]:
        out += ["#### PostgreSQL security fixes affecting %s" % pg_v, ""]
        for r in f["pg"]:
            score = "CVSS %.1f" % r["score"] if r["score"] is not None else "no CVSS score"
            out.append("- [%s](%s%s/) (%s, %s): %s. Fixed in %s. S17: %s" % (
                r["cve"], PG_SECURITY_URL, r["cve"], _sev(r["severity"]), score,
                r["summary"], r["fixed"] or "no version listed",
                common.response_target(r["severity"])))
        out.append("")
    if f["pg_minor"]:
        m = f["pg_minor"]
        out += ["#### PostgreSQL releases newer than %s" % pg_v, ""]
        out.append("- PostgreSQL %s (`%s`). S17: %s" % (m["version"], m["id"], RELEASE_TARGET))
        out.append("")
    out += ["#### What to do", ""]
    out.append(
        "1. Triage each finding within 2 working days: is the flaw reachable "
        "in the identity service's configuration?")
    out.append(
        "2. To move a pin, edit `package/keycloak/keycloak.mk`, "
        "`package/temurin-jre/temurin-jre.mk` or "
        "`package/rasputin-postgresql/rasputin-postgresql.mk`, following the "
        "procedure in its header.")
    out.append(
        "3. Once a release ships the fix for a reachable critical or high, move "
        "`security-floor.txt` to that release: that raises the "
        "`security-update:os` alert on every older node.")
    out.append(
        "4. After triage, add the id to `.github/cve-baseline.txt` on a line of "
        "its own: the `GHSA-…` or CVE id, `keycloak-issue-N`, "
        "`temurin-jdk-…`, `openjdk-advisory-YYYY-MM-DD` or `postgresql-X.Y`. "
        "Until then the finding re-reports every week; a bump past it also "
        "clears it.")
    out.append("")
    return "\n".join(out)


# --- main -----------------------------------------------------------------------

ARGS = ("--keycloak-pin", "--temurin-pin", "--postgresql-pin", "--kc-advisories",
        "--kc-releases", "--temurin-releases", "--openjdk-advisories",
        "--pg-security", "--pg-versions", "--baseline", "--out")


def collect(args):
    """Every finding, or a Refusal. Nothing is written here."""
    kc = common.parse_version(args.keycloak_pin)
    if kc is None:
        raise Refusal('The Keycloak pin "%s" is not a version of the form X.Y.Z.' % args.keycloak_pin)
    jre = parse_temurin(args.temurin_pin)
    if jre is None:
        raise Refusal('The Temurin pin "%s" is not a version of the form F.I.U+B.' % args.temurin_pin)
    pg = parse_xy(args.postgresql_pin)
    if pg is None:
        raise Refusal('The PostgreSQL pin "%s" is not a version of the form X.Y.' % args.postgresql_pin)

    advisories = common.read_list(args.kc_advisories, "Keycloak advisories")
    if not advisories:
        raise Refusal(
            "The Keycloak advisories file %s holds no advisories, so the fetch "
            "is taken to have failed." % args.kc_advisories)
    releases = common.read_list(args.kc_releases, "Keycloak releases")
    if not any(isinstance(r, dict) and common.parse_version(r.get("tag_name")) for r in releases):
        raise Refusal(
            "The Keycloak releases file %s has no release whose tag is a version "
            "of the form X.Y.Z." % args.kc_releases)
    names = temurin_names(common.read_json(args.temurin_releases, "Temurin releases"),
                          args.temurin_releases)
    pages = read_openjdk_dir(args.openjdk_advisories)
    rows = pg_rows(common.read_text(args.pg_security, "PostgreSQL security"), args.pg_security)
    latest = pg_minor(common.read_list(args.pg_versions, "PostgreSQL versions"), pg, args.pg_versions)
    baseline = common.read_baseline(args.baseline)

    records, has_heading = release_records(releases, kc)
    if not has_heading:
        raise Refusal(
            "No release in the Keycloak releases file %s has a Security fixes "
            "heading, so the release-note format is taken to have changed." % args.kc_releases)
    adv = common.advisory_findings(advisories, kc, baseline)
    notes, folds = release_note_findings(records, kc, advisories, adv, baseline)
    minor = None
    if latest > pg[1]:
        mid = "postgresql-%d.%d" % (pg[0], latest)
        if mid not in baseline:
            minor = {"id": mid, "version": "%d.%d" % (pg[0], latest)}
    return (kc, jre, pg), {
        "adv": adv,
        "folds": folds,
        "notes": notes,
        "temurin": temurin_findings(names, jre, baseline),
        "openjdk": openjdk_findings(pages, jre, baseline),
        "pg": pg_findings(rows, pg, baseline),
        "pg_minor": minor,
    }


def main(argv, stdout, stderr):
    parser = common._Parser(prog="keycloak-watch.py", add_help=False)
    for name in ARGS:
        parser.add_argument(name, required=True)
    try:
        args = parser.parse_args(argv)
        pins, f = collect(args)
    except Refusal as e:
        stderr.write("::error::%s\n" % common.actions_escape(str(e)))
        return 2
    counts = (len(f["adv"]), len(f["notes"]), len(f["temurin"]), len(f["openjdk"]),
              len(f["pg"]), 1 if f["pg_minor"] else 0)
    total = sum(counts)
    with open(args.out, "w", encoding="utf-8") as out:
        if total:
            out.write(render(pins, f))
    stdout.write("%d\n" % total)
    stderr.write(
        "identity watch: Keycloak %s, Temurin %s, PostgreSQL %s, %d new finding(s) "
        "(%d advisories, %d release-note items, %d Temurin releases, %d OpenJDK "
        "advisories, %d PostgreSQL CVEs, %d PostgreSQL releases).\n" % (
            (common.fmt_version(pins[0]), fmt_temurin(pins[1]), common.fmt_version(pins[2]), total)
            + counts))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:], sys.stdout, sys.stderr))
