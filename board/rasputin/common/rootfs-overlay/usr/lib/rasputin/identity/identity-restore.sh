#!/bin/sh
#
# identity-restore.sh — apply a staged identity restore before the identity
# database opens its data (geekdojo/geekdojo-brain#1007, Identity 5.4;
# lifecycle.md §2). keycloak-db.service runs it as its first ExecStartPre=,
# before the version gate (rasputin-identity-rollback.sh, #1009), with `+`
# (root, outside the database's sandbox) and WITHOUT `-`: a refused or failed
# apply fails the database's start, so neither the database nor the identity
# service, which Requires= it, runs on stale, mixed or unapplied data.
#
# WHAT IT DOES. The api's restore (#1006) stages the backup's sign-in data
# under restore-pending/identity/ (data/ and keycloak-version), built in a
# staging directory and put in place with one rename, and starts this unit.
# This step copies the staged data/ beside the live data directory, swaps the
# whole directory in with two renames inside identity-db/, then writes
# restore-pending/identity/applied. The api refuses to start on a staged
# identity restore without that marker, so the marker is the commit point.
#
# WHY WHOLE-DIRECTORY RENAMES. The unit's ReadWritePaths= is identity-db/,
# not data/, and this step runs outside the namespace anyway, so data/ can be
# renamed. An interruption then leaves either the old directory or the new
# one in place, never a mix of their entries.
#
# THE EVIDENCE. restore-pending/identity/.swapping is written and synced
# before the first rename. It lives inside the tree the api staged with one
# rename and renames away once applied, so it can only belong to the restore
# now pending. A work directory without it is stale (a copy cut short, or one
# an earlier, recorded restore left behind) and is removed, never finished.
#
# THE DECISION, in order:
#   1  nothing staged: exit 0, silently (every ordinary start)
#   2  applied present: remove any leftover work directory and .swapping,
#      exit 0, silently; a leftover that cannot be removed is a <4> line
#   3  .swapping and .rasputin-restore-old both present: this restore's swap
#      was interrupted. With .rasputin-restore-new and data absent or empty
#      (tmpfiles recreates it empty on every boot): rmdir data, rename the
#      new copy in, commit. With no new copy and data non-empty: commit.
#      Anything else: refuse, changing nothing
#   4  any other work directory or .swapping is stale: removed; a failed
#      removal is failed
#   5  the staged data/ a directory holding a regular PG_VERSION, the staged
#      keycloak-version a regular file, the live data a directory, none a
#      symbolic link; otherwise refuse, changing nothing
#   6  copy data/ to .rasputin-restore-new with the live data's owner (read
#      with ls -ldn), mode 0700, sync; write .swapping, sync; rename data to
#      .rasputin-restore-old, then the new copy to data
#   7  commit: sync, applied through a temp file and mv, sync
#   8  remove .rasputin-restore-old and .swapping, and log applied
# It never moves or deletes anything the api staged: data/ and
# keycloak-version stay for the version gate, which writes the live version
# marker from the staged one, and for the api.
#
# STABLE CONTRACT. One line per outcome, on stdout (the journal) and on the
# console, read by the bench and test/identity-unit-functional.sh:
#   identity-restore: outcome=<applied|refused|failed> reason="<sentence>"
# with <6> applied and <3> refused or failed. A cleanup that fails after the
# commit is a <4> line and exit 0. Lines name paths and states, never data:
# no byte of the sign-in data is read into the shell.
#
# EXIT STATUS. 0 for nothing staged, already applied, or applied; 1 otherwise.
#
# COLLABORATORS arrive as environment variables with production defaults, so
# the tests can point every one at a scratch tree. The unit sets none.
set -u

PERSIST="${RASPUTIN_IDRESTORE_PERSIST:-/var/lib/rasputin}"

umask 077

# Both read by outcome.sh.
# shellcheck disable=SC2034
OUTCOME_TAG=identity-restore
# shellcheck disable=SC2034
OUTCOME_KMSG="${RASPUTIN_IDRESTORE_KMSG:-/dev/kmsg}"
# shellcheck source=SCRIPTDIR/../outcome/outcome.sh
. "$(dirname "$0")/../outcome/outcome.sh"
# present and data_owner.
# shellcheck source=SCRIPTDIR/../store-swap/swap.sh
. "$(dirname "$0")/../store-swap/swap.sh"

PENDING="$PERSIST/restore-pending/identity"
DATA="$PERSIST/identity-db/data"
NEW="$PERSIST/identity-db/.rasputin-restore-new"
OLD="$PERSIST/identity-db/.rasputin-restore-old"
SWAP="$PENDING/.swapping"
MARK="$PENDING/applied"
MARK_TMP="$PENDING/.applied.new"
NOT_APPLIED="so the restore was not applied and nothing was changed"
RETRY="The next start of the sign-in database tries again."
REFLASH="Reflash the control plane and restore again from the backup disk, whose archive is untouched."

refuse() {
	outcome_log 3 "outcome=refused reason=\"$1\""
	exit 1
}
failed() {
	outcome_log 3 "outcome=failed reason=\"$1\""
	exit 1
}

# copy_failed STEP — the copy and the evidence removed, a failed line, exit 1.
# The live data has not been touched.
copy_failed() {
	rm -rf "$NEW" 2>/dev/null
	rm -f "$SWAP" 2>/dev/null
	failed "Applying the staged sign-in data failed at the step that $1, so the restore was not applied and the sign-in data was not changed. $RETRY"
}

# dir_state PATH — absent, empty or full for a directory that is not a
# symbolic link; other for anything else, or a directory that cannot be
# listed.
dir_state() {
	present "$1" || { echo absent; return; }
	{ [ -L "$1" ] || [ ! -d "$1" ]; } && { echo other; return; }
	_ds=$(ls -A -- "$1" 2>/dev/null) || { echo other; return; }
	if [ -z "$_ds" ]; then echo empty; else echo full; fi
}

# remove_left — remove each of the new copy, the old directory and
# .swapping that is present; prints those still present, space-separated.
remove_left() {
	_left=""
	for _w in "$NEW" "$OLD" "$SWAP"; do
		present "$_w" || continue
		rm -rf "$_w" 2>/dev/null
		present "$_w" && _left="$_left $_w"
	done
	printf '%s\n' "${_left# }"
}

# warn_left — after the commit, a <4> line naming what is left, if anything.
warn_left() {
	_wl=$(remove_left)
	[ -z "$_wl" ] || outcome_log 4 "The work files $_wl are left from an applied restore and could not be removed, so the next start of the sign-in database tries again."
	return 0
}

# commit REASON — write applied, clean up, log applied, exit 0.
commit() {
	# A subshell, because a failed redirection on a special built-in ends a
	# non-interactive shell.
	if ! { sync && (: > "$MARK_TMP") 2>/dev/null && chmod 600 "$MARK_TMP" && mv -f "$MARK_TMP" "$MARK" && sync; }; then
		rm -f "$MARK_TMP" 2>/dev/null
		failed "The staged sign-in data is in place but writing the marker $MARK failed, so the restore is not yet recorded. The next start of the sign-in database records it."
	fi
	warn_left
	outcome_log 6 "outcome=applied reason=\"$1\""
	exit 0
}

# --- 1. nothing staged --------------------------------------------------------
present "$PENDING" || exit 0

# --- 2. already applied -------------------------------------------------------
if present "$MARK"; then
	warn_left
	exit 0
fi

# --- 3. this restore's interrupted swap ---------------------------------------
if present "$SWAP" && present "$OLD"; then
	_st=$(dir_state "$DATA")
	FINISHED="An interrupted apply of the staged sign-in data was finished, so the sign-in database starts on the restored data."
	if present "$NEW"; then
		case "$_st" in
			absent | empty)
				if [ "$_st" = empty ]; then
					rmdir "$DATA" 2>/dev/null \
						|| failed "Finishing an interrupted apply of the staged sign-in data failed at the step that removes the empty $DATA, so the restore is not yet applied. $RETRY"
				fi
				mv -f "$NEW" "$DATA" \
					|| failed "Finishing an interrupted apply of the staged sign-in data failed at the step that renames $NEW to $DATA, so the restore is not yet applied. $RETRY"
				commit "$FINISHED"
				;;
		esac
	elif [ "$_st" = full ]; then
		commit "$FINISHED"
	fi
	refuse "An earlier apply of the staged sign-in data was interrupted in a state that cannot be finished (the old data in $OLD, the new copy $([ -e "$NEW" ] && echo present || echo absent), the live data $_st), so nothing was changed and the sign-in database will not start. $REFLASH"
fi

# --- 4. stale work ------------------------------------------------------------
_stale=$(remove_left)
[ -z "$_stale" ] \
	|| failed "Removing the stale work files $_stale left by an earlier apply failed, $NOT_APPLIED. $RETRY"

# --- 5. the staged members and the live data ----------------------------------
# member PATH TYPE — PATH is of TYPE (directory or regular file) and not a
# symbolic link, or the run is refused naming it.
member() {
	if [ -L "$1" ]; then
		refuse "The staged member $1 is a symbolic link, $NOT_APPLIED."
	elif ! present "$1"; then
		refuse "The staged member $1 is missing, $NOT_APPLIED."
	elif [ "$2" = directory ] && [ ! -d "$1" ]; then
		refuse "The staged member $1 is not a directory, $NOT_APPLIED."
	elif [ "$2" = file ] && [ ! -f "$1" ]; then
		refuse "The staged member $1 is not a regular file, $NOT_APPLIED."
	fi
}
member "$PENDING/data" directory
member "$PENDING/data/PG_VERSION" file
member "$PENDING/keycloak-version" file
if [ -L "$DATA" ]; then
	refuse "The live sign-in data $DATA is a symbolic link, $NOT_APPLIED."
elif ! present "$DATA"; then
	refuse "The live sign-in data $DATA is missing, $NOT_APPLIED."
elif [ ! -d "$DATA" ]; then
	refuse "The live sign-in data $DATA is not a directory, $NOT_APPLIED."
fi

# --- 6. copy and swap ---------------------------------------------------------
# The data directory's own owner (data_owner, swap.sh), so no id is written
# here.
_owner=$(data_owner "$DATA") || copy_failed "reads the owner of $DATA"
# The directory itself is copied, not its entries, so its dotfiles come too.
cp -R -p "$PENDING/data" "$NEW" || copy_failed "copies the staged data into $NEW"
chown -R "$_owner" "$NEW" || copy_failed "gives $NEW the owner of $DATA"
chmod 0700 "$NEW" || copy_failed "sets $NEW to mode 0700"
sync || copy_failed "syncs $NEW to disk"
{ (: > "$SWAP") 2>/dev/null && chmod 600 "$SWAP" && sync; } \
	|| copy_failed "writes the evidence $SWAP"
mv -f "$DATA" "$OLD" || copy_failed "renames $DATA to $OLD"
mv -f "$NEW" "$DATA" \
	|| failed "Renaming the new copy $NEW to $DATA failed after the old data was moved to $OLD, so the restore is not yet applied. The next start of the sign-in database finishes it."

# --- 7 and 8. commit and clean up ---------------------------------------------
commit "The staged sign-in data from the backup is in place, so the sign-in database starts on it."
