#!/bin/sh
#
# ssh-guard-shim.sh — a stand-in for iptables, ip6tables, iptables-restore and
# ip6tables-restore, for test/ssh-guard-test.sh (geekdojo/geekdojo-brain#1299).
# Linked under those four names into a directory put first on PATH. It never
# touches netfilter. It keeps a simulated table in $SHIM_STATE:
#
#   calls                every invocation, "<name> <args...>", one per line
#   <family>.in          the last restore input for the family (ipv4|ipv6)
#   <family>.inputs      every restore input for the family, appended
#   <family>.chain       the chain's rules (-A RASPUTIN-SSH lines) after the
#                        last restore that succeeded
#   <family>.jump.<HOOK> how many RASPUTIN-SSH jumps the hook holds
#
# Failure switches, files in $SHIM_STATE whose content is printed on stderr:
#   fail-<name>          a restore under that name exits 1 and changes nothing
#   fail-<name>-I        an -I under that name exits 1 and adds no jump
S=${SHIM_STATE:?SHIM_STATE is not set}
me=${0##*/}
{
	printf '%s' "$me"
	for a in "$@"; do printf ' %s' "$a"; done
	printf '\n'
} >> "$S/calls"
case "$me" in
	iptables*) fam=ipv4 ;;
	*) fam=ipv6 ;;
esac
case "$me" in
	*-restore)
		cat > "$S/$fam.in"
		cat "$S/$fam.in" >> "$S/$fam.inputs"
		if [ -f "$S/fail-$me" ]; then
			cat "$S/fail-$me" >&2
			exit 1
		fi
		grep '^-A RASPUTIN-SSH ' "$S/$fam.in" > "$S/$fam.chain"
		exit 0
		;;
esac
# -w -t mangle -C|-I HOOK [1] -p tcp --dport 22 -j RASPUTIN-SSH
op=${4:-} hook=${5:-}
n=$(cat "$S/$fam.jump.$hook" 2>/dev/null) || n=0
case "$op" in
	-C)
		[ "$n" -ge 1 ]
		exit
		;;
	-I)
		if [ -f "$S/fail-$me-I" ]; then
			cat "$S/fail-$me-I" >&2
			exit 1
		fi
		echo $((n + 1)) > "$S/$fam.jump.$hook"
		exit 0
		;;
esac
echo "ssh-guard-shim: unexpected call: $me $*" >&2
exit 2
