#!/bin/sh
#
# Tests for rasputin-ssh-guard.sh and its unit — the compute node's SSH guard,
# which turns the cluster roster into netfilter rules (geekdojo/geekdojo-brain
# #1299) — and for the agent-pin floor that keeps this OS from shipping against
# an agent that cannot deliver the roster.
#
# Why. The guard is the last boundary before root netfilter input, and it runs
# on every boot of every compute. A roster byte that reached iptables-restore
# unchecked could open or close anything; an inbound rule on a control-plane
# address locks the operator out; a missing roster that failed open would leave
# outbound SSH to every node allowed. So every state is run here, with the
# rules it hands to iptables captured and compared.
#
# How. The real script runs with node.env, the roster, the run directory, the
# boot id and the kmsg sink pointed at scratch files through
# RASPUTIN_SSHGUARD_*, and with test/lib/ssh-guard-shim.sh first on PATH as
# iptables, ip6tables, iptables-restore and ip6tables-restore. The shim keeps a
# simulated table and fails on request. No root and no netfilter: what the real
# kernel and systemd do with these rules is test/ssh-guard-functional.sh.
#
# Shells. Every case runs under each shell in TEST_SHELLS (default: whichever
# of sh, dash and bash are installed), under `busybox sh`, and under
# `busybox sh` with busybox's own applets ahead of PATH (awk, grep, sed, sort,
# sha256sum and the rest), because the image's are busybox's (F-1299-08).
# REQUIRE_BUSYBOX=1 (CI sets it) makes a missing busybox a failure.
#
# Root. The suite refuses to run as root, with a failure and not a skip: root
# reads a mode-000 roster, so the unreadable case would prove nothing.
#
# Run:  sh test/ssh-guard-test.sh               every case
#       sh test/ssh-guard-test.sh --pin-floor   only the real agent pin against
#                                               the real floor (TC-1299-36)
set -u
LC_ALL=C
export LC_ALL

# --- harness ------------------------------------------------------------------
# TC-1299-15: refuse root and a missing busybox before anything else, so the
# self-check at the end can run this file with a PATH holding only a stub id.
if [ "$(id -u)" = 0 ]; then
	echo "FAILED: this suite must not run as root, because root reads a mode-000 roster and the unreadable case would prove nothing." >&2
	exit 1
fi
if [ "${REQUIRE_BUSYBOX:-0}" = "1" ] && ! command -v busybox >/dev/null 2>&1; then
	echo "FAILED: REQUIRE_BUSYBOX=1 but busybox is not installed." >&2
	exit 1
fi

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
FIX="$ROOT/test/fixtures/ssh-guard"
AGENT_MK="$ROOT/package/rasputin-agent/rasputin-agent.mk"
MIN_AGENT="$FIX/roster-min-agent"

# --- the agent-pin floor (plan E5, TC-1299-36) --------------------------------
# The ranking is scripts/calver.sh, the one copy security-floor.sh also sources.
# shellcheck source=scripts/calver.sh
. "$ROOT/scripts/calver.sh"

# agent_pin MK — the RASPUTIN_AGENT_VERSION value in MK, or nothing.
agent_pin() {
	sed -n 's/^RASPUTIN_AGENT_VERSION[[:blank:]]*=[[:blank:]]*\([^[:blank:]]*\)[[:blank:]]*$/\1/p' "$1" 2>/dev/null | head -n 1
}

# pin_floor PIN FLOOR — 0 when PIN ranks at or above FLOOR. Otherwise prints
# one sentence on stdout and returns 1 (below the floor) or 2 (either value is
# not CalVer).
pin_floor() {
	if ! is_calver "$1"; then
		echo "The rasputin-agent pin '$1' is not CalVer (YYYY.MM.PATCH or YYYY.MM.PATCH-dev.N), so it cannot be ranked against the roster floor '$2'."
		return 2
	fi
	if ! is_calver "$2"; then
		echo "The roster floor '$2' is not CalVer (YYYY.MM.PATCH or YYYY.MM.PATCH-dev.N), so the rasputin-agent pin '$1' cannot be ranked against it."
		return 2
	fi
	if above "$2" "$1"; then
		echo "The rasputin-agent pin '$1' is below the roster floor '$2': that agent cannot deliver the cluster roster, so this OS would leave every compute refusing all outbound SSH. Move the agent and api pins to '$2' or later."
		return 1
	fi
	return 0
}

# pin_floor_files MK FLOOR_FILE — pin_floor on the values the two files hold.
pin_floor_files() {
	_floor=$(tr -d ' \t\r\n' < "$2" 2>/dev/null)
	pin_floor "$(agent_pin "$1")" "$_floor"
}

if [ "${1:-}" = --pin-floor ]; then
	if msg=$(pin_floor_files "$AGENT_MK" "$MIN_AGENT"); then
		echo "ssh-guard pin floor: the rasputin-agent pin $(agent_pin "$AGENT_MK") is at or above the roster floor $(tr -d ' \t\r\n' < "$MIN_AGENT")."
		exit 0
	fi
	echo "::error file=package/rasputin-agent/rasputin-agent.mk::$msg"
	exit 1
fi


OVERLAY="$ROOT/board/rasputin/common/rootfs-overlay"
SCRIPT="$OVERLAY/usr/lib/rasputin/ssh-guard/rasputin-ssh-guard.sh"
UNIT="$OVERLAY/etc/systemd/system/rasputin-ssh-guard.service"
AGENT_UNIT="$OVERLAY/etc/systemd/system/rasputin-agent.service"
POST_BUILD="$ROOT/board/rasputin/common/post-build.sh"
SHIM="$ROOT/test/lib/ssh-guard-shim.sh"
VALID="$FIX/roster-valid"
# TC-1299-11, TC-1299-37: the SHA-256 of the shared fixture. The control
# plane's proto.RosterFingerprint test pins the same value for the same bytes.
VALID_SHA=4164936d27bdef8f0cae6f938738adebe080c3854c1d58dc9731167ff19a5937
# TC-1300-23: the shared marked fixture, roster-valid plus "c1 bmc 10.50.0.9",
# byte for byte the control plane's proto/testdata/roster/cluster-nodes-bmc.
# The control plane's proto.RenderRosterFile test pins the same SHA-256.
BMC="$FIX/roster-bmc"
BMC_SHA=d8bed05e60837a7a78e67750fcd65c342638073bb718d213c43363152fa65582
for f in "$SCRIPT" "$UNIT" "$POST_BUILD" "$SHIM" "$VALID" "$MIN_AGENT" \
	"$FIX/render-ipv4.golden" "$FIX/render-ipv6.golden" "$BMC" \
	"$FIX/render-bmc-host-ipv4.golden" "$FIX/render-bmc-host-ipv6.golden" \
	"$FIX/render-bmc-other-ipv4.golden" "$FIX/render-bmc-other-ipv6.golden"; do
	[ -f "$f" ] || { echo "FAILED: the file $f is missing." >&2; exit 1; }
done
. "$ROOT/test/lib/unit-directives.sh"

if [ -z "${TEST_SHELLS:-}" ]; then
	TEST_SHELLS=""
	for s in sh dash bash; do
		command -v "$s" >/dev/null 2>&1 && TEST_SHELLS="$TEST_SHELLS $s"
	done
fi

TMP=$(mktemp -d)
trap 'chmod -R u+rwx "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT

SHIM_DIR="$TMP/shim"
mkdir -p "$SHIM_DIR"
for n in iptables ip6tables iptables-restore ip6tables-restore; do
	ln -s "$SHIM" "$SHIM_DIR/$n"
done

BUSYBOX_DIR=""
if command -v busybox >/dev/null 2>&1; then
	BUSYBOX_DIR="$TMP/busybox-applets"
	mkdir -p "$BUSYBOX_DIR"
	for applet in awk grep sed sort sha256sum cat mkdir mv chmod rm tr head wc dirname; do
		printf '#!/bin/sh\nexec busybox %s "$@"\n' "$applet" > "$BUSYBOX_DIR/$applet"
		chmod 0755 "$BUSYBOX_DIR/$applet"
	done
	TEST_SHELLS="$TEST_SHELLS busybox_sh busybox_applets"
fi

pass=0
fail=0
SH=""

ok() {
	if [ "$2" = 0 ]; then
		pass=$((pass + 1))
	else
		fail=$((fail + 1))
		printf '  FAIL [%s] %s\n' "$SH" "$1" >&2
		[ -n "${3:-}" ] && printf '       %s\n' "$3" | head -20 >&2
	fi
	return 0
}
yes_if() { if "$@"; then echo 0; else echo 1; fi; }
not() { if "$@"; then return 1; else return 0; fi; }
perms() { ls -l "$1" 2>/dev/null | cut -c1-10; }
inode() { ls -i "$1" 2>/dev/null | awk '{ print $1 }'; }
rec() { sed -n "s/^$1=//p" "$RUN/outcome" 2>/dev/null; }
nlines() { if [ -s "$1" ]; then wc -l < "$1" | tr -d ' \t'; else echo 0; fi; }
# prio_lines N — the lines of the run's stdout at priority <N>.
prio_lines() { grep -c "^<$1>rasputin-ssh-guard: " "$W/stdout"; }
sha_of() {
	if [ "$SH" = busybox_applets ]; then busybox sha256sum < "$1"; else sha256sum < "$1"; fi | awk '{ print $1 }'
}

CLOSED_IN='*mangle
:RASPUTIN-SSH - [0:0]
-A RASPUTIN-SSH -p tcp --dport 22 -m addrtype ! --dst-type LOCAL -j DROP
COMMIT'

# setup [ROLE] [ID] — a fresh scratch node: node.env for ROLE and ID (default
# compute and c1; ROLE "none" writes no node.env), an empty run directory, a
# boot id, an empty kmsg sink and an empty simulated table.
setup() {
	W=$(mktemp -d "$TMP/w.XXXXXX")
	RUN="$W/run"
	ST="$W/shim"
	ROSTER="$W/cluster-nodes"
	mkdir -p "$RUN" "$ST"
	: > "$ST/calls"
	printf '%s\n' b00710d0-0000-4000-8000-000000001299 > "$W/bootid"
	: > "$W/kmsg"
	_role=${1-compute} _id=${2:-c1}
	if [ "$_role" != none ]; then
		printf "RASPUTIN_NODE_ROLE='%s'\nRASPUTIN_NODE_ID='%s'\nRASPUTIN_CLUSTER_ID='rasputin'\n" "$_role" "$_id" > "$W/node.env"
	fi
}

# guard ARGS... — the script under $SH, with the shim first on PATH; stdout,
# stderr and the exit status apart.
guard() {
	case "$SH" in
		busybox_sh | busybox_applets) set -- busybox sh "$SCRIPT" "$@" ;;
		*) set -- "$SH" "$SCRIPT" "$@" ;;
	esac
	_path="$SHIM_DIR:$PATH"
	[ "$SH" = busybox_applets ] && _path="$SHIM_DIR:$BUSYBOX_DIR:$PATH"
	PATH="$_path" SHIM_STATE="$ST" \
		RASPUTIN_SSHGUARD_NODE_ENV="$W/node.env" RASPUTIN_SSHGUARD_ROSTER="$ROSTER" \
		RASPUTIN_SSHGUARD_RUN="$RUN" RASPUTIN_SSHGUARD_BOOTID="$W/bootid" \
		RASPUTIN_SSHGUARD_KMSG="$W/kmsg" \
		"$@" > "$W/stdout" 2> "$W/stderr"
	RC=$?
}

# closed_only LABEL — both families' last restore input is exactly the closed
# set, and nothing but the closed set was ever restored.
closed_only() {
	for _f in ipv4 ipv6; do
		ok "$1: the $_f restore input is exactly the closed rule" \
			"$(yes_if test "$(cat "$ST/$_f.inputs" 2>/dev/null)" = "$CLOSED_IN")" "$(cat "$ST/$_f.inputs" 2>/dev/null)"
		ok "$1: no $_f -s rule was restored" "$(yes_if not grep -q -- ' -s ' "$ST/$_f.inputs")"
	done
}

# Rosters --------------------------------------------------------------------
HEADER='rasputin-cluster-nodes 1'
CP_LINE='cp controlplane 10.50.0.2'
# bad_roster FILE LINE — header, the cp line, then LINE as line 3.
bad_roster() { printf '%s\n%s\n%s\n' "$HEADER" "$CP_LINE" "$2" > "$1"; }

for SH in $TEST_SHELLS; do
	echo "== $SH"

	# --- TC-1299-01: the golden render, both families, self left out -------------
	setup
	cp "$VALID" "$ROSTER"
	for fam in ipv4 ipv6; do
		guard render "$fam"
		ok "TC-1299-01 render $fam exits 0" "$(yes_if test "$RC" = 0)" "rc=$RC $(cat "$W/stderr")"
		ok "TC-1299-01 render $fam matches the golden file" \
			"$(yes_if cmp -s "$W/stdout" "$FIX/render-$fam.golden")" "$(diff "$FIX/render-$fam.golden" "$W/stdout" | head -10)"
		cp "$W/stdout" "$W/render-$fam"
		ok "TC-1299-01 render $fam is one *mangle block with the chain and COMMIT" \
			"$(yes_if test "$(grep -c '^\*' "$W/stdout")/$(sed -n 1p "$W/stdout")/$(sed -n 2p "$W/stdout")/$(sed -n '$p' "$W/stdout")" = "1/*mangle/:RASPUTIN-SSH - [0:0]/COMMIT")"
	done
	for a in 10.50.0.10 100.64.0.10 'fd7a:115c:a1e0::10 '; do
		ok "TC-1299-01 no rule carries c1's own address $a" \
			"$(yes_if not grep -qF -- " $a" "$W/render-ipv4" "$W/render-ipv6")"
	done
	got=$(sed -n 's/^-A RASPUTIN-SSH -s \([^ ]*\) -p tcp --dport 22 -j DROP$/\1/p' "$W/render-ipv4" | tr '\n' ' ')
	ok "TC-1299-01 the IPv4 -s set is exactly c2's and s1's IPv4 addresses" \
		"$(yes_if test "$got" = "10.50.0.20 10.50.0.30 100.64.0.20 100.64.0.30 ")" "got: $got"
	got=$(sed -n 's/^-A RASPUTIN-SSH -d \([^ ]*\) -p tcp --dport 22 -m addrtype ! --dst-type LOCAL -j DROP$/\1/p' "$W/render-ipv4" | tr '\n' ' ')
	ok "TC-1299-01 the IPv4 -d set is every IPv4 address of c2, s1, cp and fw, both of fw's" \
		"$(yes_if test "$got" = "10.50.0.1 10.50.0.2 10.50.0.20 10.50.0.30 100.64.0.1 100.64.0.2 100.64.0.20 100.64.0.30 203.0.113.7 ")" "got: $got"
	got=$(sed -n 's/^-A RASPUTIN-SSH -s \([^ ]*\) .*/\1/p' "$W/render-ipv6" | tr '\n' ' ')
	ok "TC-1299-01 the IPv6 -s set is c2's and s1's mesh IPv6" \
		"$(yes_if test "$got" = "fd7a:115c:a1e0::20 fd7a:115c:a1e0::30 ")" "got: $got"
	got=$(sed -n 's/^-A RASPUTIN-SSH -d \([^ ]*\) .*/\1/p' "$W/render-ipv6" | tr '\n' ' ')
	ok "TC-1299-01 the IPv6 -d set is the mesh IPv6 of c2, s1, cp and fw" \
		"$(yes_if test "$got" = "fd7a:115c:a1e0::1 fd7a:115c:a1e0::2 fd7a:115c:a1e0::20 fd7a:115c:a1e0::30 ")" "got: $got"

	# --- TC-1299-14 (render half): no comment match and no raw table -------------
	for f in "$W/render-ipv4" "$W/render-ipv6"; do
		ok "TC-1299-14 the rendered rules use no comment match and no raw table ($(basename "$f"))" \
			"$(yes_if not grep -qE -- 'comment|\*raw|-t raw' "$f")"
	done

	# --- TC-1299-02: cp and fw sharing subnets with peers never get a -s rule ----
	setup
	{
		printf '%s\n' "$HEADER"
		printf '%s\n' 'c1 compute 10.9.0.11' 'c2 compute 10.9.0.12' 'c3 compute 10.9.0.13' \
			'cp controlplane 10.9.0.2' 'cp controlplane 10.9.0.3' 'fw firewall 10.9.0.1' \
			'fw firewall fd7a:115c:a1e0::1' 's1 storage 10.9.0.14' 's1 storage fd7a:115c:a1e0::14'
	} > "$W/r2"
	for r in "$VALID" "$W/r2"; do
		cp "$r" "$ROSTER"
		cpfw=$(awk '$2 == "controlplane" || $2 == "firewall" { print $3 }' "$r")
		for fam in ipv4 ipv6; do
			guard render "$fam"
			srcs=$(sed -n 's/^-A RASPUTIN-SSH -s \([^ ]*\) .*/\1/p' "$W/stdout")
			hit=""
			for a in $srcs; do
				printf '%s\n' "$cpfw" | grep -qxF -- "$a" && hit="$hit $a"
			done
			ok "TC-1299-02 no cp or fw address is in a -s rule ($(basename "$r"), $fam)" "$(yes_if test -z "$hit")" "got:$hit"
			ok "TC-1299-02 every rule matches -p tcp --dport 22 ($(basename "$r"), $fam)" \
				"$(yes_if not eval "grep '^-A ' '$W/stdout' | grep -v -- '-p tcp --dport 22 ' >/dev/null")"
			ok "TC-1299-02 no rule matches --sport ($(basename "$r"), $fam)" "$(yes_if not grep -q -- '--sport' "$W/stdout")"
		done
	done

	# --- TC-1299-03: another node's line carrying this node's address ------------
	setup
	{ cat "$VALID"; printf '%s\n' 'c9 compute 10.50.0.10'; } > "$ROSTER"
	guard render ipv4
	ok "TC-1299-03 the -d rule for this node's own address carries addrtype ! --dst-type LOCAL" \
		"$(yes_if grep -qxF -- '-A RASPUTIN-SSH -d 10.50.0.10 -p tcp --dport 22 -m addrtype ! --dst-type LOCAL -j DROP' "$W/stdout")" "$(cat "$W/stdout")"
	ok "TC-1299-03 every -d rule carries addrtype ! --dst-type LOCAL" \
		"$(yes_if not eval "grep -- ' -d ' '$W/stdout' | grep -v -- '-m addrtype ! --dst-type LOCAL -j DROP\$' >/dev/null")"

	# --- TC-1300-22: bmc lines get only the outbound drop ------------------------
	# The marked fixture's one bmc line sits under c1. As c2, c1 is another node:
	# its bmc address is dropped outbound like every other node's. As c1, the
	# BMC host, its own bmc line still gets the outbound drop while its own
	# compute lines get no rule. In neither does a bmc address get a -s rule.
	BMC_A=10.50.0.9
	for row in c2:other c1:host; do
		id=${row%%:*} kind=${row#*:}
		setup compute "$id"
		cp "$BMC" "$ROSTER"
		for fam in ipv4 ipv6; do
			guard render "$fam"
			ok "TC-1300-22 $kind ($id): render $fam exits 0" "$(yes_if test "$RC" = 0)" "rc=$RC $(cat "$W/stderr")"
			ok "TC-1300-22 $kind ($id): render $fam matches render-bmc-$kind-$fam.golden" \
				"$(yes_if cmp -s "$W/stdout" "$FIX/render-bmc-$kind-$fam.golden")" "$(diff "$FIX/render-bmc-$kind-$fam.golden" "$W/stdout" | head -10)"
			cp "$W/stdout" "$W/render-$fam"
		done
		ok "TC-1300-22 $kind ($id): the bmc address $BMC_A gets the outbound drop" \
			"$(yes_if grep -qxF -- "-A RASPUTIN-SSH -d $BMC_A -p tcp --dport 22 -m addrtype ! --dst-type LOCAL -j DROP" "$W/render-ipv4")" "$(cat "$W/render-ipv4")"
		ok "TC-1300-22 $kind ($id): the bmc address $BMC_A gets no inbound -s rule" \
			"$(yes_if not grep -qF -- "-s $BMC_A " "$W/render-ipv4")"
		if [ "$kind" = host ]; then
			for a in 10.50.0.10 100.64.0.10 'fd7a:115c:a1e0::10 '; do
				ok "TC-1300-22 host (c1): no rule carries c1's own compute address $a" \
					"$(yes_if not grep -qF -- " $a" "$W/render-ipv4" "$W/render-ipv6")"
			done
			# The one change from the unmarked roster is the bmc drop.
			ok "TC-1300-22 host (c1): the render is roster-valid's plus the one bmc -d rule" \
				"$(yes_if test "$(grep -vxF -- "-A RASPUTIN-SSH -d $BMC_A -p tcp --dport 22 -m addrtype ! --dst-type LOCAL -j DROP" "$W/render-ipv4")" = "$(cat "$FIX/render-ipv4.golden")")"
		fi
		# TC-1300-23: validate accepts the marked fixture; apply records its SHA.
		guard apply
		ok "TC-1300-23 $kind ($id): the marked fixture applies, exit 0 state=applied reason=ok" \
			"$(yes_if test "$RC/$(rec state)/$(rec reason)" = 0/applied/ok)" "$RC/$(rec state)/$(rec reason) $(cat "$W/stdout")"
		ok "TC-1300-23 $kind ($id): roster= is the marked fixture's pinned SHA-256" \
			"$(yes_if test "$(rec roster)" = "$BMC_SHA")" "$(rec roster)"
	done
	ok "TC-1300-22 host (c1): the counts are 4 10 2 4" \
		"$(yes_if test "$(rec in4) $(rec out4) $(rec in6) $(rec out6)" = '4 10 2 4')" "$(rec in4) $(rec out4) $(rec in6) $(rec out6)"
	for bad in 'c1 bmc 10.50.0.300' 'c9 bmc 10.50.0.0/24' 'c9 bmc 10.50.0.9 extra'; do
		setup
		bad_roster "$ROSTER" "$bad"
		guard apply
		ok "TC-1300-22 malformed bmc line '$bad': exit 1 state=closed reason=malformed" \
			"$(yes_if test "$RC/$(rec state)/$(rec reason)" = 1/closed/malformed)" "$RC/$(rec state)/$(rec reason)"
		ok "TC-1300-22 malformed bmc line '$bad': one <3> line naming line 3" \
			"$(yes_if test "$(nlines "$W/stdout")/$(prio_lines 3)" = 1/1 -a -n "$(grep -F ' line 3 ' "$W/stdout")")" "$(cat "$W/stdout")"
		closed_only "TC-1300-22 malformed bmc line '$bad'"
	done

	# --- TC-1299-04: every malformed roster is closed, and nothing of it is restored
	cr=$(printf '\r')
	# name|line number|roster body, written by the case below
	for row in \
		'wrong header|1' 'missing header|1' 'no controlplane line|2' \
		'jump injection|3' 'CIDR|3' 'octet of 300|3' 'uppercase IPv6|3' \
		'IPv4-mapped IPv6|3' 'zone|3' 'extra field|3' 'unknown role|3' \
		'underscore in id|3' 'uppercase id|3' 'CRLF line ends|1' 'empty file|1'; do
		name=${row%%|*} want=${row#*|}
		setup
		case "$name" in
			'wrong header') printf '%s\n%s\n' 'rasputin-cluster-nodes 2' "$CP_LINE" > "$ROSTER" ;;
			'missing header') printf '%s\n%s\n' "$CP_LINE" 'c2 compute 10.50.0.20' > "$ROSTER" ;;
			'no controlplane line') printf '%s\n%s\n' "$HEADER" 'c2 compute 10.50.0.20' > "$ROSTER" ;;
			'jump injection') bad_roster "$ROSTER" 'c2 compute 1.2.3.4 -j ACCEPT' ;;
			CIDR) bad_roster "$ROSTER" 'c2 compute 10.50.0.0/24' ;;
			'octet of 300') bad_roster "$ROSTER" 'c2 compute 10.50.0.300' ;;
			'uppercase IPv6') bad_roster "$ROSTER" 'c2 compute FD7A:115C:A1E0::20' ;;
			'IPv4-mapped IPv6') bad_roster "$ROSTER" 'c2 compute ::ffff:10.0.0.9' ;;
			zone) bad_roster "$ROSTER" 'c2 compute fe80::1%eth0' ;;
			'extra field') bad_roster "$ROSTER" 'c2 compute 10.50.0.20 extra' ;;
			'unknown role') bad_roster "$ROSTER" 'c2 router 10.50.0.20' ;;
			'underscore in id') bad_roster "$ROSTER" 'c_2 compute 10.50.0.20' ;;
			'uppercase id') bad_roster "$ROSTER" 'C2 compute 10.50.0.20' ;;
			'CRLF line ends') sed "s/\$/$cr/" "$VALID" > "$ROSTER" ;;
			'empty file') : > "$ROSTER" ;;
		esac
		guard apply
		ok "TC-1299-04 $name: exit 1" "$(yes_if test "$RC" = 1)" "rc=$RC"
		ok "TC-1299-04 $name: state=closed reason=malformed" \
			"$(yes_if test "$(rec state)/$(rec reason)" = closed/malformed)" "$(rec state)/$(rec reason)"
		ok "TC-1299-04 $name: exactly one line on stdout, at <3>, naming line $want" \
			"$(yes_if test "$(nlines "$W/stdout")/$(prio_lines 3)" = 1/1 -a -n "$(grep -F " line $want" "$W/stdout")")" "$(cat "$W/stdout")"
		ok "TC-1299-04 $name: nothing on stderr" "$(yes_if test ! -s "$W/stderr")" "$(cat "$W/stderr")"
		closed_only "TC-1299-04 $name"
		# No byte of the refused line reaches restore: the input is the closed set,
		# so this holds by the check above; the jump-injection text is checked by
		# name as well.
		ok "TC-1299-04 $name: no ACCEPT ever reached restore" "$(yes_if not grep -q ACCEPT "$ST/ipv4.inputs" "$ST/ipv6.inputs")"
	done

	# --- TC-1299-05: a missing roster waits; an unreadable one is closed ---------
	setup
	guard apply
	ok "TC-1299-05 missing: exit 0" "$(yes_if test "$RC" = 0)" "rc=$RC"
	ok "TC-1299-05 missing: state=waiting reason=missing" \
		"$(yes_if test "$(rec state)/$(rec reason)" = waiting/missing)" "$(rec state)/$(rec reason)"
	ok "TC-1299-05 missing: one line, at <5>" "$(yes_if test "$(nlines "$W/stdout")/$(prio_lines 5)" = 1/1)" "$(cat "$W/stdout")"
	ok "TC-1299-05 missing: roster=-" "$(yes_if test "$(rec roster)" = -)"
	closed_only "TC-1299-05 missing"
	for kind in mode-000 directory; do
		setup
		if [ "$kind" = mode-000 ]; then cp "$VALID" "$ROSTER"; chmod 000 "$ROSTER"; else mkdir "$ROSTER"; fi
		guard apply
		ok "TC-1299-05 $kind: exit 1" "$(yes_if test "$RC" = 1)" "rc=$RC"
		ok "TC-1299-05 $kind: state=closed reason=unreadable" \
			"$(yes_if test "$(rec state)/$(rec reason)" = closed/unreadable)" "$(rec state)/$(rec reason)"
		ok "TC-1299-05 $kind: one line, at <3>, saying it could not be read" \
			"$(yes_if test "$(nlines "$W/stdout")/$(prio_lines 3)" = 1/1 -a -n "$(grep -F 'could not be read' "$W/stdout")")" "$(cat "$W/stdout")"
		ok "TC-1299-05 $kind: nothing on stderr" "$(yes_if test ! -s "$W/stderr")" "$(cat "$W/stderr")"
		closed_only "TC-1299-05 $kind"
	done

	# --- TC-1299-06: any role but compute touches nothing ------------------------
	for role in controlplane firewall empty none; do
		if [ "$role" = empty ]; then setup ''; else setup "$role"; fi
		cp "$VALID" "$ROSTER"
		label=$role
		[ "$role" = none ] && label="no node.env"
		guard apply
		ok "TC-1299-06 $label: exit 0" "$(yes_if test "$RC" = 0)" "rc=$RC"
		ok "TC-1299-06 $label: state=not-applicable" "$(yes_if test "$(rec state)" = not-applicable)" "$(rec state)"
		ok "TC-1299-06 $label: one line, at <6>" "$(yes_if test "$(nlines "$W/stdout")/$(prio_lines 6)" = 1/1)" "$(cat "$W/stdout")"
		ok "TC-1299-06 $label: no iptables or ip6tables tool was invoked" "$(yes_if test ! -s "$ST/calls")" "$(cat "$ST/calls")"
	done

	# A compute with no valid node id cannot tell its own lines apart: closed,
	# like a malformed roster (the script header's state table).
	for id in '' 'C_1'; do
		setup compute "$id"
		[ -z "$id" ] && printf "RASPUTIN_NODE_ROLE='compute'\n" > "$W/node.env"
		cp "$VALID" "$ROSTER"
		guard apply
		ok "node id '$id': exit 1, state=closed reason=node-id" \
			"$(yes_if test "$RC/$(rec state)/$(rec reason)" = 1/closed/node-id)" "$RC/$(rec state)/$(rec reason)"
		ok "node id '$id': one line, at <3>" "$(yes_if test "$(nlines "$W/stdout")/$(prio_lines 3)" = 1/1)" "$(cat "$W/stdout")"
		closed_only "node id '$id'"
	done

	# --- TC-1299-07: -w --noflush, check before insert, one jump per hook --------
	setup
	cp "$VALID" "$ROSTER"
	guard apply
	cp "$ST/calls" "$W/calls1"
	guard apply
	ok "TC-1299-07 both runs exit 0" "$(yes_if test "$RC" = 0)" "rc=$RC"
	ok "TC-1299-07 every restore used -w --noflush" \
		"$(yes_if test "$(grep -c -- '-restore' "$ST/calls")" = 4 -a "$(grep -c -- '-restore -w --noflush$' "$ST/calls")" = 4)" "$(cat "$ST/calls")"
	for tool in iptables ip6tables; do
		fam=ipv4
		[ "$tool" = ip6tables ] && fam=ipv6
		for hook in PREROUTING OUTPUT; do
			chk="$tool -w -t mangle -C $hook -p tcp --dport 22 -j RASPUTIN-SSH"
			ins="$tool -w -t mangle -I $hook 1 -p tcp --dport 22 -j RASPUTIN-SSH"
			c=$(grep -nxF -- "$chk" "$W/calls1" | head -n 1 | cut -d: -f1)
			i=$(grep -nxF -- "$ins" "$W/calls1" | head -n 1 | cut -d: -f1)
			before=1
			[ -n "$c" ] && [ -n "$i" ] && [ "$c" -lt "$i" ] && before=0
			ok "TC-1299-07 $tool $hook: the first run checks with -C before it inserts with -I 1" "$before" "$(cat "$W/calls1")"
			ok "TC-1299-07 $tool $hook: one jump after two runs" "$(yes_if test "$(cat "$ST/$fam.jump.$hook")" = 1)" "$(cat "$ST/$fam.jump.$hook")"
		done
		ok "TC-1299-07 $tool: the second run inserted nothing" \
			"$(yes_if test "$(grep -c -- "^$tool .* -I " "$ST/calls")" = 2)" "$(cat "$ST/calls")"
	done

	# --- TC-1299-08: a failed restore keeps that family's last good chain --------
	for tool in iptables ip6tables; do
		fam=ipv4 other=ipv6
		[ "$tool" = ip6tables ] && fam=ipv6 other=ipv4
		setup
		cp "$VALID" "$ROSTER"
		guard apply
		cp "$ST/$fam.chain" "$W/good"
		# A second roster without c2, so a restore that went through would change
		# both chains.
		grep -v '^c2 ' "$VALID" > "$ROSTER"
		printf '%s\n%s\n' "$tool-restore v1.8.11 (legacy): line 4 failed" "second line" > "$ST/fail-$tool-restore"
		guard apply
		ok "TC-1299-08 $tool-restore fails: exit 1" "$(yes_if test "$RC" = 1)" "rc=$RC"
		ok "TC-1299-08 $tool-restore fails: state=failed reason=restore-$fam" \
			"$(yes_if test "$(rec state)/$(rec reason)" = "failed/restore-$fam")" "$(rec state)/$(rec reason)"
		ok "TC-1299-08 $tool-restore fails: one <3> line naming $fam, $tool-restore and the first stderr line" \
			"$(yes_if test "$(nlines "$W/stdout")/$(prio_lines 3)" = 1/1 -a -n "$(grep -F "$tool-restore refused the $fam rules" "$W/stdout" | grep -F 'line 4 failed')")" "$(cat "$W/stdout")"
		ok "TC-1299-08 $tool-restore fails: the second stderr line is not logged" "$(yes_if not grep -q 'second line' "$W/stdout")"
		ok "TC-1299-08 $tool-restore fails: the $fam chain is unchanged" "$(yes_if cmp -s "$W/good" "$ST/$fam.chain")"
		ok "TC-1299-08 $tool-restore fails: the $other chain holds the new roster's rules" \
			"$(yes_if not grep -qE '10\.50\.0\.20 |::20 ' "$ST/$other.chain")" "$(cat "$ST/$other.chain")"
		ok "TC-1299-08 $tool-restore fails: roster= is the file's SHA-256" \
			"$(yes_if test "$(rec roster)" = "$(sha_of "$ROSTER")")" "$(rec roster)"
	done

	# --- TC-1299-09: a failed jump is failed ------------------------------------
	for tool in iptables ip6tables; do
		fam=ipv4
		[ "$tool" = ip6tables ] && fam=ipv6
		setup
		cp "$VALID" "$ROSTER"
		printf '%s\n' "$tool: No chain/target/match by that name." > "$ST/fail-$tool-I"
		guard apply
		ok "TC-1299-09 $tool -I fails: exit 1" "$(yes_if test "$RC" = 1)" "rc=$RC"
		ok "TC-1299-09 $tool -I fails: state=failed reason=jump-$fam" \
			"$(yes_if test "$(rec state)/$(rec reason)" = "failed/jump-$fam")" "$(rec state)/$(rec reason)"
		ok "TC-1299-09 $tool -I fails: a <3> line naming the chain and $fam" \
			"$(yes_if test "$(prio_lines 3)" = 1 -a -n "$(grep -F "the PREROUTING jump to RASPUTIN-SSH for $fam" "$W/stdout")")" "$(cat "$W/stdout")"
	done

	# --- TC-1299-11: the outcome record in every state --------------------------
	# state|setup|in4 out4 in6 out6
	for row in 'applied|valid|4 9 2 4' 'waiting|none|0 1 0 1' 'closed|malformed|0 1 0 1' \
		'failed|failrestore|4 9 2 4' 'not-applicable|controlplane|0 0 0 0'; do
		st=${row%%|*} rest=${row#*|}
		how=${rest%%|*} counts=${rest#*|}
		if [ "$how" = controlplane ]; then setup controlplane; else setup; fi
		case "$how" in
			valid | controlplane) cp "$VALID" "$ROSTER" ;;
			malformed) bad_roster "$ROSTER" 'c2 compute 10.50.0.20 extra' ;;
			failrestore) cp "$VALID" "$ROSTER"; echo boom > "$ST/fail-iptables-restore" ;;
		esac
		guard apply
		ok "TC-1299-11 $st: the record says state=$st" "$(yes_if test "$(rec state)" = "$st")" "$(cat "$RUN/outcome" 2>/dev/null)"
		keys=$(sed 's/=.*//' "$RUN/outcome" | tr '\n' ' ')
		ok "TC-1299-11 $st: the record holds state reason boot roster in4 out4 in6 out6" \
			"$(yes_if test "$keys" = 'state reason boot roster in4 out4 in6 out6 ')" "$keys"
		ok "TC-1299-11 $st: boot= is the boot id" "$(yes_if test "$(rec boot)" = b00710d0-0000-4000-8000-000000001299)"
		got="$(rec in4) $(rec out4) $(rec in6) $(rec out6)"
		ok "TC-1299-11 $st: the counts are $counts" "$(yes_if test "$got" = "$counts")" "got: $got"
		ok "TC-1299-11 $st: the record is mode 0600" "$(yes_if test "$(perms "$RUN/outcome")" = -rw-------)" "$(perms "$RUN/outcome")"
		ok "TC-1299-11 $st: no temp file is left" "$(yes_if test ! -e "$RUN/.outcome.new")"
		if [ -f "$ROSTER" ]; then
			ok "TC-1299-11 $st: roster= is the file's sha256sum" \
				"$(yes_if test "$(rec roster)" = "$(sha_of "$ROSTER")")" "$(rec roster) vs $(sha_of "$ROSTER")"
		fi
		if [ "$st" = applied ]; then
			# The rendered counts, read back from what was restored.
			got="$(grep -c ' -s ' "$ST/ipv4.in") $(grep -c ' -d ' "$ST/ipv4.in") $(grep -c ' -s ' "$ST/ipv6.in") $(grep -c ' -d ' "$ST/ipv6.in")"
			ok "TC-1299-11 applied: the counts match the restored rules" "$(yes_if test "$got" = "$counts")" "restored: $got"
			ok "TC-1299-11 applied: roster= is the shared fixture's pinned SHA-256" \
				"$(yes_if test "$(rec roster)" = "$VALID_SHA")" "$(rec roster)"
			first=$(inode "$RUN/outcome")
			guard apply
			ok "TC-1299-11 applied: the next run replaces the record by rename (new inode)" \
				"$(yes_if test -n "$first" -a "$first" != "$(inode "$RUN/outcome")")"
		fi
	done
	setup
	cp "$VALID" "$ROSTER"
	chmod 0500 "$RUN"
	guard apply
	chmod 0700 "$RUN"
	ok "TC-1299-11 unwritable record directory: outcome_record's <3> line says only the journal carries the outcome" \
		"$(yes_if grep -q '^<3>rasputin-ssh-guard: The outcome record .* could not be written, so only this journal line carries the outcome\.$' "$W/stdout")" "$(cat "$W/stdout")"
	ok "TC-1299-11 unwritable record directory: the run's own outcome line is still logged" \
		"$(yes_if grep -q '^<6>rasputin-ssh-guard: state=applied reason=ok ' "$W/stdout")" "$(cat "$W/stdout")"
	ok "TC-1299-11 unwritable record directory: the outcome line reached the kmsg sink" \
		"$(yes_if grep -q '^<6>rasputin-ssh-guard: state=applied reason=ok ' "$W/kmsg")"

	# --- TC-1299-12: the bad line is named by number, never quoted ---------------
	setup
	MARK=zq7marker1299
	{
		printf '%s\n' "$HEADER" "$CP_LINE" 'c2 compute 10.50.0.20' 'c3 compute 10.50.0.30' \
			'fw firewall 10.50.0.1' 's1 storage 10.50.0.40'
		printf 'c4 compute 10.50.0.50 %s\n' "$MARK"
	} > "$ROSTER"
	guard apply
	ok "TC-1299-12 the <3> line names line 7" "$(yes_if grep -q '^<3>rasputin-ssh-guard: .*line 7 ' "$W/stdout")" "$(cat "$W/stdout")"
	for out in "$W/stdout" "$W/stderr" "$W/kmsg" "$RUN/outcome" "$ST/ipv4.inputs" "$ST/ipv6.inputs"; do
		ok "TC-1299-12 the marker is not in $(basename "$out")" "$(yes_if not grep -qF "$MARK" "$out")"
	done
done

# --- TC-1300-23: the shared marked fixture's bytes ----------------------------
SH=static
ok "TC-1300-23 roster-bmc is 453 bytes" "$(yes_if test "$(wc -c < "$BMC" | tr -d ' ')" = 453)"
ok "TC-1300-23 roster-bmc holds no CR" "$(yes_if not grep -q "$(printf '\r')" "$BMC")"
ok "TC-1300-23 roster-bmc ends in LF" "$(yes_if test "$(tail -c 1 "$BMC" | od -An -c | tr -d ' ')" = '\n')"
ok "TC-1300-23 roster-bmc has the pinned SHA-256" \
	"$(yes_if test "$(sha256sum < "$BMC" | awk '{ print $1 }')" = "$BMC_SHA")" "$(sha256sum < "$BMC")"

# --- TC-1299-13: the unit, statically -----------------------------------------
D=$(directives "$UNIT")
ok "TC-1299-13 Type=oneshot" "$(yes_if test "$(values "$D" Service Type)" = oneshot)"
ok "TC-1299-13 no RemainAfterExit=yes" "$(yes_if not eval 'values "$D" Service RemainAfterExit | grep -qix yes')"
ok "TC-1299-13 RequiresMountsFor=/var/lib/rasputin" "$(yes_if eval 'words "$D" Unit RequiresMountsFor | grep -qxF /var/lib/rasputin')"
ok "TC-1299-13 After=rasputin-firstboot.service" "$(yes_if eval 'words "$D" Unit After | grep -qxF rasputin-firstboot.service')"
for u in docker.service tailscaled.service rasputin-agent.service; do
	ok "TC-1299-13 Before= names $u" "$(yes_if eval 'words "$D" Unit Before | grep -qxF $u')"
done
# systemd keeps the last assignment; a finite span has a non-zero number and no "infinity".
TSS=$(values "$D" Service TimeoutStartSec | tail -n 1)
ok "TC-1299-13 TimeoutStartSec= in [Service] is finite (not absent, 0 or infinity)" \
	"$(yes_if eval 'printf "%s\n" "$TSS" | grep -Eqx "([0-9]+(us|ms|s|sec|m|min|h|hr)?[[:blank:]]*)+" && printf "%s\n" "$TSS" | grep -q "[1-9]"')" "TimeoutStartSec='$TSS'"
# --- TC-1299-46: the agent's start timeout covers two stuck guard runs ------
# The agent restarts the guard up to twice before READY=1, so its own start
# timeout must outlast two of the guard's, with 60 s for the rest of its
# start-up. test/ssh-guard-functional.sh runs the same relation under systemd.
AD=$(directives "$AGENT_UNIT")
G_TSS=$(span_seconds "$TSS")
A_TSS=$(span_seconds "$(values "$AD" Service TimeoutStartSec | tail -n 1)")
ok "TC-1299-46 rasputin-agent.service is Type=notify, so its TimeoutStartSec bounds the time to READY=1" \
	"$(yes_if test "$(values "$AD" Service Type | tail -n 1)" = notify)"
ok "TC-1299-46 rasputin-agent.service sets TimeoutStartSec= in [Service] in whole seconds" \
	"$(yes_if test -n "$A_TSS")" "TimeoutStartSec='$(values "$AD" Service TimeoutStartSec | tail -n 1)'"
ok "TC-1299-46 the guard's TimeoutStartSec reads in whole seconds" "$(yes_if test -n "$G_TSS")" "TimeoutStartSec='$TSS'"
ok "TC-1299-46 the agent's TimeoutStartSec (${A_TSS:-?} s) is at least 2 x the guard's (${G_TSS:-?} s) + 60 s" \
	"$(yes_if test -n "$A_TSS" -a -n "$G_TSS" -a "${A_TSS:-0}" -ge $((2 * ${G_TSS:-0} + 60)))"
ok "TC-1299-13 RuntimeDirectory=rasputin-ssh-guard" "$(yes_if test "$(values "$D" Service RuntimeDirectory)" = rasputin-ssh-guard)"
ok "TC-1299-13 RuntimeDirectoryPreserve=yes" "$(yes_if test "$(values "$D" Service RuntimeDirectoryPreserve)" = yes)"
ok "TC-1299-13 StartLimitIntervalSec=0" "$(yes_if test "$(values "$D" Unit StartLimitIntervalSec)" = 0)"
ok "TC-1299-13 WantedBy=multi-user.target" "$(yes_if test "$(values "$D" Install WantedBy)" = multi-user.target)"
ok "TC-1299-13 ExecStart runs the script's apply" \
	"$(yes_if test "$(values "$D" Service ExecStart)" = '/usr/lib/rasputin/ssh-guard/rasputin-ssh-guard.sh apply')"
ok "TC-1299-13 the unit sets none of the script's test overrides" "$(yes_if not eval 'printf "%s\n" "$D" | grep -q RASPUTIN_SSHGUARD_')"
ok "TC-1299-13 post-build.sh holds the enable symlink" \
	"$(yes_if grep -qF 'ln -sf /etc/systemd/system/rasputin-ssh-guard.service' "$POST_BUILD")"
ok "TC-1299-13 post-build.sh links it into multi-user.target.wants" \
	"$(yes_if grep -qF '"$TARGET_DIR/etc/systemd/system/multi-user.target.wants/rasputin-ssh-guard.service"' "$POST_BUILD")"
ok "TC-1299-13 no rasputin-ssh-guard.path in the overlay" "$(yes_if test -z "$(find "$OVERLAY" -name 'rasputin-ssh-guard.path')")"
ok "TC-1299-13 no rasputin-ssh-guard.path in post-build.sh" "$(yes_if not grep -q 'rasputin-ssh-guard\.path' "$POST_BUILD")"

# --- TC-1299-14: the kernel fragments keep mangle and addrtype ----------------
for opt in CONFIG_IP_NF_MANGLE=y CONFIG_IP6_NF_MANGLE=y CONFIG_IP6_NF_IPTABLES=y CONFIG_NETFILTER_XT_MATCH_ADDRTYPE=y; do
	ok "TC-1299-14 the N100 fragment keeps $opt" "$(yes_if grep -qx "$opt" "$ROOT/board/rasputin/n100/linux.fragment")"
done
for opt in CONFIG_IP_NF_MANGLE=y CONFIG_NETFILTER_XT_MATCH_ADDRTYPE=y; do
	ok "TC-1299-14 the Pi fragment keeps $opt" "$(yes_if grep -qx "$opt" "$ROOT/board/rasputin/rpi/linux.fragment")"
done
ok "TC-1299-14 the closed rule uses no comment match and no raw table" \
	"$(yes_if not eval 'grep -E "CLOSED_RULE=|closed_set\(\)" "$SCRIPT" | grep -qE "comment|raw"')"

# --- TC-1299-36: the agent-pin floor -----------------------------------------
SH=pin-floor
F=2026.12.2-dev.253
for pin in 2026.12.2-dev.253 2026.12.2-dev.254 2026.12.2 2026.12.3; do
	msg=$(pin_floor "$pin" "$F"); r=$?
	ok "TC-1299-36 pin $pin passes the floor $F" "$(yes_if test "$r" = 0 -a -z "$msg")" "rc=$r $msg"
done
for pin in 2026.12.2-dev.252 2026.12.1; do
	msg=$(pin_floor "$pin" "$F"); r=$?
	ok "TC-1299-36 pin $pin fails as below the floor, naming the pin and the floor" \
		"$(yes_if test "$r" = 1 -a -n "$(printf '%s' "$msg" | grep -F "'$pin' is below the roster floor '$F'")")" "rc=$r $msg"
done
for pin in 2026.12.2-rc1 ''; do
	msg=$(pin_floor "$pin" "$F"); r=$?
	ok "TC-1299-36 pin '$pin' fails as not CalVer" \
		"$(yes_if test "$r" = 2 -a -n "$(printf '%s' "$msg" | grep -F "'$pin' is not CalVer")")" "rc=$r $msg"
done
# One ranking: security-floor.sh sources calver.sh and holds no copy of it.
SF="$ROOT/scripts/security-floor.sh"
ok "TC-1299-36 security-floor.sh sources scripts/calver.sh" "$(yes_if grep -qxF '. "$(dirname "$0")/calver.sh"' "$SF")"
for fn in is_calver cmp_num above; do
	ok "TC-1299-36 only calver.sh defines $fn()" \
		"$(yes_if test "$(grep -l "^$fn()" "$SF" "$ROOT/scripts/calver.sh" "$0" | tr '\n' ' ')" = "$ROOT/scripts/calver.sh ")"
done
out=$(sh "$ROOT/test/security-floor-test.sh" 2>&1); r=$?
ok "TC-1299-36 test/security-floor-test.sh passes" "$(yes_if test "$r" = 0)" "$(printf '%s' "$out" | tail -5)"
# The check reads the pin line and the floor file the way the CI step does.
ok "TC-1299-36 the real rasputin-agent.mk pin reads as CalVer" "$(yes_if is_calver "$(agent_pin "$AGENT_MK")")" "$(agent_pin "$AGENT_MK")"
ok "TC-1299-36 the real floor file reads as CalVer" "$(yes_if is_calver "$(tr -d ' \t\r\n' < "$MIN_AGENT")")"
printf 'RASPUTIN_AGENT_VERSION = 2026.12.2-dev.253\nRASPUTIN_AGENT_SITE = x\n' > "$TMP/at.mk"
printf 'RASPUTIN_AGENT_VERSION = 2026.12.2-dev.252\n' > "$TMP/below.mk"
printf '%s\n' "$F" > "$TMP/floor"
ok "TC-1299-36 a .mk pin at the floor file's value passes" "$(yes_if eval 'pin_floor_files "$TMP/at.mk" "$TMP/floor" >/dev/null')"
ok "TC-1299-36 a .mk pin below the floor file's value fails" "$(yes_if not eval 'pin_floor_files "$TMP/below.mk" "$TMP/floor" >/dev/null')"

# --- TC-1299-15: the harness refuses root and a missing busybox ---------------
SH=harness
SH_BIN=$(command -v sh)
for row in root:0 nobusybox:1000; do
	name=${row%%:*} uid=${row#*:}
	stub="$TMP/stub-$name"
	mkdir -p "$stub"
	printf '#!%s\necho %s\n' "$SH_BIN" "$uid" > "$stub/id"
	chmod 0755 "$stub/id"
	out=$(PATH="$stub" REQUIRE_BUSYBOX=1 "$SH_BIN" "$0" 2>&1); rc=$?
	ok "TC-1299-15 $name: the suite exits non-zero" "$(yes_if test "$rc" != 0)" "rc=$rc"
	ok "TC-1299-15 $name: it says why in a sentence starting FAILED:" \
		"$(yes_if eval 'printf "%s" "$out" | grep -q "^FAILED: .*\.$"')" "$out"
done
case "$TEST_SHELLS" in
	*busybox_applets*) ok "TC-1299-15 the busybox applets row ran" 0 ;;
	*) [ "${REQUIRE_BUSYBOX:-0}" = 1 ] && ok "TC-1299-15 the busybox applets row ran" 1 ;;
esac

echo "ssh-guard tests (shells:$TEST_SHELLS): $pass passed, $fail failed"
[ "$fail" -eq 0 ]
