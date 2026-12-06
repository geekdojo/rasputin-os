#!/bin/sh
#
# Tests for rasputin-identity-rollback.sh, the identity service's version gate
# that keycloak-db.service runs first in each start
# (geekdojo/geekdojo-brain#1009, TC-1009-01 to TC-1009-14, TC-1009-17 and
# TC-1009-33).
#
# Why. A wrong decision here either starts an older sign-in service on data a
# newer one migrated (its sign-in page then answers 500), throws away
# accounts made since an update, or holds a healthy sign-in service stopped.
# So every branch runs against a scratch tree, and each run's exit code, the
# data, the marker, the hold, the set-aside copy, the work directories, the
# record and the line on stdout and on the console sink are checked.
#
# How. The real script runs with every collaborator pointed at a scratch tree
# through RASPUTIN_IDROLLBACK_*. The slot's sign-in version comes from a
# scratch Keycloak home holding an empty file named as the dist names its
# server jar (lib/lib/main/org.keycloak.keycloak-quarkus-server-X.Y.Z.jar,
# with the -deployment jar beside it in lib/lib/deployment/, read from the
# 26.7.5 and 26.8.2 dists), and the database major from a stub printing
# `postgres --version`'s line ("postgres (PostgreSQL) 18.7"). The pre-update
# copy is made by test/lib/identity-copy.sh (TEST HARNESS, standing in for
# the api's copy_identity), and once from the producer's own bytes,
# test/fixtures/identity-copy-pax.tar (TC-1009-12). Failures are injected by
# test/lib/gate-shims.sh first on PATH, and under busybox sh through a
# function calling the shim (TEST HARNESS, as in test/store-rollback-test.sh).
# No root, no systemd: what systemd does with the step is
# test/identity-unit-functional.sh scenarios 43 to 46.
#
# Shells. Every case runs under each shell in TEST_SHELLS (default: whichever
# of sh, dash and bash are installed), under `busybox sh`, and under `busybox
# sh` with busybox's own applets ahead of PATH, tar included, so the image's
# tools are the ones exercised. REQUIRE_BUSYBOX=1 (CI sets it) makes a missing
# busybox a failure.
#
# Root. The suite refuses to run as root, with a failure and not a skip: root
# reads a mode-000 file and lists a mode-000 directory, so those cases would
# prove nothing.
#
# Run:  sh test/identity-rollback-test.sh
set -u
LC_ALL=C
export LC_ALL
# No AppleDouble members when the host tar is macOS's bsdtar.
COPYFILE_DISABLE=1
export COPYFILE_DISABLE

if [ "$(id -u)" = 0 ]; then
	echo "FAILED: this suite must not run as root, because root reads a mode-000 file and the unreadable cases would prove nothing." >&2
	exit 1
fi
if [ "${REQUIRE_BUSYBOX:-0}" = "1" ] && ! command -v busybox >/dev/null 2>&1; then
	echo "FAILED: REQUIRE_BUSYBOX=1 but busybox is not installed." >&2
	exit 1
fi

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
OVERLAY="$ROOT/board/rasputin/common/rootfs-overlay"
LIBDIR="$OVERLAY/usr/lib/rasputin"
SCRIPT="$LIBDIR/identity/rasputin-identity-rollback.sh"
FIXTURE="$ROOT/test/fixtures/identity-copy-pax.tar"
for f in "$SCRIPT" "$LIBDIR/outcome/outcome.sh" "$LIBDIR/store-swap/swap.sh" "$LIBDIR/version-gate/version.sh" \
	"$LIBDIR/store-rollback/rasputin-store-rollback.sh" "$ROOT/test/lib/gate-shims.sh" "$ROOT/test/lib/identity-copy.sh" \
	"$FIXTURE" "$FIXTURE.provenance.md" "$ROOT/package/keycloak/keycloak.mk" "$ROOT/package/rasputin-postgresql/rasputin-postgresql.mk"; do
	[ -f "$f" ] || { echo "FAILED: the file $f is missing." >&2; exit 1; }
done
# shellcheck source=test/lib/gate-shims.sh
. "$ROOT/test/lib/gate-shims.sh"
# shellcheck source=test/lib/identity-copy.sh
. "$ROOT/test/lib/identity-copy.sh"

if [ -z "${TEST_SHELLS:-}" ]; then
	TEST_SHELLS=""
	for s in sh dash bash; do
		command -v "$s" >/dev/null 2>&1 && TEST_SHELLS="$TEST_SHELLS $s"
	done
fi

TMP=$(mktemp -d)
trap 'chmod -R u+rwx "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT

if command -v sha256sum >/dev/null 2>&1; then
	sha() { sha256sum | cut -d' ' -f1; }
else
	sha() { shasum -a 256 | cut -d' ' -f1; }
fi

BUSYBOX_DIR=""
if command -v busybox >/dev/null 2>&1; then
	BUSYBOX_DIR="$TMP/busybox-applets"
	mkdir -p "$BUSYBOX_DIR"
	for applet in ls mv chmod chown cp rm cat mkdir dirname sync awk tar sed head; do
		printf '#!/bin/sh\nexec busybox %s "$@"\n' "$applet" >"$BUSYBOX_DIR/$applet"
		chmod 0755 "$BUSYBOX_DIR/$applet"
	done
	TEST_SHELLS="$TEST_SHELLS busybox_sh busybox_applets"
fi

# TEST HARNESS: the failure shims (test/lib/gate-shims.sh).
SHIMS="$TMP/shims"
gate_shims_make "$SHIMS" || { echo "FAILED: the shims could not be written." >&2; exit 1; }
REAL_TAR=$(command -v tar)

# A copy of the gate's tree whose ver_cmp always errors (TC-1009-09), and two
# with version.sh missing (TC-1009-14): the gates source their helpers from
# beside them, so a tree is how a case changes one.
BROKEN="$TMP/broken/usr/lib/rasputin"
mkdir -p "$BROKEN"
cp -R "$LIBDIR/identity" "$LIBDIR/outcome" "$LIBDIR/store-swap" "$LIBDIR/version-gate" "$BROKEN/"
printf '\n# TEST HARNESS: every comparison errors.\nver_cmp() { echo error; }\n' >>"$BROKEN/version-gate/version.sh"
NOVER="$TMP/nover/usr/lib/rasputin"
mkdir -p "$NOVER"
cp -R "$LIBDIR/identity" "$LIBDIR/outcome" "$LIBDIR/store-swap" "$LIBDIR/store-rollback" "$NOVER/"

pass=0
fail=0
SH=""

ok() {
	if [ "$2" = 0 ]; then
		pass=$((pass + 1))
	else
		fail=$((fail + 1))
		printf '  FAIL [%s] %s\n' "$SH" "$1" >&2
		[ -n "${3:-}" ] && printf '       %s\n' "$3" | head -20 >&2
	fi
	return 0
}
yes_if() { if "$@"; then echo 0; else echo 1; fi; }
TAG=rasputin-identity-rollback
# out_has PREFIX — some line of stdout starts with PREFIX, taken literally.
out_has() { printf '%s\n' "$OUT" | cut -c1-${#1} | grep -qxF -- "$1"; }
contains() { case "$2" in *"$1"*) return 0 ;; *) return 1 ;; esac; }

# tree DIR — one line per path under DIR: its type, and a regular file's
# sha256. Comparing two of these compares names, types and bytes.
tree() {
	[ -e "$1" ] || [ -L "$1" ] || { echo absent; return; }
	[ -L "$1" ] && { echo "link $(ls -l "$1" | sed 's/.* -> //')"; return; }
	[ -d "$1" ] || { echo "file $(sha <"$1")"; return; }
	(cd "$1" && find . -print | sort | while IFS= read -r f; do
		if [ -L "$f" ]; then printf 'l %s\n' "$f"
		elif [ -f "$f" ]; then printf 'f %s %s\n' "$f" "$(sha <"$f")"
		else printf 'd %s\n' "$f"; fi
	done)
}
fsum() { if [ -e "$1" ]; then sha <"$1"; else echo absent; fi; }
mode_of() { ls -ld "$1" 2>/dev/null | cut -c1-10; }

SLOT=26.8.2
NEWER=26.9.0
PREV=26.7.5
PGM=18
BOOT=4b1c2d3e-5f60-4a7b-8c9d-0e1f2a3b4c5d
WAY_OUT="Reflash this control plane with the release that took your latest backup, then restore that backup."
STAGED_OUT="Reflash the release that took this backup and restore it again, or restore a backup taken on this release."
R_RESTORED="The sign-in data had been upgraded by a newer release, so the copy taken before that update was put back. Accounts and changes made since the update are only in a set-aside copy. Until it is deleted, that copy still holds removed people and old credentials. It is deleted when the next update commits."
TRANSIENT="Sign-in starts once the cause is fixed and the sign-in service is restarted, or on the next reboot."

# mk_kc MODE — the scratch Keycloak home. ok: the server jar at SLOT, and
# the -deployment jar in lib/lib/deployment/; none: no server jar; two: a
# second server jar; noversion: a server jar whose name has no X.Y.Z.
mk_kc() {
	rm -rf "$W/kc"
	mkdir -p "$W/kc/lib/lib/main" "$W/kc/lib/lib/deployment"
	: >"$W/kc/lib/lib/deployment/org.keycloak.keycloak-quarkus-server-deployment-$SLOT.jar"
	case "$1" in
		ok) : >"$W/kc/lib/lib/main/org.keycloak.keycloak-quarkus-server-$SLOT.jar" ;;
		two) : >"$W/kc/lib/lib/main/org.keycloak.keycloak-quarkus-server-$SLOT.jar"
			: >"$W/kc/lib/lib/main/org.keycloak.keycloak-quarkus-server-$PREV.jar" ;;
		noversion) : >"$W/kc/lib/lib/main/org.keycloak.keycloak-quarkus-server-SNAPSHOT.jar" ;;
	esac
}
# mk_pg MODE — the stub database binary. ok prints the real line's shape;
# fail exits 1; garbage prints a line of another shape; beta prints a major
# with no dot after it.
mk_pg() {
	case "$1" in
		ok) printf '#!/bin/sh\necho "postgres (PostgreSQL) %s.7"\n' "$PGM" ;;
		fail) printf '#!/bin/sh\necho "postgres: cannot run" >&2\nexit 1\n' ;;
		garbage) printf '#!/bin/sh\necho "PostgreSQL %s.7"\n' "$PGM" ;;
		beta) printf '#!/bin/sh\necho "postgres (PostgreSQL) %sbeta1"\n' "$PGM" ;;
	esac >"$W/postgres"
	chmod 0755 "$W/postgres"
}

# mk_copy KCV [PGV] — the pre-update copy at $P/identity-preupdate.tar,
# TEST HARNESS through identity_copy_make: identity/data holding PG_VERSION
# PGV (default the slot's), a file, a dotfile and a nested file, then
# identity/keycloak-version KCV (none when KCV is empty).
mk_copy() {
	_cs="$W/copy-src"
	rm -rf "$_cs"
	mkdir -p "$_cs/base/1"
	printf '%s\n' "${2:-$PGM}" >"$_cs/PG_VERSION"
	printf 'COPY-relation' >"$_cs/base/1/1259"
	printf 'COPY-dot' >"$_cs/.cdot"
	printf 'COPY-auto' >"$_cs/postgresql.auto.conf"
	chmod -R go-rwx "$_cs"
	identity_copy_make "$_cs" "$1" "$P/identity-preupdate.tar" || echo "harness: identity_copy_make failed" >&2
	COPY_DATA=$(tree "$_cs")
}

# setup — a fresh scratch tree: live data at PG 18 (a file, a nested
# directory and a dotfile) at 0700, the identity directory, the slot at
# SLOT and PGM, and an empty run directory.
setup() {
	W=$(mktemp -d "$TMP/w.XXXXXX")
	P="$W/persist"
	D="$P/identity-db/data"
	R="$W/run"
	mkdir -p "$D/base/1" "$D/global" "$P/identity" "$R"
	printf '%s\n' "$PGM" >"$D/PG_VERSION"
	printf 'LIVE-relation' >"$D/base/1/1259"
	printf 'LIVE-control' >"$D/global/pg_control"
	printf 'LIVE-dot' >"$D/.b-only"
	printf '%s\n' "$BOOT" >"$W/boot_id"
	chmod -R go-rwx "$W"
	: >"$W/kmsg"
	mk_kc ok
	mk_pg ok
	MV_RULES="" SHIM_PATH="" TAR_FAIL="" RM_GLOB="" MKDIR_GLOB="" CHOWN_FAIL=0 GATE=$SCRIPT
	LIVE=$(tree "$D")
}
marker() { printf '%s\n' "$1" >"$P/identity/keycloak-version"; chmod 0600 "$P/identity/keycloak-version"; }
hold() { printf '%s\n' "$1" >"$P/identity/keycloak-version-hold"; chmod 0600 "$P/identity/keycloak-version-hold"; }
staged() {
	mkdir -p "$P/restore-pending/identity"
	: >"$P/restore-pending/identity/applied"
	[ "$1" = absent ] || printf '%s' "$1" >"$P/restore-pending/identity/keycloak-version"
}
work_left() { find "$W" -name '.rasputin-rollback-*' -print 2>/dev/null; }
ASIDE_REL=identity-rolled-back.tar

# run — the gate under $SH; stdout, stderr and status apart. Every outcome
# line's reason is kept for TC-1009-13.
run() {
	set -- "$GATE"
	case "$SH" in
		busybox_sh|busybox_applets)
			_cmd="busybox sh"
			if [ -n "$SHIM_PATH" ]; then
				_fn=$(basename "$SHIM_PATH")
				set -- -c "$_fn() { \"$SHIM_PATH/$_fn\" \"\$@\"; }; . \"\$0\"" "$GATE"
			fi
			;;
		*) _cmd=$SH ;;
	esac
	_bb=0
	_path=$PATH
	[ "$SH" = busybox_applets ] && { _path="$BUSYBOX_DIR:$PATH"; _bb=1; }
	[ -n "$SHIM_PATH" ] && _path="$SHIM_PATH:$_path"
	: >"$W/kmsg"
	: >"$W/fired"
	# shellcheck disable=SC2086 # _cmd is "busybox sh" on purpose
	env PATH="$_path" SHIM_BB="$_bb" SHIM_MV_RULES="$MV_RULES" SHIM_TAR_FAIL="$TAR_FAIL" \
		SHIM_RM_GLOB="$RM_GLOB" SHIM_MKDIR_GLOB="$MKDIR_GLOB" SHIM_CHOWN_FAIL="$CHOWN_FAIL" \
		SHIM_CHOWN_LOG="$W/chown.log" SHIM_FIRED_LOG="$W/fired" \
		RASPUTIN_IDROLLBACK_PERSIST="$P" RASPUTIN_IDROLLBACK_RUN="$R" \
		RASPUTIN_IDROLLBACK_KCHOME="$W/kc" RASPUTIN_IDROLLBACK_POSTGRES="$W/postgres" \
		RASPUTIN_IDROLLBACK_BOOTID="$W/boot_id" RASPUTIN_IDROLLBACK_KMSG="$W/kmsg" \
		$_cmd "$@" >"$W/stdout" 2>"$W/stderr"
	RC=$?
	OUT=$(cat "$W/stdout")
	printf '%s\n' "$OUT" | sed -n "s/^<\\([0-9]\\)>$TAG: outcome=\\([a-z]*\\) reason=\"\\(.*\\)\"\$/\\1 \\2 \\3/p" >>"$REASONS"
}

# outcome_is LABEL OUTCOME PRIORITY RC — the exit status, stdout's last line
# of that outcome and priority, the console holding it, and a record of
# exactly three lines at 0600.
outcome_is() {
	ok "$1: exits $4" "$(yes_if test "$RC" = "$4")" "rc=$RC $OUT $(cat "$W/stderr")"
	_oi_last=$(printf '%s\n' "$OUT" | tail -n 1)
	_oi_head="<$3>$TAG: outcome=$2 reason=\""
	ok "$1: stdout's last line is <$3>$TAG: outcome=$2 reason=\"...\"" \
		"$(yes_if eval '[ "${_oi_last#"$_oi_head"}" != "$_oi_last" ] && [ "${_oi_last%.\"}" != "$_oi_last" ]')" "$OUT"
	ok "$1: the console has stdout's last line, identical" \
		"$(yes_if test -n "$OUT" -a "$(cat "$W/kmsg")" = "$_oi_last")" "kmsg: $(cat "$W/kmsg") | stdout: $OUT"
	record_is "$1" "$2"
}
# record_is LABEL OUTCOME — the record is outcome=, boot_id= and reason=,
# exactly, at 0600.
record_is() {
	_r="$R/outcome"
	_ri_want="outcome=$2"
	ok "$1: the record is three lines: outcome=$2, boot_id=$BOOT, reason=..." \
		"$(yes_if eval '[ "$(wc -l <"$_r" | tr -d " ")" = 3 ] && [ "$(sed -n 1p "$_r")" = "$_ri_want" ] && [ "$(sed -n 2p "$_r")" = "boot_id=$BOOT" ] && sed -n 3p "$_r" | grep -q "^reason=[A-Z].*[.]\$"')" \
		"$(cat "$_r" 2>&1 | tr '\n' '|')"
	ok "$1: the record is mode 0600" "$(yes_if test "$(mode_of "$_r")" = "-rw-------")" "$(ls -l "$_r" 2>&1)"
}
reason() { printf '%s\n' "$OUT" | tail -n 1 | sed 's/^[^"]*reason="//; s/"$//'; }
one_line() { ok "$1: stdout is one line" "$(yes_if test "$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')" = 1 -a -n "$OUT")" "$OUT"; }
marker_is() {
	ok "$1: the marker holds $2 at 0600" \
		"$(yes_if test "$(cat "$P/identity/keycloak-version" 2>/dev/null)|$(mode_of "$P/identity/keycloak-version")" = "$2|-rw-------")" \
		"marker: $(cat "$P/identity/keycloak-version" 2>&1) $(ls -l "$P/identity/keycloak-version" 2>&1)"
}
no_hold() { ok "$1: the hold is gone" "$(yes_if test ! -e "$P/identity/keycloak-version-hold")"; }
data_is_live() { ok "$1: the data is unchanged, byte for byte" "$(yes_if test "$(tree "$D")" = "$LIVE")" "$(tree "$D" | tr '\n' '|')"; }
no_work() { ok "$1: no .rasputin-rollback-* is left" "$(yes_if test -z "$(work_left)")" "$(work_left)"; }
snapshot() { SNAP="$(tree "$D")|$(fsum "$P/identity/keycloak-version")|$(fsum "$P/identity/keycloak-version-hold")|$(fsum "$P/$ASIDE_REL")|$(fsum "$P/identity-preupdate.tar")"; }
# held LABEL — nothing changed: data, marker, hold, set-aside copy and copy
# as before, no work directory, no .partial.
held() {
	_now="$(tree "$D")|$(fsum "$P/identity/keycloak-version")|$(fsum "$P/identity/keycloak-version-hold")|$(fsum "$P/$ASIDE_REL")|$(fsum "$P/identity-preupdate.tar")"
	ok "$1: the data, marker, hold, set-aside copy and copy are unchanged" "$(yes_if test "$_now" = "$SNAP")" "$_now"
	no_work "$1"
	ok "$1: no .partial is left" "$(yes_if test ! -e "$P/$ASIDE_REL.partial")"
}
# bad_sentences — of the reasons on stdin, one per line, prints each that is
# not sentences starting with a capital and ending with a full stop, or not 1
# to 1024 bytes.
bad_sentences() {
	while IFS= read -r r; do
		printf '%s\n' "$r" | sed 's/\. /.\
/g' | while IFS= read -r s; do
			case "$s" in
				[A-Z]*.) ;;
				*) printf '%s\n' "$r"; break ;;
			esac
		done
		_n=$(printf '%s' "$r" | wc -c | tr -d ' ')
		{ [ "$_n" -ge 1 ] && [ "$_n" -le 1024 ]; } || printf '%s bytes: %s\n' "$_n" "$r"
	done
}
fired() { ok "$1: the injected failure fired" "$(yes_if test -s "$W/fired")" "$(cat "$W/stderr")"; }
# restore_setup — row 7's setup: data newer than the slot, a copy at the
# slot's versions.
restore_setup() { setup; marker "$NEWER"; mk_copy "$SLOT"; }

cases() {
	REASONS="$TMP/reasons.$SH"
	: >"$REASONS"

	# TC-1009-01 and TC-1009-33: row 7, restored.
	restore_setup
	COPY_SUM=$(fsum "$P/identity-preupdate.tar")
	want_owner=$(ls -ldn "$D" | awk '{ print $3 ":" $4 }')
	SHIM_PATH="$SHIMS/chown"; : >"$W/chown.log"
	run; SHIM_PATH=""
	l="TC-1009-01 newer data and a copy at $SLOT"
	outcome_is "$l" restored 4 0
	one_line "$l"
	ok "$l: the data is exactly the copy's identity/data, byte for byte" "$(yes_if test "$(tree "$D")" = "$COPY_DATA")" \
		"live: $(tree "$D" | tr '\n' '|') copy: $(printf '%s' "$COPY_DATA" | tr '\n' '|')"
	ok "$l: the data directory is still 0700" "$(yes_if test "$(mode_of "$D")" = drwx------)" "$(ls -ld "$D")"
	mkdir "$W/aside-x"; "$REAL_TAR" -xf "$P/$ASIDE_REL" -C "$W/aside-x" 2>/dev/null
	ok "$l: the set-aside copy holds the previous data, byte for byte" "$(yes_if test "$(tree "$W/aside-x")" = "$LIVE")" "$(tree "$W/aside-x" | tr '\n' '|')"
	ok "$l: the set-aside copy is mode 0600" "$(yes_if test "$(mode_of "$P/$ASIDE_REL")" = "-rw-------")"
	marker_is "$l" "$SLOT"
	no_work "$l"
	ok "$l: the copy itself is unchanged" "$(yes_if test "$(fsum "$P/identity-preupdate.tar")" = "$COPY_SUM")"
	ok "$l: exactly one chown, -R $want_owner of the unpacked copy" \
		"$(yes_if test "$(cat "$W/chown.log")" = "-R $want_owner $D/.rasputin-rollback-new")" "$(cat "$W/chown.log")"
	ok "TC-1009-33 the record's reason is exactly the restored text" \
		"$(yes_if test "$(sed -n 3p "$R/outcome")" = "reason=$R_RESTORED")" "$(sed -n 3p "$R/outcome")"
	ok "TC-1009-33 the line's reason is exactly the restored text" \
		"$(yes_if test "$OUT" = "<4>$TAG: outcome=restored reason=\"$R_RESTORED\"")" "$OUT"

	# TC-1009-02: row 7 with no usable copy.
	for how in absent unreadable nottar nover prev pg17; do
		setup; marker "$NEWER"
		case "$how" in
			absent) why="the copy does not exist" ;;
			unreadable) mk_copy "$SLOT"; why="the copy cannot be read" ;;
			nottar) printf 'this is not an archive\n' >"$P/identity-preupdate.tar"; why="the copy is not a readable archive" ;;
			nover) mk_copy ""; why="the copy has no sign-in version" ;;
			prev) mk_copy "$PREV"; why="the copy is for sign-in version $PREV" ;;
			pg17) mk_copy "$SLOT" 17; why="the copy is for database version 17" ;;
		esac
		snapshot
		[ "$how" = unreadable ] && chmod 000 "$P/identity-preupdate.tar"
		run
		[ "$how" = unreadable ] && chmod 0600 "$P/identity-preupdate.tar"
		l="TC-1009-02 a copy that is $how"
		outcome_is "$l" refused 2 1
		one_line "$l"
		held "$l"
		ok "$l: no set-aside copy exists" "$(yes_if test ! -e "$P/$ASIDE_REL")"
		ok "$l: the reason names both versions, which test failed ($why) and the way out" \
			"$(yes_if test "$(reason)" = "The sign-in data was last used by a newer sign-in version ($NEWER) than this release's ($SLOT), and there is no usable copy from before that update ($why), so sign-in was not started and its data was left untouched. $WAY_OUT")" "$OUT"
	done

	# TC-1009-03: row 5, the database major.
	for m in "$SLOT" "$NEWER"; do
		setup; marker "$m"; printf '17\n' >"$D/PG_VERSION"; mk_copy "$SLOT"; LIVE=$(tree "$D"); snapshot; run
		l="TC-1009-03 data at database version 17, marker $m, a matching copy"
		outcome_is "$l" refused 2 1
		held "$l"
		ok "$l: the copy was not used: no set-aside copy" "$(yes_if test ! -e "$P/$ASIDE_REL")"
		ok "$l: the reason names both majors and the way out" \
			"$(yes_if test "$(reason)" = "The sign-in data was written by database version 17, not this release's $PGM, so sign-in was not started and its data was left untouched. $WAY_OUT")" "$OUT"
	done
	for how in unreadable garbage; do
		setup; marker "$SLOT"
		[ "$how" = garbage ] && printf 'eighteen\n' >"$D/PG_VERSION"
		LIVE=$(tree "$D"); snapshot
		[ "$how" = unreadable ] && chmod 000 "$D/PG_VERSION"
		run
		chmod 0600 "$D/PG_VERSION"
		l="TC-1009-03 a PG_VERSION that is $how"
		outcome_is "$l" failed 3 1
		held "$l"
	done

	# TC-1009-04: row 1, the slot's versions unreadable.
	for v in kc:none kc:two kc:noversion pg:fail pg:garbage pg:beta; do
		setup; marker "$PREV"; hold "$NEWER"; mk_copy "$SLOT"
		case "$v" in kc:*) mk_kc "${v#kc:}" ;; pg:*) mk_pg "${v#pg:}" ;; esac
		snapshot; run
		l="TC-1009-04 a slot whose ${v%%:*} is ${v#*:}"
		outcome_is "$l" failed 3 1
		held "$l"
	done

	# TC-1009-05: the data path.
	for how in symlink file; do
		setup; marker "$NEWER"; mk_copy "$SLOT"; mkdir -p "$W/elsewhere"; printf 'x' >"$W/elsewhere/f"
		rm -rf "$D"
		case "$how" in symlink) ln -s "$W/elsewhere" "$D" ;; file) printf 'x' >"$D" ;; esac
		LIVE=$(tree "$D"); ELSE=$(tree "$W/elsewhere"); snapshot; run
		l="TC-1009-05 a data path that is a $how"
		outcome_is "$l" failed 3 1
		held "$l"
		ok "$l: the link's target is unchanged" "$(yes_if test "$(tree "$W/elsewhere")" = "$ELSE")"
	done
	for how in absent empty; do
		setup; hold "$NEWER"
		case "$how" in absent) rm -rf "$D" ;; empty) rm -rf "${D:?}"/* "$D"/.[!.]* ;; esac
		run
		l="TC-1009-05 a data path that is $how, with a hold"
		outcome_is "$l" current 6 0
		marker_is "$l" "$SLOT"
		no_hold "$l"
		ok "$l: the reason says the data is empty" \
			"$(yes_if test "$(reason)" = "The sign-in data is empty, so sign-in sets itself up at version $SLOT.")" "$OUT"
	done

	# TC-1009-06: an interrupted swap, and leftovers of a completed one.
	setup; marker "$NEWER"; mk_copy "$SLOT"
	mkdir "$D/.rasputin-rollback-old"; printf 'old' >"$D/.rasputin-rollback-old/x"
	mkdir "$D/.rasputin-rollback-new"; printf 'new' >"$D/.rasputin-rollback-new/y"
	LIVE=$(tree "$D"); snapshot; run
	l="TC-1009-06 a leftover -old with a newer marker"
	outcome_is "$l" failed 3 1
	ok "$l: the data, -old and -new included, the marker, hold, set-aside copy and copy are unchanged" \
		"$(yes_if test "$(tree "$D")|$(fsum "$P/identity/keycloak-version")|$(fsum "$P/identity/keycloak-version-hold")|$(fsum "$P/$ASIDE_REL")|$(fsum "$P/identity-preupdate.tar")" = "$SNAP")"
	ok "$l: the reason says it was interrupted and gives the way out" \
		"$(yes_if test "$(reason)" = "An earlier put-back of the sign-in data was interrupted, so nothing was changed and sign-in was not started. $WAY_OUT")" "$OUT"
	for m in "$SLOT" "$PREV"; do
		setup; marker "$m"
		mkdir "$D/.rasputin-rollback-old" "$D/.rasputin-rollback-new"; printf 'x' >"$D/.rasputin-rollback-old/x"
		run
		l="TC-1009-06 a leftover -old and -new with the marker at $m"
		outcome_is "$l" current 6 0
		no_work "$l"
		data_is_live "$l"
		marker_is "$l" "$SLOT"
	done
	setup; marker "$SLOT"; mkdir "$D/.rasputin-rollback-new"; printf 'stale' >"$D/.rasputin-rollback-new/s"; run
	l="TC-1009-06 a leftover -new alone"
	outcome_is "$l" current 6 0
	no_work "$l"
	data_is_live "$l"
	for wd in new old; do
		setup; marker "$SLOT"; mkdir "$D/.rasputin-rollback-$wd"
		SHIM_PATH="$SHIMS/rm"; RM_GLOB="*.rasputin-rollback-$wd"; run; SHIM_PATH=""; RM_GLOB=""
		l="TC-1009-06 a leftover -$wd that cannot be removed"
		fired "$l"
		outcome_is "$l" failed 3 1
		ok "$l: -$wd is still there" "$(yes_if test -d "$D/.rasputin-rollback-$wd")"
	done

	# TC-1009-07: row 3, a staged restore just applied.
	setup; marker "$SLOT"; hold "$NEWER"; staged "$SLOT"; run
	l="TC-1009-07 a staged backup at the slot's versions, with a hold"
	outcome_is "$l" current 6 0
	marker_is "$l" "$SLOT"
	no_hold "$l"
	data_is_live "$l"
	for sv in "$NEWER" "$PREV"; do
		setup; marker "$SLOT"; mk_copy "$SLOT"; staged "$sv"; run
		l="TC-1009-07 a staged backup at sign-in version $sv"
		outcome_is "$l" refused 2 1
		marker_is "$l" "$sv"
		ok "$l: the hold holds $sv at 0600" \
			"$(yes_if test "$(cat "$P/identity/keycloak-version-hold" 2>/dev/null)|$(mode_of "$P/identity/keycloak-version-hold")" = "$sv|-rw-------")"
		data_is_live "$l"
		ok "$l: the copy was not used: no set-aside copy" "$(yes_if test ! -e "$P/$ASIDE_REL")"
		ok "$l: the staged reason names both versions and the way out" \
			"$(yes_if test "$(reason)" = "The restored backup's sign-in data was written by sign-in version $sv, not this release's $SLOT, so sign-in was not started and the restored data was left untouched. $STAGED_OUT")" "$OUT"
	done
	# ... and the newer refusal persists once restore-pending/ is gone (row 6,
	# newer with the hold), with a matching copy left unused.
	rm -rf "$P/restore-pending"; mk_copy "$SLOT"; marker "$NEWER"; hold "$NEWER"; run
	l="TC-1009-07 then TC-1009-09 the staged hold after restore-pending/ is removed"
	outcome_is "$l" refused 2 1
	data_is_live "$l"
	ok "$l: the copy was not used: no set-aside copy" "$(yes_if test ! -e "$P/$ASIDE_REL")"
	ok "$l: it is the staged reason again" "$(yes_if contains "$STAGED_OUT" "$OUT")" "$OUT"
	setup; marker "$SLOT"; printf '17\n' >"$D/PG_VERSION"; LIVE=$(tree "$D"); staged "$SLOT"; run
	l="TC-1009-07 a staged backup at database version 17"
	outcome_is "$l" refused 2 1
	marker_is "$l" "$SLOT"
	ok "$l: the hold holds $SLOT" "$(yes_if test "$(cat "$P/identity/keycloak-version-hold" 2>/dev/null)" = "$SLOT")"
	data_is_live "$l"
	ok "$l: the staged reason names both majors and the way out" \
		"$(yes_if test "$(reason)" = "The restored backup's sign-in data was written by database version 17, not this release's $PGM, so sign-in was not started and the restored data was left untouched. $STAGED_OUT")" "$OUT"
	for how in absent unreadable unparseable; do
		setup; marker "$SLOT"
		case "$how" in
			absent) staged absent ;;
			unreadable) staged "$SLOT" ;;
			unparseable) staged "v$SLOT" ;;
		esac
		snapshot
		[ "$how" = unreadable ] && chmod 000 "$P/restore-pending/identity/keycloak-version"
		run
		chmod 0600 "$P/restore-pending/identity/keycloak-version" 2>/dev/null
		l="TC-1009-07 a staged keycloak-version that is $how"
		outcome_is "$l" failed 3 1
		held "$l"
	done

	# TC-1009-08: row 4, adoption.
	setup; run
	l="TC-1009-08 data and no marker"
	outcome_is "$l" current 6 0
	marker_is "$l" "$SLOT"
	data_is_live "$l"
	setup; marker "$NEWER"; mk_copy "$SLOT"; snapshot; chmod 000 "$P/identity/keycloak-version"; run
	chmod 0600 "$P/identity/keycloak-version"
	l="TC-1009-08 a marker that cannot be read"
	outcome_is "$l" failed 3 1
	held "$l"

	# TC-1009-09: row 6.
	setup; marker "$SLOT"; hold "$NEWER"
	find "$D" "$P/identity/keycloak-version" -exec touch -t 202001010000 {} +
	touch -t 202101010000 "$W/ref"
	run
	l="TC-1009-09 equal versions, with a hold"
	outcome_is "$l" current 6 0
	data_is_live "$l"
	no_hold "$l"
	ok "$l: no data file and not the marker has a newer mtime" \
		"$(yes_if test -z "$(find "$D" "$P/identity/keycloak-version" -newer "$W/ref")")" "$(find "$D" "$P/identity/keycloak-version" -newer "$W/ref")"
	setup; marker "$PREV"; hold "$PREV"; run
	l="TC-1009-09 an older marker, $PREV"
	outcome_is "$l" current 6 0
	marker_is "$l" "$SLOT"
	no_hold "$l"
	data_is_live "$l"
	for m in "v$SLOT" "" 26.8 26.8.2.1 1234567890.0.0 26.8.x "26.8.2
26.8.2" -26.8.2; do
		setup; marker "$m"; mk_copy "$SLOT"; snapshot; run
		l="TC-1009-09 a marker of '$(printf '%s' "$m" | tr '\n' '|')'"
		outcome_is "$l" failed 3 1
		held "$l"
	done
	setup; marker "$NEWER"; mk_copy "$SLOT"; snapshot; GATE="$BROKEN/identity/rasputin-identity-rollback.sh"; run
	l="TC-1009-09 a version compare that errors"
	outcome_is "$l" failed 3 1
	held "$l"

	# TC-1009-10: each restore step fails.
	for step in create mkdir-new extract chown mkdir-old A B commit; do
		restore_setup
		case "$step" in
			create) SHIM_PATH="$SHIMS/tar"; TAR_FAIL=create ;;
			extract) SHIM_PATH="$SHIMS/tar"; TAR_FAIL=extract ;;
			mkdir-new) SHIM_PATH="$SHIMS/mkdir"; MKDIR_GLOB="*.rasputin-rollback-new" ;;
			mkdir-old) SHIM_PATH="$SHIMS/mkdir"; MKDIR_GLOB="*.rasputin-rollback-old" ;;
			chown) SHIM_PATH="$SHIMS/chown"; CHOWN_FAIL=1 ;;
			A) SHIM_PATH="$SHIMS/mv"; MV_RULES="$W/mv.rules"; printf '%s %s 2\n' "$D/*" "$D/.rasputin-rollback-old/" >"$MV_RULES" ;;
			B) SHIM_PATH="$SHIMS/mv"; MV_RULES="$W/mv.rules"; printf '%s %s 2\n' "$D/.rasputin-rollback-new/identity/data/*" "$D/" >"$MV_RULES" ;;
			commit) SHIM_PATH="$SHIMS/mv"; MV_RULES="$W/mv.rules"; printf '%s %s 1\n' "$P/identity/.keycloak-version.new" "$P/identity/keycloak-version" >"$MV_RULES" ;;
		esac
		run
		l="TC-1009-10 the restore fails at $step"
		fired "$l"
		outcome_is "$l" failed 3 1
		data_is_live "$l"
		marker_is "$l" "$NEWER"
		no_work "$l"
		ok "$l: no .partial and no marker temp file is left" \
			"$(yes_if test ! -e "$P/$ASIDE_REL.partial" -a ! -e "$P/identity/.keycloak-version.new")"
	done
	# ... the rollback fails too: <2>, the work directories left, and the
	# next start refuses it as interrupted.
	restore_setup
	SHIM_PATH="$SHIMS/mv"; MV_RULES="$W/mv.rules"
	printf '%s %s 2\n%s %s 1\n' "$D/.rasputin-rollback-new/identity/data/*" "$D/" "$D/*" "$D/.rasputin-rollback-new/identity/data/" >"$MV_RULES"
	run; SHIM_PATH=""; MV_RULES=""
	l="TC-1009-10 a phase B rename fails and so does its rollback"
	fired "$l"
	outcome_is "$l" failed 2 1
	marker_is "$l" "$NEWER"
	ok "$l: the work directories are left" "$(yes_if test -d "$D/.rasputin-rollback-old" -a -d "$D/.rasputin-rollback-new")"
	ok "$l: the <2> reason gives the way out" "$(yes_if contains "putting the newer sign-in data back failed too, so sign-in was not started and its data is not usable. $WAY_OUT" "$OUT")" "$OUT"
	run
	ok "$l, then a run with the real mv: failed as interrupted" \
		"$(yes_if eval '[ "$RC" = 1 ] && out_has "<3>$TAG: outcome=failed reason=\"An earlier put-back of the sign-in data was interrupted"')" "$OUT"
	# ... only the cleanup after the commit fails: restored, one extra <4>.
	restore_setup
	SHIM_PATH="$SHIMS/rm"; RM_GLOB="*.rasputin-rollback-old"; run; SHIM_PATH=""; RM_GLOB=""
	l="TC-1009-10 the cleanup after the commit fails"
	fired "$l"
	outcome_is "$l" restored 4 0
	ok "$l: stdout is two <4> lines, the cleanup's first" \
		"$(yes_if eval '[ "$(printf "%s\n" "$OUT" | wc -l | tr -d " ")" = 2 ] && [ "$(printf "%s\n" "$OUT" | grep -c "^<4>$TAG: ")" = 2 ] && out_has "<4>$TAG: The work directories of a completed put-back"')" "$OUT"
	marker_is "$l" "$SLOT"
	run
	ok "$l, then a run with the real rm: current, exit 0, no work directory" \
		"$(yes_if eval '[ "$RC" = 0 ] && out_has "<6>$TAG: outcome=current " && [ -z "$(work_left)" ]')" "$OUT"
	ok "$l, then a run with the real rm: the data is the copy's" "$(yes_if test "$(tree "$D")" = "$COPY_DATA")"

	# TC-1009-11: the record's rule.
	for prior in restored refused failed current none; do
		setup; marker "$SLOT"
		[ "$prior" = none ] || { printf 'outcome=%s\nboot_id=%s\nreason=Earlier.\n' "$prior" "$BOOT" >"$R/outcome"; chmod 0600 "$R/outcome"; }
		before=$(fsum "$R/outcome"); run
		l="TC-1009-11 a $prior record, then a current run"
		ok "$l: exits 0 with a <6> current line" "$(yes_if eval '[ "$RC" = 0 ] && out_has "<6>$TAG: outcome=current "')" "$OUT"
		case "$prior" in
			restored | current)
				ok "$l: the record is byte-identical" "$(yes_if test "$(fsum "$R/outcome")" = "$before")" ;;
			*)
				record_is "$l" current
				ok "$l: the record's reason is this run's" "$(yes_if test "$(sed -n 3p "$R/outcome")" = "reason=$(reason)")" "$(cat "$R/outcome")" ;;
		esac
	done
	setup; marker "$NEWER"
	printf 'outcome=restored\nboot_id=%s\nreason=Earlier.\n' "$BOOT" >"$R/outcome"; run
	record_is "TC-1009-11 a restored record, then a refusal" refused
	mk_pg fail; run
	record_is "TC-1009-11 a refused record, then a failure" failed
	restore_setup; printf 'outcome=failed\nboot_id=%s\nreason=Earlier.\n' "$BOOT" >"$R/outcome"; run
	record_is "TC-1009-11 a failed record, then a restore" restored
	setup; chmod 000 "$W/boot_id"; run
	l="TC-1009-11 an unreadable boot id"
	ok "$l: the record's boot_id is -" "$(yes_if test "$(sed -n 2p "$R/outcome")" = "boot_id=-")" "$(cat "$R/outcome")"
	setup; rm -rf "$R"; run
	outcome_is "TC-1009-11 no run directory" current 6 0
	for m in "$SLOT:current:6:0" "$NEWER:refused:2:1"; do
		setup; marker "${m%%:*}"; rm -rf "$R"; printf 'not a directory' >"$R"; run
		_o=${m#*:}; _p=${_o#*:}; _rc=${_p#*:}; _o=${_o%%:*}; _p=${_p%%:*}
		l="TC-1009-11 a record that cannot be written, outcome $_o"
		ok "$l: exits $_rc" "$(yes_if test "$RC" = "$_rc")" "rc=$RC $OUT"
		ok "$l: a <3> line says only the journal line carries it, then the <$_p> outcome line" \
			"$(yes_if eval 'out_has "<3>$TAG: The outcome record $R/outcome could not be written" && [ "$(printf "%s\n" "$OUT" | tail -n 1 | cut -c1-$((${#TAG} + 13 + ${#_o})))" = "<$_p>$TAG: outcome=$_o" ]')" "$OUT"
	done

	# TC-1009-12: the producer's own copy, from test/fixtures.
	setup; marker "$NEWER"; cp "$FIXTURE" "$P/identity-preupdate.tar"; chmod 0600 "$P/identity-preupdate.tar"; run
	l="TC-1009-12 the producer's PAX copy"
	outcome_is "$l" restored 4 0
	marker_is "$l" "$SLOT"
	no_work "$l"
	# The fixture's identity/data members as "name type mode" lines, and the same
	# for the restored tree; with the mode bits too on the busybox applets row.
	# This suite is never root, and a tar that is not root (busybox's and the
	# host's alike) applies the gate's umask 077 to what it extracts, so the
	# fixture's group and other bits are cleared in what is wanted here. As
	# root, the gate's case on a node, busybox tar keeps them (measured with
	# busybox 1.36.1: postgresql.auto.conf 0640 as root, 0600 as a user).
	_want=$("$REAL_TAR" -tvf "$FIXTURE" | awk '{ n = $NF; sub(/\/$/, "", n); if (n ~ /^identity\/data\//) { sub(/^identity\/data\//, "", n); m = substr($1, 1, 4) "------"; print n " " substr($1, 1, 1) " " m } }' | sort)
	_got=$(cd "$D" && find . -mindepth 1 -print | sed 's|^\./||' | sort | while IFS= read -r f; do m=$(ls -ld "$f" | cut -c1-10); printf '%s %s %s\n' "$f" "$(printf '%s' "$m" | cut -c1)" "$m"; done)
	if [ "$SH" = busybox_applets ]; then
		ok "$l: every member came across by name, type and owner mode bits, and nothing else" "$(yes_if test "$_got" = "$_want")" \
			"got: $(printf '%s' "$_got" | tr '\n' ' ') want: $(printf '%s' "$_want" | tr '\n' ' ')"
	else
		ok "$l: every member came across by name and type, and nothing else" \
			"$(yes_if test "$(printf '%s\n' "$_got" | cut -d' ' -f1,2)" = "$(printf '%s\n' "$_want" | cut -d' ' -f1,2)")" \
			"got: $(printf '%s' "$_got" | tr '\n' ' ') want: $(printf '%s' "$_want" | tr '\n' ' ')"
	fi
	ok "$l: pg_tblspc is an empty directory" "$(yes_if eval '[ -d "$D/pg_tblspc" ] && [ -z "$(ls -A "$D/pg_tblspc")" ]')"
	ok "$l: no PaxHeaders entry anywhere in the data" "$(yes_if test -z "$(find "$D" -name '*PaxHeader*')")" "$(find "$D" -name '*PaxHeader*')"

	# TC-1009-14: with version.sh missing, neither gate starts its service.
	for g in identity/rasputin-identity-rollback.sh store-rollback/rasputin-store-rollback.sh; do
		setup; GATE="$NOVER/$g"
		printf '#!/bin/sh\necho "OpenBao v2.7.2 (x)"\n' >"$W/bao"; chmod 0755 "$W/bao"
		mkdir -p "$P/openbao"; printf 'x' >"$P/openbao/f"
		run
		_rc=$RC
		if [ "$g" != "${g#store}" ]; then
			# The store gate reads its own collaborators.
			case "$SH" in busybox_*) _c="busybox sh" ;; *) _c=$SH ;; esac
			# shellcheck disable=SC2086 # _c is "busybox sh" on purpose
			env RASPUTIN_STOREROLLBACK_PERSIST="$P" RASPUTIN_STOREROLLBACK_RUN="$R" RASPUTIN_STOREROLLBACK_BAO="$W/bao" \
				RASPUTIN_STOREROLLBACK_BOOTID="$W/boot_id" RASPUTIN_STOREROLLBACK_KMSG="$W/kmsg" \
				$_c "$GATE" >"$W/stdout" 2>"$W/stderr"
			_rc=$?
		fi
		ok "TC-1009-14 ${g%%/*}'s gate with version.sh missing exits non-zero" "$(yes_if test "$_rc" != 0)" "rc=$_rc $(cat "$W/stdout" "$W/stderr")"
	done

	# TC-1009-13: every reason this shell's runs emitted.
	l="TC-1009-13 the reasons"
	ok "$l: reasons were collected" "$(yes_if test -s "$REASONS")"
	_bad=$(cut -d' ' -f3- "$REASONS" | grep -inwE 'keycloak|postgresql|postgres|tar' ; cut -d' ' -f3- "$REASONS" | grep -n '/')
	ok "$l: none names an engine, a tool or a path" "$(yes_if test -z "$_bad")" "$_bad"
	_bad=$(cut -d' ' -f3- "$REASONS" | bad_sentences)
	ok "$l: each is sentences starting with a capital and ending with a full stop, 1 to 1024 bytes" "$(yes_if test -z "$_bad")" "$_bad"
	ok "$l: none holds a control character" "$(yes_if test -z "$(cut -d' ' -f3- "$REASONS" | tr -d '\n' | tr -d '[:print:]')")"
	_bad=$(grep -i 'update.*again' "$REASONS")
	ok "$l: none says to update again" "$(yes_if test -z "$_bad")" "$_bad"
	_bad=$(grep '^3 failed ' "$REASONS" | grep -v 'so nothing was changed and sign-in was not started\.')
	ok "$l: every <3> failed reason says nothing was changed" "$(yes_if test -z "$_bad")" "$_bad"
	_bad=$(grep '^3 failed ' "$REASONS" | grep -v 'interrupted' | grep -vF "$TRANSIENT")
	ok "$l: every <3> failed reason but the interrupted swap's says sign-in starts once the cause is fixed and it is restarted, or on the next reboot" \
		"$(yes_if test -z "$_bad")" "$_bad"
	_bad=$(grep '^2 refused The sign-in data' "$REASONS" | grep -vF "$WAY_OUT")
	ok "$l: the no-usable-copy and database-major refusals end with the reflash way out" "$(yes_if test -z "$_bad")" "$_bad"
	ok "$l: the restored reason ends 'It is deleted when the next update commits.'" \
		"$(yes_if eval '[ -z "$(grep "^4 restored " "$REASONS" | grep -v "It is deleted when the next update commits\.\$")" ] && grep -q "^4 restored " "$REASONS"')"
}

echo "identity-rollback tests, shells:$TEST_SHELLS"
for SH in $TEST_SHELLS; do
	cases
done

# --- static -------------------------------------------------------------------
SH=static
ok "the script is executable in the overlay" "$(yes_if test -x "$SCRIPT")"
ok "no uid literal in the script; the owner is read" \
	"$(yes_if test -z "$(grep -nE '(^|[^0-9])99[0-9]([^0-9]|$)|[0-9]+:[0-9]+' "$SCRIPT")")" "$(grep -nE '99[0-9]|[0-9]+:[0-9]+' "$SCRIPT")"
for d in 'PERSIST="${RASPUTIN_IDROLLBACK_PERSIST:-/var/lib/rasputin}"' \
	'RUN="${RASPUTIN_IDROLLBACK_RUN:-/run/rasputin-identity-rollback}"' \
	'KCHOME="${RASPUTIN_IDROLLBACK_KCHOME:-/usr/lib/keycloak}"' \
	'POSTGRES="${RASPUTIN_IDROLLBACK_POSTGRES:-/usr/bin/postgres}"' \
	'BOOTID_SRC="${RASPUTIN_IDROLLBACK_BOOTID:-/proc/sys/kernel/random/boot_id}"' \
	'OUTCOME_KMSG="${RASPUTIN_IDROLLBACK_KMSG:-/dev/kmsg}"' \
	'DATA="$PERSIST/identity-db/data"' 'MARKER="$PERSIST/identity/keycloak-version"' \
	'HOLD="$PERSIST/identity/keycloak-version-hold"' 'COPY="$PERSIST/identity-preupdate.tar"' \
	'ASIDE="$PERSIST/identity-rolled-back.tar"' 'STAGED="$PERSIST/restore-pending/identity"'; do
	ok "the script's production default: $d" "$(yes_if grep -qxF -- "$d" "$SCRIPT")"
done
# TC-1009-14: the helpers are version.sh's, defined nowhere else.
for fn in valid_version part_cmp ver_cmp write_version; do
	ok "TC-1009-14 $fn is defined once, in version.sh" \
		"$(yes_if test "$(grep -rlE "^$fn\(\)" "$LIBDIR" | tr '\n' ' ')" = "$LIBDIR/version-gate/version.sh ")" "$(grep -rlE "^$fn\(\)" "$LIBDIR")"
done
# TC-1009-17: the release-ordering notes (F-1009-02, F-1009-09).
KCMK="$ROOT/package/keycloak/keycloak.mk"
PGMK="$ROOT/package/rasputin-postgresql/rasputin-postgresql.mk"
para() { awk -v k="$2" 'index($0, k) { on = 1 } on && /^#[[:space:]]*$/ { exit } on' "$1" | tr '\n' ' ' | tr -s '# ' ' '; }
KCP=$(para "$KCMK" "Release ordering (geekdojo/geekdojo-brain#1009)")
ok "TC-1009-17 keycloak.mk's HOW TO BUMP THE PIN holds the #1009 release-ordering paragraph" \
	"$(yes_if test -n "$KCP" -a "$(awk '/HOW TO BUMP THE PIN/ { h = NR } /Release ordering \(geekdojo\/geekdojo-brain#1009\)/ { r = NR } END { print (h && r > h) }' "$KCMK")" = 1)" "$KCP"
ok "TC-1009-17 it says the first release carrying the identity version gate keeps KEYCLOAK_VERSION unchanged" \
	"$(yes_if eval 'contains "first release that carries the identity version gate" "$KCP" && contains "keeps KEYCLOAK_VERSION unchanged" "$KCP"')" "$KCP"
PGP=$(para "$PGMK" "Release ordering (geekdojo/geekdojo-brain#1009)")
ok "TC-1009-17 rasputin-postgresql.mk's #1009 note names the major as the gated version" \
	"$(yes_if eval 'contains "RASPUTIN_POSTGRESQL_MAJOR" "$PGP"')" "$PGP"
ok "TC-1009-17 it adds no rule against a minor bump" \
	"$(yes_if eval '! printf "%s" "$PGP" | grep -qiE "keeps? RASPUTIN_POSTGRESQL_VERSION unchanged|RASPUTIN_POSTGRESQL_VERSION (must|stays)"')" "$PGP"
# The fixture's provenance (TC-1009-12).
ok "TC-1009-12 the fixture's provenance names the control-plane commit, the command and the fixture's sha256" \
	"$(yes_if eval 'grep -q "c644294d" "$FIXTURE.provenance.md" && grep -q "TestGenerateIdentityPAXFixture" "$FIXTURE.provenance.md" && grep -qF "$(sha <"$FIXTURE")  identity-copy-pax.tar" "$FIXTURE.provenance.md"')"
_tv=$("$REAL_TAR" -tvf "$FIXTURE")
ok "TC-1009-12 the fixture has the empty pg_tblspc directory member and keycloak-version last" \
	"$(yes_if eval 'printf "%s\n" "$_tv" | grep -qE "^d.* identity/data/pg_tblspc/?\$" && [ "$("$REAL_TAR" -tf "$FIXTURE" | tail -n 1)" = identity/keycloak-version ]')" "$_tv"

# --- the harness refuses root and a missing busybox ---------------------------
SH=harness
SH_BIN=$(command -v sh)
for row in root:0 nobusybox:1000; do
	name=${row%%:*} uid=${row#*:}
	stub="$TMP/stub-$name"
	mkdir -p "$stub"
	printf '#!%s\necho %s\n' "$SH_BIN" "$uid" >"$stub/id"
	chmod 0755 "$stub/id"
	out=$(PATH="$stub" REQUIRE_BUSYBOX=1 "$SH_BIN" "$0" 2>&1); rc=$?
	ok "$name: the suite exits non-zero" "$(yes_if test "$rc" != 0)" "rc=$rc"
	ok "$name: it says why in a sentence starting FAILED:" "$(yes_if eval 'printf "%s" "$out" | grep -q "^FAILED: .*\.$"')" "$out"
done
case "$TEST_SHELLS" in
	*busybox_applets*) ok "the busybox applets row ran" 0 ;;
	*) [ "${REQUIRE_BUSYBOX:-0}" = 1 ] && ok "the busybox applets row ran" 1 ;;
esac

echo "identity-rollback tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
