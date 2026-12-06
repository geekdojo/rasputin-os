#!/bin/sh
#
# identity-copy.sh — TEST HARNESS: an identity pre-update copy in #1008's
# layout, standing in for the api's copy_identity where a test has no api to
# take one (geekdojo/geekdojo-brain#1009). Sourced, never run. Used by
# test/identity-rollback-test.sh on scratch trees, by
# test/identity-unit-functional.sh in its container and by test/update-smoke.sh
# on the guest over SSH, each labelling the call TEST HARNESS. The producer's
# own bytes are test/fixtures/identity-copy-pax.tar.
#
#   identity_copy_make DATA MARKER OUT
#       Writes OUT, a tar of identity/data (DATA's directory and everything
#       below it) and then, when MARKER is not empty, identity/keycloak-version
#       holding MARKER with no newline: the member names and order of
#       #1008's copy. identity/data is a symbolic link to DATA in a staging
#       directory beside OUT, archived with tar -h, so the data is never
#       copied twice. OUT is written to OUT.partial and renamed, at 0600.
#       Returns 1, with OUT.partial and the staging directory removed, on any
#       failure.

identity_copy_make() {
	_ic_stage="$3.stage"
	rm -rf "$_ic_stage" "$3.partial" || return 1
	if ! (umask 077 && mkdir -p "$_ic_stage/identity" \
		&& ln -s "$1" "$_ic_stage/identity/data" \
		&& if [ -n "$2" ]; then
			printf '%s' "$2" >"$_ic_stage/identity/keycloak-version" \
				&& tar -h -cf "$3.partial" -C "$_ic_stage" identity/data identity/keycloak-version
		else
			tar -h -cf "$3.partial" -C "$_ic_stage" identity/data
		fi \
		&& chmod 0600 "$3.partial" && mv -f "$3.partial" "$3"); then
		rm -rf "$_ic_stage" "$3.partial"
		return 1
	fi
	rm -rf "$_ic_stage"
}
