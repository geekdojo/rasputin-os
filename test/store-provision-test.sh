#!/bin/sh
#
# Tests for rasputin-store-provision.sh, the oneshot that adds a later
# release's kv-v2 mounts and cert roles to the secrets store through the
# store's provisioner identity (geekdojo/geekdojo-brain#805, TC-805-16 to
# TC-805-23), and its Transit engines, policies and roles through the author
# identity, rasputin-author (geekdojo/geekdojo-brain#1084, TC-1084-34).
#
# Why. The oneshot holds rasputin-api.service while it runs, waits on the
# store's own unseal facts, and is the only writer of mounts and roles after
# self-init. A parse that lets a bad item through, a wait that ends on a timer
# when bao already said why, a writer left running after a decision, a write
# sent when the item is present, or a token in a log line would each be silent.
# So every branch runs against a scratch tree, with fakes for every
# collaborator that record each call.
#
# How. The real script runs with every collaborator pointed at scratch files
# through RASPUTIN_STOREPROV_*: a fake bao (RASPUTIN_STOREPROV_BAO), a fake
# journal source (RASPUTIN_STOREPROV_JOURNAL) and a fake systemctl first on
# PATH. Each records its argv. No root, no systemd, no store: what systemd and
# the real bao do is test/store-unit-functional.sh.
#
# Shells. Every case runs under each shell in TEST_SHELLS (default: whichever
# of sh, dash and bash are installed), under `busybox sh`, and under
# `busybox sh` with busybox's own applets ahead of PATH, as
# test/store-init-outcome-test.sh does. REQUIRE_BUSYBOX=1 (CI sets it) makes a
# missing busybox a failure.
#
# Root. The suite refuses to run as root, with a failure and not a skip: root
# reads a mode-000 file, so the unreadable-file case would pass over nothing.
#
# Durations. RASPUTIN_STOREPROV_UNSEAL_BOUND is 1 in the cases that reach the
# bound, and LONG_BOUND (37 followed by this suite's pid) in the cases that
# must end before it, so a leftover bound sleeper is `sleep $LONG_BOUND` and
# nothing else. The pid makes it this run's alone: no live process shares it,
# so a concurrent run of this suite, whose sleepers live while it does, never
# has the same sleeper, and only this run's leftovers fail the check
# (geekdojo/geekdojo-brain#1173: a machine-wide `sleep 37` count failed on
# another run's sleeper). The one case that must prove the
# wait lasted the whole bound uses 2: in whole seconds a run of 2 s or more
# reads 2 or more, and one that ended under a second reads 1 at most. The fake health ask honours
# BAO_CLIENT_TIMEOUT as the real client does.
#
# Run:  sh test/store-provision-test.sh
set -u
LC_ALL=C
export LC_ALL

if [ "$(id -u)" = 0 ]; then
	echo "FAILED: this suite must not run as root, because root reads a mode-000 file and the unreadable-file case would prove nothing." >&2
	exit 1
fi
if [ "${REQUIRE_BUSYBOX:-0}" = "1" ] && ! command -v busybox >/dev/null 2>&1; then
	echo "FAILED: REQUIRE_BUSYBOX=1 but busybox is not installed." >&2
	exit 1
fi
command -v ps >/dev/null 2>&1 || { echo "FAILED: this suite needs ps, to show no writer outlives a decision." >&2; exit 1; }

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
OVERLAY="$ROOT/board/rasputin/common/rootfs-overlay"
SCRIPT="$OVERLAY/usr/lib/rasputin/store-provision/rasputin-store-provision.sh"
LIB="$OVERLAY/usr/lib/rasputin/outcome/outcome.sh"
SHIPPED="$OVERLAY/etc/rasputin/openbao/provision.tsv"
for f in "$SCRIPT" "$LIB" "$SHIPPED"; do
	[ -f "$f" ] || { echo "FAILED: the file $f is missing." >&2; exit 1; }
done

if [ -z "${TEST_SHELLS:-}" ]; then
	TEST_SHELLS=""
	for s in sh dash bash; do
		command -v "$s" >/dev/null 2>&1 && TEST_SHELLS="$TEST_SHELLS $s"
	done
fi

TMP=$(mktemp -d)
# The long bound, unique to this run (see Durations above).
LONG_BOUND="37$$"
trap 'end_bound_sleepers; chmod -R u+rwx "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT

BUSYBOX_DIR=""
if command -v busybox >/dev/null 2>&1; then
	BUSYBOX_DIR="$TMP/busybox-applets"
	mkdir -p "$BUSYBOX_DIR"
	for applet in cat rm mv chmod mkdir dirname sed grep tr cut mktemp mkfifo sleep; do
		printf '#!/bin/sh\nexec busybox %s "$@"\n' "$applet" > "$BUSYBOX_DIR/$applet"
		chmod 0755 "$BUSYBOX_DIR/$applet"
	done
	TEST_SHELLS="$TEST_SHELLS busybox_sh busybox_applets"
fi

# --- the fakes -----------------------------------------------------------------
BIN="$TMP/bin"
mkdir -p "$BIN"
# systemctl: records its argv; `show -p InvocationID` prints FAKE_INVOCATION_ID.
cat > "$BIN/systemctl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$FAKE_LOG/systemctl"
case "$*" in "show -p InvocationID --value "*) printf '%s\n' "$FAKE_INVOCATION_ID" ;; esac
EOF
# The journal source: records its argv and pid, then prints the case's lines
# (after FAKE_JOURNAL_DELAY seconds, when set) and follows forever, or, for
# FAKE_JOURNAL=down, exits 1 at once.
cat > "$BIN/journal" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$FAKE_LOG/journal"
printf '%s\n' "$$" > "$FAKE_LOG/journal.pid"
[ "${FAKE_JOURNAL:-}" = down ] && exit 1
[ -n "${FAKE_JOURNAL_DELAY:-}" ] && sleep "$FAKE_JOURNAL_DELAY"
[ -f "$FAKE_STATE/journal" ] && cat "$FAKE_STATE/journal"
exec sleep 1000
EOF
# bao: records each call's argv on one line, and whether the call saw the
# client settings and the login's token in its environment (never the token
# itself): token=login for the provisioner's, token=author for the author's.
# State (mounts, roles, policy text) lives under FAKE_STATE.
cat > "$BIN/bao" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$FAKE_LOG/bao"
_tok=none
if [ -n "${BAO_TOKEN:-}" ]; then
	case "$BAO_TOKEN" in "$FAKE_TOKEN") _tok=login ;; "$FAKE_AUTHOR_TOKEN") _tok=author ;; *) _tok=other ;; esac
fi
printf '%s timeout=%s retries=%s addr=%s cacert=%s cert=%s key=%s token=%s\n' "$1" "${BAO_CLIENT_TIMEOUT:-}" "${BAO_MAX_RETRIES:-}" \
	"${BAO_ADDR:-}" "${BAO_CACERT:-}" "${BAO_CLIENT_CERT:-}" "${BAO_CLIENT_KEY:-}" "$_tok" >> "$FAKE_LOG/bao.env"
case "$1 ${2:-}" in
	"read sys/health")
		case "$FAKE_HEALTH" in
			200) exit 0 ;;
			hang) sleep "${BAO_CLIENT_TIMEOUT%s}"; echo 'Error reading sys/health: context deadline exceeded' >&2; exit 2 ;;
			*) printf 'Error reading sys/health: Error making API request.\n\nCode: 503. Raw Message:\n' >&2; exit 2 ;;
		esac ;;
	"login -method=cert")
		case "$*" in *" name=rasputin-author")
			[ "$FAKE_AUTHOR_LOGIN" = ok ] && { printf '%s' "$FAKE_AUTHOR_TOKEN"; exit 0; } ;;
		*)
			[ "$FAKE_LOGIN" = ok ] && { printf '%s' "$FAKE_TOKEN"; exit 0; } ;;
		esac
		printf 'Error authenticating: Error making API request.\n\nURL: PUT https://127.0.0.1:8200/v1/auth/cert/login\nCode: 403. Errors:\n\n* permission denied\n' >&2
		exit 2 ;;
	"read sys/mounts/"*)
		[ -e "$FAKE_STATE/mount-${2#sys/mounts/}" ] && { printf 'Key Value\ntype kv\n'; exit 0; }
		if [ "$FAKE_MOUNT_READ" = error ]; then
			printf 'Error reading %s: Error making API request.\n\nCode: 500. Errors:\n\n* internal error\n' "$2" >&2; exit 2
		fi
		printf 'Error reading %s: Error making API request.\n\nCode: 400. Errors:\n\n* No secret engine mount at %s/\n' "$2" "${2#sys/mounts/}" >&2
		exit 2 ;;
	"read -field=policy")
		_pn=${3#sys/policies/acl/}
		if [ "$FAKE_POLICY_READ" = error ]; then
			printf 'Error reading %s: Error making API request.\n\nCode: 500. Errors:\n\n* internal error\n' "$3" >&2; exit 2
		fi
		[ -f "$FAKE_STATE/policy-$_pn" ] && { cat "$FAKE_STATE/policy-$_pn"; exit 0; }
		printf 'No value found at %s\n' "$3" >&2
		exit 2 ;;
	"write sys/mounts/"*|"write auth/cert/certs/"*|"write sys/policies/acl/"*)
		# A refused write answers FAKE_REFUSE_CODE (403 when unset), or, for
		# none, nothing the client can read a status from.
		case " $FAKE_REFUSE " in *" $2 "*)
			case "${FAKE_REFUSE_CODE:-403}" in
				none) printf 'Error writing data to %s: context deadline exceeded\n' "$2" >&2 ;;
				*) printf 'Error writing data to %s: Error making API request.\n\nCode: %s. Errors:\n\n* refused\n' "$2" "${FAKE_REFUSE_CODE:-403}" >&2 ;;
			esac
			exit 2 ;;
		esac
		case "$2" in
			sys/mounts/*) : > "$FAKE_STATE/mount-${2#sys/mounts/}" ;;
			sys/policies/acl/*) cat "${3#policy=@}" > "$FAKE_STATE/policy-${2#sys/policies/acl/}" || exit 2 ;;
			*) printf '%s\n' "${2#auth/cert/certs/}" >> "$FAKE_STATE/roles" ;;
		esac
		exit 0 ;;
	"list auth/cert/certs")
		[ "$FAKE_LIST" = error ] && { printf 'Error listing auth/cert/certs: Code: 500.\n' >&2; exit 2; }
		printf 'Keys\n----\n'
		cat "$FAKE_STATE/roles" 2>/dev/null
		exit 0 ;;
esac
echo "fake bao: unexpected call: $*" >&2
exit 99
EOF
chmod 0755 "$BIN/systemctl" "$BIN/journal" "$BIN/bao"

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
contains() { case "$2" in *"$1"*) return 0 ;; *) return 1 ;; esac; }
perms() { ls -ld "$1" 2>/dev/null | cut -c1-10; }
res() { sed -n "s/^$1=//p" "$WORK/result" 2>/dev/null; }
rec() { sed -n "s/^$1=//p" "$RUN/outcome" 2>/dev/null; }
calls() { [ -f "$LOG/$1" ] && grep -c '' "$LOG/$1" || echo 0; }
TAG=rasputin-store-provision
TOKEN=s.FAKEtoken0123456789abcdef
AUTHOR_TOKEN=FAKE-author-token-0123456789
INV=0123456789abcdef0123456789abcdef
OK_LINE='2026-10-12T00:00:01.000Z [INFO]  core: unsealed with stored key'
NONE_LINE='2026-10-12T00:00:00.500Z [WARN]  failed to unseal core: error="stored unseal keys are supported, but none were found: is the server initialized?"'

# setup — a fresh scratch tree: the record directory absent (pre makes it), the
# work directory present (systemd's RuntimeDirectory), one valid item, the
# credentials, a boot id, a console file and empty fake state.
setup() {
	W=$(mktemp -d "$TMP/w.XXXXXX")
	RUN="$W/run" WORK="$W/work" CONFIG="$W/provision.tsv" CREDS="$W/creds" LOG="$W/log" STATE="$W/state"
	PD="$W/openbao-policy"
	mkdir -p "$WORK" "$CREDS" "$LOG" "$STATE" "$PD"
	printf 'path "rasputin-app-keys/encrypt/+" {\n  capabilities = ["update"]\n}\n' > "$PD/rasputin-app-keys.hcl"
	printf 'path "sys/mounts/auth/cert/tune" {\n  capabilities = ["read", "update"]\n}\n' > "$PD/rasputin-app-cert-tune.hcl"
	printf 'role\trasputin-rel-x\trasputin-bindable\n' > "$CONFIG"
	: > "$CREDS/store-ca.pem"; : > "$CREDS/provisioner.pem"; : > "$CREDS/provisioner.key"
	BOOT_ID="b00710d0-0000-4000-8000-000000000805"
	printf '%s\n' "$BOOT_ID" > "$W/bootid"
	: > "$W/kmsg"
	FAKE_INVOCATION_ID=$INV FAKE_JOURNAL="" FAKE_JOURNAL_DELAY="" FAKE_HEALTH=503 FAKE_LOGIN=ok
	FAKE_MOUNT_READ="" FAKE_REFUSE="" FAKE_REFUSE_CODE="" FAKE_LIST="" BOUND=$LONG_BOUND
	FAKE_AUTHOR_LOGIN=ok FAKE_POLICY_READ=""
}
journal_says() { printf '%s\n' "$@" > "$STATE/journal"; }

# run PHASE [VAR=VALUE ...] — the script under $SH with every collaborator in
# the scratch tree; stdout, stderr, status and whole seconds taken apart.
run() {
	_phase=$1; shift
	case "$SH" in
		busybox_sh|busybox_applets) _cmd="busybox sh" ;;
		*) _cmd=$SH ;;
	esac
	_path="$BIN:$PATH"
	[ "$SH" = busybox_applets ] && _path="$BIN:$BUSYBOX_DIR:$PATH"
	_t0=$(date +%s)
	# shellcheck disable=SC2086 # _cmd is "busybox sh" on purpose
	env PATH="$_path" RASPUTIN_STOREPROV_RUN="$RUN" RASPUTIN_STOREPROV_WORK="$WORK" \
		RASPUTIN_STOREPROV_CONFIG="$CONFIG" RASPUTIN_STOREPROV_CREDS="$CREDS" RASPUTIN_STOREPROV_BAO="$BIN/bao" \
		RASPUTIN_STOREPROV_JOURNAL="$BIN/journal" RASPUTIN_STOREPROV_BOOTID="$W/bootid" RASPUTIN_STOREPROV_KMSG="$W/kmsg" \
		RASPUTIN_STOREPROV_UNSEAL_BOUND="$BOUND" RASPUTIN_STOREPROV_POLICY_DIR="$PD" \
		FAKE_LOG="$LOG" FAKE_STATE="$STATE" FAKE_TOKEN="$TOKEN" FAKE_AUTHOR_TOKEN="$AUTHOR_TOKEN" \
		FAKE_AUTHOR_LOGIN="$FAKE_AUTHOR_LOGIN" FAKE_POLICY_READ="$FAKE_POLICY_READ" \
		FAKE_INVOCATION_ID="$FAKE_INVOCATION_ID" FAKE_JOURNAL="$FAKE_JOURNAL" FAKE_JOURNAL_DELAY="$FAKE_JOURNAL_DELAY" \
		FAKE_HEALTH="$FAKE_HEALTH" FAKE_LOGIN="$FAKE_LOGIN" FAKE_MOUNT_READ="$FAKE_MOUNT_READ" FAKE_REFUSE="$FAKE_REFUSE" \
		FAKE_REFUSE_CODE="$FAKE_REFUSE_CODE" FAKE_LIST="$FAKE_LIST" "$@" \
		$_cmd "$SCRIPT" "$_phase" > "$W/stdout" 2> "$W/stderr"
	RC=$?
	EL=$(( $(date +%s) - _t0 ))
	OUT=$(cat "$W/stdout")
	# Every output of every run, for TC-805-23's search.
	cat "$W/stdout" "$W/stderr" "$WORK/result" "$RUN/outcome" "$W/kmsg" "$LOG"/* >> "$TMP/all-outputs" 2>/dev/null
}

# writers_left — what this run left alive: the case's journal source, this
# run's bound sleeper (`sleep $LONG_BOUND`), a health ask through this run's
# fake bao; empty when none is. Every one is this run's own, so a concurrent
# run of the suite is never counted.
writers_left() {
	_jp=$(cat "$LOG/journal.pid" 2>/dev/null)
	_alive=""
	[ -n "$_jp" ] && kill -0 "$_jp" 2>/dev/null && _alive="journal source $_jp"
	_sl=$(ps -eo args 2>/dev/null | grep -cx "sleep $LONG_BOUND" || true)
	[ "$_sl" -gt 0 ] && _alive="$_alive; $_sl 'sleep $LONG_BOUND' bound sleeper(s)"
	_hs=$(ps -eo args 2>/dev/null | awk -v p="$BIN/bao read sys/health" 'index($0, p) && $1 != "awk"' | grep -c '' || true)
	[ "$_hs" -gt 0 ] && _alive="$_alive; $_hs health ask(s)"
	printf '%s' "$_alive"
}
# end_bound_sleepers — end every `sleep $LONG_BOUND`: only this run starts one.
end_bound_sleepers() {
	ps -eo pid=,args= 2>/dev/null | awk -v a="sleep $LONG_BOUND" '{ p = $1; $1 = ""; sub(/^ +/, ""); if ($0 == a) print p }' |
		while IFS= read -r _p; do kill "$_p" 2>/dev/null; done
}
# no_writers LABEL — no journal source, bound sleeper or health ask survives
# the run, and the fifo is gone.
no_writers() {
	_alive=$(writers_left)
	ok "$1: no journal source, bound sleeper or health ask is left" "$(yes_if [ -z "$_alive" ])" "$_alive"
	_jp=$(cat "$LOG/journal.pid" 2>/dev/null)
	[ -n "$_jp" ] && kill "$_jp" 2>/dev/null
	# A leaked bound sleeper is this run's alone: end it, so it fails this
	# case and is not counted again by the next.
	end_bound_sleepers
	_fifo=$(ls -A "$WORK" 2>/dev/null | grep '^\.wait\.' || true)
	ok "$1: the fifo is gone" "$(yes_if [ -z "$_fifo" ])" "left: $_fifo"
}
# count ERE FILE — the lines of FILE matching ERE; 0 when there is no FILE.
count() { _ct=$(grep -cE -- "$1" "$2" 2>/dev/null); echo "${_ct:-0}"; }
health_asks() { count '^read sys/health$' "$LOG/bao"; }
no_login() { ok "$1: no login was made" "$(yes_if [ "$(count '^login' "$LOG/bao")" = 0 ])" "$(cat "$LOG/bao" 2>/dev/null)"; }

# --- TC-805-16: the parse fails closed ------------------------------------------
# parse_rows TC — each LABEL|TEXT|NEEDLE row on stdin refuses the whole file,
# in wait and in apply, before any call.
parse_rows() {
	while IFS='|' read -r label text needle; do
		[ -n "$label" ] || continue
		for phase in wait apply; do
			setup
			printf '%b' "$text" > "$CONFIG"
			run "$phase"
			ok "$1 $label: $phase exits 1" "$(yes_if [ "$RC" = 1 ])" "rc=$RC $OUT $(cat "$W/stderr")"
			ok "$1 $label: $phase's result is failed" "$(yes_if [ "$(res outcome)" = failed ])" "$(cat "$WORK/result" 2>&1)"
			ok "$1 $label: $phase's reason names $needle" "$(yes_if contains "$needle" "$(res reason)")" "$(res reason)"
			ok "$1 $label: $phase made no systemctl, journal or bao call" \
				"$(yes_if [ "$(calls systemctl)$(calls journal)$(calls bao)" = 000 ])" "$(cat "$LOG"/* 2>/dev/null)"
		done
	done
}
parse_cases() {
	_tab=$(printf '\t')
	parse_rows TC-805-16 <<EOF_CASES
an unknown kind|secret\trasputin-rel-x\n|Line 1 of
a mount with a third field|mount\trasputin-rel-x\textra\n|Line 1 of
a role with two fields|role\trasputin-rel-x\n|Line 1 of
a role with four fields|role\trasputin-rel-x\trasputin-bindable\tx\n|Line 1 of
a duplicate|mount\trasputin-rel-x\n# c\nmount\trasputin-rel-x\n|Line 3 of
a name without the prefix|mount\trasputin-x\n|Line 1 of
the bare prefix|mount\trasputin-rel-\n|Line 1 of
a name with /|mount\trasputin-rel-a/b\n|Line 1 of
a name with a comma|mount\trasputin-rel-a,b\n|Line 1 of
a name with a space|mount\trasputin-rel-a b\n|Line 1 of
a name with an uppercase letter|mount\trasputin-rel-A\n|Line 1 of
a role binding rasputin-api|role\trasputin-rel-x\trasputin-api\n|Line 1 of
a role binding rasputin-seal-rotate|role\trasputin-rel-x\trasputin-seal-rotate\n|Line 1 of
EOF_CASES
	for phase in wait apply; do
		setup; rm -f "$CONFIG"; run "$phase"
		ok "TC-805-16 a missing file: $phase exits 1, failed, naming the file, with no call" \
			"$(yes_if eval '[ "$RC" = 1 ] && [ "$(res outcome)" = failed ] && contains "$CONFIG" "$(res reason)" && [ "$(calls systemctl)$(calls journal)$(calls bao)" = 000 ]')" "rc=$RC $(cat "$WORK/result" 2>&1)"
		setup; chmod 000 "$CONFIG"; run "$phase"
		ok "TC-805-16 an unreadable file: $phase exits 1, failed, naming the file, with no call" \
			"$(yes_if eval '[ "$RC" = 1 ] && [ "$(res outcome)" = failed ] && contains "$CONFIG" "$(res reason)" && [ "$(calls systemctl)$(calls journal)$(calls bao)" = 000 ]')" "rc=$RC $(cat "$WORK/result" 2>&1)"
		chmod 600 "$CONFIG"
	done
	# Comments and blank lines are skipped: one item behind them parses, so
	# apply reaches the store.
	setup
	printf '# a comment\n\n   \n%s\n# another\n' "role${_tab}rasputin-rel-x${_tab}rasputin-bindable" > "$CONFIG"
	run apply
	ok "TC-805-16 comment and blank lines are skipped: the one item is applied" \
		"$(yes_if eval '[ "$RC" = 0 ] && [ "$(res outcome)" = applied ] && [ "$(res changed)" = 1 ]')" "rc=$RC $(cat "$WORK/result" 2>&1) $(cat "$W/stderr")"
	# A file with no entry: no wait and no store call.
	setup; printf '# nothing\n' > "$CONFIG"; run wait
	ok "TC-805-16 a provision.tsv with no entry: wait exits 0 at once with zero fake calls" \
		"$(yes_if eval '[ "$RC" = 0 ] && [ "$EL" -le 1 ] && [ "$(calls systemctl)$(calls journal)$(calls bao)" = 000 ] && [ ! -e "$WORK/result" ]')" "rc=$RC el=$EL $(cat "$LOG"/* 2>/dev/null)"
	run apply
	ok "TC-805-16 a provision.tsv with no entry: apply gives unchanged changed=0 with zero bao calls" \
		"$(yes_if eval '[ "$RC" = 0 ] && [ "$(res outcome)" = unchanged ] && [ "$(res changed)" = 0 ] && [ "$(calls bao)" = 0 ]')" "rc=$RC $(cat "$WORK/result" 2>&1)"
}

# --- TC-805-17: the unseal wait ---------------------------------------------------
# The leftover check's own controls (geekdojo/geekdojo-brain#1173). A bound
# sleeper this run leaves fails it; another run's `sleep 37`, or a sleeper
# from a concurrent run of this suite, does not.
# execd PID ARGS — PID's argv reads ARGS, so ps sees the sleeper and not the
# fork before its exec; at most 200 looks, so a sleeper that never starts
# fails the control rather than hanging it.
execd() {
	_n=0
	while [ "$_n" -lt 200 ]; do
		[ "$(ps -o args= -p "$1" 2>/dev/null)" = "$2" ] && return 0
		_n=$((_n + 1))
	done
	return 1
}
writers_left_controls() {
	setup
	end_bound_sleepers
	sleep "$LONG_BOUND" & _own=$!
	_up=$(yes_if execd "$_own" "sleep $LONG_BOUND")
	_got=$(writers_left)
	kill "$_own" 2>/dev/null; wait "$_own" 2>/dev/null
	ok "TC-805-17 control: a bound sleeper this run leaves is caught" \
		"$(yes_if eval '[ "$_up" = 0 ] && contains "1 '"'"'sleep $LONG_BOUND'"'"' bound sleeper(s)" "$_got"')" "up=$_up got: '$_got'"
	sleep 37 & _f1=$!
	sleep "37$_f1" & _f2=$!
	_up=$(yes_if eval 'execd "$_f1" "sleep 37" && execd "$_f2" "sleep 37$_f1"')
	_got=$(writers_left)
	kill "$_f1" "$_f2" 2>/dev/null; wait "$_f1" "$_f2" 2>/dev/null
	ok "TC-805-17 control: another run's bound sleeper is not counted" \
		"$(yes_if eval '[ "$_up" = 0 ] && [ -z "$_got" ]')" "up=$_up got: '$_got'"
}
wait_cases() {
	writers_left_controls
	# The success line, at once (the replay case) and after a delay.
	for delay in "" 1; do
		setup; journal_says "$OK_LINE"; FAKE_JOURNAL_DELAY=$delay
		run wait
		_l="TC-805-17 success line${delay:+ after ${delay}s}"
		ok "$_l: wait exits 0 before the bound" "$(yes_if eval '[ "$RC" = 0 ] && [ "$EL" -lt 10 ]')" "rc=$RC el=$EL $(cat "$WORK/result" 2>&1)"
		ok "$_l: the journal source's argv is exactly the store run's filter" \
			"$(yes_if [ "$(cat "$LOG/journal" 2>/dev/null)" = "--follow --no-tail -o cat _SYSTEMD_INVOCATION_ID=$INV" ])" "$(cat "$LOG/journal" 2>&1)"
		ok "$_l: systemctl was asked the store's InvocationID" \
			"$(yes_if [ "$(cat "$LOG/systemctl" 2>/dev/null)" = "show -p InvocationID --value openbao.service" ])" "$(cat "$LOG/systemctl" 2>&1)"
		ok "$_l: no health ask was made" "$(yes_if [ "$(health_asks)" = 0 ])" "$(cat "$LOG/bao" 2>/dev/null)"
		no_writers "$_l"
		run apply
		ok "$_l: apply then logs in" "$(yes_if grep -q '^login -method=cert -token-only -no-store name=rasputin-provisioner$' "$LOG/bao")" "$(cat "$LOG/bao" 2>&1)"
	done
	# The ignored self-init line, then success.
	setup; journal_says "$NONE_LINE" "$OK_LINE"; run wait
	ok "TC-805-17 none were found, then success: wait ends on success" \
		"$(yes_if eval '[ "$RC" = 0 ] && [ "$EL" -lt 10 ] && [ "$(health_asks)" = 0 ]')" "rc=$RC el=$EL $(cat "$WORK/result" 2>&1)"
	no_writers "TC-805-17 none were found, then success"
	# Every terminal line (F-805-12: by exclusion).
	while IFS='|' read -r label line want; do
		[ -n "$label" ] || continue
		setup; journal_says "$NONE_LINE" "$line"; run wait
		_l="TC-805-17 terminal: $label"
		ok "$_l: wait exits 1 before the bound" "$(yes_if eval '[ "$RC" = 1 ] && [ "$EL" -lt 10 ]')" "rc=$RC el=$EL"
		ok "$_l: the result is failed" "$(yes_if [ "$(res outcome)" = failed ])" "$(cat "$WORK/result" 2>&1)"
		ok "$_l: the reason quotes the line's error text" "$(yes_if contains "$want" "$(res reason)")" "$(res reason)"
		ok "$_l: the reason does not name the bound" "$(yes_if eval '! contains "within" "$(res reason)"')" "$(res reason)"
		ok "$_l: no health ask was made" "$(yes_if [ "$(health_asks)" = 0 ])" "$(cat "$LOG/bao" 2>/dev/null)"
		no_login "$_l"
		no_writers "$_l"
	done <<'EOF_TERM'
fetching stored unseal keys failed|2026-10-12T00:00:01Z [WARN]  failed to unseal core: error="fetching stored unseal keys failed: failed to decrypt keys from storage: unknown key id"|it logged: fetching stored unseal keys failed: failed to decrypt keys from storage: unknown key id)
unseal with stored key failed|2026-10-12T00:00:01Z [WARN]  failed to unseal core: error="unseal with stored key failed: barrier error"|it logged: unseal with stored key failed: barrier error)
expected exactly one stored key|2026-10-12T00:00:01Z [WARN]  failed to unseal core: error="expected exactly one stored key"|it logged: expected exactly one stored key)
vault still sealed after using stored unseal key|2026-10-12T00:00:01Z [WARN]  core: vault still sealed after using stored unseal key|it logged: vault still sealed after using stored unseal key)
error unsealing core|2026-10-12T00:00:01Z [ERROR] error unsealing core: error="self-initialization failed: refusing to unseal"|it logged: self-initialization failed: refusing to unseal)
failed to automatically unseal after initialization|2026-10-12T00:00:01Z [ERROR] core: failed to automatically unseal after initialization with no recovery keys: err="unseal failed"|it logged: unseal failed)
EOF_TERM
	# A dropped success line: nothing logged, health 200 at the bound.
	setup; BOUND=1; FAKE_HEALTH=200; run wait
	ok "TC-805-17 dropped success line: wait exits 0 on the bound's one health ask" \
		"$(yes_if eval '[ "$RC" = 0 ] && [ "$EL" -ge 1 ] && [ "$(health_asks)" = 1 ]')" "rc=$RC el=$EL asks=$(health_asks)"
	ok "TC-805-17 dropped success line: the health ask carried BAO_CLIENT_TIMEOUT=2s and BAO_MAX_RETRIES=0" \
		"$(yes_if grep -q '^read timeout=2s retries=0 ' "$LOG/bao.env")" "$(cat "$LOG/bao.env" 2>&1)"
	no_writers "TC-805-17 dropped success line"
	# No fact: sealed, or a health ask that hangs to its 2 s timeout.
	for h in 503 hang; do
		setup; BOUND=1; FAKE_HEALTH=$h; run wait
		_l="TC-805-17 no fact, health $h"
		ok "$_l: wait exits 1 by the bound + 2 s" "$(yes_if eval '[ "$RC" = 1 ] && [ "$EL" -ge 1 ] && [ "$EL" -le 4 ]')" "rc=$RC el=$EL"
		ok "$_l: the reason names the bound" "$(yes_if contains 'logged no unseal result within 1 s' "$(res reason)")" "$(res reason)"
		ok "$_l: exactly one health ask" "$(yes_if [ "$(health_asks)" = 1 ])" "asks=$(health_asks)"
		no_login "$_l"
		no_writers "$_l"
	done
	# The journal source down at once: no hang, EOF is not success.
	for h in 200 503; do
		setup; BOUND=1; FAKE_JOURNAL=down; FAKE_HEALTH=$h; run wait
		_l="TC-805-17 journal source down, health $h"
		_want=1; [ "$h" = 200 ] && _want=0
		ok "$_l: wait ends by the bound's health ask with $_want" \
			"$(yes_if eval '[ "$RC" = "$_want" ] && [ "$EL" -ge 1 ] && [ "$EL" -le 4 ] && [ "$(health_asks)" = 1 ]')" "rc=$RC el=$EL asks=$(health_asks)"
		no_writers "$_l"
	done
	# F-805-25: a journal source that exits at once must not end the wait
	# early through the fifo's EOF. The wait lasts the whole bound, and only
	# then does the reason name the bound.
	for h in 200 503; do
		setup; BOUND=2; FAKE_JOURNAL=down; FAKE_HEALTH=$h; run wait
		_l="TC-805-17 journal source exits at once, bound 2 s, health $h"
		_want=1; [ "$h" = 200 ] && _want=0
		ok "$_l: wait lasts at least the bound, then ends with $_want on one health ask" \
			"$(yes_if eval '[ "$RC" = "$_want" ] && [ "$EL" -ge 2 ] && [ "$EL" -le 5 ] && [ "$(health_asks)" = 1 ]')" "rc=$RC el=$EL asks=$(health_asks)"
		if [ "$h" = 503 ]; then
			ok "$_l: the reason names the 2 s bound" "$(yes_if contains 'logged no unseal result within 2 s' "$(res reason)")" "$(res reason)"
		fi
		no_writers "$_l"
	done
	# An empty or malformed InvocationID: refused before any journal source.
	for id in "" "zz23456789abcdef0123456789abcdef" "0123456789abcdef" "0123456789ABCDEF0123456789ABCDEF"; do
		setup; FAKE_INVOCATION_ID=$id; run wait
		_l="TC-805-17 InvocationID '$id'"
		ok "$_l: wait exits 1 naming the store's run" \
			"$(yes_if eval '[ "$RC" = 1 ] && contains "current run could not be identified" "$(res reason)"')" "rc=$RC $(res reason)"
		ok "$_l: no journal source was started" "$(yes_if [ "$(calls journal)" = 0 ])" "$(cat "$LOG/journal" 2>&1)"
	done
	# Untrusted text: a terminal line carrying command substitutions runs nothing.
	setup
	journal_says "2026-10-12T00:00:01Z [WARN]  failed to unseal core: error=\"fetching stored unseal keys failed: \$(touch $W/pwned) \`touch $W/pwned2\`\""
	run wait
	ok "TC-805-17 untrusted text: nothing it names was executed" "$(yes_if eval '[ ! -e "$W/pwned" ] && [ ! -e "$W/pwned2" ]')"
	ok "TC-805-17 untrusted text: it reaches the result as text, cut to the error field" \
		"$(yes_if contains "(it logged: fetching stored unseal keys failed: \$(touch $W/pwned) \`touch $W/pwned2\`)" "$(res reason)")" "$(res reason)"
	no_writers "TC-805-17 untrusted text"
	# Every case above made at most one health ask (no interval poll); the
	# count is asserted in each.
}

# --- TC-805-18 to TC-805-21: login, mounts, roles, the outcome ---------------
apply_cases() {
	_tab=$(printf '\t')
	setup; FAKE_LOGIN=refuse; printf 'mount\trasputin-rel-m\nrole\trasputin-rel-x\trasputin-bindable\n' > "$CONFIG"; run apply
	ok "TC-805-18 login refused: failed, exit 1" "$(yes_if eval '[ "$RC" = 1 ] && [ "$(res outcome)" = failed ]')" "rc=$RC"
	ok "TC-805-18 login refused: the reason names the login and its 403" "$(yes_if contains 'could not log in to the secrets store (HTTP 403)' "$(res reason)")" "$(res reason)"
	ok "TC-805-18 login refused: no mount or role call" "$(yes_if [ "$(calls bao)" = 1 ])" "$(cat "$LOG/bao")"
	ok "TC-805-18 the login carried the client settings and the provisioner's credentials" \
		"$(yes_if grep -qx "login timeout=2s retries=0 addr=https://127.0.0.1:8200 cacert=$CREDS/store-ca.pem cert=$CREDS/provisioner.pem key=$CREDS/provisioner.key token=none" "$LOG/bao.env")" "$(cat "$LOG/bao.env")"

	# TC-805-19: a mount present, absent, or a read that errors.
	setup; printf 'mount\trasputin-rel-m\n' > "$CONFIG"; : > "$STATE/mount-rasputin-rel-m"; run apply
	ok "TC-805-19 mount present: no write, unchanged" \
		"$(yes_if eval '[ "$RC" = 0 ] && [ "$(res outcome)" = unchanged ] && ! grep -q "^write" "$LOG/bao"')" "$(cat "$LOG/bao")"
	setup; printf 'mount\trasputin-rel-m\n' > "$CONFIG"; run apply
	ok "TC-805-19 mount absent: exactly write sys/mounts/rasputin-rel-m type=kv-v2, applied changed=1" \
		"$(yes_if eval '[ "$RC" = 0 ] && [ "$(res outcome)" = applied ] && [ "$(res changed)" = 1 ] && [ "$(grep "^write" "$LOG/bao")" = "write sys/mounts/rasputin-rel-m type=kv-v2" ]')" "$(cat "$LOG/bao")"
	ok "TC-805-19 mount absent: one INFO line for the change" "$(yes_if contains "<6>$TAG: added the kv-v2 mount rasputin-rel-m." "$OUT")" "$OUT"
	ok "TC-805-19 calls after login carry the login's token in the environment" \
		"$(yes_if [ "$(count 'token=login' "$LOG/bao.env")" = 2 ])" "$(cat "$LOG/bao.env")"
	setup; printf 'mount\trasputin-rel-m\n' > "$CONFIG"; FAKE_MOUNT_READ=error; run apply
	ok "TC-805-19 mount read errors: failed with no write" \
		"$(yes_if eval '[ "$RC" = 1 ] && [ "$(res outcome)" = failed ] && contains "HTTP 500" "$(res reason)" && ! grep -q "^write" "$LOG/bao"')" "$(res reason) $(cat "$LOG/bao")"

	# TC-805-20: a role present (exact line), only a prefix, absent, refused.
	setup; printf 'rasputin-rel-x\n' > "$STATE/roles"; run apply
	ok "TC-805-20 role listed by exact line: no write, unchanged" \
		"$(yes_if eval '[ "$RC" = 0 ] && [ "$(res outcome)" = unchanged ] && ! grep -q "^write" "$LOG/bao"')" "$(cat "$LOG/bao")"
	ok "TC-805-20 presence comes from one LIST, never a role read" \
		"$(yes_if eval '[ "$(grep -c "^list auth/cert/certs$" "$LOG/bao")" = 1 ] && ! grep -q "^read auth/cert" "$LOG/bao"')" "$(cat "$LOG/bao")"
	for listed in rasputin-rel-x-long rasputin-rel-xx; do
		setup; printf '%s\n' "$listed" > "$STATE/roles"; run apply
		ok "TC-805-20 only $listed listed: rasputin-rel-x counts as absent and is written" \
			"$(yes_if eval '[ "$(res outcome)" = applied ] && grep -q "^write auth/cert/certs/rasputin-rel-x " "$LOG/bao"')" "$(cat "$LOG/bao")"
	done
	# TC-1189-08: the CommonName is the literal rasputin-rel-*, never
	# expanded: the run's working directory holds a file the glob would
	# match.
	setup; : > "$W/allowed_common_names=rasputin-rel-x"
	_here=$(pwd); cd "$W" || exit 1; run apply; cd "$_here" || exit 1
	ok "TC-805-20 TC-1189-08 role absent: exactly the role write, every value a string, the CommonName the literal rasputin-rel-* though a file in the working directory matches it" \
		"$(yes_if [ "$(grep '^write' "$LOG/bao")" = "write auth/cert/certs/rasputin-rel-x certificate=@$CREDS/store-ca.pem allowed_common_names=rasputin-rel-* token_policies=rasputin-bindable token_no_default_policy=true token_ttl=1h" ])" "$(grep '^write' "$LOG/bao")"
	ok "TC-805-20 role absent: one INFO line for the change" "$(yes_if contains "<6>$TAG: added the cert role rasputin-rel-x, bound to rasputin-bindable." "$OUT")" "$OUT"
	setup; FAKE_REFUSE=auth/cert/certs/rasputin-rel-x; run apply
	ok "TC-805-20 role write refused: failed, exit 1, the reason naming the path and 403" \
		"$(yes_if eval '[ "$RC" = 1 ] && [ "$(res outcome)" = failed ] && contains "write to auth/cert/certs/rasputin-rel-x (HTTP 403)" "$(res reason)"')" "rc=$RC $(res reason)"
	setup; FAKE_LIST=error; run apply
	ok "TC-805-20 the LIST errors: failed with no write" \
		"$(yes_if eval '[ "$RC" = 1 ] && [ "$(res outcome)" = failed ] && ! grep -q "^write" "$LOG/bao"')" "$(res reason)"

	# TC-805-21: the outcome.
	setup; printf 'mount\trasputin-rel-m\nrole\trasputin-rel-x\trasputin-bindable\n' > "$CONFIG"; run apply
	ok "TC-805-21 two absent items: applied changed=2, exit 0, with a reason" \
		"$(yes_if eval '[ "$RC" = 0 ] && [ "$(res outcome)" = applied ] && [ "$(res changed)" = 2 ] && [ -n "$(res reason)" ]')" "rc=$RC $(cat "$WORK/result")"
	run apply
	ok "TC-805-21 the same items again: unchanged changed=0, exit 0, and no write" \
		"$(yes_if eval '[ "$RC" = 0 ] && [ "$(res outcome)" = unchanged ] && [ "$(res changed)" = 0 ] && [ "$(grep -c "^write" "$LOG/bao")" = 2 ]')" "rc=$RC $(cat "$WORK/result")"
	setup; printf 'mount\trasputin-rel-m\n' > "$CONFIG"; FAKE_REFUSE=sys/mounts/rasputin-rel-m; run apply
	ok "TC-805-21 a refused write: failed, exit 1, with the reason" \
		"$(yes_if eval '[ "$RC" = 1 ] && [ "$(res outcome)" = failed ] && [ "$(res changed)" = 0 ] && contains "sys/mounts/rasputin-rel-m (HTTP 403)" "$(res reason)"')" "rc=$RC $(cat "$WORK/result")"
}

# --- TC-1084-34: the author's items (geekdojo/geekdojo-brain#1084) -------------
# OLD_ROLES is a store initialised before the author: the previous release's
# three roles. NEW_ROLES adds rasputin-author, as init.json now makes it.
OLD_ROLES='rasputin-api
rasputin-provisioner
rasputin-seal-rotate'
NEW_ROLES="$OLD_ROLES
rasputin-author"
NO_AUTHOR_REASON="This secrets store was initialised before release 2026.11.3, so it has no identity that can add the app-key engine; app keys are unavailable on it."
# shipped_store ROLES — setup, the shipped provision.tsv, the store's roles.
shipped_store() { setup; cp "$SHIPPED" "$CONFIG"; printf '%s\n' "$1" > "$STATE/roles"; }
app_calls() { count 'rasputin-app-' "$LOG/bao"; }
author_logins() { count '^login .*name=rasputin-author$' "$LOG/bao"; }
authored_cases() {
	_tab=$(printf '\t')
	# The shipped file holds exactly #1084's three items, then #1173's
	# cert-tune policy and role, in order.
	ok "TC-1084-34 TC-1173-22 the shipped provision.tsv's items are the app-key engine, policy and role, then the cert-tune policy and role, in that order" \
		"$(yes_if [ "$(grep -v -e '^#' -e '^[[:space:]]*$' "$SHIPPED")" = "engine${_tab}rasputin-app-keys${_tab}transit
policy${_tab}rasputin-app-keys
role${_tab}rasputin-app-keys${_tab}rasputin-app-keys
policy${_tab}rasputin-app-cert-tune
role${_tab}rasputin-app-cert-tune${_tab}rasputin-app-cert-tune" ])" "$(grep -v '^#' "$SHIPPED")"

	# A store initialised before the author: unchanged, the sentence at <6>,
	# no author login, no rasputin-app-* call.
	shipped_store "$OLD_ROLES"; run pre; run apply
	ok "TC-1084-34 old store: apply exits 0, unchanged changed=0" \
		"$(yes_if eval '[ "$RC" = 0 ] && [ "$(res outcome)" = unchanged ] && [ "$(res changed)" = 0 ]')" "rc=$RC $(cat "$WORK/result" 2>&1)"
	ok "TC-1084-34 old store: the reason is the 'initialised before release' sentence" \
		"$(yes_if [ "$(res reason)" = "$NO_AUTHOR_REASON" ])" "$(res reason)"
	ok "TC-1084-34 old store: no author login and no rasputin-app-* call" \
		"$(yes_if eval '[ "$(author_logins)" = 0 ] && [ "$(app_calls)" = 0 ]')" "$(cat "$LOG/bao")"
	ok "TC-1084-34 old store: the store calls are exactly the provisioner's login and its role list" \
		"$(yes_if [ "$(cat "$LOG/bao")" = "login -method=cert -token-only -no-store name=rasputin-provisioner
list auth/cert/certs" ])" "$(cat "$LOG/bao")"
	run record INVOCATION_ID=$INV
	ok "TC-1084-34 old store: the record says unchanged, and the line is <6> with the sentence" \
		"$(yes_if eval '[ "$(rec outcome)" = unchanged ] && [ "$OUT" = "<6>$TAG: outcome=unchanged changed=0 reason=\"$NO_AUTHOR_REASON\"" ]')" "$OUT"

	# A fresh store: applied changed=5 (#1084's three items and #1173's two),
	# as the author, then unchanged.
	shipped_store "$NEW_ROLES"; run apply
	ok "TC-1084-34 fresh store: apply exits 0, applied changed=5" \
		"$(yes_if eval '[ "$RC" = 0 ] && [ "$(res outcome)" = applied ] && [ "$(res changed)" = 5 ]')" "rc=$RC $(cat "$WORK/result" 2>&1) $(cat "$W/stderr")"
	ok "TC-1084-34 fresh store: the calls are the provisioner's login and list, the author's login, then the engine, the two policies and the two roles (the script applies engines, then policies, then roles), each read first where it can be" \
		"$(yes_if [ "$(cat "$LOG/bao")" = "login -method=cert -token-only -no-store name=rasputin-provisioner
list auth/cert/certs
login -method=cert -token-only -no-store name=rasputin-author
read sys/mounts/rasputin-app-keys
write sys/mounts/rasputin-app-keys type=transit
read -field=policy sys/policies/acl/rasputin-app-keys
write sys/policies/acl/rasputin-app-keys policy=@$PD/rasputin-app-keys.hcl
read -field=policy sys/policies/acl/rasputin-app-cert-tune
write sys/policies/acl/rasputin-app-cert-tune policy=@$PD/rasputin-app-cert-tune.hcl
write auth/cert/certs/rasputin-app-keys certificate=@$CREDS/store-ca.pem allowed_common_names=rasputin-app-keys token_policies=rasputin-app-keys token_no_default_policy=true token_ttl=1h
write auth/cert/certs/rasputin-app-cert-tune certificate=@$CREDS/store-ca.pem allowed_common_names=rasputin-app-cert-tune token_policies=rasputin-app-cert-tune token_no_default_policy=true token_ttl=1h" ])" "$(cat "$LOG/bao")"
	ok "TC-1084-34 fresh store: the author's login carried no token, and every rasputin-app-* call carried the author's" \
		"$(yes_if eval '[ "$(sed -n 3p "$LOG/bao.env")" = "login timeout=2s retries=0 addr=https://127.0.0.1:8200 cacert=$CREDS/store-ca.pem cert=$CREDS/provisioner.pem key=$CREDS/provisioner.key token=none" ] && [ "$(sed -n "4,\$p" "$LOG/bao.env" | grep -vc " token=author\$")" = 0 ]')" "$(cat "$LOG/bao.env")"
	ok "TC-1084-34 fresh store: each policy written is the image file's text" \
		"$(yes_if eval 'cmp -s "$PD/rasputin-app-keys.hcl" "$STATE/policy-rasputin-app-keys" && cmp -s "$PD/rasputin-app-cert-tune.hcl" "$STATE/policy-rasputin-app-cert-tune"')"
	ok "TC-1084-34 fresh store: one <6> line per item" \
		"$(yes_if eval 'contains "<6>$TAG: added the transit engine rasputin-app-keys." "$OUT" && contains "<6>$TAG: added the policy rasputin-app-keys from $PD/rasputin-app-keys.hcl." "$OUT" && contains "<6>$TAG: added the cert role rasputin-app-keys, bound to rasputin-app-keys." "$OUT" && contains "<6>$TAG: added the policy rasputin-app-cert-tune from $PD/rasputin-app-cert-tune.hcl." "$OUT" && contains "<6>$TAG: added the cert role rasputin-app-cert-tune, bound to rasputin-app-cert-tune." "$OUT"')" "$OUT"
	_w1=$(grep -c '^write' "$LOG/bao")
	run apply
	ok "TC-1084-34 fresh store, the next run: unchanged changed=0 and no write" \
		"$(yes_if eval '[ "$RC" = 0 ] && [ "$(res outcome)" = unchanged ] && [ "$(res changed)" = 0 ] && [ "$(grep -c "^write" "$LOG/bao")" = "$_w1" ]')" "rc=$RC $(cat "$WORK/result") $(cat "$LOG/bao")"

	# A changed policy file is rewritten and counts as changed; only the
	# policy is written.
	printf 'path "rasputin-app-keys/decrypt/+" {\n  capabilities = ["update"]\n}\n' >> "$PD/rasputin-app-keys.hcl"
	: > "$LOG/bao"; run apply
	ok "TC-1084-34 a changed policy file: applied changed=1, the one write the policy's" \
		"$(yes_if eval '[ "$RC" = 0 ] && [ "$(res outcome)" = applied ] && [ "$(res changed)" = 1 ] && [ "$(grep "^write" "$LOG/bao")" = "write sys/policies/acl/rasputin-app-keys policy=@$PD/rasputin-app-keys.hcl" ]')" "rc=$RC $(cat "$WORK/result") $(cat "$LOG/bao")"
	ok "TC-1084-34 a changed policy file: the store now holds the new text, and the line says rewrote" \
		"$(yes_if eval 'cmp -s "$PD/rasputin-app-keys.hcl" "$STATE/policy-rasputin-app-keys" && contains "<6>$TAG: rewrote the policy rasputin-app-keys" "$OUT"')" "$OUT"

	# The policy file absent, empty or unreadable: refused before any call,
	# naming the file.
	for how in absent empty unreadable; do
		for phase in wait apply; do
			shipped_store "$NEW_ROLES"
			case $how in
				absent) rm -f "$PD/rasputin-app-keys.hcl" ;;
				empty) : > "$PD/rasputin-app-keys.hcl" ;;
				unreadable) chmod 000 "$PD/rasputin-app-keys.hcl" ;;
			esac
			run "$phase"
			ok "TC-1084-34 the policy file $how: $phase exits 1, failed, naming the file, with no call" \
				"$(yes_if eval '[ "$RC" = 1 ] && [ "$(res outcome)" = failed ] && contains "The policy file $PD/rasputin-app-keys.hcl" "$(res reason)" && [ "$(calls systemctl)$(calls journal)$(calls bao)" = 000 ]')" "rc=$RC $(res reason) $(cat "$LOG"/* 2>/dev/null)"
			chmod 600 "$PD/rasputin-app-keys.hcl" 2>/dev/null
		done
	done

	# On a store with the author role, an engine or policy refusal is
	# failed, naming the item (TC-1189-33: a role write's 403 is stale, in
	# stale_cases below).
	for refuse in sys/mounts/rasputin-app-keys sys/policies/acl/rasputin-app-keys; do
		shipped_store "$NEW_ROLES"; FAKE_REFUSE=$refuse; run pre; run apply
		ok "TC-1084-34 TC-1189-33 a refused write to $refuse: apply exits 1, failed, naming the write and its 403" \
			"$(yes_if eval '[ "$RC" = 1 ] && [ "$(res outcome)" = failed ] && contains "refused rasputin-author'"'"'s write to $refuse (HTTP 403)" "$(res reason)"')" "rc=$RC $(res reason)"
		run record INVOCATION_ID=$INV
		ok "TC-1084-34 TC-1189-33 a refused write to $refuse: the record is failed and the line <3>, naming it" \
			"$(yes_if eval '[ "$(rec outcome)" = failed ] && contains "<3>$TAG: outcome=failed changed=0 reason=" "$OUT" && contains "$refuse" "$OUT"')" "$OUT"
	done
	shipped_store "$NEW_ROLES"; FAKE_AUTHOR_LOGIN=refuse; run pre; run apply
	ok "TC-1084-34 the author's login refused: failed, naming the login as rasputin-author and its 403, and no rasputin-app-* call" \
		"$(yes_if eval '[ "$RC" = 1 ] && [ "$(res outcome)" = failed ] && contains "refused the login as rasputin-author (HTTP 403)" "$(res reason)" && [ "$(app_calls)" = 0 ]')" "rc=$RC $(res reason) $(cat "$LOG/bao")"
	run record INVOCATION_ID=$INV
	ok "TC-1084-34 the author's login refused: a <3> line naming it" \
		"$(yes_if contains "<3>$TAG: outcome=failed changed=0 reason=\"The secrets store refused the login as rasputin-author" "$OUT")" "$OUT"
	shipped_store "$NEW_ROLES"; FAKE_LIST=error; run pre; run apply
	ok "TC-1084-34 the role list fails: failed, naming the list, with no author login and no rasputin-app-* call" \
		"$(yes_if eval '[ "$RC" = 1 ] && [ "$(res outcome)" = failed ] && contains "did not list its cert roles" "$(res reason)" && [ "$(author_logins)" = 0 ] && [ "$(app_calls)" = 0 ]')" "rc=$RC $(res reason) $(cat "$LOG/bao")"
	run record INVOCATION_ID=$INV
	ok "TC-1084-34 the role list fails: a <3> line" "$(yes_if contains "<3>$TAG: outcome=failed changed=0 reason=\"The secrets store did not list its cert roles" "$OUT")" "$OUT"
	shipped_store "$NEW_ROLES"; FAKE_POLICY_READ=error; run apply
	ok "TC-1084-34 the policy read errors: failed, naming the policy, with no policy write" \
		"$(yes_if eval '[ "$RC" = 1 ] && [ "$(res outcome)" = failed ] && contains "whether the policy rasputin-app-keys exists (HTTP 500)" "$(res reason)" && ! grep -q "^write sys/policies" "$LOG/bao"')" "rc=$RC $(res reason)"

	# Grammar the author's items refuse, before any call.
	parse_rows TC-1084-34 <<EOF_APP
an engine type other than transit|engine\trasputin-app-x\tkv-v2\n|asks for an engine of type kv-v2
an engine with no type|engine\trasputin-app-x\n|Line 1 of
an engine outside rasputin-app-*|engine\trasputin-rel-x\ttransit\n|outside rasputin-app-
a policy in rasputin-rel-*|policy\trasputin-rel-x\n|outside rasputin-app-
a policy outside both namespaces|policy\trasputin-api\n|outside rasputin-app-
a policy with a second field|policy\trasputin-app-keys\textra\n|Line 1 of
a rasputin-app-* role binding rasputin-bindable|role\trasputin-app-x\trasputin-bindable\n|to a policy outside rasputin-app-*
a rasputin-app-* role binding rasputin-api|role\trasputin-app-x\trasputin-api\n|to a policy outside rasputin-app-*
a rasputin-app-* role binding rasputin-author|role\trasputin-app-x\trasputin-author\n|to a policy outside rasputin-app-*
a rasputin-rel-* role binding a rasputin-app-* policy|role\trasputin-rel-x\trasputin-app-keys\n|other than rasputin-bindable
an engine named the bare prefix|engine\trasputin-app-\ttransit\n|outside rasputin-app-
an unknown kind|secret\trasputin-app-x\n|unknown kind
a duplicate engine|engine\trasputin-app-x\ttransit\nengine\trasputin-app-x\ttransit\n|repeats
EOF_APP
}

# --- TC-1189-33: an author role write answered 403 is stale ------------------
# (geekdojo/geekdojo-brain#1189, F-1189-28). The store's stored author text
# refused a role this release lists: the run records applied or unchanged, by
# what it changed, with author=stale and the stale reason at <6>, writes no
# later role, and the record phase passes stale through.
stale_reason() { printf "This secrets store's author identity predates this release's policy form, so it refused the role %s; the api rolls the store forward when the store holds no app keys." "$1"; }
stale_cases() {
	# applied: a fresh store, the first role refused.
	shipped_store "$NEW_ROLES"; FAKE_REFUSE=auth/cert/certs/rasputin-app-keys; run pre; run apply
	_l="TC-1189-33 a fresh store whose author refuses the role rasputin-app-keys (HTTP 403)"
	ok "$_l: apply exits 0, applied changed=3 (the engine and the two policies), author=stale" \
		"$(yes_if eval '[ "$RC" = 0 ] && [ "$(res outcome)" = applied ] && [ "$(res changed)" = 3 ] && [ "$(res author)" = stale ]')" "rc=$RC $(cat "$WORK/result" 2>&1) $(cat "$W/stderr")"
	ok "$_l: the reason is the stale sentence naming the role" \
		"$(yes_if [ "$(res reason)" = "$(stale_reason rasputin-app-keys)" ])" "$(res reason)"
	ok "$_l: the engine and both policy writes came before the refused role write, and no later role write was tried" \
		"$(yes_if [ "$(grep '^write' "$LOG/bao" | cut -d' ' -f2)" = "sys/mounts/rasputin-app-keys
sys/policies/acl/rasputin-app-keys
sys/policies/acl/rasputin-app-cert-tune
auth/cert/certs/rasputin-app-keys" ])" "$(grep '^write' "$LOG/bao")"
	run record INVOCATION_ID=$INV
	_ra_want=stale
	record_author "$_l" stale
	ok "$_l: the record says applied, and the line is <6> with the stale sentence" \
		"$(yes_if eval '[ "$(rec outcome)" = applied ] && [ "$OUT" = "<6>$TAG: outcome=applied changed=3 reason=\"$(stale_reason rasputin-app-keys)\"" ]')" "$OUT"
	# unchanged: a 2026.11.3-shaped store, everything in place but the
	# cert-tune role, which its author refuses.
	shipped_store "$NEW_ROLES
rasputin-app-keys"
	: > "$STATE/mount-rasputin-app-keys"
	cp "$PD/rasputin-app-keys.hcl" "$STATE/policy-rasputin-app-keys"
	cp "$PD/rasputin-app-cert-tune.hcl" "$STATE/policy-rasputin-app-cert-tune"
	FAKE_REFUSE=auth/cert/certs/rasputin-app-cert-tune; run pre; run apply
	_l="TC-1189-33 a store with nothing to add but the role rasputin-app-cert-tune, which its author refuses (HTTP 403)"
	ok "$_l: apply exits 0, unchanged changed=0, author=stale, the reason naming the role" \
		"$(yes_if eval '[ "$RC" = 0 ] && [ "$(res outcome)" = unchanged ] && [ "$(res changed)" = 0 ] && [ "$(res author)" = stale ] && [ "$(res reason)" = "$(stale_reason rasputin-app-cert-tune)" ]')" "rc=$RC $(cat "$WORK/result" 2>&1)"
	run record INVOCATION_ID=$INV
	record_author "$_l" stale
	ok "$_l: the line is <6> unchanged with the stale sentence" \
		"$(yes_if [ "$OUT" = "<6>$TAG: outcome=unchanged changed=0 reason=\"$(stale_reason rasputin-app-cert-tune)\"" ])" "$OUT"
	# Still failed: a role write answered 500 or nothing, and a provisioner
	# rel-role write answered 403; each names the item and its code at <3>.
	for c in "500:auth/cert/certs/rasputin-app-keys:HTTP 500:rasputin-author's write" \
		"none:auth/cert/certs/rasputin-app-keys:no answer:rasputin-author's write" \
		"403:auth/cert/certs/rasputin-rel-x:HTTP 403:the provisioner's write"; do
		_sc_code=${c%%:*}; _sc_rest=${c#*:}; _sc_path=${_sc_rest%%:*}; _sc_rest=${_sc_rest#*:}; _sc_want=${_sc_rest%%:*}; _sc_who=${_sc_rest#*:}
		shipped_store "$NEW_ROLES"
		[ "$_sc_path" = auth/cert/certs/rasputin-rel-x ] && printf 'role\trasputin-rel-x\trasputin-bindable\n' > "$CONFIG"
		FAKE_REFUSE=$_sc_path FAKE_REFUSE_CODE=$_sc_code; run pre; run apply
		_l="TC-1189-33 $_sc_who to $_sc_path answered $_sc_want"
		ok "$_l: apply exits 1, failed, naming the write and its code" \
			"$(yes_if eval '[ "$RC" = 1 ] && [ "$(res outcome)" = failed ] && contains "$_sc_who to $_sc_path ($_sc_want)" "$(res reason)"')" "rc=$RC $(res reason)"
		run record INVOCATION_ID=$INV
		_ra_want=-
		record_author "$_l" -
		ok "$_l: the record is failed and the line <3>, naming the write and its code" \
			"$(yes_if eval '[ "$(rec outcome)" = failed ] && contains "<3>$TAG: outcome=failed changed=0 reason=" "$OUT" && contains "$_sc_path ($_sc_want)" "$OUT"')" "$OUT"
	done
	# No store-init record is read: the stale reading comes from the 403
	# alone, the same on a store initialised by this boot or an earlier one.
	ok "TC-1189-33 the provisioner reads no store-init record" \
		"$(yes_if eval '! grep -q "rasputin-store-init" "$SCRIPT"')" "$(grep -n 'rasputin-store-init' "$SCRIPT")"
	ok "TC-1189-33 the STABLE CONTRACT lists author=<present|absent|stale|->, and the record phase's comment names three values" \
		"$(yes_if eval 'grep -qF "#     author=<present|absent|stale|->" "$SCRIPT" && grep -qF "# Only the three values apply can write; anything else is -." "$SCRIPT"')"
}

# --- TC-805-22: pre, record and stopped; the record contract ---------------------
record_cases() {
	setup; rm -rf "$WORK"; run pre
	ok "TC-805-22 pre makes the record directory 0700 and writes pending" \
		"$(yes_if eval '[ "$RC" = 0 ] && [ "$(perms "$RUN")" = drwx------ ] && [ -e "$RUN/pending" ]')" "rc=$RC $(perms "$RUN")"
	ok "TC-805-22 pre creates no work directory" "$(yes_if [ ! -e "$WORK" ])"
	setup; printf 'outcome=failed\nchanged=0\nreason=Stale.\n' > "$WORK/result"; run pre
	ok "TC-805-22 pre removes a stale result" "$(yes_if [ ! -e "$WORK/result" ])"

	# record, applied: the four lines, 0600, temp file gone, pending removed.
	setup; run pre
	printf 'outcome=applied\nchanged=2\nreason=The provisioner added this release'"'"'s missing mounts and roles to the secrets store.\n' > "$WORK/result"
	run record INVOCATION_ID=feedfacefeedfacefeedfacefeedface
	ok "TC-805-22 record exits 0" "$(yes_if [ "$RC" = 0 ])" "rc=$RC"
	ok "TC-805-22 record is 0600" "$(yes_if [ "$(perms "$RUN/outcome")" = -rw------- ])" "$(perms "$RUN/outcome")"
	ok "TC-805-22 TC-1132-11 record holds exactly outcome, boot_id, run_id, reason and author, in order" \
		"$(yes_if [ "$(cut -d= -f1 "$RUN/outcome" | tr '\n' ' ')" = "outcome boot_id run_id reason author " ])" "$(cat "$RUN/outcome")"
	ok "TC-805-22 record: outcome=applied, this boot, run_id is the INVOCATION_ID given" \
		"$(yes_if eval '[ "$(rec outcome)" = applied ] && [ "$(rec boot_id)" = "$BOOT_ID" ] && [ "$(rec run_id)" = feedfacefeedfacefeedfacefeedface ]')" "$(cat "$RUN/outcome")"
	ok "TC-805-22 record: no temp file, no pending" "$(yes_if eval '[ ! -e "$RUN/.outcome.new" ] && [ ! -e "$RUN/pending" ]')" "$(ls -A "$RUN")"
	_want="<6>$TAG: outcome=applied changed=2 reason=\"The provisioner added this release's missing mounts and roles to the secrets store.\""
	ok "TC-805-22 record: one <6> line on stdout and the same on the console" \
		"$(yes_if eval '[ "$OUT" = "$_want" ] && [ "$(cat "$W/kmsg")" = "$_want" ]')" "stdout: $OUT console: $(cat "$W/kmsg")"
	setup; run pre; printf 'outcome=unchanged\nchanged=0\nreason=Nothing.\n' > "$WORK/result"; run record INVOCATION_ID=$INV
	ok "TC-805-22 record, unchanged: a <6> line" "$(yes_if [ "$OUT" = "<6>$TAG: outcome=unchanged changed=0 reason=\"Nothing.\"" ])" "$OUT"
	setup; run pre; rm -f "$WORK/result"; run record INVOCATION_ID=$INV
	ok "TC-805-22 record with no result: failed, a <3> line" \
		"$(yes_if eval '[ "$(rec outcome)" = failed ] && contains "<3>$TAG: outcome=failed changed=0" "$OUT"')" "$OUT"

	# stopped after a failed wait.
	setup; journal_says '2026-10-12T00:00:01Z [WARN]  failed to unseal core: error="fetching stored unseal keys failed: x"'
	run pre; run wait; run stopped SERVICE_RESULT=exit-code EXIT_STATUS=1 INVOCATION_ID=$INV
	ok "TC-805-22 stopped after a failed wait: failed, naming the service result, the status and the wait's reason" \
		"$(yes_if eval '[ "$(rec outcome)" = failed ] && contains "(it logged: fetching stored unseal keys failed: x)" "$(rec reason)" && contains "(service result exit-code, exit status 1)" "$(rec reason)"')" "$(rec reason)"
	ok "TC-805-22 stopped after a failed wait: a <3> line, pending removed" \
		"$(yes_if eval 'contains "<3>$TAG: outcome=failed" "$OUT" && [ ! -e "$RUN/pending" ]')" "$OUT"
	# stopped with pending and no result: the store stopped mid-run.
	setup; run pre; run stopped SERVICE_RESULT=success EXIT_STATUS=TERM INVOCATION_ID=$INV
	ok "TC-805-22 stopped with pending: failed, naming the service result and the status" \
		"$(yes_if eval '[ "$(rec outcome)" = failed ] && contains "(service result success, exit status TERM)" "$(rec reason)" && contains "stopped" "$(rec reason)"')" "$(rec reason)"
	# stopped, 243, no pending and no record directory: the absent certificate.
	setup; run stopped SERVICE_RESULT=exit-code EXIT_STATUS=243 INVOCATION_ID=$INV
	ok "TC-805-22 stopped on 243 with no record directory: creates it and records failed" \
		"$(yes_if eval '[ "$(perms "$RUN")" = drwx------ ] && [ "$(rec outcome)" = failed ]')" "$(perms "$RUN") $(cat "$RUN/outcome" 2>&1)"
	ok "TC-805-22 stopped on 243: the reason says the provisioner's certificate could not be loaded" \
		"$(yes_if contains "The provisioner's certificate could not be loaded (service result exit-code, exit status 243)" "$(rec reason)")" "$(rec reason)"
	# What systemd 258.7 really passes when the spawn fails at CREDENTIALS for a
	# control process: no EXIT_STATUS, no pending (pre never ran), and the last
	# run's result still in the work directory. The stale reason is not used.
	setup; printf 'outcome=unchanged\nchanged=0\nreason=Stale from the last run.\n' > "$WORK/result"
	run stopped SERVICE_RESULT=exit-code INVOCATION_ID=$INV
	ok "TC-805-22 stopped with no pending and no EXIT_STATUS: failed, the certificate could not be loaded, the stale result unused" \
		"$(yes_if eval '[ "$(rec outcome)" = failed ] && contains "certificate could not be loaded (service result exit-code, exit status unknown)" "$(rec reason)" && ! contains Stale "$(rec reason)"')" "$(rec reason)"
	# stopped, success, no pending: a normal stop of an exited run.
	setup; run stopped SERVICE_RESULT=success EXIT_STATUS=0
	ok "TC-805-22 stopped on success with no pending writes nothing" \
		"$(yes_if eval '[ "$RC" = 0 ] && [ -z "$OUT" ] && [ ! -s "$W/kmsg" ] && [ ! -e "$RUN/outcome" ]')" "$OUT"
	# stopped clears a fifo directory a killed wait left behind.
	setup; mkdir -p "$WORK/.wait.abc123"; run stopped SERVICE_RESULT=success EXIT_STATUS=0
	ok "TC-805-22 stopped removes a killed wait's fifo directory" "$(yes_if [ ! -e "$WORK/.wait.abc123" ])"
	# A record that cannot be written: a <3> sentence, the outcome line still out.
	# The record directory's path is a plain file, so nothing can be made in it.
	setup; : > "$RUN"; printf 'outcome=unchanged\nchanged=0\nreason=Nothing.\n' > "$WORK/result"
	run record INVOCATION_ID=$INV
	ok "TC-805-22 a failed record write: a <3> line naming the record" "$(yes_if contains "<3>$TAG: The outcome record $RUN/outcome could not be written" "$OUT")" "$OUT"
	ok "TC-805-22 a failed record write: the outcome line still goes out" "$(yes_if contains "<6>$TAG: outcome=unchanged changed=0" "$OUT")" "$OUT"
	setup; run nonsense
	ok "TC-805-22 an unknown phase exits 2 with a <3> line" "$(yes_if eval '[ "$RC" = 2 ] && contains "<3>$TAG:" "$OUT"')" "rc=$RC $OUT"
}

# --- TC-1132-11: the record's author line (geekdojo/geekdojo-brain#1132) ------
# record_author LABEL WANT — the record is exactly five lines, the fifth
# author=WANT, and the console line carries no author (its format is
# unchanged).
record_author() {
	ok "$1: the record is exactly five lines: outcome, boot_id, run_id, reason, author=$2" \
		"$(yes_if eval '[ "$(cut -d= -f1 "$RUN/outcome" | tr "\n" " ")" = "outcome boot_id run_id reason author " ] && [ "$(sed -n 5p "$RUN/outcome")" = "author=$_ra_want" ]')" \
		"$(cat "$RUN/outcome" 2>&1 | tr '\n' '|')"
	ok "$1: the line keeps its format: outcome, changed and reason, no author" \
		"$(yes_if eval 'printf "%s\n" "$OUT" | grep -qE "^<[36]>$TAG: outcome=[a-z]+ changed=[0-9]+ reason=\".*\"\$" && ! contains author= "$OUT"')" "$OUT"
}
author_cases() {
	for c in "a:the role list holds rasputin-author:present" "b:the role list lacks rasputin-author:absent" \
		"c:the provisioner's login is refused:-" "d:the role list is refused:-"; do
		_id=${c%%:*}; _rest=${c#*:}; _what=${_rest%:*}; _ra_want=${_rest##*:}
		case "$_id" in
			a) shipped_store "$NEW_ROLES" ;;
			b|d) shipped_store "$OLD_ROLES" ;;
			c) shipped_store "$NEW_ROLES"; FAKE_LOGIN=refuse ;;
		esac
		[ "$_id" = d ] && FAKE_LIST=error
		run pre; run apply; run record INVOCATION_ID=$INV
		record_author "TC-1132-11 ($_id) $_what" "$_ra_want"
	done
	# (e) the stopped phase, after a run that got as far as the list.
	_ra_want=-
	shipped_store "$NEW_ROLES"; run pre; FAKE_LIST=error; run apply; run stopped SERVICE_RESULT=exit-code EXIT_STATUS=1 INVOCATION_ID=$INV
	record_author "TC-1132-11 (e) the stopped phase" -
	# A result that says present from an earlier apply is not carried by stopped.
	shipped_store "$NEW_ROLES"; run pre; run apply; run stopped SERVICE_RESULT=success EXIT_STATUS=TERM INVOCATION_ID=$INV
	record_author "TC-1132-11 (e) the stopped phase after a completed apply" -
	# (f) a run that left no result.
	setup; run pre; rm -f "$WORK/result"; run record INVOCATION_ID=$INV
	record_author "TC-1132-11 (f) no result" -
	# A result whose author is not one of the two values apply writes.
	setup; run pre; printf 'outcome=unchanged\nchanged=0\nreason=Nothing.\nauthor=yes\n' > "$WORK/result"; run record INVOCATION_ID=$INV
	record_author "TC-1132-11 a result with author=yes" -
}

echo "store-provision tests, shells:$TEST_SHELLS"
: > "$TMP/all-outputs"
for SH in $TEST_SHELLS; do
	parse_cases
	wait_cases
	apply_cases
	authored_cases
	record_cases
	author_cases
	stale_cases
done

# --- TC-805-23: no token anywhere ----------------------------------------------
SH=harness
ok "TC-805-23 the outputs searched are not empty" "$(yes_if test -s "$TMP/all-outputs")"
ok "TC-805-23 the login's token appears in no stdout, stderr, result, record, console line or recorded argv" \
	"$(yes_if eval '! grep -qF "$TOKEN" "$TMP/all-outputs"')" "$(grep -F "$TOKEN" "$TMP/all-outputs" | head -3)"
ok "TC-1084-34 the author's token appears in no stdout, stderr, result, record, console line or recorded argv" \
	"$(yes_if eval '! grep -qF "$AUTHOR_TOKEN" "$TMP/all-outputs"')" "$(grep -F "$AUTHOR_TOKEN" "$TMP/all-outputs" | head -3)"
ok "TC-1084-34 the author's token was issued in the runs searched (positive control: the fake logged token=author calls)" \
	"$(yes_if grep -q ' token=author$' "$TMP/all-outputs")"
ok "TC-805-23 the script has no set -x" "$(yes_if eval '! grep -qE "^[[:space:]]*set[[:space:]]+-[a-z]*x" "$SCRIPT"')"
case "$TEST_SHELLS" in
	*busybox_sh*) ok "the busybox rows ran" 0 ;;
	*) [ "${REQUIRE_BUSYBOX:-0}" = 1 ] && ok "the busybox rows ran" 1 ;;
esac
echo "store-provision tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
