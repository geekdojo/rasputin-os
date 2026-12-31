#!/bin/sh
#
# unit-directives.sh — read a systemd unit file as one line per directive.
# Sourced, never run (geekdojo/geekdojo-brain#757, F-757-05). The static unit
# tests share it: test/store-unit-test.sh, test/seal-key-test.sh and
# test/api-store-wiring-test.sh.
#
#   directives UNIT
#       Prints one "Section|Key=Value" line per directive in UNIT: comments
#       and blank lines dropped, surrounding whitespace trimmed, the section
#       the directive sits in before the bar.
#
#   values D SECTION KEY
#       Prints every value KEY has in SECTION of D, one per line, where D is
#       the output of directives.
#
#   words D SECTION KEY
#       Prints the whitespace-separated words of every KEY in SECTION of D,
#       one per line.
#
#   span_seconds SPAN
#       Prints SPAN, a systemd time span such as 90s, 6min or "1min 30s", in
#       whole seconds. A bare number is seconds, as for TimeoutStartSec=.
#       Prints nothing and returns 1 for anything else, including an empty
#       span, infinity and units below a second.

directives() {
	awk '
		{ sub(/^[ \t]+/, ""); sub(/[ \t]+$/, "") }
		/^$/ || /^[#;]/ { next }
		/^\[.*\]$/ { sect = substr($0, 2, length($0) - 2); next }
		{ print sect "|" $0 }
	' "$1"
}

values() { printf '%s\n' "$1" | sed -n "s/^$2|$3=//p"; }

words() { values "$1" "$2" "$3" | tr ' \t' '\n\n' | sed '/^$/d'; }

span_seconds() {
	printf '%s\n' "$1" | awk '
		{
			n = split($0, t, /[ \t]+/); total = 0; seen = 0
			for (i = 1; i <= n; i++) {
				if (t[i] == "") continue
				if (!match(t[i], /^[0-9]+/)) exit 1
				v = substr(t[i], 1, RLENGTH); u = substr(t[i], RLENGTH + 1)
				if (u == "" || u == "s" || u == "sec") m = 1
				else if (u == "m" || u == "min") m = 60
				else if (u == "h" || u == "hr") m = 3600
				else exit 1
				total += v * m; seen = 1
			}
			if (!seen) exit 1
			print total
		}
		END { if (NR == 0) exit 1 }
	'
}
