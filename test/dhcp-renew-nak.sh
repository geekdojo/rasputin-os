#!/bin/sh
#
# dhcp-renew-nak.sh — check that systemd's DHCP client binds its BOUND/RENEWING
# UDP socket to INADDR_ANY, so it receives a DHCPNAK the server broadcasts while
# it renews (geekdojo/geekdojo-brain#1162).
#
#   usage: test/dhcp-renew-nak.sh <path to src/libsystemd-network/sd-dhcp-client.c>
#
# WHY. systemd up to v262 binds that socket to the leased address. A server
# refusing a renewal (for example after the owner reserves another address for
# the node) broadcasts the DHCPNAK (RFC 2131 section 4.1), which a socket bound
# to a unicast address never receives, so the node keeps its old address until
# T2, hours later. Upstream fixed it in a36c078fa1fd (first in v263-rc1); the
# image carries an adapted backport as
# board/rasputin/common/patches/systemd/258.12/0002-*.patch. That directory
# stops applying silently once the pin leaves 258.12, and 258.8 to 258.12 and
# 262.2 lack the fix, so CI runs this check on the systemd source each defconfig's
# Buildroot actually builds, after patching.
#
# The property, read from the source: inside client_enter_bound_now(), the
# first dhcp_network_bind_udp_socket( call, read up to its ";", has INADDR_ANY
# as its second argument. The function body runs from its
# "static int client_enter_bound_now(" line to the first "}" in column 0.
#
# Exit 0: the property holds. Exit 1: it does not, or it cannot be decided (the
# function or the call is missing, as after upstream's refactor) — never a pass
# by default. Exit 2: no input, or an input that is not a readable file.
set -u

NAME=dhcp-renew-nak
FILE="${1:-}"
CANNOT="so it cannot be decided whether the DHCP client receives a DHCPNAK while renewing. Upstream may have refactored it; re-check the source by hand."

if [ -z "$FILE" ]; then
	echo "::error::$NAME: No input file was given. Usage: dhcp-renew-nak.sh <path to src/libsystemd-network/sd-dhcp-client.c>."
	exit 2
fi
if [ ! -f "$FILE" ] || [ ! -r "$FILE" ]; then
	echo "::error::$NAME: The input $FILE is not a readable file, so it cannot be checked."
	exit 2
fi

# One line: "<found> <call line> <terminated> <second argument>". The call line
# is 0 for a call not in the body; terminated is 1 once its ";" was read.
if ! found=$(awk '
	!seen && /^static int client_enter_bound_now\(/ { in_fn = 1; seen = 1; next }
	in_fn && /^}/ { in_fn = 0; done = 1 }
	in_fn && !done && !call && index($0, "dhcp_network_bind_udp_socket(") {
		call = NR; open = 1
		buf = substr($0, index($0, "dhcp_network_bind_udp_socket(") + length("dhcp_network_bind_udp_socket("))
		if (index(buf, ";")) open = 0
		next
	}
	in_fn && !done && open { buf = buf " " $0; if (index($0, ";")) open = 0 }
	END {
		arg = ""
		if (call && !open) {
			buf = substr(buf, 1, index(buf, ";") - 1)
			depth = 1; n = 1; cur = ""
			for (i = 1; i <= length(buf) && depth > 0; i++) {
				c = substr(buf, i, 1)
				if (c == "(") depth++
				else if (c == ")") { depth--; if (depth == 0) break }
				else if (c == "," && depth == 1) { if (n == 2) break; n++; cur = ""; continue }
				if (n == 2) cur = cur c
			}
			gsub(/^[ \t]+|[ \t]+$/, "", cur)
			gsub(/[ \t]+/, " ", cur)
			if (n == 2) arg = cur
		}
		printf "%d %d %d %s\n", seen, call, (call && !open), arg
	}
' "$FILE"); then
	echo "::error::$NAME: The input $FILE could not be read by awk, so it cannot be checked."
	exit 2
fi
seen=${found%% *}
rest=${found#* }
call_line=${rest%% *}
rest=${rest#* }
terminated=${rest%% *}
arg=${rest#* }

if [ "$seen" -eq 0 ]; then
	echo "::error::$NAME: $FILE has no client_enter_bound_now() function, $CANNOT"
	exit 1
fi
if [ "$call_line" -eq 0 ]; then
	echo "::error::$NAME: The client_enter_bound_now() function in $FILE never calls dhcp_network_bind_udp_socket(), $CANNOT"
	exit 1
fi
if [ "$terminated" -eq 0 ] || [ -z "$arg" ]; then
	echo "::error::$NAME: The dhcp_network_bind_udp_socket() call at line $call_line of client_enter_bound_now() in $FILE has no readable second argument before its \";\", $CANNOT"
	exit 1
fi
if [ "$arg" != "INADDR_ANY" ]; then
	echo "::error::$NAME: In $FILE, client_enter_bound_now() binds its UDP socket to $arg (dhcp_network_bind_udp_socket at line $call_line), not INADDR_ANY, so the DHCP client misses a DHCPNAK the server broadcasts while it renews and keeps its old address until T2."
	exit 1
fi
echo "ok  $FILE: client_enter_bound_now() binds its UDP socket to INADDR_ANY (line $call_line), so the DHCP client receives a DHCPNAK broadcast while it renews."
