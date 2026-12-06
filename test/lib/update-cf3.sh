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
#   signin VERB                 signin.py's legacy verb, SIGNIN_WHY on failure
#   api_https_wait              0 once the api's HTTPS answers; fails itself
#   identity_realm_wait N RUN ALIVE   0 once realm rasputin answers; IR_LAST
#   status_fetch BODY           smoke-signin.sh's status FETCH
#   console_scan                the secrets scan of the run's logs
#   ssh_guest, qemu_alive       the guest's runner and the QEMU liveness check
# and sets SIGNIN, WORK, HTTPS_PORT, OPERATOR, CONSOLE_HOST, APP_HOST,
# OLD_VERSION, ARCH and BUDGET.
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
