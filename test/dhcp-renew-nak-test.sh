#!/bin/sh
#
# Tests for test/dhcp-renew-nak.sh — the check that systemd's DHCP client binds
# its BOUND/RENEWING UDP socket to INADDR_ANY, so it receives a DHCPNAK the
# server broadcasts while it renews (geekdojo/geekdojo-brain#1162).
#
# Why. The check guards the image's systemd patch 0002 against a Buildroot bump
# that brings the bug back with no patch for the new version. So it must tell
# the fixed shape (v258.7 with the patch) from the broken one (v258.7
# unpatched), read only client_enter_bound_now(), and fail, never pass, when it
# cannot decide. The fixtures below are cut-down copies of v258.7's
# client_enter_bound_now(). Whether the patch reaches the real source is the
# systemd-patches job in ci.yml.
#
# Run:  sh test/dhcp-renew-nak-test.sh
set -u

REPO=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
SCRIPT="$REPO/test/dhcp-renew-nak.sh"
[ -f "$SCRIPT" ] || { echo "missing: $SCRIPT" >&2; exit 2; }

TMP=$(mktemp -d)
trap 'chmod -R u+rw "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT

pass=0
fail=0
check() {
	if [ "$2" = "$3" ]; then pass=$((pass + 1)); else
		fail=$((fail + 1)); printf '  FAIL %s\n       want: %s\n       got:  %s\n' "$1" "$2" "$3" >&2
	fi
}
has() { case "$1" in *"$2"*) echo yes ;; *) echo no ;; esac; }
rc_of() { echo "${1##*|rc=}"; }
errors() { printf '%s\n' "${1%|rc=*}" | grep -c '^::error::'; }

# run [ARG...] — the check's output, then "|rc=<status>".
run() { _out=$(sh "$SCRIPT" "$@" 2>&1); printf '%s|rc=%s' "$_out" "$?"; }

CANNOT="so it cannot be decided whether the DHCP client receives a DHCPNAK while renewing. Upstream may have refactored it; re-check the source by hand."

# --- fixtures -----------------------------------------------------------------------
# v258.7 shape, unpatched: the socket is bound to the leased address.
cat > "$TMP/broken.c" <<'EOF'
static int client_enter_bound_now(sd_dhcp_client *client, int notify_event) {
        int r;

        assert(client);

        client_set_state(client, DHCP_STATE_BOUND);
        client->last_addr = client->lease->address;

        if (client->bootp) {
                client->fd = safe_close(client->fd);
        } else {
                r = dhcp_network_bind_udp_socket(client->ifindex, client->lease->address, client->port, client->ip_service_type);
                if (r < 0)
                        return log_dhcp_client_errno(client, r, "could not bind UDP socket: %m");

                close_and_replace(client->fd, r);
                client_initialize_io_events(client, client_receive_message_udp);
        }

        client_notify(client, notify_event);

        return 0;
}
EOF
# v258.7 with patch 0002: the socket is bound to INADDR_ANY.
sed 's/dhcp_network_bind_udp_socket(client->ifindex, client->lease->address,/dhcp_network_bind_udp_socket(client->ifindex, INADDR_ANY,/' \
	"$TMP/broken.c" > "$TMP/fixed.c"

# --- TC-1162-01: the patched shape passes ------------------------------------------
echo "== patched shape"
out=$(run "$TMP/fixed.c")
check "TC-1162-01 patched: exit 0" "0" "$(rc_of "$out")"
check "TC-1162-01 patched: no error" "0" "$(errors "$out")"
check "TC-1162-01 patched: one ok line naming the file" "1" "$(printf '%s\n' "${out%|rc=*}" | grep -c "^ok  $TMP/fixed.c: ")"
check "TC-1162-01 patched: the ok line" "yes" "$(has "$out" "ok  $TMP/fixed.c: client_enter_bound_now() binds its UDP socket to INADDR_ANY (line 12), so the DHCP client receives a DHCPNAK broadcast while it renews.")"

# --- TC-1162-02: the unpatched shape fails, naming file, function and bind ---------
echo "== unpatched shape"
out=$(run "$TMP/broken.c")
check "TC-1162-02 unpatched: exit 1" "1" "$(rc_of "$out")"
check "TC-1162-02 unpatched: one error" "1" "$(errors "$out")"
check "TC-1162-02 unpatched: the sentence names file, function and leased-address bind" "yes" "$(has "$out" "::error::dhcp-renew-nak: In $TMP/broken.c, client_enter_bound_now() binds its UDP socket to client->lease->address (dhcp_network_bind_udp_socket at line 12), not INADDR_ANY,")"
check "TC-1162-02 unpatched: no ok line" "no" "$(has "$out" "ok  ")"

# --- TC-1162-03: a call wrapped across lines is read to its ";" --------------------
echo "== wrapped call"
for shape in "INADDR_ANY" "client->lease->address"; do
	cat > "$TMP/wrapped.c" <<EOF
static int client_enter_bound_now(sd_dhcp_client *client, int notify_event) {
        int r;

        r = dhcp_network_bind_udp_socket(
                        client->ifindex,
                        $shape,
                        client->port,
                        client->ip_service_type);
        if (r < 0)
                return r;

        return 0;
}
EOF
	out=$(run "$TMP/wrapped.c")
	if [ "$shape" = "INADDR_ANY" ]; then
		check "TC-1162-03 wrapped INADDR_ANY: exit 0" "0" "$(rc_of "$out")"
		check "TC-1162-03 wrapped INADDR_ANY: ok line" "yes" "$(has "$out" "ok  $TMP/wrapped.c: client_enter_bound_now() binds its UDP socket to INADDR_ANY (line 4)")"
	else
		check "TC-1162-03 wrapped leased address: exit 1" "1" "$(rc_of "$out")"
		check "TC-1162-03 wrapped leased address: the sentence" "yes" "$(has "$out" "::error::dhcp-renew-nak: In $TMP/wrapped.c, client_enter_bound_now() binds its UDP socket to client->lease->address (dhcp_network_bind_udp_socket at line 4), not INADDR_ANY,")"
	fi
done

# --- TC-1162-04: only client_enter_bound_now() counts ------------------------------
echo "== scoping"
# Another function binds to INADDR_ANY; client_enter_bound_now() keeps the lease.
{
	cat <<'EOF'
static int client_open_other_socket(sd_dhcp_client *client) {
        return dhcp_network_bind_udp_socket(client->ifindex, INADDR_ANY, client->port, client->ip_service_type);
}

EOF
	cat "$TMP/broken.c"
} > "$TMP/other-fn.c"
out=$(run "$TMP/other-fn.c")
check "TC-1162-04 INADDR_ANY in another function: exit 1" "1" "$(rc_of "$out")"
check "TC-1162-04 INADDR_ANY in another function: the leased-address sentence" "yes" "$(has "$out" "::error::dhcp-renew-nak: In $TMP/other-fn.c, client_enter_bound_now() binds its UDP socket to client->lease->address (dhcp_network_bind_udp_socket at line 16), not INADDR_ANY,")"

# The only INADDR_ANY call follows client_enter_bound_now()'s closing column-0 "}".
# A check that read past the "}" would find it and exit 0.
cat > "$TMP/after.c" <<'EOF'
static int client_enter_bound_now(sd_dhcp_client *client, int notify_event) {
        client_notify(client, notify_event);
        return 0;
}

static int client_open_other_socket(sd_dhcp_client *client) {
        return dhcp_network_bind_udp_socket(client->ifindex, INADDR_ANY, client->port, client->ip_service_type);
}
EOF
out=$(run "$TMP/after.c")
check "TC-1162-04 INADDR_ANY only after the body: exit 1" "1" "$(rc_of "$out")"
check "TC-1162-04 INADDR_ANY only after the body: one error" "1" "$(errors "$out")"
check "TC-1162-04 INADDR_ANY only after the body: said as missing from the function" "yes" "$(has "$out" "::error::dhcp-renew-nak: The client_enter_bound_now() function in $TMP/after.c never calls dhcp_network_bind_udp_socket(), $CANNOT")"

# --- TC-1162-05: the function is absent (upstream's refactor) ----------------------
echo "== function absent"
sed 's/client_enter_bound_now(/client_enter_bound(/' "$TMP/fixed.c" > "$TMP/nofn.c"
: > "$TMP/empty.c"
for f in nofn empty; do
	out=$(run "$TMP/$f.c")
	check "TC-1162-05 $f: exit 1" "1" "$(rc_of "$out")"
	check "TC-1162-05 $f: one error" "1" "$(errors "$out")"
	check "TC-1162-05 $f: cannot be decided" "yes" "$(has "$out" "::error::dhcp-renew-nak: $TMP/$f.c has no client_enter_bound_now() function, $CANNOT")"
	check "TC-1162-05 $f: no ok line" "no" "$(has "$out" "ok  ")"
done

# --- TC-1162-06: the call is absent from the function ------------------------------
echo "== call absent"
sed 's/dhcp_network_bind_udp_socket(/client_open_udp_socket(/' "$TMP/fixed.c" > "$TMP/nocall.c"
out=$(run "$TMP/nocall.c")
check "TC-1162-06 no call: exit 1" "1" "$(rc_of "$out")"
check "TC-1162-06 no call: one error" "1" "$(errors "$out")"
check "TC-1162-06 no call: cannot be decided, naming the function" "yes" "$(has "$out" "::error::dhcp-renew-nak: The client_enter_bound_now() function in $TMP/nocall.c never calls dhcp_network_bind_udp_socket(), $CANNOT")"

# --- TC-1162-07: no input, or not a readable file (exit 2) -------------------------
echo "== bad input"
out=$(run)
check "TC-1162-07 no argument: exit 2" "2" "$(rc_of "$out")"
check "TC-1162-07 no argument: one error" "1" "$(errors "$out")"
check "TC-1162-07 no argument: said" "yes" "$(has "$out" "::error::dhcp-renew-nak: No input file was given. Usage: dhcp-renew-nak.sh <path to src/libsystemd-network/sd-dhcp-client.c>.")"
set -- "$TMP/no-such-file.c" "$TMP"
if [ "$(id -u)" -eq 0 ]; then
	echo "  skipped TC-1162-07 unreadable file: running as root, which can read any file"
else
	cp "$TMP/fixed.c" "$TMP/unreadable.c"
	chmod 000 "$TMP/unreadable.c"
	set -- "$@" "$TMP/unreadable.c"
fi
for bad in "$@"; do
	out=$(run "$bad")
	check "TC-1162-07 $bad: exit 2" "2" "$(rc_of "$out")"
	check "TC-1162-07 $bad: one error" "1" "$(errors "$out")"
	check "TC-1162-07 $bad: said" "yes" "$(has "$out" "::error::dhcp-renew-nak: The input $bad is not a readable file, so it cannot be checked.")"
done

echo "dhcp-renew-nak: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
