#!/usr/bin/env bash
# shellcheck disable=SC2329  # step functions are called by name through run_step
# Scripted mount smoke test for DroidMount.
# Mounts one Android emulator's /sdcard through bin/adbfs (FUSE-T) and checks
# each step against adb as ground truth. Removes its own mount, daemon and phone folder.
#
# Usage: ANDROID_SERIAL=emulator-5570 tests/smoke.sh   (run ./build.sh first)
#   Refuses a serial that is not emulator-<n> unless SMOKE_ALLOW_DEVICE=1.
#   Not part of tool/ci.sh: it needs a running emulator.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ADBFS="$ROOT/bin/adbfs"
MOUNT_SH="$ROOT/scripts/mount.sh"
PHONE_DIR="/sdcard/Download/smoke-$$"
MOUNT_WAIT_S=20
UPDATE_WAIT_S=35
BIG_BYTES=20971520

if [ -z "${ANDROID_SERIAL:-}" ]; then
  echo "usage: ANDROID_SERIAL=emulator-<n> $0   (SMOKE_ALLOW_DEVICE=1 allows a non-emulator serial)" >&2
  exit 2
fi
if ! [[ "$ANDROID_SERIAL" =~ ^emulator-[0-9]+$ ]] && [ "${SMOKE_ALLOW_DEVICE:-0}" != 1 ]; then
  echo "refusing serial '$ANDROID_SERIAL': not emulator-<n> (set SMOKE_ALLOW_DEVICE=1 to override)" >&2
  exit 2
fi
[ -x "$ADBFS" ] || { echo "bin/adbfs missing: run ./build.sh first" >&2; exit 2; }

ADB="${ADB:-}"
if [ -z "$ADB" ]; then
  for c in "$(command -v adb 2>/dev/null)" "$HOME/Library/Android/sdk/platform-tools/adb" /opt/homebrew/bin/adb; do
    if [ -n "$c" ] && [ -x "$c" ]; then ADB="$c"; break; fi
  done
fi
[ -n "$ADB" ] || { echo "adb not found (PATH, ~/Library/Android/sdk/platform-tools, /opt/homebrew/bin)" >&2; exit 2; }
export ADB

adb_sh() { "$ADB" -s "$ANDROID_SERIAL" shell "$1" 2>/dev/null | tr -d '\r'; }

if [ "$("$ADB" -s "$ANDROID_SERIAL" get-state 2>/dev/null)" != device ]; then
  echo "device $ANDROID_SERIAL is not attached (adb get-state)" >&2
  exit 2
fi
if [ "$(adb_sh "if [ -d /sdcard/Download ]; then echo DL_OK; fi")" != DL_OK ]; then
  echo "$ANDROID_SERIAL has no /sdcard/Download" >&2
  exit 2
fi

TMP="$(mktemp -d)" || exit 2
SRC_SMALL="$TMP/small.src"
SRC_BIG="$TMP/big.src"
DAEMON_LOG="$TMP/daemon.log"
PASS=0
FAILS=0
REASON=""
MNT=""
MNT_REAL=""
M=""
DAEMON_PID=""
PHONE_USED=0
CLEANED=0

emit() { # emit <ok|FAIL> <label> [detail]
  printf '%-5s %s%s\n' "$1" "$2" "${3:+ ($3)}"
}

err1() { head -n 1 "$TMP/err" 2>/dev/null; }

phone_pull() { "$ADB" -s "$ANDROID_SERIAL" pull "$1" "$2" >/dev/null 2>&1; }

# alive PID: true if PID exists and is not a zombie.
alive() {
  local s
  s="$(ps -o stat= -p "$1" 2>/dev/null | tr -d ' ')"
  [ -n "$s" ] && [ "${s#Z}" = "$s" ]
}

run_step() { # run_step <n> <name> <function>
  local n="$1" name="$2" fn="$3" rc
  REASON=""
  "$fn"
  rc=$?
  if [ "$rc" -eq 0 ]; then
    PASS=$((PASS + 1))
    emit ok "$n $name"
  else
    FAILS=$((FAILS + 1))
    emit FAIL "$n $name" "$REASON"
  fi
}

wait_mount() {
  local i
  for ((i = 0; i < MOUNT_WAIT_S; i++)); do
    if mount | grep -qF "$MNT_REAL" && ls "$MNT" >/dev/null 2>&1; then return 0; fi
    alive "$DAEMON_PID" || return 1
    sleep 1
  done
  return 1
}

s1_mkdir() {
  { mkdir "$M"; } 2>"$TMP/err" || { REASON="mkdir: $(err1)"; return 1; }
  [ "$(adb_sh "if [ -d '$PHONE_DIR' ]; then echo DIR_OK; fi")" = DIR_OK ] || { REASON="no folder on phone"; return 1; }
}

s2_write_small() {
  printf 'smoke small %s\n' "$$" >"$SRC_SMALL"
  { printf 'smoke small %s\n' "$$" >"$M/small.txt"; } 2>"$TMP/err" || { REASON="write: $(err1)"; return 1; }
  phone_pull "$PHONE_DIR/small.txt" "$TMP/small.phone" || { REASON="adb pull failed"; return 1; }
  cmp -s "$SRC_SMALL" "$TMP/small.phone" || { REASON="phone copy differs from source"; return 1; }
}

s3_read_small() {
  { cat "$M/small.txt" >"$TMP/small.back"; } 2>"$TMP/err" || { REASON="read: $(err1)"; return 1; }
  cmp -s "$SRC_SMALL" "$TMP/small.back" || { REASON="read data differs from source"; return 1; }
}

s4_write_big() {
  head -c "$BIG_BYTES" /dev/urandom >"$SRC_BIG" || { REASON="cannot make local source"; return 1; }
  { cp "$SRC_BIG" "$M/big.bin"; } 2>"$TMP/err" || { REASON="write: $(err1)"; return 1; }
}

s5_big_size() {
  local size got want
  size="$(adb_sh "ls -l '$PHONE_DIR/big.bin'" | awk '{print $5}')"
  [ "$size" = "$BIG_BYTES" ] || { REASON="phone size '$size', want $BIG_BYTES"; return 1; }
  want="$(md5 -q "$SRC_BIG")"
  got="$(adb_sh "md5sum '$PHONE_DIR/big.bin'" | awk '{print $1}')"
  [ "$got" = "$want" ] || { REASON="phone md5 '$got' != '$want'"; return 1; }
}

s6_read_big() {
  { cat "$M/big.bin" >"$TMP/big.back"; } 2>"$TMP/err" || { REASON="read: $(err1)"; return 1; }
  cmp -s "$SRC_BIG" "$TMP/big.back" || { REASON="read data differs from source"; return 1; }
}

s7_rename() {
  { mv "$M/small.txt" "$M/small-renamed.txt"; } 2>"$TMP/err" || { REASON="rename: $(err1)"; return 1; }
  [ "$(adb_sh "if [ -f '$PHONE_DIR/small-renamed.txt' ] && [ ! -e '$PHONE_DIR/small.txt' ]; then echo RENAME_OK; fi")" = RENAME_OK ] \
    || { REASON="phone names wrong"; return 1; }
}

s8_phone_created() {
  adb_sh "echo made-on-phone > '$PHONE_DIR/from-phone.txt'" >/dev/null
  local i
  for ((i = 0; i < UPDATE_WAIT_S; i++)); do
    [ -f "$M/from-phone.txt" ] && break
    sleep 1
  done
  [ -f "$M/from-phone.txt" ] || { REASON="not visible after ${UPDATE_WAIT_S} s"; return 1; }
  [ "$(cat "$M/from-phone.txt" 2>/dev/null)" = made-on-phone ] || { REASON="content differs"; return 1; }
}

s9_delete() {
  { rm "$M/from-phone.txt" "$M/small-renamed.txt" "$M/big.bin" && rmdir "$M"; } 2>"$TMP/err" \
    || { REASON="delete: $(err1)"; return 1; }
  [ "$(adb_sh "if [ ! -e '$PHONE_DIR' ]; then echo GONE_OK; fi")" = GONE_OK ] || { REASON="still on phone"; return 1; }
}

s10_df() {
  local avail
  avail="$(df -k "$MNT" 2>/dev/null | awk 'NR==2 {print $4}')"
  case "$avail" in
    ''|*[!0-9]*) REASON="df gave '$avail'"; return 1 ;;
  esac
  [ "$avail" -gt 0 ] || { REASON="0 blocks available"; return 1; }
}

s11_unmount() {
  { umount "$MNT"; } 2>"$TMP/err" || { REASON="umount: $(err1)"; return 1; }
  if mount | grep -qF "$MNT_REAL"; then REASON="still in mount table"; return 1; fi
}

main() {
  MNT="$(mktemp -d)" || return 1
  MNT_REAL="$(cd "$MNT" && pwd -P)"
  M="$MNT/Download/smoke-$$"
  echo "smoke: serial $ANDROID_SERIAL, phone folder $PHONE_DIR, mountpoint $MNT_REAL"

  bash "$MOUNT_SH" "$ANDROID_SERIAL" "$MNT" >"$DAEMON_LOG" 2>&1 &
  DAEMON_PID=$!
  if ! wait_mount; then
    FAILS=$((FAILS + 1))
    emit FAIL "mount" "not mounted within ${MOUNT_WAIT_S} s"
    return 1
  fi
  emit ok "mount (daemon pid $DAEMON_PID)"

  PHONE_USED=1
  run_step 1 "mkdir through mount" s1_mkdir
  run_step 2 "write small file through mount" s2_write_small
  run_step 3 "read small file through mount" s3_read_small
  run_step 4 "write 20 MB random file through mount" s4_write_big
  run_step 5 "20 MB file size and md5 on phone" s5_big_size
  run_step 6 "read 20 MB file through mount, cmp" s6_read_big
  run_step 7 "rename through mount" s7_rename
  run_step 8 "phone-created file visible within ${UPDATE_WAIT_S} s" s8_phone_created
  run_step 9 "delete file and folder through mount" s9_delete
  run_step 10 "df shows free space" s10_df
  run_step 11 "unmount, mount table empty" s11_unmount
  return 0
}

cleanup() {
  [ "$CLEANED" = 1 ] && return
  CLEANED=1
  trap - EXIT
  if [ "$PHONE_USED" = 1 ]; then
    adb_sh "rm -rf '$PHONE_DIR'" >/dev/null
  fi
  if [ -n "$MNT_REAL" ] && mount | grep -qF "$MNT_REAL"; then
    umount "$MNT" >/dev/null 2>&1 || diskutil unmount force "$MNT" >/dev/null 2>&1
  fi
  if [ -n "$DAEMON_PID" ] && alive "$DAEMON_PID"; then
    if ps -o command= -p "$DAEMON_PID" 2>/dev/null | grep -q adbfs; then
      local kids i k
      kids="$(pgrep -P "$DAEMON_PID" 2>/dev/null)"
      kill "$DAEMON_PID" 2>/dev/null
      for ((i = 0; i < 5; i++)); do
        alive "$DAEMON_PID" || break
        sleep 1
      done
      alive "$DAEMON_PID" && kill -9 "$DAEMON_PID" 2>/dev/null
      while read -r k; do
        [ -n "$k" ] && kill "$k" 2>/dev/null
      done <<<"$kids"
    fi
  fi
  [ -n "$DAEMON_PID" ] && wait "$DAEMON_PID" 2>/dev/null
  rm -rf "$TMP"
  [ -n "$MNT" ] && rmdir "$MNT" 2>/dev/null
  return 0
}

verify_clean() {
  if [ -n "$MNT_REAL" ] && mount | grep -qF "$MNT_REAL"; then
    FAILS=$((FAILS + 1)); emit FAIL "cleanup: mount" "still in mount table"
  fi
  if [ -n "$DAEMON_PID" ] && alive "$DAEMON_PID"; then
    FAILS=$((FAILS + 1)); emit FAIL "cleanup: daemon" "pid $DAEMON_PID still running"
  fi
  if [ "$PHONE_USED" = 1 ] && [ -n "$(adb_sh "if [ -e '$PHONE_DIR' ]; then echo LEFT; fi")" ]; then
    FAILS=$((FAILS + 1)); emit FAIL "cleanup: phone folder" "$PHONE_DIR left on phone"
  fi
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

main
if [ "$FAILS" -gt 0 ] && [ -s "$DAEMON_LOG" ]; then
  echo "daemon log (last 20 lines):"
  tail -n 20 "$DAEMON_LOG"
fi
cleanup
verify_clean
if [ "$FAILS" -eq 0 ]; then
  echo "SMOKE: PASS"
  exit 0
fi
echo "SMOKE: FAIL ($FAILS failed)"
exit 1
