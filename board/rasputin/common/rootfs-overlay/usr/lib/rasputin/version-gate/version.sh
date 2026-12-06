#!/bin/sh
#
# version.sh — the version tests the start-time version gates share: the
# secrets store's (store-rollback/rasputin-store-rollback.sh,
# geekdojo/geekdojo-brain#801) and the identity service's
# (identity/rasputin-identity-rollback.sh, #1009). Sourced, never run. Moved
# unchanged out of rasputin-store-rollback.sh, so both gates parse, compare
# and write a version the same way.
#
#   valid_version STRING
#       True when STRING is X.Y.Z, each component 1 to 9 decimal digits.
#   part_cmp A B
#       Prints newer, older or equal for one component, or error.
#   ver_cmp A B
#       Prints whether version A is newer, older or equal to B, or error.
#   write_version FILE TMP VALUE
#       FILE holds the one line VALUE, at 0600, through TMP, mv and sync.
#       Returns 1 on any failure, with TMP removed.

# valid_version STRING — STRING is X.Y.Z, each 1 to 9 decimal digits. A
# second line, a sign, a v prefix or a fourth component is refused.
valid_version() {
	case "$1" in
		'' | *[!0-9.]* | .* | *. | *..*) return 1 ;;
	esac
	_vv_ifs=$IFS
	IFS=.
	# shellcheck disable=SC2086 # split on the dots, on purpose; digits only
	set -- $1
	IFS=$_vv_ifs
	[ "$#" -eq 3 ] || return 1
	for _vv_c in "$@"; do
		[ "${#_vv_c}" -le 9 ] || return 1
	done
	return 0
}

# part_cmp A B — newer, older or equal for one component; error when the
# test itself fails, so nothing undecided reads as equal.
part_cmp() {
	if [ "$1" -gt "$2" ] 2>/dev/null; then
		echo newer
	elif [ "$1" -lt "$2" ] 2>/dev/null; then
		echo older
	elif [ "$1" -eq "$2" ] 2>/dev/null; then
		echo equal
	else
		echo error
	fi
}

# ver_cmp A B — whether version A is newer, older or equal to B, or error.
# Both have passed valid_version.
ver_cmp() {
	_vc_ifs=$IFS
	IFS=.
	# shellcheck disable=SC2086 # split on the dots, on purpose; digits only
	set -- $1 $2
	IFS=$_vc_ifs
	[ "$#" -eq 6 ] || { echo error; return 0; }
	for _vc_r in "$(part_cmp "$1" "$4")" "$(part_cmp "$2" "$5")" "$(part_cmp "$3" "$6")"; do
		[ "$_vc_r" = equal ] || { echo "$_vc_r"; return 0; }
	done
	echo equal
}

# write_version FILE TMP VALUE — FILE holds the one line VALUE, through TMP,
# mv and sync. A FILE already holding VALUE is left alone. Returns 1 on any
# failure, with TMP removed. A subshell for the redirection, because a failed
# redirection on a special built-in ends a non-interactive shell.
write_version() {
	if [ -f "$1" ] && [ "$(cat "$1" 2>/dev/null)" = "$3" ]; then
		return 0
	fi
	if ! { rm -f "$2" && (printf '%s\n' "$3" > "$2") && chmod 600 "$2" && mv -f "$2" "$1" && sync; } 2>/dev/null; then
		rm -f "$2" 2>/dev/null
		return 1
	fi
	return 0
}
