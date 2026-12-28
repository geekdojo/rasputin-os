#!/bin/sh
#
# update-smoke.sh — boot a PUBLISHED Rasputin image under QEMU, `rauc install`
# the new signed bundle on it, boot the updated slot, assert it runs the new
# kernel with docker working, then roll back and assert the old slot still
# boots a kernel that matches its rootfs (geekdojo/geekdojo-brain#807).
#
#   usage: test/update-smoke.sh <amd64|arm64> <old.img> <new.raucb> <new.img> <new-version>
#
#   old.img      a published flash image (decompressed): the "device" being updated
#   new.raucb    the signed bundle this build will publish
#   new.img      this build's flash image — where the expected new kernel is read
#   new-version  this build's version (the boot marker the bundle must write)
#
# WHY. Both boot smokes boot a fresh image with its own kernel, so nothing
# tested the UPDATE path, and RAUC replaced only the rootfs: dev.276 changed
# the Pi kernel config, OTA'd nodes kept the old kernel, and docker died on
# every arm64 bench node ("Failed to create bridge docker0 via netlink:
# operation not supported"). This is that path, end to end, on the real old
# image with its real old RAUC and backend, and the real signed bundle.
#
# THE STEPS
#   0. Provision the old image on a disk of DISK_BYTES, the smallest a control
#      plane supports, as a flash onto a board's medium does: its first boot
#      runs firstboot, and rasputin-growpart grows the persistent partition into
#      the rest of the disk and reboots, which ends this boot's QEMU. The image
#      alone leaves that partition at 512 MiB, where no board runs, and where
#      the api refuses an update for want of free space before it installs.
#   1. Boot the old image (slot A), seeded as a controlplane with a throwaway
#      SSH key; wait for dropbear and for systemd to finish starting, and assert
#      that the persistent partition grew.
#   2. `rauc install` the bundle from a second disk; power off.
#   3. Boot what the device would boot next:
#        arm64  the harness plays the Pi firmware: it reads the selector FAT's
#               autoboot.txt and RAUC's trial marker, and loads kernel + cmdline
#               from the [tryboot] partition (the agent's `reboot "0 tryboot"`).
#        amd64  OVMF + the image's own GRUB + grubenv decide, as on the board.
#      Assert: the slot's boot marker is the new version, its kernel file is the
#      new build's kernel, the running kernel (uname) is the new build's, the
#      kernel-match verdict says MATCH, rauc.slot=B, the image version is the
#      new one, docker is active, docker0 exists, /sys/module/bridge exists.
#      The secrets-store binary (geekdojo/geekdojo-brain#798): `bao version`
#      reports the version package/openbao/openbao.mk pins, its LICENSE and
#      source notice are there and the notice names that version, the static
#      openbao user is 990:990, /usr/bin/bao is root:root 0755, and nothing
#      runs it before its leaf exists.
#      The seal key (geekdojo/geekdojo-brain#803): an OTA'd control plane never
#      runs firstboot again, so the every-boot oneshot is what creates its key.
#      rasputin-seal-key.service's Result is success and it is not in
#      `systemctl --failed`, the key is 32 bytes 0600 0:0, the fragment is
#      0600 0:0, and the outcome record says created when the base had no key
#      and untouched when it had one (see THE BASE'S STORE STATE below).
#      The store itself (geekdojo/geekdojo-brain#756, #804): openbao.service
#      is enabled and the api's store CA is there. The api mints the store's
#      server and client leaves and restarts it (#758), and its first start
#      on the empty data directory initialises it from init.json (#804), so
#      the harness mints no server leaf. test/lib/store-guest-checks.sh then
#      runs on the guest, twice, around an api-pulled second start
#      (TC-804-21): health, t=0 n=0, lookup-self with the api's own leaf is
#      exactly [rasputin-api], a write and read under
#      rasputin-secrets/data/apps/, a harness rasputin-seal-rotate leaf logs
#      in to exactly [rasputin-seal-rotate], the api token is refused policy
#      writes, sys/mounts, identity/entity and token creation, the api's
#      client leaf.key is 0600 0:0, audit.log HMACs and does not hold the
#      written value, and, when the base had no store data, the outcome
#      record says initialised (with store data: no record and no line); the
#      store's provisioner (#805, TC-805-36) recorded unchanged, its record
#      0600 0:0 and exactly the four contract lines, with an unchanged line
#      and no failed line this boot; the second start changes none of it.
#      From a base with no store data, the store initialises from this
#      image's init.json, which makes the author (#1084), so the provisioner's
#      first run adds the app-key engine, policy and role and records applied,
#      and the second start's unchanged; a base's store has no author and
#      records unchanged both times. The provisioner's record carries a fifth
#      line, author, which is present in every case boot 2 checks
#      (geekdojo/geekdojo-brain#1132).
#      When this image's provision.tsv has an item, or a policy text, the
#      base's has not (PROV_DELTA=yes, see THE BASE'S STORE STATE), the
#      provisioner adds it to the base's store on the first start and records
#      applied, and the second start's unchanged
#      (geekdojo/geekdojo-brain#1173: rasputin-app-cert-tune). The line test
#      is stricter than the provisioner, which matches a role by name and a
#      policy by its text without trailing newlines: a changed role binding,
#      whitespace or a trailing newline counts as new here and fails the run
#      red, never green.
#      A store's roll-forward (geekdojo/geekdojo-brain#1132, TC-1132-26):
#      when the base's store has data and the base's init.json has no
#      rasputin-author role (MIGRATE_WANT=yes, see THE BASE'S STORE STATE),
#      the api rolls the store forward on boot 2. Before any store check the
#      harness waits for the fact of that job's commit,
#      /var/lib/rasputin/store-migrate/commit, and stops waiting on the fact
#      that it will not come, a migrate record of restored, failed or
#      superseded. The first start then shows the migrate record moved this
#      boot, the store-init record initialised this boot with one line, and
#      the provisioner applied with author=present; the api-pulled second
#      start shows the migrate record finished, no commit and no aside.tar,
#      the provisioner unchanged, and one self-init line this boot. Without a
#      migration there is no migrate record.
#      A store with a stale author (geekdojo/geekdojo-brain#1189): when the
#      base's store has data and an author, the base's author policy text
#      differs from this image's, and this image's provision.tsv lists an
#      app role the base's lacks (STALE_WANT=yes, see THE BASE'S STORE
#      STATE), the stored author refuses that role, the provisioner records
#      author=stale, and the api rolls the store forward as above
#      (MIGRATE_WANT=yes). Both checks then also show exactly one
#      applied-or-unchanged provisioner line with the stale reason this boot,
#      and, before the second start, this boot's first terminal tune event in
#      the api's journal is secretstore.cert_alias_tuned, logged after
#      secretstore.migrate_committed.
#      Then the token scan of every file under
#      /var/lib/rasputin (but the container image stores) and every boot's
#      journal (TC-804-22). The store runs as uid 990, its only socket is
#      127.0.0.1:8200, `bao status` is refused in the TLS handshake, as the
#      store's own journal records, with no certificate, with a
#      controlplane-CA leaf and with the server leaf, no OOM kill, and the
#      at-rest audit passes with the store running. With the role marker
#      moved aside it is skipped again, naming the role condition, and with
#      the marker back it is active. The harness's CA keys and test leaves
#      live only in $WORK/store-pki, which the EXIT trap removes, and the
#      consoles are searched for them before it does.
#      Boot 2 is where these live because it is the only boot of THIS
#      build's rootfs with a shell into the guest, on both arches, and it is an
#      OTA'd node: its persistent shadow was seeded by the old image and has no
#      openbao row, which is exactly the path `id openbao` must work on.
#      The operator and the move (geekdojo/geekdojo-brain#967, #1012). Boot
#      1 reads which sign-in the base runs from its GET /api/auth/status, a
#      fact and never its version: `hasUsers` is an old base, `firstRun` an
#      identity base, and anything else ends the run.
#      From an old base: in boot 1 the harness registers smoke-operator
#      through the old console's passkey ceremony (test/lib/signin.py
#      legacy-register, over the api's HTTPS with the base's controlplane CA
#      as the trust anchor). On both arches, a host-side poller starts before
#      boot 2's QEMU and records every GET /api/auth/status until just before
#      boot 2's power-off (test/lib/smoke-signin.sh ss_status_record, issue
#      TC-01): the run fails on any firstRun:true, on no 200 saying
#      firstRun:false, or on no unanswered read before the first 200. On
#      amd64, after the realm wait and before the store leg, in order, the
#      first failure stopping the rest: sign-in ready (ready:true); the door
#      showing its registration form (converge has run, which the move waits
#      for); the move Job's record in the api's journal, a move failure other
#      than not_ready ending the wait; the bridge (signin.py bridge, the old
#      passkey setting a generated first password and email); a
#      password-only sign-in through the console as administrator, saving
#      its recovery codes (the one pre-update operator is administrator from
#      import, geekdojo/geekdojo-brain#1167); a passkey through the launcher
#      at sso-updsmoke.local; both of those sessions still administrator
#      after it, and the api's journal with no grant job and no session
#      ended by a role change; a password and recovery code sign-in with
#      admin; and the password alone refused. The legacy sign-in is not
#      run on boot 2: the new api has no legacy routes. A refusal fails the
#      run, so publish does not run. The client's state, its needles (the
#      first password among them) and the CA live only in $WORK/operator,
#      which the EXIT trap removes, and the console logs (the run's
#      artifacts) are scanned for every needle at the end.
#      From an identity base (CF-3, geekdojo/geekdojo-brain#1152), on amd64:
#      in boot 1, after realm rasputin answers, the harness makes the
#      operator through the base's console (test/lib/smoke-signin.sh
#      ss_operator_make): the door showing its registration form,
#      create-account as administrator, its password and recovery codes
#      saved, and a passkey at sso-updsmoke.local. In boot 2, after the
#      realm wait and before the store leg, the operator signs in
#      (ss_operator_signin): sign-in ready (firstRun:false ready:true), the
#      door, a passkey sign-in as administrator at sso-updsmoke.local, and a
#      password and recovery code sign-in as administrator. A failed wait or
#      step at any of these points fails the run. TC-01's record of boot
#      2's GET /api/auth/status, above, runs too, and again across boot 3
#      (into $WORK/status-boot3.log, from before boot 3's QEMU until just
#      before its power-off), and each fails the run on any firstRun:true,
#      however brief. None of the old base's other steps
#      above run. On arm64 the identity service is masked (below), so
#      boot 1 prints one ::notice:: naming the base, the 2026-11-08 ruling
#      and IDT-16 on the bench (geekdojo/geekdojo-brain#1018), no operator
#      step runs, and every other assertion decides the leg.
#      UPDATE_SMOKE_FIXTURE=operator-gone (TEST-ONLY; CI never sets it, and it
#      prints a FIXTURE: line) moves the api's rasputin.db aside in boot 2
#      after the realm wait, to show the refusal path. The fresh database
#      answers firstRun:true, so TC-01's verdict fails on both arches; on
#      amd64 the move's first wait, sign-in ready (which needs firstRun:false),
#      runs out first, and the bridge and the steps after it do not run.
#      The identity service (geekdojo/geekdojo-brain#974), amd64 only: realm
#      rasputin's discovery document answers 200 over mutual TLS
#      (test/lib/identity-ready.sh), both identity units are active and not
#      failed, and the database's first-boot record says created. The identity
#      version gate (geekdojo/geekdojo-brain#1009) records current with boot
#      2's id, and its marker is this build's Keycloak pin. arm64 masks
#      both units on every boot's cmdline: identity never runs emulated.
#   4. Roll back without committing: arm64 powers off without mark-good, and the
#      next NORMAL boot falls back to the [all] partition (the one-shot rollback);
#      amd64 marks the booted slot bad, and GRUB falls back to A. Assert slot A
#      runs ITS kernel (the old image's), with docker, and on arm64 that slot
#      A's boot partition is byte-identical to before the update. From an old
#      base, on both arches (issue TC-03): the pre-update operator signs in
#      on the old slot (legacy-sign-in, /api/auth/me naming it),
#      /api/auth/status says hasUsers:true, and /api/restore/candidates
#      answers 409, so first run stays closed after the rollback. From an
#      identity base, on amd64 (CF-3): the api and realm waits hold on the
#      old slot, and the operator boot 1 made signs in again by passkey and
#      by password and recovery code, each as administrator; the client
#      answers whichever recovery code the page asks for. When the base ships
#      the identity version gate (#1009), boot 1 wrote the pre-update identity
#      copy after the api stopped (TEST HARNESS: the direct rauc install
#      bypasses the api's copy), and boot 3's gate record must be current,
#      restored or refused as the base's, the build's and the copy's versions
#      say; restored also leaves the set-aside copy 0600 0:0 and the base's
#      marker. The operator's
#      needles are scanned for whenever the client saved any.
#
# THE BASE'S STORE STATE. What boot 2's seal-key and store-init decide follows
# from what is on the persistent partition the base left: a base from before
# the store (2026.10.0) has no seal key and no store data, so boot 2 creates
# the key and initialises the store; a base that already ran them
# (2026.10.1-dev.303 on) has both, so boot 2 leaves the key untouched and its
# store start records nothing. So the harness reads those two facts in boot 1,
# after the install, with rasputin-api and openbao stopped so neither can
# change before the power-off, and expects what the scripts decide from them.
# A third fact says whether boot 2 rolls the store forward (#1132): the
# base's store has data and the base's own init.json, which initialised it,
# has no role-rasputin-author (MIGRATE_WANT). A fourth says whether the
# provisioner has anything to add: the base's provision.tsv items and the
# sha256 of the policy files they name, read in boot 1, against the same of
# this image, read in boot 2; any item of this image's the base lacks is
# PROV_DELTA=yes. A fifth, for a base whose store has data and an author
# (#1189), says whether the stored author refuses one of this image's roles:
# the sha256 of the base's rasputin-author.hcl, read in boot 1, against
# this image's, read in boot 2 before any wait, with an app role in this
# image's provision.tsv that the base's lacks (STALE_WANT=yes, which also
# makes MIGRATE_WANT=yes). Never from the base's version string.
#
# WHAT IT DOES NOT PROVE. `virt` is not a Pi: the EEPROM bootloader, config.txt
# kernel selection and the real tryboot flag are emulated by reading the same
# files the firmware reads, and only kernel_2712.img (Pi 5 / CM5) is booted;
# kernel8.img (Pi 4) is checked as bytes, not booted. Pi 4 / Pi 5 / CM4 stay a
# bench step (rasputin-fleet-test skill).
#
# Every assertion is collected and reported; the script exits 1 if any failed,
# so one run shows the whole picture (a red run lists every broken property, not
# the first). Every wait is a poll on a checkable fact with a hard try count,
# or, for the store's handshake-error lines, a journal follow that ends on the
# line, bounded by its SSH call's timeout.
set -u

ARCH="${1:?usage: update-smoke.sh <amd64|arm64> <old.img> <new.raucb> <new.img> <new-version>}"
OLD_IMG="${2:?old image}"
BUNDLE="${3:?new bundle}"
NEW_IMG="${4:?new image}"
NEW_VERSION="${5:?new version}"
WORK="${WORK:-/tmp/update-smoke}"
HERE="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
KID="$HERE/../scripts/kernel-id.sh"
. "$HERE/lib/qemu-common.sh"
. "$HERE/lib/mk-var.sh"
. "$HERE/lib/test-pki.sh"
. "$HERE/lib/listen-sockets.sh"
. "$HERE/lib/secret-scan.sh"
# The realm wait (geekdojo/geekdojo-brain#974), boot 2 on amd64.
. "$HERE/lib/identity-ready.sh"
# The sign-in through the console and the move's facts (#993, #1012).
. "$HERE/lib/smoke-signin.sh"
# The operator's glue at each boot, the CF-3 leg's included (#1152).
. "$HERE/lib/update-cf3.sh"
# The version helpers the gates share, for the identity version gate's
# expected outcome (#1009), and the harness's identity copy.
. "$HERE/../board/rasputin/common/rootfs-overlay/usr/lib/rasputin/version-gate/version.sh"
# shellcheck disable=SC2034 # read by test/lib/update-cf3.sh (cf3_copy_boot1)
CF3_COPY_LIB="$HERE/lib/identity-copy.sh"

case "$ARCH" in amd64|arm64) ;; *) echo "::error::unknown arch '$ARCH'"; exit 2 ;; esac
for f in "$OLD_IMG" "$BUNDLE" "$NEW_IMG"; do
	[ -f "$f" ] || { echo "::error::no such file: $f"; exit 2; }
done
# The OpenBao version this build pins, read with real make the way Buildroot
# reads it; boot 2's store checks compare against it.
BAO_PIN="$(mk_var "$HERE/../package/openbao/openbao.mk" OPENBAO_VERSION)" \
	|| { echo "::error::Could not read the OpenBao pin from package/openbao/openbao.mk, so boot 2's store checks have nothing to compare against."; exit 2; }
# The Keycloak version this build pins, the same way; the identity version
# gate's marker on boot 2 and its outcome on boot 3 follow from it (#1009).
KC_PIN="$(mk_var "$HERE/../package/keycloak/keycloak.mk" KEYCLOAK_VERSION)" \
	|| { echo "::error::Could not read the Keycloak pin from package/keycloak/keycloak.mk, so the identity version gate's checks have nothing to compare against."; exit 2; }

SSH_PORT=12222
HTTPS_PORT=18443   # the hostfwd to the api's :443
DISK_BYTES=64000000000 # 64 GB: the smallest control plane medium supported (geekdojo-brain design/storage.md section 5); the file is sparse
GROWN_MIB=50000    # what the grown persistent filesystem must reach on DISK_BYTES: the slots and boot partitions take under 3 GiB
BUDGET=1800        # hard bound on one QEMU run (a whole boot + install session)
SSH_TRIES=150      # 2s apart: 300s for dropbear to answer after QEMU starts
GONE_TRIES=90      # 2s apart: 180s for the guest to power off
READY_TIMEOUT=600  # one `systemctl is-system-running --wait` call
STORE_CA_TRIES=60  # 2s apart: 120s for the api to mint the store CA after boot settles
STORE_TRIES=60     # 2s apart: 120s for the api's leaf mint, the store's restart and self-init (#804)
HS_TRIES=60        # 2s apart: 120s for the api's HTTPS /healthz, boot-smoke.sh's ceiling, above the api's 90s clock gate

# The store's files on the guest (geekdojo/geekdojo-brain#756).
STORE_CA=/var/lib/rasputin/trust/store-ca.pem
MESH_CA=/var/lib/rasputin/trust/mesh-ca.pem
STORE_LEAF=/var/lib/rasputin/tls/openbao-server/leaf
# The api's own client leaf (#758) and the store's self-init record (#804).
API_LEAF=/var/lib/rasputin/tls/openbao-client/leaf
STORE_RECORD=/run/rasputin-store-init/outcome
# bao's self-init marker line (internal/command/server.go), measured at v2.7.1:
# logged only by a start that runs the self-init stanzas.
SELFINIT_LINE='beginning post-unseal configuration'
GUEST_PKI=/run/update-smoke-store
# The operator the update must not lock out (#967), and the sign-in client.
OPERATOR=smoke-operator
SIGNIN="$HERE/lib/signin.py"
# The console's own name and its home and app doors (cluster id updsmoke,
# the seed's), each sent to the HTTPS hostfwd.
CONSOLE_HOST=updsmoke.local
# shellcheck disable=SC2034 # read by test/lib/update-cf3.sh (operator_env)
APP_HOST=signin.updsmoke.internal
# Issue TC-01's record of a boot's GET /api/auth/status (#1012): one line per
# read, from before the boot's QEMU starts; its stop file ends it.
# status_record_start (test/lib/update-cf3.sh) sets STATUS_LOG and
# STATUS_STOP for the boot it records; this is boot 2's, which the move's
# status_probe also appends to.
STATUS_LOG="$WORK/status-boot2.log"
SR_PID=""

rm -rf "$WORK"
mkdir -p "$WORK"
DISK="$WORK/disk.img"
KEY="$WORK/id_ed25519"
QPID=""
cleanup() {
	[ -n "$QPID" ] && kill "$QPID" 2>/dev/null
	[ -n "$SR_PID" ] && kill "$SR_PID" 2>/dev/null
	# The key is throwaway, but it is a private key: it does not outlive the run.
	rm -f "$KEY" "$KEY.pub" "$DISK" "$WORK/bundle.vfat" "$WORK"/*.bin
	# So are the store's harness CA keys and test leaves (TC-756-24).
	rm -rf "$WORK/store-pki"
	# And the operator's passkey, session and needles (#967).
	rm -rf "$WORK/operator"
	return 0
}
trap cleanup EXIT

FAILS=0
fail() { echo "::error::update-smoke ($ARCH): $*"; FAILS=$((FAILS + 1)); }
pass() { echo "ok  $*"; }
expect() { # expect LABEL WANT GOT
	if [ "$2" = "$3" ]; then pass "$1 ($3)"; else fail "$1: want '$2', got '$3'"; fi
}
die() { echo "::error::update-smoke ($ARCH): $*"; exit 1; }

mtools() { MTOOLS_SKIP_CHECK=1 "$@"; }

# fat_get IMG PART FILE OUT — copy FILE out of partition PART's FAT; status 1 if absent.
fat_get() {
	_off="$(part_offset "$1" "$2")"
	[ -n "$_off" ] || return 1
	mtools mcopy -n -i "$1@@$_off" "::$3" "$4" 2>/dev/null
}
fat_cat() { # fat_cat IMG PART FILE — print FILE, nothing if absent
	fat_get "$1" "$2" "$3" "$WORK/fat_cat.tmp" && tr -d '\r' < "$WORK/fat_cat.tmp"
	rm -f "$WORK/fat_cat.tmp"
}
part_hash() { # part_hash IMG PART — sha256 of the whole partition
	sfdisk -J "$1" | jq -r --arg n "$2" '.partitiontable.partitions[]
		| select(.node | test("[^0-9]" + $n + "$")) | "\(.start) \(.size)"' | {
		read -r _s _n
		dd if="$1" bs=512 skip="$_s" count="$_n" 2>/dev/null | sha256sum | cut -d' ' -f1
	}
}

# The kernel a slot's boot files would load, as a kernel id. arm64: the slot's
# boot FAT (p2 = A, p3 = B) kernel_2712.img. amd64: the ESP's /bzImage-<slot>,
# else the legacy shared /bzImage — exactly grub.cfg's own fallback.
slot_kernel_id() { # slot_kernel_id IMG SLOT
	rm -f "$WORK/k.bin"
	case "$ARCH" in
		arm64)
			case "$2" in A) _p=2 ;; B) _p=3 ;; esac
			fat_get "$1" "$_p" kernel_2712.img "$WORK/k.bin" || return 1
			;;
		amd64)
			fat_get "$1" 1 "bzImage-$2" "$WORK/k.bin" || fat_get "$1" 1 bzImage "$WORK/k.bin" || return 1
			;;
	esac
	sh "$KID" "$WORK/k.bin"
}

# The section's boot_partition in the selector FAT's autoboot.txt — read the
# way rpi-tryboot-backend.sh reads it.
autoboot_part() { # autoboot_part SECTION
	fat_cat "$DISK" 1 autoboot.txt | awk -v sec="[$1]" '
		/^\[/ { cur = $1 }
		cur == sec && /^boot_partition=/ { v = $0; sub(/.*boot_partition=/, "", v); sub(/[^0-9].*/, "", v); print v; exit }'
}

# ssh_guest (one command in the guest) is in lib/qemu-common.sh, shared with
# boot-smoke.sh's failure diagnostic.

qemu_gone() { [ -z "$QPID" ] || ! kill -0 "$QPID" 2>/dev/null; }
# qemu_alive — identity_realm_wait's ALIVE: non-zero once QEMU is gone, which
# ends the wait.
qemu_alive() { ! qemu_gone; }

# boot_grow — the provisioning boot, on a disk larger than the image: it ends
# when growpart's reboot ends QEMU (-no-reboot, status 0); 124 is `timeout`
# reaching BUDGET. Boot 1 asserts from growpart.log that the partition grew
# (persist_grown), which also tells growpart's reboot from any other exit.
boot_grow() {
	LOG="$WORK/console-0.log"
	: > "$LOG"
	(qemu_exec "$ARCH" "$DISK" "$BUDGET" "$LOG" \
		"hostfwd=tcp:127.0.0.1:${SSH_PORT}-:22,hostfwd=tcp:127.0.0.1:${HTTPS_PORT}-:443" -no-reboot) &
	QPID=$!
	wait "$QPID"; _st=$?
	QPID=""
	[ "$_st" = 0 ] && return 0
	echo "----- console-0 (QEMU ended with status $_st, not on the guest's reboot) -----"; tail -80 "$LOG"
	return 1
}

# boot N — start QEMU on the disk for boot number N (console-N.log), then wait
# for SSH and for systemd to finish starting. Status 1 if the guest never
# answered; the console is printed either way on failure.
boot() {
	_n=$1
	LOG="$WORK/console-$_n.log"
	: > "$LOG"
	(QEMU_DISK2="$WORK/bundle.vfat" qemu_exec "$ARCH" "$DISK" "$BUDGET" "$LOG" \
		"hostfwd=tcp:127.0.0.1:${SSH_PORT}-:22,hostfwd=tcp:127.0.0.1:${HTTPS_PORT}-:443" -no-reboot) &
	QPID=$!
	_i=0
	while [ "$_i" -lt "$SSH_TRIES" ]; do
		if ssh_guest true 2>/dev/null; then break; fi
		if qemu_gone; then
			echo "----- console-$_n (QEMU exited before SSH answered) -----"; tail -80 "$LOG"
			wait "$QPID" 2>/dev/null; QPID=""; return 1
		fi
		_i=$((_i + 1)); sleep 2
	done
	if [ "$_i" -ge "$SSH_TRIES" ]; then
		echo "----- console-$_n (no SSH after $((SSH_TRIES * 2))s) -----"; tail -80 "$LOG"
		kill_guest
		return 1
	fi
	# A fact, not a sleep: returns when the boot transaction is over (running
	# or degraded — a failed unit is what the assertions below are for).
	_state="$(SSH_CALL_TIMEOUT="$READY_TIMEOUT" ssh_guest systemctl is-system-running --wait 2>/dev/null)"
	echo "boot $_n: SSH up, system state '${_state:-unknown}'"
	ssh_guest 'systemctl --failed --no-legend --plain' 2>/dev/null | sed "s/^/    boot $_n failed unit: /"
	return 0
}

kill_guest() {
	[ -n "$QPID" ] || return 0
	kill "$QPID" 2>/dev/null
	wait "$QPID" 2>/dev/null
	QPID=""
}

# poweroff_guest — ask for a clean power-off and wait for QEMU to exit.
poweroff_guest() {
	ssh_guest 'systemctl poweroff' >/dev/null 2>&1 || true
	_i=0
	while ! qemu_gone; do
		[ "$_i" -lt "$GONE_TRIES" ] || { kill "$QPID" 2>/dev/null; fail "the guest did not power off within $((GONE_TRIES * 2))s; killed it"; break; }
		_i=$((_i + 1)); sleep 2
	done
	wait "$QPID" 2>/dev/null
	QPID=""
}

# arm64: load kernel + cmdline from boot partition P into QEMU_KERNEL/QEMU_APPEND.
arm64_load_slot() {
	fat_get "$DISK" "$1" kernel_2712.img "$WORK/boot-kernel.bin" \
		|| die "boot partition $1 carries no kernel_2712.img"
	_cl="$(fat_cat "$DISK" "$1" cmdline.txt | tr -d '\n')"
	[ -n "$_cl" ] || die "boot partition $1 carries no cmdline.txt"
	QEMU_KERNEL="$WORK/boot-kernel.bin"
	# Same harness additions as boot-smoke.sh: virt's only UART is a PL011,
	# PID 1's log goes to kmsg so the console carries it, and the identity
	# service and its database are masked, because arm64 runs under TCG here
	# and identity never runs emulated (testing.md, Bryce 2026-11-08;
	# geekdojo/geekdojo-brain#974). Unmasked, boot 2 would start Keycloak in
	# its boot transaction, and arm64 TCG's measured start (506 s) does not fit
	# READY_TIMEOUT beside the boot. The cmdline line below shows both masks.
	QEMU_APPEND="$_cl systemd.log_target=kmsg console=ttyAMA0,115200 systemd.mask=keycloak.service systemd.mask=keycloak-db.service"
	echo "loading partition $1: kernel $(sh "$KID" "$QEMU_KERNEL" 2>/dev/null || echo '?')"
	echo "  cmdline: $QEMU_APPEND"
}

# api_https_wait — poll the api's HTTPS /healthz until it answers 200 (a
# readiness read only: the sign-in after it verifies the api's certificate).
# Each try first checks QEMU is alive. Status 1, with fail, if it never answers.
api_https_wait() {
	_i=0
	while [ "$_i" -lt "$HS_TRIES" ]; do
		if qemu_gone; then fail "QEMU exited before the api's HTTPS answered"; return 1; fi
		[ "$(curl -sk -o /dev/null -w '%{http_code}' --max-time 2 "https://127.0.0.1:${HTTPS_PORT}/healthz" || true)" = 200 ] && return 0
		_i=$((_i + 1)); sleep 2
	done
	fail "the api's HTTPS /healthz did not answer 200 in $((HS_TRIES * 2))s"
	return 1
}

# signin VERB [ARG...] — test/lib/signin.py VERB (a legacy verb) for the
# operator against the api's HTTPS, trusting only the base's controlplane CA.
# Its one stdout line goes to SIGNIN_LINE and its sentence to SIGNIN_WHY; its
# stderr is printed indented; its status is returned.
signin() {
	SIGNIN_LINE=$(python3 -I "$SIGNIN" "$@" --name "$OPERATOR" --base "https://127.0.0.1:${HTTPS_PORT}" \
		--ca "$WORK/operator/mesh-ca.pem" --state "$WORK/operator" 2>"$WORK/operator.err")
	_rc=$?
	sed 's/^/    signin: /' "$WORK/operator.err"
	rm -f "$WORK/operator.err"
	SIGNIN_WHY=${SIGNIN_LINE#signin * * }
	SIGNIN_WHY=${SIGNIN_WHY:-signin.py printed no verdict (exit $_rc)}
	return "$_rc"
}

# status_fetch BODY — the FETCH of smoke-signin.sh's status facts: one
# GET /api/auth/status at the console's own name, its certificate checked
# against the base's controlplane CA; the body to BODY, the status printed.
status_fetch() {
	curl -s --connect-to "${CONSOLE_HOST}:443:127.0.0.1:${HTTPS_PORT}" --cacert "$WORK/operator/mesh-ca.pem" \
		--max-time 2 -o "$1" -w '%{http_code}' "https://${CONSOLE_HOST}/api/auth/status" 2>/dev/null || true
}
# The move's probes and ALIVEs (#1012).
status_probe() { ss_status_probe status_fetch "$STATUS_LOG"; }
move_probe() { ss_move_probe ssh_guest; }
move_alive() {
	qemu_alive || { echo "QEMU is gone"; return 1; }
	ss_move_alive ssh_guest
}
# signin_me and enrol_me — one GET /api/auth/me on the password sign-in's
# session and on the passkey enrolment's, the body written to $1
# (ss_session_admin's FETCH).
signin_me() { me_fetch "$CONSOLE_HOST" "$HTTPS_PORT" "$WORK/operator/mesh-ca.pem" "$WORK/operator/signin.jar" "$1"; }
enrol_me() { me_fetch "$CONSOLE_HOST" "$HTTPS_PORT" "$WORK/operator/mesh-ca.pem" "$WORK/operator/enrol.jar" "$1"; }
# needle_count — the lines of the operator's needles file.
needle_count() { _nc=$(grep -c . "$WORK/operator/needles" 2>/dev/null); echo "${_nc:-0}"; }

# move_sequence — boot 2 on amd64 from an old base (#1012): sign-in ready,
# the door (converge has run), the move Job's record, the bridge with a
# first password, a password-only sign-in as administrator (the recovery
# codes saved; #1167: the one pre-update operator is administrator from
# import), a passkey through the launcher, both sessions still administrator
# and no grant job or role change ending a session in the api's journal, a
# password and recovery code sign-in as administrator, and the password
# alone refused. Each step needs
# the one before it, so the first failure stops the rest (sg, SG_FAIL), and
# the caller reports it as one fail.
move_sequence() {
	SG_FAIL=""
	operator_env || return
	ss_wait "sign-in ready after the update (GET /api/auth/status ready:true)" "$DOOR_TRIES" 2 status_probe qemu_alive \
		|| { sg_fail "sign-in never became ready"; return; }
	# The move is due only once converge has applied the realm (cp
	# identity/move/cond.go), and the door's registration form is the fact
	# that converge has run; each wait is one scheduler check, the run and a
	# margin.
	ss_wait "the console's sign-up reaching the door's registration form" "$DOOR_TRIES" 2 ss_door_probe qemu_alive \
		|| { sg_fail "the door never showed its registration form"; return; }
	ss_wait "the move Job recording its last step ($SS_MOVE_RECORDED)" "$DOOR_TRIES" 2 move_probe move_alive \
		|| { sg_fail "the move never recorded its last step"; return; }
	echo "boot 2: identity.move.failed lines with a cause other than not_ready this boot: $(ssh_guest 'journalctl -u rasputin-api -b -o cat --no-pager' 2>/dev/null | grep -F "$SS_MOVE_FAILED" | grep -vc ' cause=not_ready')"
	(umask 077 && openssl rand -base64 24 >"$WORK/operator/first-password") \
		|| { sg_fail "no first password could be made"; return; }
	echo "boot 2: the operator's needles before the bridge: $(needle_count)"
	if signin bridge --password-file "$WORK/operator/first-password" --email "$OPERATOR@update-smoke.invalid"; then
		echo "$SIGNIN_LINE"
	else
		echo "::error::the bridge refused $OPERATOR's pre-update passkey: $SIGNIN_WHY"
		sg_fail "signin.py bridge did not pass: $SIGNIN_WHY"
		return
	fi
	echo "boot 2: the operator's needles after the bridge: $(needle_count)"
	sg sign-in password --jar "$WORK/operator/signin.jar" || return
	MOVE_FIRST_ROLES=$(sg_field roles)
	case ",$MOVE_FIRST_ROLES," in
		*,admin,*) ;;
		*) sg_fail "the moved account's first password sign-in holds the roles '${MOVE_FIRST_ROLES:-none}', with no admin: the one pre-update operator must be administrator from import"; return ;;
	esac
	sg enrol passkey --jar "$WORK/operator/enrol.jar" || return
	MOVE_RPID=$(sg_field rp_id)
	[ "$MOVE_RPID" = "sso-$CONSOLE_HOST" ] \
		|| { sg_fail "the passkey was made for '${MOVE_RPID:-no RP ID}', not sso-$CONSOLE_HOST"; return; }
	# (#1167) Adding a passkey grants nothing and ends no session.
	for _jar in signin enrol; do
		_kept=$(ss_session_admin "${_jar}_me" "$WORK/operator/$_jar.me") \
			|| { sg_fail "GET /api/auth/me on the $_jar session answered $_kept after the passkey was added, expected status=200 with admin: an enrolment must end no session, and the moved account must stay administrator"; return; }
	done
	MOVE_JOURNAL=$(ss_role_journal ssh_guest "") \
		|| { sg_fail "the api's journal for boot 2 says '$MOVE_JOURNAL', expected grant=0 ended=0 store_failed=0: no grant job and no session ended by a role change"; return; }
	sg sign-in recovery-code || return
	MOVE_ROLES=$(sg_field roles)
	case ",$MOVE_ROLES," in
		*,admin,*) ;;
		*) sg_fail "the password and recovery code signed in with roles '${MOVE_ROLES:-none}', with no admin"; return ;;
	esac
	sg negative admin-password-alone || return
}

running_id() { ssh_guest 'echo "$(uname -r) $(uname -v)"' 2>/dev/null; }
cmdline_slot() { ssh_guest 'cat /proc/cmdline' 2>/dev/null | tr ' ' '\n' | sed -n 's/^rauc\.slot=//p'; }
guest_yes() { if ssh_guest "$1" >/dev/null 2>&1; then echo yes; else echo no; fi; }
# The store provisioner's input (#1173): "ok" and then, sorted, every item of
# /etc/rasputin/openbao/provision.tsv (no comment or blank lines) and a
# "policy-sha256 <name> <sum>" line for each policy file an item names. noprov
# when the file is absent; unreadable when it, or a policy file it names,
# cannot be read or summed.
prov_items() {
	ssh_guest 'sh -s' 2>/dev/null <<'EOF' | tr -d '\r'
f=/etc/rasputin/openbao/provision.tsv
d=/usr/share/rasputin/openbao-policy
if [ ! -e "$f" ]; then echo noprov; exit 0; fi
[ -r "$f" ] || { echo unreadable; exit 0; }
sums=$(awk -F '\t' '$1 == "policy" { print $2 }' "$f" | while IFS= read -r p; do
	[ -r "$d/$p.hcl" ] || { echo unreadable; exit 1; }
	h=$(sha256sum < "$d/$p.hcl" | cut -d ' ' -f 1)
	[ "${#h}" -eq 64 ] || { echo unreadable; exit 1; }
	printf 'policy-sha256 %s %s\n' "$p" "$h"
done) || { echo unreadable; exit 0; }
echo ok
{ grep -v '^#' "$f" | grep -v '^[[:space:]]*$'; [ -z "$sums" ] || printf '%s\n' "$sums"; } | sort -u
EOF
}
# The sha256 of the guest's /usr/share/rasputin/openbao-policy/rasputin-author.hcl
# (#1189), or "unreadable".
author_sum() {
	ssh_guest 'h=$(sha256sum < /usr/share/rasputin/openbao-policy/rasputin-author.hcl 2>/dev/null | cut -d " " -f 1); if [ "${#h}" -eq 64 ]; then echo "$h"; else echo unreadable; fi' 2>/dev/null | tr -d '\r'
}
# The items this image has that the base had not: what the provisioner adds,
# or rewrites (a policy whose text differs), on boot 2's first start.
prov_new_items() { printf '%s\n' "$2" | sed 1d | while IFS= read -r l; do printf '%s\n' "$1" | grep -qxF -- "$l" || printf '%s\n' "$l"; done; }

# ------------------------------------------------------------------ setup ----
echo "== setup"
cp "$OLD_IMG" "$DISK" || die "cannot copy $OLD_IMG"
[ "$(wc -c < "$DISK")" -lt "$DISK_BYTES" ] || die "$OLD_IMG is not smaller than the $DISK_BYTES-byte disk"
truncate -s "$DISK_BYTES" "$DISK" || die "cannot size $DISK to $DISK_BYTES bytes"
ssh-keygen -q -t ed25519 -N '' -C update-smoke -f "$KEY" || die "ssh-keygen failed"
SEED_OFF="$(seed_offset "$DISK")"
[ -n "$SEED_OFF" ] || die "no seed partition in $OLD_IMG"
# A controlplane, as in boot-smoke.sh, plus the key: the only way in over SSH.
{
	printf 'RASPUTIN_NODE_ROLE=controlplane\nRASPUTIN_NODE_ID=smoke-cp\nRASPUTIN_CLUSTER_ID=updsmoke\n'
	printf 'RASPUTIN_NATS_URL=\nRASPUTIN_CP_JOIN_TOKEN=\n'
	printf 'RASPUTIN_SSH_AUTHORIZED_KEY="%s"\n' "$(cat "$KEY.pub")"
} > "$WORK/seed.env"
mtools mcopy -o -i "$DISK@@$SEED_OFF" "$WORK/seed.env" ::rasputin-seed.env || die "cannot write the seed"

# The bundle rides in on its own FAT disk, mounted by label in the guest: no
# copy over SSH, and no claim on the persistent partition.
BKB=$(( $(wc -c < "$BUNDLE") / 1024 + 65536 ))
mkfs.vfat -C -n SMOKEBUNDLE "$WORK/bundle.vfat" "$BKB" >/dev/null || die "mkfs.vfat failed"
mtools mcopy -i "$WORK/bundle.vfat" "$BUNDLE" ::update.raucb || die "cannot stage the bundle"

if [ "$ARCH" = amd64 ]; then
	find_ovmf || die "OVMF firmware not found"
	cp "$OVMF_VARS" "$WORK/vars.fd"
	VARS_FD="$WORK/vars.fd"
fi

NEW_ID="$(slot_kernel_id "$NEW_IMG" A)" || die "cannot read the kernel of the new image $NEW_IMG"
OLD_ID="$(slot_kernel_id "$DISK" A)" || die "cannot read slot A's kernel in the old image"
echo "old kernel (slot A): $OLD_ID"
echo "new kernel (build):  $NEW_ID"
[ "$NEW_ID" != "$OLD_ID" ] || die "the old and new kernels have the same identity; this run cannot tell them apart"
if [ "$ARCH" = arm64 ]; then
	A_BOOT_BEFORE="$(part_hash "$DISK" 2)"
fi

# --------------------------------------- 0: old image, provisioned and grown --
echo "== boot 0: the old image's first boot, on a $DISK_BYTES-byte disk"
if [ "$ARCH" = arm64 ]; then
	expect "fresh image: normal boot uses partition 2" 2 "$(autoboot_part all)"
	arm64_load_slot 2
fi
boot_grow || die "the old image's first boot did not end in growpart's reboot"

# ------------------------------------------------------- 1: old image, slot A --
echo "== boot 1: the old image"
boot 1 || die "the old image did not come up"
OLD_VERSION="$(ssh_guest 'cat /etc/rasputin/image-version' 2>/dev/null)"
echo "old image version: $OLD_VERSION"
expect "boot 1: running slot" A "$(cmdline_slot)"
persist_grown "boot 1" "$GROWN_MIB"

echo "== install"
if SSH_CALL_TIMEOUT=1500 ssh_guest 'mkdir -p /run/smoke-bundle && mount -o ro /dev/disk/by-label/SMOKEBUNDLE /run/smoke-bundle && rauc install /run/smoke-bundle/update.raucb' \
	> "$WORK/install.log" 2>&1; then
	pass "rauc install of the new bundle on $OLD_VERSION"
else
	sed 's/^/    /' "$WORK/install.log"
	fail "rauc install failed on $OLD_VERSION"
fi
tail -15 "$WORK/install.log" | sed 's/^/    install: /'
ssh_guest 'rauc status --detailed' 2>&1 | sed 's/^/    rauc: /'
# The operator (#967): registered on the base through the old console's
# ceremony, so boot 2 can sign it in after the update. The CA is the base's
# controlplane CA, which issued the api's HTTPS leaf; it is public.
# Which sign-in the base runs is read from its /api/auth/status's shape, a
# fact, never its version (#1012): an old base (hasUsers) gets the operator
# and every move step; an identity base (firstRun) has no pre-update
# operator, so it gets none of them, and its leg is decided by the other
# assertions.
BASE_CEREMONY=unknown
if api_https_wait; then
	(umask 077 && mkdir -p "$WORK/operator" && ssh_guest "cat $MESH_CA" >"$WORK/operator/mesh-ca.pem") 2>/dev/null \
		|| fail "boot 1: could not read the controlplane CA $MESH_CA over SSH"
	BASE_CEREMONY=$(ss_base_ceremony status_fetch)
fi
case "$BASE_CEREMONY" in
	old | identity) ;;
	*) die "the base $OLD_VERSION's GET /api/auth/status has neither hasUsers nor firstRun, or did not answer, so which sign-in it runs is unknown" ;;
esac
# The CF-3 leg (#1152): on an identity base, amd64 makes the operator here
# and signs it in after the update (boot 2) and after the fallback (boot 3).
# CF3_MADE=yes only when the make passed; every other path has failed
# (test/lib/update-cf3.sh).
CF3_MODE=$(ss_cf3_mode "$BASE_CEREMONY" "$ARCH") || die "$CF3_MODE"
cf3_boot1
# The base's store state (THE BASE'S STORE STATE, above). The api goes first,
# because it is what starts and restarts the store; a base with no
# openbao.service has nothing to stop. The listing is the seal-key script's own
# fact: `ls -A`, its exit status checked.
ssh_guest 'systemctl stop rasputin-api.service; systemctl stop openbao.service 2>/dev/null; true' >/dev/null 2>&1
# The identity version gate's pre-update copy (#1009), amd64, with the api
# stopped: written when the base ships the gate, so boot 3's fallback has a
# copy to put back (test/lib/update-cf3.sh).
cf3_copy_boot1 || die "$CF3_WHY"
cf3_space "boot 1"
BASE_STATE="$(ssh_guest 'k=nokey; { [ -e /var/lib/rasputin/openbao-seal/seal-key ] || [ -L /var/lib/rasputin/openbao-seal/seal-key ]; } && k=key
d=/var/lib/rasputin/openbao
if [ ! -e "$d" ]; then s=nodata; elif e=$(ls -A -- "$d" 2>/dev/null); then if [ -n "$e" ]; then s=data; else s=nodata; fi; else s=unreadable; fi
echo "$k $s"' 2>/dev/null | tr -d '\r')"
echo "base store state on $OLD_VERSION: ${BASE_STATE:-<unread>}"
case "$BASE_STATE" in
	"key data"|"key nodata") SEAL_WANT=untouched ;;
	"nokey nodata") SEAL_WANT=created ;;
	"nokey data") die "the base $OLD_VERSION left store data but no seal key, so boot 2's seal-key would refuse and the api would not start; this run cannot test the update from it" ;;
	*) die "the base $OLD_VERSION's seal key and store data directory could not be read over SSH (got '${BASE_STATE:-<nothing>}'), so what boot 2 should do is unknown" ;;
esac
case "$BASE_STATE" in
	*" data") STORE_WANT=present ;;
	*) STORE_WANT=empty ;;
esac
# Whether boot 2 rolls the base's store forward (geekdojo/geekdojo-brain#1132):
# a store with data, initialised from an init.json with no author role. grep's
# status 1 is "no match"; anything else is an unread file, which fails the run
# when the store has data.
BASE_AUTHOR="$(ssh_guest 'f=/etc/rasputin/openbao/init.json
if [ ! -e "$f" ]; then echo noinit; else grep -q role-rasputin-author "$f"; r=$?
case "$r" in 0) echo author ;; 1) echo noauthor ;; *) echo unreadable ;; esac; fi' 2>/dev/null | tr -d '\r')"
echo "base store author on $OLD_VERSION: ${BASE_AUTHOR:-<unread>}"
case "$STORE_WANT:$BASE_AUTHOR" in
	present:noauthor|present:noinit) MIGRATE_WANT=yes ;;
	present:author|empty:*) MIGRATE_WANT=no ;;
	*) die "the base $OLD_VERSION's init.json could not be read over SSH (got '${BASE_AUTHOR:-<nothing>}'), so whether boot 2 rolls its store forward is unknown" ;;
esac
# What the store's provisioner has to add on boot 2 (#1173): the base's
# provision.tsv items, compared with this image's in boot 2.
BASE_PROV="$(prov_items)"
# The base's author policy text (#1189), compared with this image's in boot
# 2: read only for a store with data and an author, whose author text decides
# whether it refuses this image's roles.
BASE_AUTHOR_SUM=none
if [ "$STORE_WANT:$BASE_AUTHOR" = present:author ]; then
	BASE_AUTHOR_SUM="$(author_sum)"
	echo "base author policy on $OLD_VERSION: sha256 ${BASE_AUTHOR_SUM:-<unread>}"
	case "$BASE_AUTHOR_SUM" in
		[0-9a-f]*) [ "${#BASE_AUTHOR_SUM}" -eq 64 ] || die "the base $OLD_VERSION's rasputin-author.hcl could not be summed over SSH (got '$BASE_AUTHOR_SUM'), so whether boot 2's store refuses this image's roles is unknown" ;;
		*) die "the base $OLD_VERSION's rasputin-author.hcl could not be read over SSH (got '${BASE_AUTHOR_SUM:-<nothing>}'), so whether boot 2's store refuses this image's roles is unknown" ;;
	esac
fi
echo "base provision.tsv on $OLD_VERSION: $(printf '%s' "${BASE_PROV:-<unread>}" | head -1), $(printf '%s\n' "$BASE_PROV" | sed 1d | grep -c .) items"
case "$(printf '%s' "$BASE_PROV" | head -1)" in
	ok | noprov) ;;
	*) die "the base $OLD_VERSION's provision.tsv or a policy it names could not be read over SSH (got '$(printf '%s' "${BASE_PROV:-<nothing>}" | head -1)'), so whether boot 2's provisioner applies anything is unknown" ;;
esac
# What boot 2's identity database first-boot record must say (TC-974-27,
# F-974-10), amd64 only: arm64 masks the identity units. A base that carries
# keycloak.conf (a release with geekdojo/geekdojo-brain#974) already started
# both units on this boot and created the database on the persistent
# partition, so boot 2's init gate finds a cluster and writes `untouched`. A
# base without it never ran the identity service, so boot 2 creates the
# database. `refused`, or anything else, is never accepted.
if [ "$ARCH" = amd64 ]; then
	ID_BASE="$(ssh_guest 'if [ -e /etc/rasputin/identity/keycloak.conf ]; then echo conf; else echo noconf; fi' 2>/dev/null | tr -d '\r')"
	echo "base identity config on $OLD_VERSION: ${ID_BASE:-<unread>}"
	case "$ID_BASE" in
		conf) IDDB_WANT=untouched ;;
		noconf) IDDB_WANT=created ;;
		*) die "whether the base $OLD_VERSION carries /etc/rasputin/identity/keycloak.conf could not be read over SSH (got '${ID_BASE:-<nothing>}'), so what boot 2's identity database record should say is unknown" ;;
	esac
fi
poweroff_guest

# ---------------------------------------------- 2: the updated slot (trial) --
echo "== boot 2: the updated slot"
if [ "$ARCH" = arm64 ]; then
	PENDING="$(fat_cat "$DISK" 1 rauc-trial.pending | tr -d '\n')"
	expect "RAUC armed a trial of slot B" B "$PENDING"
	TRY_PART="$(autoboot_part tryboot)"
	expect "the [tryboot] partition is slot B's boot partition" 3 "$TRY_PART"
	expect "slot B boot marker" "$NEW_VERSION" "$(fat_cat "$DISK" 3 rasputin-boot-version | tr -d '\n')"
	expect "slot B boot FAT carries the new kernel" "$NEW_ID" "$(slot_kernel_id "$DISK" B || echo none)"
	arm64_load_slot "${TRY_PART:-3}"
else
	expect "slot B boot marker" "$NEW_VERSION" "$(fat_cat "$DISK" 1 rasputin-boot-version-B | tr -d '\n')"
	expect "slot B's kernel on the ESP is the new kernel" "$NEW_ID" "$(slot_kernel_id "$DISK" B || echo none)"
fi
# TC-01 (#1012), when status_record_wanted 2: from an old base or on a
# CF-3 leg whose operator boot 1 made (#1152, F-1152-06): the poller starts before boot 2's QEMU, so its
# first reads find no hostfwd bound and go unanswered; boot 1's QEMU has
# already exited (poweroff_guest waits on it).
status_record_start 2
if boot 2; then
	expect "boot 2: running slot" B "$(cmdline_slot)"
	expect "boot 2: running kernel is the new build's" "$NEW_ID" "$(running_id)"
	expect "boot 2: image version" "$NEW_VERSION" "$(ssh_guest 'cat /etc/rasputin/image-version' 2>/dev/null)"
	expect "boot 2: docker active" active "$(ssh_guest 'systemctl is-active docker' 2>/dev/null)"
	expect "boot 2: docker0 exists" yes "$(guest_yes 'ip link show docker0')"
	expect "boot 2: bridge in the running kernel" yes "$(guest_yes 'test -d /sys/module/bridge')"
	KM="$(grep -ao 'rasputin-kernel-match: .*' "$LOG" | tr -d '\r' | head -1)"
	case "$KM" in
		"rasputin-kernel-match: MATCH "*) pass "boot 2: kernel-match verdict ($KM)" ;;
		*) fail "boot 2: kernel-match verdict is not MATCH: '${KM:-<none on the console>}'" ;;
	esac
	# The identity service on the upgrade path (geekdojo/geekdojo-brain#974,
	# TC-974-27, F-974-03), amd64 only: arm64 masks it. The base's api minted
	# the identity leaves, so the new image's enabled units start in boot 2's
	# transaction; after is-system-running, the realm wait (identity-ready.sh)
	# ends on realm rasputin answering 200, stopped early by a failed unit or
	# the start-hold record, and bounded by QEMU's budget through qemu_alive.
	if [ "$ARCH" = amd64 ]; then
		if identity_realm_wait 2 ssh_guest qemu_alive; then
			pass "boot 2: realm rasputin answered 200 on its discovery document after $IR_SECONDS seconds"
		else
			fail "boot 2: realm rasputin never answered 200 on its discovery document (after $IR_SECONDS seconds): $IR_LAST"
		fi
		for u in keycloak keycloak-db; do
			expect "boot 2: $u.service is active" active "$(ssh_guest "systemctl show -P ActiveState $u.service" 2>/dev/null | tr -d '\r')"
		done
		expect "boot 2: systemctl --failed lists no identity unit" "" \
			"$(ssh_guest 'systemctl --failed --no-legend --plain' 2>/dev/null | grep keycloak)"
		expect "boot 2: the identity database's first-boot record says $IDDB_WANT (base identity config: $ID_BASE)" "$IDDB_WANT" \
			"$(ssh_guest 'sed -n "s/^outcome=//p" /run/rasputin-identity-db-init/outcome' 2>/dev/null | tr -d '\r')"
		# The identity version gate (#1009): on the update the data is never
		# newer than the slot, so current (adopted from a base without the
		# gate), with this boot's id and the marker at this build's pin.
		expect "boot 2: the identity version gate's record says current" current \
			"$(ssh_guest 'sed -n "s/^outcome=//p" /run/rasputin-identity-rollback/outcome' 2>/dev/null | tr -d '\r')"
		expect "boot 2: the identity version gate's record carries this boot's id" \
			"$(ssh_guest 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null | tr -d '\r')" \
			"$(ssh_guest 'sed -n "s/^boot_id=//p" /run/rasputin-identity-rollback/outcome' 2>/dev/null | tr -d '\r')"
		expect "boot 2: the identity version marker is this build's Keycloak $KC_PIN" "$KC_PIN" \
			"$(ssh_guest 'cat /var/lib/rasputin/identity/keycloak-version' 2>/dev/null | tr -d '\r')"
	fi
	# The pre-update operator signs in after the update (#967). Before the
	# store leg, which restarts the api.
	if [ "${UPDATE_SMOKE_FIXTURE:-}" = operator-gone ]; then
		echo "FIXTURE: operator-gone: stopping the api and moving /var/lib/rasputin/rasputin.db aside, so the console no longer knows $OPERATOR"
		ssh_guest 'systemctl stop rasputin-api.service && mv /var/lib/rasputin/rasputin.db /var/lib/rasputin/rasputin.db.fixture-aside && systemctl start rasputin-api.service' >/dev/null 2>&1 \
			|| fail "boot 2: FIXTURE: operator-gone could not move rasputin.db aside"
	fi
	# The move (#1012), amd64 only: arm64 masks the identity service. The
	# legacy sign-in is gone from the new api, so the operator now signs
	# in through the move, before the store leg, which restarts the api.
	if [ "$ARCH" = amd64 ] && [ "$BASE_CEREMONY" = old ] && api_https_wait; then
		move_sequence
		if [ -z "$SG_FAIL" ]; then
			pass "boot 2: the move of $OPERATOR, the bridge, the password-only sign-in (roles $MOVE_FIRST_ROLES), a passkey at $MOVE_RPID with both sessions still administrator and the journal saying $MOVE_JOURNAL, the recovery-code sign-in (roles $MOVE_ROLES) and the password alone refused"
		else
			fail "boot 2: the move of the pre-update operator $OPERATOR stopped: $SG_FAIL"
		fi
	fi
	# The CF-3 operator signs in after the update (#1152), before the store
	# leg, which restarts the api. api_https_wait fails the run itself.
	cf3_signin_again 2
	# The secrets-store binary (geekdojo/geekdojo-brain#798). Only busybox
	# applets the image has: no stat and no pgrep, so ls -ln and pidof.
	BAO_LINE="$(ssh_guest '/usr/bin/bao version' 2>/dev/null | tr -d '\r' | head -1)"
	case "$BAO_LINE" in
		"OpenBao v$BAO_PIN "*) pass "boot 2: bao version reports the pin ($BAO_LINE)" ;;
		*) fail "boot 2: /usr/bin/bao version: want a first line starting 'OpenBao v$BAO_PIN ', got '${BAO_LINE:-<nothing>}'" ;;
	esac
	BAO_RAN="$(printf '%s\n' "$BAO_LINE" | sed -n 's/^OpenBao v\([^ ]*\) .*/\1/p')"
	expect "boot 2: the OpenBao LICENSE is installed" yes "$(guest_yes 'test -s /usr/share/licenses/openbao/LICENSE')"
	expect "boot 2: the OpenBao source notice is installed" yes "$(guest_yes 'test -s /usr/share/licenses/openbao/SOURCE')"
	expect "boot 2: the source notice names the version bao reported" "${BAO_RAN:-<no version from bao>}" \
		"$(ssh_guest 'cat /usr/share/licenses/openbao/SOURCE' 2>/dev/null | sed -n 's/^OpenBao \([^ ]*\) is distributed under the Mozilla Public License 2\.0\.$/\1/p')"
	expect "boot 2: openbao uid" 990 "$(ssh_guest 'id -u openbao' 2>/dev/null)"
	expect "boot 2: openbao gid" 990 "$(ssh_guest 'id -g openbao' 2>/dev/null)"
	expect "boot 2: /usr/bin/bao mode, owner and group" "-rwxr-xr-x 0 0" \
		"$(ssh_guest 'ls -ln /usr/bin/bao' 2>/dev/null | awk '{print $1, $3, $4}')"
	# Since #804 the api mints the store's leaves and restarts it, so bao
	# runs on this boot; what must not happen is a failed store.
	expect "boot 2: no failed unit names openbao or bao" "" \
		"$(ssh_guest 'systemctl --failed --no-legend --plain' 2>/dev/null | grep -i bao)"
	# The seal key on an OTA'd, provisioned control plane (TC-803-25). Result
	# alone is success for a unit that never ran, so the files and the record
	# are checked too.
	expect "boot 2: rasputin-seal-key.service Result" success \
		"$(ssh_guest 'systemctl show rasputin-seal-key.service -p Result --value' 2>/dev/null)"
	expect "boot 2: seal-key mode, owner, group and size" "-rw------- 0 0 32" \
		"$(ssh_guest 'ls -ln /var/lib/rasputin/openbao-seal/seal-key' 2>/dev/null | awk '{print $1, $3, $4, $5}')"
	expect "boot 2: seal.hcl mode, owner and group" "-rw------- 0 0" \
		"$(ssh_guest 'ls -ln /var/lib/rasputin/openbao-seal/seal.hcl' 2>/dev/null | awk '{print $1, $3, $4}')"
	expect "boot 2: the seal-key outcome record says $SEAL_WANT (base: $BASE_STATE)" "$SEAL_WANT" \
		"$(ssh_guest 'sed -n "s/^outcome=//p" /run/rasputin-seal-key/outcome' 2>/dev/null)"
	expect "boot 2: systemctl --failed does not list rasputin-seal-key" "" \
		"$(ssh_guest 'systemctl --failed --no-legend --plain' 2>/dev/null | grep rasputin-seal-key)"
	# Enabled (geekdojo/geekdojo-brain#756): post-build.sh's wants link, and no
	# [Install], so preset-all left the link alone (TC-756-18, TC-756-19).
	expect "boot 2: openbao.service is enabled" enabled \
		"$(ssh_guest 'systemctl is-enabled openbao.service' 2>/dev/null)"
	# The api mints the store CA at its start; a poll with a hard try count.
	_i=0
	while [ "$(guest_yes "test -s $STORE_CA")" != yes ] && [ "$_i" -lt "$STORE_CA_TRIES" ]; do
		_i=$((_i + 1)); sleep 2
	done
	if [ "$(guest_yes "test -s $STORE_CA")" = yes ]; then
		pass "boot 2: the api's store CA $STORE_CA exists"
		STORE_CA_OK=1
	else
		fail "boot 2: the api's store CA $STORE_CA never appeared in $((STORE_CA_TRIES * 2))s"
		STORE_CA_OK=0
	fi
	# The api mints the store's server and client leaves and restarts the store
	# itself (#758), and the store's first start on its empty data directory
	# self-inits from init.json (#804): an OTA'd node's path. The wait is a
	# poll on facts with a hard try count: the store answers sys/health 200
	# and, from a base with no store data, the outcome record exists. A store
	# the base already initialised writes no record (rasputin-store-init.sh).
	STORE_OK=0
	if [ "$STORE_WANT" = empty ]; then
		STORE_READY="test -s $STORE_RECORD && "
		STORE_WHAT="the store initialised itself (record and health 200"
		STORE_NEVER="both wrote $STORE_RECORD and answered"
	else
		STORE_READY=""
		STORE_WHAT="the base's initialised store answered (health 200"
		STORE_NEVER="answered"
	fi
	if [ "$STORE_CA_OK" = 1 ]; then
		_i=0
		while [ "$_i" -lt "$STORE_TRIES" ]; do
			if [ "$(guest_yes "${STORE_READY}BAO_ADDR=https://127.0.0.1:8200 bao status -ca-cert=$STORE_CA -client-cert=$API_LEAF.pem -client-key=$API_LEAF.key >/dev/null 2>&1")" = yes ]; then
				STORE_OK=1; break
			fi
			_i=$((_i + 1)); sleep 2
		done
		if [ "$STORE_OK" = 1 ]; then
			pass "boot 2: the api minted the store's leaves and $STORE_WHAT after $((_i * 2))s)"
		else
			fail "boot 2: in $((STORE_TRIES * 2))s the store never $STORE_NEVER healthy with the api's own leaf (base: $BASE_STATE): $(ssh_guest "cat $STORE_RECORD; systemctl show openbao.service -p ActiveState -p Result --value" 2>/dev/null | tr '\n' '|')"
		fi
	fi
	if [ "$STORE_OK" = 1 ]; then
		# ---- harness leaves (TC-804-21 (4), TC-756-21) ------------------------
		# TEST HARNESS: a store-CA leaf with CommonName rasputin-seal-rotate,
		# the identity #830's job logs in with, and a controlplane-CA client
		# leaf the store must refuse. The CA keys come over SSH into
		# $WORK/store-pki (0700, files 0600) and never leave it; test-pki.sh
		# takes every key by file. The leaves go to the guest's tmpfs.
		SP="$WORK/store-pki"
		(umask 077 && mkdir -p "$SP" \
			&& ssh_guest "cat $STORE_CA" >"$SP/store-ca.pem" \
			&& ssh_guest "cat ${STORE_CA%.pem}.key" >"$SP/store-ca.key" \
			&& ssh_guest "cat $MESH_CA" >"$SP/mesh-ca.pem" \
			&& ssh_guest "cat ${MESH_CA%.pem}.key" >"$SP/mesh-ca.key") 2>/dev/null \
			|| fail "boot 2: could not read the store CA and the controlplane CA over SSH"
		if mint_leaf "$SP/rotate.key" "$SP/rotate.pem" rasputin-seal-rotate "$SP/store-ca.pem" "$SP/store-ca.key" clientAuth \
			&& mint_leaf "$SP/mesh-client.key" "$SP/mesh-client.pem" update-smoke-mesh-client "$SP/mesh-ca.pem" "$SP/mesh-ca.key" clientAuth \
			&& ssh_guest "umask 077 && mkdir -p $GUEST_PKI" </dev/null; then
			for f in rotate.pem rotate.key mesh-client.pem mesh-client.key; do
				ssh_guest "umask 077 && cat >$GUEST_PKI/$f" <"$SP/$f" || fail "boot 2: could not copy $f to the guest"
			done
			ssh_guest "umask 077 && cat >$GUEST_PKI/store-guest-checks.sh" <"$HERE/lib/store-guest-checks.sh" \
				|| fail "boot 2: could not copy test/lib/store-guest-checks.sh to the guest"
			ssh_guest "umask 077 && cat >$GUEST_PKI/secret-scan.sh" <"$HERE/lib/secret-scan.sh" \
				|| fail "boot 2: could not copy test/lib/secret-scan.sh to the guest"
			pass "boot 2: the harness wrote its rasputin-seal-rotate and controlplane-CA test leaves to $GUEST_PKI"
		else
			fail "boot 2: the harness could not mint and write its test leaves"
		fi
		# ---- end of the harness leaves ----------------------------------------
		# store_checks — store-guest-checks.sh's facts, one KEY=VALUE per line.
		store_checks() {
			ssh_guest "OUT=$GUEST_PKI/out ROTATE_LEAF=$GUEST_PKI/rotate sh $GUEST_PKI/store-guest-checks.sh checks" 2>/dev/null | tr -d '\r'
		}
		kv() { printf '%s\n' "$2" | sed -n "s/^$1=//p" | head -1; }
		# assert_store WHEN TEXT — TC-804-21 checks 1 to 9 on one read.
		assert_store() {
			_w=$1 _t=$2
			_st="$(kv status "$_t")"
			expect "boot 2 $_w: (1) the store is initialised and unsealed" '[true,false]' "$(printf '%s' "$_st" | jq -c '[.initialized, .sealed]' 2>/dev/null)"
			expect "boot 2 $_w: (6) t=0 n=0" '[0,0]' "$(printf '%s' "$_st" | jq -c '[.t, .n]' 2>/dev/null)"
			expect "boot 2 $_w: (2) the api's own leaf logs in as rasputin-api" ok "$(kv api_login "$_t")"
			expect "boot 2 $_w: (2) lookup-self shows exactly [rasputin-api]: no root, no default" '["rasputin-api"]' "$(kv api_policies "$_t")"
			expect "boot 2 $_w: (3) a write under rasputin-secrets/data/apps/" rc0 "$(kv kv_write "$_t")"
			expect "boot 2 $_w: (3) the read gives the written value back" match "$(kv kv_read "$_t")"
			expect "boot 2 $_w: (4) a rasputin-seal-rotate leaf logs in" ok "$(kv rotate_login "$_t")"
			expect "boot 2 $_w: (4) its token carries exactly [rasputin-seal-rotate]" '["rasputin-seal-rotate"]' "$(kv rotate_policies "$_t")"
			for d in policy_write sys_mounts identity_entity token_create; do
				expect "boot 2 $_w: (5) the api token is refused: $d" 403 "$(kv "deny_$d" "$_t")"
			done
			expect "boot 2 $_w: (7) the api's client leaf.key mode, owner and group" "-rw------- 0 0" "$(kv leaf_key "$_t")"
			_h="$(kv audit_hmac "$_t")"
			if [ "${_h:-0}" -gt 0 ] 2>/dev/null; then pass "boot 2 $_w: (8) audit.log holds hmac-sha256: values ($_h lines)"
			else fail "boot 2 $_w: (8) audit.log holds no hmac-sha256: value (got '${_h:-<nothing>}')"; fi
			expect "boot 2 $_w: (8) audit.log does not hold the written value" 0 "$(kv audit_value "$_t")"
			if [ "$STORE_WANT" = empty ] || [ "$MIGRATE_WANT" = yes ]; then
				expect "boot 2 $_w: (9) the outcome record says initialised" initialised "$(kv record_outcome "$_t")"
				expect "boot 2 $_w: (9) the record is this boot's, three lines" "this 3" "$(kv record_boot "$_t") $(kv record_lines "$_t")"
				expect "boot 2 $_w: (9) one rasputin-store-init: line this boot" 1 "$(kv store_init_lines "$_t")"
			else
				expect "boot 2 $_w: (9) no outcome record, the base had initialised the store" absent "$(ssh_guest "if [ -e $STORE_RECORD ]; then echo present; else echo absent; fi" 2>/dev/null | tr -d '\r')"
				expect "boot 2 $_w: (9) no rasputin-store-init: line this boot, the base had initialised the store" 0 "$(kv store_init_lines "$_t")"
			fi
			# TC-805-36: the store's provisioner (geekdojo/geekdojo-brain#805).
			# #1084: a store this image initialised gets the app-key items on
			# its first start (applied); every other run finds nothing to add.
			# #1132: so does a store rolled forward on this boot, whose first
			# start after the move-aside initialised it from this image.
			# #1173: so does a base's store when this image's provision.tsv
			# items or policy texts differ from the base's (PROV_DELTA).
			_pw=unchanged
			{ [ "$STORE_WANT" = empty ] || [ "$MIGRATE_WANT" = yes ] || [ "$PROV_DELTA" = yes ]; } && [ "$_w" = "first start" ] && _pw=applied
			expect "boot 2 $_w: (12) the provisioner's record says $_pw" "$_pw" "$(kv prov_record_outcome "$_t")"
			expect "boot 2 $_w: (12) the provisioner's record is 0600 root" "-rw------- 0 0" "$(kv prov_record_mode "$_t")"
			expect "boot 2 $_w: (12) the provisioner's record holds exactly the five contract lines" "outcome,boot_id,run_id,reason,author," "$(kv prov_record_keys "$_t")"
			expect "boot 2 $_w: (12) the provisioner's record says author=present" present "$(kv prov_record_author "$_t")"
			_pu="$(kv "prov_${_pw}_lines" "$_t")"
			if [ "${_pu:-0}" -ge 1 ] 2>/dev/null; then pass "boot 2 $_w: (12) a rasputin-store-provision: outcome=$_pw line this boot ($_pu)"
			else fail "boot 2 $_w: (12) no rasputin-store-provision: outcome=$_pw line this boot (got '${_pu:-<nothing>}')"; fi
			expect "boot 2 $_w: (12) no rasputin-store-provision: outcome=failed line this boot" 0 "$(kv prov_failed_lines "$_t")"
			# #1189: the stored author refused this image's role on the
			# first run, before the roll-forward.
			if [ "$STALE_WANT" = yes ]; then
				expect "boot 2 $_w: (12) exactly one applied or unchanged rasputin-store-provision: line with the stale reason this boot" 1 "$(kv prov_stale_lines "$_t")"
			fi
			# TC-1132-26: the roll-forward's record and state files.
			if [ "$MIGRATE_WANT" = yes ]; then
				_mw=finished
				[ "$_w" = "first start" ] && _mw=moved
				expect "boot 2 $_w: (13) the migrate record says $_mw, this boot" "$_mw this" "$(kv migrate_record_outcome "$_t") $(kv migrate_record_boot "$_t")"
				if [ "$_w" != "first start" ]; then
					expect "boot 2 $_w: (13) no commit and no aside.tar are left" "absent absent" "$(kv migrate_commit "$_t") $(kv migrate_aside "$_t")"
				fi
			else
				expect "boot 2 $_w: (13) no migrate record: nothing to roll forward" absent "$(kv migrate_record_outcome "$_t")"
			fi
		}
		# PROV_DELTA (THE BASE'S STORE STATE): does this image's
		# provision.tsv hold an item, or a policy text, the base's, read in
		# boot 1, did not.
		IMAGE_PROV="$(prov_items)"
		if [ "$(printf '%s' "$IMAGE_PROV" | head -1)" = ok ]; then
			_pn="$(prov_new_items "$BASE_PROV" "$IMAGE_PROV")"
			if [ -n "$_pn" ]; then PROV_DELTA=yes; else PROV_DELTA=no; fi
			pass "boot 2: this image's provision.tsv read; items the base lacks: $(printf '%s' "${_pn:-none}" | tr '\t\n' ' |')"
		else
			PROV_DELTA=unknown
			fail "boot 2: this image's provision.tsv or a policy it names could not be read over SSH (got '$(printf '%s' "${IMAGE_PROV:-<nothing>}" | head -1)')"
		fi
		# STALE_WANT (THE BASE'S STORE STATE, #1189): the base's store has
		# data and an author whose text differs from this image's, and this
		# image lists an app role the base's provision.tsv lacks. Read here,
		# before the roll-forward's wait, which it decides.
		STALE_WANT=no
		if [ "$STORE_WANT:$BASE_AUTHOR" = present:author ]; then
			IMAGE_AUTHOR_SUM="$(author_sum)"
			_tab=$(printf '\t')
			# prov_new_items drops its second list's first line, the "ok".
			_pr="$(prov_new_items "$BASE_PROV" "$(echo ok; printf '%s\n' "$IMAGE_PROV" | grep "^role${_tab}rasputin-app-")")"
			if [ "${#IMAGE_AUTHOR_SUM}" -ne 64 ]; then
				STALE_WANT=unknown
				fail "boot 2: this image's rasputin-author.hcl could not be read over SSH (got '${IMAGE_AUTHOR_SUM:-<nothing>}'), so whether the base's store refuses its roles is unknown"
			elif [ "$IMAGE_AUTHOR_SUM" != "$BASE_AUTHOR_SUM" ] && [ -n "$_pr" ]; then
				STALE_WANT=yes MIGRATE_WANT=yes
			fi
			[ "$STALE_WANT" = unknown ] || pass "boot 2: STALE_WANT=$STALE_WANT (author text $( [ "$IMAGE_AUTHOR_SUM" = "$BASE_AUTHOR_SUM" ] && echo equal || echo differs ), app roles the base lacks: $(printf '%s' "${_pr:-none}" | tr '\t\n' ' |'))"
		fi
		# The roll-forward's commit (TC-1132-26): the api writes it once every
		# secret is back in the new store. A migrate record of restored, failed
		# or superseded is the fact that it will not come, and ends the wait.
		if [ "$MIGRATE_WANT" = yes ]; then
			MIGRATE_DONE="test -e /var/lib/rasputin/store-migrate/commit"
			MIGRATE_LOST="grep -qxE 'outcome=(restored|failed|superseded)' /run/rasputin-store-migrate/outcome"
			_i=0
			while [ "$(guest_yes "$MIGRATE_DONE")" != yes ] && [ "$(guest_yes "$MIGRATE_LOST")" != yes ] && [ "$_i" -lt "$STORE_TRIES" ]; do
				_i=$((_i + 1)); sleep 2
			done
			if [ "$(guest_yes "$MIGRATE_DONE")" = yes ]; then
				pass "boot 2: the api rolled the base's store forward and committed after $((_i * 2))s"
			else
				fail "boot 2: the roll-forward of the base's store never committed in $((STORE_TRIES * 2))s: $(ssh_guest 'cat /run/rasputin-store-migrate/outcome; ls -A /var/lib/rasputin/store-migrate' 2>/dev/null | tr '\n' '|')"
			fi
		fi
		# The provisioner's run after this start has finished: its record
		# exists and it has no job. It runs after the store's READY, so health
		# 200 alone does not say it is done.
		_i=0
		while [ "$(guest_yes 'test -s /run/rasputin-store-provision/outcome && [ -z "$(systemctl show rasputin-store-provision.service -p Job --value)" ]')" != yes ] && [ "$_i" -lt "$STORE_TRIES" ]; do
			_i=$((_i + 1)); sleep 2
		done
		# The tune after a stale roll-forward (#1189, F-1189-21): this boot's
		# first terminal tune event in the api's journal, polled with the
		# hard try count, is the tune, logged after the roll-forward's
		# commit. Read before (10) restarts the api.
		if [ "$STALE_WANT" = yes ]; then
			TUNE_EVENT="journalctl -b -u rasputin-api.service --no-pager -o cat | grep -n -o -E 'secretstore\.cert_alias_(tuned|tune_failed)' | head -n 1"
			_i=0 _te=""
			while [ "$_i" -lt "$STORE_TRIES" ]; do
				_te="$(ssh_guest "$TUNE_EVENT" 2>/dev/null | tr -d '\r')"
				[ -n "$_te" ] && break
				_i=$((_i + 1)); sleep 2
			done
			_tc="$(ssh_guest "journalctl -b -u rasputin-api.service --no-pager -o cat | grep -n -F 'secretstore.migrate_committed' | head -n 1 | cut -d: -f1" 2>/dev/null | tr -d '\r')"
			if [ -z "$_te" ]; then
				fail "boot 2: in $((STORE_TRIES * 2))s the api logged no secretstore.cert_alias_tuned or secretstore.cert_alias_tune_failed after the stale roll-forward"
			elif [ "${_te#*:}" = secretstore.cert_alias_tuned ] && [ -n "$_tc" ] && [ "$_tc" -lt "${_te%%:*}" ] 2>/dev/null; then
				pass "boot 2: the first terminal tune event is secretstore.cert_alias_tuned (journal line ${_te%%:*}), after secretstore.migrate_committed (line $_tc)"
			else
				fail "boot 2: want the first terminal tune event to be secretstore.cert_alias_tuned after secretstore.migrate_committed, got '$_te' with the commit at line '${_tc:-<none>}'"
			fi
		fi
		S1="$(store_checks)"
		assert_store "first start" "$S1"
		# (10) A second start, pulled by the api: the store is stopped and the
		# api restarted, so its Wants= starts the store again. Nothing above
		# may change, and the record must be the same bytes.
		ssh_guest 'systemctl stop openbao.service; systemctl restart rasputin-api.service' >/dev/null 2>&1
		_i=0
		while [ "$(guest_yes "BAO_ADDR=https://127.0.0.1:8200 bao status -ca-cert=$STORE_CA -client-cert=$API_LEAF.pem -client-key=$API_LEAF.key")" != yes ] && [ "$_i" -lt "$STORE_TRIES" ]; do
			_i=$((_i + 1)); sleep 2
		done
		S2="$(store_checks)"
		assert_store "api-pulled second start" "$S2"
		expect "boot 2: (10) the record is unchanged by the second start" "$(kv record_sum "$S1")" "$(kv record_sum "$S2")"
		if [ "$STORE_WANT" = empty ] || [ "$MIGRATE_WANT" = yes ]; then SELFINIT_WANT=1; else SELFINIT_WANT=0; fi
		expect "boot 2: (10) the api-pulled start ran no self-init ($SELFINIT_WANT '$SELFINIT_LINE' this boot, base: $BASE_STATE)" "$SELFINIT_WANT" \
			"$(ssh_guest "journalctl -b -u openbao.service --no-pager -o cat | grep -c '$SELFINIT_LINE'" 2>/dev/null | tr -d '\r')"
		# (11) The listener and the TLS refusals still hold.
		expect "boot 2: the store's MainPID runs as uid 990" 990 \
			"$(ssh_guest 'p=$(systemctl show openbao.service -p MainPID --value); awk "/^Uid:/ { print \$2 }" /proc/$p/status' 2>/dev/null)"
		expect "boot 2: bao's only LISTEN socket" 127.0.0.1:8200 \
			"$(ssh_guest 'p=$(systemctl show openbao.service -p MainPID --value); cat /proc/$p/net/tcp /proc/$p/net/tcp6; ls -l /proc/$p/fd' 2>/dev/null | bao_listeners | tr '\n' ' ' | sed 's/ $//')"
		# The refusals. Under TLS 1.3 bao's client reports the store's refusal
		# as an alert, a failed write or an HTTP/2 setup failure, by timing
		# (F-756-16), so its words are not the fact. The fact is the store's own
		# "http: TLS handshake error" line naming the reason, read by
		# test/lib/tls-refusal.sh on the guest from a cursor taken before the
		# attempt; the SSH call's timeout is its deadline. With it: rc=1, no
		# HTTP status, and no connection refusal.
		ssh_guest "umask 077 && cat >$GUEST_PKI/tls-refusal.sh" <"$HERE/lib/tls-refusal.sh" \
			|| fail "boot 2: could not copy test/lib/tls-refusal.sh to the guest"
		for c in "no client certificate|provide a certificate|" \
			"the controlplane CA's client leaf|certificate signed by unknown authority|-client-cert=$GUEST_PKI/mesh-client.pem -client-key=$GUEST_PKI/mesh-client.key" \
			"the server leaf as a client|certificate specifies an incompatible key usage|-client-cert=$STORE_LEAF.pem -client-key=$STORE_LEAF.key"; do
			_who=${c%%|*}; _rest=${c#*|}; _why=${_rest%%|*}; _args=${_rest#*|}
			ST="$(ssh_guest "BAO_ADDR=https://127.0.0.1:8200 sh $GUEST_PKI/tls-refusal.sh openbao.service '$_why' bao status -ca-cert=$STORE_CA $_args" 2>/dev/null | tr -d '\r')"
			_client=$(printf '%s\n' "$ST" | sed -n 's/^client: //p')
			_line=$(printf '%s\n' "$ST" | sed -n 's/^journal: //p')
			case "$_line" in *"http: TLS handshake error from 127.0.0.1:"*"$_why"*) _logged=1 ;; *) _logged=0 ;; esac
			case "$_client" in *"Code: "*|*"onnection refused"*) _client_ok=0 ;; *"|rc=1") _client_ok=1 ;; *) _client_ok=0 ;; esac
			if [ "$_logged" = 1 ] && [ "$_client_ok" = 1 ]; then
				pass "boot 2: bao status with $_who is refused in the TLS handshake: the store logged '$_line'; the client got no HTTP status (rc=1)"
			else
				fail "boot 2: bao status with $_who: want the store's 'http: TLS handshake error … $_why' line, rc=1, no HTTP status and no connection refusal, got: $(printf '%s' "${ST:-<nothing; the SSH call ended with no output within ${SSH_CALL_TIMEOUT:-120}s>}" | tr '\n' '|')"
			fi
		done
		expect "boot 2: the store's memory.events oom_kill" 0 \
			"$(ssh_guest 'awk "\$1 == \"oom_kill\" { print \$2 }" /sys/fs/cgroup$(systemctl show openbao.service -p ControlGroup --value)/memory.events' 2>/dev/null)"
		AR="$(ssh_guest '/usr/lib/rasputin/atrest/rasputin-atrest-audit.sh -q' 2>/dev/null | tr -d '\r' | grep '^rasputin-atrest: ' | tail -1)"
		case "$AR" in
			"rasputin-atrest: PASS checked="[1-9]*) pass "boot 2: the at-rest audit with the store active ($AR)" ;;
			*) fail "boot 2: the at-rest audit with the store active: want 'rasputin-atrest: PASS checked=N' with N > 0, got '${AR:-<nothing>}'" ;;
		esac
		# The token scan (TC-804-22, F-804-03): every regular file on the
		# persistent partition, binary files included, but the container image
		# stores (the reason is in store-guest-checks.sh), and every boot's
		# journal, for both token shapes and this run's own tokens and value.
		# Zero is the pass; the control shows the shape matches real tokens.
		SC="$(ssh_guest "OUT=$GUEST_PKI/out ROTATE_LEAF=$GUEST_PKI/rotate sh $GUEST_PKI/store-guest-checks.sh scan" 2>/dev/null | tr -d '\r')"
		printf '%s\n' "$SC" | sed 's/^/    scan: /'
		expect "boot 2: the scan ran to its end, not cut off by the SSH call's ${SSH_CALL_TIMEOUT:-120}s limit" yes "$(kv scan_done "$SC")"
		expect "boot 2: the guest's grep reads binary files as text" ok "$(kv grep_a "$SC")"
		expect "boot 2: the scan has both tokens and the written value" 3 "$(kv needles "$SC")"
		expect "boot 2: control: the OpenBao token shape matches both tokens" 2 "$(kv control_bao_shape "$SC")"
		_files="$(kv files "$SC")"
		if [ "${_files:-0}" -gt 0 ] 2>/dev/null; then pass "boot 2: the scan read $_files files under /var/lib/rasputin"
		else fail "boot 2: the scan read no file under /var/lib/rasputin (got '${_files:-<nothing>}')"; fi
		expect "boot 2: TC-804-22 no token shape or test token in any file under /var/lib/rasputin" \
			"files_vault_shape=0 files_bao_shape=0 files_exact=0" "$(printf '%s\n' "$SC" | grep '^files_vault_shape=')"
		expect "boot 2: TC-804-22 no token shape or test token in the journal, every boot" \
			"journal_vault_shape=0 journal_bao_shape=0 journal_exact=0" "$(printf '%s\n' "$SC" | grep '^journal_vault_shape=')"
		# The role gate on the image (TC-756-22, TC-756-23).
		ROLE=/var/lib/rasputin/role.controlplane
		# PID 1 logs to the journal for this step, as it does on a booted image.
		# On arm64 the harness boots with systemd.log_target=kmsg (arm64_load_slot),
		# and a PID 1 line sent through kmsg reaches journald with no UNIT= field,
		# so `journalctl -u` can never name it (F-756-13). The image has busctl and
		# no systemd-analyze. `journalctl --sync` returns once journald has stored
		# every line already sent, so each count is read after its fact.
		PID1_LOG="org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager LogTarget"
		_target="$(ssh_guest "busctl get-property $PID1_LOG" 2>/dev/null | tr -d '\r' | sed -n 's/^s "\(.*\)"$/\1/p')"
		# Without the old target there is nothing to restore it to (F-756-17).
		[ -n "$_target" ] || fail "boot 2: role marker moved aside: could not read PID 1's LogTarget with busctl, so the step cannot restore it"
		ssh_guest "busctl set-property $PID1_LOG s journal-or-kmsg" >/dev/null 2>&1
		expect "boot 2: role marker moved aside: PID 1 logs to the journal for the step (was ${_target:-?})" 's "journal-or-kmsg"' \
			"$(ssh_guest "busctl get-property $PID1_LOG" 2>/dev/null | tr -d '\r')"
		_before="$(ssh_guest "journalctl --sync && journalctl -b -u openbao.service --no-pager -o cat | grep -c 'ConditionPathExists=$ROLE'" 2>/dev/null)"
		ssh_guest "mv $ROLE $ROLE.smoke-aside && systemctl restart openbao.service" >/dev/null 2>&1
		expect "boot 2: role marker moved aside: openbao.service ConditionResult and ActiveState" "no inactive" \
			"$(ssh_guest 'echo $(systemctl show openbao.service -p ConditionResult --value) $(systemctl show openbao.service -p ActiveState --value)' 2>/dev/null)"
		_after="$(ssh_guest "journalctl --sync && journalctl -b -u openbao.service --no-pager -o cat | grep -c 'ConditionPathExists=$ROLE'" 2>/dev/null)"
		if [ "${_after:-0}" -gt "${_before:-0}" ] 2>/dev/null; then
			pass "boot 2: role marker moved aside: the journal names ConditionPathExists=$ROLE"
		else
			fail "boot 2: role marker moved aside: no new journal line names ConditionPathExists=$ROLE (before ${_before:-?}, after ${_after:-?})"
		fi
		if [ -n "$_target" ]; then
			ssh_guest "busctl set-property $PID1_LOG s $_target" >/dev/null 2>&1
			expect "boot 2: role marker moved aside: PID 1's log target is restored to $_target" "s \"$_target\"" \
				"$(ssh_guest "busctl get-property $PID1_LOG" 2>/dev/null | tr -d '\r')"
		fi
		expect "boot 2: role marker moved aside: nothing runs bao (pidof bao)" rc=1 "$(ssh_guest 'pidof bao; echo rc=$?' 2>/dev/null)"
		expect "boot 2: role marker moved aside: no LISTEN socket on port 8200" "" \
			"$(ssh_guest 'cat /proc/net/tcp /proc/net/tcp6' 2>/dev/null | listening_sockets | grep ':8200$')"
		ssh_guest "mv $ROLE.smoke-aside $ROLE && systemctl restart openbao.service" >/dev/null 2>&1
		expect "boot 2: role marker restored: openbao.service is active again" active \
			"$(ssh_guest 'systemctl show openbao.service -p ActiveState --value' 2>/dev/null)"
		ssh_guest "rm -rf $GUEST_PKI" >/dev/null 2>&1
	fi
	if ! ssh_guest 'systemctl is-active docker' >/dev/null 2>&1; then
		ssh_guest 'journalctl -b -u docker --no-pager | tail -15' 2>&1 | sed 's/^/    docker: /'
	fi
	# Roll back without committing.
	if [ "$ARCH" = amd64 ]; then
		ssh_guest 'rauc status mark-bad booted' 2>&1 | sed 's/^/    rauc: /'
	fi
	status_record_end 2
	poweroff_guest
else
	status_record_end 2
	fail "the updated slot did not come up"
fi

# ----------------------------------------------------------- 3: rollback --
echo "== boot 3: rollback"
if [ "$ARCH" = arm64 ]; then
	ALL_PART="$(autoboot_part all)"
	expect "the uncommitted trial leaves normal boot on partition 2" 2 "$ALL_PART"
	expect "slot A's boot partition is untouched by the update" "$A_BOOT_BEFORE" "$(part_hash "$DISK" 2)"
	arm64_load_slot "${ALL_PART:-2}"
fi
# TC-01's record again on a CF-3 leg whose operator boot 1 made, from before
# boot 3's QEMU: first run stays closed on the old slot after the fallback
# too (#1152, F-1152-06).
status_record_start 3
if boot 3; then
	expect "boot 3: running slot" A "$(cmdline_slot)"
	expect "boot 3: running kernel is slot A's own" "$OLD_ID" "$(running_id)"
	expect "boot 3: image version" "$OLD_VERSION" "$(ssh_guest 'cat /etc/rasputin/image-version' 2>/dev/null)"
	expect "boot 3: docker active" active "$(ssh_guest 'systemctl is-active docker' 2>/dev/null)"
	expect "boot 3: docker0 exists" yes "$(guest_yes 'ip link show docker0')"
	# TC-03 (#1012): the old slot's console still knows the pre-update
	# operator after the move, and first run stays closed there.
	if [ "$BASE_CEREMONY" = old ] && api_https_wait; then
		if signin legacy-sign-in; then
			pass "boot 3: the pre-update operator $OPERATOR signed in on the old slot, and /api/auth/me named it"
		else
			fail "boot 3: the pre-update operator $OPERATOR could not sign in on the old slot: $SIGNIN_WHY"
		fi
		rm -f "$WORK/status-boot3.json"
		_code=$(status_fetch "$WORK/status-boot3.json")
		expect "boot 3: GET /api/auth/status says hasUsers:true" "200 true" \
			"$_code $(jq -r '.hasUsers' "$WORK/status-boot3.json" 2>/dev/null)"
		rm -f "$WORK/status-boot3.json"
		expect "boot 3: GET /api/restore/candidates is refused, an operator exists" 409 \
			"$(curl -s -o /dev/null -w '%{http_code}' --connect-to "${CONSOLE_HOST}:443:127.0.0.1:${HTTPS_PORT}" \
				--cacert "$WORK/operator/mesh-ca.pem" --max-time 5 "https://${CONSOLE_HOST}/api/restore/candidates" || true)"
	fi
	# The identity version gate on the old slot after the fallback (#1009):
	# its record is what the base's, the update's and the copy's versions
	# say it must be; restored leaves the set-aside copy and the base's marker.
	cf3_gate_boot3 || die "$CF3_WHY"
	cf3_boot3_record
	# The CF-3 operator signs in on the old slot after mark-bad and GRUB's
	# fallback (#1152). api_https_wait fails the run itself.
	cf3_signin_again 3
	status_record_end 3
	poweroff_guest
else
	status_record_end 3
	fail "slot A did not come back after the rollback"
fi

# No key material from the store harness on any console (TC-756-24): no PEM
# private-key text, and no line of any key file's base64. Each line is a
# pattern file for grep -f, so no value is printed or put on a command line.
if [ -d "$WORK/store-pki" ]; then
	_pem="$(cat "$WORK"/console-*.log 2>/dev/null | grep -c 'PRIVATE KEY')"
	_hits=0
	for k in "$WORK"/store-pki/*.key; do
		[ -f "$k" ] || continue
		grep -v '^-----' "$k" | while IFS= read -r _l; do
			printf '%s\n' "$_l" >"$WORK/store-pki/needle"
			if cat "$WORK"/console-*.log 2>/dev/null | grep -q -F -f "$WORK/store-pki/needle"; then echo hit; fi
		done
	done >"$WORK/store-pki/hits"
	_hits="$(grep -c hit "$WORK/store-pki/hits")"
	expect "the consoles hold no PEM private-key text and no line of the harness's keys (counts)" "0 0" "$_pem $_hits"
fi

# No secret of the operator's in the run's artifacts (#967): every needle the
# sign-in client held, looked for in the logs CI uploads ($WORK/*.log), every
# other entry in $WORK excluded. Reading nothing is a failure, not a pass.
console_scan() {
	set --
	for _e in "$WORK"/*; do
		case "$_e" in *.log) ;; *) set -- "$@" "$_e" ;; esac
	done
	_cs=$(scan_tree "$WORK" "$WORK/operator/needles" "$@")
	case $? in
		0) pass "the run's logs hold none of the operator's secrets ($(printf '%s' "$_cs" | tr '\n' ' '))" ;;
		1) fail "the run's logs hold a secret of the operator's ($(printf '%s' "$_cs" | tr '\n' ' '))" ;;
		*) fail "the scan of the run's logs for the operator's secrets read nothing: $(printf '%s' "$_cs" | tr '\n' ' ')" ;;
	esac
}
# Whenever the sign-in client saved a secret (legacy-register, or the CF-3
# create-account, even when a later step failed), its needles are scanned for.
needles_scan

echo "== consoles: $WORK/console-{0,1,2,3}.log"
if [ "$FAILS" -gt 0 ]; then
	echo "update-smoke ($ARCH, from $OLD_VERSION): $FAILS assertion(s) failed"
	exit 1
fi
echo "update-smoke ($ARCH, from $OLD_VERSION): all assertions passed"
