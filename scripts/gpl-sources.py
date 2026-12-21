#!/usr/bin/env python3
#
# gpl-sources.py — the two checks that stand between a rasputin-os release and
# a GPL component shipped without its source (geekdojo/geekdojo-brain#970).
#
#   gpl-sources.py legal-info DIR
#   gpl-sources.py baked-images --images DIR --entries FILE
#
# legal-info DIR reads Buildroot's DIR/manifest.csv (the target packages; the
# host tools are not in the image) and refuses a release in which:
#
#   - a GPL-family package (licence matching \b(A|L)?GPL) has no saved source:
#     an empty SOURCE ARCHIVE, "not saved", or no non-empty file at
#     sources/<package>[-<version, sanitised as Buildroot does>]/<archive>;
#   - a package's licence is "unknown" or empty, so nobody can say whether its
#     source must ship. rasputin-api and rasputin-agent are the exception:
#     Geekdojo is their licensor, and the bundle README links their source at
#     the control-plane tag their .mk files pin;
#   - temurin-jre's saved archive is not Adoptium's JDK source tarball. It is
#     a prebuilt binary, and Buildroot saves whatever TEMURIN_JRE_SOURCE names
#     unless TEMURIN_JRE_ACTUAL_SOURCE_TARBALL points at the source
#     (pkg-generic.mk, "_ACTUAL_SOURCE_TARBALL"). With no temurin-jre row this
#     rule does nothing.
#
# baked-images --images DIR --entries FILE checks the container images that
# scripts/bake-mesh-images.sh saved into DIR, against the reviewed record in
# FILE (scripts/baked-image-sources.json):
#
#   - every DIR/*.tar matches a DIR/loaded-ids.tsv row by its config digest;
#   - every row's exact ref has an entry in FILE;
#   - the image's package database agrees with the entry's "packages" field:
#     "debian" for an image with a dpkg database, "alpine" for one with an
#     apk database (lib/apk/db/installed), "none" for one with neither; an
#     image with both fails;
#   - on an Alpine image, every regular file is owned by an apk package, is
#     apk's own state (etc/apk/, lib/apk/db/, var/cache/apk/,
#     var/log/apk.log), or lies under the "paths" of one of the entry's
#     "built" items: software the image builds from a git commit, whose
#     "evidence" file must hold the given text.
#
# On a pass it prints the fetch plan on stdout, sorted, for
# scripts/source-bundle.sh fetch:
#   debian<TAB>source<TAB>version                 per Debian source package
#   alpine<TAB>origin<TAB>version<TAB>commit<TAB>branch
#                                                 per Alpine origin, at the
#                                                 aports commit its package
#                                                 records (c:), branch v<M>.<m>
#                                                 from alpine-release
#   git<TAB>name<TAB>url<TAB>commit               per built item
#
#   gpl-sources.py aports-unpack ARCHIVE REPO ORIGIN DEST
#   gpl-sources.py aports-verify DEST
#
# aports-unpack takes GitLab's archive of one aports directory
# (<top>/<REPO>/<ORIGIN>/...) and writes its regular files into DEST. A link,
# an absolute or ".." path, a member outside <REPO>/<ORIGIN>/, an archive
# without <REPO>/<ORIGIN>/APKBUILD, or an APKBUILD whose sha512sums are not
# one literal block (each line "<128 hex>  <name>") or that has source= but
# no sums is refused, and nothing is written. The APKBUILD is read as text,
# never run. It prints "sha512<TAB>name" for each summed file the directory
# does not hold: the distfiles to fetch. An APKBUILD with neither source= nor
# sums (alpine-base) is its directory alone.
#
# aports-verify DEST checks every file DEST/APKBUILD's sha512sums names
# against its sum.
#
# Exit status (as scripts/release-manifest-gate.sh):
#   0  pass; one count line (on stdout for legal-info, on stderr for
#      baked-images, whose stdout is the plan)
#   1  a defect; one "::error::gpl-sources: <sentence>" line per defect on
#      stderr, every defect reported, and no count line or plan
#   2  the check cannot run: a missing or unreadable input, or one that does
#      not parse; one ::error:: sentence
#
# Standard library only. No network, no clock, no environment: every input is
# a path argument. main() reads the files and hands parsed data to the pure
# functions below. test/gpl-sources-test.py covers every status.

import argparse
import csv
import hashlib
import io
import json
import os
import posixpath
import re
import sys
import tarfile

GPL_RE = re.compile(r"\b(A|L)?GPL")
# Packages Geekdojo licenses; their source is linked, not saved by Buildroot.
OWN_PACKAGES = frozenset({"rasputin-api", "rasputin-agent"})
JRE_PACKAGE = "temurin-jre"
JRE_SOURCE_RE = re.compile(r"OpenJDK\d+U-jdk-sources_[0-9.]+_[0-9]+\.tar\.gz")
REQUIRED_COLUMNS = ("PACKAGE", "VERSION", "LICENSE", "SOURCE ARCHIVE")
ENTRIES_HINT = "scripts/baked-image-sources.json"
PACKAGE_KINDS = ("debian", "alpine", "none")
HEX40_RE = re.compile(r"[0-9a-f]{40}")
# A name that is safe as one path component and one plan field.
NAME_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.+-]*")
URL_RE = re.compile(r"https://\S+")
# One line of an APKBUILD's sha512sums block, read literally.
SUM_RE = re.compile(r"([0-9a-f]{128})  ([^/\s]+)")
# The file source-bundle.sh writes into each aports directory to record the
# commit. An archive member of that name would be overwritten or written
# through, so aports-unpack refuses it.
APORTS_COMMIT = "APORTS_COMMIT"
ALPINE_RELEASE_RE = re.compile(r"(\d+)\.(\d+)\.")
# apk's own state: written by apk (the apk-tools origin, whose source the plan
# fetches like any other) and owned by no package.
APK_STATE_DIRS = ("etc/apk/", "lib/apk/db/", "var/cache/apk/")
APK_STATE_FILES = frozenset({"var/log/apk.log"})
UNOWNED_SHOWN = 10

DPKG_STATUS = "var/lib/dpkg/status"
DPKG_STATUS_D = "var/lib/dpkg/status.d/"
APK_INSTALLED = "lib/apk/db/installed"


class Refusal(Exception):
    """The check cannot run (exit 2). The message is one sentence."""


# --- legal-info ------------------------------------------------------------


def classify(licence):
    """'unknown' (no decision possible), 'gpl' (source must ship) or 'other'."""
    text = (licence or "").strip()
    if text == "" or text.lower() == "unknown":
        return "unknown"
    if GPL_RE.search(text):
        return "gpl"
    return "other"


def sanitise(version):
    """Buildroot's `sanitize` (support/misc/utils.mk): '/', ':' and ' ' -> '_'."""
    return version.strip().replace("/", "_").replace(":", "_").replace(" ", "_")


def source_path(package, version, archive):
    """Where `make legal-info` saves a target package's source archive."""
    v = sanitise(version)
    d = f"{package}-{v}" if v else package
    return posixpath.join("sources", d, archive)


def check_legal_info(rows, size_of):
    """Returns (gpl_count, defects). size_of(relpath) is the saved file's size
    in bytes, or None when there is no such file."""
    defects = []
    gpl = 0
    for row in rows:
        pkg = row["PACKAGE"].strip()
        version = row["VERSION"]
        archive = row["SOURCE ARCHIVE"].strip()
        kind = classify(row["LICENSE"])
        if kind == "unknown" and pkg not in OWN_PACKAGES:
            defects.append(
                f"Package {pkg} has licence '{row['LICENSE'].strip() or '(empty)'}' in manifest.csv, "
                f"so nobody can tell whether its source must ship; set its _LICENSE in the package's .mk"
            )
        if pkg == JRE_PACKAGE and not JRE_SOURCE_RE.fullmatch(archive):
            defects.append(
                f"Package {pkg} saves '{archive or '(nothing)'}', which is not Adoptium's JDK source tarball; "
                f"set TEMURIN_JRE_ACTUAL_SOURCE_TARBALL and TEMURIN_JRE_ACTUAL_SOURCE_SITE in "
                f"package/temurin-jre/temurin-jre.mk to the OpenJDK<N>U-jdk-sources tarball and add its hash"
            )
        if kind != "gpl":
            continue
        gpl += 1
        if archive == "" or archive == "not saved":
            defects.append(
                f"Package {pkg} is {row['LICENSE'].strip()} but Buildroot saved no source for it "
                f"(SOURCE ARCHIVE is '{archive or '(empty)'}'); give it a source tarball and keep _REDISTRIBUTE at YES"
            )
            continue
        rel = source_path(pkg, version, archive)
        size = size_of(rel)
        if size is None:
            defects.append(
                f"Package {pkg} is {row['LICENSE'].strip()} but its source {rel} is not in legal-info; "
                f"check that the package downloads and that _REDISTRIBUTE is not NO"
            )
        elif size == 0:
            defects.append(f"Package {pkg} is {row['LICENSE'].strip()} but its source {rel} is empty; delete it from dl/ and rebuild legal-info")
    return gpl, defects


def read_manifest_csv(text):
    """Parses manifest.csv text into row dicts; Refusal when it is not one."""
    try:
        reader = csv.DictReader(io.StringIO(text))
        header = reader.fieldnames or []
        missing = [c for c in REQUIRED_COLUMNS if c not in header]
        if missing:
            raise Refusal(f"The manifest.csv has no {', '.join(missing)} column, so it is not a Buildroot legal-info manifest")
        rows = []
        for row in reader:
            if any(row.get(c) is None for c in REQUIRED_COLUMNS):
                raise Refusal(f"The manifest.csv line {reader.line_num} has fewer columns than its header")
            rows.append(row)
        return rows
    except csv.Error as e:
        raise Refusal(f"The manifest.csv does not parse as CSV ({e})") from e


def run_legal_info(directory):
    if not os.path.isdir(directory):
        raise Refusal(f"The legal-info directory {directory} does not exist")
    path = os.path.join(directory, "manifest.csv")
    if not os.path.isfile(path):
        raise Refusal(f"The file {path} is missing, so there is nothing to check")
    try:
        with open(path, encoding="utf-8", newline="") as f:
            text = f.read()
    except (OSError, UnicodeDecodeError) as e:
        raise Refusal(f"Cannot read {path} ({e})") from e
    rows = read_manifest_csv(text)

    def size_of(rel):
        p = os.path.join(directory, rel)
        return os.path.getsize(p) if os.path.isfile(p) else None

    return check_legal_info(rows, size_of)


# --- baked-images ----------------------------------------------------------


def parse_stanzas(text):
    """Debian control stanzas -> list of {field: value} (first line only)."""
    stanzas, cur = [], {}
    for line in text.splitlines():
        if not line.strip():
            if cur:
                stanzas.append(cur)
                cur = {}
            continue
        if line[0] in " \t":
            continue  # a continuation line; no field read here spans lines
        key, sep, value = line.partition(":")
        if sep:
            cur[key.strip()] = value.strip()
    if cur:
        stanzas.append(cur)
    return stanzas


def source_of(stanza):
    """(source package, source version) of an installed binary package."""
    pkg, ver = stanza.get("Package", ""), stanza.get("Version", "")
    src = stanza.get("Source", "")
    if not src:
        return pkg, ver
    m = re.fullmatch(r"(\S+)\s*\(([^)]+)\)", src)
    if m:
        return m.group(1), m.group(2).strip()
    return src, ver


def merge_layers(layers):
    """layers: the image's layers in order, each a list of (path, bytes).
    Applies whiteouts across layers; returns {path: bytes} of its files."""
    files = {}
    for layer in layers:
        for path, data in layer:
            path = path[2:] if path.startswith("./") else path.lstrip("/")
            d, base = posixpath.split(path)
            if base == ".wh..wh..opq":
                prefix = d + "/"
                for p in [p for p in files if p.startswith(prefix)]:
                    del files[p]
            elif base.startswith(".wh."):
                gone = posixpath.join(d, base[len(".wh."):])
                for p in [p for p in files if p == gone or p.startswith(gone + "/")]:
                    del files[p]
            else:
                files[path] = data
    return files


def read_dpkg(files):
    """(has_dpkg, sources): sources is a set of (source, version) of the
    installed Debian packages."""
    sources = set()
    has_dpkg = False
    for path, data in files.items():
        if path == DPKG_STATUS:
            only_installed = True
        elif path.startswith(DPKG_STATUS_D) and "/" not in path[len(DPKG_STATUS_D):]:
            if path.endswith(".md5sums"):
                continue
            only_installed = False  # distroless status.d stanzas carry no Status
        else:
            continue
        has_dpkg = True
        for st in parse_stanzas(data.decode("utf-8", "replace")):
            status = st.get("Status")
            if only_installed or status is not None:
                if status != "install ok installed":
                    continue
            src, ver = source_of(st)
            if src and ver:
                sources.add((src, ver))
    return has_dpkg, sources


class ApkDb:
    """An Alpine image: its packages, one (package, origin, version, aports
    commit) per database stanza, the
    branch, the regular files no package owns (apk state aside), and the
    image's files for the evidence check."""

    def __init__(self, packages, branch, unowned, files):
        self.packages = packages
        self.branch = branch
        self.unowned = unowned
        self.files = files


def read_apk(text, name):
    """Parses lib/apk/db/installed; returns (packages, branch, owned paths),
    packages a list of (package, origin, version, aports commit).
    Refusal when a stanza lacks its origin, version or a 40-hex commit, or
    there is no alpine-release package to name the branch."""
    where = f"The Alpine package database in {name}"
    packages, owned = [], set()
    release = None
    stanza, d = {}, None

    def flush():
        nonlocal release
        if not stanza:
            return
        pkg = stanza.get("P", "(no P:)")
        for key, what in (("o", "origin (o:)"), ("V", "version (V:)")):
            if not stanza.get(key):
                raise Refusal(f"{where} has package {pkg} with no {what}, so its aports directory cannot be named")
        if not HEX40_RE.fullmatch(stanza.get("c", "")):
            raise Refusal(f"{where} has package {pkg} with aports commit '{stanza.get('c', '')}', which is not 40 hex, so its source cannot be pinned")
        packages.append((pkg, stanza["o"], stanza["V"], stanza["c"]))
        if pkg == "alpine-release":
            release = stanza["V"]

    for line in text.splitlines():
        if not line:
            flush()
            stanza, d = {}, None
            continue
        key, sep, value = line.partition(":")
        if not sep or len(key) != 1:
            raise Refusal(f"{where} has the line '{line[:60]}', which is not '<letter>:<value>'")
        if key == "F":
            d = value
            owned.add(value)
        elif key == "R":
            owned.add(posixpath.join(d, value) if d else value)
        elif key in "PVoc":
            stanza[key] = value
    flush()
    m = ALPINE_RELEASE_RE.match(release or "")
    if m is None:
        raise Refusal(f"{where} has no alpine-release package with an <major>.<minor>. version, so the Alpine branch of its distfiles is unknown")
    return packages, f"v{m.group(1)}.{m.group(2)}", owned


def is_apk_state(path):
    return path in APK_STATE_FILES or path.startswith(APK_STATE_DIRS)


def read_db(layers, name):
    """layers: the image's layers in order, each a list of (path, bytes).
    Returns (has_dpkg, apk, sources): apk is an ApkDb, or None when the image
    has no apk database; sources the Debian (source, version) set."""
    files = merge_layers(layers)
    has_dpkg, sources = read_dpkg(files)
    apk = None
    if APK_INSTALLED in files:
        packages, branch, owned = read_apk(files[APK_INSTALLED].decode("utf-8", "replace"), name)
        unowned = sorted(p for p in files if p not in owned and not is_apk_state(p))
        apk = ApkDb(packages, branch, unowned, files)
    return has_dpkg, apk, sources


def covered(path, prefixes):
    """Whether path is one of prefixes or lies under one ("opt/" or "opt")."""
    for p in prefixes:
        p = p.rstrip("/")
        if path == p or path.startswith(p + "/"):
            return True
    return False


def alpine_defects(ref, entry, apk):
    """The defects of an Alpine image against its entry's built items."""
    defects = []
    built = entry.get("built", [])
    paths = [p for b in built for p in b["paths"]]
    outside = [p for p in apk.unowned if not covered(p, paths)]
    if outside:
        shown = ", ".join(outside[:UNOWNED_SHOWN]) + (", ..." if len(outside) > UNOWNED_SHOWN else "")
        defects.append(
            f"The baked image {ref} has {len(outside)} files that no Alpine package owns and no built item in "
            f"{ENTRIES_HINT} covers, so their source is unknown ({shown}); add a built item for them with its git source"
        )
    for b in built:
        ev = b["evidence"]
        data = apk.files.get(ev["path"])
        if data is None:
            defects.append(f"The baked image {ref} has no file {ev['path']}, which {ENTRIES_HINT} names as the evidence that {b['name']} is built from {b['commit']}; check the entry against the image")
        elif ev["text"].encode("utf-8") not in data:
            defects.append(f"The baked image {ref} file {ev['path']} does not hold '{ev['text']}', so nothing shows {b['name']} is built from {b['commit']}; check the entry against the image")
    return defects


def plan(entries, ids, images):
    """entries: [{ref, packages, licence[, built]}]; ids: [(ref, image id)];
    images: {tarball name: (image id, has_dpkg, apk, sources)}.
    Returns (plan lines, defects)."""
    defects = []
    by_ref = {e["ref"]: e for e in entries}
    ref_by_id = {}
    for ref, image_id in ids:
        ref_by_id[image_id] = ref
        if ref not in by_ref:
            defects.append(f"The baked image {ref} has no entry in {ENTRIES_HINT}; add one with its ref, packages and licence after reviewing the image")
    debian, alpine, git = set(), set(), set()
    for name in sorted(images):
        image_id, has_dpkg, apk, sources = images[name]
        ref = ref_by_id.get(image_id)
        if ref is None:
            defects.append(f"The tarball {name} has config digest {image_id}, which no loaded-ids.tsv row names, so nothing says which ref it is")
            continue
        entry = by_ref.get(ref)
        if entry is None:
            continue  # reported above
        want = entry["packages"]
        if has_dpkg and apk is not None:
            defects.append(f"The baked image {ref} carries both a dpkg and an Alpine package database, so which packages it ships cannot be told; check the image")
        elif apk is not None and want != "alpine":
            defects.append(f"The baked image {ref} carries an Alpine package database but {ENTRIES_HINT} says packages '{want}'; set it to 'alpine'")
        elif apk is None and want == "alpine":
            defects.append(f"The baked image {ref} has no Alpine package database but {ENTRIES_HINT} says packages 'alpine'; check the image and the entry")
        elif has_dpkg and want != "debian":
            defects.append(f"The baked image {ref} carries a dpkg database but {ENTRIES_HINT} says packages '{want}'; set it to 'debian'")
        elif not has_dpkg and want == "debian":
            defects.append(f"The baked image {ref} has no dpkg database but {ENTRIES_HINT} says packages 'debian'; check the image and the entry")
        elif has_dpkg:
            debian.update(sources)
        elif apk is not None:
            found = alpine_defects(ref, entry, apk)
            defects.extend(found)
            if not found:
                alpine.update((o, v, c, apk.branch) for _, o, v, c in apk.packages)
                git.update((b["name"], b["git"], b["commit"]) for b in entry.get("built", []))
    lines = [f"debian\t{s}\t{v}" for s, v in sorted(debian)]
    lines += ["alpine\t" + "\t".join(a) for a in sorted(alpine)]
    lines += ["git\t" + "\t".join(g) for g in sorted(git)]
    return lines, defects


def built_ok(b):
    """Whether b is {name, git (https), commit (40 hex), paths, evidence}."""
    if not isinstance(b, dict):
        return False
    ev = b.get("evidence")
    paths = b.get("paths")
    return (
        isinstance(b.get("name"), str) and NAME_RE.fullmatch(b["name"]) is not None
        and isinstance(b.get("git"), str) and URL_RE.fullmatch(b["git"]) is not None
        and isinstance(b.get("commit"), str) and HEX40_RE.fullmatch(b["commit"]) is not None
        and isinstance(paths, list) and len(paths) > 0 and all(isinstance(p, str) and p for p in paths)
        and isinstance(ev, dict) and all(isinstance(ev.get(k), str) and ev.get(k) for k in ("path", "text"))
    )


def read_entries(path):
    if not os.path.isfile(path):
        raise Refusal(f"The entries file {path} is missing")
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, UnicodeDecodeError) as e:
        raise Refusal(f"Cannot read {path} ({e})") from e
    except json.JSONDecodeError as e:
        raise Refusal(f"The entries file {path} is not valid JSON ({e.msg} at line {e.lineno})") from e
    if not isinstance(data, list):
        raise Refusal(f"The entries file {path} is not a list of entries")
    for i, e in enumerate(data):
        ok = (
            isinstance(e, dict)
            and all(isinstance(e.get(k), str) and e.get(k) for k in ("ref", "packages", "licence"))
            and e["packages"] in PACKAGE_KINDS
        )
        if not ok:
            raise Refusal(f"The entries file {path} entry {i} needs a non-empty ref and licence and packages set to one of {', '.join(PACKAGE_KINDS)}")
        if "built" not in e:
            continue
        if e["packages"] != "alpine":
            raise Refusal(f"The entries file {path} entry {i} has built items but packages '{e['packages']}'; built items are read only on an Alpine image")
        if not isinstance(e["built"], list) or not all(built_ok(b) for b in e["built"]):
            raise Refusal(
                f"The entries file {path} entry {i} has a built item that is not "
                f"{{name, git (an https URL), commit (40 hex), paths (non-empty), evidence {{path, text}}}}"
            )
    return data


def read_ids(path):
    if not os.path.isfile(path):
        raise Refusal(f"The file {path} is missing, so the baked tarballs cannot be named")
    try:
        with open(path, encoding="utf-8") as f:
            text = f.read()
    except (OSError, UnicodeDecodeError) as e:
        raise Refusal(f"Cannot read {path} ({e})") from e
    ids = []
    for n, line in enumerate(text.splitlines(), 1):
        if not line.strip() or line.startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) != 2 or not parts[0] or not parts[1].startswith("sha256:"):
            raise Refusal(f"The file {path} line {n} is not '<ref><TAB>sha256:<id>'")
        ids.append((parts[0], parts[1]))
    return ids


def read_image(path):
    """(image id, layers) of a `docker save` tarball; Refusal when unreadable."""
    name = os.path.basename(path)
    try:
        with tarfile.open(path) as t:
            manifest = json.load(t.extractfile("manifest.json"))
            if not isinstance(manifest, list) or len(manifest) != 1:
                raise Refusal(f"The tarball {name} holds {len(manifest) if isinstance(manifest, list) else 'no'} images; bake-mesh-images.sh saves exactly one")
            cfg = manifest[0]["Config"]
            layers = []
            for layer in manifest[0]["Layers"]:
                with tarfile.open(fileobj=t.extractfile(layer), mode="r:*") as lt:
                    members = []
                    # Whiteouts (.wh.<name>, .wh..wh..opq) are empty regular
                    # files in a layer tar, so they arrive here too.
                    for m in lt.getmembers():
                        if m.isfile():
                            members.append((m.name, lt.extractfile(m).read()))
                    layers.append(members)
    except Refusal:
        raise
    except (OSError, tarfile.TarError, KeyError, TypeError, ValueError, EOFError) as e:
        raise Refusal(f"The tarball {name} is not a readable docker save tarball ({type(e).__name__}: {e})") from e
    return "sha256:" + posixpath.basename(cfg), layers


def run_baked_images(images_dir, entries_path):
    if not os.path.isdir(images_dir):
        raise Refusal(f"The images directory {images_dir} does not exist")
    ids = read_ids(os.path.join(images_dir, "loaded-ids.tsv"))
    entries = read_entries(entries_path)
    images = {}
    for name in sorted(os.listdir(images_dir)):
        if not name.endswith(".tar"):
            continue
        image_id, layers = read_image(os.path.join(images_dir, name))
        images[name] = (image_id, *read_db(layers, name))
    lines, defects = plan(entries, ids, images)
    return len(images), lines, defects


# --- aports ---------------------------------------------------------------


def read_sums(text, where):
    """[(sha512, name)] of an APKBUILD's text, read literally and never run.
    Refusal unless sha512sums is one block of '<128 hex>  <name>' lines, or
    the APKBUILD has neither source= nor sums (the alpine-base shape)."""
    lines = text.splitlines()
    has_source = any(line.startswith("source=") for line in lines)
    starts = [i for i, line in enumerate(lines) if line.startswith("sha512sums=")]
    if not starts:
        if has_source:
            raise Refusal(f"{where} has source= but no sha512sums, so its distfiles cannot be checked")
        return []
    if len(starts) > 1 or lines[starts[0]] not in ('sha512sums="', "sha512sums='"):
        raise Refusal(f"{where} does not open one literal sha512sums block (a line sha512sums=\" alone)")
    quote = lines[starts[0]][-1]
    sums = []
    for n, line in enumerate(lines[starts[0] + 1:], starts[0] + 2):
        if line == quote:
            return sums
        m = SUM_RE.fullmatch(line)
        if m is None or m.group(2) in (".", ".."):
            raise Refusal(f"{where} line {n} is not '<128 hex>  <file name>', so its sha512sums cannot be read literally")
        sums.append((m.group(1), m.group(2)))
    raise Refusal(f"{where} never closes its sha512sums block")


def read_aports_archive(path, repo, origin):
    """({relative path: bytes} of the regular files, {name: target} of the
    symlinks) under <top>/<repo>/<origin>/ in GitLab's archive at path.
    A symlink is accepted only directly in that directory and only to a plain
    name of a regular file there (aports links sibling install scripts, as
    alpine-baselayout.post-upgrade -> alpine-baselayout.post-install).
    Refusal for any other member but the directories above it, and for a
    member named APORTS_COMMIT in that directory."""
    name = os.path.basename(path)
    want = [repo, origin]
    files, links, top = {}, {}, None
    try:
        with tarfile.open(path, "r:*") as t:
            for m in t.getmembers():
                parts = m.name.rstrip("/").split("/")
                if m.name.startswith("/") or any(p in ("", ".", "..") for p in parts):
                    raise Refusal(f"The aports archive {name} has the member {m.name}, an absolute or '..' path; refusing it")
                if top is None:
                    top = parts[0]
                rest = parts[1:]
                if parts[0] != top:
                    raise Refusal(f"The aports archive {name} has the member {m.name} outside its top directory {top}; refusing it")
                if m.issym() and rest[:2] == want and len(rest) == 3:
                    if m.linkname in ("", ".", "..") or "/" in m.linkname:
                        raise Refusal(f"The aports archive {name} has the symlink {m.name} to {m.linkname}, which is not a plain name in its own directory; refusing it")
                    links[rest[2]] = m.linkname
                    continue
                if not (m.isdir() or m.isfile()):
                    raise Refusal(f"The aports archive {name} has the member {m.name}, which is not a regular file or directory; refusing it")
                if m.isdir() and rest == want[: len(rest)]:
                    continue  # <top>/, <top>/<repo>/, <top>/<repo>/<origin>/
                if rest[:2] != want or len(rest) < 3:
                    raise Refusal(f"The aports archive {name} has the member {m.name} outside {repo}/{origin}/; refusing it")
                if m.isdir():
                    continue
                files["/".join(rest[2:])] = t.extractfile(m).read()
    except Refusal:
        raise
    except (OSError, tarfile.TarError, EOFError) as e:
        raise Refusal(f"The aports archive {name} is not a readable tar archive ({type(e).__name__}: {e})") from e
    if APORTS_COMMIT in files or APORTS_COMMIT in links:
        raise Refusal(f"The aports archive {name} has the member {repo}/{origin}/{APORTS_COMMIT}, a name the source bundle reserves for the aports commit; refusing it")
    for link, target in links.items():
        if link in files or target not in files:
            raise Refusal(f"The aports archive {name} has the symlink {repo}/{origin}/{link} to {target}, which is not a regular file beside it; refusing it")
    if "APKBUILD" not in files:
        raise Refusal(f"The aports archive {name} has no {repo}/{origin}/APKBUILD, so the source of the Alpine origin {origin} is not in it")
    return files, links


def run_aports_unpack(archive, repo, origin, dest):
    """Writes the aports directory into dest; returns the sums still to fetch."""
    for what, value in (("repository", repo), ("origin", origin)):
        if NAME_RE.fullmatch(value) is None:
            raise Refusal(f"The aports {what} '{value}' is not a plain name")
    if not os.path.isfile(archive):
        raise Refusal(f"The aports archive {archive} is missing")
    files, links = read_aports_archive(archive, repo, origin)
    sums = read_sums(files["APKBUILD"].decode("utf-8", "replace"), f"The APKBUILD of {repo}/{origin}")
    for _, n in sums:
        if n in links:
            raise Refusal(f"The APKBUILD of {repo}/{origin} sums {n}, which its aports archive holds as a symlink; refusing it")
    for rel, data in files.items():
        p = os.path.join(dest, rel)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "wb") as f:
            f.write(data)
    for link, target in links.items():
        os.symlink(target, os.path.join(dest, link))
    return [(sha, n) for sha, n in sums if n not in files]


def run_aports_verify(dest):
    """Returns (files checked, defects) for dest against its APKBUILD's sums."""
    apkbuild = os.path.join(dest, "APKBUILD")
    if not os.path.isfile(apkbuild):
        raise Refusal(f"The aports directory {dest} has no APKBUILD, so there is nothing to verify it against")
    try:
        with open(apkbuild, encoding="utf-8", errors="replace") as f:
            sums = read_sums(f.read(), f"The APKBUILD in {dest}")
    except OSError as e:
        raise Refusal(f"Cannot read {apkbuild} ({e})") from e
    defects = []
    for want, n in sums:
        p = os.path.join(dest, n)
        if os.path.islink(p):
            defects.append(f"The file {n} in {dest} is a symlink, but its APKBUILD sums it; refusing it")
            continue
        if not os.path.isfile(p):
            defects.append(f"The aports directory {dest} has no {n}, which its APKBUILD sums")
            continue
        h = hashlib.sha512()
        with open(p, "rb") as f:
            for chunk in iter(lambda: f.read(1 << 20), b""):
                h.update(chunk)
        if h.hexdigest() != want:
            defects.append(f"The file {n} in {dest} has sha512 {h.hexdigest()}, but its APKBUILD sums it as {want}; refusing it")
    return len(sums), defects


# --- composition root ------------------------------------------------------


def error(msg):
    print(f"::error::gpl-sources: {msg}.", file=sys.stderr)


def main(argv):
    ap = argparse.ArgumentParser(prog="gpl-sources.py")
    sub = ap.add_subparsers(dest="cmd", required=True)
    li = sub.add_parser("legal-info")
    li.add_argument("dir")
    bi = sub.add_parser("baked-images")
    bi.add_argument("--images", required=True)
    bi.add_argument("--entries", required=True)
    au = sub.add_parser("aports-unpack")
    for a in ("archive", "repo", "origin", "dest"):
        au.add_argument(a)
    av = sub.add_parser("aports-verify")
    av.add_argument("dest")
    try:
        args = ap.parse_args(argv)
    except SystemExit as e:
        return 2 if e.code else 0
    try:
        if args.cmd == "legal-info":
            count, defects = run_legal_info(args.dir)
        elif args.cmd == "baked-images":
            count, lines, defects = run_baked_images(args.images, args.entries)
        elif args.cmd == "aports-unpack":
            for sha, n in run_aports_unpack(args.archive, args.repo, args.origin, args.dest):
                print(f"{sha}\t{n}")
            return 0
        else:
            count, defects = run_aports_verify(args.dest)
    except Refusal as r:
        error(str(r))
        return 2
    for d in defects:
        error(d)
    if defects:
        return 1
    if args.cmd == "legal-info":
        print(f"gpl-sources: {count} GPL-family packages, each with its source saved.")
    elif args.cmd == "aports-verify":
        print(f"gpl-sources: {count} files in {args.dest} match their sha512sums.")
    else:
        for line in lines:
            print(line)
        kinds = [k for k, _, _ in (line.partition("\t") for line in lines)]
        debian = kinds.count("debian")
        extra = ""
        if len(kinds) > debian:
            extra = f", {kinds.count('alpine')} Alpine origins and {kinds.count('git')} git sources"
        print(f"gpl-sources: {count} baked images, each with a reviewed source entry; {debian} Debian source packages{extra} to fetch.", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
