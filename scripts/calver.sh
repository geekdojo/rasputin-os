#!/bin/sh
#
# calver.sh — the CalVer ranking the repo's version checks share. Sourced,
# never run. Extracted from scripts/security-floor.sh (geekdojo/geekdojo-brain
# #772), which sources it, so test/ssh-guard-test.sh's agent-pin floor
# (geekdojo/geekdojo-brain#1299) ranks versions with the same code rather than
# a second copy. test/security-floor-test.sh is the proof that the ranking is
# unchanged by the move.
#
#   is_calver V
#       Succeeds when V is YYYY.M[M].PATCH with an optional -dev.N suffix.
#   cmp_num A B
#       Prints -1, 0 or 1 as the number A is below, equal to or above B.
#   above A B
#       Succeeds when version A ranks strictly above version B. Both must
#       already pass is_calver.
#
# Ranking matches rasputin-control-plane releases.Compare: YYYY, MM and PATCH
# compare as numbers, in that order (so 2026.09 < 2026.10 and 2026.10.9 <
# 2026.10.10); for the same base, a stable version outranks any -dev.N, and a
# higher N is newer. No shell arithmetic is used: $((09)) is an octal error in
# dash, while test(1)'s -lt and -gt read 09 as decimal nine in dash, bash and
# busybox ash, so each field is compared with test(1).

is_calver() {
	printf '%s\n' "$1" | grep -Eqx '[0-9]{4}\.[0-9]{1,2}\.[0-9]+(-dev\.[0-9]+)?'
}

cmp_num() {
	_a=$1 _b=$2
	if [ "$_a" -lt "$_b" ]; then
		printf '%s' -1
	elif [ "$_a" -gt "$_b" ]; then
		printf '%s' 1
	else
		printf '%s' 0
	fi
}

above() {
	_va=${1%%-dev.*} _vb=${2%%-dev.*}
	# Base fields, left to right: the first that differs decides.
	_ra=$_va _rb=$_vb
	for _i in 1 2 3; do
		_fa=${_ra%%.*} _fb=${_rb%%.*}
		_ra=${_ra#*.} _rb=${_rb#*.}
		case "$(cmp_num "$_fa" "$_fb")" in
			1) return 0 ;;
			-1) return 1 ;;
		esac
	done
	# Same base. Stable outranks dev; two devs compare by N.
	case "$1" in *-dev.*) _da=${1##*-dev.} ;; *) _da="" ;; esac
	case "$2" in *-dev.*) _db=${2##*-dev.} ;; *) _db="" ;; esac
	if [ -z "$_da" ]; then
		[ -n "$_db" ]
		return
	fi
	[ -n "$_db" ] || return 1
	[ "$(cmp_num "$_da" "$_db")" = 1 ]
}
