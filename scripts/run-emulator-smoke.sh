#!/usr/bin/env bash
# Boot an Android 4.2.2 (API 17) armeabi-v7a emulator with software TCG on an
# x86_64 GitHub-hosted runner, install the Termux APK, wait for embedded
# bootstrap extraction, run the on-prefix smoke test, and collect artifacts.
set -uo pipefail

APK_URL="${1:-${APK_URL:-}}"
BOOT_TIMEOUT="${BOOT_TIMEOUT_SECONDS:-2700}"
BOOTSTRAP_TIMEOUT="${BOOTSTRAP_TIMEOUT_SECONDS:-900}"
BOOTSTRAP_STALL="${BOOTSTRAP_STALL_SECONDS:-240}"
REQUIRE_NETWORK="${REQUIRE_NETWORK_TESTS:-true}"
EMULATOR_CORES="${EMULATOR_CORES:-2}"
MANUAL_BOOTSTRAP="${MANUAL_BOOTSTRAP:-false}"
MANUAL_STAGED=0

SDK="${ANDROID_SDK_ROOT:-$HOME/android-sdk}"
export ANDROID_SDK_ROOT="$SDK"
export ANDROID_HOME="$SDK"
export ANDROID_AVD_HOME="${ANDROID_AVD_HOME:-$HOME/.android/avd}"

ADB="$SDK/platform-tools/adb"
EMULATOR="$SDK/emulator/emulator"
AVDMANAGER="$SDK/cmdline-tools/latest/bin/avdmanager"
SYSTEM_IMAGE_DIR="$SDK/system-images/android-17/default/armeabi-v7a"
AVD_NAME="${AVD_NAME:-termux_api17}"
SERIAL="${ANDROID_SERIAL:-emulator-5554}"
PREFIX_DIR="/data/data/com.termux/files/usr"

ART="${ARTIFACTS_DIR:-$PWD/artifacts}"
WORK="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/termux-smoke"
mkdir -p "$ART" "$WORK" "$ANDROID_AVD_HOME"
: > "$ART/results.tsv"
rm -f "$ART/summary.md" "$ART/screenshot.png" "$ART/apk-sha256.txt"

FAILED=0
BOOTED=0
ADB_ONLINE=0
EMU_PID=""
BOOT_SECONDS="n/a"
BOOTSTRAP_SECONDS="n/a"
APK_SHA=""
APK_SIZE=""
OVERALL="FAILED"
CURRENT_STAGE="init"
START_TS="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
START_EPOCH="$(date +%s)"
RUN_URL="${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-Patrick-9936/termux-android4-test}/actions/runs/${GITHUB_RUN_ID:-0}"

record() {
  local status="$1" check="$2" detail="${3:-}"
  detail="${detail//$'\t'/ }"
  detail="${detail//$'\r'/ }"
  detail="${detail//$'\n'/ }"
  printf '%s\t%s\t%s\n' "$status" "$check" "$detail" >> "$ART/results.tsv"
  printf '[%s] %s%s\n' "$status" "$check" "${detail:+ - $detail}"
  if [ "$status" = "FAIL" ]; then FAILED=1; fi
}

pass() { record PASS "$1" "${2:-}"; }
fail() { record FAIL "$1" "${2:-}"; }
warn() { record WARN "$1" "${2:-}"; }
info() { record INFO "$1" "${2:-}"; }

write_summary() {
  {
    echo "# Android 4.2.2 (API 17) emulator smoke test"
    echo
    echo "- **Overall:** ${OVERALL}"
    echo "- **Run:** ${RUN_URL}"
    echo "- **Started (UTC):** ${START_TS}"
    echo "- **Duration:** $(( $(date +%s) - START_EPOCH ))s"
    echo "- **APK URL:** ${APK_URL}"
    echo "- **APK SHA-256:** ${APK_SHA:-n/a} (${APK_SIZE:-n/a} bytes)"
    echo "- **Emulator:** $(grep -m1 'Android emulator version' "$ART/emulator-version.txt" 2>/dev/null || head -n 1 "$ART/emulator-version.txt" 2>/dev/null || echo n/a)"
    echo "- **System image:** \`system-images;android-17;default;armeabi-v7a\` (rev 6)"
    local boot_disp="${BOOT_SECONDS}s" bs_disp="${BOOTSTRAP_SECONDS}s"
    [ "$BOOT_SECONDS" = "n/a" ] && boot_disp="n/a"
    [ "$BOOTSTRAP_SECONDS" = "n/a" ] && bs_disp="n/a"
    echo "- **Boot time:** ${boot_disp}; **bootstrap extraction:** ${bs_disp}"
    echo "- **Network tests required:** ${REQUIRE_NETWORK}"
    echo
    echo "| Status | Check | Detail |"
    echo "|---|---|---|"
    while IFS=$'\t' read -r st check detail; do
      detail="${detail//|/\\|}"
      printf '| %s | %s | %s |\n' "$st" "$check" "$detail"
    done < "$ART/results.tsv"
    echo
    echo "Artifacts: \`summary.md\`, \`run.log\` (job log), \`emulator.log\`, \`install-host.log\`, \`logcat-full.txt\`, \`logcat-crash.txt\`, \`logcat-termux.txt\`, \`prefix-smoke.log\`, \`ps.txt\`, \`activity-top.txt\`, \`screenshot.png\` (when captured)."
  } > "$ART/summary.md"
}

termux_crashed() {
  local crash
  crash="$(timeout 25 "$ADB" -s "$SERIAL" logcat -d -v brief -b crash 2>/dev/null | tr -d '\r' || true)"
  case "$crash" in
    *com.termux*) return 0 ;;
  esac
  return 1
}

emulator_alive() {
  if [ -n "$EMU_PID" ] && kill -0 "$EMU_PID" 2>/dev/null; then
    return 0
  fi
  if pgrep -f "qemu-system-arm" >/dev/null 2>&1; then
    return 0
  fi
  return 1
}

# Run a guest shell command and return sanitized stdout. Note: adb shell on
# API 17 does not propagate the remote exit code, so callers must test output.
guest_sh() {
  local cmd="$1" t="${2:-30}"
  timeout "$t" "$ADB" -s "$SERIAL" shell "$cmd" 2>&1 | tr -d '\000\r' || true
}

# Android 4.2 `adb logcat` opens /dev/log/main through adbd, which is missing
# on this image; also capture tombstones, dropbox entries, ANR traces and
# Termux's own crash_log.md so real crashes are still diagnosable.
capture_guest_diagnostics() {
  local tag="${1:-diag}"
  local d="$ART/diag"
  mkdir -p "$d"
  local f="$d/diag-$tag.txt"
  {
    echo "=== diag tag=$tag time=$(date -u +%Y-%m-%dT%H:%M:%SZ) stage=${CURRENT_STAGE:-?} ==="
    echo "\$ id"; guest_sh "id" 15
    echo "\$ cat /proc/cpuinfo"; guest_sh "cat /proc/cpuinfo 2>&1" 15
    echo "\$ ls -la /dev/log"; guest_sh "ls -la /dev/log 2>&1" 15
    echo "\$ dmesg vfp/neon"; guest_sh "dmesg 2>&1" 20 | grep -i -E 'vfp|neon|logger|logcat' | tail -n 12
    echo "\$ ps (termux/zygote)"; guest_sh "ps" 20 | grep -E 'USER|termux|zygote' | head -n 25
    echo "\$ ls -la /data/data/com.termux"; guest_sh "ls -la /data/data/com.termux 2>&1" 15 | head -n 30
    echo "\$ ls -la /data/data/com.termux/files"; guest_sh "ls -la /data/data/com.termux/files 2>&1" 15 | head -n 30
    echo "\$ ls -la /data/data/com.termux/lib"; guest_sh "ls -la /data/data/com.termux/lib 2>&1" 15 | head -n 20
    echo "\$ run-as com.termux ls -la files"; guest_sh "run-as com.termux ls -la /data/data/com.termux/files 2>&1" 20 | head -n 30
    echo "\$ run-as com.termux ls -la files/usr"; guest_sh "run-as com.termux ls -la /data/data/com.termux/files/usr 2>&1" 20 | head -n 30
    echo "\$ run-as com.termux ls -la files/home"; guest_sh "run-as com.termux ls -la /data/data/com.termux/files/home 2>&1" 20 | head -n 30
    echo "\$ ls /data/tombstones"; guest_sh "ls -la /data/tombstones 2>&1" 15 | head -n 25
    echo "\$ ls /data/anr"; guest_sh "ls -la /data/anr 2>&1" 15 | head -n 20
    echo "\$ ls /data/system/dropbox"; guest_sh "ls -la /data/system/dropbox 2>&1" 15 | head -n 30
    echo "\$ dumpsys window windows (filtered)"; guest_sh "dumpsys window windows 2>&1" 30 | grep -i -E 'termux|crash|anr|dialog|mCurrentFocus|mFocusedApp' | head -n 25
    echo "\$ dumpsys activity top (filtered)"; guest_sh "dumpsys activity top 2>&1" 30 | grep -i -E 'ACTIVITY|termux|crash|anr' | head -n 20
  } > "$f" 2>&1 || true

  # Termux writes uncaught exceptions to $HOME/crash_log.md via CrashHandler.
  timeout 30 "$ADB" -s "$SERIAL" shell "run-as com.termux sh -c 'cat /data/data/com.termux/files/home/crash_log.md 2>/dev/null; cat /data/data/com.termux/files/home/crash_log_backup.md 2>/dev/null'" 2>/dev/null | tr -d '\000\r' | head -c 120000 > "$d/crash-log.md" || true
  local name i=0
  for name in $(guest_sh "ls /data/tombstones 2>/dev/null" 15 | grep -a -E '^tombstone_[0-9]+$' | head -n 6 || true); do
    timeout 25 "$ADB" -s "$SERIAL" shell "cat /data/tombstones/$name 2>/dev/null" 2>/dev/null | tr -d '\000' | head -c 200000 > "$d/$name" || true
  done
  for name in $(guest_sh "ls /data/system/dropbox 2>/dev/null" 15 | grep -a -E 'crash|anr|app' | head -n 8 || true); do
    i=$((i + 1))
    [ "$i" -le 4 ] || break
    timeout 25 "$ADB" -s "$SERIAL" shell "cat /data/system/dropbox/$name 2>/dev/null" 2>/dev/null | tr -d '\000' | head -c 200000 > "$d/dropbox-$name" || true
  done
  timeout 25 "$ADB" -s "$SERIAL" shell "cat /data/anr/traces.txt 2>/dev/null" 2>/dev/null | tr -d '\000' | head -c 250000 > "$d/anr-traces.txt" || true
  timeout 25 "$ADB" -s "$SERIAL" shell "logcat -d -v threadtime 2>&1" 2>/dev/null | tr -d '\000' | head -c 300000 > "$d/logcat-shell.txt" || true
  timeout 25 "$ADB" -s "$SERIAL" shell "dmesg 2>&1" 2>/dev/null | tr -d '\000' | head -c 200000 > "$d/dmesg.txt" || true

  echo "[diag:$tag] /dev/log: $(guest_sh 'ls /dev/log 2>&1' 10 | tr '\n' ' ' | cut -c1-160)"
  echo "[diag:$tag] crash_log: $([ -s "$d/crash-log.md" ] && echo present || echo none); tombstones_saved: $(ls "$d" 2>/dev/null | grep -c '^tombstone_' || true); dropbox_saved: $(ls "$d" 2>/dev/null | grep -c '^dropbox-' || true); anr_bytes: $(stat -c %s "$d/anr-traces.txt" 2>/dev/null || echo 0)"
  if [ -s "$d/crash-log.md" ]; then
    echo "[diag:$tag] crash_log highlights:"
    grep -a -E 'Exception|Error|Caused by|at com\.termux|FATAL|UnsatisfiedLink|lib' "$d/crash-log.md" | head -n 14 | cut -c1-220 || true
  fi
  if [ -s "$d/anr-traces.txt" ]; then
    echo "[diag:$tag] anr/traces highlights:"
    grep -a -i -E 'cmd line: com\.termux|"main".*termux|termux' "$d/anr-traces.txt" | head -n 8 | cut -c1-220 || true
  fi
  if [ -s "$d/tombstone_00" ]; then
    echo "[diag:$tag] tombstone_00 highlights:"
    grep -a -E '^pid:|^signal|Abort message|backtrace|#0[0-9] pc|libtermux|libandroid|libc\.so' "$d/tombstone_00" | head -n 14 | cut -c1-220 || true
  fi
  if [ -s "$d/logcat-shell.txt" ]; then
    echo "[diag:$tag] shell logcat first line: $(head -n 1 "$d/logcat-shell.txt" | cut -c1-180)"
  fi
}

dump_prefix_present() {
  local d="$ART/diag" lsout probe_out
  mkdir -p "$d"
  lsout="$(timeout 20 "$ADB" -s "$SERIAL" shell "run-as com.termux ls -la $PREFIX_DIR $PREFIX_DIR/bin/bash $PREFIX_DIR/bin/login $PREFIX_DIR/bin/sh $PREFIX_DIR/bin/dpkg $PREFIX_DIR/lib/libandroid-support.so $PREFIX_DIR/lib/libtermux-exec-ld-preload.so $PREFIX_DIR/etc/termux/bootstrap/ 2>&1" 2>&1 | tr -d '\r' || true)"
  printf '%s\n' "$lsout" > "$d/prefix-present-ls.txt"
  probe_out="$(timeout 40 "$ADB" -s "$SERIAL" shell "run-as com.termux /system/bin/sh /data/local/tmp/termux-bootstrap-probe.sh" 2>&1 | tr -d '\r' || true)"
  printf '%s\n' "$probe_out" > "$d/prefix-shell-probes.txt"
  echo "[prefix-present] $(head -n 6 "$d/prefix-present-ls.txt" | tr '\n' '|' | cut -c1-240)"
  echo "[prefix-shell-probes]:"
  printf '%s\n' "$probe_out" | head -n 160 | cut -c1-200
}

capture_bootstrap_error_ui() {
  local tag="${1:-bootstrap-error}" d="$ART/diag"
  mkdir -p "$d"
  timeout 30 "$ADB" -s "$SERIAL" shell "uiautomator dump /data/local/tmp/window-dump.xml" > "$d/uiautomator-dump-$tag.log" 2>&1 || true
  timeout 25 "$ADB" -s "$SERIAL" shell "cat /data/local/tmp/window-dump.xml 2>/dev/null" 2>/dev/null | tr -d '\000' | head -c 300000 > "$d/ui-dump-$tag.xml" || true
  timeout 25 "$ADB" -s "$SERIAL" shell "dumpsys notification" 2>&1 | tr -d '\000' | head -c 250000 > "$d/dumpsys-notification-$tag.txt" || true
  timeout 25 "$ADB" -s "$SERIAL" shell "dumpsys window windows" 2>&1 | tr -d '\000' | head -c 250000 > "$d/window-windows-$tag.txt" || true
  timeout 20 "$ADB" -s "$SERIAL" shell "ls -la /storage/sdcard0 /mnt/sdcard /sdcard /data/media 2>&1" 2>/dev/null | tr -d '\000' > "$d/storage-dirs-$tag.txt" || true
  if [ -s "$d/ui-dump-$tag.xml" ]; then
    echo "[diag:$tag] uiautomator UI text:"
    grep -a -o 'text="[^"]*"' "$d/ui-dump-$tag.xml" | sed -E 's/^text="//; s/"$//; s/&#10;/ | /g; s/&quot;/"/g; s/&amp;/\&/g' | grep -a -v -E '^$|^Termux$' | head -n 30 | cut -c1-220 || true
  else
    echo "[diag:$tag] uiautomator dump produced no XML: $(head -n 2 "$d/uiautomator-dump-$tag.log" 2>/dev/null | tr '\n' ' ' | cut -c1-180)"
  fi
  if [ -s "$d/dumpsys-notification-$tag.txt" ]; then
    echo "[diag:$tag] notification highlights:"
    grep -a -i -E 'Termux|Crash|Bootstrap|Second Stage|exit|linker|symbol|not found' "$d/dumpsys-notification-$tag.txt" | head -n 12 | cut -c1-220 || true
  fi
}

manual_bootstrap_stage() {
  local dir="$WORK/manual-bootstrap" idout app_uid app_gid
  echo "== Manual bootstrap staging (diagnostic workaround) =="
  if ! python3 scripts/manual-bootstrap-package.py "$APK_FILE" "$dir" > "$ART/manual-bootstrap-package.log" 2>&1; then
    tail -n 20 "$ART/manual-bootstrap-package.log" 2>/dev/null | tr -d '\000' || true
    fail "manual-bootstrap" "packaging embedded bootstrap failed"
    exit 1
  fi
  cat "$ART/manual-bootstrap-package.log"
  timeout 30 "$ADB" -s "$SERIAL" shell "rm -rf /data/local/tmp/mb /data/local/tmp/usr.tar.gz /data/data/com.termux/files/usr /data/data/com.termux/files/usr-staging /data/data/com.termux/files/home" >/dev/null 2>&1 || true
  timeout 20 "$ADB" -s "$SERIAL" shell "mkdir -p /data/local/tmp/mb /data/data/com.termux/files" >/dev/null 2>&1 || true
  timeout 90 "$ADB" -s "$SERIAL" push "$dir/bb/." /data/local/tmp/mb/ > "$ART/manual-push.log" 2>&1 || true
  timeout 120 "$ADB" -s "$SERIAL" push "$dir/usr.tar.gz" /data/local/tmp/usr.tar.gz >> "$ART/manual-push.log" 2>&1 || true
  timeout 180 "$ADB" -s "$SERIAL" shell "export LD_LIBRARY_PATH=/data/local/tmp/mb; chmod 755 /data/local/tmp/mb/busybox /data/local/tmp/mb/libandroid-support.so; [ -f /data/local/tmp/mb/libandroid-compat.so ] && chmod 755 /data/local/tmp/mb/libandroid-compat.so; /data/local/tmp/mb/busybox gunzip -c /data/local/tmp/usr.tar.gz | /data/local/tmp/mb/busybox tar -C /data/data/com.termux/files -xf -" > "$ART/manual-extract.log" 2>&1 || true
  if ! timeout 20 "$ADB" -s "$SERIAL" shell "test -x /data/data/com.termux/files/usr/bin/bash && echo MANUAL_USR_OK" 2>/dev/null | tr -d '\r' | grep -q MANUAL_USR_OK; then
    echo "manual extraction failed:"
    tail -n 20 "$ART/manual-extract.log" 2>/dev/null | tr -d '\000' || true
    fail "manual-bootstrap" "busybox tar extraction failed; see artifacts/manual-extract.log"
    exit 1
  fi
  idout="$(timeout 20 "$ADB" -s "$SERIAL" shell "run-as com.termux id" 2>/dev/null | tr -d '\r' || true)"
  app_uid="$(printf '%s' "$idout" | sed -nE 's/^uid=([0-9]+).*/\1/p')"
  app_gid="$(printf '%s' "$idout" | sed -nE 's/^.*gid=([0-9]+).*/\1/p')"
  echo "staging owner ${app_uid:-?}:${app_gid:-?}"
  if [ -n "$app_uid" ] && [ -n "$app_gid" ]; then
    timeout 90 "$ADB" -s "$SERIAL" shell "export LD_LIBRARY_PATH=/data/local/tmp/mb; /data/local/tmp/mb/busybox mkdir -p /data/data/com.termux/files/home; /data/local/tmp/mb/busybox chown -R $app_uid:$app_gid /data/data/com.termux/files; /data/local/tmp/mb/busybox chmod 700 /data/data/com.termux/files /data/data/com.termux/files/usr /data/data/com.termux/files/home" > "$ART/manual-chown.log" 2>&1 || true
  else
    fail "manual-bootstrap" "could not determine app uid/gid from run-as"
    exit 1
  fi
  timeout 150 "$ADB" -s "$SERIAL" shell "run-as com.termux /system/bin/sh -c 'LD_LIBRARY_PATH=/data/data/com.termux/files/usr/lib LD_PRELOAD=/data/data/com.termux/files/usr/lib/libtermux-exec-ld-preload.so /data/data/com.termux/files/usr/bin/sh /data/data/com.termux/files/usr/etc/termux/bootstrap/termux-bootstrap-second-stage.sh'" > "$ART/manual-second-stage.log" 2>&1 || true
  tr -d '\000\r' < "$ART/manual-second-stage.log" | tail -n 25 | cut -c1-200 || true
  if grep -aq 'Second stage completed successfully' "$ART/manual-second-stage.log"; then
    pass "manual-second-stage" "embedded second-stage script completed with LD_LIBRARY_PATH + compat preload"
  else
    warn "manual-second-stage" "second-stage output did not show success marker; see artifacts/manual-second-stage.log"
  fi
  MANUAL_STAGED=1
  info "bootstrap-mode" "manual pre-staged bootstrap from embedded zip (TermuxInstaller extraction/second-stage bypassed for diagnosis)"
}

enable_adb_root() {
  local out
  out="$(timeout 25 "$ADB" -s "$SERIAL" root 2>&1 | tr -d '\r' || true)"
  printf '%s\n' "$out" > "$ART/adb-root.txt"
  case "$out" in
    *"restarting adbd"*)
      sleep 2
      timeout 60 "$ADB" -s "$SERIAL" wait-for-device >/dev/null 2>&1 || true
      ;;
  esac
  timeout 20 "$ADB" -s "$SERIAL" shell id > "$ART/adb-root-id.txt" 2>&1 || true
  echo "adb shell id after root attempt: $(tr -d '\r\n' < "$ART/adb-root-id.txt" 2>/dev/null | cut -c1-100)"
  local i state
  for i in $(seq 1 8); do
    state="$(timeout 8 "$ADB" -s "$SERIAL" shell "getprop sys.boot_completed" 2>/dev/null | tr -d '\r\n ' || true)"
    [ "$state" = "1" ] && break
    sleep 2
  done
  echo "adb post-root boot_completed=${state:-?}"
  ADB_ONLINE=1
}

collect_artifacts() {
  local adb="$ADB" s="$SERIAL" art="$ART"
  [ "$ADB_ONLINE" = "1" ] || return 0
  capture_guest_diagnostics "final"
  timeout 60 "$adb" -s "$s" shell logcat -d -v threadtime > "$art/logcat-shell.txt" 2>&1 || true
  timeout 90 "$adb" -s "$s" logcat -d -v threadtime > "$art/logcat-full.txt" 2>&1 || true
  timeout 40 "$adb" -s "$s" logcat -d -v threadtime -b crash > "$art/logcat-crash.txt" 2>&1 || true
  timeout 40 "$adb" -s "$s" logcat -d -v threadtime -s Termux TermuxInstaller AndroidRuntime DEBUG libc linker > "$art/logcat-termux.txt" 2>&1 || true
  timeout 25 "$adb" -s "$s" shell ps > "$art/ps.txt" 2>&1 || true
  timeout 25 "$adb" -s "$s" shell getprop > "$art/getprop.txt" 2>&1 || true
  if [ "$BOOTED" = "1" ]; then
    timeout 35 "$adb" -s "$s" shell dumpsys activity top > "$art/activity-top.txt" 2>&1 || true
    timeout 35 "$adb" -s "$s" shell "run-as com.termux ls -la /data/data/com.termux/files/usr/bin" > "$art/prefix-bin-ls.txt" 2>&1 || true
    timeout 35 "$adb" -s "$s" shell screencap -p /data/local/tmp/smoke-screen.png > "$art/screencap.log" 2>&1 || true
    timeout 35 "$adb" -s "$s" pull /data/local/tmp/smoke-screen.png "$art/screenshot.png" >/dev/null 2>&1 || true
  fi
}

cleanup() {
  local rc=$?
  set +e
  if [ "$BOOTED" = "1" ] || [ "$ADB_ONLINE" = "1" ]; then
    collect_artifacts
  fi
  if [ -n "$EMU_PID" ] && emulator_alive; then
    timeout 15 "$ADB" -s "$SERIAL" emu kill >/dev/null 2>&1
    for _ in 1 2 3 4 5; do
      emulator_alive || break
      sleep 1
    done
    if emulator_alive; then
      kill "$EMU_PID" 2>/dev/null
      pkill -f "qemu-system-arm" 2>/dev/null
      sleep 1
      pkill -9 -f "qemu-system-arm" 2>/dev/null
    fi
    wait "$EMU_PID" 2>/dev/null
  fi
  if [ "$FAILED" -ne 0 ] || [ "$rc" -ne 0 ]; then
    OVERALL="FAILED"
    echo
    echo "===== Emulator log tail (failure diagnostics) ====="
    tail -n 100 "$ART/emulator.log" 2>/dev/null || true
  else
    OVERALL="PASSED"
  fi
  write_summary
  echo
  echo "===== SMOKE TEST SUMMARY: ${OVERALL} (exit ${rc}) ====="
  cat "$ART/summary.md" 2>/dev/null || true
  if [ "$rc" -eq 0 ] && [ "$FAILED" -ne 0 ]; then rc=1; fi
  exit "$rc"
}
trap cleanup EXIT

if [ -z "$APK_URL" ]; then
  fail "input" "APK URL is empty"
  exit 2
fi

# ---------------------------------------------------------------------------
CURRENT_STAGE="apk-download"
echo "== Downloading APK =="
echo "APK_URL=$APK_URL"
APK_FILE="$WORK/termux.apk"
if ! curl -fL --retry 3 --retry-delay 3 --connect-timeout 25 -o "$APK_FILE" "$APK_URL"; then
  fail "apk-download" "curl failed for $APK_URL"
  exit 1
fi
APK_SIZE="$(stat -c %s "$APK_FILE" 2>/dev/null || echo '?')"
APK_SHA="$(sha256sum "$APK_FILE" | awk '{print $1}')"
printf '%s  %s\n' "$APK_SHA" "$(basename "$APK_URL")" > "$ART/apk-sha256.txt"
echo "${APK_SHA}  termux.apk (${APK_SIZE} bytes)" | tee "$ART/apk-sha256.txt"
pass "apk-download" "$APK_SIZE bytes, sha256=$APK_SHA"

if unzip -l "$APK_FILE" > "$ART/apk-contents.txt" 2>&1; then
  if grep -q 'lib/armeabi-v7a/libtermux-bootstrap.so' "$ART/apk-contents.txt"; then
    pass "apk-static-bootstrap-lib" "lib/armeabi-v7a/libtermux-bootstrap.so present"
  else
    warn "apk-static-bootstrap-lib" "lib/armeabi-v7a/libtermux-bootstrap.so not found in APK listing"
  fi
  if grep -qE 'lib/(x86|arm64-v8a|x86_64)/' "$ART/apk-contents.txt"; then
    info "apk-static-abis" "APK also lists non-armv7 libs: $(grep -oE 'lib/[^/]+/' "$ART/apk-contents.txt" | sort -u | tr '\n' ' ')"
  else
    info "apk-static-abis" "armeabi-v7a only"
  fi
  if grep -q 'classes.dex' "$ART/apk-contents.txt"; then
    pass "apk-static-dex" "classes.dex present"
  else
    fail "apk-static-dex" "classes.dex missing from APK"
  fi
else
  warn "apk-static-listing" "unzip -l failed"
fi

# ---------------------------------------------------------------------------
CURRENT_STAGE="avd-create"
echo "== Checking emulator and image =="
[ -x "$EMULATOR" ] || { fail "emulator-binary" "missing $EMULATOR"; exit 1; }
[ -x "$ADB" ] || { fail "adb-binary" "missing $ADB"; exit 1; }
[ -x "$AVDMANAGER" ] || { fail "avdmanager-binary" "missing $AVDMANAGER"; exit 1; }
[ -d "$SYSTEM_IMAGE_DIR" ] || { fail "system-image" "missing $SYSTEM_IMAGE_DIR"; exit 1; }
"$EMULATOR" -version > "$ART/emulator-version.txt" 2>&1 || true
head -n 8 "$ART/emulator-version.txt" || true
ls -la "$SDK/emulator/qemu/linux-x86_64/" > "$ART/qemu-binaries.txt" 2>&1 || true
if ldd "$EMULATOR" 2>&1 | grep -i 'not found' > "$ART/emulator-missing-libs.txt"; then
  cat "$ART/emulator-missing-libs.txt"
  fail "emulator-host-libs" "missing: $(tr '\n' ' ' < "$ART/emulator-missing-libs.txt")"
  exit 1
else
  rm -f "$ART/emulator-missing-libs.txt"
fi

echo "== Creating AVD $AVD_NAME =="
export PATH="$SDK/cmdline-tools/latest/bin:$SDK/platform-tools:$PATH"
rm -rf "$ANDROID_AVD_HOME/${AVD_NAME}.avd" "$ANDROID_AVD_HOME/${AVD_NAME}.ini"
if ! echo no | "$AVDMANAGER" create avd -n "$AVD_NAME" -k "system-images;android-17;default;armeabi-v7a" -d "Nexus S" --force > "$ART/avd-create.log" 2>&1; then
  echo "Nexus S device profile failed; retrying avdmanager without --device"
  cat "$ART/avd-create.log" || true
  : > "$ART/avd-create.log"
  echo no | "$AVDMANAGER" create avd -n "$AVD_NAME" -k "system-images;android-17;default;armeabi-v7a" --force >> "$ART/avd-create.log" 2>&1 || true
fi
cat "$ART/avd-create.log" || true
AVD_CONFIG="$ANDROID_AVD_HOME/${AVD_NAME}.avd/config.ini"
if [ ! -f "$AVD_CONFIG" ]; then
  fail "avd-create" "config.ini was not created at $AVD_CONFIG"
  exit 1
fi

python3 - "$AVD_CONFIG" "$EMULATOR_CORES" <<'PY'
import sys
path, cores = sys.argv[1], sys.argv[2]
updates = {
    "hw.ramSize": "1024",
    "hw.cpu.ncore": cores,
    "hw.gpu.enabled": "yes",
    "hw.gpu.mode": "swiftshader_indirect",
    "hw.audioInput": "no",
    "hw.audioOutput": "no",
    "hw.camera.back": "none",
    "hw.camera.front": "none",
    "hw.keyboard": "yes",
    "hw.sdCard": "no",
    "disk.dataPartition.size": "2048M",
    "vm.heapSize": "64",
    "hw.lcd.width": "480",
    "hw.lcd.height": "800",
    "hw.lcd.density": "240",
    "fastboot.forceColdBoot": "yes",
    "fastboot.forceFastBoot": "no",
    "showDeviceFrame": "no",
}
lines = []
seen = set()
try:
    with open(path) as f:
        for raw in f:
            line = raw.rstrip("\n")
            if "=" in line and not line.lstrip().startswith("#"):
                key = line.split("=", 1)[0].strip()
                if key in updates:
                    lines.append(f"{key}={updates[key]}")
                    seen.add(key)
                    continue
            lines.append(line)
except FileNotFoundError:
    pass
for key, val in updates.items():
    if key not in seen:
        lines.append(f"{key}={val}")
with open(path, "w") as f:
    f.write("\n".join(lines) + "\n")
PY
echo "--- AVD config ---"
cat "$AVD_CONFIG" > "$ART/avd-config.ini"
cat "$AVD_CONFIG"
pass "avd-create" "$AVD_NAME (RAM 1024MB, ${EMULATOR_CORES} cores, 2GB data, swiftshader_indirect)"

# ---------------------------------------------------------------------------
CURRENT_STAGE="emulator-launch"
echo "== Starting emulator (software TCG, no KVM, API 17 ARM) =="
"$ADB" kill-server >/dev/null 2>&1 || true
"$ADB" start-server >/dev/null 2>&1 || true
"$EMULATOR" -avd "$AVD_NAME" -port 5554 \
  -no-window -no-audio -no-boot-anim -no-snapshot -no-accel \
  -gpu swiftshader_indirect -memory 1024 -cores "$EMULATOR_CORES" \
  -netdelay none -netspeed full \
  -show-kernel -verbose \
  > "$ART/emulator.log" 2>&1 &
EMU_PID=$!
echo "Emulator launcher PID: $EMU_PID"
sleep 3
if ! emulator_alive; then
  echo "Emulator exited immediately; log:"
  cat "$ART/emulator.log" 2>/dev/null || true
  fail "emulator-start" "emulator process exited immediately"
  exit 1
fi

CURRENT_STAGE="emulator-boot"
BOOT_START="$(date +%s)"
NEXT_REPORT=0
LAST_STATE=""
LAST_BOOT=""
LAST_BOOTANIM=""
while :; do
  NOW="$(date +%s)"
  ELAPSED=$(( NOW - BOOT_START ))
  if ! emulator_alive; then
    echo "Emulator process died after ${ELAPSED}s; log tail:"
    tail -n 120 "$ART/emulator.log" 2>/dev/null || true
    fail "emulator-boot" "emulator process exited after ${ELAPSED}s"
    exit 1
  fi

  LAST_STATE="$(timeout 15 "$ADB" -s "$SERIAL" get-state 2>/dev/null | tr -d '\r' | tail -n 1 || true)"
  if [ "$LAST_STATE" = "device" ]; then
    ADB_ONLINE=1
    LAST_BOOT="$(timeout 15 "$ADB" -s "$SERIAL" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r\n ' || true)"
    LAST_BOOTANIM="$(timeout 15 "$ADB" -s "$SERIAL" shell getprop init.svc.bootanim 2>/dev/null | tr -d '\r\n ' || true)"
    if [ "$LAST_BOOT" = "1" ]; then
      BOOT_SECONDS="$ELAPSED"
      echo "sys.boot_completed=1 after ${ELAPSED}s"
      break
    fi
  fi

  if [ "$ELAPSED" -ge "$NEXT_REPORT" ]; then
    echo "[boot +${ELAPSED}s] adb_state=${LAST_STATE:-none} sys.boot_completed=${LAST_BOOT:-?} init.svc.bootanim=${LAST_BOOTANIM:-?}"
    NEXT_REPORT=$(( ELAPSED + 30 ))
  fi

  if [ "$ELAPSED" -ge "$BOOT_TIMEOUT" ]; then
    echo "Boot timed out after ${ELAPSED}s; emulator log tail:"
    tail -n 120 "$ART/emulator.log" 2>/dev/null || true
    fail "emulator-boot" "timed out after ${ELAPSED}s (adb_state=${LAST_STATE:-none}, boot_completed=${LAST_BOOT:-?}, bootanim=${LAST_BOOTANIM:-?})"
    exit 1
  fi
  sleep 10
done
BOOTED=1
# Give ActivityManager/package manager a moment to settle after boot_completed.
sleep 10
pass "emulator-boot" "sys.boot_completed=1 after ${BOOT_SECONDS}s; emulator=PID ${EMU_PID}; KVM not used"
# API 17 eng image: try adb root so tombstones/dropbox/ANR traces are readable
# even though adb logcat cannot open /dev/log/main on this image.
enable_adb_root
cap_before="$(timeout 20 "$ADB" -s "$SERIAL" shell "ls /dev/log 2>&1; getprop ro.build.type" 2>&1 | tr -d '\r' | tr '\n' ' ' | cut -c1-160 || true)"
info "guest-log-device" "/dev/log listing + build type: ${cap_before:-<empty>}"
# API 17 emulator has no working RTC (boots at 1970-01-01), making every TLS
# certificate "not yet valid"; set guest UTC clock from the runner.
HOST_EPOCH="$(date -u +%s)"
timeout 20 "$ADB" -s "$SERIAL" push scripts/set-time.armv7 /data/local/tmp/set-time > "$ART/set-time.log" 2>&1 || true
timeout 20 "$ADB" -s "$SERIAL" shell "chmod 755 /data/local/tmp/set-time" >> "$ART/set-time.log" 2>&1 || true
timeout 20 "$ADB" -s "$SERIAL" shell "/data/local/tmp/set-time $HOST_EPOCH; /system/bin/date" >> "$ART/set-time.log" 2>&1 || true
echo "guest time after set-time: $(tr -d '\000\r' < "$ART/set-time.log" | tail -n 1 | cut -c1-120)"
timeout 20 "$ADB" -s "$SERIAL" shell "cat /proc/cpuinfo" 2>&1 | tr -d '\000\r' > "$ART/cpuinfo.txt" || true
echo "guest cpuinfo: $(grep -a -E '^Processor|^Features|^CPU part' "$ART/cpuinfo.txt" 2>/dev/null | tr '\n' ' ' | cut -c1-220)"
timeout 20 "$ADB" -s "$SERIAL" shell "dmesg" 2>&1 | tr -d '\000\r' > "$ART/vfp-dmesg.txt" || true
grep -a -i -E 'vfp|neon' "$ART/vfp-dmesg.txt" 2>/dev/null | tail -n 5 || true
timeout 20 "$ADB" -s "$SERIAL" shell "zcat /proc/config.gz 2>/dev/null" 2>&1 | tr -d '\000\r' | grep -a -E 'CONFIG_NEON|CONFIG_VFP' > "$ART/kernel-neon-config.txt" || true
[ -s "$ART/kernel-neon-config.txt" ] && echo "kernel config: $(tr '\n' ' ' < "$ART/kernel-neon-config.txt" | cut -c1-160)" || true
# Probe whether userspace NEON instructions execute at all on this emulator CPU.
for probe in neon-probe.armv7:arm neon-probe-thumb.armv7:thumb; do
  file="${probe%%:*}"; mode="${probe##*:}"
  [ -f "scripts/$file" ] || continue
  dest="/data/local/tmp/neon-probe-$mode"
  timeout 30 "$ADB" -s "$SERIAL" push "scripts/$file" "$dest" >/dev/null 2>&1 || true
  timeout 20 "$ADB" -s "$SERIAL" shell "chmod 755 $dest" >/dev/null 2>&1 || true
  pout="$(timeout 20 "$ADB" -s "$SERIAL" shell "$dest" 2>&1 | tr -d '\000\r' | head -n 3 | tr '\n' ' ' | cut -c1-120 || true)"
  printf '%s mode: %s\n' "$pout" "$mode" > "$ART/neon-probe-$mode.txt"
  if printf '%s' "$pout" | grep -q 'NEON_OK'; then
    info "neon-probe-$mode" "userspace ARMv7 NEON ($mode) instruction executed successfully"
  else
    warn "neon-probe-$mode" "NEON $mode probe produced no NEON_OK (SIGILL?): '${pout:-<empty>}'"
  fi
done

# ---------------------------------------------------------------------------
CURRENT_STAGE="device-preflight"
echo "== Device preflight =="
timeout 30 "$ADB" -s "$SERIAL" shell getprop > "$ART/getprop-boot.txt" 2>&1 || true
SDK_PROP="$(tr -d '\r' < "$ART/getprop-boot.txt" | grep -E '^\[ro\.build\.version\.sdk\]' | sed -E 's/.*: \[(.*)\]/\1/' | head -n 1 || true)"
REL_PROP="$(tr -d '\r' < "$ART/getprop-boot.txt" | grep -E '^\[ro\.build\.version\.release\]' | sed -E 's/.*: \[(.*)\]/\1/' | head -n 1 || true)"
ABI_PROP="$(tr -d '\r' < "$ART/getprop-boot.txt" | grep -E '^\[ro\.product\.cpu\.abi\]' | sed -E 's/.*: \[(.*)\]/\1/' | head -n 1 || true)"
echo "ro.build.version.release=$REL_PROP sdk=$SDK_PROP abi=$ABI_PROP"
if [ "$SDK_PROP" = "17" ] && [ "$ABI_PROP" = "armeabi-v7a" ]; then
  pass "device-identity" "Android $REL_PROP (API $SDK_PROP), $ABI_PROP"
else
  fail "device-identity" "unexpected guest: release='$REL_PROP' sdk='$SDK_PROP' abi='$ABI_PROP'"
fi

echo "--- enabling unknown sources / disabling verifier / keeping screen on ---"
SETTINGS_LOG="$ART/settings.log"
: > "$SETTINGS_LOG"
for cmd in \
  "settings put secure install_non_market_apps 1" \
  "settings put global package_verifier_enable 0" \
  "settings put global verifier_verify_adb_installs 0" \
  "settings put system screen_off_timeout 2147483647" \
  "svc power stayon true"; do
  echo "\$ adb shell $cmd" >> "$SETTINGS_LOG"
  timeout 25 "$ADB" -s "$SERIAL" shell "$cmd" >> "$SETTINGS_LOG" 2>&1 || echo "(exit $?)" >> "$SETTINGS_LOG"
done
cat "$SETTINGS_LOG"
UNKNOWN_SRC="$(timeout 20 "$ADB" -s "$SERIAL" shell settings get secure install_non_market_apps 2>/dev/null | tr -d '\r\n ' || true)"
if [ "$UNKNOWN_SRC" = "1" ]; then
  pass "unknown-sources" "secure install_non_market_apps=1"
else
  warn "unknown-sources" "settings get secure install_non_market_apps returned '${UNKNOWN_SRC:-<error>}' (adb install does not rely on it)"
fi
# Unlock the API 17 slide lock; MENU (82) is the classic emulator unlock key.
timeout 25 "$ADB" -s "$SERIAL" shell input keyevent 82 >> "$ART/settings.log" 2>&1 || true
timeout 25 "$ADB" -s "$SERIAL" shell input keyevent 82 >> "$ART/settings.log" 2>&1 || true

echo "--- waiting for package manager ---"
PM_READY=0
for _ in $(seq 1 30); do
  PM_OUT="$(timeout 25 "$ADB" -s "$SERIAL" shell pm path android 2>&1 | tr -d '\r' || true)"
  case "$PM_OUT" in
    package:*) PM_READY=1; break ;;
  esac
  sleep 5
done
if [ "$PM_READY" = "1" ]; then
  pass "package-manager" "pm path android -> $PM_OUT"
else
  fail "package-manager" "pm path android did not become ready"
  exit 1
fi

echo "--- network interface / DNS precheck ---"
NET_LOG="$ART/network-precheck.txt"
: > "$NET_LOG"
for _ in $(seq 1 24); do
  IP_OUT="$(timeout 20 "$ADB" -s "$SERIAL" shell ip addr show eth0 2>&1 | tr -d '\r' || true)"
  case "$IP_OUT" in
    *10.0.2.*) break ;;
  esac
  sleep 5
done
{
  echo "\$ ip addr show eth0"
  printf '%s\n' "$IP_OUT"
  echo "\$ ip route"
  timeout 20 "$ADB" -s "$SERIAL" shell ip route 2>&1 | tr -d '\r' || true
  echo "\$ getprop net.dns1"
  timeout 20 "$ADB" -s "$SERIAL" shell getprop net.dns1 2>&1 | tr -d '\r' || true
  echo "\$ ping -c 2 8.8.8.8"
  timeout 30 "$ADB" -s "$SERIAL" shell ping -c 2 8.8.8.8 2>&1 | tr -d '\r' || true
} >> "$NET_LOG" 2>&1
cat "$NET_LOG"
if printf '%s\n' "$IP_OUT" | grep -q '10\.0\.2\.'; then
  pass "network-interface" "eth0 has an emulator NAT address"
else
  warn "network-interface" "eth0 did not report a 10.0.2.x address within 120s"
fi

# ---------------------------------------------------------------------------
CURRENT_STAGE="apk-install"
echo "== Installing APK =="
INSTALL_LOG="$ART/install-host.log"
INSTALL_OK=0
timeout 900 "$ADB" -s "$SERIAL" install -r "$APK_FILE" > "$INSTALL_LOG" 2>&1
INSTALL_RC=$?
cat "$INSTALL_LOG"
if [ "$INSTALL_RC" -eq 0 ] && grep -q 'Success' "$INSTALL_LOG"; then
  INSTALL_OK=1
else
  echo "adb install failed (exit $INSTALL_RC); trying push + pm install fallback"
  {
    echo "--- adb install failed with exit $INSTALL_RC ---"
    echo "--- fallback: adb push + pm install ---"
  } >> "$INSTALL_LOG"
  timeout 180 "$ADB" -s "$SERIAL" push "$APK_FILE" /data/local/tmp/termux.apk >> "$INSTALL_LOG" 2>&1 || true
  timeout 900 "$ADB" -s "$SERIAL" shell pm install -r /data/local/tmp/termux.apk >> "$INSTALL_LOG" 2>&1
  FALLBACK_RC=$?
  cat "$INSTALL_LOG"
  if [ "$FALLBACK_RC" -eq 0 ] && tail -n 5 "$INSTALL_LOG" | grep -q 'Success'; then
    INSTALL_OK=1
  fi
fi
if [ "$INSTALL_OK" = "1" ]; then
  pass "apk-install" "installed com.termux (adb install -r or pm install fallback)"
else
  fail "apk-install" "installation failed; see install-host.log"
  exit 1
fi

timeout 60 "$ADB" -s "$SERIAL" shell dumpsys package com.termux > "$ART/package-dump.txt" 2>&1 || true
grep -E 'versionName|versionCode|codePath|pkgFlags|DEBUGGABLE' "$ART/package-dump.txt" | head -n 8 || true
timeout 30 "$ADB" -s "$SERIAL" shell "run-as com.termux id" > "$ART/run-as-check.txt" 2>&1
RUN_AS_RC=$?
cat "$ART/run-as-check.txt"
if [ "$RUN_AS_RC" -eq 0 ]; then
  pass "run-as" "$(tr -d '\r\n' < "$ART/run-as-check.txt")"
else
  fail "run-as" "run-as com.termux failed; cannot execute in-prefix smoke tests"
  exit 1
fi

timeout 30 "$ADB" -s "$SERIAL" push scripts/emulator-bootstrap-probe.sh /data/local/tmp/termux-bootstrap-probe.sh > "$ART/push-probe.log" 2>&1 || true
timeout 20 "$ADB" -s "$SERIAL" shell "chmod 644 /data/local/tmp/termux-bootstrap-probe.sh" >> "$ART/push-probe.log" 2>&1 || true
timeout 30 "$ADB" -s "$SERIAL" push scripts/run-with-groups.armv7 /data/local/tmp/run-with-groups >> "$ART/push-probe.log" 2>&1 || true
timeout 20 "$ADB" -s "$SERIAL" shell "chmod 755 /data/local/tmp/run-with-groups" >> "$ART/push-probe.log" 2>&1 || true
APP_UID="$(tr -d '\r' < "$ART/package-dump.txt" 2>/dev/null | sed -nE 's/^ *userId=([0-9]+).*/\1/p' | head -n 1 || true)"
APP_GIDS="$(tr -d '\r' < "$ART/package-dump.txt" 2>/dev/null | sed -nE 's/^ *userId=[0-9]+ gids=\[([0-9][0-9, ]*)\].*/\1/p' | head -n 1 | tr -d ' ' || true)"
[ -n "$APP_UID" ] || APP_UID="$(sed -nE 's/^uid=([0-9]+).*/\1/p' "$ART/run-as-check.txt" 2>/dev/null | head -n 1 || true)"
HELPER_CHECK="$(timeout 20 "$ADB" -s "$SERIAL" shell "/data/local/tmp/run-with-groups ${APP_UID:-10047} ${APP_UID:-10047} ${APP_GIDS:-3003} /system/bin/id" 2>&1 | tr -d '\r' | head -n 3 | tr '\n' ' ' | cut -c1-220 || true)"
printf '%s\n' "app_uid=${APP_UID:-?} app_gids=${APP_GIDS:-?} helper_check=${HELPER_CHECK}" > "$ART/run-with-groups-check.txt"
echo "run-with-groups check: $HELPER_CHECK"

if [ "$MANUAL_BOOTSTRAP" = "true" ] || [ "$MANUAL_BOOTSTRAP" = "1" ]; then
  manual_bootstrap_stage
fi

# ---------------------------------------------------------------------------
CURRENT_STAGE="activity-launch"
echo "== Launching com.termux/.app.TermuxActivity =="
timeout 20 "$ADB" -s "$SERIAL" shell "logcat -c" >/dev/null 2>&1 || true
timeout 60 "$ADB" -s "$SERIAL" shell "am start -W -n com.termux/.app.TermuxActivity" > "$ART/am-start.log" 2>&1 || true
AM_RC=$?
cat "$ART/am-start.log"
if grep -qE '^(Error:|Exception|.*Permission Denial)' "$ART/am-start.log"; then
  fail "activity-launch" "am start reported an error; see am-start.log"
  capture_guest_diagnostics "am-start-error"
  exit 1
elif grep -q 'Status: ok' "$ART/am-start.log"; then
  pass "activity-launch" "com.termux/.app.TermuxActivity started (Status: ok)"
elif grep -q 'Activity: com\.termux/\.app\.TermuxActivity' "$ART/am-start.log"; then
  warn "activity-launch" "am start -W reported timeout (cold start slow); polling bootstrap and process health"
else
  fail "activity-launch" "am start output did not mention com.termux/.app.TermuxActivity"
  capture_guest_diagnostics "am-start-unknown"
  exit 1
fi

# ---------------------------------------------------------------------------
CURRENT_STAGE="bootstrap"
echo "== Waiting for embedded bootstrap extraction (timeout ${BOOTSTRAP_TIMEOUT}s) =="
BS_START="$(date +%s)"
BS_NEXT_REPORT=0
BS_OK=0
DEAD_POLLS=0
SAW_USR=0
while :; do
  NOW="$(date +%s)"
  BS_ELAPSED=$(( NOW - BS_START ))
  if ! emulator_alive; then
    fail "bootstrap-extraction" "emulator exited during bootstrap wait after ${BS_ELAPSED}s"
    exit 1
  fi
  # Do NOT use adb shell exit codes on API 17 (remote status is not
  # propagated); require an explicit marker in stdout.
  BOOT_CHECK="$(timeout 30 "$ADB" -s "$SERIAL" shell "run-as com.termux sh -c 'test -f $PREFIX_DIR/bin/bash && test -f $PREFIX_DIR/bin/login && echo BOOTSTRAP_PRESENT'" 2>&1 | tr -d '\r' || true)"
  case "$BOOT_CHECK" in
    *BOOTSTRAP_PRESENT*)
      BS_OK=1
      BOOTSTRAP_SECONDS="$BS_ELAPSED"
      echo "bootstrap files present after ${BS_ELAPSED}s"
      dump_prefix_present
      break
      ;;
  esac

  # The extraction window can be shorter than one poll: watch for usr/ or
  # usr-staging/ appearing and then disappearing, which is TermuxInstaller's
  # failure path (show dialog + delete prefix) when second-stage fails.
  FILE_DIRS="$(timeout 20 "$ADB" -s "$SERIAL" shell "ls /data/data/com.termux/files 2>/dev/null" 2>/dev/null | tr -d '\r' || true)"
  case "$FILE_DIRS" in
    *usr*) SAW_USR=1 ;;
  esac
  if [ "$SAW_USR" = "1" ] && ! printf '%s\n' "$FILE_DIRS" | grep -q -E '^usr$|^usr-staging$'; then
    echo "prefix/usr-staging disappeared after extraction at +${BS_ELAPSED}s (TermuxInstaller second-stage failure delete)"
    capture_bootstrap_error_ui "bootstrap-vanished"
    capture_guest_diagnostics "bootstrap-vanished"
    UI_TEXT="$(grep -a -o 'text="[^"]*"' "$ART/diag/ui-dump-bootstrap-vanished.xml" 2>/dev/null | sed -E 's/^text="//; s/"$//; s/&#10;/ | /g; s/&quot;/"/g; s/&amp;/\&/g' | grep -a -i -E 'bootstrap|error|exit|link|symbol|not found|command|cannot|stage' | head -n 4 | tr '\n' '|' | cut -c1-300 || true)"
    fail "bootstrap-extraction" "prefix vanished after extraction: TermuxInstaller second-stage failed and deleted usr/ (ui: ${UI_TEXT:-see artifacts/diag/ui-dump})"
    exit 1
  fi

  # Native crash tombstone means the app process died (COM.termux may be
  # restarted as a sticky service, so process-alive alone is misleading).
  TB_COUNT="$(timeout 20 "$ADB" -s "$SERIAL" shell "ls /data/tombstones 2>/dev/null" 2>/dev/null | tr -d '\r' | grep -a -c '^tombstone_' || true)"
  if [ "${TB_COUNT:-0}" -gt 0 ]; then
    echo "Tombstone(s) present (${TB_COUNT}) during bootstrap; capturing diagnostics"
    capture_guest_diagnostics "tombstone-${BS_ELAPSED}s"
    TB_SIG="$(tr -d '\000' < "$ART/diag/tombstone_00" 2>/dev/null | grep -a -E '^signal |^pid: |#00 |#01 ' | head -n 5 | tr '\n' '|' | cut -c1-300 || true)"
    fail "bootstrap-extraction" "native crash during bootstrap: ${TB_SIG:-see artifacts/diag/tombstone_00}"
    exit 1
  fi

  # TermuxCrashUtils writes $HOME/crash_log.md on uncaught exceptions.
  CRASH_CHECK="$(timeout 25 "$ADB" -s "$SERIAL" shell "run-as com.termux sh -c 'test -f /data/data/com.termux/files/home/crash_log.md && echo CRASHLOG_PRESENT'" 2>&1 | tr -d '\r' || true)"
  case "$CRASH_CHECK" in
    *CRASHLOG_PRESENT*)
      echo "Termux wrote crash_log.md during bootstrap; capturing diagnostics"
      capture_guest_diagnostics "crashlog-${BS_ELAPSED}s"
      CRASH_HEAD="$(timeout 20 "$ADB" -s "$SERIAL" shell "run-as com.termux cat /data/data/com.termux/files/home/crash_log.md" 2>/dev/null | tr -d '\000\r' | grep -a -E 'Exception|Error|Caused by|at com\.termux' | head -n 4 | tr '\n' '|' | cut -c1-300 || true)"
      fail "bootstrap-extraction" "com.termux crashed during bootstrap: ${CRASH_HEAD:-see artifacts/diag/crash-log.md}"
      exit 1
      ;;
  esac

  PROC_NOW="$(timeout 20 "$ADB" -s "$SERIAL" shell "ps" 2>/dev/null | tr -d '\r' | grep -c 'com\.termux' || true)"
  if [ "${PROC_NOW:-0}" -eq 0 ]; then
    DEAD_POLLS=$((DEAD_POLLS + 1))
  else
    DEAD_POLLS=0
  fi

  if [ "$BS_ELAPSED" -ge "$BS_NEXT_REPORT" ]; then
    FILES_NOW="$(timeout 25 "$ADB" -s "$SERIAL" shell "run-as com.termux ls -la /data/data/com.termux/files 2>&1" | tr -d '\r' | tr '\n' ' ' | cut -c1-240 || true)"
    echo "[bootstrap +${BS_ELAPSED}s] proc_com_termux=${PROC_NOW:-0} files=[${FILES_NOW}]"
    BS_NEXT_REPORT=$(( BS_ELAPSED + 15 ))
  fi
  if [ "$BS_ELAPSED" -ge 45 ] && [ "${BS_DIAG45:-0}" != "1" ]; then
    BS_DIAG45=1
    echo "Capturing mid-bootstrap diagnostics at +${BS_ELAPSED}s"
    capture_guest_diagnostics "progress-${BS_ELAPSED}s"
  fi
  if [ "$BS_ELAPSED" -ge "$BOOTSTRAP_STALL" ]; then
    echo "Bootstrap did not extract within ${BOOTSTRAP_STALL}s (process count ${PROC_NOW:-0}); capturing diagnostics"
    capture_guest_diagnostics "stalled-${BS_ELAPSED}s"
    fail "bootstrap-extraction" "bootstrap prefix still absent after ${BS_ELAPSED}s (proc_com_termux=${PROC_NOW:-0}; see artifacts/diag/)"
    exit 1
  fi

  if [ "$DEAD_POLLS" -ge 2 ]; then
    echo "com.termux process is not running and bootstrap did not extract after ${BS_ELAPSED}s; capturing diagnostics"
    capture_guest_diagnostics "dead-${BS_ELAPSED}s"
    PROCS_DUMP="$(timeout 20 "$ADB" -s "$SERIAL" shell "ps" 2>/dev/null | tr -d '\r' | grep -E 'com\.termux|zygote' | head -n 5 | tr '\n' '|' | cut -c1-200 || true)"
    fail "bootstrap-extraction" "com.termux process died before extracting bootstrap (ps: ${PROCS_DUMP:-none}; see artifacts/diag/)"
    exit 1
  fi
  if [ "$BS_ELAPSED" -ge "$BOOTSTRAP_TIMEOUT" ]; then
    fail "bootstrap-extraction" "timed out after ${BS_ELAPSED}s waiting for $PREFIX_DIR/bin/bash and login"
    capture_guest_diagnostics "timeout"
    exit 1
  fi
  sleep 8
done
if [ "$BS_OK" != "1" ]; then
  fail "bootstrap-extraction" "bootstrap files not found"
  exit 1
fi
# Let the activity finish switching from installer to terminal session. If the
# second stage fails, TermuxInstaller shows a Bootstrap Error dialog and deletes
# files/usr; detect that deletion and capture the dialog/notification text.
STABLE=0
VANISHED=0
while [ "$STABLE" -lt 8 ]; do
  sleep 1
  CHK="$(timeout 20 "$ADB" -s "$SERIAL" shell "run-as com.termux sh -c 'test -x $PREFIX_DIR/bin/bash && test -x $PREFIX_DIR/bin/login && test -f $PREFIX_DIR/lib/libtermux-exec-ld-preload.so && echo PRESENT_NOW'" 2>&1 | tr -d '\r' || true)"
  case "$CHK" in
    *PRESENT_NOW*) STABLE=$((STABLE + 1)) ;;
    *) VANISHED=1; echo "prefix disappeared after ${STABLE}s stability (Termux second-stage failure path)"; break ;;
  esac
done
if [ "$VANISHED" = "1" ]; then
  capture_bootstrap_error_ui "bootstrap-vanished"
  capture_guest_diagnostics "bootstrap-vanished"
  UI_TEXT="$(grep -a -o 'text="[^"]*"' "$ART/diag/ui-dump-bootstrap-vanished.xml" 2>/dev/null | sed -E 's/^text="//; s/"$//; s/&#10;/ | /g; s/&quot;/"/g; s/&amp;/\&/g' | grep -a -i -E 'bootstrap|error|exit|link|symbol|not found|command|cannot|stage' | head -n 4 | tr '\n' '|' | cut -c1-300 || true)"
  PROBE_TEXT="$(tr '\n' ';' < "$ART/diag/prefix-shell-probes.txt" 2>/dev/null | cut -c1-260 || true)"
  fail "bootstrap-extraction" "prefix vanished after extraction: second-stage failed and Termux deleted usr/ (probes: ${PROBE_TEXT}; ui: ${UI_TEXT:-see artifacts/diag/ui-dump})"
  exit 1
fi
timeout 30 "$ADB" -s "$SERIAL" shell "run-as com.termux ls -l $PREFIX_DIR/bin/bash $PREFIX_DIR/bin/login $PREFIX_DIR/bin/apt $PREFIX_DIR/bin/dpkg $PREFIX_DIR/lib/libandroid-support.so $PREFIX_DIR/lib/libtermux-exec-ld-preload.so $PREFIX_DIR/etc/apt/sources.list" > "$ART/bootstrap-files.txt" 2>&1 || true
cat "$ART/bootstrap-files.txt" 2>/dev/null || true
BOOT_FILES_CHECK="$(timeout 25 "$ADB" -s "$SERIAL" shell "run-as com.termux sh -c 'test -x $PREFIX_DIR/bin/bash && test -x $PREFIX_DIR/bin/login && test -f $PREFIX_DIR/lib/libtermux-exec-ld-preload.so && echo BOOT_FILES_OK'" 2>&1 | tr -d '\r' || true)"
case "$BOOT_FILES_CHECK" in
  *BOOT_FILES_OK*)
    if [ "$MANUAL_STAGED" = "1" ]; then
      pass "bootstrap-extraction" "manual pre-staged prefix present after ${BOOTSTRAP_SECONDS}s (TermuxInstaller extraction/second-stage bypassed for diagnosis)"
    else
      pass "bootstrap-extraction" "bash/login/libtermux-exec present after ${BOOTSTRAP_SECONDS}s; embedded bootstrap extracted by TermuxActivity"
    fi
    ;;
  *)
    fail "bootstrap-extraction" "bootstrap marker appeared earlier but bash/login/libtermux-exec are missing now"
    capture_guest_diagnostics "bootstrap-vanished"
    exit 1
    ;;
esac

SECOND_STAGE_CHECK="$(timeout 25 "$ADB" -s "$SERIAL" shell "run-as com.termux sh -c 'test -f $PREFIX_DIR/etc/termux/bootstrap/termux-bootstrap-second-stage.sh && echo SECOND_STAGE_PRESENT'" 2>&1 | tr -d '\r' || true)"
case "$SECOND_STAGE_CHECK" in
  *SECOND_STAGE_PRESENT*) info "bootstrap-second-stage" "script present in prefix (should have run during extraction)" ;;
  *) info "bootstrap-second-stage" "no second-stage script in extracted prefix (optional; bootstrap zip contains none)" ;;
esac

if termux_crashed; then
  fail "no-crash-after-bootstrap" "com.termux appears in crash logcat buffer"
  capture_guest_diagnostics "crash-buffer"
  exit 1
else
  pass "no-crash-after-bootstrap" "no com.termux entry in crash logcat buffer"
fi

# ---------------------------------------------------------------------------
CURRENT_STAGE="prefix-smoke"
echo "== Pushing in-prefix smoke test =="
timeout 60 "$ADB" -s "$SERIAL" push scripts/device-smoke-test.sh /data/local/tmp/termux-device-smoke.sh > "$ART/adb-push-scripts.log" 2>&1 || true
timeout 60 "$ADB" -s "$SERIAL" push scripts/emulator-prefix-wrapper.sh /data/local/tmp/termux-prefix-wrapper.sh >> "$ART/adb-push-scripts.log" 2>&1 || true
cat "$ART/adb-push-scripts.log"
timeout 30 "$ADB" -s "$SERIAL" shell chmod 644 /data/local/tmp/termux-device-smoke.sh /data/local/tmp/termux-prefix-wrapper.sh >> "$ART/adb-push-scripts.log" 2>&1 || true

NET_FLAG="--require-network"
if [ "$REQUIRE_NETWORK" = "false" ] || [ "$REQUIRE_NETWORK" = "0" ]; then
  NET_FLAG="--optional-network"
fi
# run-as drops supplementary groups (notably 3003/inet), and API 17's paranoid
# network blocks AF_INET/DNS without that group. Use the static helper as root
# to set the app's uid/gid/gids from the package dump before running the wrapper.
if [ -n "$APP_UID" ] && [ -n "$HELPER_CHECK" ] && printf '%s' "$HELPER_CHECK" | grep -q "uid=${APP_UID}"; then
  SMOKE_CMD="/data/local/tmp/run-with-groups $APP_UID $APP_UID ${APP_GIDS:-3003} /system/bin/sh /data/local/tmp/termux-prefix-wrapper.sh --package ncurses-utils $NET_FLAG"
else
  SMOKE_CMD="run-as com.termux sh /data/local/tmp/termux-prefix-wrapper.sh --package ncurses-utils $NET_FLAG"
fi
echo "\$ adb shell $SMOKE_CMD"
timeout 1800 "$ADB" -s "$SERIAL" shell "$SMOKE_CMD" > "$ART/prefix-smoke.log" 2>&1
SMOKE_RC=$?
cat "$ART/prefix-smoke.log"
if [ "$SMOKE_RC" -eq 0 ] && grep -q '^RESULT: PASS' "$ART/prefix-smoke.log"; then
  SMOKE_COUNTS="$(grep -E '^PASS=[0-9]+ FAIL=' "$ART/prefix-smoke.log" | tail -n 1 | tr -d '\r' || true)"
  pass "prefix-smoke" "device-smoke-test.sh passed inside Termux prefix (${SMOKE_COUNTS:-exit 0})"
else
  fail "prefix-smoke" "device-smoke-test.sh failed or timed out (exit $SMOKE_RC); see prefix-smoke.log"
fi

# ---------------------------------------------------------------------------
CURRENT_STAGE="post-checks"
echo "== Post-smoke app health checks =="
PS_OUT="$(timeout 30 "$ADB" -s "$SERIAL" shell ps 2>&1 | tr -d '\r' || true)"
if printf '%s\n' "$PS_OUT" | grep -q 'com\.termux'; then
  pass "app-process-alive" "com.termux process is alive after smoke tests"
else
  fail "app-process-alive" "com.termux process is not running after smoke tests"
fi
if printf '%s\n' "$PS_OUT" | grep -qE 'com\.termux/files/usr/bin/(login|bash|sh)'; then
  pass "terminal-session-process" "Termux prefix shell/login process is running"
else
  warn "terminal-session-process" "no com.termux/files/usr/bin/{login,bash,sh} process seen in ps (see ps.txt)"
fi

TOP_OUT="$(timeout 30 "$ADB" -s "$SERIAL" shell dumpsys activity top 2>&1 | tr -d '\r' || true)"
printf '%s\n' "$TOP_OUT" > "$ART/activity-top.txt"
if printf '%s\n' "$TOP_OUT" | grep -q 'ACTIVITY com\.termux/'; then
  pass "foreground-activity" "$(printf '%s\n' "$TOP_OUT" | grep 'ACTIVITY com\.termux/' | head -n 1)"
else
  warn "foreground-activity" "dumpsys activity top does not list com.termux as top activity"
fi

CRASH_OUT="$(timeout 30 "$ADB" -s "$SERIAL" logcat -d -v brief -b crash 2>&1 | tr -d '\r' || true)"
if printf '%s\n' "$CRASH_OUT" | grep -q 'com\.termux'; then
  printf '%s\n' "$CRASH_OUT"
  fail "no-final-crash" "com.termux appears in crash logcat buffer"
else
  pass "no-final-crash" "no com.termux entry in crash logcat buffer"
fi

CRASHES_ALL="$(timeout 35 "$ADB" -s "$SERIAL" logcat -d -v threadtime 2>/dev/null | grep -c 'FATAL EXCEPTION' || true)"
info "logcat-fatal-count" "FATAL EXCEPTION lines in full logcat: ${CRASHES_ALL:-0} (see logcat-full.txt for process attribution)"

# capture a screenshot while Termux is still foreground
timeout 35 "$ADB" -s "$SERIAL" shell screencap -p /data/local/tmp/smoke-screen.png > "$ART/screencap.log" 2>&1 || true
timeout 35 "$ADB" -s "$SERIAL" pull /data/local/tmp/smoke-screen.png "$ART/screenshot.png" >/dev/null 2>&1 || true
if [ -s "$ART/screenshot.png" ]; then
  info "screenshot" "$(stat -c %s "$ART/screenshot.png") bytes captured"
else
  warn "screenshot" "screencap did not produce a non-empty screenshot.png"
fi

CURRENT_STAGE="done"
if [ "$FAILED" -eq 0 ]; then
  echo "== ALL CHECKS PASSED =="
  exit 0
else
  echo "== SMOKE TEST FAILED =="
  exit 1
fi
