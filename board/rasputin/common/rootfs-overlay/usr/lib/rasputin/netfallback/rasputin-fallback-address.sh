#!/bin/sh
# Give a controlplane a REACHABLE address when the LAN has no DHCP server yet,
# and take it away again the moment DHCP is serving the box.
#
# The chicken-and-egg this solves: on a brand-new network the Rasputin firewall
# is what serves DHCP, but you configure the firewall from the control plane,
# and you cannot reach the control plane without an address. Nothing on the
# segment hands out addresses, so the controlplane falls back to IPv4
# link-local (169.254.x, per LinkLocalAddressing=ipv4 in 20-wired.network) --
# which only helps if the operator's laptop ALSO fell back to link-local. A
# laptop holding a lease from some other network, or statically addressed, has
# no route to 169.254.x and the box is simply unreachable.
#
# So: while no DHCPv4 lease exists, take 192.168.1.2/24. Once one exists, drop
# it. The controlplane must never hold both.
#
# Why that address is not a guess. The firewall deliberately leaves OpenWrt's
# stock LAN alone (rasputin-openwrt-firewall, uci-defaults/99-rasputin: "don't
# mutate network.lan" -- an earlier version did and dev.2 boxes lost LAN DHCP),
# so the LAN it will eventually serve is 192.168.1.0/24 with the firewall on
# .1 and its dnsmasq pool on .100-.249 (bench-verified 2026-07-05). .2 is one
# above the gateway and far below the pool, so no lease can collide with it.
#
# Why a second address is NOT harmless (geekdojo-brain#427). An earlier version
# of this script decided once, after network-online.target, and left .2 in
# place if a lease turned up later. wait-online runs with --any, and the
# 169.254.x link-local address satisfies it, so the decision routinely ran
# 0.4-2 s before the lease arrived. The controlplane then held two LAN
# addresses with .2 primary. mDNS and the bus answer on both, but the cluster
# nameserver answers only on the DHCP address, so compute nodes that dialled .2
# lost cluster DNS and fell off the mesh.
#
# THE FACT everything keys on: networkd writes /run/systemd/netif/leases/<ifindex>
# while it holds a DHCPv4 lease on a link, and unlinks it when the lease goes
# (systemd 258.12, the version Buildroot 2026.08.3 ships, and 258.7 and 256.17 before it:
# link_save() in src/network/networkd-state-file.c). The write is atomic -- a
# dot-prefixed temp file renamed into place -- so "a non-dot file exists in
# that directory" is exactly "networkd holds a lease". In this image only the
# wired links can hold one: 20-wired.network is the only DHCP client config
# that matches hardware (systemd's own 80-container-host0*.network match only
# inside a container, and there is no Wi-Fi supplicant).
#
# Two transitions, both driven by that fact and neither by a timer:
#
#   apply   (rasputin-fallback-address.service, once per boot, after
#           network-online.target): no lease -> write the drop-in. A lease
#           already held -> refuse.
#   release (rasputin-fallback-address-release.path/.service): the path unit
#           fires the moment a lease file exists (PathExistsGlob, re-checked
#           whenever the service stops), and the service removes the fallback.
#
# Mode "lease-held" is the release service's ExecCondition: it exits 0 when a
# lease exists and 1 when not, so a lease that vanished before the service ran
# skips the unit instead of latching it.
#
# A lease that is lost later does NOT bring .2 back; see the release unit for why.
#
# The mDNS hold (geekdojo/geekdojo-brain#1137), rasputin-mdns-hold.service.
# While DHCP is slow the controlplane briefly holds 169.254.x and, after the
# apply, .2. resolved announces the cluster name on every address a link holds
# (link-scope ones included), and sends no goodbye when one goes. A client that
# resolves the name in that window can keep the dead address: tailscaled caches
# a 169.254.x answer for 10 minutes and keeps it while refreshes fail. So on a
# controlplane mDNS is held off on every wired link, from before the cluster
# hostname is set until the address has settled, then turned back on, and
# resolved announces only the addresses held then:
#
#   mdns-hold     networkd's runtime per-link SetLinkMulticastDNS ... no on
#                 every wired link, recording each link held. networkd keeps the
#                 value without reconfiguring the link, and drops it when the
#                 link goes or networkd restarts, so the hold fails open.
#   hold-wait     wait-settled, then mdns-restore. Returns at once when
#                 mdns-hold held nothing, so mDNS stays on, as before.
#   mdns-restore  SetLinkMulticastDNS ... yes (20-wired.network's value) on each
#                 link mdns-hold recorded, and only those.
#   settled       exit 0 when a DHCPv4 lease is held and no wired link holds a
#                 169.254/16 address or the fallback address; 1 otherwise.
#   wait-settled  samples settled once a second until it holds, or until
#                 RASPUTIN_FALLBACK_SETTLE_DEADLINE seconds (default 90) have
#                 passed. That bound and the sampling are the one timer in this
#                 file, approved as EX-2 in EXCEPTIONS.md: "no DHCP server" has
#                 no positive fact, and nothing the image can wait on reports a
#                 169.254 address going.
#
# The calls go to networkd, never to resolved: resolved's own per-link setter
# refuses a link networkd manages.
#
# Why a drop-in under /run rather than `ip addr add`. networkd owns every
# address on a link it manages. An address added behind its back is "foreign"
# and is flushed the next time networkd configures the link (a reconfigure, a
# reload that changed the link's config, or a networkd restart). Writing a
# drop-in and reloading keeps networkd the owner. /run is tmpfs, so a reboot
# starts from a clean slate and the decision is made again.
#
# NOT a networkd-native feature: systemd 258 has no conditional-static address.
# `Address=` is unconditional (it would exist on every cluster, DHCP or not,
# and land in the api leaf's IP SANs -- the objection that kept geekdojo-brain
# #232 from being implemented the wrong way). `LinkLocalAddressing=` is the only
# fallback-shaped setting and it only speaks 169.254. Hence these units.
set -u

MODE="${1:-apply}"

# Injectable for tests; the defaults are the real runtime paths.
LEASE_DIR="${RASPUTIN_FALLBACK_LEASE_DIR:-/run/systemd/netif/leases}"
DROPIN_DIR="${RASPUTIN_FALLBACK_DROPIN_DIR:-/run/systemd/network/20-wired.network.d}"
STATE_DIR="${RASPUTIN_FALLBACK_STATE_DIR:-/run/rasputin/fallback-address}"
SYSCLASS="${RASPUTIN_FALLBACK_SYSCLASS:-/sys/class/net}"
NODE_ENV="${RASPUTIN_FALLBACK_NODE_ENV:-/var/lib/rasputin/node.env}"
DRY_RUN="${RASPUTIN_FALLBACK_DRY_RUN:-0}"
# Indirected so the test suite can substitute recording stubs and exercise the
# real write-and-reload path without a networkd to talk to.
NETWORKCTL="${RASPUTIN_FALLBACK_NETWORKCTL:-networkctl}"
IP="${RASPUTIN_FALLBACK_IP:-ip}"
SYSTEMCTL="${RASPUTIN_FALLBACK_SYSTEMCTL:-systemctl}"
FLOCK="${RASPUTIN_FALLBACK_FLOCK:-flock}"
BUSCTL="${RASPUTIN_FALLBACK_BUSCTL:-busctl}"
SETTLE_DEADLINE="${RASPUTIN_FALLBACK_SETTLE_DEADLINE:-90}"

DROPIN="$DROPIN_DIR/50-rasputin-fallback.conf"
RELEASE_UNIT=rasputin-fallback-address-release.service
# The links mdns-hold turned mDNS off on, one "<ifindex> <name>" per line.
# mdns-restore acts on these and nothing else, so a hold that never took effect
# is never reported as mDNS left off.
MDNS_HELD="$STATE_DIR/mdns-held"

log() { printf 'rasputin-fallback-address: %s\n' "$*" >&2; }
# journald reads a leading <N> as the line's syslog level: 4 warning, 3 error.
log_at() { _la_level=$1; shift; printf '<%s>rasputin-fallback-address: %s\n' "$_la_level" "$*" >&2; }

# The fact. Same test as the release path unit's PathExistsGlob: the shell's *
# skips dot files just as glob(3) does, so networkd's temp files never count.
lease_held() {
	for f in "$LEASE_DIR"/*; do
		[ -e "$f" ] && return 0
	done
	return 1
}

# The leased addresses, one per line: ADDRESS= in each of networkd's lease
# files, the same files (and the same dot-file skip) as lease_held.
lease_addresses() {
	for f in "$LEASE_DIR"/*; do
		[ -r "$f" ] && sed -n 's/^ADDRESS=//p' "$f"
	done
	return 0
}

# apply and release must not interleave: a release that deletes the drop-in
# while an apply is halfway through writing it would leave networkd's view and
# the kernel's out of step. systemd already orders the release unit after the
# apply unit, which covers boot; the lock also covers a manual restart of either.
# The lock waits on the other holder finishing, not on a clock. busybox ships
# flock in this image; if it is somehow missing, say so rather than refuse to
# run, since refusing would strand a no-DHCP box with no address.
take_lock() {
	mkdir -p "$STATE_DIR" || { log "could not create $STATE_DIR"; return 1; }
	if command -v "$FLOCK" >/dev/null 2>&1; then
		exec 9>"$STATE_DIR/lock"
		"$FLOCK" 9 || log "could not take $STATE_DIR/lock - continuing unserialised"
	else
		log "$FLOCK not found - continuing unserialised"
	fi
}

# Every wired link, carrier or not: 20-wired.network (and so the drop-in)
# matches all of them.
wired_links() {
	for d in "$SYSCLASS"/en* "$SYSCLASS"/eth*; do
		[ -e "$d" ] && basename "$d"
	done
}

# The fallback address this box would take: RASPUTIN_FALLBACK_ADDRESS from
# node.env, or the documented default. Sets FALLBACK_ADDRESS. The operator can
# override the address in the seed (it reaches us via node.env), for a bench or
# a site that already uses 192.168.1.0/24 for something else.
resolve_fallback_address() {
	if [ -r "$NODE_ENV" ]; then
		# shellcheck disable=SC1090
		. "$NODE_ENV" 2>/dev/null || true
	fi
	# SET BUT EMPTY is an explicit opt-out; UNSET takes the documented default.
	# Testing the value alone (-n) cannot tell those apart and silently turns an
	# operator's deliberate "" into 192.168.1.2 -- caught by the test suite.
	if [ -n "${RASPUTIN_FALLBACK_ADDRESS+set}" ]; then
		FALLBACK_ADDRESS="$RASPUTIN_FALLBACK_ADDRESS"
	else
		FALLBACK_ADDRESS=192.168.1.2/24
	fi
}

# The IPv4 addresses (with prefix) the kernel holds on link $1, one per line.
# Fails when ip does.
link_addresses() {
	_lad_out=$("$IP" -4 -o addr show dev "$1" 2>/dev/null) || return 1
	printf '%s\n' "$_lad_out" | awk '{ for (i = 1; i < NF; i++) if ($i == "inet") print $(i + 1) }'
}

# The settled fact: a DHCPv4 lease is held, and no wired link holds a 169.254/16
# address or the fallback address. Tied to neither the kernel's dynamic flag (an
# infinite lease is reported permanent) nor to every address being dynamic (a
# second NIC may hold its own). An ip or sysfs failure, or no wired link at all,
# is not settled: the bound in wait-settled decides then. Needs FALLBACK_ADDRESS.
# The fallback address is not residue when it is the lease itself (a DHCP pool
# that hands out 192.168.1.2): an address equal to a lease file's ADDRESS= is
# skipped.
settled() {
	lease_held || return 1
	_st_leases=$(lease_addresses)
	_st_links=$(wired_links)
	[ -n "$_st_links" ] || return 1
	_st_all=""
	while read -r _st_n; do
		_st_addrs=$(link_addresses "$_st_n") || return 1
		_st_all="$_st_all$_st_addrs
"
	done <<EOF
$_st_links
EOF
	while read -r _st_a; do
		case "$_st_a" in 169.254.*) return 1 ;; esac
		if [ -n "$FALLBACK_ADDRESS" ] && [ "${_st_a%%/*}" = "${FALLBACK_ADDRESS%%/*}" ]; then
			case "
$_st_leases
" in
			*"
${_st_a%%/*}
"*) ;;
			*) return 1 ;;
			esac
		fi
	done <<EOF
$_st_all
EOF
	return 0
}

# "link=<n> addresses=<a>,<b>" for each wired link, one per line, for the log.
describe_links() {
	wired_links | while read -r _dl_n; do
		_dl_a=$(link_addresses "$_dl_n" | tr '\n' ',')
		_dl_a=${_dl_a%,}
		printf 'link=%s addresses=%s\n' "$_dl_n" "${_dl_a:-none}"
	done
}

# Sample the settled fact once a second until it holds or SETTLE_DEADLINE
# seconds have passed (EX-2 in EXCEPTIONS.md). Always returns 0: either way the
# next step is to turn mDNS back on.
wait_settled() {
	resolve_fallback_address
	_ws_waited=0
	while ! settled; do
		if [ "$_ws_waited" -ge "$SETTLE_DEADLINE" ]; then
			if lease_held; then _ws_lease=yes; else _ws_lease=no; fi
			describe_links | while read -r _ws_line; do
				log_at 4 "no DHCPv4 lease without boot-time addresses after ${SETTLE_DEADLINE}s - restoring mDNS on the addresses held $_ws_line lease=$_ws_lease"
			done
			return 0
		fi
		sleep 1
		_ws_waited=$((_ws_waited + 1))
	done
	describe_links | while read -r _ws_line; do
		log "address settled $_ws_line waited_s=$_ws_waited"
	done
	return 0
}

# networkd's runtime per-link mDNS setting. $1 ifindex, $2 yes or no. Prints
# busctl's error on failure.
set_link_mdns() {
	{ "$BUSCTL" call org.freedesktop.network1 /org/freedesktop/network1 \
		org.freedesktop.network1.Manager SetLinkMulticastDNS is "$1" "$2" >/dev/null; } 2>&1
}

# Turn mDNS back on for every link in MDNS_HELD. A link that will not take it
# stays in the file, so ExecStopPost's run tries it again. Returns non-zero if
# any link is still held.
mdns_restore() {
	[ -s "$MDNS_HELD" ] || return 0
	_mr_rc=0
	_mr_left=""
	while read -r _mr_idx _mr_n; do
		[ -n "$_mr_idx" ] || continue
		if _mr_err=$(set_link_mdns "$_mr_idx" yes); then
			log "mDNS restored link=$_mr_n"
		else
			log_at 3 "could not turn mDNS back on link=$_mr_n error=$_mr_err - mDNS stays off on $_mr_n until systemd-networkd restarts or the box reboots"
			_mr_left="$_mr_left$_mr_idx $_mr_n
"
			_mr_rc=1
		fi
	done < "$MDNS_HELD"
	if ! { printf '%s' "$_mr_left" > "$MDNS_HELD.tmp" && mv "$MDNS_HELD.tmp" "$MDNS_HELD"; }; then
		log_at 3 "could not rewrite $MDNS_HELD - the next restore tries every link again"
		_mr_rc=1
	fi
	return "$_mr_rc"
}

# Turn mDNS off on every wired link, recording each one held. On the first
# failure, give back what was taken and stop: mDNS is then on everywhere, as it
# was before this hold existed. Always returns 0.
mdns_hold() {
	mkdir -p "$STATE_DIR" || { log_at 4 "could not create $STATE_DIR - mDNS not held"; return 0; }
	: > "$MDNS_HELD" || { log_at 4 "could not write $MDNS_HELD - mDNS not held"; return 0; }
	_mh_links=$(wired_links)
	while read -r _mh_n; do
		[ -n "$_mh_n" ] || continue
		_mh_idx=$(cat "$SYSCLASS/$_mh_n/ifindex" 2>/dev/null)
		if [ -z "$_mh_idx" ]; then
			log_at 4 "could not read the ifindex of link=$_mh_n - mDNS not held, it stays on"
			mdns_restore
			return 0
		fi
		if _mh_err=$(set_link_mdns "$_mh_idx" no); then
			printf '%s %s\n' "$_mh_idx" "$_mh_n" >> "$MDNS_HELD"
			log "mDNS held off until the address settles link=$_mh_n"
		else
			log_at 4 "could not hold mDNS off link=$_mh_n error=$_mh_err - mDNS not held, it stays on"
			mdns_restore
			return 0
		fi
	done <<EOF
$_mh_links
EOF
	return 0
}

case "$MODE" in
	settled)
		resolve_fallback_address
		settled && exit 0
		exit 1 ;;
	wait-settled)
		wait_settled
		exit 0 ;;
	mdns-hold)
		mdns_hold
		exit 0 ;;
	mdns-restore)
		mdns_restore
		exit $? ;;
	hold-wait)
		# Nothing held (a failed hold, or no wired link): nothing to wait for.
		[ -s "$MDNS_HELD" ] || exit 0
		wait_settled
		mdns_restore
		exit $? ;;
esac

# ---------------------------------------------------------------------------
# lease-held: ExecCondition for the release unit.
if [ "$MODE" = "lease-held" ]; then
	lease_held && exit 0
	exit 1
fi

# ---------------------------------------------------------------------------
# release: a lease exists, so the fallback goes.
#
# Removal order, and why there is no `networkctl reconfigure`:
#   1. mark a reload as pending. If this run dies before step 4, the next run
#      still reloads, even though the drop-in is already gone.
#   2. delete the drop-in, so networkd's config no longer asks for the address.
#   3. `ip addr del` the address from every wired link that holds it. It is gone
#      at once, whatever happens next. networkd forgets an IPv4 address the
#      kernel reports removed and does not put it back (address_drop(),
#      networkd-address.c).
#   4. `networkctl reload`. Without this, networkd keeps the old config in
#      memory and re-adds the address the next time it configures the link,
#      e.g. after a cable is pulled and replugged.
#
# The reload is not free, and it cannot be made free on systemd 258. A reload
# that finds a changed drop-in reconfigures the link: network_reload() spots the
# change, manager_reload() calls link_reconfigure(), and link_reconfigure_impl()
# stops the DHCP client. So the DHCP address drops and is re-acquired, exactly
# as `networkctl reconfigure` would do. Skipping the reload is the only way to
# avoid that, and the price would be the stale in-memory Address= above, which
# would put .2 back after the next carrier flap. A second address is the bug
# this fixes, so we pay for one DHCP renewal instead, once per affected boot.
if [ "$MODE" = "release" ]; then
	take_lock

	addr=""
	[ -f "$DROPIN" ] && addr=$(sed -n 's/^Address=//p' "$DROPIN" | head -n 1)

	if [ ! -f "$DROPIN" ] && [ ! -e "$STATE_DIR/reload-pending" ]; then
		log "DHCPv4 lease held and no fallback address applied - nothing to do"
		exit 0
	fi

	if [ "$DRY_RUN" = "1" ]; then
		printf 'WOULD_RELEASE address=%s dropin=%s\n' "${addr:-none}" "$DROPIN"
		exit 0
	fi

	: > "$STATE_DIR/reload-pending" || { log "could not write $STATE_DIR/reload-pending"; exit 1; }
	rm -f "$DROPIN" || { log "could not remove $DROPIN"; exit 1; }

	rc=0
	if [ -n "$addr" ]; then
		for n in $(wired_links); do
			"$IP" -4 -o addr show dev "$n" 2>/dev/null | grep -qF " inet $addr " || continue
			if "$IP" addr del "$addr" dev "$n"; then
				log "removed $addr from $n"
			else
				log "could not remove $addr from $n"
				rc=1
			fi
		done
	fi

	"$NETWORKCTL" reload || { log "networkctl reload failed - networkd may still hold ${addr:-the fallback address}"; exit 1; }
	rm -f "$STATE_DIR/reload-pending"

	log "DHCPv4 lease held - fallback ${addr:-address} released, DHCP has sole ownership"
	printf '\n**** Rasputin OS  |  DHCP lease acquired - fallback address %s released ****\n\n' \
		"${addr%%/*}" > /dev/console 2>/dev/null || true
	exit "$rc"
fi

if [ "$MODE" != "apply" ]; then
	log "unknown mode '$MODE' (expected apply, release, lease-held, settled, wait-settled, mdns-hold, mdns-restore or hold-wait)"
	exit 2
fi

# ---------------------------------------------------------------------------
# apply: the boot-time decision.

resolve_fallback_address

# An empty override is an explicit opt-out, not a fall-through to the default.
if [ -z "$FALLBACK_ADDRESS" ]; then
	log "RASPUTIN_FALLBACK_ADDRESS is empty - fallback disabled by configuration"
	exit 0
fi

case "$FALLBACK_ADDRESS" in
	*[!0-9.]*/*|*/*[!0-9]*) log "ignoring malformed RASPUTIN_FALLBACK_ADDRESS '$FALLBACK_ADDRESS'"; exit 0 ;;
	*/*) ;;
	*) log "RASPUTIN_FALLBACK_ADDRESS '$FALLBACK_ADDRESS' needs a prefix length (e.g. 192.168.1.2/24)"; exit 0 ;;
esac

# The wired uplink, by the same match 20-wired.network uses. Container and
# bridge interfaces (docker0, br-*, veth*) are excluded there and here.
find_link() {
	[ -n "${RASPUTIN_FALLBACK_LINK:-}" ] && { printf '%s' "$RASPUTIN_FALLBACK_LINK"; return; }
	for d in "$SYSCLASS"/en* "$SYSCLASS"/eth*; do
		[ -e "$d" ] || continue
		n=$(basename "$d")
		# Carrier only: an unplugged NIC is not the uplink. 1 = link up.
		[ "$(cat "$d/carrier" 2>/dev/null || echo 0)" = "1" ] || continue
		printf '%s' "$n"
		return
	done
}

LINK="$(find_link)"
if [ -z "$LINK" ]; then
	log "no wired link with carrier - nothing to do"
	exit 0
fi

[ "$DRY_RUN" = "1" ] || take_lock

# A lease already held: DHCP is serving this box, so stay out of the way. This
# is checked under the lock, so a release cannot slip in between the check and
# the write. A lease that arrives AFTER this check is the release unit's job.
if lease_held; then
	log "$LINK has a DHCPv4 lease - leaving addressing to DHCP"
	exit 0
fi

log "$LINK has no DHCPv4 lease - taking $FALLBACK_ADDRESS so the control plane is reachable"

if [ "$DRY_RUN" = "1" ]; then
	printf 'WOULD_APPLY link=%s address=%s dropin=%s\n' "$LINK" "$FALLBACK_ADDRESS" "$DROPIN"
	exit 0
fi

mkdir -p "$DROPIN_DIR" || { log "could not create $DROPIN_DIR"; exit 1; }
# Address only -- deliberately NO Gateway=. The firewall that would be .1 does
# not exist yet (that is the whole premise), and a default route to a dead next
# hop is worse than no default route: it black-holes traffic that link-local
# and, later, the real lease would have carried.
cat > "$DROPIN" <<EOF
# Written by rasputin-fallback-address.service because this controlplane had no
# DHCPv4 lease. rasputin-fallback-address-release.service deletes it as soon as
# a lease exists; it lives on tmpfs, so a reboot starts clean either way.
[Network]
Address=$FALLBACK_ADDRESS
EOF

"$NETWORKCTL" reload || { log "networkctl reload failed"; exit 1; }
"$NETWORKCTL" reconfigure "$LINK" || { log "networkctl reconfigure $LINK failed"; exit 1; }

# Re-arm the release. Its path unit re-checks for a lease whenever the release
# service stops, so stopping it guarantees that a lease which exists now, or
# arrives later, removes what we just added. At boot the release cannot have
# run yet, because it is ordered after this unit; at most a start job is
# waiting, and stopping it only makes the path unit look again. It matters when
# this unit is restarted by hand on a box whose release has already run.
"$SYSTEMCTL" --no-block stop "$RELEASE_UNIT" 2>/dev/null \
	|| log "could not re-arm $RELEASE_UNIT - a later DHCPv4 lease may not release $FALLBACK_ADDRESS"

log "applied - reach the control plane at ${FALLBACK_ADDRESS%%/*} (or by name over mDNS)"
printf '\n**** Rasputin OS  |  no DHCP on this network - control plane at %s ****\n\n' \
	"${FALLBACK_ADDRESS%%/*}" > /dev/console 2>/dev/null || true
exit 0
