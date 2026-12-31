#!/bin/sh
#
# security-floor.sh FILE RELEASE_VERSION
#
# Prints the security floor a release's manifest.json carries, read from FILE
# (the repo's security-floor.txt), or nothing when FILE is empty or absent.
# (geekdojo/geekdojo-brain#772)
#
# The floor is the oldest Rasputin OS version that carries every fix for a
# reachable critical or high advisory. A control plane raises a security alert
# for every node older than it, so a floor that is wrong strands every cluster
# that reads it:
#   - a value that is not CalVer cannot be read by the control plane;
#   - a floor that ranks above this release's own version names a version this
#     release does not reach, so installing it would never clear the alert.
# Both are refused here, before anything is signed or published.
#
# Ranking matches rasputin-control-plane releases.Compare, through
# scripts/calver.sh: YYYY, MM and PATCH compare as numbers, in that order; for
# the same base, a stable version outranks any -dev.N, and a higher N is newer.
#
# Exit status:
#   0  FILE empty or absent (no output), or the floor is printed on stdout
#   1  the floor is not CalVer, or ranks above RELEASE_VERSION (stderr names it)
#   2  usage error, or RELEASE_VERSION is not CalVer
#
# test/security-floor-test.sh covers every status.
set -eu

fail() {
	_status=$1
	shift
	printf '::error::security-floor: %s\n' "$*" >&2
	exit "$_status"
}

[ "$#" -eq 2 ] || fail 2 "usage: security-floor.sh FILE RELEASE_VERSION"
file=$1
release=$2

# The ranking (is_calver, cmp_num, above) lives in scripts/calver.sh, shared
# with test/ssh-guard-test.sh's agent-pin floor (geekdojo/geekdojo-brain#1299).
# shellcheck source=scripts/calver.sh
. "$(dirname "$0")/calver.sh"

is_calver "$release" || fail 2 "release version '$release' is not CalVer (YYYY.MM.PATCH or YYYY.MM.PATCH-dev.N)"

[ -f "$file" ] || exit 0
# The file holds one version or nothing; surrounding whitespace and a trailing
# newline are not part of it. Anything else on another line makes the value
# non-CalVer, and is refused rather than half-read.
floor=$(tr -d ' \t\r\n' < "$file")
[ -n "$floor" ] || exit 0

is_calver "$floor" || fail 1 "$file: floor '$floor' is not CalVer (YYYY.MM.PATCH or YYYY.MM.PATCH-dev.N)"
if above "$floor" "$release"; then
	fail 1 "$file: floor '$floor' ranks above this release's own version '$release'; a floor names a version this release reaches"
fi
printf '%s\n' "$floor"
