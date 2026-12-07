#!/bin/sh
#
# gh-api-fetch.sh — one `gh api` call saved to a file, retried on failure.
# (geekdojo/geekdojo-brain#1013)
#
# Usage: sh scripts/gh-api-fetch.sh [--slurp] <out> <gh api argument>...
#
#   --slurp  the call is paginated: its pages are merged into one JSON array
#            with `jq -s 'add // []'`
#   <out>    the file the response is written to
#
# Why. cve-watch's OpenBao and identity steps fetch upstream advisories and
# releases with `gh api`. GitHub sometimes cancels the HTTP/2 stream mid-call
# ("stream error: stream ID 1; CANCEL; received from peer"), which failed the
# whole watch step (runs 42667326001 and 47711306541); the same commit was
# green minutes earlier. A cancelled stream is transient, so the call is tried
# up to three times. The next attempt is started by the failed one's exit
# status, never by a timer (ARCH-FACTS), as scripts/fetch-vendored.sh does.
#
# Each attempt writes to a temporary file beside <out>, and only a complete,
# successful attempt is moved into place, so a page list cut off part way is
# never kept or handed to a watch script. When every attempt fails, <out> is
# left absent (removed if it existed) and no temporary file remains.
#
# Exit status: 0 saved; 1 every attempt failed, with one ::error:: line on
# stderr; 2 a usage error. test/gh-api-fetch-test.sh covers every branch.

set -u

slurp=0
if [ "${1-}" = --slurp ]; then
	slurp=1
	shift
fi
if [ "$#" -lt 2 ]; then
	echo "usage: gh-api-fetch.sh [--slurp] <out> <gh api argument>..." >&2
	exit 2
fi
out=$1
shift

attempts=3

dir=$(dirname -- "$out")
raw=$(mktemp "$dir/.gh-api-fetch.XXXXXX") || exit 1
merged=$(mktemp "$dir/.gh-api-fetch.XXXXXX") || { rm -f "$raw"; exit 1; }
trap 'rm -f "$raw" "$merged"' EXIT
trap 'exit 1' HUP INT TERM

rm -f "$out"
n=1
while :; do
	if gh api "$@" >"$raw"; then
		if [ "$slurp" -eq 0 ]; then
			mv -f "$raw" "$out" && exit 0
		elif jq -s 'add // []' "$raw" >"$merged"; then
			mv -f "$merged" "$out" && exit 0
		fi
	fi
	if [ "$n" -ge "$attempts" ]; then
		echo "::error::Fetching gh api $* failed $attempts times; nothing was saved to $out." >&2
		exit 1
	fi
	echo "::warning::Fetching gh api $* failed (attempt $n of $attempts); retrying." >&2
	n=$((n + 1))
done
