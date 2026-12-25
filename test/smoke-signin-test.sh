#!/bin/sh
# Tests for test/lib/smoke-signin.sh, the boot smoke's first-run sign-in
# wrapper and its fact polls (geekdojo/geekdojo-brain#993, TC-993-22), and
# the update smoke's move facts and the step sequence both smokes share
# (geekdojo/geekdojo-brain#1012, TC-1012-08 to -11, -16 and -19), and the
# CF-3 leg's path choice, operator make and sign-ins, and the update
# smoke's operator glue at each boot in test/lib/update-cf3.sh
# (geekdojo/geekdojo-brain#1152, TC-1152-02 to -04 and -08 to -10, and
# TC-01's first-run-closed record at boots 2 and 3, F-1152-06), and the
# identity version gate's leg of it (geekdojo/geekdojo-brain#1009,
# TC-1009-18): the boot-3 outcome wanted, the boot-1 copy and the boot-3
# record, against a stubbed ssh_guest.
#
# How. smoke_signin runs a stub signin.py (a python3 script that prints the
# line and exits with the status the case puts in its environment, and writes
# a line to stderr); ss_wait runs stub probes and a recording ALIVE with an
# interval of 0, so nothing waits on a clock; the three probes run against
# stub collaborators. What the real signin.py, the guest and the console
# answer is the amd64 boot smoke's (TC-993-13 to TC-993-19). The move's
# facts run against stub FETCHes and RUNNERs (journals in the api's own
# key=value form); the real api's are the update smoke's (TC-1012-01 to -07).
#
# Shells. The cases run under each shell in TEST_SHELLS (default: whichever
# of sh, dash and bash are installed), each sourcing the lib itself.
#
# Run:  sh test/smoke-signin-test.sh
set -u
ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
LIB="$ROOT/test/lib"
for f in "$LIB/checks.sh" "$LIB/smoke-signin.sh" "$ROOT/test/fixtures/smoke-signin/doors-c1.json"; do
	[ -f "$f" ] || { echo "FAILED: the file $f is missing."; exit 1; }
done
for t in python3 jq; do
	command -v "$t" >/dev/null 2>&1 || { echo "FAILED: this test needs $t, and it is not on PATH."; exit 1; }
done
if [ -z "${SS_TEST_SHELL:-}" ]; then
	if [ -z "${TEST_SHELLS:-}" ]; then
		for s in sh dash bash; do
			command -v "$s" >/dev/null 2>&1 && TEST_SHELLS="${TEST_SHELLS:-} $s"
		done
	fi
	rc=0
	for s in $TEST_SHELLS; do
		echo "== cases under $s"
		SS_TEST_SHELL=$s "$s" "$0" || rc=1
	done
	exit "$rc"
fi
# shellcheck source=test/lib/checks.sh
. "$LIB/checks.sh"
# shellcheck source=test/lib/smoke-signin.sh
. "$LIB/smoke-signin.sh"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT INT TERM

# The stub signin.py: prints STUB_LINE (nothing when it is empty), writes one
# stderr line, records its arguments and exits STUB_RC.
cat >"$TMP/signin.py" <<'EOF'
import os, sys
with open(os.environ["STUB_ARGS"], "w") as f:
    f.write("\n".join(sys.argv[1:]) + "\n")
if os.environ.get("STUB_LINE"):
    print(os.environ["STUB_LINE"])
print("level=error event=end exit=" + os.environ["STUB_RC"], file=sys.stderr)
sys.exit(int(os.environ["STUB_RC"]))
EOF
SS_SIGNIN="$TMP/signin.py" SS_STATE="$TMP/state" SS_DOORS="$TMP/doors.json" SS_CA="$TMP/ca.pem"
SS_CONNECT="127.0.0.1:18443" SS_LABEL=owner
export STUB_ARGS="$TMP/args"

# signin RC LINE VERB... — smoke_signin against the stub; sets OUT and RC.
signin() {
	_rc=$1 _line=$2; shift 2
	OUT=$(STUB_RC=$_rc STUB_LINE=$_line smoke_signin "$@"); RC=$?
}
errors() { printf '%s\n' "$OUT" | grep -c '^::error::'; }

echo "== smoke_signin"
signin 0 "signin enrol PASS rp_id=sso-smoke1.local; pages=login-login" enrol passkey
check "a pass returns 0" "$(yes_if test "$RC" = 0)" "rc=$RC"
check "a pass prints signin.py's line and no ::error::" \
	"$(yes_if test "$OUT" = "signin enrol PASS rp_id=sso-smoke1.local; pages=login-login")" "$OUT"
check "the verb, its argument and the fixed options reach signin.py" \
	"$(yes_if test "$(tr '\n' ' ' <"$TMP/args")" = "enrol passkey --state $TMP/state --doors $TMP/doors.json --ca $TMP/ca.pem --connect 127.0.0.1:18443 --label owner --timeout 20 ")" \
	"$(tr '\n' ' ' <"$TMP/args")"

signin 1 "signin enrol FAIL fact=clock: The console refused authenticator_app with HTTP 409: Try again later." enrol totp --jar "$TMP/j"
check "exit 1 is a failure (rc 1)" "$(yes_if test "$RC" = 1)" "rc=$RC"
check "exit 1: exactly one ::error:: line" "$(yes_if test "$(errors)" = 1)" "$OUT"
check "exit 1: it names the fact, the verb and the sentence" \
	"$(yes_if contains "::error::the first-run sign-in failed on the fact 'clock' at signin.py enrol totp --jar $TMP/j: The console refused authenticator_app with HTTP 409: Try again later." "$OUT")" "$OUT"
check "exit 1: signin.py's stderr is indented under it" "$(yes_if contains "    signin: level=error event=end exit=1" "$OUT")" "$OUT"

signin 2 "signin door-page INCONCLUSIVE The page login-error is not login-register." create-account
check "exit 2 is a failure, never a pass (rc 2)" "$(yes_if test "$RC" = 2)" "rc=$RC"
check "exit 2: exactly one ::error:: naming the fact inconclusive" \
	"$(yes_if test "$(errors)" = 1 -a "$(printf '%s\n' "$OUT" | grep -c "fact 'inconclusive' at signin.py create-account: The page login-error")" = 1)" "$OUT"

signin 3 "" sign-in passkey
check "no verdict line: a failure (rc 3)" "$(yes_if test "$RC" = 3)" "rc=$RC"
check "no verdict line: one ::error:: saying signin.py printed none" \
	"$(yes_if test "$(errors)" = 1 -a "$(printf '%s\n' "$OUT" | grep -c 'printed no verdict (exit 3)')" -ge 1)" "$OUT"

echo "== ss_wait"
# A probe that holds from round $HOLD_AT (0: never), counting its calls; an
# ALIVE that records, in order with the probe, that it ran first.
probe() {
	_n=$(($(cat "$TMP/n") + 1)); echo "$_n" >"$TMP/n"; echo probe >>"$TMP/order"
	echo "last /api/auth/me 200"
	[ "$HOLD_AT" != 0 ] && [ "$_n" -ge "$HOLD_AT" ]
}
alive() { echo "alive $1" >>"$TMP/order"; }
wait_run() {
	echo 0 >"$TMP/n"; : >"$TMP/order"
	OUT=$(HOLD_AT=$1 ss_wait "the grant ending the session" 3 0 probe alive); RC=$?
	N=$(cat "$TMP/n")
}
wait_run 0
check "a fact that never holds: rc 1" "$(yes_if test "$RC" = 1)" "rc=$RC"
check "a fact that never holds: the probe ran exactly TRIES times" "$(yes_if test "$N" = 3)" "n=$N"
check "a fact that never holds: exactly one ::error::" "$(yes_if test "$(errors)" = 1)" "$OUT"
check "a fact that never holds: it names the fact and the last state" \
	"$(yes_if contains "::error::the grant ending the session never held in" "$OUT")" "$OUT"
check "a fact that never holds: the last state is the probe's" \
	"$(yes_if contains "3 reads); last: last /api/auth/me 200" "$OUT")" "$OUT"
check "ALIVE ran before the probe each round, told the fact" \
	"$(yes_if test "$(tr '\n' '|' <"$TMP/order")" = "alive the grant ending the session|probe|alive the grant ending the session|probe|alive the grant ending the session|probe|")" \
	"$(tr '\n' '|' <"$TMP/order")"
wait_run 2
check "a fact that holds: rc 0 on the round it holds" "$(yes_if test "$RC" = 0 -a "$N" = 2)" "rc=$RC n=$N"
check "a fact that holds: no ::error::" "$(yes_if test "$(errors)" = 0)" "$OUT"

echo "== the probes"
guest() { printf '%s\r\n' "$GUEST_SAYS"; }
for case in "marker=no totp=unknown|1|marker /run/systemd/timesync/synchronized is absent" \
	"marker=yes totp=false|1|CONFIGURE_TOTP reads false" \
	"marker=yes totp=unknown|1|CONFIGURE_TOTP reads unknown" \
	"marker=yes totp=true|0|the realm offers CONFIGURE_TOTP" \
	"|1|the guest did not answer"; do
	says=${case%%|*} rest=${case#*|}
	want=${rest%%|*} text=${rest#*|}
	OUT=$(GUEST_SAYS=$says ss_sync_probe guest); RC=$?
	check "sync: '$says' is rc $want, saying '$text'" "$(yes_if test "$RC" = "$want")" "rc=$RC $OUT"
	check "sync: '$says' names its state" "$(yes_if contains "$text" "$OUT")" "$OUT"
done

OUT=$(STUB_RC=0 STUB_LINE="signin door-page PASS the door shows its registration form; pages=login-register" ss_door_probe); RC=$?
check "door: door-page's pass holds" "$(yes_if test "$RC" = 0 -a "$OUT" = "the door shows its registration form; pages=login-register")" "rc=$RC $OUT"
OUT=$(STUB_RC=2 STUB_LINE="signin door-page INCONCLUSIVE The door answered account creation with login-error, not login-register." ss_door_probe); RC=$?
check "door: door-page's exit 2 is waiting, its sentence the state" \
	"$(yes_if test "$RC" = 2 -a "$OUT" = "The door answered account creation with login-error, not login-register.")" "rc=$RC $OUT"
check "door: the probe asked door-page with the fixed options" \
	"$(yes_if test "$(head -1 "$TMP/args")" = door-page)" "$(head -1 "$TMP/args")"


# holds EXPR — 0 when the shell expression EXPR holds, else 1: check's STATUS
# for a check of more than one command.
holds() { if eval "$1"; then echo 0; else echo 1; fi; }

echo "== ss_wait honours ALIVE (TC-1012-10)"
# An ALIVE that returns non-zero on round $DEAD_AT (0: never).
dying() { _k=$(($(cat "$TMP/k") + 1)); echo "$_k" >"$TMP/k"; [ "$DEAD_AT" = 0 ] || [ "$_k" -lt "$DEAD_AT" ]; }
dead_run() {
	echo 0 >"$TMP/n"; echo 0 >"$TMP/k"; : >"$TMP/order"
	OUT=$(HOLD_AT=$1 DEAD_AT=$2 ss_wait "the move recording" 5 0 probe dying); RC=$?
	N=$(cat "$TMP/n")
}
dead_run 0 3
check "TC-1012-10 ALIVE failing on round 3: rc 1" "$(yes_if test "$RC" = 1)" "rc=$RC"
check "TC-1012-10 ALIVE failing on round 3: the probe ran only rounds 1 and 2" "$(yes_if test "$N" = 2)" "n=$N"
check "TC-1012-10 ALIVE failing on round 3: exactly one ::error::" "$(yes_if test "$(errors)" = 1)" "$OUT"
check "TC-1012-10 ALIVE failing: the ::error:: names the fact and the last state" \
	"$(yes_if contains "::error::the move recording: stopped after" "$OUT")" "$OUT"
check "TC-1012-10 ALIVE failing: the last state is the probe's" \
	"$(yes_if contains "has failed; last: last /api/auth/me 200" "$OUT")" "$OUT"
dead_run 0 1
check "TC-1012-10 ALIVE failing on round 1: no probe ran, last nothing" \
	"$(yes_if test "$RC:$N" = 1:0)" "rc=$RC n=$N $OUT"
check "TC-1012-10 ALIVE failing on round 1: its ::error:: says nothing was seen" "$(yes_if contains "last: nothing" "$OUT")" "$OUT"
dead_run 2 0
check "TC-1012-10 an ALIVE that always returns 0: the wait holds as before" "$(yes_if test "$RC:$N:$(errors)" = 0:2:0)" "rc=$RC n=$N $OUT"

echo "== the TC-01 record (TC-1012-08)"
# A FETCH that answers from a script: one "CODE BODY" line per call, from
# $TMP/answers (the last line repeats); CODE "-" is no answer.
fetch_script() {
	_c=$(($(cat "$TMP/calls") + 1)); echo "$_c" >"$TMP/calls"
	_a=$(sed -n "${_c}p" "$TMP/answers"); [ -n "$_a" ] || _a=$(tail -1 "$TMP/answers")
	_code=${_a%% *} _body=${_a#* }
	[ "$_code" = - ] && return 7
	printf '%s' "$_body" >"$1"
	printf '%s' "$_code"
}
answers() { printf '%s\n' "$@" >"$TMP/answers"; echo 0 >"$TMP/calls"; }
for c in '200 {"firstRun":false,"ready":true}|200 firstRun=false ready=true' \
	'200 {"firstRun":false,"ready":false}|200 firstRun=false ready=false' \
	'200 {"firstRun":true,"ready":true}|200 firstRun=true ready=true' \
	'200 {"firstRun":false}|200 firstRun=false ready=unknown' \
	'200 |unparsed' '200 not json|unparsed' '200 {"hasUsers":true}|unparsed' '200 {"firstRun":"no"}|unparsed' \
	'200 [1]|unparsed' '503 {"error":"x"}|503' '000 |noanswer' '- |noanswer'; do
	answers "${c%%|*}"
	OUT=$(ss_status_line fetch_script "$TMP/body")
	check "TC-1012-08 a read '${c%%|*}' is recorded as '${c#*|}'" "$(yes_if test "$OUT" = "${c#*|}")" "$OUT"
done
check "TC-1012-08 the read leaves no body file behind" "$(yes_if test ! -e "$TMP/body")" "$(ls "$TMP")"

R="$TMP/status.log"
probe_status() { ss_status_probe fetch_script "$R"; }
for c in '{"firstRun":false,"ready":true}|0' '{"firstRun":false,"ready":false}|1' '{"firstRun":true,"ready":true}|1' \
	'|1' 'not json|1' '{"ready":true}|1'; do
	: >"$R"; answers "200 ${c%|*}"
	OUT=$(probe_status); RC=$?
	want=${c##*|}
	[ "$want" = 0 ] || want=nonzero
	got=$RC; [ "$got" = 0 ] || got=nonzero
	check "TC-1012-08 ss_status_probe on '${c%|*}': $want" "$(yes_if test "$got" = "$want")" "rc=$RC $OUT"
	check "TC-1012-08 ss_status_probe on '${c%|*}' appends its read to the record" "$(yes_if test "$(wc -l <"$R" | tr -d ' ')" = 1)" "$(cat "$R")"
done
: >"$R"; answers '200 {"firstRun":true,"ready":false}' '200 {"firstRun":false,"ready":true}'
OUT=$(ss_wait "sign-in ready" 3 0 probe_status alive); RC=$?
check "TC-1012-08 a firstRun:true read survives ss_wait's command substitution in the record" \
	"$(yes_if test "$RC:$(head -1 "$R")" = "0:200 firstRun=true ready=false")" "rc=$RC $(cat "$R")"
{ echo noanswer; cat "$R"; } >"$R.v"
OUT=$(ss_status_verdict "$R.v"); RC=$?
check "TC-1012-08 ... and the verdict on it fails, naming it" \
	"$(holds '[ "$RC" = 1 ] && contains "why: a read said firstRun:true" "$OUT"')" "rc=$RC $OUT"

# The background record: it stops on the stop file, or after TRIES reads.
: >"$R"; rm -f "$TMP/stop"
answers '- ' '- ' '200 {"firstRun":false,"ready":true}'
ss_status_record fetch_script "$R" "$TMP/stop" 5 0
check "TC-1012-08 ss_status_record makes TRIES reads and no more" \
	"$(yes_if test "$(tr '\n' '|' <"$R")" = "noanswer|noanswer|200 firstRun=false ready=true|200 firstRun=false ready=true|200 firstRun=false ready=true|")" "$(tr '\n' '|' <"$R")"
: >"$R"; : >"$TMP/stop"
ss_status_record fetch_script "$R" "$TMP/stop" 5 0
check "TC-1012-08 ss_status_record reads nothing once the stop file is there" "$(yes_if test ! -s "$R")" "$(cat "$R")"
: >"$R"; rm -f "$TMP/stop"; answers '- '
stopper() { _c=$(($(cat "$TMP/calls") + 1)); echo "$_c" >"$TMP/calls"; [ "$_c" -lt 2 ] || : >"$TMP/stop"; return 7; }
ss_status_record stopper "$R" "$TMP/stop" 50 0
check "TC-1012-08 ss_status_record ends on the stop file made during a read" "$(yes_if test "$(wc -l <"$R" | tr -d ' ')" = 2)" "$(cat "$R")"

# The verdict, on records written by hand.
verdict() { printf '%s\n' "$@" >"$R"; OUT=$(ss_status_verdict "$R"); RC=$?; }
verdict noanswer noanswer "200 firstRun=false ready=false" noanswer "200 firstRun=false ready=true"
check "TC-1012-08 verdict: no-answers, then closed 200s, passes with its counts" \
	"$(yes_if test "$RC:$OUT" = "0:reads=5 noanswer=3 closed=2 open=0 unparsed=0 other=0")" "rc=$RC $OUT"
verdict noanswer "200 firstRun=false ready=false" "200 firstRun=true ready=true"
check "TC-1012-08 verdict: any firstRun:true fails, named" "$(holds '[ "$RC" = 1 ] && contains "why: a read said firstRun:true" "$OUT"')" "rc=$RC $OUT"
verdict noanswer noanswer 503 unparsed
check "TC-1012-08 verdict: no closed 200 (unparsed is never closed) fails" "$(holds '[ "$RC" = 1 ] && contains "why: no read was a 200 saying firstRun:false" "$OUT"')" "rc=$RC $OUT"
verdict "200 firstRun=false ready=true" noanswer "200 firstRun=false ready=true"
check "TC-1012-08 verdict: no no-answer before the first 200 fails" "$(holds '[ "$RC" = 1 ] && contains "why: no read went unanswered before the first 200" "$OUT"')" "rc=$RC $OUT"
# F-1012-11: an unparsed 200 is an answer, so a no-answer after it is not
# "before the first 200".
verdict unparsed noanswer "200 firstRun=false ready=true"
check "TC-1012-08 verdict: an unparsed read before the first no-answer fails (the record began after the api answered)" \
	"$(holds '[ "$RC" = 1 ] && contains "why: no read went unanswered before the first 200" "$OUT"')" "rc=$RC $OUT"
verdict noanswer unparsed "200 firstRun=false ready=true"
check "TC-1012-08 verdict: an unparsed 200 counts as the first answer, not as closed" \
	"$(yes_if test "$RC:$OUT" = "0:reads=3 noanswer=1 closed=1 open=0 unparsed=1 other=0")" "rc=$RC $OUT"
: >"$R"; OUT=$(ss_status_verdict "$R"); RC=$?
check "TC-1012-08 verdict: an empty record fails" "$(yes_if test "$RC" = 1)" "rc=$RC $OUT"

echo "== ss_move_probe and ss_move_alive (TC-1012-09)"
REC="time=t level=INFO msg=\"record: recorded\" job_id=j1 event=identity.move.step step=record outcome=recorded mode=system"
NR="time=t level=ERROR msg=\"check: failed\" job_id=j1 event=identity.move.failed step=check mode=system cause=not_ready"
BAD="time=t level=ERROR msg=\"import: failed\" job_id=j2 event=identity.move.failed step=import mode=system cause=admin_api status=500 kind=server"
NOCAUSE="time=t level=ERROR msg=\"check: failed\" job_id=j3 event=identity.move.failed step=check mode=system"
# F-1012-12: the move's earlier steps log identity.move.step too; only the
# record step's recorded outcome is the fact.
CHECKED="time=t level=INFO msg=\"check: due\" job_id=j1 event=identity.move.step step=check outcome=due mode=system"
IMPORTED="time=t level=INFO msg=\"import: imported\" job_id=j1 event=identity.move.step step=import outcome=imported mode=system accounts=1 renamed=0 left_out=0"
journal() { printf '%s\r\n' "$JOURNAL"; [ "$1" = 'journalctl -u rasputin-api -b -o cat --no-pager' ]; }
silent() { return 255; }
for c in "$REC|0|the move recorded its last step (0 not_ready" \
	"$NR|1|no record step yet (1 not_ready failures so far)" \
	"$NR
$REC|0|the move recorded its last step (1 not_ready" \
	"$NR
$BAD|2|failed cause=admin_api" \
	"$BAD
$REC|2|failed cause=admin_api" \
	"$NOCAUSE|2|failed cause=none" \
	"$CHECKED
$IMPORTED|1|no record step yet (0 not_ready failures so far)" \
	"$CHECKED
$IMPORTED
$REC|0|the move recorded its last step (0 not_ready" \
	"level=INFO msg=hello|1|no record step yet (0 not_ready"; do
	JOURNAL=${c%%|*} rest=${c#*|}
	want=${rest%%|*} said=${rest#*|}
	OUT=$(ss_move_probe journal); RC=$?
	check "TC-1012-09 journal ending '$(printf '%s' "$JOURNAL" | tail -1 | sed 's/.*event=//')': rc $want, '$said'" \
		"$(holds '[ "$RC" = "$want" ] && contains "$said" "$OUT"')" "rc=$RC $OUT"
	OUT=$(ss_move_alive journal); RC=$?
	alive_want=0; [ "$want" = 2 ] && alive_want=1
	check "TC-1012-09 ss_move_alive on it: rc $alive_want" "$(yes_if test "$RC" = "$alive_want")" "rc=$RC $OUT"
done
OUT=$(ss_move_probe silent); RC=$?
check "TC-1012-09 no answer from RUNNER: waiting (1), named" \
	"$(yes_if test "$RC" = 1 -a "$OUT" = "the api's journal did not answer")" "rc=$RC $OUT"
mp() { ss_move_probe journal; }
ma() { ss_move_alive journal; }
JOURNAL="$NR
$BAD
$REC"
echo 0 >"$TMP/n"
OUT=$(ss_wait "the move recording" 5 0 mp ma); RC=$?
check "TC-1012-09 a failure other than not_ready ends the wait at once, though a recorded line follows" \
	"$(holds '[ "$RC" = 1 ] && [ "$(errors)" = 1 ] && contains "the move failed for good: failed cause=admin_api" "$OUT"')" "rc=$RC $OUT"
JOURNAL="$NR"
OUT=$(ss_wait "the move recording" 3 0 mp ma); RC=$?
check "TC-1012-09 not_ready alone keeps waiting until the ceiling" \
	"$(holds '[ "$RC" = 1 ] && contains "never held in" "$OUT" && contains "(3 reads)" "$OUT"')" "rc=$RC $OUT"

echo "== ss_session_admin (geekdojo/geekdojo-brain#1167)"
# A session the smokes require still open and administrator: only a 200
# whose roles include admin passes; each other answer fails, named.
for c in '200 {"roles":["admin"],"sub":"s1"}|0|status=200 roles=admin' \
	'200 {"roles":["viewer","admin"]}|0|status=200 roles=viewer,admin' \
	'200 {"roles":["viewer"]}|1|status=200 roles=viewer' \
	'200 {"roles":["administrator"]}|1|status=200 roles=administrator' \
	'200 {"roles":[]}|1|status=200 roles=none' \
	'200 {"sub":"s1"}|1|status=200 roles=none' \
	'200 not json|1|status=200 roles=none' \
	'401 {"roles":["admin"]}|1|status=401 roles=none' \
	'- |1|status=000 roles=none'; do
	answers "${c%%|*}"; rest=${c#*|}
	OUT=$(ss_session_admin fetch_script "$TMP/me.body"); RC=$?
	check "1167 ss_session_admin on '${c%%|*}': rc ${rest%%|*}, '${rest#*|}'" \
		"$(yes_if test "$RC:$OUT" = "${rest%%|*}:${rest#*|}")" "rc=$RC $OUT"
done
answers '200 {"roles":["admin"],"sub":"s1"}'
ss_session_admin fetch_script "$TMP/me.body" >/dev/null
check "1167 ss_session_admin leaves the body for the caller's sub" \
	"$(yes_if test "$(jq -r .sub "$TMP/me.body")" = s1)" "$(cat "$TMP/me.body" 2>&1)"

echo "== ss_role_journal (geekdojo/geekdojo-brain#1167)"
# Journal lines in the api's slog.TextHandler form (rasputin-control-plane
# f3cdcd58: auth/signin.go:551, accounts/grant.go:156 and :184,
# auth/rolechange.go:77, :91 and :63).
GIVEN="time=t level=INFO msg=\"The first account was given administrator.\" component=auth event=firstadmin.granted sub=s1"
GIVEN2="time=t level=INFO msg=\"The first account was given administrator.\" component=auth event=firstadmin.granted sub=s2"
REFRESHED="time=t level=INFO msg=\"A role change refreshed the account's console sessions.\" component=auth event=rolechange.refreshed sub=s1 sessions=1"
ENDED="time=t level=INFO msg=\"A role change ended the account's console sessions.\" component=auth event=rolechange.ended sub=s1 sessions=1"
FAILED="time=t level=ERROR msg=\"A role change could not refresh the account's console sessions.\" component=auth event=rolechange.store_failed sub=s1 cause=store"
GSTEP="time=t level=INFO msg=\"give: given\" job_id=j9 event=accounts.grant.step step=give outcome=given"
GFAIL="time=t level=ERROR msg=\"give: failed\" job_id=j9 event=accounts.grant.failed step=give"
GACCESS="time=t level=INFO msg=x job_id=j8 event=accounts.grant_access.step step=apply"
for c in "$GIVEN
$REFRESHED|s1|0|firstadmin=1 grant=0 ended=0 store_failed=0" \
	"$GIVEN
$GIVEN2|s1|0|firstadmin=1 grant=0 ended=0 store_failed=0" \
	"$GIVEN|s2|0|firstadmin=0 grant=0 ended=0 store_failed=0" \
	"$GIVEN|-|0|firstadmin=0 grant=0 ended=0 store_failed=0" \
	"$GIVEN
$ENDED|s1|1|firstadmin=1 grant=0 ended=1 store_failed=0" \
	"$GIVEN
$FAILED|s1|1|firstadmin=1 grant=0 ended=0 store_failed=1" \
	"$GIVEN
$GSTEP|s1|1|firstadmin=1 grant=1 ended=0 store_failed=0" \
	"$GFAIL|s1|1|firstadmin=0 grant=1 ended=0 store_failed=0" \
	"$GIVEN
$GACCESS|s1|0|firstadmin=1 grant=0 ended=0 store_failed=0"; do
	JOURNAL=${c%%|*} rest=${c#*|}
	sub=${rest%%|*}; [ "$sub" = - ] && sub=""; rest=${rest#*|}
	OUT=$(ss_role_journal journal "$sub"); RC=$?
	check "1167 ss_role_journal, journal ending '$(printf '%s' "$JOURNAL" | tail -1 | sed 's/.*event=//')', sub '$sub': rc ${rest%%|*}, '${rest#*|}'" \
		"$(yes_if test "$RC:$OUT" = "${rest%%|*}:${rest#*|}")" "rc=$RC $OUT"
done
OUT=$(ss_role_journal silent s1); RC=$?
check "1167 ss_role_journal with no journal: rc 2, named" \
	"$(yes_if test "$RC:$OUT" = "2:the api's journal did not answer")" "rc=$RC $OUT"

echo "== ss_base_ceremony (TC-1012-11)"
for c in '200 {"hasUsers":true,"userCount":1}|old|0' '200 {"hasUsers":false,"userCount":0}|old|0' \
	'200 {"firstRun":false,"ready":true}|identity|0' '200 {}|unknown|1' '200 not json|unknown|1' \
	'200 |unknown|1' '200 [1]|unknown|1' '503 {"hasUsers":true}|unknown|1' '- |unknown|1'; do
	answers "${c%%|*}"; rest=${c#*|}
	OUT=$(ss_base_ceremony fetch_script); RC=$?
	check "TC-1012-11 '${c%%|*}' is '${rest%|*}', rc ${rest#*|}" "$(yes_if test "$OUT:$RC" = "${rest%|*}:${rest#*|}")" "$OUT rc=$RC"
done

echo "== ss_doors_file (TC-1012-16)"
ss_doors_file c1.local signin.c1.internal "$TMP/doors.json"
check "TC-1012-16 the doors file equals #240's boot-smoke heredoc for the same hosts, after jq -S" \
	"$(yes_if test "$(jq -S . "$TMP/doors.json")" = "$(jq -S . "$ROOT/test/fixtures/smoke-signin/doors-c1.json")")" \
	"$(jq -S -c . "$TMP/doors.json")"

echo "== the step sequence (TC-1012-19)"
# A stub signin.py that fails step $FAIL_AT and logs every step it ran.
cat >"$TMP/steps.py" <<'EOF'
import os, sys
log = os.environ["STEP_LOG"]
with open(log, "a") as f:
    f.write(sys.argv[1] + "\n")
n = sum(1 for _ in open(log))
bad = n == int(os.environ["FAIL_AT"])
print(f"signin {sys.argv[1]} {'FAIL fact=page: no' if bad else 'PASS roles=admin; rp_id=sso-c1.local;'}")
sys.exit(1 if bad else 0)
EOF
# steps — a stand-in sequence of four sg steps; wrapped — it, and then
# update-smoke.sh's report of it (one fail for a set SG_FAIL).
steps() { sg sign-in; sg enrol; SG_RP=$(sg_field rp_id); sg sign-out; sg negative; }
wrapped() {
	FAILS=0 SG_FAIL="" SG_RP=""
	fail() { FAILS=$((FAILS + 1)); echo "FAIL: $*"; }
	steps
	if [ -n "$SG_FAIL" ]; then fail "the move stopped: $SG_FAIL"; fi
	echo "SG_FAIL=$SG_FAIL FAILS=$FAILS RP=$SG_RP"
}
for k in 1 3 0; do
	: >"$TMP/steps.log"
	OUT=$(SS_SIGNIN="$TMP/steps.py" STEP_LOG="$TMP/steps.log" FAIL_AT=$k wrapped)
	ran=$(tr '\n' ' ' <"$TMP/steps.log")
	case $k in
		1) want_ran="sign-in " want="SG_FAIL=signin.py sign-in did not pass FAILS=1 RP=" ;;
		3) want_ran="sign-in enrol sign-out " want="SG_FAIL=signin.py sign-out did not pass FAILS=1 RP=sso-c1.local" ;;
		0) want_ran="sign-in enrol sign-out negative " want="SG_FAIL= FAILS=0 RP=sso-c1.local" ;;
	esac
	check "TC-1012-19 failing step $k: the steps after it do not run" "$(yes_if test "$ran" = "$want_ran")" "$ran"
	want_fails=1; [ "$k" = 0 ] && want_fails=0
	check "TC-1012-19 failing step $k: SG_FAIL names it, and the wrapper makes it $want_fails fail" \
		"$(holds '[ "$(printf "%s\n" "$OUT" | tail -1)" = "$want" ] && [ "$(printf "%s\n" "$OUT" | grep -c "^FAIL: the move stopped: ")" = "$want_fails" ]')" "$OUT"
done

echo "== ss_cf3_mode (TC-1152-02)"
# Each case runs with the environment's CEREMONY-like names set to values
# that would change the answer if the function read them.
for c in "identity|amd64|0|signin" "identity|arm64|0|bench" "old|amd64|0|old" "old|arm64|0|old" \
	"unknown|amd64|1|the base's sign-in 'unknown' on the architecture 'amd64' has no CF-3 path" \
	"|amd64|1|the base's sign-in '<none>' on the architecture 'amd64' has no CF-3 path" \
	"identity|riscv64|1|the base's sign-in 'identity' on the architecture 'riscv64' has no CF-3 path"; do
	cer=${c%%|*} rest=${c#*|}; arch=${rest%%|*}; rest=${rest#*|}; want=${rest%%|*}; said=${rest#*|}
	OUT=$(BASE_CEREMONY=old ARCH=arm64 CEREMONY=old ss_cf3_mode "$cer" "$arch"); RC=$?
	check "TC-1152-02 ss_cf3_mode '$cer' '$arch': rc $want, '$said'" \
		"$(holds '[ "$RC" = "$want" ] && [ "$(printf "%s\n" "$OUT" | wc -l | tr -d " ")" = 1 ] && case "$OUT" in "$said"*) true ;; *) false ;; esac')" "rc=$RC $OUT"
done

# The CF-3 stub signin.py: logs each verb (and its WHAT) to CF3_LOG, and
# answers from CF3_<STEP> ("RC|LINE"), a pass as administrator at
# sso-c1.local by default.
cat >"$TMP/cf3.py" <<'EOF'
import os, sys
verb = sys.argv[1]
step = verb if verb in ("create-account", "door-page") else verb + " " + sys.argv[2]
with open(os.environ["CF3_LOG"], "a") as f:
    f.write(step + "\n")
key = "CF3_" + step.upper().replace("-", "_").replace(" ", "_")
rc, line = os.environ.get(key, "0|PASS roles=admin; rp_id=sso-c1.local; pages=x").split("|", 1)
print(f"signin {step} {line}" if verb != "door-page" else f"signin door-page {line}")
sys.exit(int(rc))
EOF
CF3_LOG="$TMP/cf3.log"
export CF3_LOG
cf3_unset() { unset CF3_DOOR_PAGE CF3_CREATE_ACCOUNT CF3_ENROL_PASSKEY CF3_SIGN_IN_PASSKEY CF3_SIGN_IN_RECOVERY_CODE; }
alive_ok() { echo alive >>"$TMP/alive"; }
alive_dead() { echo alive >>"$TMP/alive"; return 1; }
# cf3_run FUNCTION ARG... — FUNCTION in this shell (SG_FAIL and the roles
# survive) against the stub, with its output in OUT and its log in RAN.
cf3_run() {
	: >"$CF3_LOG"; : >"$TMP/alive"
	# shellcheck disable=SC2034 # read by the lib
	SS_SIGNIN="$TMP/cf3.py" DOOR_TRIES=3 SS_POLL=0
	"$@" >"$TMP/cf3.out" 2>&1; RC=$?
	# shellcheck disable=SC2034 # read by the lib
	SS_SIGNIN="$TMP/signin.py" DOOR_TRIES=60 SS_POLL=2
	OUT=$(cat "$TMP/cf3.out"); RAN=$(tr '\n' '|' <"$CF3_LOG")
	cf3_unset
}
DOORS3="door-page|door-page|door-page|"

echo "== ss_operator_make (TC-1152-03)"
export CF3_DOOR_PAGE="2|INCONCLUSIVE The door answered with login-error."
cf3_run ss_operator_make sso-c1.local alive_ok
check "TC-1152-03 the door wait runs out: rc 1, SG_FAIL names the door and its last state" \
	"$(holds '[ "$RC" = 1 ] && contains "the door never showed its registration form (last: The door answered with login-error.)" "$SG_FAIL"')" "rc=$RC SG_FAIL=$SG_FAIL"
check "TC-1152-03 the door wait runs out: DOOR_TRIES reads, no create-account" "$(yes_if test "$RAN" = "$DOORS3")" "$RAN"
cf3_run ss_operator_make sso-c1.local alive_dead
check "TC-1152-03 ALIVE fails: the wait stops at once, no probe ran, SG_FAIL set" \
	"$(holds '[ "$RC" = 1 ] && [ -z "$RAN" ] && [ "$(wc -l <"$TMP/alive" | tr -d " ")" = 1 ] && contains "the door never showed" "$SG_FAIL"')" "rc=$RC ran=$RAN SG_FAIL=$SG_FAIL"
for rc in 1 2; do
	export CF3_CREATE_ACCOUNT="$rc|FAIL fact=page: no"
	cf3_run ss_operator_make sso-c1.local alive_ok
	check "TC-1152-03 create-account exits $rc: SG_FAIL set, no enrol" \
		"$(holds '[ "$RC" = 1 ] && [ "$RAN" = "door-page|create-account|" ] && [ "$SG_FAIL" = "signin.py create-account did not pass" ]')" "rc=$RC ran=$RAN SG_FAIL=$SG_FAIL"
done
export CF3_CREATE_ACCOUNT="0|PASS roles=viewer; pages=login-register"
cf3_run ss_operator_make sso-c1.local alive_ok
check "TC-1152-03 create-account without admin: SG_FAIL names the roles, no enrol" \
	"$(holds '[ "$RC" = 1 ] && [ "$RAN" = "door-page|create-account|" ] && contains "holds the roles '"'"'viewer'"'"', with no admin" "$SG_FAIL"')" "rc=$RC ran=$RAN SG_FAIL=$SG_FAIL"
export CF3_ENROL_PASSKEY="0|PASS rp_id=sso-other.local;"
cf3_run ss_operator_make sso-c1.local alive_ok
check "TC-1152-03 enrol passkey at another RP ID: SG_FAIL names both values" \
	"$(holds '[ "$RC" = 1 ] && contains "'"'"'sso-other.local'"'"', not sso-c1.local" "$SG_FAIL"')" "rc=$RC SG_FAIL=$SG_FAIL"
cf3_run ss_operator_make sso-c1.local alive_ok
check "TC-1152-03 all pass: door-page, create-account and enrol passkey in order, SG_FAIL empty, roles kept" \
	"$(holds '[ "$RC" = 0 ] && [ "$RAN" = "door-page|create-account|enrol passkey|" ] && [ -z "$SG_FAIL" ] && [ "$SS_MADE_ROLES" = admin ]')" "rc=$RC ran=$RAN SG_FAIL=$SG_FAIL roles=$SS_MADE_ROLES"
SG_FAIL="left over"
cf3_run ss_operator_make sso-c1.local alive_ok
check "TC-1152-03 a failure left by an earlier sequence does not stop the make" "$(yes_if test "$RC:$SG_FAIL" = 0:)" "rc=$RC SG_FAIL=$SG_FAIL"

echo "== ss_operator_signin (TC-1152-04)"
# The status PROBE: ss_status_probe on fetch_script's answers, logged.
st_probe() { echo status >>"$CF3_LOG"; ss_status_probe fetch_script "$TMP/cf3-status.log"; }
# shellcheck disable=SC2034 # read in holds' expressions
STATUS3="status|status|status|"
for a in '200 {"firstRun":true,"ready":true}|200 firstRun=true ready=true' '- |noanswer' '200 not json|unparsed'; do
	answers "${a%%|*}"
	cf3_run ss_operator_signin sso-c1.local st_probe alive_ok
	check "TC-1152-04 the status reads '${a#*|}' throughout: SG_FAIL names it, no door or sign-in" \
		"$(holds '[ "$RC" = 1 ] && [ "$RAN" = "$STATUS3" ] && contains "sign-in never became ready (last: GET /api/auth/status: ${a#*|})" "$SG_FAIL"')" "rc=$RC ran=$RAN SG_FAIL=$SG_FAIL"
done
answers '200 {"firstRun":false,"ready":true}'
cf3_run ss_operator_signin sso-c1.local st_probe alive_dead
check "TC-1152-04 ALIVE fails: the wait stops at once, nothing probed, SG_FAIL set" \
	"$(holds '[ "$RC" = 1 ] && [ -z "$RAN" ] && [ "$(wc -l <"$TMP/alive" | tr -d " ")" = 1 ] && contains "sign-in never became ready" "$SG_FAIL"')" "rc=$RC ran=$RAN SG_FAIL=$SG_FAIL"
export CF3_DOOR_PAGE="2|INCONCLUSIVE The door answered with login-error."
cf3_run ss_operator_signin sso-c1.local st_probe alive_ok
check "TC-1152-04 the door never shows its form: SG_FAIL names it, no sign-in" \
	"$(holds '[ "$RC" = 1 ] && [ "$RAN" = "status|$DOORS3" ] && contains "the door never showed its registration form" "$SG_FAIL"')" "rc=$RC ran=$RAN SG_FAIL=$SG_FAIL"
for rc in 1 2; do
	export CF3_SIGN_IN_PASSKEY="$rc|FAIL fact=page: no"
	cf3_run ss_operator_signin sso-c1.local st_probe alive_ok
	check "TC-1152-04 sign-in passkey exits $rc: SG_FAIL set, no later step" \
		"$(holds '[ "$RC" = 1 ] && [ "$RAN" = "status|door-page|sign-in passkey|" ] && [ "$SG_FAIL" = "signin.py sign-in passkey did not pass" ]')" "rc=$RC ran=$RAN SG_FAIL=$SG_FAIL"
done
for c in "0|PASS roles=viewer; rp_id=sso-c1.local;|holds the roles 'viewer', with no admin" \
	"0|PASS roles=admin; rp_id=sso-other.local;|'sso-other.local', not sso-c1.local"; do
	export CF3_SIGN_IN_PASSKEY="${c%|*}"
	cf3_run ss_operator_signin sso-c1.local st_probe alive_ok
	check "TC-1152-04 the passkey sign-in '${c%|*}': SG_FAIL names it, no recovery-code sign-in" \
		"$(holds '[ "$RC" = 1 ] && [ "$RAN" = "status|door-page|sign-in passkey|" ] && contains "${c##*|}" "$SG_FAIL"')" "rc=$RC ran=$RAN SG_FAIL=$SG_FAIL"
done
for c in "1|FAIL fact=code: refused|signin.py sign-in recovery-code did not pass" \
	"2|INCONCLUSIVE no page|signin.py sign-in recovery-code did not pass" \
	"0|PASS roles=viewer;|the password and recovery code sign-in holds the roles 'viewer', with no admin"; do
	export CF3_SIGN_IN_RECOVERY_CODE="${c%|*}"
	cf3_run ss_operator_signin sso-c1.local st_probe alive_ok
	check "TC-1152-04 the recovery-code sign-in '${c%|*}': rc 1, SG_FAIL '${c##*|}'" \
		"$(holds '[ "$RC" = 1 ] && [ "$RAN" = "status|door-page|sign-in passkey|sign-in recovery-code|" ] && [ "$SG_FAIL" = "${c##*|}" ]')" "rc=$RC ran=$RAN SG_FAIL=$SG_FAIL"
done
SG_FAIL="left over"
cf3_run ss_operator_signin sso-c1.local st_probe alive_ok
check "TC-1152-04 all pass: status, door, sign-in passkey and sign-in recovery-code in order, SG_FAIL empty, both roles kept" \
	"$(holds '[ "$RC" = 0 ] && [ "$RAN" = "status|door-page|sign-in passkey|sign-in recovery-code|" ] && [ -z "$SG_FAIL" ] && [ "$SS_PASSKEY_ROLES:$SS_RECOVERY_ROLES" = admin:admin ]')" \
	"rc=$RC ran=$RAN SG_FAIL=$SG_FAIL roles=$SS_PASSKEY_ROLES:$SS_RECOVERY_ROLES"
answers '- ' '200 {"firstRun":false,"ready":false}' '200 {"firstRun":false,"ready":true}'
cf3_run ss_operator_signin sso-c1.local st_probe alive_ok
check "TC-1152-04 a status that becomes ready on the third read: the sign-ins run after it" \
	"$(yes_if test "$RC:$RAN" = "0:status|status|status|door-page|sign-in passkey|sign-in recovery-code|")" "rc=$RC ran=$RAN"

echo "== the update smoke's operator glue, test/lib/update-cf3.sh (TC-1152-08, TC-1152-09)"
# update-smoke.sh's collaborators, stubbed: each logs what it ran to CF3_LOG
# and answers from a variable the case sets. signin.py is the CF-3 stub above
# (operator_env points SS_SIGNIN at SIGNIN), and the status FETCH is
# fetch_script, so smoke-signin.sh's make and sign-ins run for real.
# shellcheck source=test/lib/update-cf3.sh
. "$LIB/update-cf3.sh"
# shellcheck disable=SC2034 # read by update-cf3.sh
SIGNIN="$TMP/cf3.py" OPERATOR=op CONSOLE_HOST=c1.local APP_HOST=app.local HTTPS_PORT=18443 OLD_VERSION=2026.12.0 ARCH=amd64
WORK="$TMP/work"
mkdir -p "$WORK/operator"
pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }
signin() {
	echo "signin $*" >>"$CF3_LOG"
	[ "$LEGACY_RC" = 0 ] && return 0
	# shellcheck disable=SC2034 # read by update-cf3.sh
	SIGNIN_WHY="FAIL fact=register: refused"
	return 1
}
api_https_wait() {
	echo api >>"$CF3_LOG"
	[ "$API_RC" = 0 ] && return 0
	fail "the api's HTTPS /healthz did not answer 200 in 0s"
	return 1
}
identity_realm_wait() { echo "realm $*" >>"$CF3_LOG"; IR_LAST=$REALM_LAST; return "$REALM_RC"; }
status_fetch() { echo status >>"$CF3_LOG"; fetch_script "$@"; }
console_scan() { echo scan >>"$CF3_LOG"; }
qemu_alive() { :; }
# glue FUNCTION ARG... — FUNCTION through cf3_run with FAILS from 0; then
# the stubs' answers go back to passing.
glue() {
	FAILS=0
	cf3_run "$@"
	LEGACY_RC=0 API_RC=0 REALM_RC=0 REALM_LAST="stopped: keycloak.service is failed"
}
LEGACY_RC=0 API_RC=0 REALM_RC=0 REALM_LAST="stopped: keycloak.service is failed"
answers '200 {"firstRun":false,"ready":true}'
REALM="realm 2 ssh_guest qemu_alive|"
SIGNED="status|door-page|sign-in passkey|sign-in recovery-code|"
# one_line GOT WANT — GOT is WANT. The cases pass "...|<last line of OUT>":
# smoke-signin.sh's own waits and steps print their lines before it.
one_line() { [ "$1" = "$2" ]; }

CF3_MODE=old CF3_MADE=yes
glue cf3_boot1
check "TC-1152-10 boot 1, old base: legacy-register runs, one pass, no CF-3 operator" \
	"$(yes_if one_line "$FAILS|$CF3_MADE|$RAN|$OUT" "0||signin legacy-register||PASS: boot 1: op registered on 2026.12.0 through the old console ceremony")" "$FAILS|$CF3_MADE|$RAN|$OUT"
LEGACY_RC=1
glue cf3_boot1
check "TC-1152-10 boot 1, old base: legacy-register fails, one fail naming signin.py's sentence" \
	"$(yes_if one_line "$FAILS|$OUT" "1|FAIL: boot 1: op could not be registered on 2026.12.0: FAIL fact=register: refused")" "$FAILS|$OUT"

CF3_MODE=bench ARCH=arm64
glue cf3_boot1
check "TC-1152-09 boot 1, arm64 identity base: one ::notice:: naming the base, the ruling and IDT-16, nothing run, no fail" \
	"$(holds '[ "$FAILS|$CF3_MADE|$RAN" = "0||" ] && [ "$(printf "%s\n" "$OUT" | wc -l | tr -d " ")" = 1 ] && contains "::notice::update-smoke (arm64): the base 2026.12.0 is an identity release" "$OUT" && contains "(Bryce, 2026-11-08)" "$OUT" && contains "IDT-16 on the bench (geekdojo/geekdojo-brain#1018)" "$OUT"')" "$FAILS|$CF3_MADE|$RAN|$OUT"
for b in 2 3; do
	glue cf3_signin_again "$b"
	check "TC-1152-09 boot $b, arm64 identity base: no CF-3 step runs, nothing printed" "$(yes_if test "$FAILS|$RAN|$OUT" = "0||")" "$FAILS|$RAN|$OUT"
done
glue needles_scan
check "TC-1152-09 no needles file: no secrets scan runs" "$(yes_if test "$RAN" = "")" "$RAN"
ARCH=amd64

CF3_MODE=signin CF3_MADE=yes REALM_RC=1
glue cf3_boot1
check "TC-1152-08 boot 1: a failed realm wait is one fail naming IR_LAST, no make, CF3_MADE unset" \
	"$(yes_if one_line "$FAILS|$CF3_MADE|$RAN|$OUT" "1||$REALM|FAIL: boot 1: realm rasputin never answered on 2026.12.0: stopped: keycloak.service is failed")" "$FAILS|$CF3_MADE|$RAN|$OUT"
CF3_MADE=yes
export CF3_CREATE_ACCOUNT="1|FAIL fact=page: no"
glue cf3_boot1
check "TC-1152-08 boot 1: a failed make is one fail naming SG_FAIL, CF3_MADE unset" \
	"$(yes_if one_line "$FAILS|$CF3_MADE|$RAN|$(printf "%s\n" "$OUT" | tail -1)" "1||${REALM}door-page|create-account||FAIL: boot 1: the CF-3 operator could not be made on 2026.12.0: signin.py create-account did not pass")" "$FAILS|$CF3_MADE|$RAN|$OUT"
CF3_MADE=yes WORK="$TMP/no-such-dir"
glue cf3_boot1
check "TC-1152-08 boot 1: an unwritable doors file is one fail, no make, CF3_MADE unset" \
	"$(holds '[ "$FAILS|$CF3_MADE|$RAN" = "1||$REALM" ] && contains "FAIL: boot 1: the CF-3 operator could not be made on 2026.12.0: the doors file $TMP/no-such-dir/doors.json could not be written" "$OUT"')" "$FAILS|$CF3_MADE|$RAN|$OUT"
WORK="$TMP/work"
glue cf3_boot1
check "TC-1152-05 boot 1: realm, door, create-account and enrol passkey in order, one pass, CF3_MADE=yes" \
	"$(yes_if one_line "$FAILS|$CF3_MADE|$RAN|$(printf "%s\n" "$OUT" | tail -1)" "0|yes|${REALM}door-page|create-account|enrol passkey||PASS: boot 1: the CF-3 operator op was made on 2026.12.0 (roles admin), its recovery codes saved and a passkey at sso-c1.local")" "$FAILS|$CF3_MADE|$RAN|$OUT"
check "TC-1152-05 boot 1: operator_env points smoke-signin.sh at the operator's state, the doors file, the CA and the hostfwd" \
	"$(holds '[ "$SS_STATE|$SS_DOORS|$SS_CA|$SS_CONNECT|$SS_LABEL" = "$WORK/operator|$WORK/doors.json|$WORK/operator/mesh-ca.pem|127.0.0.1:18443|op" ] && [ "$(jq -r .home.origin "$WORK/doors.json")" = https://sso-c1.local ]')" \
	"$SS_STATE|$SS_DOORS|$SS_CA|$SS_CONNECT|$SS_LABEL"

CF3_MADE=""
for b in 2 3; do
	glue cf3_signin_again "$b"
	check "TC-1152-08 boot $b: CF3_MADE unset skips the sign-in with one line (boot 1 has failed the leg)" \
		"$(yes_if one_line "$FAILS|$RAN|$OUT" "0||boot $b: the CF-3 sign-in is skipped: boot 1 did not make the operator, and has failed the leg")" "$FAILS|$RAN|$OUT"
done
CF3_MADE=yes
for b in 2 3; do
	API_RC=1
	glue cf3_signin_again "$b"
	check "TC-1152-08 boot $b: a failed api wait is the run's fail, no sign-in" \
		"$(yes_if test "$FAILS|$RAN" = "1|api|")" "$FAILS|$RAN|$OUT"
done
export CF3_SIGN_IN_PASSKEY="1|FAIL fact=page: no"
glue cf3_signin_again 2
check "TC-1152-08 boot 2: a failed sign-in is one fail naming SG_FAIL, no realm wait" \
	"$(yes_if one_line "$FAILS|$RAN|$(printf "%s\n" "$OUT" | tail -1)" "1|api|status|door-page|sign-in passkey||FAIL: boot 2: the CF-3 operator op could not sign in after the update: signin.py sign-in passkey did not pass")" "$FAILS|$RAN|$OUT"
glue cf3_signin_again 2
check "TC-1152-06 boot 2: the api wait, then the sign-ins, one pass with both roles" \
	"$(yes_if one_line "$FAILS|$RAN|$(printf "%s\n" "$OUT" | tail -1)" "0|api|$SIGNED|PASS: boot 2: the CF-3 operator op signed in after the update by passkey (roles admin) and by password and recovery code (roles admin)")" "$FAILS|$RAN|$OUT"
for last in "stopped: keycloak.service is failed" "stopped: the start-hold record says hold"; do
	REALM_RC=1 REALM_LAST=$last
	glue cf3_signin_again 3
	check "TC-1152-08 boot 3: a realm wait that '$last' is one fail, no sign-in" \
		"$(yes_if one_line "$FAILS|$RAN|$OUT" "1|api|$REALM|FAIL: boot 3: realm rasputin never answered on the old slot after the fallback: $last")" "$FAILS|$RAN|$OUT"
done
export CF3_SIGN_IN_RECOVERY_CODE="1|FAIL fact=code: refused"
glue cf3_signin_again 3
check "TC-1152-08 boot 3: a failed sign-in is one fail naming SG_FAIL" \
	"$(yes_if one_line "$FAILS|$RAN|$(printf "%s\n" "$OUT" | tail -1)" "1|api|$REALM$SIGNED|FAIL: boot 3: the CF-3 operator op could not sign in on the old slot after the fallback: signin.py sign-in recovery-code did not pass")" "$FAILS|$RAN|$OUT"
glue cf3_signin_again 3
check "TC-1152-07 boot 3: the api and realm waits, then the sign-ins, one pass with both roles" \
	"$(yes_if one_line "$FAILS|$RAN|$(printf "%s\n" "$OUT" | tail -1)" "0|api|$REALM$SIGNED|PASS: boot 3: the CF-3 operator op signed in on the old slot after the fallback by passkey (roles admin) and by password and recovery code (roles admin)")" "$FAILS|$RAN|$OUT"

# F-1152-06: TC-01's record (ss_status_record, whose verdict fails the run
# on any firstRun:true) runs on boot 2 of an old base, and on boots 2 and 3
# of a CF-3 leg whose operator boot 1 made; cf3_boot1's own CF3_MADE decides
# the CF-3 side.
# shellcheck disable=SC2034 # read by update-cf3.sh
BASE_CEREMONY=identity
wanted() {
	for _b in 2 3; do
		if status_record_wanted "$_b"; then printf '%s' "$_b=record "; else printf '%s' "$_b=none "; fi
	done
}
CF3_MODE=signin
glue cf3_boot1
check "TC-1152-08 F-1152-06 boots 2 and 3: a CF-3 leg whose make passed runs TC-01's first-run-closed record on both" \
	"$(yes_if test "$CF3_MADE:$(wanted)" = "yes:2=record 3=record ")" "$CF3_MADE:$(wanted)"
REALM_RC=1
glue cf3_boot1
check "TC-1152-08 F-1152-06 boots 2 and 3: a CF-3 leg whose boot 1 failed runs no record (boot 1 has failed the leg)" \
	"$(yes_if test "$FAILS|$CF3_MADE:$(wanted)" = "1|:2=none 3=none ")" "$FAILS|$CF3_MADE:$(wanted)"
CF3_MODE=bench ARCH=arm64 CF3_MADE=yes
glue cf3_boot1
check "TC-1152-09 F-1152-06 boots 2 and 3: the arm64 identity leg runs no record" \
	"$(yes_if test "$CF3_MADE:$(wanted)" = ":2=none 3=none ")" "$CF3_MADE:$(wanted)"
ARCH=amd64
# shellcheck disable=SC2034 # read by update-cf3.sh
BASE_CEREMONY=old CF3_MODE=old
glue cf3_boot1
check "TC-1152-10 F-1152-06 an old base still runs TC-01's record on boot 2 only, CF3_MADE unset" \
	"$(yes_if test "$CF3_MADE:$(wanted)" = ":2=record 3=none ")" "$CF3_MADE:$(wanted)"

# F-1152-06: the record itself, started and ended for a boot. The FETCH ends
# the poller with the stop file after its second read, so nothing waits on a
# clock; the case waits for the poller before status_record_end, so the
# record always holds both reads.
status_fetch() { echo status >>"$CF3_LOG"; fetch_script "$@"; _c=$(cat "$TMP/calls"); [ "$_c" -lt 2 ] || : >"$STATUS_STOP"; }
rec() { status_record_start "$1"; [ -z "$SR_PID" ] || wait "$SR_PID"; status_record_end "$1"; }
# shellcheck disable=SC2034 # read by update-cf3.sh
BUDGET=50 SR_PID="" CF3_MADE=yes
for b in 2 3; do
	answers '- ' '200 {"firstRun":false,"ready":true}'
	glue rec "$b"
	check "TC-1152-08 F-1152-06 boot $b: a no-answer, then a closed 200: the record's path, then one pass naming boot $b" \
		"$(yes_if one_line "$FAILS|$SR_PID|$RAN|$OUT" "0||status|status||boot $b: TC-01's record of GET /api/auth/status is $WORK/status-boot$b.log
PASS: boot $b: TC-01 first run stayed closed from the first answer (reads=2 noanswer=1 closed=1 open=0 unparsed=0 other=0; record $WORK/status-boot$b.log)")" "$FAILS|$SR_PID|$RAN|$OUT"
done
answers '- ' '200 {"firstRun":true,"ready":false}'
glue rec 3
check "TC-1152-08 F-1152-06 boot 3: a firstRun:true read after the fallback is one fail naming boot 3 and why" \
	"$(yes_if one_line "$FAILS|$(printf "%s\n" "$OUT" | tail -1)" "1|FAIL: boot 3: TC-01 first run was not shown closed from the first answer: reads=2 noanswer=1 closed=0 open=1 unparsed=0 other=0 why: a read said firstRun:true, so first run was open(record $WORK/status-boot3.log)")" "$FAILS|$OUT"
CF3_MADE=""
glue rec 3
check "TC-1152-10 F-1152-06 boot 3 of an old base (record not wanted): no poller starts, no read, nothing printed" \
	"$(yes_if test "$FAILS|$SR_PID|$RAN|$OUT" = "0|||")" "$FAILS|$SR_PID|$RAN|$OUT"
status_fetch() { echo status >>"$CF3_LOG"; fetch_script "$@"; }

# The leg whose create-account saved secrets and whose passkey enrol failed:
# boot 1 fails it, boots 2 and 3 skip, and the needles are still scanned for.
cf3_leg() { cf3_boot1; cf3_signin_again 2; cf3_signin_again 3; needles_scan; }
CF3_MODE=signin
echo "password-and-codes" >"$WORK/operator/needles"
export CF3_ENROL_PASSKEY="1|FAIL fact=passkey: no"
glue cf3_leg
check "TC-1152-08 a make that fails after create-account: one fail, both sign-ins skipped, the needles scanned for" \
	"$(holds '[ "$FAILS|$CF3_MADE|$RAN" = "1||${REALM}door-page|create-account|enrol passkey|scan|" ] && [ "$(printf "%s\n" "$OUT" | grep -c "the CF-3 sign-in is skipped")" = 2 ]')" "$FAILS|$CF3_MADE|$RAN|$OUT"
: >"$WORK/operator/needles"
glue needles_scan
check "TC-1152-08 an empty needles file: no secrets scan runs" "$(yes_if test "$RAN" = "")" "$RAN"

echo "== the identity version gate's leg, test/lib/update-cf3.sh (TC-1009-18)"
# shellcheck source=board/rasputin/common/rootfs-overlay/usr/lib/rasputin/version-gate/version.sh
. "$ROOT/board/rasputin/common/rootfs-overlay/usr/lib/rasputin/version-gate/version.sh"
for row in "26.8.2 26.8.2 yes current" "26.8.2 26.7.5 yes current" "26.8.2 26.9.0 yes restored" "26.8.2 26.9.0 no refused" \
	"26.8.2 26.8.10 no refused" "26.8.2 26.8.2 no current"; do
	# shellcheck disable=SC2086 # the row's words, split on purpose
	set -- $row
	OUT=$(cf3_rollback_want "$1" "$2" "$3"); RC=$?
	check "TC-1009-18 cf3_rollback_want $1 $2 $3: $4" "$(yes_if test "$RC|$OUT" = "0|$4")" "$RC|$OUT"
done
for row in "v26.8.2 26.9.0" "26.8.2 26.9"; do
	# shellcheck disable=SC2086 # the row's words, split on purpose
	set -- $row
	OUT=$(cf3_rollback_want "$1" "$2" yes); RC=$?
	check "TC-1009-18 cf3_rollback_want $1 $2: an unparseable version ends the run (rc 2, a sentence)" \
		"$(holds '[ "$RC" = 2 ] && contains "does not parse" "$OUT"')" "$RC|$OUT"
done
# The stubbed guest: logs each command it is given to SSH_LOG and answers
# the gate fact with GATE_SAYS, the marker with MARKER_SAYS, the copy's
# check with COPYCHK_SAYS and the record with RECORD_SAYS; the copy itself
# exits COPY_RC.
SSH_LOG="$TMP/ssh.log"
ssh_guest() {
	printf '%s\n--\n' "$1" >>"$SSH_LOG"
	case "$1" in
		"cat /run/rasputin-store-rollback/outcome") printf 'outcome=refused\r\n' ;;
		"awk "*growpart.log*) printf '%s\r\n' "$GROWN_SAYS" ;;
		"df -k "*identity-rolled-back.tar.partial*) printf '%s\r\n' "$SPACE_SAYS" ;;
		*"journalctl -b -u keycloak-db.service"*) printf '%s\r\n' "$CAUSE_SAYS" ;;
		*rasputin-identity-rollback.sh*) printf '%s\r\n' "$GATE_SAYS" ;;
		*identity_copy_make*) return "$COPY_RC" ;;
		*"ls -ln /var/lib/rasputin/identity-preupdate.tar"*) printf '%s\r\n' "$COPYCHK_SAYS" ;;
		*"ls -ln /var/lib/rasputin/identity-rolled-back.tar"*) printf '%s\r\n' "$ASIDE_SAYS" ;;
		*"cat /var/lib/rasputin/identity/keycloak-version"*) printf '%s\r\n' "$MARKER_SAYS" ;;
		*rasputin-identity-rollback/outcome*) printf '%s\r\n' "$RECORD_SAYS" ;;
	esac
}
# shellcheck disable=SC2034 # read by update-cf3.sh
CF3_COPY_LIB="$LIB/identity-copy.sh" KC_PIN=26.9.0 BUDGET=3 SS_POLL=0
gate() {
	FAILS=0; : >"$SSH_LOG"
	"$@" >"$TMP/gate.out" 2>&1; RC=$?
	OUT=$(cat "$TMP/gate.out"); SSHED=$(cat "$SSH_LOG")
}
SPACE_SAYS="" CAUSE_SAYS="" GROWN_SAYS=""
GATE_SAYS=yes MARKER_SAYS=26.8.2 COPY_RC=0 COPYCHK_SAYS="-rw------- 0:0
26.8.2" ARCH=amd64
gate cf3_copy_boot1
check "TC-1009-18 cf3_copy_boot1, a base with the gate: rc 0, CF3_GATE yes, CF3_COPY yes, the base marker read, two passes" \
	"$(holds '[ "$RC|$CF3_GATE|$CF3_COPY|$CF3_BASE_KC|$FAILS" = "0|yes|yes|26.8.2|0" ] && [ "$(printf "%s\n" "$OUT" | grep -c "^PASS: boot 1: ")" = 2 ]')" "$RC|$CF3_GATE|$CF3_COPY|$CF3_BASE_KC|$FAILS|$OUT"
check "TC-1009-18 cf3_copy_boot1: the base marker is read, keycloak-db.service stopped, and the copy written to identity-preupdate.tar with the base marker" \
	"$(holds 'contains "cat /var/lib/rasputin/identity/keycloak-version" "$SSHED" && contains "systemctl stop keycloak-db.service" "$SSHED" && contains "identity_copy_make /var/lib/rasputin/identity-db/data '"'"'26.8.2'"'"' /var/lib/rasputin/identity-preupdate.tar" "$SSHED" && contains "identity_copy_make() {" "$SSHED"')" "$SSHED"
COPY_RC=1
gate cf3_copy_boot1
check "TC-1009-18 cf3_copy_boot1: a copy that fails is one fail, CF3_COPY no" \
	"$(holds '[ "$RC|$CF3_COPY|$FAILS" = "0|no|1" ] && contains "FAIL: boot 1: the pre-update identity copy could not be written" "$OUT"')" "$RC|$CF3_COPY|$FAILS|$OUT"
COPY_RC=0 COPYCHK_SAYS="-rw-r--r-- 0:0
26.8.2"
gate cf3_copy_boot1
check "TC-1009-18 cf3_copy_boot1: a copy that is not 0600 0:0 is one fail" "$(yes_if test "$FAILS" = 1)" "$FAILS|$OUT"
GATE_SAYS=no
gate cf3_copy_boot1
check "TC-1009-18 cf3_copy_boot1, a base without the gate: exactly one ::notice::, no copy, nothing else over SSH" \
	"$(holds '[ "$RC|$CF3_GATE|$CF3_COPY|$FAILS" = "0|no|no|0" ] && [ "$OUT" = "$(printf "%s\n" "$OUT" | grep "^::notice::update-smoke (amd64): the base 2026.12.0 has no identity version gate")" ] && [ "$(printf "%s\n" "$SSHED" | grep -c "^--$")" = 1 ]')" "$RC|$CF3_GATE|$FAILS|$OUT|$SSHED"
GATE_SAYS=""
gate cf3_copy_boot1
check "TC-1009-18 cf3_copy_boot1, the fact unread: rc 2, CF3_WHY says why, so the run ends" \
	"$(holds '[ "$RC|$FAILS" = "2|0" ] && contains "could not be read over SSH" "$CF3_WHY"')" "$RC|$CF3_WHY"
GATE_SAYS=yes MARKER_SAYS=""
gate cf3_copy_boot1
check "TC-1009-18 cf3_copy_boot1, the base marker unread: rc 2, nothing stopped or written" \
	"$(holds '[ "$RC" = 2 ] && ! contains "systemctl stop" "$SSHED"')" "$RC|$SSHED"
ARCH=arm64 GATE_SAYS=yes MARKER_SAYS=26.8.2
gate cf3_copy_boot1
check "TC-1009-18 cf3_copy_boot1 on arm64: nothing runs" "$(yes_if test "$RC|$OUT|$SSHED" = "0||")" "$RC|$OUT|$SSHED"
ARCH=amd64
# cf3_gate_boot3, after a boot 1 that wrote the copy at 26.8.2 (KC_PIN 26.9.0).
CF3_GATE=yes CF3_BASE_KC=26.8.2 CF3_COPY=yes RECORD_SAYS=restored MARKER_SAYS=26.8.2
ASIDE_SAYS="-rw------- 1 0 0 10240 Dec  6 10:00 /var/lib/rasputin/identity-rolled-back.tar"
gate cf3_gate_boot3
check "TC-1009-18 cf3_gate_boot3: restored as wanted, the set-aside copy 0600 0:0 and the base marker: three passes" \
	"$(holds '[ "$RC|$FAILS" = "0|0" ] && [ "$(printf "%s\n" "$OUT" | grep -c "^PASS: boot 3: ")" = 3 ]')" "$RC|$FAILS|$OUT"
RECORD_SAYS=refused
gate cf3_gate_boot3
check "TC-1009-18 cf3_gate_boot3: a record that is not the wanted outcome is one fail naming both" \
	"$(holds '[ "$FAILS" = 1 ] && contains "recorded '"'"'refused'"'"', want restored" "$OUT"')" "$FAILS|$OUT"
RECORD_SAYS=""
gate cf3_gate_boot3
check "TC-1009-18 cf3_gate_boot3: no record is one fail" "$(holds '[ "$FAILS" = 1 ] && contains "wrote no record" "$OUT"')" "$FAILS|$OUT"
# What a failed copy-back leaves behind is printed: the space and the cause.
SPACE_SAYS="/dev/vda5 499656 499656 0 100% /var/lib/rasputin" CAUSE_SAYS="tar: write error: No space left on device" RECORD_SAYS=failed
gate cf3_gate_boot3
check "cf3_gate_boot3: a failed copy-back prints the unit's own error, and keeps the journal for the secrets scan" \
	"$(holds 'contains "boot 3 cause: tar: write error: No space left on device" "$OUT" && contains "No space left on device" "$(cat "$WORK/gate-cause.log")"')" "$OUT"
RECORD_SAYS=restored
gate cf3_gate_boot3
check "cf3_gate_boot3: a restore prints no cause" \
	"$(holds '[ "$FAILS" = 0 ] && ! contains " cause: " "$OUT"')" "$FAILS|$OUT"
for ARCH in amd64 arm64; do
	gate cf3_boot3_record
	check "cf3_boot3_record $ARCH: the space and the store gate's record, a notice on arm64 only, no assertion" \
		"$(holds '[ "$RC|$FAILS" = "0|0" ] && contains "boot 3 space (KiB): /dev/vda5 499656 499656 0 100%" "$OUT" && contains "boot 3 store gate: outcome=refused" "$OUT" && [ "$(printf "%s\n" "$OUT" | grep -c "^::notice::.*copy-back after the fallback did not run")" = "$([ "$ARCH" = arm64 ] && echo 1 || echo 0)" ]')" "$RC|$FAILS|$OUT"
done
ARCH=amd64
CF3_GATE=no
gate cf3_gate_boot3
check "TC-1009-18 cf3_gate_boot3 when the base has no gate: nothing runs" "$(yes_if test "$RC|$OUT|$SSHED" = "0||")" "$RC|$OUT|$SSHED"

# persist_grown: growpart.log's order and the filesystem's size, in one read.
for row in "yes 58000 0" "yes 50000 0" "yes 488 1" "no 58000 1" "no 488 1"; do
	# shellcheck disable=SC2086 # the row's words, split on purpose
	set -- $row
	GROWN_SAYS="$1
$2"
	gate persist_grown "boot 1" 50000
	check "persist_grown: growpart.log '$1', $2 MiB, want 50000: $3 fail" "$(yes_if test "$FAILS" = "$3")" "$FAILS|$OUT"
done
GROWN_SAYS=""
gate persist_grown "boot 1" 50000
check "persist_grown: nothing read is one fail" "$(yes_if test "$FAILS" = 1)" "$FAILS|$OUT"

if [ "$fails" -ne 0 ]; then
	echo "smoke-signin-test ($SS_TEST_SHELL): $fails failed"
	exit 1
fi
echo "smoke-signin-test ($SS_TEST_SHELL): all passed"
