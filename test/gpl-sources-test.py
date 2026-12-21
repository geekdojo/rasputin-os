#!/usr/bin/env python3
#
# gpl-sources-test.py — unit tests for scripts/gpl-sources.py
# (geekdojo/geekdojo-brain#970).
#
#   python3 -I test/gpl-sources-test.py
#
# Each test names the test case (TC-970-NN) it implements. Fixtures are built
# in a temporary directory: legal-info trees in the shape Buildroot 2026.08.1's
# `make legal-info` writes (manifest.csv columns from Makefile:871, source
# directories named <package>-<sanitised version> as pkg-generic.mk:517/676),
# and `docker save` tarballs in the layout bake-mesh-images.sh produces. The
# Headscale dpkg entries under test/fixtures/headscale-0.28.0-dpkg/ are copied
# verbatim from headscale/headscale:0.28.0@sha256:51b1b918... (linux/amd64),
# the image the control-plane pin at v2026.11.2-dev.220 bakes. The Alpine
# package databases under test/fixtures/freeradius-3.2.10-apk/ are
# lib/apk/db/installed copied verbatim from the top layer that writes it in
# freeradius/freeradius-server:3.2.10-alpine@sha256:01b03eb6... (linux/amd64
# and linux/arm64), the image the control-plane RADIUS pin bakes
# (geekdojo/geekdojo-brain#1042). Nothing here touches the network.

import contextlib
import csv
import gzip
import importlib.util
import io
import json
import os
import shutil
import sys
import tarfile
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(HERE, "..", "scripts", "gpl-sources.py")
HEADSCALE_DPKG = os.path.join(HERE, "fixtures", "headscale-0.28.0-dpkg")
HEADSCALE_REF = "headscale/headscale:0.28.0@sha256:51b1b9182bb6219e97374fa89af6b9320d6f87ecc739e328d5357ea4fa7a5ce3"
HEADSCALE_ID = "8432a58ca5afd4583b612b5b5090fd959d875c65132165851355368d2b06e102"

sys.dont_write_bytecode = True
_spec = importlib.util.spec_from_file_location("gpl_sources", SCRIPT)
gs = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(gs)

FREERADIUS_APK = os.path.join(HERE, "fixtures", "freeradius-3.2.10-apk")
# A valid apk database at its smallest: one package and alpine-release.
MINIMAL_APK = (
    b"P:musl\nV:1.2.6-r0\no:musl\nc:8f79d39391b46d6dbf1800fb68b8212a21d5ee2e\n\n"
    b"P:alpine-release\nV:3.24.3-r0\no:alpine-base\nc:ee92350c8a4509152dc91c693814215a884c07c3\n"
)

HEADER = ["PACKAGE", "VERSION", "LICENSE", "LICENSE FILES", "SOURCE ARCHIVE", "SOURCE SITE", "DEPENDENCIES WITH LICENSES"]


def run(*argv):
    """Runs main(argv); returns (status, stdout, stderr)."""
    out, err = io.StringIO(), io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        status = gs.main(list(argv))
    return status, out.getvalue(), err.getvalue()


def errors(stderr):
    return [l for l in stderr.splitlines() if l.startswith("::error::gpl-sources: ")]


class Fixture(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.tmp)

    # A legal-info dir. rows: (package, version, licence, archive, content);
    # content None saves nothing, b"" saves an empty file.
    def legal_info(self, rows, name="legal-info"):
        d = os.path.join(self.tmp, name)
        os.makedirs(os.path.join(d, "sources"), exist_ok=True)
        with open(os.path.join(d, "manifest.csv"), "w", newline="") as f:
            w = csv.writer(f, quoting=csv.QUOTE_ALL)
            w.writerow(HEADER)
            for pkg, ver, lic, archive, content in rows:
                w.writerow([pkg, ver, lic, "COPYING", archive, "https://example.invalid", ""])
                if content is not None:
                    p = os.path.join(d, gs.source_path(pkg, ver, archive))
                    os.makedirs(os.path.dirname(p), exist_ok=True)
                    with open(p, "wb") as g:
                        g.write(content)
        return d


def saved(pkg, ver, lic, archive=None):
    return (pkg, ver, lic, archive or f"{pkg}-{ver}.tar.gz", b"source bytes")


def unsaved(pkg, ver, lic, archive=None):
    return (pkg, ver, lic, archive or f"{pkg}-{ver}.tar.gz", None)


class LegalInfo(Fixture):
    def test_tc_970_01_missing_gpl_sources_each_reported(self):
        # TC-970-01
        d = self.legal_info([unsaved("busybox", "1.37.0", "GPL-2.0"), unsaved("glibc", "2.42", "LGPL-2.1+")])
        status, out, err = run("legal-info", d)
        self.assertEqual(status, 1)
        errs = errors(err)
        self.assertEqual(len(errs), 2, err)
        self.assertIn("busybox", errs[0])
        self.assertIn("sources/busybox-1.37.0/busybox-1.37.0.tar.gz", errs[0])
        self.assertIn("_REDISTRIBUTE", errs[0])
        self.assertIn("glibc", errs[1])
        self.assertIn("sources/glibc-2.42/glibc-2.42.tar.gz", errs[1])
        for e in errs:
            self.assertTrue(e.endswith("."), e)
        self.assertEqual(out, "")
        self.assertNotIn("each with its source saved", err)

    def test_tc_970_04_empty_not_saved_and_zero_byte_archives(self):
        # TC-970-04
        d = self.legal_info([
            ("aaa", "1.0", "GPL-2.0", "", None),
            ("bbb", "1.0", "GPL-2.0", "not saved", None),
            ("ccc", "1.0", "GPL-2.0", "ccc-1.0.tar.gz", b""),
        ])
        status, out, err = run("legal-info", d)
        self.assertEqual(status, 1)
        errs = errors(err)
        self.assertEqual(len(errs), 3, err)
        self.assertIn("aaa", errs[0])
        self.assertIn("'(empty)'", errs[0])
        self.assertIn("bbb", errs[1])
        self.assertIn("'not saved'", errs[1])
        self.assertIn("ccc", errs[2])
        self.assertIn("is empty", errs[2])
        self.assertEqual(out, "")

    def test_tc_970_05_unknown_licence_fails_closed_except_own_packages(self):
        # TC-970-05
        rows = [
            saved("foo", "1.0", "unknown"),
            saved("rasputin-api", "2026.11.2-dev.220", "unknown"),
            saved("rasputin-agent", "2026.11.2-dev.220", ""),
        ]
        status, out, err = run("legal-info", self.legal_info(rows))
        self.assertEqual(status, 1)
        errs = errors(err)
        self.assertEqual(len(errs), 1, err)
        self.assertIn("Package foo has licence 'unknown'", errs[0])
        self.assertEqual(out, "")

        rows = [saved("foo", "1.0", ""), saved("rasputin-api", "1", "unknown")]
        status, _, err = run("legal-info", self.legal_info(rows, "empty-licence"))
        self.assertEqual(status, 1)
        self.assertIn("Package foo has licence '(empty)'", err)

        own = [saved("rasputin-api", "1", "unknown"), saved("rasputin-agent", "1", "")]
        status, out, err = run("legal-info", self.legal_info(own, "own-only"))
        self.assertEqual(status, 0, err)
        self.assertEqual(errors(err), [])

    def test_tc_970_06_which_licences_need_source(self):
        # TC-970-06
        gpl = ["LGPL-2.1+", "GPL-2.0+ WITH Linux-syscall-note", "GPL-3.0-with-GCC-exception", "AGPL-3.0", "BSD-3-Clause, GPL-2.0"]
        other = ["MIT", "Apache-2.0", "MPL-2.0", "BSD-2-Clause"]
        rows = [unsaved(f"g{i}", "1", lic) for i, lic in enumerate(gpl)]
        rows += [unsaved(f"o{i}", "1", lic) for i, lic in enumerate(other)]
        status, _, err = run("legal-info", self.legal_info(rows))
        self.assertEqual(status, 1)
        named = sorted(e.split("Package ", 1)[1].split(" ", 1)[0] for e in errors(err))
        self.assertEqual(named, [f"g{i}" for i in range(len(gpl))])
        for lic in gpl:
            self.assertEqual(gs.classify(lic), "gpl", lic)
        for lic in other:
            self.assertEqual(gs.classify(lic), "other", lic)

    def test_tc_970_07_jre_ships_jdk_source_not_binary(self):
        # TC-970-07
        lic = "GPL-2.0 with Classpath exception"
        binary = "OpenJDK25U-jre_x64_linux_hotspot_25.0.5_8.tar.gz"
        source = "OpenJDK25U-jdk-sources_25.0.5_8.tar.gz"
        base = [saved("busybox", "1.37.0", "GPL-2.0")]

        status, _, err = run("legal-info", self.legal_info(base + [saved("temurin-jre", "25.0.5+8", lic, binary)], "a"))
        self.assertEqual(status, 1)
        errs = errors(err)
        self.assertEqual(len(errs), 1, err)
        self.assertIn("TEMURIN_JRE_ACTUAL_SOURCE_TARBALL", errs[0])
        self.assertIn(binary, errs[0])

        status, out, err = run("legal-info", self.legal_info(base + [saved("temurin-jre", "25.0.5+8", lic, source)], "b"))
        self.assertEqual(status, 0, err)
        self.assertIn("2 GPL-family packages", out)

        status, out, err = run("legal-info", self.legal_info(base, "none"))
        self.assertEqual(status, 0, err)
        self.assertIn("1 GPL-family packages", out)

    def test_tc_970_08_check_cannot_run(self):
        # TC-970-08: each input that stops the check, with the sentence that
        # names it.
        cases = {}
        d = os.path.join(self.tmp, "no-manifest")
        os.makedirs(d)
        cases["(a) no manifest.csv"] = (d, "is missing")

        d = self.legal_info([saved("busybox", "1", "GPL-2.0")], "unreadable")
        os.chmod(os.path.join(d, "manifest.csv"), 0)
        self.addCleanup(os.chmod, os.path.join(d, "manifest.csv"), 0o644)
        cases["(b) unreadable manifest.csv"] = (d, "Cannot read")

        d = os.path.join(self.tmp, "no-column")
        os.makedirs(d)
        with open(os.path.join(d, "manifest.csv"), "w") as f:
            f.write('"PACKAGE","VERSION","LICENSE","LICENSE FILES"\n"busybox","1","GPL-2.0","LICENSE"\n')
        cases["(c) no SOURCE ARCHIVE column"] = (d, "has no SOURCE ARCHIVE column")

        d = os.path.join(self.tmp, "not-csv")
        os.makedirs(d)
        with open(os.path.join(d, "manifest.csv"), "w") as f:
            f.write('{"packages": ["busybox"]}\n')
        cases["(d) non-CSV text"] = (d, "not a Buildroot legal-info manifest")

        d = os.path.join(self.tmp, "binary")
        os.makedirs(d)
        with open(os.path.join(d, "manifest.csv"), "wb") as f:
            f.write(b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\xff\xfe")
        cases["(d) binary file"] = (d, "Cannot read")

        cases["(e) no such dir"] = (os.path.join(self.tmp, "does-not-exist"), "does not exist")

        if os.geteuid() == 0:
            self.fail("TC-970-08 (b) needs a non-root user: root reads a mode-000 file")
        for what, (d, text) in cases.items():
            with self.subTest(what):
                status, out, err = run("legal-info", d)
                self.assertEqual(status, 2, err)
                self.assertEqual(len(errors(err)), 1, err)
                self.assertIn(text, errors(err)[0])
                self.assertTrue(errors(err)[0].endswith("."), err)
                self.assertEqual(out, "")

    def test_tc_970_08_short_row_cannot_run(self):
        # TC-970-08 (a row with fewer columns than the header)
        d = os.path.join(self.tmp, "short-row")
        os.makedirs(d)
        with open(os.path.join(d, "manifest.csv"), "w") as f:
            f.write(",".join(f'"{h}"' for h in HEADER) + '\n"busybox","1"\n')
        status, _, err = run("legal-info", d)
        self.assertEqual(status, 2)
        self.assertIn("fewer columns", err)

    def test_tc_970_09_pass_with_buildroot_directory_names(self):
        # TC-970-09
        rows = [
            # LINUX_VERSION = custom for a custom tarball: sources/linux-custom/
            ("linux", "custom", "GPL-2.0", "linux-6.12.tar.gz", b"k"),
            # A git-ref version with '/', ':' and ' ': sanitised to '_'.
            ("weird", "remotes/origin/1:2 3", "GPL-2.0+", "weird.tar.gz", b"w"),
            # No version: sources/<package>/
            ("noversion", "", "LGPL-2.1", "noversion.tar.gz", b"n"),
            ("busybox", "1.37.0", "GPL-2.0", "busybox-1.37.0.tar.bz2", b"b"),
            ("zlib", "1.3.1", "Zlib", "zlib-1.3.1.tar.xz", None),
            ("rasputin-api", "2026.11.2-dev.220", "unknown", "rasputin-api.tar.gz", b"x"),
        ]
        d = self.legal_info(rows)
        for rel in ("sources/linux-custom/linux-6.12.tar.gz",
                    "sources/weird-remotes_origin_1_2_3/weird.tar.gz",
                    "sources/noversion/noversion.tar.gz"):
            self.assertTrue(os.path.isfile(os.path.join(d, rel)), rel)
        status, out, err = run("legal-info", d)
        self.assertEqual(status, 0, err)
        self.assertEqual(out, "gpl-sources: 4 GPL-family packages, each with its source saved.\n")
        self.assertEqual(err, "")


# --- baked-images ----------------------------------------------------------


def layer_tar(files, gz=True):
    """A layer blob from {path: bytes}; a None value writes a whiteout entry."""
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w") as t:
        for path, data in files.items():
            info = tarfile.TarInfo(path)
            data = data or b""
            info.size = len(data)
            t.addfile(info, io.BytesIO(data))
    raw = buf.getvalue()
    return gzip.compress(raw) if gz else raw


def headscale_files():
    out = {}
    for name in sorted(os.listdir(HEADSCALE_DPKG)):
        with open(os.path.join(HEADSCALE_DPKG, name), "rb") as f:
            out[f"var/lib/dpkg/status.d/{name}"] = f.read()
    return out


class BakedImages(Fixture):
    def image(self, layers, config_id=HEADSCALE_ID, name="img.tar", corrupt_layer=False):
        """Writes a docker-save tarball into images/; layers: list of {path: bytes}."""
        d = os.path.join(self.tmp, "images")
        os.makedirs(d, exist_ok=True)
        path = os.path.join(d, name)
        with tarfile.open(path, "w") as t:
            def add(member, data):
                info = tarfile.TarInfo(member)
                info.size = len(data)
                t.addfile(info, io.BytesIO(data))
            names = []
            for i, files in enumerate(layers):
                blob = layer_tar(files)
                if corrupt_layer:
                    blob = blob[: len(blob) // 2]
                n = f"blobs/sha256/{i:064x}"
                add(n, blob)
                names.append(n)
            cfg = f"blobs/sha256/{config_id}"
            add(cfg, json.dumps({"architecture": "amd64"}).encode())
            add("manifest.json", json.dumps([{"Config": cfg, "RepoTags": None, "Layers": names}]).encode())
        return d

    def ids(self, rows):
        d = os.path.join(self.tmp, "images")
        os.makedirs(d, exist_ok=True)
        with open(os.path.join(d, "loaded-ids.tsv"), "w") as f:
            f.write("# ref\timage id — written by the rasputin-os build.\n")
            for ref, image_id in rows:
                f.write(f"{ref}\tsha256:{image_id}\n")
        return d

    def entries(self, data, raw=None):
        p = os.path.join(self.tmp, "entries.json")
        with open(p, "w") as f:
            f.write(raw if raw is not None else json.dumps(data))
        return p

    def headscale_entry(self, packages="debian", ref=HEADSCALE_REF):
        return [{"ref": ref, "packages": packages, "licence": "BSD-3-Clause"}]

    def test_tc_970_03_no_entry_or_stale_ref(self):
        # TC-970-03
        d = self.image([headscale_files()])
        self.ids([(HEADSCALE_REF, HEADSCALE_ID)])
        stale = "headscale/headscale:0.27.1@sha256:" + "a" * 64
        for what, data in {"no entry": [], "older ref": self.headscale_entry(ref=stale)}.items():
            with self.subTest(what):
                status, out, err = run("baked-images", "--images", d, "--entries", self.entries(data))
                self.assertEqual(status, 1, err)
                errs = errors(err)
                self.assertEqual(len(errs), 1, err)
                self.assertIn(HEADSCALE_REF, errs[0])
                self.assertIn("scripts/baked-image-sources.json", errs[0])
                self.assertEqual(out, "")

    def test_tc_970_10_inputs_missing_or_inconsistent(self):
        # TC-970-10 (a): a tarball whose config digest has no row.
        d = self.image([headscale_files()], config_id="b" * 64, name="stray.tar")
        self.ids([])
        status, out, err = run("baked-images", "--images", d, "--entries", self.entries([]))
        self.assertEqual(status, 1, err)
        self.assertIn("stray.tar", err)
        self.assertEqual(out, "")

        # (b) no loaded-ids.tsv
        os.remove(os.path.join(d, "loaded-ids.tsv"))
        status, out, err = run("baked-images", "--images", d, "--entries", self.entries([]))
        self.assertEqual(status, 2, err)
        self.assertIn("loaded-ids.tsv", err)

        # (c) no entries file; (d) entries not valid JSON
        self.ids([(HEADSCALE_REF, "b" * 64)])
        status, _, err = run("baked-images", "--images", d, "--entries", os.path.join(self.tmp, "nope.json"))
        self.assertEqual(status, 2, err)
        self.assertIn("is missing", err)
        status, _, err = run("baked-images", "--images", d, "--entries", self.entries(None, raw="[{"))
        self.assertEqual(status, 2, err)
        self.assertIn("not valid JSON", err)

    def test_tc_970_10_malformed_entries_and_ids(self):
        # TC-970-10 (the remaining refusals): a wrong shape or packages value
        # in the entries file, a malformed loaded-ids row, no images dir.
        d = self.image([headscale_files()])
        self.ids([(HEADSCALE_REF, HEADSCALE_ID)])
        for raw in ('{"ref": "x"}', '[{"ref": "x", "packages": "rpm", "licence": "MIT"}]', '[{"ref": "", "packages": "debian", "licence": "MIT"}]'):
            with self.subTest(raw):
                status, out, err = run("baked-images", "--images", d, "--entries", self.entries(None, raw=raw))
                self.assertEqual(status, 2, err)
                self.assertEqual(out, "")
        with open(os.path.join(d, "loaded-ids.tsv"), "w") as f:
            f.write(f"{HEADSCALE_REF} {HEADSCALE_ID}\n")
        status, _, err = run("baked-images", "--images", d, "--entries", self.entries(self.headscale_entry()))
        self.assertEqual(status, 2, err)
        self.assertIn("line 1", err)
        status, _, err = run("baked-images", "--images", os.path.join(self.tmp, "nodir"), "--entries", self.entries([]))
        self.assertEqual(status, 2, err)

    def test_tc_970_11_plan_from_headscale_status_d(self):
        # TC-970-11: the pinned image's own dpkg data, split across layers
        # as the image splits it, gives exactly its 8 source packages.
        files = headscale_files()
        layers = [{k: v} for k, v in files.items()]
        d = self.image(layers)
        self.ids([(HEADSCALE_REF, HEADSCALE_ID)])
        status, out, err = run("baked-images", "--images", d, "--entries", self.entries(self.headscale_entry()))
        self.assertEqual(status, 0, err)
        self.assertEqual(out, "".join(f"debian\t{s}\t{v}\n" for s, v in [
            ("base-files", "13.8+deb13u3"),
            ("glibc", "2.41-12+deb13u1"),
            ("libzstd", "1.5.7+dfsg-1"),
            ("media-types", "13.0.0"),
            ("netbase", "6.5"),
            ("openssl", "3.5.4-1~deb13u2"),
            ("tzdata", "2025b-4+deb13u1"),
            ("zlib", "1:1.3.dfsg+really1.3.1-1"),
        ]))
        self.assertIn("1 baked images, each with a reviewed source entry; 8 Debian source packages to fetch.", err)
        self.assertEqual(errors(err), [])

    def test_tc_970_11_plan_from_status_file(self):
        # TC-970-11: a classic var/lib/dpkg/status.
        status_text = "\n".join([
            "Package: foo-bin", "Status: install ok installed", "Source: foo (1.2-3)", "Version: 1.2-3+b1", "Description: x", " continued", "",
            "Package: gone", "Status: deinstall ok config-files", "Version: 9", "",
            "Package: bar-bin", "Status: install ok installed", "Source: bar", "Version: 4.5-6", "",
            "Package: plain", "Status: install ok installed", "Version: 7.0", "",
        ]).encode()
        d = self.image([{"var/lib/dpkg/status": status_text, "var/lib/dpkg/status-old": b"Package: old\nVersion: 1\n"}])
        self.ids([(HEADSCALE_REF, HEADSCALE_ID)])
        status, out, err = run("baked-images", "--images", d, "--entries", self.entries(self.headscale_entry()))
        self.assertEqual(status, 0, err)
        self.assertEqual(out, "debian\tbar\t4.5-6\ndebian\tfoo\t1.2-3\ndebian\tplain\t7.0\n")

    def test_tc_970_11_whiteouts_apply_across_layers(self):
        # TC-970-11: a later layer's whiteout removes an earlier entry.
        files = headscale_files()
        d = self.image([files, {"var/lib/dpkg/status.d/.wh.tzdata": None}])
        self.ids([(HEADSCALE_REF, HEADSCALE_ID)])
        status, out, err = run("baked-images", "--images", d, "--entries", self.entries(self.headscale_entry()))
        self.assertEqual(status, 0, err)
        self.assertNotIn("tzdata", out)
        self.assertEqual(len(out.splitlines()), 7)

        has_dpkg, _, src = gs.read_db([list(files.items()), [("var/lib/dpkg/status.d/.wh..wh..opq", b"")]], "img.tar")
        self.assertFalse(has_dpkg)
        self.assertEqual(src, set())

    def test_tc_970_12_database_and_entry_must_agree(self):
        # TC-970-12
        self.ids([(HEADSCALE_REF, HEADSCALE_ID)])
        cases = [
            ("(a) debian entry, no dpkg database", [{"bin/headscale": b"\x7fELF"}], "debian", False, 1, "has no dpkg database"),
            # TC-1042-37: a valid minimal apk database under "none" is a
            # defect (exit 1) naming Alpine, no longer a refusal.
            ("(b) Alpine database", [{"lib/apk/db/installed": MINIMAL_APK}], "none", False, 1, "Alpine"),
            ("(c) corrupt layer", [headscale_files()], "debian", True, 2, "not a readable docker save tarball"),
            ("(d) dpkg database, entry not debian", [headscale_files()], "none", False, 1, "carries a dpkg database"),
        ]
        for what, layers, packages, corrupt, want, text in cases:
            with self.subTest(what):
                d = self.image(layers, corrupt_layer=corrupt)
                status, out, err = run("baked-images", "--images", d, "--entries", self.entries(self.headscale_entry(packages)))
                self.assertEqual(status, want, err)
                self.assertIn(HEADSCALE_REF if want == 1 or "Alpine" in text else "img.tar", err)
                self.assertIn(text, err)
                self.assertEqual(out, "")

    def test_tc_970_12_none_entry_for_image_without_database(self):
        # TC-970-12: the agreeing case for an image with no package database.
        self.ids([(HEADSCALE_REF, HEADSCALE_ID)])
        d = self.image([{"bin/headscale": b"\x7fELF"}])
        status, out, err = run("baked-images", "--images", d, "--entries", self.entries(self.headscale_entry("none")))
        self.assertEqual(status, 0, err)
        self.assertEqual(out, "")

    def test_tc_970_12_not_a_single_image_save(self):
        # TC-970-12 (c): a tarball holding two images is refused.
        d = os.path.join(self.tmp, "images")
        os.makedirs(d, exist_ok=True)
        self.ids([(HEADSCALE_REF, HEADSCALE_ID)])
        with tarfile.open(os.path.join(d, "two.tar"), "w") as t:
            data = json.dumps([{"Config": "a", "Layers": []}, {"Config": "b", "Layers": []}]).encode()
            info = tarfile.TarInfo("manifest.json")
            info.size = len(data)
            t.addfile(info, io.BytesIO(data))
        status, _, err = run("baked-images", "--images", d, "--entries", self.entries(self.headscale_entry()))
        self.assertEqual(status, 2, err)
        self.assertIn("holds 2 images", err)


# --- Alpine images (geekdojo/geekdojo-brain#1042) --------------------------

FR_REF = "freeradius/freeradius-server:3.2.10-alpine@sha256:01b03eb6a699683727b0bd8ae34e6b9a7bf5a9716dccd4893535a678e27dfbe2"
FR_ID = "072e8c9c632689c09be5831d92deda1101b89a7e109bb82ba52600b4864edab8"
FR_COMMIT = "9071ea041b9172e52eabbba91619afaf3a238795"
FR_BANNER = b"FreeRADIUS Version 3.2.10 (git #9071ea041), for host x86_64-pc-linux-musl"
ARCHES = ("amd64", "arm64")
LOADER = {"amd64": "lib/ld-musl-x86_64.so.1", "arm64": "lib/ld-musl-aarch64.so.1"}


def apk_db(arch):
    with open(os.path.join(FREERADIUS_APK, f"installed-{arch}"), "rb") as f:
        return f.read()


def fr_built(**over):
    b = {
        "name": "freeradius-server",
        "git": "https://github.com/FreeRADIUS/freeradius-server.git",
        "commit": FR_COMMIT,
        "paths": ["opt/", "docker-entrypoint.sh"],
        "evidence": {"path": "opt/sbin/radiusd", "text": "FreeRADIUS Version 3.2.10 (git #9071ea041)"},
    }
    b.update(over)
    return b


def fr_entry(packages="alpine", built=None):
    e = {"ref": FR_REF, "packages": packages, "licence": "GPL-2.0 and LGPL-2.1"}
    if packages == "alpine":
        e["built"] = [built or fr_built()]
    return [e]


def fr_files(arch, db=None):
    """The image as the check sees it: its database, apk's own state, a file a
    package owns, and FreeRADIUS's unowned build under opt/."""
    return {
        "lib/apk/db/installed": apk_db(arch) if db is None else db,
        "etc/apk/world": b"bash\n",
        "var/cache/apk/APKINDEX.630cb808.tar.gz": b"x",
        "var/log/apk.log": b"x",
        LOADER[arch]: b"\x7fELF",
        "opt/sbin/radiusd": b"\x7fELF" + FR_BANNER,
        "opt/etc/raddb/radiusd.conf": b"#",
        "docker-entrypoint.sh": b"#!/bin/sh\n",
    }


class AlpineImages(BakedImages):
    def baked(self, entries, layers):
        self.ids([(FR_REF, FR_ID)])
        d = self.image(layers, config_id=FR_ID)
        return run("baked-images", "--images", d, "--entries", self.entries(entries))

    def test_tc_1042_28_real_databases_and_plan(self):
        # TC-1042-28: the real databases: 41 stanzas from 32 origins, the
        # owned set from F:/R:, and a plan of 32 alpine lines on v3.24 and one
        # git line, the same after dedupe on both architectures.
        plans = {}
        for arch in ARCHES:
            with self.subTest(arch):
                packages, branch, owned = gs.read_apk(apk_db(arch).decode(), "img.tar")
                self.assertEqual(len(packages), 41)
                self.assertEqual(len({o for _, o, _, _ in packages}), 32)
                self.assertEqual(branch, "v3.24")
                for path in ("etc/motd", "etc/crontabs/root", "dev/pts", "bin/busybox", LOADER[arch]):
                    self.assertIn(path, owned)
                for path in ("opt/sbin/radiusd", "docker-entrypoint.sh", "etc/apk/world"):
                    self.assertNotIn(path, owned)
                status, out, err = self.baked(fr_entry(), [fr_files(arch)])
                self.assertEqual(status, 0, err)
                self.assertEqual(errors(err), [])
                lines = out.splitlines()
                alpine = [l.split("\t") for l in lines if l.startswith("alpine\t")]
                self.assertEqual(len(alpine), 32)
                self.assertEqual(len({a[1] for a in alpine}), 32)
                self.assertTrue(all(len(a) == 5 and a[4] == "v3.24" and len(a[3]) == 40 for a in alpine), alpine)
                self.assertIn(["alpine", "musl", "1.2.6-r3", "8f79d39391b46d6dbf1800fb68b8212a21d5ee2e", "v3.24"], alpine)
                self.assertIn(["alpine", "libressl", "4.3.1-r0"], [a[:3] for a in alpine])
                self.assertEqual([l for l in lines if not l.startswith("alpine\t")],
                                 [f"git\tfreeradius-server\thttps://github.com/FreeRADIUS/freeradius-server.git\t{FR_COMMIT}"])
                self.assertEqual(lines, sorted(lines))
                self.assertIn("0 Debian source packages, 32 Alpine origins and 1 git sources to fetch.", err)
                plans[arch] = out
        self.assertEqual(plans["amd64"], plans["arm64"])

    def test_tc_1042_29_database_refusals(self):
        # TC-1042-29: exit 2 with one ::error:: sentence.
        db = apk_db("amd64").decode()
        first = db.split("\n\n", 1)[0]
        cases = {
            "no o:": db.replace("\no:alpine-baselayout\n", "\n", 1),
            "no V:": db.replace("\nV:3.7.2-r1\n", "\n", 1),
            "c: not 40 hex": db.replace("\nc:60a7585bbab2fa0f762504eb617dbca90216e31f\n", "\nc:60a7585bbab2fa0f762504eb617dbca90216e31\n", 1),
            "c: -dirty": db.replace("\nc:60a7585bbab2fa0f762504eb617dbca90216e31f\n", "\nc:60a7585bbab2fa0f762504eb617dbca90216e31f-dirty\n", 1),
            "no alpine-release": "\n\n".join(st for st in db.split("\n\n") if "\nP:alpine-release\n" not in "\n" + st),
        }
        self.assertIn("\nP:alpine-baselayout\n", "\n" + first)
        for what, text in cases.items():
            with self.subTest(what):
                self.assertNotEqual(text, db)
                status, out, err = self.baked(fr_entry(), [fr_files("amd64", text.encode())])
                self.assertEqual(status, 2, err)
                self.assertEqual(len(errors(err)), 1, err)
                self.assertIn("The Alpine package database in img.tar", err)
                self.assertTrue(errors(err)[0].endswith("."), err)
                self.assertEqual(out, "")

    def test_tc_1042_30_defects(self):
        # TC-1042-30 (F-1042-04 a): exit 1, no plan, the ref named.
        extra = {f"usr/local/bin/tool{i:02d}": b"x" for i in range(12)}
        cases = [
            ("both databases", fr_entry(), [{**fr_files("amd64"), **headscale_files()}], "both a dpkg and an Alpine package database"),
            ("none on Alpine", fr_entry("none"), [fr_files("amd64")], "carries an Alpine package database but scripts/baked-image-sources.json says packages 'none'"),
            ("debian on Alpine", fr_entry("debian"), [fr_files("amd64")], "carries an Alpine package database but scripts/baked-image-sources.json says packages 'debian'"),
            ("alpine, no apk database", fr_entry(), [{"opt/sbin/radiusd": FR_BANNER}], "has no Alpine package database"),
            ("unowned outside paths", fr_entry(), [{**fr_files("amd64"), **extra}], "has 12 files that no Alpine package owns"),
            ("evidence path missing", fr_entry(built=fr_built(evidence={"path": "opt/sbin/radiusd-x", "text": "FreeRADIUS"})), [fr_files("amd64")], "has no file opt/sbin/radiusd-x"),
            ("evidence text absent", fr_entry(built=fr_built(evidence={"path": "opt/sbin/radiusd", "text": "FreeRADIUS Version 3.2.11"})), [fr_files("amd64")], "does not hold 'FreeRADIUS Version 3.2.11'"),
            ("paths not covering opt/", fr_entry(built=fr_built(paths=["docker-entrypoint.sh"])), [fr_files("amd64")], "has 2 files that no Alpine package owns"),
        ]
        for what, entries, layers, text in cases:
            with self.subTest(what):
                status, out, err = self.baked(entries, layers)
                self.assertEqual(status, 1, err)
                self.assertEqual(len(errors(err)), 1, err)
                self.assertIn(FR_REF, errors(err)[0])
                self.assertIn(text, errors(err)[0])
                self.assertEqual(out, "")
        # The unowned sentence names the first ten, sorted, and no more.
        _, _, err = self.baked(fr_entry(), [{**fr_files("amd64"), **extra}])
        for i in range(10):
            self.assertIn(f"usr/local/bin/tool{i:02d}", err)
        self.assertNotIn("usr/local/bin/tool10", err)
        self.assertIn("...", err)
        # A fully covered image passes.
        status, _, err = self.baked(fr_entry(), [fr_files("amd64")])
        self.assertEqual(status, 0, err)

    def test_tc_1042_30_whiteout_removes_unowned(self):
        # TC-1042-30: a file a later layer deletes is not in the image.
        status, _, err = self.baked(fr_entry(), [{**fr_files("amd64"), "usr/local/bin/x": b"x"}, {"usr/local/bin/.wh.x": None}])
        self.assertEqual(status, 0, err)

    def test_tc_1042_31_entries_file(self):
        # TC-1042-31: built only on Alpine, https git, 40-hex commit,
        # non-empty paths, a known packages kind.
        def debian_with_built():
            e = fr_entry("debian")
            e[0]["built"] = [fr_built()]
            return e
        refused = {
            "built on debian": debian_with_built(),
            "http git": fr_entry(built=fr_built(git="http://github.com/FreeRADIUS/freeradius-server.git")),
            "39-hex commit": fr_entry(built=fr_built(commit=FR_COMMIT[:39])),
            "empty paths": fr_entry(built=fr_built(paths=[])),
            "no evidence": fr_entry(built={k: v for k, v in fr_built().items() if k != "evidence"}),
            "packages rpm": [{"ref": FR_REF, "packages": "rpm", "licence": "GPL-2.0"}],
        }
        for what, data in refused.items():
            with self.subTest(what):
                with self.assertRaises(gs.Refusal):
                    gs.read_entries(self.entries(data))
                status, out, err = self.baked(data, [fr_files("amd64")])
                self.assertEqual(status, 2, err)
                self.assertEqual(len(errors(err)), 1, err)
                self.assertEqual(out, "")
        self.assertEqual(gs.read_entries(self.entries(fr_entry())), fr_entry())
        # The committed record is accepted, with its FreeRADIUS entry.
        committed = gs.read_entries(os.path.join(HERE, "..", "scripts", "baked-image-sources.json"))
        self.assertEqual([e for e in committed if e["ref"] == FR_REF][0]["built"], [fr_built()])


# --- aports-unpack and aports-verify ---------------------------------------

SUMMED = {"musl-1.2.6.tar.gz": b"distfile bytes", "ldconfig": b"#!/bin/sh\n"}


def sha512(data):
    import hashlib
    return hashlib.sha512(data).hexdigest()


def apkbuild(sums=SUMMED, source=True, extra=""):
    text = "pkgname=musl\npkgver=1.2.6\n" + extra
    if source:
        text += 'source="https://musl.libc.org/releases/musl-$pkgver.tar.gz\n\tldconfig\n\t"\n'
    if sums is not None:
        text += 'sha512sums="\n' + "".join(f"{sha512(d)}  {n}\n" for n, d in sums.items()) + '"\n'
    return text.encode()


TOP = "aports-8f79d39391b46d6dbf1800fb68b8212a21d5ee2e-main-musl"


def aports_archive(path, members):
    """members: [(name, type, data or linkname)], type one of file, dir,
    sym, link. Written gzipped as GitLab serves it."""
    with tarfile.open(path, "w:gz") as t:
        for name, kind, data in members:
            info = tarfile.TarInfo(name)
            if kind == "file":
                info.size = len(data)
                t.addfile(info, io.BytesIO(data))
                continue
            info.type = {"dir": tarfile.DIRTYPE, "sym": tarfile.SYMTYPE, "link": tarfile.LNKTYPE}[kind]
            if kind in ("sym", "link"):
                info.linkname = data
            t.addfile(info)


def good_members(build=None):
    return [
        (f"{TOP}/", "dir", None),
        (f"{TOP}/main/", "dir", None),
        (f"{TOP}/main/musl/", "dir", None),
        (f"{TOP}/main/musl/APKBUILD", "file", build if build is not None else apkbuild()),
        (f"{TOP}/main/musl/ldconfig", "file", SUMMED["ldconfig"]),
    ]


class Aports(Fixture):
    def unpack(self, members, repo="main", origin="musl"):
        archive = os.path.join(self.tmp, "aports.tar.gz")
        aports_archive(archive, members)
        dest = os.path.join(self.tmp, "dest")
        return run("aports-unpack", archive, repo, origin, dest), dest

    def listing(self, dest):
        return sorted(os.listdir(dest)) if os.path.isdir(dest) else []

    def test_tc_1042_32_unpack_refusals(self):
        # TC-1042-32 (F-1042-04 b): each refused, nothing in DEST.
        base = good_members()
        not_regular = "which is not a regular file or directory"
        not_plain = "which is not a plain name in its own directory"
        not_beside = "which is not a regular file beside it"
        reserved = "a name the source bundle reserves for the aports commit"
        evil = f"{TOP}/main/musl/evil"
        cases = {
            "absolute symlink": (base + [(evil, "sym", "/etc/passwd")], not_plain),
            "../ symlink": (base + [(evil, "sym", "../x")], not_plain),
            "sub/ symlink": (base + [(evil, "sym", "sub/x")], not_plain),
            "dangling symlink": (base + [(evil, "sym", "missing")], not_beside),
            "symlink to a symlink": (base + [(f"{TOP}/main/musl/a", "sym", "ldconfig"), (evil, "sym", "a")], not_beside),
            "symlink below the directory": (base + [(f"{TOP}/main/musl/sub/", "dir", None), (f"{TOP}/main/musl/sub/evil", "sym", "x")], not_regular),
            "summed symlink": (base + [(f"{TOP}/main/musl/musl-1.2.6.tar.gz", "sym", "ldconfig")], "which its aports archive holds as a symlink"),
            "hardlink": (base + [(evil, "link", f"{TOP}/main/musl/APKBUILD")], not_regular),
            "hardlink to a sibling name": (base + [(evil, "link", "ldconfig")], not_regular),
            "dot-dot": (base + [(f"{TOP}/main/musl/../../../evil", "file", b"x")], "an absolute or '..' path"),
            "absolute": (base + [("/tmp/evil", "file", b"x")], "an absolute or '..' path"),
            "outside the prefix": (base + [(f"{TOP}/main/busybox/APKBUILD", "file", b"x")], "outside main/musl/"),
            "no APKBUILD": ([m for m in base if not m[0].endswith("/APKBUILD")], "has no main/musl/APKBUILD"),
            "another repo's directory": (base + [(f"{TOP}/community/", "dir", None)], "outside main/musl/"),
            # F-1042-33: the link-name collision and the targets that are no name.
            "symlink named like a regular file": (base + [(f"{TOP}/main/musl/ldconfig", "sym", "APKBUILD")], not_beside),
            "symlink to ''": (base + [(evil, "sym", "")], not_plain),
            "symlink to '.'": (base + [(evil, "sym", ".")], not_plain),
            "symlink to '..'": (base + [(evil, "sym", "..")], not_plain),
            # F-1042-32: APORTS_COMMIT is the bundle's name for the commit.
            "APORTS_COMMIT symlink": (base + [(f"{TOP}/main/musl/APORTS_COMMIT", "sym", "APKBUILD")], reserved),
            "APORTS_COMMIT file": (base + [(f"{TOP}/main/musl/APORTS_COMMIT", "file", b"x")], reserved),
        }
        for what, (members, text) in cases.items():
            with self.subTest(what):
                (status, out, err), dest = self.unpack(members)
                self.assertEqual(status, 2, err)
                self.assertEqual(len(errors(err)), 1, err)
                self.assertIn(text, err)
                self.assertEqual(self.listing(dest), [])
                self.assertEqual(out, "")
        (status, _, err), dest = self.unpack(base, repo="community")
        self.assertEqual(status, 2, err)
        self.assertIn("outside community/musl/", err)

    def test_tc_1042_32_unpack_valid(self):
        # TC-1042-32: regular files land in DEST; only the sums whose files
        # are not local are printed.
        (status, out, err), dest = self.unpack(good_members())
        self.assertEqual(status, 0, err)
        self.assertEqual(self.listing(dest), ["APKBUILD", "ldconfig"])
        with open(os.path.join(dest, "ldconfig"), "rb") as f:
            self.assertEqual(f.read(), SUMMED["ldconfig"])
        self.assertEqual(out, f"{sha512(SUMMED['musl-1.2.6.tar.gz'])}\tmusl-1.2.6.tar.gz\n")

    def test_tc_1042_32_unpack_sibling_symlink(self):
        # TC-1042-32 (F-1042-29): a symlink directly in <repo>/<origin>/ to a
        # plain name of a regular file beside it, in the real
        # alpine-baselayout shape, is extracted as that same relative link,
        # and the directory still verifies against its sums.
        d = f"{TOP}/main/alpine-baselayout"
        script = b"#!/bin/sh\nexit 0\n"
        build = apkbuild(sums={"alpine-baselayout.post-install": script})
        members = [
            (f"{TOP}/", "dir", None),
            (f"{TOP}/main/", "dir", None),
            (f"{d}/", "dir", None),
            # The link comes before its target, as the order is GitLab's.
            (f"{d}/alpine-baselayout.post-upgrade", "sym", "alpine-baselayout.post-install"),
            (f"{d}/APKBUILD", "file", build),
            (f"{d}/alpine-baselayout.post-install", "file", script),
        ]
        (status, out, err), dest = self.unpack(members, origin="alpine-baselayout")
        self.assertEqual(status, 0, err)
        self.assertEqual(out, "")
        self.assertEqual(self.listing(dest), ["APKBUILD", "alpine-baselayout.post-install", "alpine-baselayout.post-upgrade"])
        link = os.path.join(dest, "alpine-baselayout.post-upgrade")
        self.assertTrue(os.path.islink(link))
        self.assertEqual(os.readlink(link), "alpine-baselayout.post-install")
        self.assertFalse(os.path.islink(os.path.join(dest, "alpine-baselayout.post-install")))
        self.assertEqual(run("aports-verify", dest)[0], 0)

    def test_tc_1042_33_literal_sums(self):
        # TC-1042-33
        h = sha512(b"x")
        bad = {
            "127 hex": f'sha512sums="\n{h[:127]}  ldconfig\n"\n',
            "one space": f'sha512sums="\n{h} ldconfig\n"\n',
            "slash in name": f'sha512sums="\n{h}  ../ldconfig\n"\n',
            "unclosed": f'sha512sums="\n{h}  ldconfig\n',
            "not a block": f'sha512sums="{h}  ldconfig"\n',
        }
        for what, sums in bad.items():
            with self.subTest(what):
                build = apkbuild(sums=None) + sums.encode()
                (status, _, err), dest = self.unpack(good_members(build))
                self.assertEqual(status, 2, err)
                self.assertEqual(self.listing(dest), [])
        (status, _, err), dest = self.unpack(good_members(apkbuild(sums=None)))
        self.assertEqual(status, 2, err)
        self.assertIn("has source= but no sha512sums", err)
        # alpine-base: neither source= nor sums; its directory alone.
        (status, out, err), dest = self.unpack(good_members(apkbuild(sums=None, source=False)))
        self.assertEqual(status, 0, err)
        self.assertEqual(out, "")
        self.assertEqual(run("aports-verify", dest)[0], 0)
        # The APKBUILD is read, never run.
        marker = os.path.join(self.tmp, "marker")
        shutil.rmtree(dest)
        (status, _, err), dest = self.unpack(good_members(apkbuild(extra=f"$(touch {marker})\n`touch {marker}`\n")))
        self.assertEqual(status, 0, err)
        with open(os.path.join(dest, "musl-1.2.6.tar.gz"), "wb") as f:
            f.write(SUMMED["musl-1.2.6.tar.gz"])
        self.assertEqual(run("aports-verify", dest)[0], 0)
        self.assertFalse(os.path.exists(marker))

    def test_tc_1042_34_verify(self):
        # TC-1042-34
        (status, _, err), dest = self.unpack(good_members())
        self.assertEqual(status, 0, err)
        dist = os.path.join(dest, "musl-1.2.6.tar.gz")
        with open(dist, "wb") as f:
            f.write(SUMMED["musl-1.2.6.tar.gz"])
        status, out, err = run("aports-verify", dest)
        self.assertEqual(status, 0, err)
        self.assertIn("2 files", out)
        with open(dist, "wb") as f:
            f.write(SUMMED["musl-1.2.6.tar.gz"][:-1] + b"X")
        status, out, err = run("aports-verify", dest)
        self.assertEqual(status, 1, err)
        self.assertEqual(len(errors(err)), 1, err)
        self.assertIn("The file musl-1.2.6.tar.gz in", err)
        self.assertEqual(out, "")
        os.remove(dist)
        status, _, err = run("aports-verify", dest)
        self.assertEqual(status, 1, err)
        self.assertIn("has no musl-1.2.6.tar.gz", err)
        # A summed file is never a symlink, even to a file with its bytes.
        real = os.path.join(self.tmp, "real-distfile")
        with open(real, "wb") as f:
            f.write(SUMMED["musl-1.2.6.tar.gz"])
        os.symlink(real, dist)
        status, _, err = run("aports-verify", dest)
        self.assertEqual(status, 1, err)
        self.assertIn("musl-1.2.6.tar.gz in", err)
        self.assertIn("is a symlink", err)
        os.remove(dist)
        os.remove(os.path.join(dest, "APKBUILD"))
        status, _, err = run("aports-verify", dest)
        self.assertEqual(status, 2, err)
        self.assertIn("has no APKBUILD", err)


class Cli(unittest.TestCase):
    def test_tc_970_08_usage_is_a_refusal(self):
        # TC-970-08: no subcommand cannot run (status 2).
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(gs.main([]), 2)
            self.assertEqual(gs.main(["baked-images", "--images", "x"]), 2)


if __name__ == "__main__":
    unittest.main(verbosity=2)
