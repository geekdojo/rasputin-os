#!/bin/sh
#
# gate-shims.sh — TEST HARNESS: failure shims for a start-time gate's tools
# (geekdojo/geekdojo-brain#1009), the store gate's shims
# (test/store-rollback-test.sh) generalised. Sourced, never run. Each shim
# is a script named for its tool in its own directory, so a case puts only
# the one it means ahead of PATH; each runs the real tool afterwards,
# busybox's when SHIM_BB=1 and the host's otherwise, its path fixed when the
# shims are made.
#
#   gate_shims_make DIR
#       Writes DIR/mv/mv, DIR/rm/rm, DIR/chown/chown, DIR/tar/tar and
#       DIR/mkdir/mkdir. Each failure it injects is one line on stderr and
#       one line appended to SHIM_FIRED_LOG.
#         mv     SHIM_MV_RULES names a file of rules "SRC_GLOB DEST N": the
#                Nth call whose source matches SRC_GLOB and whose destination
#                is DEST fails. The gates always call mv -f SRC DEST.
#         rm     fails on any argument matching SHIM_RM_GLOB.
#         chown  appends its arguments, one call per line, to SHIM_CHOWN_LOG;
#                fails when SHIM_CHOWN_FAIL=1.
#         tar    SHIM_TAR_FAIL=create fails `tar -cf FILE ...` after writing
#                part of FILE; =extract fails `tar -xf ARCHIVE -C DIR` after
#                writing part of DIR. Listing and reading a member never fail.
#         mkdir  fails on any argument matching SHIM_MKDIR_GLOB.

gate_shims_make() {
	mkdir -p "$1/mv" "$1/rm" "$1/chown" "$1/tar" "$1/mkdir" || return 1
	_gs_mv=$(command -v mv) _gs_rm=$(command -v rm) _gs_chown=$(command -v chown)
	_gs_tar=$(command -v tar) _gs_mkdir=$(command -v mkdir)
	# shellcheck disable=SC2016 # expanded by the shim, not here
	_gs_fire='echo "$0: injected failure (TEST HARNESS)" >&2; echo "$0 $*" >>"${SHIM_FIRED_LOG:-/dev/null}"'
	cat >"$1/mv/mv" <<SHIM
#!/bin/sh
src=\$2 dest=\$3
if [ -n "\${SHIM_MV_RULES:-}" ]; then
	i=0
	while read -r glob want n; do
		i=\$((i + 1))
		[ "\$dest" = "\$want" ] || continue
		# shellcheck disable=SC2254 # the rule's glob, on purpose
		case "\$src" in \$glob) ;; *) continue ;; esac
		c=\$(cat "\$SHIM_MV_RULES.\$i" 2>/dev/null || echo 0)
		c=\$((c + 1))
		echo "\$c" >"\$SHIM_MV_RULES.\$i"
		if [ "\$c" = "\$n" ]; then $_gs_fire; exit 1; fi
	done <"\$SHIM_MV_RULES"
fi
[ "\${SHIM_BB:-0}" = 1 ] && exec busybox mv "\$@"
exec "$_gs_mv" "\$@"
SHIM
	cat >"$1/rm/rm" <<SHIM
#!/bin/sh
for a in "\$@"; do
	# shellcheck disable=SC2254 # the glob, on purpose
	case "\$a" in \${SHIM_RM_GLOB:-/nonexistent}) $_gs_fire; exit 1 ;; esac
done
[ "\${SHIM_BB:-0}" = 1 ] && exec busybox rm "\$@"
exec "$_gs_rm" "\$@"
SHIM
	cat >"$1/chown/chown" <<SHIM
#!/bin/sh
printf '%s\n' "\$*" >>"\${SHIM_CHOWN_LOG:-/dev/null}"
if [ "\${SHIM_CHOWN_FAIL:-0}" = 1 ]; then $_gs_fire; exit 1; fi
[ "\${SHIM_BB:-0}" = 1 ] && exec busybox chown "\$@"
exec "$_gs_chown" "\$@"
SHIM
	cat >"$1/tar/tar" <<SHIM
#!/bin/sh
case "\${SHIM_TAR_FAIL:-}:\$1" in
	create:-cf) printf 'partial' >"\$2"; $_gs_fire; exit 1 ;;
	extract:-xf) printf 'partial' >"\$4/partial"; $_gs_fire; exit 1 ;;
esac
[ "\${SHIM_BB:-0}" = 1 ] && exec busybox tar "\$@"
exec "$_gs_tar" "\$@"
SHIM
	cat >"$1/mkdir/mkdir" <<SHIM
#!/bin/sh
for a in "\$@"; do
	# shellcheck disable=SC2254 # the glob, on purpose
	case "\$a" in \${SHIM_MKDIR_GLOB:-/nonexistent}) $_gs_fire; exit 1 ;; esac
done
[ "\${SHIM_BB:-0}" = 1 ] && exec busybox mkdir "\$@"
exec "$_gs_mkdir" "\$@"
SHIM
	chmod 0755 "$1/mv/mv" "$1/rm/rm" "$1/chown/chown" "$1/tar/tar" "$1/mkdir/mkdir"
}
