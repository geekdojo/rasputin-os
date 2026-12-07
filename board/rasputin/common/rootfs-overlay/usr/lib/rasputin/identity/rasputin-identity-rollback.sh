#!/bin/sh
#
# rasputin-identity-rollback.sh — the identity service's version gate
# (geekdojo/geekdojo-brain#1009, Identity 5.6; lifecycle.md §1.4).
# keycloak-db.service runs it as its second ExecStartPre=, after
# identity-restore.sh (#1007) and before identity-db-init-gate.sh pre, with `+` (root, outside the database's
# sandbox) and WITHOUT `-`: a refused or failed gate fails the database's
# start, and keycloak.service, which Requires= it, never starts. The api does
# not depend on either unit, so it stays up.
#
# WHY. A RAUC fallback puts the previous slot's sign-in service back on data
# the newer one may already have migrated. An older sign-in service on newer
# data starts, and its sign-in page answers 500 (#958, K-DOWNGRADE). So this
# gate compares the data's version with the slot's on every start. It does
# nothing when the data is not newer. When the data is newer and #1008's
# pre-update copy is at this slot's versions, it puts that copy back before
# the database starts. Otherwise it holds both units stopped and writes
# nothing into the data directory.
#
# THE SLOT'S VERSIONS, read from files, never by starting a JVM (K-VERSION):
#   the sign-in service   X.Y.Z from the name of the one
#                         $KCHOME/lib/lib/main/org.keycloak.keycloak-quarkus-server-X.Y.Z.jar
#   the database          the major, from the first line of `postgres --version`
#                         ("postgres (PostgreSQL) 18.7")
#
# THE MARKER AND THE HOLD. The database's PG_VERSION says its major, but
# nothing in the data says which sign-in version last used it, so this gate
# writes that on its behalf, before the database starts:
#   /var/lib/rasputin/identity/keycloak-version       the sign-in version that
#                                                     last used the data, one
#                                                     line X.Y.Z, 0600 root
#   /var/lib/rasputin/identity/keycloak-version-hold  a staged backup's sign-in
#                                                     version, 0600 root
# Both are beside the data directory, not in it. Written before the service
# starts, the marker can overstate the version that used the data but never
# understate it. While the hold exists the pre-update copy is never used: that
# data came from a backup, not from an update, so the copy predates it. The
# first start that finds the data not newer than the slot removes the hold.
#
# THE DECISION, in order. Each step ends in exactly one outcome:
#   1  the slot's versions, above; zero or two server jars, a jar name with
#      no X.Y.Z, or a `postgres --version` that fails or prints another
#      first line: failed. The data path a symbolic link or not a directory:
#      failed; absent: empty. A leftover .rasputin-rollback-old with a marker
#      newer than the slot is an interrupted swap: failed, nothing changed.
#      Any other leftover work directory is removed (a failed removal:
#      failed)
#   2  the data directory, listed with `ls -A`: unlistable is failed; empty
#      is current, with the marker written as the slot's version and the
#      hold removed
#   3  a staged backup just applied (restore-pending/identity/applied, the
#      contract posted on #1007): its keycloak-version unreadable or
#      unparseable, or the data's PG_VERSION unreadable, is failed. Both
#      equal to the slot's is current, with the marker as the slot's version
#      and the hold removed. Either different writes the marker and the hold
#      as the staged version and is refused
#   4  data and no marker: data last used by a release without this gate;
#      adopted, current
#   5  the data's PG_VERSION: unreadable is failed; another major is refused
#   6  the marker unparseable: failed. Equal: current, hold removed. Older:
#      the marker updated, current, hold removed. Newer with the hold:
#      refused. Newer without it: step 7
#   7  #1008's copy, /var/lib/rasputin/identity-preupdate.tar: missing,
#      unreadable, not an archive, or its identity/keycloak-version or
#      identity/data/PG_VERSION not the slot's is refused, naming which;
#      otherwise restored, as below
# Versions are three dot-separated decimal components of 1 to 9 digits
# (version-gate/version.sh), compared numerically; any test that errors fails
# closed.
#
# THE RESTORE. The live data is first written aside to
# identity-rolled-back.tar (a .partial, synced, then renamed); the copy is
# unpacked into identity-db/data/.rasputin-rollback-new, given the data
# directory's owner and synced; then the shared same-mount swap
# (store-swap/swap.sh) moves every live entry into .rasputin-rollback-old and
# every entry of the copy's identity/data into place, and the marker is
# committed as the copy's version. A failed rename puts everything back. The
# work directories are removed last. The copy itself is never modified or
# deleted here: the api retires it, and the set-aside copy, when the next
# update commits.
#
# STABLE CONTRACT. Readers depend on these; they do not change without them:
#
#   The journal and console line, one per run (read by the bench skill and
#   by test/identity-unit-functional.sh):
#     rasputin-identity-rollback: outcome=<current|restored|refused|failed> reason="<sentence>"
#   on stdout with a syslog priority prefix (<6> current, <4> restored, <2>
#   refused, <3> failed, <2> a failed swap whose rollback failed too), and the
#   same line on /dev/kmsg. A cleanup that fails after the commit is an extra
#   <4> line. The reasons reach operators through the api's alert, so none
#   names a vendor, a tool or a path; they carry versions and sentences,
#   never identity data.
#
#   The outcome record (read by the api's outcome reader as
#   os.identity_rollback):
#     /run/rasputin-identity-rollback/outcome   0600 root, tmpfs: THIS BOOT ONLY
#   exactly three lines, each KEY=VALUE, the value everything after the first =:
#     outcome=<current|restored|refused|failed>
#     boot_id=<the kernel's boot_id for this boot, or - if unreadable>
#     reason=<English sentences, starting with a capital, ending with ".">
#   written to a temp file and renamed. restored, refused and failed always
#   overwrite. current is written when there is no record yet this boot or
#   the record reads refused or failed, so a fix in the same boot clears a
#   hold, and never hides a restored.
#
# EXIT STATUS. 0 for current and restored; 1 for refused and failed.
#
# COLLABORATORS arrive as environment variables with production defaults, so
# the tests can point every one at a scratch tree. The unit sets none.
set -u

PERSIST="${RASPUTIN_IDROLLBACK_PERSIST:-/var/lib/rasputin}"
RUN="${RASPUTIN_IDROLLBACK_RUN:-/run/rasputin-identity-rollback}"
KCHOME="${RASPUTIN_IDROLLBACK_KCHOME:-/usr/lib/keycloak}"
POSTGRES="${RASPUTIN_IDROLLBACK_POSTGRES:-/usr/bin/postgres}"
BOOTID_SRC="${RASPUTIN_IDROLLBACK_BOOTID:-/proc/sys/kernel/random/boot_id}"

umask 077

# Both read by outcome.sh.
# shellcheck disable=SC2034
OUTCOME_TAG=rasputin-identity-rollback
# shellcheck disable=SC2034
OUTCOME_KMSG="${RASPUTIN_IDROLLBACK_KMSG:-/dev/kmsg}"
# shellcheck source=SCRIPTDIR/../outcome/outcome.sh
. "$(dirname "$0")/../outcome/outcome.sh"
# present, move_entries, roll_back, tar_aside and data_owner.
# shellcheck source=SCRIPTDIR/../store-swap/swap.sh
. "$(dirname "$0")/../store-swap/swap.sh"
# valid_version, ver_cmp and write_version.
# shellcheck source=SCRIPTDIR/../version-gate/version.sh
. "$(dirname "$0")/../version-gate/version.sh"

DATA="$PERSIST/identity-db/data"
MARKER="$PERSIST/identity/keycloak-version"
MARKER_TMP="$PERSIST/identity/.keycloak-version.new"
HOLD="$PERSIST/identity/keycloak-version-hold"
HOLD_TMP="$PERSIST/identity/.keycloak-version-hold.new"
COPY="$PERSIST/identity-preupdate.tar"
ASIDE="$PERSIST/identity-rolled-back.tar"
STAGED="$PERSIST/restore-pending/identity"
DNEW="$DATA/.rasputin-rollback-new"
DOLD="$DATA/.rasputin-rollback-old"
RECORD="$RUN/outcome"
RECORD_TMP="$RUN/.outcome.new"
JAR_PREFIX=org.keycloak.keycloak-quarkus-server-
PG_PREFIX="postgres (PostgreSQL) "
NL='
'
NOT_STARTED="so nothing was changed and sign-in was not started"
TRANSIENT="Sign-in starts once the cause is fixed and the sign-in service is restarted, or on the next reboot."
WAY_OUT="Reflash this control plane with the release that took your latest backup, then restore that backup."
WAY_OUT_STAGED="Reflash the release that took this backup and restore it again, or restore a backup taken on this release."
R_RESTORED="The sign-in data had been upgraded by a newer release, so the copy taken before that update was put back. Accounts and changes made since the update are only in a set-aside copy. Until it is deleted, that copy still holds removed people and old credentials. It is deleted when the next update commits."

# finish OUTCOME PRIORITY REASON — write the record under the rule above, log
# the line, and exit 0 for current and restored, 1 otherwise. A failed record
# write is logged by outcome_record; the line still goes out and the exit is
# the same.
finish() {
	mkdir -p "$RUN" 2>/dev/null
	_write=1
	if [ "$1" = current ] && present "$RECORD"; then
		case "$(sed -n 's/^outcome=//p' "$RECORD" 2>/dev/null | head -n 1)" in
			refused | failed) ;;
			*) _write="" ;;
		esac
	fi
	if [ -n "$_write" ]; then
		outcome_record "$RECORD" "$RECORD_TMP" "outcome=$1" \
			"boot_id=$(outcome_boot_id "$BOOTID_SRC")" "reason=$3" || :
	fi
	outcome_log "$2" "outcome=$1 reason=\"$3\""
	case "$1" in current | restored) exit 0 ;; esac
	exit 1
}
failed() { finish failed 3 "$1"; }

# set_marker VALUE — the marker holds VALUE, or the run is failed.
set_marker() {
	write_version "$MARKER" "$MARKER_TMP" "$1" \
		|| failed "Writing the sign-in version marker failed, $NOT_STARTED. $TRANSIENT"
}

# drop_hold — no hold is left, or the run is failed.
drop_hold() {
	present "$HOLD" || return 0
	rm -f "$HOLD" 2>/dev/null
	present "$HOLD" \
		&& failed "Removing the sign-in version hold failed, $NOT_STARTED. $TRANSIENT"
	return 0
}

# major_of STRING — STRING is a database major: 1 to 9 decimal digits.
major_of() {
	case "$1" in '' | *[!0-9]*) return 1 ;; esac
	[ "${#1}" -le 9 ]
}

# data_major — P is the data's PG_VERSION, or the run is failed.
data_major() {
	P=$(cat "$DATA/PG_VERSION" 2>/dev/null) || P=""
	major_of "$P" \
		|| failed "The sign-in data's database version could not be read, $NOT_STARTED. $TRANSIENT"
}

# refuse_staged WHAT V NOW — a staged backup's data, WHAT version V, is not
# this release's NOW: held stopped.
refuse_staged() {
	finish refused 2 "The restored backup's sign-in data was written by $1 $2, not this release's $3, so sign-in was not started and the restored data was left untouched. $WAY_OUT_STAGED"
}

# refuse_copy WHY — the data is newer than this slot and there is no usable
# copy; WHY names which test failed.
refuse_copy() {
	finish refused 2 "The sign-in data was last used by a newer sign-in version ($V) than this release's ($B), and there is no usable copy from before that update ($1), so sign-in was not started and its data was left untouched. $WAY_OUT"
}

# swap_failed WHAT PHASE — roll the swap back from PHASE (-, A or B), then a
# failed line: <3> when everything was put back, <2> when it was not.
swap_failed() {
	rm -f "$MARKER_TMP" 2>/dev/null
	if [ "$2" = - ] || roll_back data "$DATA" "$DNEW/identity/data" "$DOLD" "$2"; then
		rm -rf "$DNEW" "$DOLD" 2>/dev/null
		failed "$1 failed while the copy taken before the update was being put back, so the newer sign-in data was kept, $NOT_STARTED. $TRANSIENT"
	fi
	finish failed 2 "$1 failed while the copy taken before the update was being put back, and putting the newer sign-in data back failed too, so sign-in was not started and its data is not usable. $WAY_OUT"
}

# --- 1. the slot's versions -----------------------------------------------------
set -- "$KCHOME/lib/lib/main/$JAR_PREFIX"*.jar
B=""
if [ "$#" -eq 1 ] && [ -f "$1" ]; then
	B=${1##*/}
	B=${B#"$JAR_PREFIX"}
	B=${B%.jar}
fi
valid_version "$B" \
	|| failed "This release's sign-in version could not be read, $NOT_STARTED. $TRANSIENT"

_pv=$("$POSTGRES" --version 2>/dev/null) || _pv=""
_line=${_pv%%"$NL"*}
PGM=""
case "$_line" in
	"$PG_PREFIX"[0-9]*)
		_rest=${_line#"$PG_PREFIX"}
		PGM=${_rest%%[!0-9]*}
		case "${_rest#"$PGM"}" in
			'' | .* | ' '*) ;;
			*) PGM="" ;;
		esac
		;;
esac
major_of "$PGM" \
	|| failed "This release's sign-in database version could not be read, $NOT_STARTED. $TRANSIENT"

# The data path: tmpfiles' directory, or absent, never anything else.
if [ -L "$DATA" ] || { [ -e "$DATA" ] && [ ! -d "$DATA" ]; }; then
	failed "The sign-in data is not a directory, $NOT_STARTED. $TRANSIENT"
fi

# The marker, read once. $(cat) drops a trailing newline, present or not.
M=""
M_PRESENT=0
if present "$MARKER"; then
	M_PRESENT=1
	M=$(cat "$MARKER" 2>/dev/null) || M=""
fi

# Work directories.
if present "$DOLD"; then
	if [ "$M_PRESENT" = 1 ] && valid_version "$M" && [ "$(ver_cmp "$M" "$B")" = newer ]; then
		failed "An earlier put-back of the sign-in data was interrupted, so nothing was changed and sign-in was not started. $WAY_OUT"
	fi
	rm -rf "$DNEW" "$DOLD" 2>/dev/null
fi
if present "$DNEW"; then
	rm -rf "$DNEW" 2>/dev/null
fi
if present "$DNEW" || present "$DOLD"; then
	failed "Removing what an earlier put-back of the sign-in data left behind failed, $NOT_STARTED. $TRANSIENT"
fi

# --- 2. data present? ------------------------------------------------------------
_entries=""
if [ -d "$DATA" ]; then
	_entries=$(ls -A -- "$DATA" 2>/dev/null) \
		|| failed "The sign-in data could not be listed, $NOT_STARTED. $TRANSIENT"
fi
if [ -z "$_entries" ]; then
	set_marker "$B"
	drop_hold
	finish current 6 "The sign-in data is empty, so sign-in sets itself up at version $B."
fi

# --- 3. a staged backup just applied ---------------------------------------------
if present "$STAGED/applied"; then
	S=$(cat "$STAGED/keycloak-version" 2>/dev/null) || S=""
	valid_version "$S" \
		|| failed "The restored backup's sign-in version could not be read, $NOT_STARTED. $TRANSIENT"
	data_major
	_sc=$(ver_cmp "$S" "$B")
	case "$_sc" in
		equal | newer | older) ;;
		*) failed "Comparing the restored backup's sign-in version with this release's failed, $NOT_STARTED. $TRANSIENT" ;;
	esac
	if [ "$_sc" = equal ] && [ "$P" = "$PGM" ]; then
		set_marker "$B"
		drop_hold
		finish current 6 "The restored backup's sign-in data was written by this release's versions, so sign-in starts on it."
	fi
	set_marker "$S"
	write_version "$HOLD" "$HOLD_TMP" "$S" \
		|| failed "Writing the sign-in version hold failed, so sign-in was not started. $TRANSIENT"
	[ "$_sc" = equal ] || refuse_staged "sign-in version" "$S" "$B"
	refuse_staged "database version" "$P" "$PGM"
fi

# --- 4. data, and no marker --------------------------------------------------------
if [ "$M_PRESENT" = 0 ]; then
	set_marker "$B"
	finish current 6 "The sign-in data has no version marker, so it was last used by a release without this check, and it is recorded as version $B."
fi

# --- 5. the data's database major --------------------------------------------------
data_major
[ "$P" = "$PGM" ] \
	|| finish refused 2 "The sign-in data was written by database version $P, not this release's $PGM, so sign-in was not started and its data was left untouched. $WAY_OUT"

# --- 6. the marker -------------------------------------------------------------------
valid_version "$M" \
	|| failed "The sign-in version marker could not be read, $NOT_STARTED. $TRANSIENT"
V=$M
case "$(ver_cmp "$V" "$B")" in
	equal)
		drop_hold
		finish current 6 "The sign-in data was last used by version $V, this release's version, so nothing was changed."
		;;
	older)
		set_marker "$B"
		drop_hold
		finish current 6 "The sign-in data was last used by version $V, older than this release's $B, so sign-in starts on it and the marker now says $B."
		;;
	newer)
		present "$HOLD" && refuse_staged "sign-in version" "$V" "$B"
		;;
	*) failed "Comparing the sign-in data's version with this release's failed, $NOT_STARTED. $TRANSIENT" ;;
esac

# --- 7. the pre-update copy ------------------------------------------------------------
present "$COPY" || refuse_copy "the copy does not exist"
[ -r "$COPY" ] || refuse_copy "the copy cannot be read"
tar -tf "$COPY" > /dev/null 2>&1 || refuse_copy "the copy is not a readable archive"
_cv=$(tar -xOf "$COPY" identity/keycloak-version 2>/dev/null) \
	|| refuse_copy "the copy has no sign-in version"
valid_version "$_cv" || refuse_copy "the copy's sign-in version could not be parsed"
[ "$_cv" = "$B" ] || refuse_copy "the copy is for sign-in version $_cv"
_cp=$(tar -xOf "$COPY" identity/data/PG_VERSION 2>/dev/null) \
	|| refuse_copy "the copy has no database version"
major_of "$_cp" || refuse_copy "the copy's database version could not be parsed"
[ "$_cp" = "$PGM" ] || refuse_copy "the copy is for database version $_cp"

# --- restore 1. keep the newer data aside --------------------------------------------
# Only a complete new set-aside copy ever replaces the previous one (tar_aside).
tar_aside "$DATA" "$ASIDE" \
	|| swap_failed "Writing the newer sign-in data aside" -

# --- restore 2. unpack the copy ---------------------------------------------------------
# The data directory's own owner (data_owner, swap.sh), so no id is written
# here.
_owner=$(data_owner "$DATA") || swap_failed "Reading the owner of the sign-in data" -
if ! { mkdir "$DNEW" && tar -xf "$COPY" -C "$DNEW" && [ -d "$DNEW/identity/data" ] && chown -R "$_owner" "$DNEW" && sync; }; then
	swap_failed "Unpacking the copy taken before the update" -
fi

# --- restore 3. swap ----------------------------------------------------------------------
mkdir "$DOLD" || swap_failed "Making a work directory" -
move_entries data "$DATA" "$DOLD" || swap_failed "Moving the newer sign-in data aside" A
move_entries data "$DNEW/identity/data" "$DATA" || swap_failed "Moving the copy's sign-in data into place" B

# --- restore 4. commit ---------------------------------------------------------------------
write_version "$MARKER" "$MARKER_TMP" "$_cv" || swap_failed "Writing the sign-in version marker" B

# --- restore 5. clean up -------------------------------------------------------------------
rm -rf "$DNEW" "$DOLD" 2>/dev/null
if present "$DNEW" || present "$DOLD"; then
	outcome_log 4 "The work directories of a completed put-back of the sign-in data could not be removed, so the next start of the sign-in database removes them."
fi
finish restored 4 "$R_RESTORED"
