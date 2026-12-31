#!/bin/sh
#
# rasputin-ssh-guard.sh — on a compute node, refuse SSH (tcp/22) going out to
# every other cluster node, and refuse SSH arriving from other compute and
# storage nodes (geekdojo/geekdojo-brain#1299). This script is the only
# enforcer; the control plane only supplies the address list (the roster),
# which the agent writes and then restarts this unit.
#
# USAGE
#   rasputin-ssh-guard.sh apply           what the unit runs, every boot and on
#                                         every agent restart
#   rasputin-ssh-guard.sh render ipv4|ipv6
#                                         print the roster's restore input for
#                                         one family on stdout and touch
#                                         nothing; exit 1 with a sentence on
#                                         stderr when there is no valid roster
#
# THE ROSTER (/var/lib/rasputin/agent-state/cluster-nodes, written by the agent;
# the one Go definition is rasputin-control-plane proto.RenderRosterFile and
# proto.ParseRosterFile). This script checks the same rules on its own, because
# it is the last boundary before root netfilter input:
#   line 1     exactly "rasputin-cluster-nodes 1"
#   each other "<node-id> <role> <address>": node-id [a-z0-9-]+, role one of
#              controlplane|firewall|compute|storage|bmc, address a dotted quad
#              with each octet 0-255 and no leading zero, or lowercase
#              [0-9a-f:]+ holding at least one colon
#   refused    any other line (a blank line, a CR from CRLF line ends, a CIDR,
#              an extra field), an empty file, and a file with no controlplane
#              line. A refused roster never reaches iptables-restore: the
#              rules are built only from fields that passed.
#
# THE RULES. One mangle chain, RASPUTIN-SSH, per family, jumped from PREROUTING
# and OUTPUT with "-p tcp --dport 22". In it:
#   inbound    -s A -p tcp --dport 22 -j DROP, for every address of a compute
#              or storage node other than this node's id;
#   outbound   -d A -p tcp --dport 22 -m addrtype ! --dst-type LOCAL -j DROP,
#              for every address of every node other than this node's id, and
#              for every bmc address, this node's own included: a bmc line
#              names the cluster's board management controller, so a compute
#              that hosts it still refuses SSH to it (geekdojo/geekdojo-brain
#              #1300). A bmc address never gets an inbound rule.
#   The addrtype match means no roster line can drop SSH addressed to this
#   node. In PREROUTING the -s rules catch peers and the -d rules catch
#   forwarded container traffic; in OUTPUT the -d rules catch the host.
#   The closed set, used with no roster or a refused one, is the single rule
#   -p tcp --dport 22 -m addrtype ! --dst-type LOCAL -j DROP: every outbound
#   SSH is refused and inbound is untouched, so the operator keeps access.
#   iptables-restore -w --noflush replaces the chain's content atomically: a
#   restore that fails leaves the last good content in place.
#
# STATES. Each run ends in exactly one.
#   state           reason                         exit  priority  rules
#   not-applicable  role                           0     <6>       nothing touched
#   waiting         missing                        0     <5>       closed set
#   closed          unreadable|malformed|node-id   1     <3>       closed set
#   failed          restore-ipv4|restore-ipv6|     1     <3>       last good set
#                   jump-ipv4|jump-ipv6, comma-joined                kept
#   applied         ok                             0     <6>       the roster's
#
# THE OUTCOME RECORD (read by rasputin-agent, agent/internal/roster):
#   /run/rasputin-ssh-guard/outcome   0600 root, written by rename, kept after
#   the unit exits (RuntimeDirectoryPreserve=yes). One KEY=VALUE per line:
#     state=<state>  reason=<reason>  boot=<boot id or ->
#     roster=<lowercase-hex SHA-256 of the roster file, or - when it is absent
#             or unreadable>; it equals proto.RosterFingerprint of the bytes
#     in4= out4= in6= out6=  the number of inbound and outbound rules rendered
#             per family (the closed set counts as one outbound rule)
#   The journal and console line, one per run:
#     rasputin-ssh-guard: state=<s> reason=<r> roster=<fp> in4= out4= in6=
#     out6= detail="<sentence>"
#   A malformed roster's sentence names the line number, never the line.
#
# COLLABORATORS. The unit is the composition root and sets none of the
# RASPUTIN_SSHGUARD_* overrides; they and the iptables tools found through PATH
# are test seams only, as in rasputin-hostname.sh.
set -u
LC_ALL=C
export LC_ALL

NODE_ENV="${RASPUTIN_SSHGUARD_NODE_ENV:-/var/lib/rasputin/node.env}"
ROSTER="${RASPUTIN_SSHGUARD_ROSTER:-/var/lib/rasputin/agent-state/cluster-nodes}"
RUN="${RASPUTIN_SSHGUARD_RUN:-/run/rasputin-ssh-guard}"
BOOTID_SRC="${RASPUTIN_SSHGUARD_BOOTID:-/proc/sys/kernel/random/boot_id}"
KMSG="${RASPUTIN_SSHGUARD_KMSG:-/dev/kmsg}"

RECORD="$RUN/outcome"
RECORD_TMP="$RUN/.outcome.new"
CHAIN=RASPUTIN-SSH
HOOKS="PREROUTING OUTPUT"
CLOSED_RULE="-A $CHAIN -p tcp --dport 22 -m addrtype ! --dst-type LOCAL -j DROP"

umask 077

# The log line and the record writer: /usr/lib/rasputin/outcome/outcome.sh,
# found beside this script's directory so a test runs the overlay's copy.
OUTCOME_TAG=rasputin-ssh-guard
OUTCOME_KMSG=$KMSG
. "$(dirname "$0")/../outcome/outcome.sh"

# --- inputs ------------------------------------------------------------------

# load_node — sets ROLE and NODE_ID from node.env, which firstboot writes and
# rasputin-hostname.sh sources the same way. Sourced in a subshell, so nothing
# else in it reaches this shell. Fails when there is no node.env or it cannot
# be read.
load_node() {
	ROLE="" NODE_ID=""
	[ -f "$NODE_ENV" ] || return 1
	_ln=$(
		RASPUTIN_NODE_ROLE="" RASPUTIN_NODE_ID=""
		# shellcheck disable=SC1090
		. "$NODE_ENV" >/dev/null 2>&1 || exit 1
		printf '%s\n%s\n' "${RASPUTIN_NODE_ROLE:-}" "${RASPUTIN_NODE_ID:-}"
	) || return 1
	ROLE=$(printf '%s\n' "$_ln" | sed -n 1p)
	NODE_ID=$(printf '%s\n' "$_ln" | sed -n 2p)
	return 0
}

valid_id() {
	case "$1" in
		"" | *[!a-z0-9-]*) return 1 ;;
	esac
	return 0
}

# fingerprint — prints the roster file's SHA-256 (busybox sha256sum on the
# node), or fails when it is not a regular file or cannot be read.
fingerprint() {
	[ -f "$ROSTER" ] || return 1
	_fp=$(sha256sum 2>/dev/null < "$ROSTER") || return 1
	_fp=${_fp%% *}
	case "$_fp" in
		"" | *[!0-9a-f]*) return 1 ;;
	esac
	[ "${#_fp}" -eq 64 ] || return 1
	printf '%s\n' "$_fp"
}

# validate — prints "ok", or "bad N KIND" for the first refused line N, where
# KIND is header, entry or controlplane. Never prints the line's text. Fails
# when the file cannot be read.
validate() {
	awk '
		function octet(o) { return o ~ /^(0|[1-9][0-9]*)$/ && length(o) <= 3 && o + 0 <= 255 }
		function addr(a,   n, p, i) {
			if (index(a, ":") > 0) return a ~ /^[0-9a-f:]+$/
			n = split(a, p, ".")
			if (n != 4) return 0
			for (i = 1; i <= 4; i++) if (!octet(p[i])) return 0
			return 1
		}
		NR == 1 {
			if ($0 != "rasputin-cluster-nodes 1") { print "bad 1 header"; done = 1; exit }
			next
		}
		{
			if ($0 !~ /^[a-z0-9-]+ (controlplane|firewall|compute|storage|bmc) [0-9a-f:.]+$/ || !addr($3)) {
				print "bad " NR " entry"; done = 1; exit
			}
			if ($2 == "controlplane") cp = 1
		}
		END {
			if (done) exit
			if (NR == 0) { print "bad 1 header"; exit }
			if (!cp) { print "bad " NR " controlplane"; exit }
			print "ok"
		}
	' "$ROSTER" 2>/dev/null
}

# --- rendering ---------------------------------------------------------------

# addrs FAMILY SET — the sorted, distinct addresses of FAMILY (ipv4|ipv6) in
# SET (in: compute and storage nodes; out: every node and every bmc), leaving
# out every line under this node's own id except its bmc lines, which the "in"
# filter then drops. Only called on a roster validate accepted.
addrs() {
	awk -v me="$NODE_ID" -v fam="$1" -v set="$2" '
		NR == 1 || ($1 == me && $2 != "bmc") { next }
		set == "in" && $2 != "compute" && $2 != "storage" { next }
		(fam == "ipv6") == (index($3, ":") > 0) { print $3 }
	' "$ROSTER" | sort -u
}

# render FAMILY — the restore input for FAMILY from the roster.
render() {
	printf '*mangle\n:%s - [0:0]\n' "$CHAIN"
	addrs "$1" in | while IFS= read -r _a; do
		printf -- '-A %s -s %s -p tcp --dport 22 -j DROP\n' "$CHAIN" "$_a"
	done
	addrs "$1" out | while IFS= read -r _a; do
		printf -- '-A %s -d %s -p tcp --dport 22 -m addrtype ! --dst-type LOCAL -j DROP\n' "$CHAIN" "$_a"
	done
	printf 'COMMIT\n'
}

closed_set() { printf '*mangle\n:%s - [0:0]\n%s\nCOMMIT\n' "$CHAIN" "$CLOSED_RULE"; }

# --- applying ----------------------------------------------------------------

FAILS=""
FAIL_DETAIL=""

# note_fail TOKEN SENTENCE — a token once, however many hooks failed.
note_fail() {
	case ",$FAILS," in
		*",$1,"*) ;;
		*) FAILS="${FAILS:+$FAILS,}$1" ;;
	esac
	FAIL_DETAIL="${FAIL_DETAIL:+$FAIL_DETAIL }$2"
}

first_line() { printf '%s\n' "$1" | sed -n '1{s/[[:cntrl:]]/ /g;p;}'; }

# apply_family FAMILY RULES — restore RULES, then make sure each hook has its
# one jump. A failed restore leaves the chain as it was and skips the jumps.
apply_family() {
	case "$1" in
		ipv4) _tool=iptables ;;
		*) _tool=ip6tables ;;
	esac
	if ! _err=$({ printf '%s' "$2" | "$_tool-restore" -w --noflush; } 2>&1 >/dev/null); then
		note_fail "restore-$1" "$_tool-restore refused the $1 rules, so the $1 chain keeps its last applied content: $(first_line "$_err")."
		return
	fi
	for _hook in $HOOKS; do
		"$_tool" -w -t mangle -C "$_hook" -p tcp --dport 22 -j "$CHAIN" >/dev/null 2>&1 && continue
		if ! _err=$("$_tool" -w -t mangle -I "$_hook" 1 -p tcp --dport 22 -j "$CHAIN" 2>&1 >/dev/null); then
			note_fail "jump-$1" "$_tool could not add the $_hook jump to $CHAIN for $1: $(first_line "$_err")."
		fi
	done
}

FP=-
IN4=0 OUT4=0 IN6=0 OUT6=0

# finish STATE REASON PRIORITY STATUS DETAIL — write the record, log the line,
# exit. Every apply path ends here.
finish() {
	# A failed write is logged by outcome_record; the line below still carries
	# the outcome.
	outcome_record "$RECORD" "$RECORD_TMP" "state=$1" "reason=$2" \
		"boot=$(outcome_boot_id "$BOOTID_SRC")" "roster=$FP" \
		"in4=$IN4" "out4=$OUT4" "in6=$IN6" "out6=$OUT6" || :
	outcome_log "$3" "state=$1 reason=$2 roster=$FP in4=$IN4 out4=$OUT4 in6=$IN6 out6=$OUT6 detail=\"$5\""
	exit "$4"
}

# settle STATE REASON PRIORITY STATUS DETAIL — finish, unless a family failed,
# in which case the run is failed and says both what it meant to do and why.
settle() {
	if [ -n "$FAILS" ]; then
		finish failed "$FAILS" 3 1 "$5 $FAIL_DETAIL"
	fi
	finish "$@"
}

# apply_closed STATE REASON PRIORITY STATUS DETAIL — the closed set in both
# families, then settle.
apply_closed() {
	IN4=0 OUT4=1 IN6=0 OUT6=1
	_c=$(closed_set)
	apply_family ipv4 "$_c
"
	apply_family ipv6 "$_c
"
	settle "$@"
}

cmd_apply() {
	# The unit's RuntimeDirectory= makes this already; by hand or in a test it
	# may not exist. A record that cannot be written is logged by
	# outcome_record, and the run still decides and logs.
	mkdir -p "$RUN" 2>/dev/null
	FP=$(fingerprint) || FP=-
	if ! load_node; then
		finish not-applicable role 6 0 "This node has no readable $NODE_ENV, so it is not a compute node and no SSH rule was touched."
	fi
	if [ "$ROLE" != compute ]; then
		finish not-applicable role 6 0 "This node's role is not compute, so no SSH rule was touched."
	fi
	if ! valid_id "$NODE_ID"; then
		apply_closed closed node-id 3 1 "The node id in $NODE_ENV is missing or not a valid node id, so this node cannot tell its own roster lines apart and all outbound SSH is refused."
	fi
	if [ ! -e "$ROSTER" ] && [ ! -L "$ROSTER" ]; then
		apply_closed waiting missing 5 0 "There is no cluster roster at $ROSTER yet, so all outbound SSH is refused until the control plane sends one."
	fi
	UNREADABLE="The cluster roster $ROSTER could not be read, so all outbound SSH is refused."
	[ "$FP" != - ] || apply_closed closed unreadable 3 1 "$UNREADABLE"
	verdict=$(validate) || apply_closed closed unreadable 3 1 "$UNREADABLE"
	case "$verdict" in
		ok) ;;
		"bad "*)
			rest=${verdict#bad }
			line=${rest%% *} kind=${rest#* }
			case "$kind" in
				header) why="line $line is not the header rasputin-cluster-nodes 1" ;;
				controlplane) why="it has no controlplane line (it ends at line $line)" ;;
				*) why="line $line is not a valid <node-id> <role> <address> line, with role controlplane, firewall, compute, storage or bmc" ;;
			esac
			apply_closed closed malformed 3 1 "The cluster roster $ROSTER was refused because $why, so all outbound SSH is refused."
			;;
		*) apply_closed closed unreadable 3 1 "$UNREADABLE" ;;
	esac
	r4=$(render ipv4) r6=$(render ipv6)
	IN4=$(printf '%s\n' "$r4" | grep -c -- ' -s ')
	OUT4=$(printf '%s\n' "$r4" | grep -c -- ' -d ')
	IN6=$(printf '%s\n' "$r6" | grep -c -- ' -s ')
	OUT6=$(printf '%s\n' "$r6" | grep -c -- ' -d ')
	apply_family ipv4 "$r4
"
	apply_family ipv6 "$r6
"
	settle applied ok 6 0 "The cluster roster was applied: SSH to other cluster nodes, and from compute and storage nodes, is refused."
}

cmd_render() {
	case "${1:-}" in
		ipv4 | ipv6) ;;
		*) echo "usage: rasputin-ssh-guard.sh render ipv4|ipv6" >&2; exit 2 ;;
	esac
	if ! load_node || ! valid_id "$NODE_ID"; then
		echo "There is no valid node id in $NODE_ENV, so no rules were rendered." >&2
		exit 1
	fi
	if [ "$(validate)" != ok ]; then
		echo "There is no valid cluster roster at $ROSTER, so no rules were rendered." >&2
		exit 1
	fi
	render "$1"
}

case "${1:-}" in
	apply) cmd_apply ;;
	render) shift; cmd_render "$@" ;;
	*) echo "usage: rasputin-ssh-guard.sh apply | render ipv4|ipv6" >&2; exit 2 ;;
esac
