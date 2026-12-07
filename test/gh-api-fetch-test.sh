#!/bin/sh
#
# Tests scripts/gh-api-fetch.sh, the retried `gh api` fetch cve-watch's
# OpenBao and identity steps use (geekdojo/geekdojo-brain#1013).
#
# A fake `gh` on PATH fails a chosen number of times, writing part of a
# response each time the way a cancelled HTTP/2 stream leaves one, then
# succeeds. Checks: a retry recovers and keeps only the good response; the
# paginated form merges pages; when every attempt fails nothing is saved and no
# temporary file is left; the arguments reach gh unchanged; usage errors; and
# that the workflow's four upstream `gh api` calls go through the script.
#
# Run:  sh test/gh-api-fetch-test.sh     (TEST_SHELLS="sh dash" to vary the shell)
set -u

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
SCRIPT="$ROOT/scripts/gh-api-fetch.sh"
WF="$ROOT/.github/workflows/cve-watch.yml"
command -v jq >/dev/null 2>&1 || { echo "FAIL — jq is not installed"; exit 1; }

fails=0
ok()  { echo "ok   — $1"; }
bad() { echo "FAIL — $1"; fails=$((fails + 1)); }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
cat >"$TMP/bin/gh" <<'EOF'
#!/bin/sh
# Fake gh: fails FAKE_FAILS times (counted in FAKE_COUNT), then prints FAKE_BODY.
printf '%s\n' "$*" >>"$FAKE_ARGS"
n=$(cat "$FAKE_COUNT" 2>/dev/null || echo 0)
n=$((n + 1))
echo "$n" >"$FAKE_COUNT"
if [ "$n" -le "$FAKE_FAILS" ]; then
	printf '[{"partial":'
	echo "stream error: stream ID 1; CANCEL; received from peer" >&2
	exit 1
fi
printf '%s' "$FAKE_BODY"
EOF
chmod +x "$TMP/bin/gh"

# run SHELL FAILS BODY ARGS... — runs the script with a fresh fake; sets rc.
run() {
	sh_=$1 fails_=$2 body_=$3
	shift 3
	rm -rf "$TMP/out" && mkdir "$TMP/out"
	: >"$TMP/args"
	rm -f "$TMP/count"
	PATH="$TMP/bin:$PATH" FAKE_FAILS=$fails_ FAKE_BODY=$body_ FAKE_COUNT="$TMP/count" \
		FAKE_ARGS="$TMP/args" GH_FETCH_DELAY=0 "$sh_" "$SCRIPT" "$@" 2>"$TMP/err"
	rc=$?
}
calls() { cat "$TMP/count" 2>/dev/null || echo 0; }
leftovers() { find "$TMP/out" -name '.gh-api-fetch.*' | wc -l | tr -d ' '; }

for sh in ${TEST_SHELLS:-sh}; do
	command -v "$sh" >/dev/null 2>&1 || { bad "$sh: not installed"; continue; }

	run "$sh" 0 '{"a":1}' "$TMP/out/r.json" 'repos/o/r/releases?per_page=100'
	[ "$rc" -eq 0 ] && [ "$(cat "$TMP/out/r.json")" = '{"a":1}' ] && [ "$(calls)" = 1 ] \
		&& ok "$sh: first attempt succeeds and is saved as returned" \
		|| bad "$sh: first attempt (rc=$rc, calls=$(calls))"
	[ "$(cat "$TMP/args")" = 'api repos/o/r/releases?per_page=100' ] \
		&& ok "$sh: arguments reach gh unchanged" || bad "$sh: gh saw: $(cat "$TMP/args")"

	run "$sh" 2 '{"a":2}' "$TMP/out/r.json" x
	[ "$rc" -eq 0 ] && [ "$(cat "$TMP/out/r.json")" = '{"a":2}' ] && [ "$(calls)" = 3 ] \
		&& [ "$(leftovers)" = 0 ] \
		&& ok "$sh: two cancelled streams then success keeps only the good response" \
		|| bad "$sh: retry recovery (rc=$rc, calls=$(calls), file=$(cat "$TMP/out/r.json" 2>/dev/null))"
	grep -q 'attempt 1 of 3' "$TMP/err" && grep -q 'attempt 2 of 3' "$TMP/err" \
		&& ok "$sh: each retry is logged" || bad "$sh: retry log: $(cat "$TMP/err")"

	run "$sh" 3 '{"a":3}' "$TMP/out/r.json" x
	[ "$rc" -eq 1 ] && [ ! -e "$TMP/out/r.json" ] && [ "$(calls)" = 3 ] && [ "$(leftovers)" = 0 ] \
		&& grep -q '^::error::gh api x failed 3 times' "$TMP/err" \
		&& ok "$sh: three failures exit 1, save nothing and leave no temporary file" \
		|| bad "$sh: exhausted (rc=$rc, calls=$(calls), leftovers=$(leftovers))"

	rm -f "$TMP/count"; : >"$TMP/args"
	echo stale >"$TMP/stale.json"
	PATH="$TMP/bin:$PATH" FAKE_FAILS=9 FAKE_BODY=x FAKE_COUNT="$TMP/count" FAKE_ARGS="$TMP/args" \
		GH_FETCH_DELAY=0 "$sh" "$SCRIPT" "$TMP/stale.json" x 2>/dev/null
	[ ! -e "$TMP/stale.json" ] && ok "$sh: a failed fetch removes an earlier file at <out>" \
		|| bad "$sh: stale <out> survived a failed fetch"

	run "$sh" 1 '[{"id":1}][{"id":2}]' "$TMP/out/a.json" --slurp-not-a-flag
	[ "$rc" -eq 0 ] && [ "$(cat "$TMP/out/a.json")" = '[{"id":1}][{"id":2}]' ] \
		&& ok "$sh: without --slurp the body is saved unmerged" || bad "$sh: unmerged body (rc=$rc)"

	run "$sh" 1 '[{"id":1}]
[{"id":2}]' --slurp "$TMP/out/a.json" --paginate 'repos/o/r/security-advisories?per_page=100'
	[ "$rc" -eq 0 ] && [ "$(jq -c . "$TMP/out/a.json")" = '[{"id":1},{"id":2}]' ] && [ "$(leftovers)" = 0 ] \
		&& ok "$sh: --slurp merges the pages after a retry" || bad "$sh: slurp (rc=$rc)"
	tail -n 1 "$TMP/args" | grep -qx -- 'api --paginate repos/o/r/security-advisories?per_page=100' \
		&& ok "$sh: --slurp is not passed to gh" || bad "$sh: gh saw: $(tail -n 1 "$TMP/args")"

	run "$sh" 0 '[] not json' --slurp "$TMP/out/a.json" x
	[ "$rc" -eq 1 ] && [ ! -e "$TMP/out/a.json" ] && [ "$(calls)" = 3 ] && [ "$(leftovers)" = 0 ] \
		&& ok "$sh: a response jq cannot merge counts as a failed attempt" \
		|| bad "$sh: bad JSON (rc=$rc, calls=$(calls))"

	run "$sh" 0 x "$TMP/out/a.json"
	[ "$rc" -eq 2 ] && [ "$(calls)" = 0 ] && ok "$sh: no gh arguments is a usage error" \
		|| bad "$sh: missing args (rc=$rc)"
	PATH="$TMP/bin:$PATH" GH_FETCH_ATTEMPTS=0 "$sh" "$SCRIPT" "$TMP/out/a.json" x 2>/dev/null
	[ $? -eq 2 ] && ok "$sh: GH_FETCH_ATTEMPTS=0 is refused" || bad "$sh: attempts=0 accepted"
	PATH="$TMP/bin:$PATH" GH_FETCH_DELAY=1s "$sh" "$SCRIPT" "$TMP/out/a.json" x 2>/dev/null
	[ $? -eq 2 ] && ok "$sh: a non-numeric GH_FETCH_DELAY is refused" || bad "$sh: delay=1s accepted"
done

# The workflow: every upstream gh api call goes through the script, and no
# bare call to openbao/openbao or keycloak/keycloak remains.
bare=$(grep -nE '^[[:space:]]*gh api .*repos/(openbao/openbao|keycloak/keycloak)/' "$WF")
[ -z "$bare" ] && ok "workflow: no bare gh api call to an upstream repo" || bad "workflow: bare call: $bare"
for want in \
	"sh scripts/gh-api-fetch.sh --slurp cve-out/openbao-advisories.json --paginate 'repos/openbao/openbao/security-advisories?per_page=100'" \
	"sh scripts/gh-api-fetch.sh cve-out/openbao-releases.json 'repos/openbao/openbao/releases?per_page=100'" \
	"sh scripts/gh-api-fetch.sh --slurp cve-out/keycloak-advisories.json --paginate 'repos/keycloak/keycloak/security-advisories?per_page=100'" \
	"sh scripts/gh-api-fetch.sh cve-out/keycloak-releases.json 'repos/keycloak/keycloak/releases?per_page=100'"; do
	grep -qF -- "$want" "$WF" && ok "workflow: ${want#sh scripts/gh-api-fetch.sh }" \
		|| bad "workflow: missing: $want"
done

[ "$fails" -eq 0 ] && { echo "all passed"; exit 0; }
echo "$fails failed"
exit 1
