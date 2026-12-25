#!/bin/bash
# Drives the real vzbeam against real macOS VMs. Run with no arguments for usage.
set -uo pipefail

REPO=$(cd "$(dirname "$0")/../../.." >/dev/null && pwd -P)
export VZBEAM_HOME=${VZBEAM_HOME:-$HOME/.local/share/vzbeam}
ROOT=$VZBEAM_HOME/.verify
BUILD=$ROOT/build
MIN_FREE_GB=20
MIN_FREE_GB_FULL=60

usage() {
  cat <<USAGE
usage: verify.sh <command>
  build             build this checkout's CLI and sidecar into \$VZBEAM_HOME/.verify/build
  doctor            read-only: can a VM be driven now, with a current build?
  vzb <args...>     run the verification build of vzbeam
  quick <base>      clone a set-up macOS 27 base, use it like a user, delete the clone
  recovery <base>   failed setup, Ctrl-C during setup, reruns, kill
  full <build-id>   restore that image with \`new --config\`, then quick and recovery on it
  cleanup <run-id>  delete the VMs of a run that could not clean up after itself
Evidence stays in \$VZBEAM_HOME/.verify/runs/<run-id>/transcript.log
USAGE
}

say() { printf '%s\n' "$*"; }
die() { printf 'verify: %s\n' "$*" >&2; exit 1; }

# --- build ------------------------------------------------------------------
fingerprint() {
  (cd "$REPO" && git ls-files -co --exclude-standard lib swift mix.exs mix.lock |
    while IFS= read -r f; do [ -f "$f" ] && shasum -a 256 "$f"; done | shasum -a 256 | cut -c1-16)
}

# `mise x` can reset VZBEAM_HOME, so it is set again inside.
in_toolchain() {
  if command -v mise >/dev/null; then
    (cd "$REPO" && command mise x -- env "$@")
  else
    (cd "$REPO" && env "$@")
  fi
}

cmd_build() {
  mkdir -p "$BUILD"
  rm -f "$BUILD/fingerprint"
  local print; print=$(fingerprint)
  in_toolchain mix deps.get >/dev/null || die "mix deps.get failed"
  in_toolchain mix escript.build || die "escript build failed"
  cp "$REPO/vzbeam" "$BUILD/vzbeam.escript" || die "no escript was built"
  # vz.build installs to $VZBEAM_HOME/bin, which other vzbeam builds on this Mac use.
  in_toolchain VZBEAM_HOME="$BUILD" mix vz.build || die "sidecar build failed"
  in_toolchain sh -c 'command -v escript' | tail -1 >"$BUILD/escript-path"
  printf '%s\n' "$print" >"$BUILD/fingerprint"
  say "built $print"
}

vzb() {
  VZBEAM_VZ=$BUILD/bin/vz "$(cat "$BUILD/escript-path")" "$BUILD/vzbeam.escript" "$@"
}

# --- doctor -----------------------------------------------------------------
# Restores hold a slot too, but `vzbeam ls` does not list them yet.
macos_slots_used() {
  local running restoring
  running=$(vzb ls | awk '$2 == "running" && !/OpenBSD/' | wc -l)
  restoring=$(pgrep -f '/vz restore ' | wc -l)
  echo $((running + restoring))
}

# shellcheck disable=SC2319 # each row reports the condition before it
cmd_doctor() {
  local need_gb=${1:-$MIN_FREE_GB} bad=0 v
  row() { if [ "$1" = 0 ]; then say "ok    $2"; else say "FAIL  $2"; bad=1; fi; }

  v=$(sw_vers -productVersion)
  [ "${v%%.*}" -ge 27 ] && [ "$(uname -m)" = arm64 ]; row $? "host is Apple silicon on macOS $v (needs 27+)"
  [ -d "$VZBEAM_HOME" ]; row $? "home exists: $VZBEAM_HOME"
  v=$(df -g "$VZBEAM_HOME" 2>/dev/null | awk 'NR == 2 { print $4 }')
  [ "${v:-0}" -ge "$need_gb" ]; row $? "${v:-0} GB free (needs $need_gb)"
  [ -f "$BUILD/fingerprint" ] && [ "$(cat "$BUILD/fingerprint")" = "$(fingerprint)" ]
  row $? "build matches this checkout (else: verify.sh build)"

  if [ -f "$BUILD/escript-path" ] && [ -x "$BUILD/bin/vz" ]; then
    vzb ls >/dev/null 2>&1; row $? "vzbeam runs"
    v=$(macos_slots_used)
    [ "$v" -lt 2 ]; row $? "$v of 2 macOS VM slots in use"
    v=$(vzb ls | awk '$1 ~ /^verify-/ { print $1 }' | xargs)
    [ -z "$v" ] || say "note  VMs of other verify runs: $v"
  else
    row 1 "vzbeam runs (no build)"
  fi
  return $bad
}

# --- one run ----------------------------------------------------------------
start_run() {
  cmd_doctor "$1" || die "not ready to drive a VM"
  RUN_ID=verify-$(date +%m%d%H%M%S)-$$
  RUN=$ROOT/runs/$RUN_ID
  TMP=$ROOT/tmp/$RUN_ID
  mkdir -p "$RUN" "$TMP"
  chmod 700 "$TMP"
  LOG=$RUN/transcript.log
  PASSWORD=vfy-$(uuidgen)
  T0=$(date +%s)
  {
    echo "run $RUN_ID, build $(cat "$BUILD/fingerprint"), commit $(git -C "$REPO" rev-parse --short HEAD)"
    sw_vers
  } >"$LOG"
  trap 'finish $?' EXIT
  trap 'exit 130' INT TERM
  say "run $RUN_ID"
}

finish() {
  local status=$1
  trap - EXIT INT TERM
  if grep -qF "$PASSWORD" "$LOG"; then
    status=1; say "FAIL  the account password appears in $LOG" | tee -a "$LOG"
  fi
  delete_vms "$RUN_ID" || status=1
  if [ "$status" = 0 ]; then say "PASS  $(($(date +%s) - T0))s" | tee -a "$LOG"
  else say "FAIL  exit $status" | tee -a "$LOG"; fi
  say "evidence: $LOG"
  exit "$status"
}

# Only names this run wrote down, and only with its own prefix.
delete_vms() {
  local id=$1 name left=0
  while IFS= read -r name; do
    case $name in "$id"-?*) ;; *) continue ;; esac
    if [ -d "$VZBEAM_HOME/$name" ]; then
      vzb kill "$name" >/dev/null 2>&1
      vzb rm "$name" >/dev/null 2>&1
    fi
    rm -rf "${VZBEAM_HOME:?}/$name.pending"
    [ ! -e "$VZBEAM_HOME/$name" ] || { say "FAIL  could not delete $name"; left=1; }
  done < <(cat "$ROOT/runs/$id/vms" 2>/dev/null)
  rm -rf "${ROOT:?}/tmp/$id"
  return $left
}

cmd_cleanup() {
  [[ ${1:-} =~ ^verify-[0-9]+-[0-9]+$ ]] || die "usage: verify.sh cleanup <run-id>"
  [ -d "$ROOT/runs/$1" ] || die "no such run: $1"
  delete_vms "$1" && say "cleaned $1; evidence kept in $ROOT/runs/$1"
}

vm() { # vm <suffix>: record a VM name before it is created
  VM=$RUN_ID-$1
  echo "$VM" >>"$RUN/vms"
}

fail() { say "FAIL  $*" | tee -a "$LOG"; exit 1; }

# expect_exit <status> <label> <command...>: OUT holds stdout and stderr.
expect_exit() {
  local want=$1 label=$2 got start; shift 2
  start=$(date +%s)
  printf '\n## %s\n$ %s\n' "$label" "$*" >>"$LOG"
  "$@" >"$TMP/out" 2>&1 </dev/null
  got=$?
  OUT=$(cat "$TMP/out")
  cat "$TMP/out" >>"$LOG"
  echo "[exit $got, $(($(date +%s) - start))s]" >>"$LOG"
  [ "$got" = "$want" ] || { tail -5 "$TMP/out"; fail "$label: exit $got, expected $want"; }
  say "ok    $label ($(($(date +%s) - start))s)"
}

contains() { case $OUT in *"$1"*) ;; *) fail "output lacks: $1" ;; esac; }
status_of() { vzb ls | awk -v n="$1" '$1 == n { print $2 }'; }
expect_status() {
  local got; got=$(status_of "$1")
  [ "$got" = "$2" ] || fail "$1 is ${got:-gone}, expected $2"
  echo "[ls: $1 is $2]" >>"$LOG"
}

guest_ready() {
  local end=$(($(date +%s) + 120))
  until vzb ssh "$1" -- true 2>/dev/null; do
    [ "$(date +%s)" -lt "$end" ] || { echo "no SSH login within 120s"; return 1; }
    sleep 1
  done
}

base_user() { plutil -extract sshUser raw "$VZBEAM_HOME/$1/config.json"; }

require_base() {
  [ -n "${1:-}" ] || die "name a base: a stopped macOS 27 VM made with \`new --config\`"
  [ -f "$VZBEAM_HOME/$1/config.json" ] || die "no such VM: $1"
  [ "$(plutil -extract guestOS raw "$VZBEAM_HOME/$1/config.json")" = macos ] || die "$1 is not a macOS VM"
  base_user "$1" >/dev/null 2>&1 || die "$1 stores no SSH user; it was not set up by \`new --config\`"
}

write_config() { # write_config <image> <user>; the setup script is $TMP/setup.sh
  (umask 077; cat >"$TMP/base.json") <<JSON
{"image": "$1", "cpu": 4, "memGb": 8, "diskGb": 64,
 "user": {"name": "$2", "password": "$PASSWORD"}, "setup": "setup.sh"}
JSON
}

setup_script() { printf '#!/bin/sh\n%s\n' "$1" >"$TMP/setup.sh"; }

# --- journeys ---------------------------------------------------------------
journey_quick() {
  local base=$1 user; user=$(base_user "$base")
  vm quick; local n=$VM
  expect_exit 0 "clone $base" vzb new "$n" "$base"
  expect_exit 0 "resize the clone" vzb set "$n" --cpu 4 --mem-gb 8
  write_config unused "$user"
  setup_script "echo ran-\$(whoami) >>\"\$HOME/$RUN_ID.log\"; echo setup-output"
  expect_exit 0 "provision reruns setup on a set-up VM" vzb provision "$n" --config "$TMP/base.json"
  contains setup-output
  expect_status "$n" stopped

  mkdir "$TMP/share"; echo from-host >"$TMP/share/host.txt"
  expect_exit 0 "boot with a shared folder" vzb run "$n" --share "src=$TMP/share"
  expect_exit 0 "SSH answers" guest_ready "$n"
  expect_status "$n" running
  expect_exit 0 "the setup script ran once as $user" vzb ssh "$n" -- "cat $RUN_ID.log"
  [ "$OUT" = "ran-$user" ] || fail "setup log is: $OUT"
  expect_exit 0 "guest is macOS with 4 CPUs and sudo" vzb ssh "$n" -- 'sw_vers -productName; sysctl -n hw.ncpu; sudo -n whoami'
  [ "$OUT" = "macOS
4
root" ] || fail "guest reports: $OUT"
  expect_exit 0 "no setup script left in the guest" vzb ssh "$n" -- 'ls -A | grep -c vzbeam-setup || true'
  [ "$OUT" = 0 ] || fail "$OUT setup files left"
  expect_exit 7 "ssh passes on the guest's exit status" vzb ssh "$n" -- 'exit 7'
  expect_exit 0 "guest mounts and writes the share" vzb ssh "$n" -- \
    'mkdir -p src && mount_virtiofs src src && cat src/host.txt && echo from-guest >src/guest.txt'
  contains from-host
  expect_exit 0 "host sees the guest's file" cat "$TMP/share/guest.txt"
  contains from-guest

  expect_exit 0 "graceful stop" vzb stop "$n"
  expect_status "$n" stopped
  expect_exit 0 "delete the clone" vzb rm "$n"
  [ ! -e "$VZBEAM_HOME/$n" ] || fail "$n is still on disk"
}

journey_recovery() {
  local base=$1 user; user=$(base_user "$base")
  vm recovery; local n=$VM
  expect_exit 0 "clone $base" vzb new "$n" "$base"
  expect_exit 0 "resize the clone" vzb set "$n" --cpu 4 --mem-gb 8
  write_config unused "$user"

  setup_script 'echo about-to-fail; exit 7'
  expect_exit 7 "a failing setup script gives its exit status" vzb provision "$n" --config "$TMP/base.json"
  contains about-to-fail
  contains "exited with status 7"
  expect_status "$n" running

  setup_script "echo start >>\"\$HOME/$RUN_ID.log\"; echo setup-started; sleep 20; echo end >>\"\$HOME/$RUN_ID.log\""
  expect_exit 0 "Ctrl-C in a terminal during setup" press_ctrl_c "$n"
  expect_status "$n" running
  [ ! -e "$VZBEAM_HOME/$n/provision.json" ] || fail "provision.json, with the password, was left behind"
  expect_exit 1 "a rerun is refused while the first setup still runs" vzb provision "$n" --config "$TMP/base.json"
  contains "an earlier setup run is still going"
  expect_exit 0 "the first setup ends" first_setup_ended "$n"
  expect_exit 0 "a rerun then finishes" vzb provision "$n" --config "$TMP/base.json"
  expect_status "$n" stopped

  expect_exit 0 "boot" vzb run "$n"
  expect_exit 0 "SSH answers" guest_ready "$n"
  expect_exit 0 "the two setups did not overlap" vzb ssh "$n" -- "xargs <$RUN_ID.log"
  [ "$OUT" = "start end start end" ] || fail "setup log is: $OUT"
  expect_exit 0 "kill" vzb kill "$n"
  expect_status "$n" stopped
  expect_exit 0 "delete the clone" vzb rm "$n"
}

# A pty, so ^C reaches vzbeam and ssh the way a terminal sends it.
press_ctrl_c() {
  VZBEAM_VZ=$BUILD/bin/vz /usr/bin/expect -f - \
    "$(cat "$BUILD/escript-path")" "$BUILD/vzbeam.escript" provision "$1" --config "$TMP/base.json" <<'EXPECT'
set timeout 60
spawn -noecho {*}$argv
expect {
  "setup-started" {}
  timeout { puts "setup never started"; exit 3 }
  eof { puts "vzbeam ended before setup started"; exit 3 }
}
send "\003"
set timeout 10
expect {
  eof {}
  timeout { puts "vzbeam still runs 10s after Ctrl-C"; exit 4 }
}
EXPECT
}

first_setup_ended() {
  local end=$(($(date +%s) + 60))
  until vzb ssh "$1" -- "grep -q end $RUN_ID.log"; do
    [ "$(date +%s)" -lt "$end" ] || return 1
    sleep 1
  done
}

journey_restore() {
  local image=$1
  setup_script "echo ran-\$(whoami) >>\"\$HOME/restore.log\""
  vm reserved
  write_config "$image" daemon
  expect_exit 2 "an account name macOS rejects fails before the restore" vzb new "$VM" --config "$TMP/base.json"
  contains "macOS rejects the account"
  [ ! -e "$VZBEAM_HOME/$VM" ] || fail "$VM was created"
  vm base; RESTORED=$VM
  write_config "$image" verifier
  say "      restoring; this takes several minutes"
  expect_exit 0 "new --config, untouched, from restore image to base" vzb new "$RESTORED" --config "$TMP/base.json"
  expect_status "$RESTORED" stopped
  [ "$(base_user "$RESTORED")" = verifier ] || fail "the SSH user was not stored"
  [ ! -e "$VZBEAM_HOME/$RESTORED/provision.json" ] || fail "provision.json was left behind"
}

# --- main -------------------------------------------------------------------
cmd=${1:-}; [ $# -eq 0 ] || shift
case $cmd in
  build) cmd_build ;;
  doctor) cmd_doctor ;;
  vzb) vzb "$@" ;;
  quick) require_base "${1:-}"; start_run $MIN_FREE_GB; journey_quick "$1" ;;
  recovery) require_base "${1:-}"; start_run $MIN_FREE_GB; journey_recovery "$1" ;;
  full)
    [ -n "${1:-}" ] || die "name a restore image, such as a build id from: verify.sh vzb images"
    start_run $MIN_FREE_GB_FULL
    journey_restore "$1"; journey_quick "$RESTORED"; journey_recovery "$RESTORED" ;;
  cleanup) cmd_cleanup "${1:-}" ;;
  *) usage; exit 2 ;;
esac
