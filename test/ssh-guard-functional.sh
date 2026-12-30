#!/bin/sh
# Functional test for the compute SSH guard, rasputin-ssh-guard.service
# (geekdojo/geekdojo-brain#1299), against REAL iptables-legacy 1.8.11 (the
# image's iptables is legacy, built without nft), the running kernel's
# netfilter, network namespaces, and REAL systemd 258.11 as PID 1 (the nearest
# Fedora 43 build to the 258.12 that Buildroot 2026.08.3 builds into the image).
#
# WHY THIS EXISTS. test/ssh-guard-test.sh proves which rules the script hands
# to iptables, through a shim. What only a kernel can show is what those rules
# do to packets: that one mangle chain jumped from PREROUTING and OUTPUT
# refuses the host, Docker's default network, a user network and a runner
# network alike; that the addrtype match keeps every path INTO this node open;
# that the daemons' own ACCEPT and CONNMARK rules cannot get in front of it;
# and that systemd runs the oneshot again on every restart, keeps its record,
# and never rate-limits it.
#
# THE TOPOLOGY, all inside one privileged container with no network of its
# own. The container's own namespace is the compute (c1); the roster is the
# shared fixture test/fixtures/ssh-guard/roster-valid, whose addresses are
# these:
#   LAN bridge (netns lan)     compute 10.50.0.10, peer c2 10.50.0.20,
#                              cp 10.50.0.2, fw 10.50.0.1 (the compute's
#                              default route), owner 10.50.0.50
#   mesh bridge (netns mesh)   each node's link is named tailscale0:
#                              100.64.0.<n>/24 and fd7a:115c:a1e0::<n>/48
#   fw's WAN                   203.0.113.7 on a dummy link in fw, routed from
#                              the compute through fw
#   compute containers         netns ctr0 behind docker0 (172.17.0.0/16),
#                              ctrbr behind br-0123456789ab (172.18.0.0/16),
#                              ctrrrp behind rrp0 (172.19.0.0/16), each
#                              MASQUERADEd as Docker and the runner pool do
#   peer container             netns pctr behind peer's own docker0,
#                              MASQUERADEd
#   every node                 ncat on :22 and :443 answering "SSH-<node>"
#                              and "TLS-<node>", so a probe proves which
#                              node answered
#
# Cases, in order, on one boot:
#   TC-1299-23 (pre)  the unit ran at boot with no roster and exited 0, waiting
#   TC-1299-20        waiting: compute to owner :22 refused; owner and cp to
#                     compute :22 work; no -s rule in either family
#   TC-1299-23 step 1 a valid roster and a restart: applied
#   TC-1299-16        compute host and its three containers to peer, cp, fw on
#                     :22 over LAN IPv4 and mesh IPv4, and the host over mesh
#                     IPv6: refused; :443 to the same targets: answered;
#                     RASPUTIN-SSH counters rise
#   TC-1299-17        fw's WAN address from the host and a docker0 container:
#                     :22 refused, :443 answered
#   TC-1299-18        peer's host (LAN, mesh IPv4, mesh IPv6) and peer's
#                     container (LAN, mesh IPv4) to compute :22: refused; :443
#                     answered; the -s counters rise
#   TC-1299-19        cp and owner to compute :22 over LAN and mesh; owner
#                     through cp as a jump host; compute host and containers
#                     to owner :22 over LAN and mesh: all answered
#   TC-1299-22        stand-in tailscaled and Docker rules at position 1,
#                     before the apply and again after it: TC-1299-16 and
#                     TC-1299-18 still refused, one jump per hook
#   TC-1299-21        a roster line under c9 carrying the compute's own LAN
#                     address: owner and cp to compute :22 there still work
#   TC-1299-23 2..4   malformed then valid then six restarts in 10 s
#
# TEST HARNESS, not from the image: the namespaces, links, addresses, routes,
# MASQUERADE rules and listeners above; the stand-in daemon rules of
# TC-1299-22; node.env for compute c1, which firstboot writes on a node; and
# the packages the probes need (iproute, nmap-ncat, iptables-legacy).
#
# NOT COVERED: the image's kernels (Pi 4 and N100) and squashfs, real dockerd,
# tailscaled and a runner rrp worker, systemd 258.12, reboot ordering against
# docker.service and tailscaled.service, IPv6 from containers, and the other
# architecture: CI runs this on amd64. Those are the bench cases TC-1299-27 to
# TC-1299-34 in the rasputin-listener-test skill.
#
# Needs: docker with privileged containers. Linux runner or Docker Desktop.
# Run:   sh test/ssh-guard-functional.sh
#
# Every wait has a deadline and fails naming the fact that never became true.
# The deadlines bound the test; the unit under test chooses none.
set -u

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
OVERLAY="$ROOT/board/rasputin/common/rootfs-overlay"
SCRIPT="$OVERLAY/usr/lib/rasputin/ssh-guard/rasputin-ssh-guard.sh"
OUTCOME_LIB="$OVERLAY/usr/lib/rasputin/outcome/outcome.sh"
UNIT="$OVERLAY/etc/systemd/system/rasputin-ssh-guard.service"
ROSTER_FIX="$ROOT/test/fixtures/ssh-guard/roster-valid"
BASE=rasputin-ssh-guard-functional:f43-systemd-258.11
IMAGE="rasputin-ssh-guard-functional:boot-$$"
CTR_DEADLINE="${SSH_GUARD_TEST_DEADLINE:-90}"
SVC=rasputin-ssh-guard.service
REC=/run/rasputin-ssh-guard/outcome
RST=/var/lib/rasputin/agent-state/cluster-nodes

command -v docker >/dev/null 2>&1 || { echo "FAILED: this test needs docker, and docker is not on PATH."; exit 1; }
for f in "$SCRIPT" "$OUTCOME_LIB" "$UNIT" "$ROSTER_FIX"; do
	[ -f "$f" ] || { echo "FAILED: the file $f is missing."; exit 1; }
done

. "$ROOT/test/lib/checks.sh"
. "$ROOT/test/lib/f43-systemd.sh"
. "$ROOT/test/lib/container-systemd.sh"

SCRATCH=$(mktemp -d)
cleanup() {
	ctr_cleanup
	docker image rm -f "$IMAGE" >/dev/null 2>&1
	rm -rf "$SCRATCH"
}
trap cleanup EXIT INT TERM

# --- the image: the shipped unit and script, plus the labelled harness --------
f43_systemd_image "$BASE" || exit 1
CTX="$SCRATCH/ctx"
mkdir -p "$CTX"
cp "$SCRIPT" "$CTX/rasputin-ssh-guard.sh"
cp "$OUTCOME_LIB" "$CTX/outcome.sh"
cp "$UNIT" "$CTX/$SVC"
cp "$ROSTER_FIX" "$CTX/roster-valid"
docker build -q -t "$IMAGE" -f - "$CTX" >/dev/null <<DOCKERFILE || { echo "FAILED: the boot image could not be built."; exit 1; }
FROM $BASE
# TEST HARNESS: what the probes need. iptables-legacy is the only iptables
# installed, so iptables and iptables-restore are legacy, as on the image.
RUN dnf -y install --setopt=install_weak_deps=False iptables-legacy iproute nmap-ncat procps-ng gawk \\
 && dnf clean all \\
 && iptables -V | grep -q legacy
# The shipped files, verbatim, enabled as post-build.sh enables them.
COPY rasputin-ssh-guard.sh /usr/lib/rasputin/ssh-guard/rasputin-ssh-guard.sh
COPY outcome.sh /usr/lib/rasputin/outcome/outcome.sh
COPY $SVC /etc/systemd/system/$SVC
COPY roster-valid /roster-valid
RUN chmod 0755 /usr/lib/rasputin/ssh-guard/rasputin-ssh-guard.sh \\
 && mkdir -p /etc/systemd/system/multi-user.target.wants /var/lib/rasputin/agent-state \\
 && ln -s /etc/systemd/system/$SVC /etc/systemd/system/multi-user.target.wants/$SVC
# TEST HARNESS: the node.env firstboot writes on a compute.
RUN printf "RASPUTIN_NODE_ROLE='compute'\nRASPUTIN_NODE_ID='c1'\nRASPUTIN_CLUSTER_ID='rasputin'\n" > /var/lib/rasputin/node.env \\
 && chmod 0600 /var/lib/rasputin/node.env
DOCKERFILE

ctr_boot "the compute" "$IMAGE" --network none || exit 1

# --- the topology (TEST HARNESS) --------------------------------------------
inside '
set -e
sysctl -qw net.ipv4.ip_forward=1
for b in lan mesh; do
	ip netns add $b
	ip -n $b link add name sw0 type bridge
	ip -n $b link set sw0 up
done
# plug NS IF BRIDGE_NS — a veth with IF in NS (the container root when NS is
# "-") and its peer on the bridge in BRIDGE_NS.
n=0
plug() {
	n=$((n + 1))
	if [ "$1" = - ]; then
		ip link add "$2" type veth peer name p$n netns "$3"
		ip link set "$2" up
	else
		ip link add v$n type veth peer name p$n netns "$3"
		ip link set v$n netns "$1"
		ip -n "$1" link set v$n name "$2"
		ip -n "$1" link set "$2" up
	fi
	ip -n "$3" link set p$n master sw0 up
}
in_ns() { if [ "$1" = - ]; then shift; "$@"; else _ns=$1; shift; ip netns exec "$_ns" "$@"; fi; }
node() { # NS HOST_NUMBER
	[ "$1" = - ] || { ip netns add "$1"; ip -n "$1" link set lo up; }
	plug "$1" eth0 lan
	plug "$1" tailscale0 mesh
	in_ns "$1" ip addr add 10.50.0.$2/24 dev eth0
	in_ns "$1" ip addr add 100.64.0.$2/24 dev tailscale0
	in_ns "$1" ip -6 addr add fd7a:115c:a1e0::$2/48 dev tailscale0 nodad
}
node - 10
node peer 20
node cp 2
node fw 1
node owner 50
ip link set lo up
ip route add default via 10.50.0.1
ip -n fw link add wan0 type dummy
ip -n fw addr add 203.0.113.7/24 dev wan0
ip -n fw link set wan0 up
# container NS BRIDGE SUBNET_OCTET [HOST_NS] — a container behind a bridge on
# the host (the compute, or HOST_NS), MASQUERADEd.
container() {
	_h=${4:--}
	in_ns "$_h" ip link add name "$2" type bridge
	in_ns "$_h" ip addr add 172.$3.0.1/16 dev "$2"
	in_ns "$_h" ip link set "$2" up
	ip netns add "$1"
	ip -n "$1" link set lo up
	if [ "$_h" = - ]; then
		ip link add v-$1 type veth peer name eth0 netns "$1"
		ip link set v-$1 master "$2" up
	else
		ip -n "$_h" link add v-$1 type veth peer name eth0 netns "$1"
		ip -n "$_h" link set v-$1 master "$2" up
	fi
	ip -n "$1" addr add 172.$3.0.2/16 dev eth0
	ip -n "$1" link set eth0 up
	ip -n "$1" route add default via 172.$3.0.1
	in_ns "$_h" iptables -w -t nat -A POSTROUTING -s 172.$3.0.0/16 ! -o "$2" -j MASQUERADE
}
container ctr0 docker0 17
container ctrbr br-0123456789ab 18
container ctrrrp rrp0 19
ip netns exec peer sysctl -qw net.ipv4.ip_forward=1
container pctr docker0 17 peer
# listen NS NAME — :22 and :443 answering with the node name.
listen() {
	for p in 22:SSH 443:TLS; do
		in_ns "$1" setsid -f ncat -lk -p ${p%%:*} --sh-exec "echo ${p#*:}-$2" >/dev/null 2>&1
	done
}
listen - compute
listen peer peer
listen cp cp
listen fw fw
listen owner owner
# cp as a jump host: :2222 on cp relays to the compute s :22.
ip netns exec cp setsid -f ncat -lk -p 2222 --sh-exec "ncat --recv-only -w 2 10.50.0.10 22" >/dev/null 2>&1
' || { echo "FAILED: the topology could not be set up."; exit 1; }
wait_for "every listener is up" \
	'for ns in "" peer cp fw owner; do for p in 22 443; do if [ -z "$ns" ]; then ss -Hltn "sport = :$p" | grep -q .; else ip netns exec $ns ss -Hltn "sport = :$p" | grep -q .; fi || exit 1; done; done' || exit 1

# --- probes -------------------------------------------------------------------
# probe FROM ADDR PORT — connect from FROM (a netns, or "-" for the compute
# host) and print what answered, or the client's error, on one line.
probe() {
	if [ "$1" = - ]; then _x=""; else _x="ip netns exec $1"; fi
	inside "$_x timeout 5 ncat --recv-only -w 2 $2 $3 </dev/null 2>&1 | head -n 1"
}
# refused LABEL FROM ADDR — :22 gives no SSH banner.
refused() {
	_got=$(probe "$2" "$3" 22)
	# A SYN dropped in mangle OUTPUT does not fail connect() with EPERM: the
	# kernel retransmits it, so the host sees a timeout too, as containers do.
	# Which rule refused is shown by the counters, and that the path itself
	# works by the :443 probe to the same target.
	check "$1: $2 -> $3:22 is refused" "$(yes_if not_ssh "$_got")" "got: $_got"
}
not_ssh() { case "$1" in SSH-*) return 1 ;; esac; return 0; }
# answers LABEL FROM ADDR PORT NAME — PORT answers with NAME's banner.
answers() {
	_got=$(probe "$2" "$3" "$4")
	check "$1: $2 -> $3:$4 is answered by $5" "$(yes_if contains "-$5" "$_got")" "got: $_got"
}
counter() { # TOOL SET — packets counted on the RASPUTIN-SSH rules of SET (-s or -d)
	inside "$1-save -c -t mangle | sed -n 's/^\\[\\([0-9]*\\):[0-9]*\\] -A RASPUTIN-SSH $2 .*/\\1/p' | awk '{ s += \$1 } END { print s + 0 }'"
}
jumps() { # TOOL HOOK
	inside "$1 -w -t mangle -S $2 | grep -c -- '-j RASPUTIN-SSH\$'"
}
show() { inside "systemctl show -P $1 $SVC"; }
rec() { inside "sed -n 's/^$1=//p' $REC"; }

TARGETS="10.50.0.20:peer 10.50.0.2:cp 10.50.0.1:fw 100.64.0.20:peer 100.64.0.2:cp 100.64.0.1:fw"
TARGETS6="fd7a:115c:a1e0::20:peer fd7a:115c:a1e0::2:cp fd7a:115c:a1e0::1:fw"
outbound() { # LABEL — TC-1299-16 and TC-1299-17
	for src in - ctr0 ctrbr ctrrrp; do
		for t in $TARGETS; do
			refused "$1" "$src" "${t%%:*}"
			answers "$1" "$src" "${t%%:*}" 443 "${t##*:}"
		done
	done
	for t in $TARGETS6; do
		refused "$1" - "${t%:*}"
		answers "$1" - "${t%:*}" 443 "${t##*:}"
	done
}
wan() { # LABEL — TC-1299-17
	for src in - ctr0; do
		refused "$1" "$src" 203.0.113.7
		answers "$1" "$src" 203.0.113.7 443 fw
	done
}
inbound() { # LABEL — TC-1299-18
	for a in 10.50.0.10 100.64.0.10 fd7a:115c:a1e0::10; do
		refused "$1" peer "$a"
		answers "$1" peer "$a" 443 compute
	done
	for a in 10.50.0.10 100.64.0.10; do
		refused "$1" pctr "$a"
		answers "$1" pctr "$a" 443 compute
	done
}

# --- TC-1299-23 (pre): the boot run, with no roster ---------------------------
echo "TC-1299-23: the unit at boot, with no roster"
check "TC-1299-23 the boot run ended inactive with Result=success" \
	"$(yes_if test "$(show ActiveState)/$(show Result)" = inactive/success)" "$(show ActiveState)/$(show Result)"
check "TC-1299-23 the boot run's record says waiting/missing" \
	"$(yes_if test "$(rec state)/$(rec reason)" = waiting/missing)" "$(inside "cat $REC" 2>&1)"
check "TC-1299-23 the record outlives the oneshot, at mode 0600" \
	"$(yes_if test "$(inside "stat -c %a $REC")" = 600)"

# --- TC-1299-20: the waiting set ----------------------------------------------
echo "TC-1299-20: waiting, no roster"
for src in - ctr0; do
	for a in 10.50.0.50 100.64.0.50; do refused "TC-1299-20" "$src" "$a"; done
done
refused "TC-1299-20" - fd7a:115c:a1e0::50
for src in owner cp; do
	for a in 10.50.0.10 100.64.0.10 fd7a:115c:a1e0::10; do answers "TC-1299-20" "$src" "$a" 22 compute; done
done
for t in iptables ip6tables; do
	check "TC-1299-20 $t-save shows no -s rule in RASPUTIN-SSH" \
		"$(yes_if test "$(inside "$t-save -t mangle | grep -c -- '^-A RASPUTIN-SSH -s '")" = 0)"
done

# --- TC-1299-23 step 1: a valid roster ----------------------------------------
# restart_check LABEL WANT_RC — remove the record, restart, and check at
# return that this run's record exists and carries the file's sha256sum.
restart_check() {
	_out=$(inside "rm -f $REC; systemctl restart $SVC; rc=\$?; test -f $REC || { echo norecord; exit 0; }; \
		r=\$(sed -n 's/^roster=//p' $REC); s=\$(sha256sum < $RST | cut -d' ' -f1); \
		[ \"\$r\" = \"\$s\" ] && echo \"rc=\$rc match\" || echo \"rc=\$rc r=\$r s=\$s\"")
	check "$1: systemctl restart returns with this run's record in place, roster= the file's sha256sum, status $2" \
		"$(yes_if test "$_out" = "rc=$2 match")" "got: $_out"
}
echo "TC-1299-23 step 1: a valid roster"
inside "install -m 0600 /roster-valid $RST"
restart_check "TC-1299-23 step 1" 0
check "TC-1299-23 step 1: applied" "$(yes_if test "$(rec state)" = applied)" "$(rec state)"

# --- TC-1299-16, 17, 18, 19 ---------------------------------------------------
echo "TC-1299-16: outbound from the host and every container network"
before4=$(counter iptables -d)
before6=$(counter ip6tables -d)
outbound "TC-1299-16"
check "TC-1299-16 the IPv4 -d counters rose" "$(yes_if test "$(counter iptables -d)" -gt "$before4")"
check "TC-1299-16 the IPv6 -d counters rose" "$(yes_if test "$(counter ip6tables -d)" -gt "$before6")"
echo "TC-1299-17: the firewall's WAN address"
wan "TC-1299-17"
echo "TC-1299-18: inbound from a peer and its container"
before4=$(counter iptables -s)
before6=$(counter ip6tables -s)
inbound "TC-1299-18"
check "TC-1299-18 the IPv4 -s counters rose" "$(yes_if test "$(counter iptables -s)" -gt "$before4")"
check "TC-1299-18 the IPv6 -s counters rose" "$(yes_if test "$(counter ip6tables -s)" -gt "$before6")"
echo "TC-1299-19: the paths that stay open"
for src in cp owner; do
	for a in 10.50.0.10 100.64.0.10 fd7a:115c:a1e0::10; do answers "TC-1299-19" "$src" "$a" 22 compute; done
done
answers "TC-1299-19 owner through cp as a jump host" owner 10.50.0.2 2222 compute
for src in - ctr0 ctrbr ctrrrp; do
	for a in 10.50.0.50 100.64.0.50; do answers "TC-1299-19" "$src" "$a" 22 owner; done
done
answers "TC-1299-19" - fd7a:115c:a1e0::50 22 owner

# --- TC-1299-22: the daemons' rules in front ----------------------------------
echo "TC-1299-22: stand-in tailscaled and Docker rules at position 1"
standins() {
	inside '
	set -e
	iptables -w -I INPUT 1 -i tailscale0 -j ACCEPT
	iptables -w -I FORWARD 1 -o tailscale0 -j ACCEPT
	iptables -w -N DOCKER-USER 2>/dev/null || :
	iptables -w -I DOCKER-USER 1 -j ACCEPT
	iptables -w -I FORWARD 1 -j DOCKER-USER
	ip6tables -w -I INPUT 1 -i tailscale0 -j ACCEPT
	ip6tables -w -I FORWARD 1 -o tailscale0 -j ACCEPT
	for t in iptables ip6tables; do
		for h in PREROUTING OUTPUT; do $t -w -t mangle -I $h 1 -j CONNMARK --restore-mark; done
	done
	'
}
standins || check "TC-1299-22 the stand-in rules could be inserted" 1
restart_check "TC-1299-22 the guard re-applied over the stand-ins" 0
standins || check "TC-1299-22 the stand-in rules could be inserted again" 1
first=$(inside "iptables -w -t mangle -S PREROUTING | sed -n 2p")
check "TC-1299-22 a stand-in CONNMARK rule sits at position 1 in mangle PREROUTING, ahead of the jump" \
	"$(yes_if contains '-A PREROUTING -j CONNMARK --restore-mark' "$first")" "got: $first"
outbound "TC-1299-22"
inbound "TC-1299-22"
restart_check "TC-1299-22 the guard re-applied again" 0
for t in iptables ip6tables; do
	for h in PREROUTING OUTPUT; do
		check "TC-1299-22 $t mangle $h has exactly one RASPUTIN-SSH jump" "$(yes_if test "$(jumps "$t" "$h")" = 1)" "$(jumps "$t" "$h")"
	done
done

# --- TC-1299-21: this node's own address under another id ---------------------
echo "TC-1299-21: a roster line under c9 carrying the compute's own LAN address"
inside "{ cat /roster-valid; echo 'c9 compute 10.50.0.10'; } > $RST"
restart_check "TC-1299-21" 0
check "TC-1299-21 the -d rule for 10.50.0.10 is in place" \
	"$(yes_if test "$(inside "iptables -w -t mangle -S RASPUTIN-SSH | grep -c -- '-d 10.50.0.10/32 '")" = 1)"
for src in owner cp; do answers "TC-1299-21" "$src" 10.50.0.10 22 compute; done

# --- TC-1299-23 steps 2 to 4 --------------------------------------------------
echo "TC-1299-23 steps 2 to 4: malformed, valid again, a burst of six"
inside "{ cat /roster-valid; echo 'c9 compute 10.50.0.10 -j ACCEPT'; } > $RST"
restart_check "TC-1299-23 step 2 (malformed)" 1
check "TC-1299-23 step 2: the unit is failed" "$(yes_if test "$(show ActiveState)/$(show Result)" = failed/exit-code)" "$(show ActiveState)/$(show Result)"
check "TC-1299-23 step 2: state=closed" "$(yes_if test "$(rec state)/$(rec reason)" = closed/malformed)" "$(rec state)/$(rec reason)"
inside "install -m 0600 /roster-valid $RST"
restart_check "TC-1299-23 step 3 (valid again)" 0
check "TC-1299-23 step 3: the restart after a failed run ran and applied" \
	"$(yes_if test "$(rec state)/$(show Result)" = applied/success)" "$(rec state)/$(show Result)"
t0=$(date +%s)
stamps=""
i=0
while [ "$i" -lt 6 ]; do
	i=$((i + 1))
	inside "{ cat /roster-valid; echo 'c9 compute 10.50.9.$i'; } > $RST"
	restart_check "TC-1299-23 step 4 burst restart $i" 0
	stamps="$stamps $(show ExecMainStartTimestampMonotonic)"
done
t1=$(date +%s)
check "TC-1299-23 step 4: the six restarts took under 10 s" "$(yes_if test $((t1 - t0)) -lt 10)" "$((t1 - t0)) s"
distinct=$(printf '%s\n' $stamps | sort -u | grep -c .)
check "TC-1299-23 step 4: each of the six restarts ran (six distinct start times)" "$(yes_if test "$distinct" = 6)" "$stamps"
check "TC-1299-23 step 4: none was refused with start-limit-hit" \
	"$(yes_if test "$(inside "journalctl -u $SVC --no-pager | grep -c start-limit")" = 0 -a "$(show Result)" = success)"
check "TC-1299-23 the record still exists after the service exits" \
	"$(yes_if test "$(show ActiveState)" = inactive -a -n "$(rec state)")"

if [ "$fails" -eq 0 ]; then
	echo "ssh-guard functional: all checks passed"
else
	echo "ssh-guard functional: $fails check(s) failed"
fi
[ "$fails" -eq 0 ]
