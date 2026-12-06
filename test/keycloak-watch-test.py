#!/usr/bin/env python3
#
# keycloak-watch-test.py — unit tests for scripts/keycloak-watch.py, the
# identity-service half of the weekly cve-watch job, and for the helpers it
# shares with scripts/openbao-watch.py in scripts/watch_common.py
# (geekdojo/geekdojo-brain#1013).
#
#   python3 -I test/keycloak-watch-test.py
#
# Each test names the test case (TC-1013-NN) it implements. The fixtures in
# test/fixtures/keycloak-watch/ are excerpts of the live responses, fetched
# 2026-12-05 and 2026-12-06 with the calls the workflow makes:
#
#   kc-advisories.json     all 84 keycloak/keycloak repository advisories,
#                          only the fields the watch reads;
#   kc-releases.json       the release list's first entry (nightly) and the
#                          26.8.2, 26.8.1, 26.7.1 and 26.4.7 releases;
#   temurin-releases.json  Adoptium's GA release names for [25,26);
#   openjdk/DATE.html      the main column of the OpenJDK Vulnerability Group
#                          advisories of 2026-10-20, 10-21, 10-24 and 11-17;
#   pg-security.html       postgresql.org/support/security/'s known-
#                          vulnerabilities section, two rows per Fixed value;
#   pg-versions.json       postgresql.org/versions.json.
#
# Where a case needs a shape upstream has not published, the test derives it
# from a real fixture and says so. Nothing here touches the network.

import hashlib
import importlib.util
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
SCRIPT = os.path.join(ROOT, "scripts", "keycloak-watch.py")
OPENBAO_SCRIPT = os.path.join(ROOT, "scripts", "openbao-watch.py")
OPENBAO_TEST = os.path.join(HERE, "openbao-watch-test.py")
FIX = os.path.join(HERE, "fixtures", "keycloak-watch")

# Loading the script must not leave a __pycache__ in scripts/.
sys.dont_write_bytecode = True
_spec = importlib.util.spec_from_file_location("keycloak_watch", SCRIPT)
watch = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(watch)
common = watch.common

# test/openbao-watch-test.py as it is on main before this change (TC-1013-16).
OPENBAO_TEST_SHA256 = "04f0b7dd58e4b7ddcd3179fe801fb2947582a74ec730a4675fda01cf03c67f4a"
REFUSAL_RE = re.compile(r"\A::error::[A-Z][^\n]*\.\n\Z")
URGENT = common.response_target(None)
SCHEDULED = common.response_target("medium")
DATES = ("2026-10-20", "2026-10-21", "2026-10-24", "2026-11-17")


def fixture(name):
    with open(os.path.join(FIX, name), encoding="utf-8") as f:
        return f.read()


ADVISORIES = json.loads(fixture("kc-advisories.json"))
RELEASES = json.loads(fixture("kc-releases.json"))
TEMURIN = json.loads(fixture("temurin-releases.json"))
PAGES = {d: fixture("openjdk/%s.html" % d) for d in DATES}
PG_PAGE = fixture("pg-security.html")
PG_VERSIONS = json.loads(fixture("pg-versions.json"))


def kc_release(tag):
    return next(r for r in RELEASES if r["tag_name"] == tag)


def advisory(ghsa):
    return next(a for a in ADVISORIES if a["ghsa_id"] == ghsa)


def rel(tag, body, prerelease=False):
    return {"tag_name": tag, "draft": False, "prerelease": prerelease,
            "html_url": "https://github.com/keycloak/keycloak/releases/tag/" + tag,
            "published_at": "2026-12-01T00:00:00Z", "body": body}


def section(heading, *items, level=3):
    lis = "".join(
        '<li><a href="https://github.com/keycloak/keycloak/issues/%d">#%d</a> %s</li>\n'
        % (60000 + i, 60000 + i, text) for i, text in enumerate(items))
    return "<h%d>%s</h%d>\n<ul>\n%s</ul>\n" % (level, heading, level, lis)


def body(*sections):
    return "<div>\n<h2>All resolved issues</h2>\n%s</div>" % "".join(sections)


def adv(ghsa, cve, severity, patched):
    return {"ghsa_id": ghsa, "cve_id": cve, "severity": severity,
            "published_at": "2026-12-01T00:00:00Z",
            "html_url": "https://github.com/keycloak/keycloak/security/advisories/" + ghsa,
            "summary": "Synthetic advisory",
            "vulnerabilities": [{"package": {"name": "org.keycloak:keycloak-services"},
                                 "vulnerable_version_range": "<" + patched,
                                 "patched_versions": patched}]}


def set_sentence(page, versions):
    """A real page with its "affected versions" list replaced."""
    return re.sub(r"The affected versions are .*?, and earlier",
                  "The affected versions are %s, and earlier" % versions, page, flags=re.S)


def blank_jdk_column(page, index):
    """A real page with cell `index` of every JDK risk-matrix row emptied;
    the OpenJFX matrix after it is left as it is."""
    split = page.index('id="jfx-risk-matrix"')
    jdk, rest = page[:split], page[split:]

    def row(m):
        cells = re.findall(r"<td[^>]*>.*?</td>", m.group(0), re.S)
        if len(cells) <= index:
            return m.group(0)
        cells[index] = "<td></td>"
        return "<tr>" + "".join(cells) + "</tr>"

    return re.sub(r"<tr>.*?</tr>", row, jdk, flags=re.S) + rest


def pg_row(cve, fixed, score, description):
    return (
        "<tr><td><span class=\"nobr\"><a href=\"/support/security/%s/\">%s</a></span><br/>"
        "<a href=\"/about/news/x/\">Announcement</a><br/></td><td>18</td><td>%s</td>"
        "<td>core server<br/><a href=\"https://nvd.nist.gov/\">%s</a><br/>"
        "<span class=\"cvssvector\">AV:N</span></td><td>%s<br/><br/><a href=\"/x/\">more details</a>"
        "</td></tr>" % (cve, cve, fixed, score, description))


def pg_page(*rows):
    """The real page's table header and Components table around these rows."""
    head = PG_PAGE[:PG_PAGE.index("<tbody>") + len("<tbody>")]
    tail = PG_PAGE[PG_PAGE.index("</tbody>"):]
    return head + "".join(rows) + tail


class Run:
    """Writes the inputs into a scratch dir and runs main() on them.

    The defaults are the quiet case: every fixture, pins 26.8.2,
    25.0.5.1+2 and 18.7, an empty baseline.
    """

    def __init__(self, test, **kw):
        self.dir = tempfile.mkdtemp()
        test.addCleanup(shutil.rmtree, self.dir)
        self.out = os.path.join(self.dir, "identity.md")
        self.kw = dict(keycloak="26.8.2", temurin="25.0.5.1+2", postgresql="18.7",
                       advisories=ADVISORIES, releases=RELEASES, names=TEMURIN,
                       pages=PAGES, pg=PG_PAGE, versions=PG_VERSIONS, baseline="")
        self.kw.update(kw)

    def path(self, name):
        return os.path.join(self.dir, name)

    def write(self, name, text):
        with open(self.path(name), "w", encoding="utf-8") as f:
            f.write(text)
        return self.path(name)

    def argv(self):
        k = self.kw
        os.mkdir(self.path("openjdk"))
        for date, page in k["pages"].items():
            self.write("openjdk/%s.html" % date, page)
        return [
            "--keycloak-pin", k["keycloak"],
            "--temurin-pin", k["temurin"],
            "--postgresql-pin", k["postgresql"],
            "--kc-advisories", self.write("kc-advisories.json", json.dumps(k["advisories"])),
            "--kc-releases", self.write("kc-releases.json", json.dumps(k["releases"])),
            "--temurin-releases", self.write("temurin.json", json.dumps(k["names"])),
            "--openjdk-advisories", self.path("openjdk"),
            "--pg-security", self.write("pg-security.html", k["pg"]),
            "--pg-versions", self.write("pg-versions.json", json.dumps(k["versions"])),
            "--baseline", self.write("baseline.ids", k["baseline"]),
            "--out", self.out,
        ]

    def main(self, argv=None):
        stdout, stderr = io.StringIO(), io.StringIO()
        rc = watch.main(self.argv() if argv is None else argv, stdout, stderr)
        return rc, stdout.getvalue(), stderr.getvalue()

    def output(self):
        with open(self.out, encoding="utf-8") as f:
            return f.read()


def note_ids(releases, pin, advisories=ADVISORIES, baseline=frozenset()):
    records, _ = watch.release_records(releases, common.parse_version(pin))
    found = common.advisory_findings(advisories, common.parse_version(pin), baseline)
    notes, _ = watch.release_note_findings(records, common.parse_version(pin), advisories,
                                           found, baseline)
    return {n["id"] for n in notes}


def openjdk(date, pin, page=None):
    return watch.openjdk_page(date, PAGES[date] if page is None else page, watch.parse_temurin(pin))


class KeycloakWatchTest(unittest.TestCase):
    maxDiff = None

    def test_fixtures_are_the_documented_excerpts(self):
        self.assertEqual(len(ADVISORIES), 84)
        self.assertEqual([r["tag_name"] for r in RELEASES],
                         ["nightly", "26.8.2", "26.8.1", "26.7.1", "26.4.7"])
        self.assertEqual(TEMURIN["releases"][0], "jdk-25.0.5.1+2")

    # TC-1013-01: a release with a Security fixes section is reported as
    # affected: each in-section item by its first CVE id or as
    # keycloak-issue-N, plus the two CVEs 26.8.1 names outside the section.
    def test_tc_1013_01_security_section_reported(self):
        want = {
            "CVE-2026-15943", "CVE-2026-18569", "CVE-2026-82968", "CVE-2026-94001",
            "CVE-2026-94000", "CVE-2026-94218", "CVE-2026-94215", "CVE-2026-94213",
            "CVE-2026-94217", "CVE-2026-96446", "CVE-2026-96445", "CVE-2026-97177",
            "CVE-2026-95503", "CVE-2026-97311", "CVE-2026-97846", "CVE-2026-101333",
            "CVE-2026-91777", "keycloak-issue-53393", "CVE-2026-103884",
            "keycloak-issue-53582", "keycloak-issue-53659", "CVE-2026-107121",
            # out of section: under Bugs and under Weaknesses
            "CVE-2026-16104", "CVE-2026-4629",
        }
        releases = [kc_release("26.8.1")]
        self.assertEqual(note_ids(releases, "26.8.0", advisories=[]), want)
        # The second CVE of an in-section item is not an item of its own.
        self.assertNotIn("CVE-2026-37978", note_ids(releases, "26.8.0", advisories=[]))

        run = Run(self, keycloak="26.8.0", releases=releases, temurin="25.0.5.1+2",
                  advisories=[adv("GHSA-0000-0000-0000", None, "low", "1.0.0")])
        rc, out, err = run.main()
        self.assertEqual(rc, 0, err)
        # 24 release-note items and the synthetic advisory (fixed on an older line: cleared).
        self.assertEqual(out, "24\n")
        text = run.output()
        self.assertIn("#### Keycloak release-note security items affecting 26.8.0", text)
        for rid in want:
            self.assertIn("`%s`" % rid, text)

    # TC-1013-02: a release with no security section adds nothing.
    def test_tc_1013_02_no_section_no_finding(self):
        records, has_heading = watch.release_records([kc_release("26.4.7")], (26, 4, 6))
        self.assertEqual(records, {})
        self.assertFalse(has_heading)
        self.assertEqual(note_ids([kc_release("26.4.7")], "26.4.6"), set())

    # TC-1013-03: a listing newer than the pin, on its line or a newer one,
    # is affected.
    def test_tc_1013_03_newer_listing_affected(self):
        pin = (26, 8, 2)
        self.assertIs(common.affects(pin, "26.8.3"), True)
        self.assertIs(common.affects(pin, "26.9.0"), True)
        releases = [
            rel("26.9.0", body(section("Security fixes", "[CVE-2026-90002] newer line"))),
            rel("26.8.3", body(section("Security fixes", "[CVE-2026-90001] same line"))),
        ]
        self.assertEqual(note_ids(releases, "26.8.2"), {"CVE-2026-90001", "CVE-2026-90002"})

    # TC-1013-04: a listing on the pin's line at or below it clears, and so
    # does a set of listings all on older lines.
    def test_tc_1013_04_clearing_rule(self):
        releases = [
            rel("26.9.0", body(section("Security fixes", "[CVE-2026-90003] x"))),
            rel("26.8.1", body(section("Security fixes", "[CVE-2026-90003] x"))),
        ]
        self.assertEqual(note_ids(releases, "26.8.2"), set())
        releases = [
            rel("26.7.5", body(section("Security fixes", "[CVE-2026-90004] x"))),
            rel("26.7.1", body(section("Security fixes", "[CVE-2026-90004] x"))),
            rel("26.4.6", body(section("Security fixes", "[CVE-2026-90004] x"))),
        ]
        self.assertEqual(note_ids(releases, "26.8.2"), set())

    # TC-1013-05: the section ends at the next heading; Weaknesses items with
    # no CVE id are not findings; the render carries no #N, issue URL or <a.
    def test_tc_1013_05_section_bounds_and_hygiene(self):
        releases = [kc_release("26.8.1")]
        ids = note_ids(releases, "26.8.0", advisories=[])
        for issue in ("49009", "51887", "53417"):
            self.assertNotIn("keycloak-issue-" + issue, ids)
        self.assertIn("CVE-2026-4629", ids)
        # At or below the pin, the Weaknesses CVE is not recorded at all.
        records, _ = watch.release_records(releases, (26, 8, 1))
        self.assertNotIn("CVE-2026-4629", records)

        run = Run(self, keycloak="26.8.0", releases=releases,
                  advisories=[adv("GHSA-0000-0000-0000", None, "low", "1.0.0")])
        rc, _, err = run.main()
        self.assertEqual(rc, 0, err)
        text = run.output()
        self.assertNotRegex(text, r"#[0-9]")
        self.assertNotIn("github.com/keycloak/keycloak/issues", text)
        self.assertNotIn("<a", text)
        self.assertIn("OIDC identity provider update reuses masked client secret", text)

    # TC-1013-06 (F-1013-02): a renamed heading in a release newer than the
    # pin still reports its CVE; a mention at or below the pin does not; a
    # mention cleared by an earlier in-section record on the pin's line stays
    # cleared.
    def test_tc_1013_06_heading_drift_fails_closed(self):
        older = [kc_release("26.8.2"), kc_release("26.8.1")]
        renamed = rel("26.8.3", body(section("Security", "[CVE-2026-99999] renamed heading")))
        self.assertIn("CVE-2026-99999", note_ids([renamed] + older, "26.8.2"))
        run = Run(self, releases=[renamed] + older)
        rc, out, err = run.main()
        self.assertEqual(rc, 0, err)
        self.assertNotEqual(out, "0\n")
        self.assertIn("`CVE-2026-99999`", run.output())

        old = rel("26.8.0", body(section("Bugs", "Mentions CVE-2026-99998 in passing")))
        self.assertNotIn("CVE-2026-99998", note_ids([old] + older, "26.8.2"))

        listed = rel("26.8.1", body(section("Security fixes", "[CVE-2026-99997] fixed here")))
        mention = rel("26.8.3", body(section("Bugs", "Regression after CVE-2026-99997 fix")))
        self.assertNotIn("CVE-2026-99997", note_ids([mention, listed], "26.8.2"))

        # F-1013-10: a CVE in a non-item block (a paragraph, a table cell)
        # inside a Security fixes section of a release newer than the pin is
        # reported, not dropped.
        for name, block in (
                ("paragraph", "<p>Fixes CVE-2026-99996 in the admin console.</p>\n"),
                ("table", "<table><tr><td>CVE-2026-99996</td><td>high</td></tr></table>\n")):
            with self.subTest(block=name):
                newer = rel("26.8.3", body("<h3>Security fixes</h3>\n" + block))
                self.assertIn("CVE-2026-99996", note_ids([newer] + older, "26.8.2"))
                run = Run(self, releases=[newer] + older)
                rc, out, err = run.main()
                self.assertEqual(rc, 0, err)
                self.assertNotEqual(out, "0\n")
                self.assertIn("`CVE-2026-99996`", run.output())

    # TC-1013-07: repository advisories, `>=` patched lists and fail-closed.
    def test_tc_1013_07_advisories(self):
        self.assertEqual(common.advisory_findings(ADVISORIES, (26, 8, 2), set()), [])
        gc7q = advisory("GHSA-gc7q-jgjv-vjr2")["vulnerabilities"][0]["patched_versions"]
        q66 = advisory("GHSA-5q66-v53q-pm35")["vulnerabilities"][0]["patched_versions"]
        self.assertEqual((gc7q, q66), (">=22.0.12,>=24.0.7,>=25.0.4", ">= 22.0.3"))
        self.assertIs(common.affects((26, 8, 2), gc7q), False)
        self.assertIs(common.affects((26, 8, 2), q66), False)
        self.assertEqual(common.patched_list(gc7q), [(22, 0, 12), (24, 0, 7), (25, 0, 4)])
        found = common.advisory_findings(ADVISORIES, (26, 6, 4), set())
        self.assertIn("GHSA-95cx-vmr5-3cmr", [a["ghsa_id"] for a in found])
        for patched in (None, "", "27.0.0-rc1"):
            with self.subTest(patched=patched):
                a = adv("GHSA-1111-1111-1111", None, "low", "x")
                a["vulnerabilities"][0]["patched_versions"] = patched
                self.assertEqual(len(common.advisory_findings([a], (26, 8, 2), set())), 1)

    # TC-1013-08: Temurin GA ordering and findings.
    def test_tc_1013_08_temurin(self):
        p = watch.parse_temurin
        self.assertGreater(p("jdk-25.0.5.1+2"), p("25.0.5+8"))
        self.assertGreater(p("25.0.5+8"), p("jdk-25.0.4.1+1"))
        self.assertGreater(p("jdk-25.0.4.1+1"), p("jdk-25+36"))
        self.assertIsNone(p("25.0.5"))
        names = watch.temurin_names(TEMURIN, "t")
        self.assertEqual([f["id"] for f in watch.temurin_findings(names, p("25.0.5+8"), set())],
                         ["temurin-jdk-25.0.5.1+2"])
        self.assertEqual(watch.temurin_findings(names, p("25.0.5.1+2"), set()), [])

    # TC-1013-09 (F-1013-01, F-1013-09): OpenJDK advisories against the
    # Temurin pin, on its OpenJDK components only; a tie is affected; only
    # the JDK matrix's rows marked for 25 are listed, never OpenJFX rows.
    def test_tc_1013_09_openjdk(self):
        want = {"2026-10-20": None, "2026-10-21": "25.0.5",
                "2026-10-24": "25.0.5.0.2", "2026-11-17": "25.0.5.0.3"}
        for date, listed in want.items():
            with self.subTest(date=date, pin="25.0.5+8"):
                f = openjdk(date, "25.0.5+8")
                self.assertEqual(f and f["listed"], listed)
            with self.subTest(date=date, pin="25.0.5.1+2"):
                self.assertIsNone(openjdk(date, "25.0.5.1+2"))

        bare = set_sentence(PAGES["2026-10-21"], "27, 27.0.1.0.3, 25, 8u504")
        self.assertIsNotNone(openjdk("2026-10-21", "25+36", bare))
        self.assertIsNone(openjdk("2026-10-21", "25.0.1+8", bare))
        # Other majors are ignored, never read as 25 nor refused.
        others = set_sentence(PAGES["2026-10-21"], "27, 27.0.1.0.3, 8u504")
        cleared = blank_jdk_column(others, 7)
        self.assertIsNone(openjdk("2026-10-21", "25.0.5+8", cleared))

        rows = openjdk("2026-11-17", "25.0.5+8")["rows"]
        self.assertEqual(len(rows), 10)
        sev = {r["cve"]: (r["score"], r["severity"]) for r in rows}
        self.assertEqual(sev["CVE-2026-114938"], (8.1, "high"))
        self.assertEqual(sev["CVE-2026-114946"], (4.8, "medium"))
        self.assertEqual(sev["CVE-2026-114947"], (3.7, "low"))
        self.assertNotIn("CVE-2026-86144", sev)  # javafx/web, OpenJFX matrix
        self.assertEqual([(r["cve"], r["severity"]) for r in openjdk("2026-10-24", "25.0.5+8")["rows"]],
                         [("CVE-2026-114820", "critical")])

        f = openjdk("2026-10-20", "25.0.4.1+1")
        self.assertIsNotNone(f)
        header, all_rows = watch.jdk_matrix(PAGES["2026-10-20"])
        self.assertEqual(len(all_rows), 48)
        self.assertEqual(len(f["rows"]), 39)
        unmarked = {r[0] for r in all_rows if not r[header.index("25")]}
        self.assertEqual(len(unmarked), 9)
        self.assertFalse(unmarked & {r["cve"] for r in f["rows"]})
        for date in DATES:
            f = openjdk(date, "25+1")
            self.assertFalse(any(r["component"].startswith("javafx") for r in f["rows"]))

        # A page naming no 25 version whose JDK matrix marks no 25 is cleared,
        # though its OpenJFX matrix marks 25.
        page = blank_jdk_column(set_sentence(PAGES["2026-11-17"],
                                             "27.0.1.0.3, 21.0.13.0.3, 8u512"), 7)
        self.assertIn("javafx/", page)
        self.assertIsNone(openjdk("2026-11-17", "25.0.5+8", page))

    # TC-1013-10: the PostgreSQL table, read on X.Y.
    def test_tc_1013_10_postgresql(self):
        rows = watch.pg_rows(PG_PAGE, "p")
        cve = next(r for r in rows if r["cve"] == "CVE-2026-120154")
        self.assertEqual(cve["fixed"], "18.7, 17.12, 16.16, 15.20")
        self.assertEqual(watch.pg_findings([cve], (18, 7), set()), [])
        found = watch.pg_findings([cve], (18, 6), set())
        self.assertEqual([(r["cve"], r["score"], r["severity"]) for r in found],
                         [("CVE-2026-120154", 4.3, "medium")])
        for fixed in ("15.2", "16.1, 15.5"):
            with self.subTest(fixed=fixed):
                old = [r for r in rows if r["fixed"] == fixed]
                self.assertTrue(old)
                self.assertEqual(watch.pg_findings(old, (18, 6), set()), [])
        odd = watch.pg_rows(pg_page(pg_row("CVE-2026-1", "see the announcement", "5.0", "x")), "p")
        self.assertEqual(len(watch.pg_findings(odd, (18, 7), set())), 1)
        # Every row comes from the first table; the Components table adds none.
        self.assertEqual(len(rows), len(re.findall(r'nobr"><a href="/support/security/CVE', PG_PAGE)))
        self.assertIn("This vulnerability exists in the core server product.", PG_PAGE)

    # TC-1013-11: a newer minor on the pin's major.
    def test_tc_1013_11_newer_minor(self):
        self.assertEqual(watch.pg_minor(PG_VERSIONS, (18, 7), "v"), 7)
        rc, out, _ = Run(self).main()
        self.assertEqual((rc, out), (0, "0\n"))
        run = Run(self, postgresql="18.6")
        rc, out, err = run.main()
        self.assertEqual(rc, 0, err)
        self.assertIn("`postgresql-18.7`", run.output())
        run = Run(self, versions=[v for v in PG_VERSIONS if v["major"] != "18"])
        rc, out, err = run.main()
        self.assertEqual((rc, out), (2, ""))
        self.assertIn("no usable entry for major 18", err)

    # TC-1013-12: every id form in the baseline suppresses its finding.
    def test_tc_1013_12_baseline(self):
        quiet = dict(advisories=[adv("GHSA-0000-0000-0000", None, "low", "1.0.0")])
        cases = {
            "GHSA id": (dict(advisories=[adv("GHSA-2222-2222-2222", "CVE-2026-80001", "high", "26.9.0")]),
                        "GHSA-2222-2222-2222"),
            "advisory CVE id": (dict(advisories=[adv("GHSA-2222-2222-2222", "CVE-2026-80001", "high", "26.9.0")]),
                                "CVE-2026-80001"),
            "release-note CVE": (dict(quiet, releases=RELEASES + [rel("26.8.3", body(
                section("Security fixes", "[CVE-2026-80002] x")))]), "CVE-2026-80002"),
            "out-of-section CVE": (dict(quiet, releases=RELEASES + [rel("26.8.3", body(
                section("Bugs", "after CVE-2026-80003")))]), "CVE-2026-80003"),
            "keycloak-issue": (dict(quiet, releases=RELEASES + [rel("26.8.3", body(
                section("Security fixes", "Multiple CVEs in a dependency")))]), "keycloak-issue-60000"),
            "Temurin release": (dict(temurin="25.0.5+8", pages={"2026-10-20": PAGES["2026-10-20"]}),
                                "temurin-jdk-25.0.5.1+2"),
            "OpenJDK advisory": (dict(temurin="25.0.5+8", names={"releases": ["jdk-25.0.5+8"]},
                                      pages={"2026-11-17": PAGES["2026-11-17"]}),
                                 "openjdk-advisory-2026-11-17"),
            "PostgreSQL CVE": (dict(pg=pg_page(pg_row("CVE-2026-80004", "18.8", "6.1", "x")),
                                    versions=[{"major": "18", "latestMinor": "7"}]),
                               "CVE-2026-80004"),
            "PostgreSQL minor": (dict(postgresql="18.6", pg=pg_page(pg_row("CVE-2026-80005", "18.1", "6.1", "x"))),
                                 "postgresql-18.7"),
        }
        for name, (kw, rid) in cases.items():
            with self.subTest(form=name):
                run = Run(self, **kw)
                rc, out, err = run.main()
                self.assertEqual((rc, out), (0, "1\n"), err)
                self.assertIn(rid, run.output())
                run = Run(self, baseline="# triaged\n%s\n" % rid, **kw)
                rc, out, err = run.main()
                self.assertEqual((rc, out), (0, "0\n"), err)
                self.assertEqual(run.output(), "")

    # TC-1013-13: every refusal: exit 2, one ::error:: sentence, no --out,
    # nothing on stdout.
    def test_tc_1013_13_refusals(self):
        def flag_file(flag, text=None):
            def build(run):
                argv = run.argv()
                path = argv[argv.index(flag) + 1]
                if text is None:
                    os.remove(path)
                else:
                    run.write(os.path.basename(path), text)
                return argv
            return build

        def unreadable(flag):
            def build(run):
                argv = run.argv()
                path = argv[argv.index(flag) + 1]
                os.remove(path)
                os.mkdir(path)
                return argv
            return build

        def kw(**k):
            return lambda run: (run.kw.update(k), run.argv())[1]

        def argv_edit(edit):
            return lambda run: edit(run.argv())

        no_heading = [r for r in RELEASES if r["tag_name"] == "26.4.7"]
        marked = set_sentence(PAGES["2026-11-17"], "27.0.1.0.3, 21.0.13.0.3, 8u512")
        no_sentence = re.sub(r"The affected versions are", "Affected:", PAGES["2026-11-17"])
        rows = {
            "Keycloak pin": kw(keycloak="26.8"),
            "Temurin pin": kw(temurin="25.0.5"),
            "PostgreSQL pin": kw(postgresql="18.7.1"),
        }
        for flag in ("--kc-advisories", "--kc-releases", "--temurin-releases", "--pg-versions"):
            rows[flag + " missing"] = flag_file(flag)
            rows[flag + " unreadable"] = unreadable(flag)
            rows[flag + " invalid JSON"] = flag_file(flag, "[{")
        rows.update({
            "--pg-security missing": flag_file("--pg-security"),
            "--baseline missing": flag_file("--baseline"),
            "Keycloak releases not a list": flag_file("--kc-releases", "{}"),
            "Temurin releases not an object": flag_file("--temurin-releases", "[]"),
            "empty advisory list": kw(advisories=[]),
            "no parseable release tag": kw(releases=[rel("nightly", None, prerelease=True)]),
            "no Security fixes heading": kw(releases=no_heading),
            "no parseable Temurin name": kw(names={"releases": ["jdk-25.0.5-ea", "nightly"]}),
            "empty OpenJDK folder": kw(pages={}),
            "OpenJDK folder missing": argv_edit(
                lambda a: a[:a.index("--openjdk-advisories") + 1] + ["/nonexistent/openjdk"]
                + a[a.index("--openjdk-advisories") + 2:]),
            "OpenJDK file not named for a date": kw(pages={"latest": PAGES["2026-11-17"]}),
            "page without the sentence": kw(pages={"2026-11-17": no_sentence}),
            "malformed 25 entry": kw(pages={"2026-11-17": set_sentence(
                PAGES["2026-11-17"], "27.0.1.0.3, 25.0.5-ea, 8u512")}),
            "marked 25 column, no 25 version": kw(pages={"2026-11-17": marked}),
            "PostgreSQL page with no CVE row": kw(pg="<table><tr><th>Reference</th><th>Fixed</th></tr></table>"),
            "versions.json without the major": kw(versions=[{"major": "17", "latestMinor": "12"}]),
            "item with neither CVE nor issue": kw(releases=RELEASES + [rel("26.8.3", "<h3>Security fixes</h3><ul><li>Something</li></ul>")]),
            "argument missing": argv_edit(lambda a: a[:-2]),
            "argument unknown": argv_edit(lambda a: a + ["--extra", "x"]),
        })
        for name, build in rows.items():
            with self.subTest(row=name):
                run = Run(self)
                argv = build(run)
                rc, out, err = run.main(argv)
                self.assertEqual(rc, 2, err)
                self.assertEqual(out, "")
                self.assertFalse(os.path.exists(run.out))
                self.assertRegex(err, REFUSAL_RE)

    # TC-1013-14: the quiet run.
    def test_tc_1013_14_quiet(self):
        run = Run(self)
        rc, out, err = run.main()
        self.assertEqual((rc, out), (0, "0\n"))
        self.assertEqual(os.path.getsize(run.out), 0)
        self.assertEqual(err.count("\n"), 1)
        self.assertTrue(err.startswith(
            "identity watch: Keycloak 26.8.2, Temurin 25.0.5.1+2, PostgreSQL 18.7, "
            "0 new finding(s)"), err)

    # TC-1013-15: one finding from each source; a block per source, each
    # finding with its S17 target, the What-to-do names, escaped refusals.
    def test_tc_1013_15_render(self):
        releases = RELEASES + [rel("26.8.3", body(section(
            "Security fixes", "[CVE-2026-80010] unmatched CVE", "Multiple CVEs in a dependency")))]
        run = Run(self, advisories=[adv("GHSA-3333-3333-3333", "CVE-2026-80011", "medium", "26.9.0")],
                  releases=releases, temurin="25.0.5+8",
                  pages={"2026-11-17": PAGES["2026-11-17"]}, postgresql="18.6",
                  pg=pg_page(pg_row("CVE-2026-80012", "18.7", "3.1", "low one")))
        rc, out, err = run.main()
        self.assertEqual(rc, 0, err)
        self.assertEqual(out, "7\n")
        text = run.output()
        for heading in ("Keycloak advisories affecting 26.8.2",
                        "Keycloak release-note security items affecting 26.8.2",
                        "Temurin releases newer than 25.0.5+8",
                        "OpenJDK Vulnerability Group advisories affecting Temurin 25.0.5+8",
                        "PostgreSQL security fixes affecting 18.6",
                        "PostgreSQL releases newer than 18.6",
                        "What to do"):
            self.assertIn("#### " + heading, text)
        lines = text.splitlines()

        def line(token):
            return next(ln for ln in lines if token in ln)

        self.assertIn(URGENT, line("`CVE-2026-80010`"))
        self.assertIn(URGENT, line("`keycloak-issue-60001`"))
        self.assertIn("- GHSA-3333-3333-3333 (medium): " + SCHEDULED, text)
        self.assertIn(SCHEDULED, line("CVE-2026-80012"))
        self.assertIn(SCHEDULED, line("CVE-2026-114947"))
        self.assertIn(URGENT, line("CVE-2026-114938"))
        self.assertIn(SCHEDULED, line("`temurin-jdk-25.0.5.1+2`"))
        self.assertIn(SCHEDULED, line("`postgresql-18.7`"))
        for name in ("package/keycloak/keycloak.mk", "package/temurin-jre/temurin-jre.mk",
                     "package/rasputin-postgresql/rasputin-postgresql.mk",
                     ".github/cve-baseline.txt", "security-floor.txt", "security-update:os"):
            self.assertIn("`%s`" % name, text)

        run = Run(self, keycloak="26%\r\n::warning::x")
        rc, out, err = run.main()
        self.assertEqual((rc, out), (2, ""))
        self.assertRegex(err, REFUSAL_RE)
        self.assertIn("26%25%0D%0A::warning::x", err)

    # TC-1013-16: OpenBao keeps its behaviour; both watches load
    # watch_common.py from another directory and leave no __pycache__.
    def test_tc_1013_16_openbao_unchanged(self):
        with open(OPENBAO_TEST, "rb") as f:
            self.assertEqual(hashlib.sha256(f.read()).hexdigest(), OPENBAO_TEST_SHA256)
        pycache = os.path.join(ROOT, "scripts", "__pycache__")
        shutil.rmtree(pycache, ignore_errors=True)
        done = subprocess.run([sys.executable, "-I", OPENBAO_TEST], capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stderr[-2000:])
        elsewhere = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, elsewhere)
        done = subprocess.run([sys.executable, "-I", OPENBAO_SCRIPT, "--pin", "2.7"],
                              capture_output=True, text=True, cwd=elsewhere)
        self.assertEqual(done.returncode, 2)
        self.assertRegex(done.stderr, REFUSAL_RE)
        run = Run(self)
        done = subprocess.run([sys.executable, "-I", SCRIPT] + run.argv(),
                              capture_output=True, text=True, cwd=elsewhere)
        self.assertEqual((done.returncode, done.stdout), (0, "0\n"), done.stderr)
        self.assertFalse(os.path.exists(pycache))

    # TC-1013-17: python3 -m trace over both suites runs at least 70% of the
    # executable lines of the three scripts (every line of the two new ones,
    # and all of openbao-watch.py, which holds the changed lines).
    @unittest.skipIf(os.environ.get("KEYCLOAK_WATCH_TRACE") == "child",
                     "this run is the traced child of TC-1013-17 itself")
    def test_tc_1013_17_coverage(self):
        coverdir = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, coverdir)
        env = dict(os.environ, KEYCLOAK_WATCH_TRACE="child")
        for suite in (OPENBAO_TEST, os.path.abspath(__file__)):
            done = subprocess.run(
                [sys.executable, "-I", "-m", "trace", "--count", "--missing",
                 "--coverdir", coverdir, "--summary", suite],
                capture_output=True, text=True, env=env, cwd=ROOT)
            self.assertEqual(done.returncode, 0, done.stderr[-2000:])
        for name in ("keycloak-watch", "watch_common", "openbao-watch"):
            with self.subTest(script=name):
                cover = [f for f in os.listdir(coverdir) if f.endswith(name + ".cover")]
                self.assertEqual(len(cover), 1, os.listdir(coverdir))
                with open(os.path.join(coverdir, cover[0]), encoding="utf-8") as f:
                    lines = f.read().splitlines()
                run = sum(1 for ln in lines if re.match(r"\s*\d+:", ln))
                missed = sum(1 for ln in lines if ln.startswith(">>>>>>"))
                ratio = run / (run + missed)
                print("TC-1013-17 %s: %d of %d lines, %.0f%%" % (
                    name, run, run + missed, 100 * ratio), file=sys.stderr)
                self.assertGreaterEqual(ratio, 0.70)

    # TC-1013-20: a prerelease with a null body is ignored, not a crash.
    def test_tc_1013_20_null_body_prerelease(self):
        self.assertEqual(RELEASES[0], dict(RELEASES[0], tag_name="nightly", prerelease=True, body=None))
        for pin in ("26.8.0", "26.8.2"):
            with self.subTest(pin=pin):
                with_it = Run(self, keycloak=pin)
                without = Run(self, keycloak=pin, releases=RELEASES[1:])
                self.assertEqual(with_it.main()[:2], without.main()[:2])
                self.assertEqual(with_it.output(), without.output())
        self.assertEqual(Run(self).main()[0], 0)

    # TC-1013-21 (F-1013-04): a CVE in an advisory and in the release notes
    # is reported once, in the advisory's row, with the advisory's severity.
    def test_tc_1013_21_advisory_fold(self):
        g95 = advisory("GHSA-95cx-vmr5-3cmr")
        self.assertEqual((g95["cve_id"], g95["severity"]), ("CVE-2026-16102", "high"))
        # 26.7.1 is the real body. The real 26.8.2 body names CVE-2026-16102
        # only as the second CVE of another item, which TC-1013-01 rules is
        # not an item of its own, so 26.8.2 here lists it as an item.
        self.assertIn("CVE-2026-97848] [SECURITY] Protocol mapper with jsonType=JSON bypasses "
                      "CVE-2026-16102 fix", kc_release("26.8.2")["body"])
        r8102 = rel("26.8.2", body(section("Security fixes", "[CVE-2026-16102] listed again")))
        releases = [r8102, kc_release("26.7.1")]
        run = Run(self, keycloak="26.6.4", advisories=[g95], releases=releases)
        rc, out, err = run.main()
        self.assertEqual(rc, 0, err)
        text = run.output()
        self.assertEqual(text.count("CVE-2026-16102"), 1)
        row = next(ln for ln in text.splitlines() if "CVE-2026-16102" in ln)
        self.assertIn("| high |", row)
        self.assertIn("also in the release notes of 26.7.1, 26.8.2", row)
        self.assertIn("- GHSA-95cx-vmr5-3cmr (high): " + URGENT, text)

        # The advisory is cleared, the release-note rule is not: reported once,
        # with the advisory's severity and its scheduled target.
        low = adv("GHSA-4444-4444-4444", "CVE-2026-80020", "low", "26.8.2")
        releases = [rel("26.9.0", body(section("Security fixes", "[CVE-2026-80020] later")))]
        self.assertEqual(common.advisory_findings([low], (26, 8, 2), set()), [])
        run = Run(self, advisories=[low], releases=releases + RELEASES)
        rc, out, err = run.main()
        self.assertEqual((rc, out), (0, "1\n"), err)
        text = run.output()
        self.assertEqual(text.count("CVE-2026-80020"), 1)
        row = next(ln for ln in text.splitlines() if "CVE-2026-80020" in ln)
        self.assertIn("(low from advisory GHSA-4444-4444-4444)", row)
        self.assertIn(SCHEDULED, row)
        self.assertNotIn(URGENT, row)

    def test_shared_helpers(self):
        self.assertEqual([common.cvss_severity(s) for s in (9.0, 8.9, 7.0, 6.9, 4.0, 3.9, None)],
                         ["critical", "high", "high", "medium", "medium", "low", None])
        tables = common.html_tables("<h2>A</h2><table><tr><th>x</th></tr><tr><td>1<br/>2</td></tr></table>")
        self.assertEqual(tables, [{"heading": "A", "rows": [["x"], ["1 2"]]}])
        self.assertIs(common.affects((18, 6), "18.7, 17.12", parse=watch.parse_xy), True)
        self.assertIs(common.affects((18, 7), "18.7, 17.12", parse=watch.parse_xy), False)


if __name__ == "__main__":
    # Loaded from the class, not by unittest.main()'s search of __main__, so
    # it also runs under `python3 -m trace` (TC-1013-17).
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(KeycloakWatchTest)
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    sys.exit(0 if result.wasSuccessful() else 1)
