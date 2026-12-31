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
#                              default route), owner 10.50.0.50, and the
#                              cluster's BMC 10.50.0.9 (netns bmc, LAN only;
#                              the bmc line of test/fixtures/ssh-guard/
#                              roster-bmc, under the compute's own id c1)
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
#   TC-1300-22        the marked roster, whose bmc line is under c1 itself:
#                     applied; compute host and a docker0 container to the
#                     BMC :22 refused, :443 answered, where under roster-valid
#                     the same :22 answered
#   TC-1299-23 2..4   malformed then valid then six restarts in 10 s
#   TC-1299-46        a guard that hangs on every run: systemd fails each
#                     run at its timeout, and a stand-in agent on the real
#                     rasputin-agent.service, restarting the guard twice
#                     before READY=1, records failed/drift and goes active
#                     instead of being killed for its start timeout. A
#                     control at systemd's default 90 s shows the kill.
#                     Every timeout is scaled down by the same factor.
#
# TEST HARNESS, not from the image: the namespaces, links, addresses, routes,
# MASQUERADE rules and listeners above; the stand-in daemon rules of
# TC-1299-22; node.env for compute c1, which firstboot writes on a node; the
# packages the probes need (iproute, nmap-ncat, iptables-legacy); and, for
# TC-1299-46 only, a stand-in agent, a stub firstboot unit, a stub
# iptables-restore that never returns, and drop-ins scaling the timeouts.
#
# NOT COVERED: the image's kernels (Pi 4 and N100) and squashfs, real dockerd,
# tailscaled and a runner rrp worker, the real agent binary (TC-1299-46 runs
# a stand-in for its start path), systemd 258.12, reboot ordering against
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
AGENT_UNIT="$OVERLAY/etc/systemd/system/rasputin-agent.service"
ROSTER_FIX="$ROOT/test/fixtures/ssh-guard/roster-valid"
BMC_FIX="$ROOT/test/fixtures/ssh-guard/roster-bmc"
BASE=rasputin-ssh-guard-functional:f43-systemd-258.11
IMAGE="rasputin-ssh-guard-functional:boot-$$"
CTR_DEADLINE="${SSH_GUARD_TEST_DEADLINE:-90}"
SVC=rasputin-ssh-guard.service
REC=/run/rasputin-ssh-guard/outcome
RST=/var/lib/rasputin/agent-state/cluster-nodes

command -v docker >/dev/null 2>&1 || { echo "FAILED: this test needs docker, and docker is not on PATH."; exit 1; }
for f in "$SCRIPT" "$OUTCOME_LIB" "$UNIT" "$AGENT_UNIT" "$ROSTER_FIX" "$BMC_FIX"; do
	[ -f "$f" ] || { echo "FAILED: the file $f is missing."; exit 1; }
done

. "$ROOT/test/lib/checks.sh"
. "$ROOT/test/lib/f43-systemd.sh"
. "$ROOT/test/lib/container-systemd.sh"
. "$ROOT/test/lib/unit-directives.sh"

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
cp "$BMC_FIX" "$CTX/roster-bmc"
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
COPY roster-bmc /roster-bmc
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
# The BMC: on the LAN only.
ip netns add bmc
ip -n bmc link set lo up
plug bmc eth0 lan
ip -n bmc addr add 10.50.0.9/24 dev eth0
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
listen bmc bmc
# cp as a jump host: :2222 on cp relays to the compute s :22.
ip netns exec cp setsid -f ncat -lk -p 2222 --sh-exec "ncat --recv-only -w 2 10.50.0.10 22" >/dev/null 2>&1
' || { echo "FAILED: the topology could not be set up."; exit 1; }
wait_for "every listener is up" \
	'for ns in "" peer cp fw owner bmc; do for p in 22 443; do if [ -z "$ns" ]; then ss -Hltn "sport = :$p" | grep -q .; else ip netns exec $ns ss -Hltn "sport = :$p" | grep -q .; fi || exit 1; done; done' || exit 1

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

# --- TC-1300-22: the BMC-host compute and its own bmc address -----------------
echo "TC-1300-22: the marked roster, its bmc line under this compute's own id"
inside "install -m 0600 /roster-valid $RST"
restart_check "TC-1300-22 roster-valid first" 0
for src in - ctr0; do answers "TC-1300-22 under roster-valid (no bmc line)" "$src" 10.50.0.9 22 bmc; done
inside "install -m 0600 /roster-bmc $RST"
restart_check "TC-1300-22" 0
check "TC-1300-22 applied" "$(yes_if test "$(rec state)/$(rec reason)" = applied/ok)" "$(rec state)/$(rec reason)"
check "TC-1300-22 the -d rule for the bmc address 10.50.0.9 is in place" \
	"$(yes_if test "$(inside "iptables -w -t mangle -S RASPUTIN-SSH | grep -c -- '-d 10.50.0.9/32 '")" = 1)"
check "TC-1300-22 no -s rule for the bmc address 10.50.0.9" \
	"$(yes_if test "$(inside "iptables -w -t mangle -S RASPUTIN-SSH | grep -c -- '-s 10.50.0.9/32 '")" = 0)"
for src in - ctr0; do
	refused "TC-1300-22" "$src" 10.50.0.9
	answers "TC-1300-22" "$src" 10.50.0.9 443 bmc
done
check "TC-1300-22 no rule carries this compute's own compute address 10.50.0.10" \
	"$(yes_if test "$(inside "iptables -w -t mangle -S RASPUTIN-SSH | grep -c -- ' 10.50.0.10/32 '")" = 0)"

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

# --- TC-1299-46: a guard that hangs on every run ------------------------------
# The real rasputin-agent.service with a stand-in for the agent's start path:
# the roster drift check (agent/internal/roster converge) restarts the guard at
# most twice, each restart bounded, then sends READY=1 and pets the watchdog.
# Every timeout is the real one divided by SCALE, so the ratios are the units'.
echo "TC-1299-46: a guard that hangs on every run, and the agent's start timeout"
SCALE=15
# The agent's bound on each guard restart: DefaultRestartTimeout,
# agent/internal/roster/handler.go in rasputin-control-plane.
AGENT_RESTART_BOUND=150
# systemd's DefaultTimeoutStartSec and DefaultTimeoutStopSec. Nothing on the
# image changes them (etc/systemd/system.conf.d sets only DefaultLimitCORE).
SYSTEMD_DEFAULT_TIMEOUT=90
G_S=$(span_seconds "$(values "$(directives "$UNIT")" Service TimeoutStartSec | tail -n 1)")
AD=$(directives "$AGENT_UNIT")
A_S=$(span_seconds "$(values "$AD" Service TimeoutStartSec | tail -n 1)")
W_S=$(span_seconds "$(values "$AD" Service WatchdogSec | tail -n 1)")
if [ -z "$G_S" ] || [ -z "$A_S" ] || [ -z "$W_S" ]; then
	check "TC-1299-46 the guard's TimeoutStartSec and the agent's TimeoutStartSec and WatchdogSec read in whole seconds" 1 \
		"guard '$G_S' agent '$A_S' watchdog '$W_S'"
else
scaled() { echo $(($1 * 1000 / SCALE)); } # SECONDS -> scaled milliseconds
G_MS=$(scaled "$G_S")
A_MS=$(scaled "$A_S")
W_MS=$(scaled "$W_S")
D_MS=$(scaled "$SYSTEMD_DEFAULT_TIMEOUT")
B_MS=$(scaled "$AGENT_RESTART_BOUND")
echo "  scaled by 1/$SCALE: guard start ${G_MS}ms, agent start ${A_MS}ms, watchdog ${W_MS}ms, restart bound ${B_MS}ms, systemd default ${D_MS}ms"
put() { docker exec -i "$CID" sh -c "cat > '$1' && chmod $2 '$1'"; } # PATH MODE, content on stdin
AGENT=rasputin-agent.service
LOG=/run/agent-standin.log
# TEST HARNESS: the shipped agent unit, verbatim; it Requires= firstboot.
docker cp "$AGENT_UNIT" "$CID:/etc/systemd/system/$AGENT" >/dev/null
put /etc/systemd/system/rasputin-firstboot.service 0644 <<'EOF'
[Unit]
Description=TEST HARNESS stub for rasputin-firstboot.service
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/true
EOF
# TEST HARNESS: iptables-restore that never returns, as when the xtables lock
# is never released. /usr/local/bin is ahead of /usr/sbin and /usr/bin on a
# service's PATH.
put /usr/local/bin/iptables-restore 0755 <<'EOF'
#!/bin/sh
exec sleep infinity
EOF
put /usr/local/bin/rasputin-agent-standin 0755 <<'EOF'
#!/bin/sh
# TEST HARNESS: the agent's start path up to READY=1 on a compute.
REC=/run/rasputin-ssh-guard/outcome
RST=/var/lib/rasputin/agent-state/cluster-nodes
LOG=/run/agent-standin.log
want=$(sha256sum < "$RST" | cut -d' ' -f1)
matches() { [ "$(sed -n 's/^roster=//p' "$REC" 2>/dev/null)" = "$want" ]; }
state=applied
if ! matches; then
	state=failed/drift
	for attempt in 1 2; do
		t0=$(date +%s%3N)
		timeout "$STANDIN_BOUND" systemctl restart rasputin-ssh-guard.service
		rc=$?
		echo "restart attempt=$attempt rc=$rc ms=$(($(date +%s%3N) - t0))" >> "$LOG"
		if matches; then state=applied; break; fi
	done
fi
echo "sshGuard=$state" >> "$LOG"
systemd-notify --ready
while :; do systemd-notify WATCHDOG=1; sleep "$STANDIN_PET"; done
EOF
# agent_dropin START_MS — the stand-in's ExecStart, with the scaled timeouts.
# NotifyAccess=all because the stand-in's notifications come from
# systemd-notify, a child of the main process.
agent_dropin() {
	inside "mkdir -p /etc/systemd/system/$AGENT.d"
	put /etc/systemd/system/$AGENT.d/zz-test-harness.conf 0644 <<EOF
[Service]
ExecStart=
ExecStart=/usr/local/bin/rasputin-agent-standin
NotifyAccess=all
TimeoutStartSec=$1ms
WatchdogSec=${W_MS}ms
Environment=STANDIN_BOUND=$((B_MS / 1000)).$(printf '%03d' $((B_MS % 1000))) STANDIN_PET=0.2
EOF
	inside "systemctl daemon-reload"
}
inside "mkdir -p /etc/systemd/system/$SVC.d"
put /etc/systemd/system/$SVC.d/zz-test-harness.conf 0644 <<EOF
[Service]
TimeoutStartSec=${G_MS}ms
TimeoutStopSec=${D_MS}ms
EOF
jcount() { inside "journalctl -u $1 --no-pager -o cat | grep -c -- \"$2\""; } # UNIT TEXT
TIMEDOUT="start operation timed out"

# The control: the agent at systemd's default start timeout is killed before
# its drift check ends, and never records failed/drift.
inside "{ cat /roster-valid; echo 'c9 compute 10.50.9.46'; } > $RST; rm -f $LOG"
agent_dropin "$D_MS"
inside "systemctl start --no-block $AGENT"
wait_for "the control: $AGENT is killed for its start timeout" \
	"journalctl -u $AGENT --no-pager -o cat | grep -q -- '$TIMEDOUT'"
check "TC-1299-46 the control, at systemd's default start timeout (${D_MS}ms), was killed for it" $?
check "TC-1299-46 the control, at the default start timeout, never recorded sshGuard" \
	"$(yes_if inside "! grep -qs sshGuard= $LOG")" "$(inside "cat $LOG" 2>&1)"
inside "systemctl stop $AGENT $SVC; systemctl reset-failed $AGENT $SVC; rm -f $LOG" >/dev/null 2>&1

# The fix: the agent unit's own start timeout, scaled.
agent_dropin "$A_MS"
g0=$(jcount "$SVC" "$TIMEDOUT")
a0=$(jcount "$AGENT" "$TIMEDOUT")
inside "systemctl start --no-block $AGENT"
wait_for "$AGENT is active" "systemctl is-active --quiet $AGENT" || :
check "TC-1299-46 the stand-in agent reached active" \
	"$(yes_if test "$(inside "systemctl show -P ActiveState $AGENT")" = active)" "$(inside "systemctl status --no-pager $AGENT" 2>&1 | head -20)"
check "TC-1299-46 the stand-in agent was not killed for its start timeout" \
	"$(yes_if test "$(jcount "$AGENT" "$TIMEDOUT")" = "$a0")"
check "TC-1299-46 the stand-in agent was not restarted (NRestarts=0)" \
	"$(yes_if test "$(inside "systemctl show -P NRestarts $AGENT")" = 0)" "$(inside "systemctl show -P NRestarts $AGENT")"
check "TC-1299-46 the drift check recorded sshGuard=failed/drift" \
	"$(yes_if test "$(inside "sed -n 's/^sshGuard=//p' $LOG")" = failed/drift)" "$(inside "cat $LOG" 2>&1)"
check "TC-1299-46 systemd failed both guard runs for their start timeout" \
	"$(yes_if test "$(jcount "$SVC" "$TIMEDOUT")" = $((g0 + 2)))" "$(inside "journalctl -u $SVC --no-pager -o cat | tail -8")"
check "TC-1299-46 the guard's last run ended Result=timeout" \
	"$(yes_if test "$(show Result)" = timeout)" "$(show Result)"
for attempt in 1 2; do
	line=$(inside "grep '^restart attempt=$attempt ' $LOG")
	rc=$(printf '%s\n' "$line" | sed -n 's/.* rc=\([0-9]*\) .*/\1/p')
	ms=$(printf '%s\n' "$line" | sed -n 's/.* ms=\([0-9]*\)$/\1/p')
	check "TC-1299-46 restart $attempt failed at systemd's guard timeout (${G_MS}ms), before the agent's bound (${B_MS}ms)" \
		"$(yes_if test -n "$rc" -a "${rc:-0}" != 0 -a "${rc:-0}" != 124 -a "${ms:-0}" -ge "$G_MS" -a "${ms:-0}" -lt "$B_MS")" "got: $line"
done
up=$(( ($(inside "systemctl show -P ActiveEnterTimestampMonotonic $AGENT") - $(inside "systemctl show -P ExecMainStartTimestampMonotonic $AGENT")) / 1000 ))
check "TC-1299-46 READY=1 came after both stuck runs (${up}ms), past the watchdog (${W_MS}ms) and the default (${D_MS}ms), within the agent's start timeout (${A_MS}ms)" \
	"$(yes_if test "$up" -ge $((2 * G_MS)) -a "$up" -lt "$A_MS")"
sleep $(( (2 * W_MS + 999) / 1000 ))
check "TC-1299-46 the stand-in stays active through two watchdog periods after READY=1" \
	"$(yes_if test "$(inside "systemctl show -P ActiveState $AGENT")/$(inside "systemctl show -P NRestarts $AGENT")" = active/0)"
inside "systemctl stop $AGENT" >/dev/null 2>&1
fi

if [ "$fails" -eq 0 ]; then
	echo "ssh-guard functional: all checks passed"
else
	echo "ssh-guard functional: $fails check(s) failed"
fi
[ "$fails" -eq 0 ]
