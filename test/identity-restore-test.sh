#!/bin/sh
#
# Tests for identity-restore.sh, the step keycloak-db.service runs first in
# each start to apply a staged identity restore
# (geekdojo/geekdojo-brain#1007, TC-1007-01 to TC-1007-13).
#
# Why. A wrong decision here either starts the sign-in service on the data
# the restore was meant to replace while recording it as restored, leaves a
# mix of old and new entries, or deletes the live data for a staged tree that
# is not a database. So every branch runs against a scratch tree, and each
# run's exit code, the live data, the work directories, the evidence
# (.swapping), the marker (applied), the staged tree and the line on stdout
# and on the console sink are checked.
#
# How. The real script runs with its collaborators pointed at a scratch tree
# through RASPUTIN_IDRESTORE_*. The staged restore is written here (TEST
# HARNESS, standing in for the api's staging, #1006). Failures are injected by
# test/lib/gate-shims.sh first on PATH, and under busybox sh through a
# function calling the shim (TEST HARNESS, as in test/identity-rollback-test.sh);
# a failed copy by a staged file at mode 000, and a failed write of the
# evidence by the staged directory at mode 0500. The interrupted states are
# built by hand. No root, no systemd: what systemd and PostgreSQL do with the
# step is test/identity-unit-functional.sh scenarios 47 and 48.
#
# Shells. Every case runs under each shell in TEST_SHELLS (default: whichever
# of sh, dash and bash are installed), under `busybox sh`, and under `busybox
# sh` with busybox's own applets ahead of PATH, so the image's tools are the
# ones exercised. REQUIRE_BUSYBOX=1 (CI sets it) makes a missing busybox a
# failure.
#
# Root. The suite refuses to run as root, with a failure and not a skip: root
# reads a mode-000 file and writes a mode-0500 directory, so those cases would
# prove nothing.
#
# Run:  sh test/identity-restore-test.sh
set -u
LC_ALL=C
export LC_ALL

if [ "$(id -u)" = 0 ]; then
	echo "FAILED: this suite must not run as root, because root reads a mode-000 file and the failure cases would prove nothing." >&2
	exit 1
fi
if [ "${REQUIRE_BUSYBOX:-0}" = "1" ] && ! command -v busybox >/dev/null 2>&1; then
	echo "FAILED: REQUIRE_BUSYBOX=1 but busybox is not installed." >&2
	exit 1
fi

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
OVERLAY="$ROOT/board/rasputin/common/rootfs-overlay"
LIBDIR="$OVERLAY/usr/lib/rasputin"
SCRIPT="$LIBDIR/identity/identity-restore.sh"
for f in "$SCRIPT" "$LIBDIR/outcome/outcome.sh" "$LIBDIR/store-swap/swap.sh" "$ROOT/test/lib/gate-shims.sh"; do
	[ -f "$f" ] || { echo "FAILED: the file $f is missing." >&2; exit 1; }
done
# shellcheck source=test/lib/gate-shims.sh
. "$ROOT/test/lib/gate-shims.sh"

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
	for applet in ls mv chmod chown cp rm rmdir cat mkdir dirname sync awk sed head; do
		printf '#!/bin/sh\nexec busybox %s "$@"\n' "$applet" >"$BUSYBOX_DIR/$applet"
		chmod 0755 "$BUSYBOX_DIR/$applet"
	done
	TEST_SHELLS="$TEST_SHELLS busybox_sh busybox_applets"
fi

# TEST HARNESS: the failure shims (test/lib/gate-shims.sh).
SHIMS="$TMP/shims"
gate_shims_make "$SHIMS" || { echo "FAILED: the shims could not be written." >&2; exit 1; }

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
TAG=identity-restore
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

# TC-1007-12: a sentinel in a live and a staged data file; no output may
# carry it.
SENT=tc1007-sentinel-9c4e1f7a
KCV=26.8.2
RETRY="The next start of the sign-in database tries again."
REFLASH="Reflash the control plane and restore again from the backup disk, whose archive is untouched."

# setup — a fresh scratch tree: live data (PG_VERSION, a nested file, a
# dotfile and the sentinel) at 0700 under identity-db/, and nothing staged.
setup() {
	W=$(mktemp -d "$TMP/w.XXXXXX")
	P="$W/persist"
	IDB="$P/identity-db"
	D="$IDB/data"
	NEW="$IDB/.rasputin-restore-new"
	OLD="$IDB/.rasputin-restore-old"
	PEND="$P/restore-pending/identity"
	SWAP="$PEND/.swapping"
	MARK="$PEND/applied"
	mkdir -p "$D/base/1" "$D/global"
	printf '18\n' >"$D/PG_VERSION"
	printf 'LIVE-relation' >"$D/base/1/1259"
	printf 'LIVE-control' >"$D/global/pg_control"
	printf 'LIVE-dot' >"$D/.l-only"
	printf 'LIVE %s' "$SENT" >"$D/base/1/2619"
	chmod -R go-rwx "$W"
	: >"$W/kmsg"
	MV_RULES="" SHIM_PATH="" RM_GLOB="" CHOWN_FAIL=0
	LIVE=$(tree "$D")
}
# stage — the staged restore: data/ with PG_VERSION, a dotfile, an empty
# subdirectory, a nested file and the sentinel, and keycloak-version.
stage() {
	mkdir -p "$PEND/data/base/1" "$PEND/data/pg_tblspc"
	printf '18\n' >"$PEND/data/PG_VERSION"
	printf 'STAGED-relation' >"$PEND/data/base/1/1259"
	printf 'STAGED-dot' >"$PEND/data/.s-only"
	printf 'STAGED-auto' >"$PEND/data/postgresql.auto.conf"
	printf 'STAGED %s' "$SENT" >"$PEND/data/base/1/2619"
	printf '%s\n' "$KCV" >"$PEND/keycloak-version"
	chmod -R go-rwx "$P/restore-pending"
	# Not 0700, so the step's own chmod is what makes data 0700.
	chmod 0750 "$PEND/data"
	STAGED=$(tree "$PEND/data")
	KCV_SUM=$(fsum "$PEND/keycloak-version")
}
work_left() { find "$IDB" -maxdepth 1 -name '.rasputin-restore-*' -print 2>/dev/null; }

# run — the step under $SH; stdout, stderr and status apart. Every output is
# kept for TC-1007-12.
run() {
	set -- "$SCRIPT"
	case "$SH" in
		busybox_sh|busybox_applets)
			_cmd="busybox sh"
			if [ -n "$SHIM_PATH" ]; then
				_fn=$(basename "$SHIM_PATH")
				set -- -c "$_fn() { \"$SHIM_PATH/$_fn\" \"\$@\"; }; . \"\$0\"" "$SCRIPT"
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
	: >"$W/chown.log"
	# shellcheck disable=SC2086 # _cmd is "busybox sh" on purpose
	env PATH="$_path" SHIM_BB="$_bb" SHIM_MV_RULES="$MV_RULES" SHIM_RM_GLOB="$RM_GLOB" \
		SHIM_CHOWN_FAIL="$CHOWN_FAIL" SHIM_CHOWN_LOG="$W/chown.log" SHIM_FIRED_LOG="$W/fired" \
		RASPUTIN_IDRESTORE_PERSIST="$P" RASPUTIN_IDRESTORE_KMSG="$W/kmsg" \
		$_cmd "$@" >"$W/stdout" 2>"$W/stderr"
	RC=$?
	OUT=$(cat "$W/stdout")
	cat "$W/stdout" "$W/stderr" "$W/kmsg" >>"$ALLOUT"
}
fired() { ok "$1: the injected failure fired" "$(yes_if test -s "$W/fired")" "$(cat "$W/stderr")"; }
silent() {
	ok "$1: exits 0" "$(yes_if test "$RC" = 0)" "rc=$RC $OUT $(cat "$W/stderr")"
	ok "$1: nothing on stdout, stderr or the console" \
		"$(yes_if test ! -s "$W/stdout" -a ! -s "$W/stderr" -a ! -s "$W/kmsg")" "$OUT $(cat "$W/stderr")"
}
# line_is LABEL PRIORITY OUTCOME RC — the exit status, stdout exactly one
# line "<PRIORITY>identity-restore: outcome=OUTCOME reason="...."", and the
# console holding the same line.
line_is() {
	ok "$1: exits $4" "$(yes_if test "$RC" = "$4")" "rc=$RC $OUT $(cat "$W/stderr")"
	_li_head="<$2>$TAG: outcome=$3 reason=\""
	ok "$1: stdout is one line, $_li_head...\"" \
		"$(yes_if eval '[ "$(printf "%s\n" "$OUT" | wc -l | tr -d " ")" = 1 ] && [ "${OUT#"$_li_head"}" != "$OUT" ] && [ "${OUT%.\"}" != "$OUT" ]')" "$OUT"
	ok "$1: the console has the same line" "$(yes_if test "$(cat "$W/kmsg")" = "$OUT")" "kmsg: $(cat "$W/kmsg") | stdout: $OUT"
}
reason() { printf '%s\n' "$OUT" | sed 's/^[^"]*reason="//; s/"$//'; }
data_is_live() { ok "$1: the live data is unchanged, byte for byte" "$(yes_if test "$(tree "$D")" = "$LIVE")" "$(tree "$D" | tr '\n' '|')"; }
data_is_staged() { ok "$1: the live data equals the staged tree" "$(yes_if test "$(tree "$D")" = "$STAGED")" "$(tree "$D" | tr '\n' '|')"; }
no_work() { ok "$1: no .rasputin-restore-* is left" "$(yes_if test -z "$(work_left)")" "$(work_left)"; }
no_swap() { ok "$1: no .swapping" "$(yes_if test ! -e "$SWAP")"; }
no_mark() { ok "$1: no applied and no .applied.new" "$(yes_if test ! -e "$MARK" -a ! -e "$PEND/.applied.new")"; }
# untouched LABEL — a refusal or a failure before the swap: the live data as
# before, no applied, no .swapping, no work directory.
untouched() { data_is_live "$1"; no_mark "$1"; no_swap "$1"; no_work "$1"; }
# invariant LABEL — F-1007-01: applied never sits beside data that differs
# from the staged tree.
invariant() {
	[ -e "$MARK" ] || return 0
	ok "$1: applied exists only with the staged tree in data" "$(yes_if test "$(tree "$D")" = "$STAGED")"
}
# applied_ok LABEL — TC-1007-03's results: the staged tree in data at 0700,
# applied 0600, the staged tree and keycloak-version untouched with only
# applied added, no work directory, and one <6> applied line.
applied_ok() {
	line_is "$1" 6 applied 0
	data_is_staged "$1"
	ok "$1: data is mode 0700" "$(yes_if test "$(mode_of "$D")" = drwx------)" "$(mode_of "$D")"
	ok "$1: applied is a regular file at 0600" "$(yes_if test -f "$MARK" -a ! -L "$MARK" -a "$(mode_of "$MARK")" = -rw-------)" "$(ls -l "$MARK" 2>&1)"
	ok "$1: the staged data/ and keycloak-version are byte-identical to before" \
		"$(yes_if test "$(tree "$PEND/data")|$(fsum "$PEND/keycloak-version")" = "$STAGED|$KCV_SUM")"
	ok "$1: applied is the only entry added under restore-pending/identity/" \
		"$(yes_if test "$(ls -A "$PEND" | tr '\n' ' ')" = "applied data keycloak-version ")" "$(ls -A "$PEND" | tr '\n' ' ')"
	no_work "$1"
}

cases() {
	ALLOUT="$TMP/all.$SH"
	: >"$ALLOUT"

	# --- TC-1007-01: nothing staged -------------------------------------------
	l="TC-1007-01 nothing staged"
	setup
	_before=$(tree "$P")
	run
	silent "$l"
	ok "$l: the whole tree is unchanged" "$(yes_if test "$(tree "$P")" = "$_before")"
	no_work "$l"

	# --- TC-1007-02: already applied ------------------------------------------
	l="TC-1007-02 applied, nothing left"
	setup; stage; : >"$MARK"
	run
	silent "$l"; data_is_live "$l"
	l="TC-1007-02 applied, leftovers"
	mkdir -p "$NEW/x" "$OLD/y"; : >"$SWAP"
	run
	silent "$l"; data_is_live "$l"; no_work "$l"; no_swap "$l"
	l="TC-1007-02 applied, a leftover that cannot be removed"
	mkdir -p "$NEW/x" "$OLD/y"; : >"$SWAP"
	SHIM_PATH="$SHIMS/rm" RM_GLOB="*/.rasputin-restore-old"
	run
	fired "$l"
	ok "$l: exits 0" "$(yes_if test "$RC" = 0)" "rc=$RC"
	ok "$l: stdout is one <4> line naming $OLD" \
		"$(yes_if eval '[ "$(printf "%s\n" "$OUT" | wc -l | tr -d " ")" = 1 ] && contains "<4>$TAG: " "$OUT" && contains "$OLD" "$OUT"')" "$OUT"
	ok "$l: the console has the same line" "$(yes_if test "$(cat "$W/kmsg")" = "$OUT")"
	ok "$l: the other leftovers are removed" "$(yes_if test ! -e "$NEW" -a ! -e "$SWAP")"
	data_is_live "$l"

	# --- TC-1007-03: the swap -------------------------------------------------
	l="TC-1007-03 applied"
	setup; stage
	_owner=$(ls -ldn "$D" | awk '{ print $3 ":" $4 }')
	SHIM_PATH="$SHIMS/chown"
	run
	applied_ok "$l"
	ok "$l: chown -R gives the new copy the live data's owner ($_owner)" \
		"$(yes_if test "$(cat "$W/chown.log")" = "-R $_owner $NEW")" "$(cat "$W/chown.log")"
	ok "$l: the reason says the restored data is in place" "$(yes_if contains "from the backup is in place" "$(reason)")" "$OUT"

	# --- TC-1007-04: bad staged members ---------------------------------------
	for row in data:missing data:symlink data:file kcv:missing kcv:symlink kcv:directory; do
		l="TC-1007-04 staged ${row%%:*} ${row#*:}"
		setup; stage
		case "$row" in
			data:*) m="$PEND/data" ;;
			kcv:*) m="$PEND/keycloak-version" ;;
		esac
		rm -rf "$m"
		case "${row#*:}" in
			symlink) mkdir -p "$W/elsewhere"; printf '18\n' >"$W/elsewhere/PG_VERSION"; ln -s "$W/elsewhere" "$m" ;;
			file) printf 'x' >"$m" ;;
			directory) mkdir "$m" ;;
		esac
		run
		line_is "$l" 3 refused 1
		ok "$l: the reason names $m" "$(yes_if contains "$m " "$(reason)")" "$OUT"
		untouched "$l"
	done

	# --- TC-1007-05: a bad live data path -------------------------------------
	for kind in symlink file absent; do
		l="TC-1007-05 live data $kind"
		setup; stage
		case "$kind" in
			symlink) mv "$D" "$IDB/real"; ln -s "$IDB/real" "$D" ;;
			file) rm -rf "$D"; printf 'x' >"$D" ;;
			absent) rm -rf "$D" ;;
		esac
		_before=$(tree "$IDB")
		run
		line_is "$l" 3 refused 1
		ok "$l: nothing under identity-db/ changed" "$(yes_if test "$(tree "$IDB")" = "$_before")"
		no_mark "$l"; no_swap "$l"
	done

	# --- TC-1007-06: failures before the second rename ------------------------
	for f in copy chown swapping rename1; do
		l="TC-1007-06 the $f step fails"
		setup; stage
		case "$f" in
			copy) chmod 000 "$PEND/data/base/1/1259" ;;
			chown) SHIM_PATH="$SHIMS/chown" CHOWN_FAIL=1 ;;
			swapping) chmod 0500 "$PEND" ;;
			rename1) printf '%s %s 1\n' "$D" "$OLD" >"$W/mvrules"; SHIM_PATH="$SHIMS/mv" MV_RULES="$W/mvrules" ;;
		esac
		run
		case "$f" in chown|rename1) fired "$l" ;; esac
		line_is "$l" 3 failed 1
		ok "$l: the reason says the next start tries again" "$(yes_if contains "$RETRY" "$(reason)")" "$OUT"
		untouched "$l"
		chmod 0600 "$PEND/data/base/1/1259"; chmod 0700 "$PEND"
		MV_RULES="" SHIM_PATH="" CHOWN_FAIL=0
		run
		applied_ok "$l, then a retry with the fault removed"
	done

	# --- TC-1007-07: the second rename fails, the next start finishes ---------
	l="TC-1007-07 the second rename fails"
	setup; stage
	printf '%s %s 1\n' "$NEW" "$D" >"$W/mvrules"
	SHIM_PATH="$SHIMS/mv" MV_RULES="$W/mvrules"
	run
	fired "$l"
	line_is "$l" 3 failed 1
	ok "$l: the old tree is in .rasputin-restore-old" "$(yes_if test "$(tree "$OLD")" = "$LIVE")"
	ok "$l: the full staged tree is in .rasputin-restore-new" "$(yes_if test "$(tree "$NEW")" = "$STAGED")"
	ok "$l: data is absent, .swapping present, no applied" "$(yes_if test ! -e "$D" -a -e "$SWAP" -a ! -e "$MARK")"
	MV_RULES="" SHIM_PATH=""
	run
	l="TC-1007-07 the next start"
	applied_ok "$l"; no_swap "$l"
	ok "$l: the reason says an interrupted apply was finished" \
		"$(yes_if eval 'contains interrupted "$(reason)" && contains finished "$(reason)"')" "$OUT"

	# --- TC-1007-08: the commit fails, the next start commits -----------------
	l="TC-1007-08 the commit fails"
	setup; stage
	printf '%s %s 1\n' "$PEND/.applied.new" "$MARK" >"$W/mvrules"
	SHIM_PATH="$SHIMS/mv" MV_RULES="$W/mvrules"
	run
	fired "$l"
	line_is "$l" 3 failed 1
	data_is_staged "$l"
	_first=$(tree "$D")
	ok "$l: .rasputin-restore-old and .swapping remain, the new copy is gone" "$(yes_if test -d "$OLD" -a -e "$SWAP" -a ! -e "$NEW")"
	no_mark "$l"
	MV_RULES="" SHIM_PATH=""
	run
	l="TC-1007-08 the next start"
	applied_ok "$l"; no_swap "$l"
	ok "$l: data is unchanged from the first run" "$(yes_if test "$(tree "$D")" = "$_first")"

	# --- TC-1007-09: this restore's interrupted states ------------------------
	# (a) the evidence and a copy, no old directory, the live data intact.
	l="TC-1007-09 (a) .swapping and the new copy, live data intact"
	setup; stage
	mkdir -p "$NEW/partial"; : >"$SWAP"
	run
	applied_ok "$l"; no_swap "$l"
	# (b) and (c): between the renames, data absent or tmpfiles' empty data.
	for st in absent empty; do
		l="TC-1007-09 ($([ $st = absent ] && echo b || echo c)) between the renames, data $st"
		setup; stage
		cp -R -p "$PEND/data" "$NEW"; chmod 0700 "$NEW"; : >"$SWAP"; mv "$D" "$OLD"
		[ "$st" = empty ] && mkdir -m 0700 "$D"
		run
		applied_ok "$l"; no_swap "$l"
		ok "$l: the reason says an interrupted apply was finished" "$(yes_if contains "interrupted apply" "$(reason)")" "$OUT"
	done
	# (d) both renames done, the commit not.
	l="TC-1007-09 (d) both renames done"
	setup; stage
	mv "$D" "$OLD"; cp -R -p "$PEND/data" "$D"; chmod 0700 "$D"; : >"$SWAP"
	run
	applied_ok "$l"; no_swap "$l"
	# (e) and (f): states that cannot be placed.
	for st in e f-absent f-empty; do
		l="TC-1007-09 ($st) a state that cannot be finished"
		setup; stage
		: >"$SWAP"; mv "$D" "$OLD"
		case "$st" in
			e) cp -R -p "$PEND/data" "$NEW"; mkdir -p "$D"; printf 'other' >"$D/x" ;;
			f-empty) mkdir -m 0700 "$D" ;;
		esac
		_before="$(tree "$IDB")|$(ls -A "$PEND" | tr '\n' ' ')"
		run
		line_is "$l" 3 refused 1
		ok "$l: the reason carries the reflash way out" "$(yes_if contains "$REFLASH" "$(reason)")" "$OUT"
		ok "$l: nothing changed, .swapping kept, no applied" \
			"$(yes_if test "$(tree "$IDB")|$(ls -A "$PEND" | tr '\n' ' ')" = "$_before")"
	done
	# (g) the evidence alone.
	l="TC-1007-09 (g) .swapping alone"
	setup; stage; : >"$SWAP"
	run
	applied_ok "$l"; no_swap "$l"

	# --- TC-1007-10: stale work never makes a false applied -------------------
	for st in old new both; do
		l="TC-1007-10 a stale $st work directory, no .swapping"
		setup; stage
		case "$st" in old|both) mkdir -p "$OLD/base"; printf 'OLD-stale' >"$OLD/base/x" ;; esac
		case "$st" in new|both) mkdir -p "$NEW/base"; printf 'NEW-stale' >"$NEW/base/x" ;; esac
		run
		applied_ok "$l"; no_swap "$l"; invariant "$l"
	done
	l="TC-1007-10 a stale old directory that cannot be removed"
	setup; stage
	mkdir -p "$OLD/base"; printf 'OLD-stale' >"$OLD/base/x"
	SHIM_PATH="$SHIMS/rm" RM_GLOB="*/.rasputin-restore-old"
	run
	fired "$l"
	line_is "$l" 3 failed 1
	data_is_live "$l"; no_mark "$l"; no_swap "$l"; invariant "$l"

	# --- TC-1007-11: staged data without a regular PG_VERSION -----------------
	for kind in empty nopgversion symlink; do
		l="TC-1007-11 staged data $kind"
		setup; stage
		case "$kind" in
			empty) rm -rf "$PEND/data"; mkdir -m 0700 "$PEND/data" ;;
			nopgversion) rm -f "$PEND/data/PG_VERSION" ;;
			symlink) rm -f "$PEND/data/PG_VERSION"; printf '18\n' >"$W/pgv"; ln -s "$W/pgv" "$PEND/data/PG_VERSION" ;;
		esac
		run
		line_is "$l" 3 refused 1
		ok "$l: the reason names PG_VERSION" "$(yes_if contains "PG_VERSION" "$(reason)")" "$OUT"
		untouched "$l"
	done

	# --- TC-1007-12: no data bytes in any output ------------------------------
	l="TC-1007-12 no sentinel in any output"
	ok "$l: outputs were collected" "$(yes_if test -s "$ALLOUT")"
	_hit=$(grep -F "$SENT" "$ALLOUT")
	ok "$l: the sentinel is in no stdout, stderr or console line" "$(yes_if test -z "$_hit")" "$_hit"
}

echo "identity-restore tests, shells:$TEST_SHELLS"
for SH in $TEST_SHELLS; do
	cases
done

# --- static -------------------------------------------------------------------
SH=static
ok "the script is executable in the overlay" "$(yes_if test -x "$SCRIPT")"
ok "no uid literal in the script; the owner is read" \
	"$(yes_if test -z "$(grep -nE '(^|[^0-9])99[0-9]([^0-9]|$)|[0-9]+:[0-9]+' "$SCRIPT")")" "$(grep -nE '99[0-9]|[0-9]+:[0-9]+' "$SCRIPT")"
for d in 'PERSIST="${RASPUTIN_IDRESTORE_PERSIST:-/var/lib/rasputin}"' \
	'OUTCOME_KMSG="${RASPUTIN_IDRESTORE_KMSG:-/dev/kmsg}"' \
	'PENDING="$PERSIST/restore-pending/identity"' 'DATA="$PERSIST/identity-db/data"' \
	'NEW="$PERSIST/identity-db/.rasputin-restore-new"' 'OLD="$PERSIST/identity-db/.rasputin-restore-old"'; do
	ok "the script's production default: $d" "$(yes_if grep -qxF -- "$d" "$SCRIPT")"
done

# --- TC-1007-13: the harness refuses root and a missing busybox ---------------
SH=harness
SH_BIN=$(command -v sh)
for row in root:0 nobusybox:1000; do
	name=${row%%:*} uid=${row#*:}
	stub="$TMP/stub-$name"
	mkdir -p "$stub"
	printf '#!%s\necho %s\n' "$SH_BIN" "$uid" >"$stub/id"
	chmod 0755 "$stub/id"
	out=$(PATH="$stub" REQUIRE_BUSYBOX=1 "$SH_BIN" "$0" 2>&1); rc=$?
	ok "TC-1007-13 $name: the suite exits non-zero" "$(yes_if test "$rc" != 0)" "rc=$rc"
	ok "TC-1007-13 $name: it says why in a sentence starting FAILED:" "$(yes_if eval 'printf "%s" "$out" | grep -q "^FAILED: .*\.$"')" "$out"
done
case "$TEST_SHELLS" in
	*busybox_applets*) ok "TC-1007-13 the busybox applets row ran" 0 ;;
	*) [ "${REQUIRE_BUSYBOX:-0}" = 1 ] && ok "TC-1007-13 the busybox applets row ran" 1 ;;
esac

echo "identity-restore tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
