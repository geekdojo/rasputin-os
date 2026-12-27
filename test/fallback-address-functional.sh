#!/bin/sh
# Functional test for the controlplane fallback address, against REAL
# systemd-networkd 258.11 -- the nearest Fedora 43 build to the 258.12 that
# Buildroot 2026.08.3 builds into the image -- and the real units from the rootfs overlay.
#
# Why this exists next to fallback-address-test.sh. That suite pins the
# script's decisions with stubs. It cannot show what #427 was about: what
# networkd, the kernel and systemd's path units actually do when a lease turns
# up after the boot-time decision. This test boots systemd in a privileged
# container with no network of its own, gives it one veth link, and puts a
# dnsmasq DHCP server on the far end, in a network namespace, when the scenario
# calls for one.
#
# Scenarios, each in a fresh container:
#   a  no DHCP at all          -> the link ends on 192.168.1.2/24 and nothing else
#   b  DHCP already serving    -> exactly one address, and it is the DHCP lease
#   c  DHCP arrives late (#427) -> .2 first; once the lease exists, exactly one
#                                 address, the DHCP one
#   d  after c, a carrier flap -> .2 does not come back when the lease does
#
# And the controlplane's mDNS hold (geekdojo/geekdojo-brain#1137), against real
# resolved 258.11 too, with the image's mDNS drop-in, hostname unit and script,
# node-id.sh and rasputin-mdns-hold.service, a controlplane node.env for cluster
# c1137, and tcpdump on the LAN side of the link from when it comes up:
#   e  slow DHCP, no hold      -> the harness sees the bug: c1137.local A 169.254.x
#   f  slow DHCP (the race)    -> the hostname is set without waiting for the hold;
#                                 nothing carries c1137.local at 169.254 or .2;
#                                 the lease address is announced and answers
#   g  no DHCP, 15 s bound     -> silent during the hold; then the name answers
#                                 at .2 and/or 169.254, with the bound warning
#   h  DHCP already serving    -> only the lease is announced; settled follows
#                                 networkd's lease line within 5 s
#   i  lease after the bound   -> one address at the end, the lease, and the
#                                 only answer to a unicast query; no announcement
#                                 is expected (resolved 258.11 sends none for a
#                                 lease added while the name is established)
#   j  fail-open: SIGKILL, networkd masked, RuntimeMaxSec -> mDNS ends up on
#
# The mDNS answers are read with a unicast query to the controlplane's own
# address on port 5353 (`dig @<address> -p 5353`): resolved answers a query from
# an on-link address directly, and dig drops that unicast reply when the query
# went to 224.0.0.251, so a multicast-addressed dig never reports an answer.
#
# Needs: docker, with privileged containers. Linux runner or Docker Desktop.
# Run:   sh test/fallback-address-functional.sh
#
# Every wait below has a deadline and fails naming the fact that never became
# true. The deadlines bound the test; the units under test use none.
set -u

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
OVERLAY="$ROOT/board/rasputin/common/rootfs-overlay"
IMAGE=rasputin-fallback-functional:f43-networkd-resolved-258.11
LINK=en0test
FALLBACK=192.168.1.2/24
DEADLINE="${FALLBACK_TEST_DEADLINE:-90}"

command -v docker >/dev/null 2>&1 || { echo "docker not found - this test needs docker with privileged containers"; exit 1; }

fails=0
check() {
	if [ "$2" = "0" ]; then printf '  ok   %s\n' "$1"
	else printf '  FAIL %s\n       %s\n' "$1" "${3:-}"; fails=$((fails + 1)); fi
}

# The image runs systemd 258.12, which Fedora 43 never built; its last 258.x
# update is 258.11, one stable patch below, so networkd's lease-file and reload
# behaviour here is the nearest build to the image's (a stated gap). The f43
# repos may move past 258.11, so the exact build comes from
# Fedora's updates-archive repo (fedora-repos-archive), which keeps every
# update build f43 has shipped. It is an ordinary dnf repo with gpgcheck=1, so
# the packages are verified against Fedora's signing keys; installing koji
# URLs directly, as this used to, skips that (dnf's localpkg_gpgcheck is 0)
# and failed CI outright while koji was down for Fedora infrastructure
# maintenance (2026-10-02, fedora-infrastructure ticket #13500). The build
# fails loudly if that exact version is no longer installable.
echo "building test image ($IMAGE)"
docker build -q -t "$IMAGE" - >/dev/null <<'DOCKERFILE' || { echo "FAILED: could not build the test image"; exit 1; }
FROM fedora:43
RUN dnf -y install --setopt=install_weak_deps=False fedora-repos-archive \
 && dnf -y install --setopt=install_weak_deps=False \
      systemd-258.11-1.fc43 systemd-libs-258.11-1.fc43 \
      systemd-shared-258.11-1.fc43 systemd-pam-258.11-1.fc43 \
      systemd-networkd-258.11-1.fc43 systemd-udev-258.11-1.fc43 \
      systemd-resolved-258.11-1.fc43 \
      dnsmasq iproute util-linux procps-ng tcpdump bind-utils \
 && test "$(rpm -q --qf '%{VERSION}' systemd-networkd)" = 258.11 \
 && test "$(rpm -q --qf '%{VERSION}' systemd-resolved)" = 258.11 \
 && dnf clean all \
 && systemctl enable systemd-networkd.service systemd-resolved.service \
 && systemctl mask systemd-homed.service systemd-userdbd.service \
      dnf-makecache.timer systemd-networkd-wait-online.service
STOPSIGNAL SIGRTMIN+3
CMD ["/usr/sbin/init"]
DOCKERFILE
# wait-online is masked: this test starts the units by hand once the link is up,
# so network-online.target has nothing to wait for. The ordering it gives at boot
# is not what is under test; the lease race is.

CID=""
cleanup() { [ -n "$CID" ] && docker rm -f "$CID" >/dev/null 2>&1; CID=""; }
trap cleanup EXIT INT TERM

inside() { docker exec "$CID" sh -c "$*"; }

# wait_for "what should become true" 'shell condition run inside the container'
wait_for() {
	i=0
	while [ "$i" -lt "$DEADLINE" ]; do
		inside "$2" >/dev/null 2>&1 && return 0
		sleep 1
		i=$((i + 1))
	done
	echo "  DEADLINE: after ${DEADLINE}s, still not true: $1"
	return 1
}

addrs() { inside "ip -4 -o addr show dev $LINK scope global | awk '{print \$4}' | sort | tr '\n' ' '"; }

# boot [cp]: a fresh container with the link set up. With "cp", the
# controlplane's mDNS pieces are installed first and tcpdump captures mDNS on
# the LAN side from the moment the link comes up.
boot() {
	cleanup
	CP="${1:-}"
	CID=$(docker run -d --privileged --cgroupns=private --network none \
		--tmpfs /run --tmpfs /run/lock --tmpfs /tmp \
		-v "$OVERLAY:/overlay:ro" "$IMAGE") || { echo "FAILED: could not start container"; exit 1; }
	wait_for "systemd is running in the container" \
		's=$(systemctl is-system-running 2>/dev/null); [ "$s" = running ] || [ "$s" = degraded ]' || return 1
	# Install exactly what the image installs for this feature.
	inside '
		set -e
		install -D -m 0755 /overlay/usr/lib/rasputin/netfallback/rasputin-fallback-address.sh /usr/lib/rasputin/netfallback/rasputin-fallback-address.sh
		for u in rasputin-fallback-address.service rasputin-fallback-address-release.path rasputin-fallback-address-release.service; do
			install -m 0644 /overlay/etc/systemd/system/$u /etc/systemd/system/$u
		done
		install -D -m 0644 /overlay/etc/systemd/network/20-wired.network /etc/systemd/network/20-wired.network
		mkdir -p /var/lib/rasputin && touch /var/lib/rasputin/role.controlplane
		if [ "'"$CP"'" = cp ]; then
			install -D -m 0644 /overlay/etc/systemd/resolved.conf.d/10-rasputin-mdns.conf /etc/systemd/resolved.conf.d/10-rasputin-mdns.conf
			install -D -m 0755 /overlay/usr/lib/rasputin/hostname/rasputin-hostname.sh /usr/lib/rasputin/hostname/rasputin-hostname.sh
			install -D -m 0644 /overlay/usr/lib/rasputin/node-id/node-id.sh /usr/lib/rasputin/node-id/node-id.sh
			for u in rasputin-hostname.service rasputin-mdns-hold.service; do
				install -m 0644 /overlay/etc/systemd/system/$u /etc/systemd/system/$u
			done
			printf "RASPUTIN_NODE_ROLE=controlplane\nRASPUTIN_CLUSTER_ID=c1137\n" > /var/lib/rasputin/node.env
			systemctl restart systemd-resolved.service
		fi
		systemctl daemon-reload
		networkctl reload
		# One wired link; its peer lives in the "lan" namespace where a DHCP
		# server can be started and stopped.
		ip netns add lan
		ip link add '"$LINK"' type veth peer name lan0
		ip link set lan0 netns lan
		ip -n lan link set lo up
		ip -n lan addr add 192.168.1.1/24 dev lan0
		ip -n lan link set lan0 up
		if [ "'"$CP"'" = cp ]; then
			# tcpdump cannot open a link that is down, so it starts just after
			# lan0 comes up. Nothing carries the cluster name yet: the hostname
			# is set later, by the scenario. setsid: a plain & dies with this
			# docker exec session. --immediate-mode: without it libpcap hands
			# packets over in blocks, up to a second late, so a check that
			# reads the capture just after an answer can miss the packets.
			setsid -f ip netns exec lan tcpdump -i lan0 -n -U --immediate-mode -w /tmp/mdns.pcap udp port 5353 >/dev/null 2>&1
			for _ in 1 2 3 4 5 6 7 8 9 10; do [ -e /tmp/mdns.pcap ] && break; sleep 0.5; done
			pgrep -x tcpdump >/dev/null || { echo "tcpdump is not capturing"; exit 1; }
		fi
	' || { echo "FAILED: container setup"; return 1; }
	wait_for "networkd manages $LINK and it has carrier" \
		"[ \"\$(cat /sys/class/net/$LINK/carrier 2>/dev/null)\" = 1 ] && networkctl status $LINK 2>/dev/null | grep -Eq 'State: .*(degraded|routable|carrier).*\\((configured|configuring)\\)'"
}

dhcp_start() {
	inside 'ip netns exec lan dnsmasq --port=0 --interface=lan0 --bind-interfaces \
		--dhcp-range=192.168.1.100,192.168.1.249,255.255.255.0,12h \
		--dhcp-leasefile=/tmp/dnsmasq.leases --pid-file=/run/dnsmasq-lan.pid'
}

# The boot sequence, in the image's order: the path unit is enabled from
# multi-user.target, the apply unit runs once the link is online.
start_units() {
	inside 'systemctl start rasputin-fallback-address-release.path && systemctl start rasputin-fallback-address.service'
}

lease_file() { echo "[ -n \"\$(ls /run/systemd/netif/leases/ 2>/dev/null)\" ]"; }
in_pool() { case "$1" in 192.168.1.1[0-9][0-9]/24\ |192.168.1.2[0-4][0-9]/24\ ) return 0 ;; esac; return 1; }

# --- a. no DHCP --------------------------------------------------------------
echo "a. no DHCP server: the controlplane takes $FALLBACK"
if boot; then
	start_units
	wait_for "$FALLBACK on $LINK" "ip -4 -o addr show dev $LINK | grep -qF ' $FALLBACK '"
	a=$(addrs)
	check "exactly one global address, and it is $FALLBACK" "$([ "$a" = "$FALLBACK " ] && echo 0 || echo 1)" "got: $a"
	check "no lease file exists" "$(inside "$(lease_file)" && echo 1 || echo 0)"
	check "the release path unit is waiting" "$([ "$(inside 'systemctl is-active rasputin-fallback-address-release.path')" = active ] && echo 0 || echo 1)"
	check "the release service has not run" \
		"$([ "$(inside 'systemctl show -P ActiveState rasputin-fallback-address-release.service')" = inactive ] && echo 0 || echo 1)"
else
	check "scenario a set up" 1
fi

# --- b. DHCP already serving ---------------------------------------------------
echo "b. DHCP already serving: one address, the lease"
if boot; then
	dhcp_start
	start_units
	wait_for "a DHCP lease on $LINK and no fallback" \
		"$(lease_file) && ! ip -4 -o addr show dev $LINK | grep -qF ' $FALLBACK ' && ip -4 -o addr show dev $LINK scope global | grep -q ' 192\\.168\\.1\\.'"
	a=$(addrs)
	check "exactly one global address, from the DHCP pool" "$(in_pool "$a" && echo 0 || echo 1)" "got: $a"
	check "no fallback drop-in" "$(inside 'test -e /run/systemd/network/20-wired.network.d/50-rasputin-fallback.conf' && echo 1 || echo 0)"
else
	check "scenario b set up" 1
fi

# --- c. the #427 race: DHCP arrives after the decision ---------------------------
echo "c. the #427 race: the lease arrives after the fallback was applied"
if boot; then
	start_units
	if wait_for "$FALLBACK applied before any DHCP server exists" "ip -4 -o addr show dev $LINK | grep -qF ' $FALLBACK '"; then
		dhcp_start
		wait_for "the lease replaces the fallback" \
			"$(lease_file) && ! ip -4 -o addr show dev $LINK | grep -qF ' $FALLBACK ' && ip -4 -o addr show dev $LINK scope global | grep -q ' 192\\.168\\.1\\.'"
		a=$(addrs)
		check "exactly one global address, from the DHCP pool" "$(in_pool "$a" && echo 0 || echo 1)" "got: $a"
		check "the drop-in is gone" "$(inside 'test -e /run/systemd/network/20-wired.network.d/50-rasputin-fallback.conf' && echo 1 || echo 0)"
		check "the release service ran and stays active" \
			"$([ "$(inside 'systemctl show -P ActiveState rasputin-fallback-address-release.service')" = active ] && echo 0 || echo 1)" \
			"$(inside 'journalctl -b -u rasputin-fallback-address-release.service --no-pager | tail -20')"

		# --- d. carrier flap: networkd re-configures the link from its loaded
		# config. If the release had skipped the reload, .2 would come back here.
		echo "d. a carrier flap after the release does not bring $FALLBACK back"
		inside "ip -n lan link set lan0 down"
		wait_for "networkd drops the lease on carrier loss" "! $(lease_file)"
		inside "ip -n lan link set lan0 up"
		wait_for "a new lease after carrier returns" \
			"$(lease_file) && ip -4 -o addr show dev $LINK scope global | grep -q ' 192\\.168\\.1\\.'"
		a=$(addrs)
		check "still exactly one global address, from the DHCP pool" "$(in_pool "$a" && echo 0 || echo 1)" "got: $a"
	else
		check "scenario c: fallback applied" 1
	fi
else
	check "scenario c set up" 1
fi

# --- the mDNS hold (geekdojo/geekdojo-brain#1137) ------------------------------
HOLD=rasputin-mdns-hold.service
NAME=c1137.local

# Every decoded mDNS packet in the capture, one per line, prefixed with its
# epoch time. Queries count too: a probe carries the address it claims.
decode() { inside "tcpdump -n -tt -vv -r /tmp/mdns.pcap 2>/dev/null" | awk '/^[0-9]+\.[0-9]+ IP / { t = $1; next } { print t " " $0 }'; }
# Lines naming $NAME with an A record at the address pattern $1.
a_lines() { decode | grep -E "c1137\\.local\\. [^,]*A $1([^0-9]|\$)"; }
# A "no packet carries" check means something only while the capture runs.
capturing() { inside 'pgrep -x tcpdump >/dev/null'; }
LL_RE='169\.254\.[0-9]+\.[0-9]+'
FB_RE='192\.168\.1\.2'
ll_on_link() { echo "ip -4 -o addr show dev $LINK | grep -q ' inet 169\\.254\\.'"; }
# The A records the controlplane answers for $NAME, asked at address $1.
answers() { inside "ip netns exec lan dig @$1 -p 5353 $NAME A +short +time=2 +tries=1 2>/dev/null" | sort | tr '\n' ' '; }
lease_addr() { addrs | tr ' ' '\n' | grep -E '^192\.168\.1\.(1[0-9][0-9]|2[0-4][0-9])/24$' | head -n 1 | sed 's|/24||'; }
link_mdns() { inside "sed -n 's/^MDNS=//p' /run/systemd/netif/links/\$(cat /sys/class/net/$LINK/ifindex)"; }
unit_show() { inside "systemctl show -P $2 $1"; }
unix_ts() { inside "systemctl show --timestamp=unix -P $2 $1" | tr -d '@'; }
hold_journal() { inside "journalctl -b -u $HOLD --no-pager -o cat"; }
# The hold and the hostname started together, as at boot: one transaction, so
# Before= orders them, and systemctl returns once both start jobs are done.
start_hold() { inside "systemctl start $HOLD rasputin-hostname.service"; }
hold_drop_in() {
	inside "mkdir -p /run/systemd/system/$HOLD.d && printf '[Service]\\n%s\\n' '$1' > /run/systemd/system/$HOLD.d/50-test.conf && systemctl daemon-reload"
}
hold_ended() { echo "[ \"\$(systemctl show -P ActiveState $HOLD)\" != active ] && [ \"\$(systemctl show -P ActiveState $HOLD)\" != deactivating ]"; }

# --- e. TC-1137-15: without the hold the harness sees the bug ------------------
echo "e. slow DHCP with origin/main's units (no hold): $NAME is announced at 169.254.x"
if boot cp; then
	inside "systemctl start rasputin-hostname.service"
	if wait_for "$NAME announced at a 169.254 address" "tcpdump -n -vv -r /tmp/mdns.pcap 2>/dev/null | grep -Eq 'c1137\\.local\\. [^,]*A $LL_RE'"; then
		check "TC-1137-15 the capture shows $NAME A 169.254.x" 0
		echo "       $(a_lines "$LL_RE" | head -n 1)"
	else
		check "TC-1137-15 the capture shows $NAME A 169.254.x" 1 "$(decode | tail -20)"
	fi
else
	check "scenario e set up" 1
fi

# --- f. TC-1137-14: the #1137 race, with the hold ------------------------------
echo "f. slow DHCP with the hold: $NAME is never announced at 169.254 or .2"
if boot cp; then
	start_hold
	hold_on=$(unit_show $HOLD ActiveState); host=$(inside 'cat /proc/sys/kernel/hostname')
	t_hold=$(unix_ts $HOLD ActiveEnterTimestamp); t_host=$(unix_ts rasputin-hostname.service ActiveEnterTimestamp)
	check "TC-1137-14 hostname c1137 is set while the hold is still waiting" \
		"$([ "$host" = c1137 ] && [ "$hold_on" = active ] && echo 0 || echo 1)" "hostname=$host hold=$hold_on"
	check "TC-1137-14 hostname set within 2 s of the hold going active" \
		"$([ -n "$t_hold" ] && [ -n "$t_host" ] && [ $((t_host - t_hold)) -le 2 ] && echo 0 || echo 1)" "hold=$t_hold hostname=$t_host"
	if wait_for "the 169.254 address appears" "$(ll_on_link)"; then
		start_units
		wait_for "$FALLBACK applied" "ip -4 -o addr show dev $LINK | grep -qF ' $FALLBACK '"
		dhcp_start
		wait_for "the hold has ended" "$(hold_ended)"
		lease=$(lease_addr)
		wait_for "$NAME announced at the lease $lease" \
			"tcpdump -n -vv -r /tmp/mdns.pcap 2>/dev/null | grep -Eq 'c1137\\.local\\. [^,]*A ${lease:-none}([^0-9]|\$)'"
		check "TC-1137-14 the hold ended on the fact" "$(hold_journal | grep -q '^rasputin-fallback-address: address settled' && echo 0 || echo 1)" "$(hold_journal)"
		check "TC-1137-14 the capture is running" "$(capturing && echo 0 || echo 1)"
		check "TC-1137-14 no packet carries $NAME A 169.254.x" "$([ -z "$(a_lines "$LL_RE")" ] && echo 0 || echo 1)" "$(a_lines "$LL_RE")"
		check "TC-1137-14 no packet carries $NAME A 192.168.1.2" "$([ -z "$(a_lines "$FB_RE")" ] && echo 0 || echo 1)" "$(a_lines "$FB_RE")"
		check "TC-1137-14 the lease address $lease is announced" "$([ -n "$lease" ] && [ -n "$(a_lines "$lease")" ] && echo 0 || echo 1)" "$(decode | tail -10)"
		a=$(answers "$lease")
		check "TC-1137-14 the name answers with the lease address only" "$([ "$a" = "$lease " ] && echo 0 || echo 1)" "got: $a"
		check "TC-1137-14 no mdns-hold warning" "$(hold_journal | grep -q 'mDNS not held' && echo 1 || echo 0)" "$(hold_journal)"
	else
		check "scenario f: 169.254 address appeared" 1
	fi
else
	check "scenario f set up" 1
fi

# --- g. TC-1137-16: no DHCP, the bound -----------------------------------------
echo "g. no DHCP: silent during the 15 s bound, then the name answers"
if boot cp; then
	hold_drop_in "Environment=RASPUTIN_FALLBACK_SETTLE_DEADLINE=15"
	start_hold
	# Read now: systemd unloads the unit once it is inactive.
	t_hold=$(unix_ts $HOLD ActiveEnterTimestamp)
	wait_for "the 169.254 address appears" "$(ll_on_link)"
	start_units
	wait_for "$FALLBACK applied" "ip -4 -o addr show dev $LINK | grep -qF ' $FALLBACK '"
	during=$(a_lines '[0-9.]+'); still=$(unit_show $HOLD ActiveState)
	check "TC-1137-16 nothing for $NAME while the hold waits (capture running)" \
		"$([ -z "$during" ] && [ "$still" = active ] && capturing && echo 0 || echo 1)" "hold=$still $during"
	wait_for "the hold has ended" "$(hold_ended)"
	wait_for "$NAME answers at $FALLBACK" "ip netns exec lan dig @192.168.1.2 -p 5353 $NAME A +short +time=1 +tries=1 | grep -q ."
	# dig's answer can reach dig before tcpdump has written it: wait for the
	# capture to hold a $NAME A record before reading the first one.
	wait_for "a $NAME A record in the capture" \
		"tcpdump -n -vv -r /tmp/mdns.pcap 2>/dev/null | grep -Eq 'c1137\\.local\\. [^,]*A [0-9.]+([^0-9]|\$)'"
	first=$(a_lines '[0-9.]+' | head -n 1 | cut -d. -f1)
	check "TC-1137-16 the first $NAME record is 15 s or more after the hold started" \
		"$([ -n "$first" ] && [ $((first - t_hold)) -ge 14 ] && echo 0 || echo 1)" "hold=$t_hold first=$first"
	a=$(answers 192.168.1.2)
	check "TC-1137-16 the name answers at .2 and/or 169.254" \
		"$(printf '%s' "$a" | tr ' ' '\n' | grep -q . && ! printf '%s' "$a" | tr ' ' '\n' | grep -Evq "^($FB_RE|$LL_RE)\$" && echo 0 || echo 1)" "got: $a"
	check "TC-1137-16 the bound warning is in the journal" \
		"$(inside "journalctl -b -u $HOLD -p 4 --no-pager -o cat" | grep -q 'no DHCPv4 lease without boot-time addresses after 15s' && echo 0 || echo 1)" "$(hold_journal)"
else
	check "scenario g set up" 1
fi

# --- h. TC-1137-17: DHCP already serving ---------------------------------------
echo "h. DHCP already serving: only the lease is announced"
if boot cp; then
	dhcp_start
	start_hold
	wait_for "a DHCP lease" "$(lease_file)"
	start_units
	wait_for "the hold has ended" "$(hold_ended)"
	lease=$(lease_addr)
	wait_for "$NAME announced at the lease $lease" \
		"tcpdump -n -vv -r /tmp/mdns.pcap 2>/dev/null | grep -Eq 'c1137\\.local\\. [^,]*A ${lease:-none}([^0-9]|\$)'"
	other=$(a_lines '[0-9.]+' | grep -Ev "A ${lease:-none}([^0-9]|\$)")
	check "TC-1137-17 only the lease $lease is ever announced" \
		"$([ -n "$lease" ] && [ -n "$(a_lines "$lease")" ] && [ -z "$other" ] && echo 0 || echo 1)" "$other"
	t_lease=$(inside "journalctl -b -u systemd-networkd -o short-unix --no-pager" | grep "$LINK: DHCPv4 address .* acquired" | tail -n 1 | cut -d. -f1)
	t_set=$(inside "journalctl -b -u $HOLD -o short-unix --no-pager" | grep 'address settled' | tail -n 1 | cut -d. -f1)
	check "TC-1137-17 address settled within 5 s of networkd's lease line" \
		"$([ -n "$t_lease" ] && [ -n "$t_set" ] && [ $((t_set - t_lease)) -le 5 ] && echo 0 || echo 1)" "lease=$t_lease settled=$t_set"
else
	check "scenario h set up" 1
fi

# --- i. TC-1137-18: a lease after the bound ------------------------------------
echo "i. a lease after the bound: one address, the lease, and the only answer"
if boot cp; then
	hold_drop_in "Environment=RASPUTIN_FALLBACK_SETTLE_DEADLINE=15"
	start_hold
	wait_for "the 169.254 address appears" "$(ll_on_link)"
	start_units
	wait_for "$FALLBACK applied" "ip -4 -o addr show dev $LINK | grep -qF ' $FALLBACK '"
	wait_for "the bound warning" "journalctl -b -u $HOLD -o cat | grep -q 'no DHCPv4 lease without boot-time addresses'"
	dhcp_start
	wait_for "the lease alone on the link" \
		"$(lease_file) && [ \"\$(ip -4 -o addr show dev $LINK | wc -l)\" = 1 ] && ip -4 -o addr show dev $LINK | grep -q ' 192\\.168\\.1\\.[12][0-9][0-9]/24 '"
	lease=$(lease_addr)
	all=$(inside "ip -4 -o addr show dev $LINK" | awk '{print $4}' | tr '\n' ' ')
	check "TC-1137-18 the link ends with exactly one address, the lease" "$([ -n "$lease" ] && [ "$all" = "$lease/24 " ] && echo 0 || echo 1)" "got: $all"
	# No announcement of the lease is waited for or asserted: resolved 258.11
	# adds a lease record already established, with no probe or announcement,
	# while the name is established at another address (accepted gap F-1137-05).
	a=$(answers "$lease")
	check "TC-1137-18 the name then answers with the lease only" "$([ "$a" = "$lease " ] && echo 0 || echo 1)" "got: $a"
else
	check "scenario i set up" 1
fi

# --- j. TC-1137-19: fail-open paths --------------------------------------------
echo "j. fail-open (i): SIGKILL of the waiting hold restores mDNS"
if boot cp; then
	start_hold
	wait_for "mDNS held off on $LINK" "[ \"\$(sed -n 's/^MDNS=//p' /run/systemd/netif/links/\$(cat /sys/class/net/$LINK/ifindex))\" = no ]"
	inside "systemctl kill -s SIGKILL --kill-whom=main $HOLD"
	wait_for "the hold has ended" "$(hold_ended)"
	r=$(unit_show $HOLD Result); m=$(link_mdns)
	check "TC-1137-19 (i) killed (Result=signal) and ExecStopPost turned mDNS back on" \
		"$([ "$r" = signal ] && [ "$m" = yes ] && echo 0 || echo 1)" "Result=$r MDNS=$m"
	dhcp_start
	wait_for "a DHCP lease" "$(lease_file) && ip -4 -o addr show dev $LINK scope global | grep -q ' 192\\.168\\.1\\.[12][0-9][0-9]/24 '"
	lease=$(lease_addr)
	wait_for "$NAME answers at the lease $lease" "ip netns exec lan dig @$lease -p 5353 $NAME A +short +time=1 +tries=1 | grep -qx '$lease'"
	check "TC-1137-19 (i) $NAME answers at the lease" "$(answers "$lease" | grep -q "$lease" && echo 0 || echo 1)"
else
	check "scenario j(i) set up" 1
fi

echo "j. fail-open (ii): networkd not there, so the hold cannot be set and mDNS stays on"
if boot cp; then
	inside "systemctl mask --runtime systemd-networkd.service systemd-networkd.socket >/dev/null 2>&1; systemctl stop systemd-networkd.service systemd-networkd.socket"
	start_hold
	wait_for "the hold has ended" "$(hold_ended)"
	r=$(unit_show $HOLD Result); x=$(unit_show $HOLD ExecMainStatus)
	check "TC-1137-19 (ii) the hold exits 0 (Result=success)" "$([ "$r" = success ] && [ "$x" = 0 ] && echo 0 || echo 1)" "Result=$r ExecMainStatus=$x"
	check "TC-1137-19 (ii) the <4> warning is logged" \
		"$(inside "journalctl -b -u $HOLD -p 4 --no-pager -o cat" | grep -q 'mDNS not held' && echo 0 || echo 1)" "$(hold_journal)"
	check "TC-1137-19 (ii) no <3> line" "$([ -z "$(inside "journalctl -b -u $HOLD -p 3 --no-pager -o cat -q")" ] && echo 0 || echo 1)" "$(hold_journal)"
	inside "systemctl unmask --runtime systemd-networkd.service systemd-networkd.socket >/dev/null 2>&1; systemctl start systemd-networkd.socket systemd-networkd.service"
	dhcp_start
	wait_for "a DHCP lease" "$(lease_file) && ip -4 -o addr show dev $LINK scope global | grep -q ' 192\\.168\\.1\\.[12][0-9][0-9]/24 '"
	lease=$(lease_addr)
	wait_for "$NAME answers at the lease $lease" "ip netns exec lan dig @$lease -p 5353 $NAME A +short +time=1 +tries=1 | grep -qx '$lease'"
	m=$(link_mdns)
	check "TC-1137-19 (ii) $NAME answers at the lease, with no override (MDNS=yes)" \
		"$(answers "$lease" | grep -q "$lease" && [ "$m" = yes ] && echo 0 || echo 1)" "MDNS=$m"
else
	check "scenario j(ii) set up" 1
fi

echo "j. fail-open (iii): RuntimeMaxSec ends the wait and ExecStopPost restores"
if boot cp; then
	hold_drop_in "Environment=RASPUTIN_FALLBACK_SETTLE_DEADLINE=15
RuntimeMaxSec=5"
	wait_for "the 169.254 address appears" "$(ll_on_link)"
	ll=$(inside "ip -4 -o addr show dev $LINK" | awk '{print $4}' | grep '^169\.254\.' | head -n 1 | sed 's|/16||')
	start_hold
	wait_for "the hold has ended" "$(hold_ended)"
	r=$(unit_show $HOLD Result); m=$(link_mdns)
	check "TC-1137-19 (iii) Result=timeout and mDNS back on" "$([ "$r" = timeout ] && [ "$m" = yes ] && echo 0 || echo 1)" "Result=$r MDNS=$m"
	ip_lan=$(inside "ip -n lan addr add 169.254.1.1/16 dev lan0 2>/dev/null; echo ok")
	saved=$DEADLINE; DEADLINE=5
	wait_for "$NAME answers at $ll within 5 s" "ip netns exec lan dig @$ll -p 5353 $NAME A +short +time=1 +tries=1 | grep -q ."
	rc=$?; DEADLINE=$saved
	check "TC-1137-19 (iii) $NAME answered within 5 s" "$rc" "$ip_lan"
else
	check "scenario j(iii) set up" 1
fi

cleanup
echo
if [ "$fails" -ne 0 ]; then echo "FAILED: $fails check(s)"; exit 1; fi
echo "all fallback-address functional tests passed"
