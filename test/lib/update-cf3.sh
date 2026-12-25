#!/bin/sh
#
# update-cf3.sh — the update smoke's operator glue at each boot: the doors and
# collaborators the operator's sign-ins share, boot 1's operator for the
# base's path (CF-2's legacy-register, or the CF-3 make), the CF-3 sign-ins
# after the update and after the fallback (geekdojo/geekdojo-brain#1152), and
# the secrets scan's gate. Sourced by test/update-smoke.sh after
# smoke-signin.sh, never run; test/smoke-signin-test.sh runs each function
# against stubs.
#
# The caller defines, before any call:
#   pass MSG / fail MSG         one assertion's verdict (fail counts it)
#   valid_version, ver_cmp      from the overlay's version-gate/version.sh
#   signin VERB                 signin.py's legacy verb, SIGNIN_WHY on failure
#   api_https_wait              0 once the api's HTTPS answers; fails itself
#   identity_realm_wait N RUN ALIVE   0 once realm rasputin answers; IR_LAST
#   status_fetch BODY           smoke-signin.sh's status FETCH
#   console_scan                the secrets scan of the run's logs
#   ssh_guest, qemu_alive       the guest's runner and the QEMU liveness check
# and sets SIGNIN, WORK, HTTPS_PORT, OPERATOR, CONSOLE_HOST, APP_HOST,
# OLD_VERSION, ARCH and BUDGET; and, for the identity version gate's leg
# (geekdojo/geekdojo-brain#1009), KC_PIN (the build's Keycloak version) and
# CF3_COPY_LIB (test/lib/identity-copy.sh).
#
#   operator_env
#       smoke-signin.sh's collaborators for the operator, which the move and
#       the CF-3 leg share: signin.py, the operator's 0700 state, the doors
#       file (written here), the base's controlplane CA and the HTTPS hostfwd.
#       1, with SG_FAIL set, when the doors file cannot be written.
#   cf3_status_probe
#       The CF-3 sign-ins' PROBE for sign-in being ready, recorded in its own
#       file ($WORK/status-cf3.log).
#   cf3_boot1
#       Boot 1's operator for CF3_MODE (ss_cf3_mode's word): `old` registers
#       it through the old console ceremony; `bench` prints one ::notice::
#       (arm64 masks the identity service; IDT-16 is the bench's); `signin`
#       waits for realm rasputin, then makes the operator. Sets CF3_MADE=yes
#       only when the make passed; every other `signin` path is one fail.
#       Clears SG_FAIL first, so a doors file that cannot be written is that
#       fail (under set -u, sg_fail on an unset SG_FAIL would end the run).
#   cf3_signin_again BOOT
#       BOOT 2 (after the update) or 3 (on the old slot after the fallback):
#       when CF3_MODE is `signin`, the operator boot 1 made signs in again
#       after the api's wait (and, on boot 3, the realm's). A skip, when boot
#       1 made no operator, prints one line (boot 1 has already failed the
#       leg); a failed api wait has failed the run itself; every other
#       failure is one fail.
#   status_record_wanted BOOT
#       0 when BOOT's TC-01 record of GET /api/auth/status runs: on boot 2
#       for an old base (BASE_CEREMONY old), and on boots 2 and 3 for a
#       CF-3 leg whose operator boot 1 made (CF3_MADE yes), where a
#       firstRun:true after the update or after the fallback, however brief,
#       is a first run open to the network (F-1152-06). 1 otherwise: the
#       arm64 identity leg, an amd64 one whose boot 1 has already failed, and
#       an old base's boot 3.
#   status_record_start BOOT
#       When status_record_wanted BOOT, starts TC-01's poller (ss_status_record over status_fetch, up to
#       BUDGET reads a second) in the background before BOOT's QEMU, into
#       $WORK/status-bootBOOT.log (STATUS_LOG; STATUS_STOP is its stop
#       file); SR_PID is the poller. Prints the record's path.
#   status_record_end BOOT
#       Stops the poller SR_PID names, if any, and prints the verdict
#       (ss_status_verdict) as one pass or one fail naming BOOT.
#   needles_scan
#       console_scan, whenever the sign-in client saved a secret (a non-empty
#       $WORK/operator/needles), even when a later step failed.
#   cf3_rollback_want BASE NEW COPY
#       What the identity version gate's record must say on boot 3, on the
#       base's slot after the fallback (#1009): `current` when NEW is not
#       newer than BASE, `restored` when it is and COPY is yes (a pre-update
#       copy was written in boot 1), `refused` when it is and COPY is no.
#       A version that does not parse prints why and returns 2, so the
#       caller ends the run.
#   cf3_copy_boot1
#       Boot 1, amd64, after the api has stopped (#1009): whether the base
#       ships the identity version gate, read over SSH (CF3_GATE yes or no).
#       When it does: the base's marker is read (CF3_BASE_KC), the identity
#       database is stopped, and the pre-update copy is written to
#       /var/lib/rasputin/identity-preupdate.tar by identity_copy_make (TEST
#       HARNESS: the smoke's direct `rauc install` bypasses the api's
#       copy_identity), one pass or one fail, CF3_COPY yes or no. When it does
#       not: one ::notice::. When the fact or the base's marker cannot be
#       read, CF3_WHY says so and it returns 2, so the caller ends the run.
#       arm64 masks the identity service: nothing runs.
#   persist_grown LABEL MIB
#       One pass or one fail: growpart.log holds a grown: line followed by an
#       already-full: line, and the persistent filesystem is at least MIB MiB,
#       so the run is on a data partition the size a board's is.
#   cf3_space LABEL
#       Prints the persistent partition's size, used and free space, and the
#       size of each piece the identity copy-back needs at once: the live
#       data, the pre-update copy, the set-aside copy and its .partial, and the
#       unpacked copy. A record, not an assertion.
#   cf3_gate_cause LABEL
#       Prints why the identity version gate did not restore: its record's
#       reason, and the unit's journal for this boot, which holds the failed
#       command's own error (the gate's reason names no tool). The journal is
#       kept in $WORK/gate-cause.log too, so the secrets scan reads it.
#   cf3_boot3_record
#       Prints what boot 3 leaves unasserted, on both arches: cf3_space, the
#       secrets store's version gate outcome and reason, and on arm64 one
#       ::notice:: that the identity copy-back did not run. No assertion.
#   cf3_gate_boot3
#       Boot 3, when the base ships the gate: waits for the gate's record,
#       then one pass or one fail on its outcome being cf3_rollback_want's;
#       on `restored`, the set-aside copy 0600 0:0 and the marker at the
#       base's version, each one pass or one fail. Prints cf3_gate_cause
#       when the outcome is not the wanted one. 2, with CF3_WHY, when cf3_rollback_want ends the run.

operator_env() {
	# shellcheck disable=SC2034 # read by smoke-signin.sh
	SS_SIGNIN="$SIGNIN" SS_STATE="$WORK/operator" SS_DOORS="$WORK/doors.json" SS_CA="$WORK/operator/mesh-ca.pem"
	# shellcheck disable=SC2034 # read by smoke-signin.sh
	SS_CONNECT="127.0.0.1:${HTTPS_PORT}" SS_LABEL="$OPERATOR"
	ss_doors_file "$CONSOLE_HOST" "$APP_HOST" "$SS_DOORS" \
		|| { sg_fail "the doors file $SS_DOORS could not be written"; return 1; }
}

cf3_status_probe() { ss_status_probe status_fetch "$WORK/status-cf3.log"; }

cf3_boot1() {
	CF3_MADE="" SG_FAIL=""
	# shellcheck disable=SC2153 # CF3_MODE is the caller's (ss_cf3_mode's word)
	case "$CF3_MODE" in
		old)
			if signin legacy-register; then
				pass "boot 1: $OPERATOR registered on $OLD_VERSION through the old console ceremony"
			else
				fail "boot 1: $OPERATOR could not be registered on $OLD_VERSION: $SIGNIN_WHY"
			fi
			;;
		bench)
			echo "::notice::update-smoke ($ARCH): the base $OLD_VERSION is an identity release (its /api/auth/status has firstRun); arm64 masks the identity service here (Bryce, 2026-11-08), so the CF-3 operator's sign-in after the update and the fallback is IDT-16 on the bench (geekdojo/geekdojo-brain#1018): no operator, TC-01 record, move or boot-3 operator check runs"
			;;
		signin)
			if ! identity_realm_wait 2 ssh_guest qemu_alive; then
				fail "boot 1: realm rasputin never answered on $OLD_VERSION: $IR_LAST"
			elif operator_env && ss_operator_make "sso-$CONSOLE_HOST" qemu_alive; then
				CF3_MADE=yes
				pass "boot 1: the CF-3 operator $OPERATOR was made on $OLD_VERSION (roles $SS_MADE_ROLES), its recovery codes saved and a passkey at sso-$CONSOLE_HOST"
			else
				fail "boot 1: the CF-3 operator could not be made on $OLD_VERSION: $SG_FAIL"
			fi
			;;
	esac
}

cf3_signin_again() {
	[ "$CF3_MODE" = signin ] || return 0
	if [ "$CF3_MADE" != yes ]; then
		echo "boot $1: the CF-3 sign-in is skipped: boot 1 did not make the operator, and has failed the leg"
		return 0
	fi
	api_https_wait || return 0
	if [ "$1" = 2 ]; then _cf3_where="after the update"; else _cf3_where="on the old slot after the fallback"; fi
	if [ "$1" != 2 ] && ! identity_realm_wait 2 ssh_guest qemu_alive; then
		fail "boot $1: realm rasputin never answered $_cf3_where: $IR_LAST"
	elif ss_operator_signin "sso-$CONSOLE_HOST" cf3_status_probe qemu_alive; then
		pass "boot $1: the CF-3 operator $OPERATOR signed in $_cf3_where by passkey (roles $SS_PASSKEY_ROLES) and by password and recovery code (roles $SS_RECOVERY_ROLES)"
	else
		fail "boot $1: the CF-3 operator $OPERATOR could not sign in $_cf3_where: $SG_FAIL"
	fi
}

status_record_wanted() { { [ "$1" = 2 ] && [ "$BASE_CEREMONY" = old ]; } || [ "$CF3_MADE" = yes ]; }

status_record_start() {
	status_record_wanted "$1" || return 0
	STATUS_LOG="$WORK/status-boot$1.log" STATUS_STOP="$WORK/status-boot$1.stop"
	rm -f "$STATUS_LOG" "$STATUS_STOP"
	ss_status_record status_fetch "$STATUS_LOG" "$STATUS_STOP" "$BUDGET" 1 &
	SR_PID=$!
	echo "boot $1: TC-01's record of GET /api/auth/status is $STATUS_LOG"
}

status_record_end() {
	[ -n "$SR_PID" ] || return 0
	: >"$STATUS_STOP"
	wait "$SR_PID" 2>/dev/null
	SR_PID=""
	if _sv=$(ss_status_verdict "$STATUS_LOG"); then
		pass "boot $1: TC-01 first run stayed closed from the first answer ($_sv; record $STATUS_LOG)"
	else
		fail "boot $1: TC-01 first run was not shown closed from the first answer: $(printf '%s' "$_sv" | tr '\n' ' ')(record $STATUS_LOG)"
	fi
}

needles_scan() {
	if [ -s "$WORK/operator/needles" ]; then console_scan; fi
}

cf3_rollback_want() {
	for _cw_v in "$1" "$2"; do
		valid_version "$_cw_v" || { echo "the identity version '$_cw_v' does not parse, so what the version gate must record after the fallback is unknown"; return 2; }
	done
	case "$(ver_cmp "$2" "$1"):$3" in
		equal:* | older:*) echo current ;;
		newer:yes) echo restored ;;
		newer:no) echo refused ;;
		*) echo "comparing the identity versions $2 and $1 failed, so what the version gate must record after the fallback is unknown"; return 2 ;;
	esac
}

CF3_IDRB=/usr/lib/rasputin/identity/rasputin-identity-rollback.sh
CF3_MARKER=/var/lib/rasputin/identity/keycloak-version
CF3_COPY_PATH=/var/lib/rasputin/identity-preupdate.tar

cf3_copy_boot1() {
	CF3_GATE="" CF3_COPY=no CF3_BASE_KC="" CF3_WHY=""
	[ "$ARCH" = amd64 ] || return 0
	CF3_GATE=$(ssh_guest "if [ -f $CF3_IDRB ]; then echo yes; elif [ -e /usr/lib/rasputin ]; then echo no; fi" 2>/dev/null | tr -d '\r')
	case "$CF3_GATE" in
		yes) ;;
		no)
			echo "::notice::update-smoke ($ARCH): the base $OLD_VERSION has no identity version gate, so no pre-update identity copy is written and boot 3's gate check does not run (geekdojo/geekdojo-brain#1009)"
			return 0
			;;
		*)
			CF3_WHY="whether the base $OLD_VERSION ships the identity version gate could not be read over SSH (got '${CF3_GATE:-<nothing>}'), so what boot 3 should record is unknown"
			return 2
			;;
	esac
	CF3_BASE_KC=$(ssh_guest "cat $CF3_MARKER" 2>/dev/null | tr -d '\r')
	valid_version "$CF3_BASE_KC" || {
		CF3_WHY="the base $OLD_VERSION ships the identity version gate, but its marker $CF3_MARKER could not be read over SSH (got '${CF3_BASE_KC:-<nothing>}'), so what boot 3 should record is unknown"
		return 2
	}
	if ssh_guest "systemctl stop keycloak-db.service
$(cat "$CF3_COPY_LIB")
identity_copy_make /var/lib/rasputin/identity-db/data '$CF3_BASE_KC' $CF3_COPY_PATH" >/dev/null 2>&1; then
		CF3_COPY=yes
		pass "boot 1: the pre-update identity copy at $CF3_BASE_KC was written to $CF3_COPY_PATH (TEST HARNESS: the direct rauc install bypasses the api's copy)"
		_cc_got=$(ssh_guest "ls -ln $CF3_COPY_PATH | awk '{ print \$1, \$3 \":\" \$4 }'; tar -xOf $CF3_COPY_PATH identity/keycloak-version" 2>/dev/null | tr -d '\r')
		if [ "$_cc_got" = "-rw------- 0:0
$CF3_BASE_KC" ]; then
			pass "boot 1: the copy is 0600 0:0 and its identity/keycloak-version is the base marker $CF3_BASE_KC"
		else
			fail "boot 1: the copy is not 0600 0:0 holding identity/keycloak-version $CF3_BASE_KC (got '$(printf '%s' "$_cc_got" | tr '\n' ' ')')"
		fi
	else
		fail "boot 1: the pre-update identity copy could not be written to $CF3_COPY_PATH on $OLD_VERSION"
	fi
}

CF3_PERSIST=/var/lib/rasputin

persist_grown() {
	_pg=$(ssh_guest "awk '\$2 == \"grown:\" { g = 1 } g && \$2 == \"already-full:\" { a = 1 } END { print (a ? \"yes\" : \"no\") }' $CF3_PERSIST/growpart.log; df -k $CF3_PERSIST | awk 'NR == 2 { print int(\$2 / 1024) }'" 2>/dev/null | tr -d '\r' | tr '\n' ' ')
	_pg_mib=${_pg#* }
	_pg_mib=${_pg_mib% }
	case "$_pg_mib" in '' | *[!0-9]*) _pg_mib=0 ;; esac
	if [ "${_pg%% *}" = yes ] && [ "$_pg_mib" -ge "$2" ]; then
		pass "$1: the persistent partition grew to fill the disk, as on a board ($_pg_mib MiB)"
	else
		fail "$1: the persistent partition did not grow to fill the disk: growpart.log grown then already-full '${_pg%% *}', filesystem $_pg_mib MiB, want at least $2: $(ssh_guest "cat $CF3_PERSIST/growpart.log" 2>&1 | tr -d '\r' | tr '\n' '|')"
	fi
}

cf3_space() {
	ssh_guest "df -k $CF3_PERSIST
for p in identity-db/data identity-preupdate.tar identity-rolled-back.tar identity-rolled-back.tar.partial identity-db/data/.rasputin-rollback-new; do
	if [ -e $CF3_PERSIST/\$p ]; then du -sk $CF3_PERSIST/\$p; else echo \"absent $CF3_PERSIST/\$p\"; fi
done" 2>&1 | tr -d '\r' | sed "s/^/    $1 space (KiB): /"
}

cf3_gate_cause() {
	ssh_guest "sed -n 's/^reason=/reason: /p' /run/rasputin-identity-rollback/outcome
journalctl -b -u keycloak-db.service -o short-monotonic --no-pager | head -n 60" 2>&1 | tr -d '\r' >"$WORK/gate-cause.log"
	sed "s/^/    $1 cause: /" "$WORK/gate-cause.log"
}

cf3_boot3_record() {
	cf3_space "boot 3"
	ssh_guest "cat /run/rasputin-store-rollback/outcome" 2>&1 | tr -d '\r' | sed 's/^/    boot 3 store gate: /'
	[ "$ARCH" = arm64 ] || return 0
	echo "::notice::update-smoke ($ARCH): the identity service is masked here, so the identity copy-back after the fallback did not run and this leg says nothing about it"
}

cf3_record_probe() {
	_cr=$(ssh_guest "sed -n 's/^outcome=//p' /run/rasputin-identity-rollback/outcome" 2>/dev/null | tr -d '\r')
	[ -n "$_cr" ] && printf '%s\n' "$_cr"
}

cf3_gate_boot3() {
	CF3_WHY=""
	[ "$CF3_GATE" = yes ] || return 0
	# shellcheck disable=SC2034 # read by the caller, which ends the run with it
	_cg_want=$(cf3_rollback_want "$CF3_BASE_KC" "$KC_PIN" "$CF3_COPY") || { CF3_WHY=$_cg_want; return 2; }
	if ! ss_wait "boot 3: the identity version gate's record" "$BUDGET" "$SS_POLL" cf3_record_probe qemu_alive >/dev/null; then
		fail "boot 3: the identity version gate wrote no record on the old slot (want $_cg_want)"
		cf3_gate_cause "boot 3"
		return 0
	fi
	if [ "$SS_LAST" = "$_cg_want" ]; then
		pass "boot 3: the identity version gate recorded $_cg_want (base $CF3_BASE_KC, update $KC_PIN, copy $CF3_COPY)"
	else
		fail "boot 3: the identity version gate recorded '$SS_LAST', want $_cg_want (base $CF3_BASE_KC, update $KC_PIN, copy $CF3_COPY)"
		cf3_gate_cause "boot 3"
	fi
	[ "$_cg_want" = restored ] || return 0
	_cg_aside=$(ssh_guest "ls -ln /var/lib/rasputin/identity-rolled-back.tar" 2>/dev/null | tr -d '\r' | awk '{ print $1, $3 ":" $4 }')
	if [ "$_cg_aside" = "-rw------- 0:0" ]; then
		pass "boot 3: the set-aside identity copy is 0600 0:0"
	else
		fail "boot 3: the set-aside identity copy is '${_cg_aside:-absent}', want -rw------- 0:0"
	fi
	_cg_m=$(ssh_guest "cat $CF3_MARKER" 2>/dev/null | tr -d '\r')
	if [ "$_cg_m" = "$CF3_BASE_KC" ]; then
		pass "boot 3: the identity version marker is the base's $CF3_BASE_KC"
	else
		fail "boot 3: the identity version marker is '${_cg_m:-<unread>}', want the base's $CF3_BASE_KC"
	fi
}
