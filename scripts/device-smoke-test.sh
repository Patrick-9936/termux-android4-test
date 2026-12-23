#!/data/data/com.termux/files/usr/bin/bash
# device-smoke-test.sh — Termux Android 4.2.2 (API 17) diagnostic smoke test.
#
# Runs inside Termux on a real device (e.g. Samsung SM-T110), or inside the
# emulator prefix via `adb shell run-as com.termux` using emulator-prefix-wrapper.sh.
# Produces a timestamped report in $HOME and prints it.
#
# Usage:
#   bash device-smoke-test.sh [--package NAME] [--optional-network|--skip-network]
#                             [--report-dir DIR]
#
# Exit status: 0 if all required checks pass, 1 otherwise.
#   --optional-network : still run network/apt tests, but count failures as WARN (exit stays 0 if core checks pass)
#   --skip-network     : skip ping/curl/apt/pkg install tests entirely
set -u

PREFIX="${PREFIX:-/data/data/com.termux/files/usr}"
if [ "$PREFIX" = "/data/data/com.termux/files/usr" ]; then
  HOME="/data/data/com.termux/files/home"
else
  HOME="${HOME:-/data/data/com.termux/files/home}"
fi

PACKAGE="${SMOKE_PACKAGE:-ncurses-utils}"
NETWORK_MODE="${SMOKE_NETWORK_MODE:-require}"   # require | optional | skip
REPORT_DIR="${SMOKE_REPORT_DIR:-$HOME}"
EXPORT_DIR="${SMOKE_EXPORT_DIR:-/sdcard/Download}"
EXPORT_FILE="$EXPORT_DIR/termux-smoke.txt"
EXPECT_SDK="${EXPECT_SDK:-17}"

usage() {
  cat <<'EOF'
Usage: bash device-smoke-test.sh [options]

Options:
  --package NAME       Package to install from the configured APT repo (default: ncurses-utils)
  --require-network    Fail if network / apt update / pkg install fail (default)
  --optional-network   Run network / apt tests, but report failures as WARN and do not fail exit status
  --skip-network       Skip network, apt update and pkg install tests
  --report-dir DIR     Directory for the saved report (default: $HOME)
  --export-dir DIR     Also write an ASCII copy to DIR/termux-smoke.txt (default: /sdcard/Download)
  --no-export          Do not write the /sdcard/Download/termux-smoke.txt copy
  --help               Show this help
EOF
}

EXPORT=1
while [ $# -gt 0 ]; do
  case "$1" in
    --package)
      [ $# -ge 2 ] || { echo "ERROR: --package needs a value" >&2; exit 2; }
      PACKAGE="$2"; shift 2 ;;
    --package=*)
      PACKAGE="${1#*=}"; shift ;;
    --require-network)
      NETWORK_MODE=require; shift ;;
    --optional-network)
      NETWORK_MODE=optional; shift ;;
    --skip-network)
      NETWORK_MODE=skip; shift ;;
    --report-dir)
      [ $# -ge 2 ] || { echo "ERROR: --report-dir needs a value" >&2; exit 2; }
      REPORT_DIR="$2"; shift 2 ;;
    --report-dir=*)
      REPORT_DIR="${1#*=}"; shift ;;
    --export-dir)
      [ $# -ge 2 ] || { echo "ERROR: --export-dir needs a value" >&2; exit 2; }
      EXPORT_DIR="$2"; EXPORT_FILE="$EXPORT_DIR/termux-smoke.txt"; shift 2 ;;
    --export-dir=*)
      EXPORT_DIR="${1#*=}"; EXPORT_FILE="$EXPORT_DIR/termux-smoke.txt"; shift ;;
    --no-export)
      EXPORT=0; shift ;;
    --help|-h)
      usage; exit 0 ;;
    *)
      echo "ERROR: unknown option: $1" >&2
      usage >&2
      exit 2 ;;
  esac
done

# If invoked from a bare shell (for example `run-as com.termux sh script`),
# re-exec under the Termux prefix bash with the same environment login uses.
if [ -x "$PREFIX/bin/bash" ] && [ -f "$PREFIX/lib/libandroid-compat.so" ] && [ "${TERMUX_SMOKE_REEXEC:-0}" != "1" ]; then
  need_reexec=0
  case ":$PATH:" in
    *":$PREFIX/bin:"*) : ;;
    *) need_reexec=1 ;;
  esac
  case "${LD_PRELOAD:-}" in
    *libandroid-compat.so*) : ;;
    *) need_reexec=1 ;;
  esac
  if [ "$need_reexec" = "1" ]; then
    export PREFIX HOME TERMUX_SMOKE_REEXEC=1
    export PATH="$PREFIX/bin:$PATH"
    export LD_LIBRARY_PATH="$PREFIX/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
    export LD_PRELOAD="$PREFIX/lib/libandroid-compat.so:$PREFIX/lib/libtermux-exec-ld-preload.so"
    export TMPDIR="${TMPDIR:-$PREFIX/tmp}"
    export TERM="${TERM:-xterm-256color}"
    mkdir -p "$TMPDIR" 2>/dev/null || true
    exec "$PREFIX/bin/bash" "$0" "$@"
  fi
fi

TMPDIR="${TMPDIR:-$PREFIX/tmp}"
if ! mkdir -p "$TMPDIR" 2>/dev/null || [ ! -w "$TMPDIR" ]; then
  TMPDIR="$HOME"
fi
mkdir -p "$REPORT_DIR" 2>/dev/null || REPORT_DIR="$TMPDIR"
REPORT_FILE="$REPORT_DIR/termux-smoke-$(date +%Y%m%d-%H%M%S 2>/dev/null || echo run).txt"
if ! ( : > "$REPORT_FILE" ) 2>/dev/null; then
  REPORT_DIR="$TMPDIR"
  REPORT_FILE="$REPORT_DIR/termux-smoke-$(date +%Y%m%d-%H%M%S 2>/dev/null || echo run).txt"
  : > "$REPORT_FILE" 2>/dev/null || REPORT_FILE=""
fi

if [ -n "$REPORT_FILE" ] && [ -w "$REPORT_FILE" ]; then
  exec > >(tee "$REPORT_FILE") 2>&1
fi

PASS=0
FAIL=0
WARN=0
SKIP=0

section() { printf '\n===== %s =====\n' "$*"; }
pass()    { PASS=$((PASS + 1)); printf 'PASS: %s\n' "$*"; }
fail()    { FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$*"; }
warn()    { WARN=$((WARN + 1)); printf 'WARN: %s\n' "$*"; }
skip()    { SKIP=$((SKIP + 1)); printf 'SKIP: %s\n' "$*"; }
info()    { printf 'INFO: %s\n' "$*"; }
net_fail() {
  if [ "$NETWORK_MODE" = "require" ]; then
    fail "$*"
  else
    warn "$* (network tests optional)"
  fi
}
have() { command -v "$1" >/dev/null 2>&1; }
# v0.4 bootstrap coreutils `sleep`/`timeout` applets segfault on API 17, so
# avoid them: use the system /system/bin/sleep and a shell timeout wrapper.
SAFE_SLEEP="/system/bin/sleep"
[ -x "$SAFE_SLEEP" ] || SAFE_SLEEP="sleep"
sleep_safe() { "$SAFE_SLEEP" "$@" 2>/dev/null || true; }
take_first_line() { local s; s="$(cat)"; printf '%s' "${s%%$'\n'*}"; }
run_timeout() {
  local secs="$1"; shift
  "$@" &
  local pid=$!
  local i=0
  while kill -0 "$pid" 2>/dev/null; do
    if [ "$i" -ge "$secs" ]; then
      kill -TERM "$pid" 2>/dev/null
      sleep_safe 1
      kill -KILL "$pid" 2>/dev/null
      wait "$pid" 2>/dev/null
      return 124
    fi
    sleep_safe 1
    i=$((i + 1))
  done
  wait "$pid"
}
tmpfile() {
  mktemp "$TMPDIR/smoke.XXXXXX" 2>/dev/null || printf '%s/smoke.%s\n' "$TMPDIR" "$$"
}

echo "Termux API 17 smoke test"
echo "Started: $(date 2>/dev/null || echo unknown)"
echo "Report: ${REPORT_FILE:-not saved}"
echo "Invocation: PREFIX=$PREFIX HOME=$HOME"
echo "Network mode: $NETWORK_MODE; test package: ${PACKAGE:-<none>}; expected SDK: $EXPECT_SDK"

# ---------------------------------------------------------------------------
section "1. Device and Android properties"
# ---------------------------------------------------------------------------
getprop_val() {
  if [ -x /system/bin/getprop ]; then
    run_timeout 10 /system/bin/getprop "$1" 2>/dev/null | tr -d '\r' | head -n 1
  elif have getprop; then
    run_timeout 10 getprop "$1" 2>/dev/null | tr -d '\r' | head -n 1
  fi
}

SDK="$(getprop_val ro.build.version.sdk)"
RELEASE="$(getprop_val ro.build.version.release)"
MODEL="$(getprop_val ro.product.model)"
DEVICE="$(getprop_val ro.product.device)"
ABI="$(getprop_val ro.product.cpu.abi)"
ABI2="$(getprop_val ro.product.cpu.abi2)"
FINGERPRINT="$(getprop_val ro.build.fingerprint)"
DNS1="$(getprop_val net.dns1)"
info "ro.build.version.release=$RELEASE"
info "ro.build.version.sdk=$SDK"
info "ro.product.model=$MODEL ro.product.device=$DEVICE"
info "ro.product.cpu.abi=$ABI ro.product.cpu.abi2=$ABI2"
info "ro.build.fingerprint=$FINGERPRINT"
info "net.dns1=$DNS1"

if [ "$SDK" = "$EXPECT_SDK" ]; then
  pass "Android SDK is $SDK"
else
  fail "Android SDK is '${SDK:-unknown}', expected $EXPECT_SDK"
fi
case "$ABI" in
  armeabi-v7a|armeabi) pass "ABI is $ABI" ;;
  *) warn "ABI is '${ABI:-unknown}' (expected armeabi-v7a)" ;;
esac

# ---------------------------------------------------------------------------
section "2. Shell, environment and prefix"
# ---------------------------------------------------------------------------
info "uname: $(uname -a 2>&1)"
info "id: $(id 2>&1)"
info "SHELL=${SHELL:-} PREFIX=${PREFIX:-} HOME=${HOME:-} TMPDIR=${TMPDIR:-} TERM=${TERM:-}"
info "LD_LIBRARY_PATH=${LD_LIBRARY_PATH:-}"
info "LD_PRELOAD=${LD_PRELOAD:-}"
info "PATH=${PATH:-}"

case "$(uname -m 2>/dev/null)" in
  armv7*|armv8*) pass "kernel machine $(uname -m) is 32-bit ARM" ;;
  *) warn "kernel machine is '$(uname -m 2>/dev/null)' (expected armv7l/armv8l)" ;;
esac

case "${LD_PRELOAD:-}" in
  *libandroid-compat.so*) pass "LD_PRELOAD includes libandroid-compat.so" ;;
  *) fail "LD_PRELOAD does not include libandroid-compat.so (login preload missing?)" ;;
esac
case "${LD_PRELOAD:-}" in
  *libtermux-exec-ld-preload.so*) pass "LD_PRELOAD includes libtermux-exec-ld-preload.so" ;;
  *) warn "LD_PRELOAD does not include libtermux-exec-ld-preload.so" ;;
esac

if [ -w "$PREFIX" ] && [ -w "$PREFIX/tmp" ]; then
  pass "prefix and prefix/tmp are writable"
else
  fail "prefix or prefix/tmp is not writable"
  ls -ld "$PREFIX" "$PREFIX/tmp" 2>&1 || true
fi

if ( touch "$PREFIX/tmp/.smoke-write-test" ) 2>/dev/null; then
  rm -f "$PREFIX/tmp/.smoke-write-test"
  pass "create/remove file in prefix/tmp"
else
  fail "cannot create file in prefix/tmp"
fi

if [ -w "$HOME" ]; then
  pass "home directory is writable"
else
  fail "home directory is not writable: $HOME"
fi

echo "--- prefix layout ---"
ls -ld "$PREFIX" "$PREFIX/bin" "$PREFIX/lib" "$PREFIX/etc" "$PREFIX/var" "$HOME" 2>&1 || true
df "$PREFIX" 2>&1 || true

# ---------------------------------------------------------------------------
section "3. Bootstrap binaries, libraries and symlinks"
# ---------------------------------------------------------------------------
for f in \
  "$PREFIX/bin/bash" \
  "$PREFIX/bin/login" \
  "$PREFIX/bin/apt" \
  "$PREFIX/bin/apt-get" \
  "$PREFIX/bin/dpkg" \
  "$PREFIX/bin/pkg" \
  "$PREFIX/bin/curl" \
  "$PREFIX/bin/sh" \
  "$PREFIX/lib/libandroid-compat.so" \
  "$PREFIX/lib/libtermux-exec-ld-preload.so" \
  "$PREFIX/etc/apt/sources.list" \
  "$PREFIX/etc/tls/cert.pem"; do
  if [ -e "$f" ]; then
    pass "exists: $f"
  else
    fail "missing: $f"
  fi
done

for f in "$PREFIX/bin/bash" "$PREFIX/bin/login" "$PREFIX/bin/apt" "$PREFIX/bin/dpkg" "$PREFIX/bin/curl"; do
  if [ -x "$f" ]; then
    pass "executable: $f"
  else
    fail "not executable: $f"
  fi
done

echo "--- key files ---"
ls -l "$PREFIX/bin/bash" "$PREFIX/bin/login" "$PREFIX/bin/apt" "$PREFIX/bin/dpkg" "$PREFIX/bin/pkg" \
      "$PREFIX/bin/sh" "$PREFIX/lib/libandroid-compat.so" "$PREFIX/lib/libtermux-exec-ld-preload.so" 2>&1 || true
info "symlinks in \$PREFIX/bin: $(find "$PREFIX/bin" -type l 2>/dev/null | wc -l | tr -d ' ')"
info "sh -> $(readlink "$PREFIX/bin/sh" 2>/dev/null || echo '<not a symlink>')"

echo "--- binary versions ---"
info "bash: $(run_timeout 15 "$PREFIX/bin/bash" --version 2>&1 | take_first_line)"
info "apt: $(run_timeout 15 "$PREFIX/bin/apt" --version 2>&1 | take_first_line)"
info "dpkg: $(run_timeout 15 "$PREFIX/bin/dpkg" --version 2>&1 | take_first_line | tr '\n' ' ')"
info "curl: $(run_timeout 15 "$PREFIX/bin/curl" --version 2>&1 | take_first_line)"
info "installed packages: $(run_timeout 30 dpkg -l 2>/dev/null | grep -c '^ii')"
info "nano: $(run_timeout 15 nano --version 2>&1 | take_first_line)"
info "unzip: $(run_timeout 15 unzip -v 2>&1 | take_first_line)"
info "busybox: $(run_timeout 15 busybox 2>&1 | take_first_line)"
info "patch: $(run_timeout 15 patch --version 2>&1 | take_first_line)"
for tool in nano unzip busybox patch; do
  if have "$tool" && run_timeout 15 "$tool" --version >/dev/null 2>&1; then
    pass "$tool runs"
  elif have "$tool" && run_timeout 15 "$tool" -v >/dev/null 2>&1; then
    pass "$tool runs"
  elif [ "$tool" = "busybox" ] && have busybox && run_timeout 15 busybox true >/dev/null 2>&1; then
    pass "busybox runs"
  else
    warn "$tool did not run (missing or nonzero exit)"
  fi
done

# coreutils sleep/timeout regression checks (v0.4 bootstrap segfaulted on API 17)
if run_timeout 10 "$PREFIX/bin/sleep" 0.1 >/dev/null 2>&1; then
  pass "coreutils sleep 0.1"
else
  fail "coreutils sleep 0.1 failed"
fi
if run_timeout 10 "$PREFIX/bin/timeout" 1 true >/dev/null 2>&1; then
  pass "coreutils timeout 1 true"
else
  fail "coreutils timeout 1 true failed"
fi
SLEEP_FOR_TIMEOUT="/bin/sleep"
[ -x "$SLEEP_FOR_TIMEOUT" ] || SLEEP_FOR_TIMEOUT="/system/bin/sleep"
run_timeout 10 "$PREFIX/bin/timeout" 1 "$SLEEP_FOR_TIMEOUT" 5 >/dev/null 2>&1
t124_rc=$?
if [ "$t124_rc" -eq 124 ]; then
  pass "coreutils timeout 1 $SLEEP_FOR_TIMEOUT 5 exits 124"
else
  fail "coreutils timeout 1 $SLEEP_FOR_TIMEOUT 5 exit=$t124_rc (expected 124)"
fi

if run_timeout 30 "$PREFIX/bin/bash" -c 'echo ok; exit 0' >/dev/null 2>&1; then
  pass "prefix bash executes a command"
else
  fail "prefix bash failed to execute a command"
fi
if run_timeout 30 "$PREFIX/bin/dpkg" --audit >"$TMPDIR/dpkg-audit.txt" 2>&1; then
  pass "dpkg --audit clean"
else
  warn "dpkg --audit reported issues: $(head -c 300 "$TMPDIR/dpkg-audit.txt" | tr '\n' ' ')"
fi

echo "--- apt sources ---"
cat "$PREFIX/etc/apt/sources.list" 2>&1 || true

echo "--- optional second-stage marker ---"
if [ -f "$PREFIX/etc/termux/bootstrap/termux-bootstrap-second-stage.sh" ]; then
  info "second-stage script is present in prefix"
else
  info "no second-stage script in prefix (optional; bootstrap zip has none)"
fi

# ---------------------------------------------------------------------------
section "4. Network, DNS and HTTPS"
# ---------------------------------------------------------------------------
if [ "$NETWORK_MODE" = "skip" ]; then
  skip "network tests skipped (--skip-network)"
else
  if have ping; then
    ping_out="$(run_timeout 20 ping -c 2 8.8.8.8 2>&1)"
    ping_rc=$?
    printf '%s\n' "$ping_out" | tail -n 4
    if [ "$ping_rc" -eq 0 ]; then
      pass "ping 8.8.8.8 succeeded"
    else
      warn "ping 8.8.8.8 failed (exit $ping_rc; ICMP may be filtered or unavailable to app UID)"
    fi
  else
    warn "ping not found in PATH"
  fi

  curl_file="$(tmpfile)"
  curl_out="$(run_timeout 60 curl -fsSL --connect-timeout 20 --max-time 45 \
    -o /dev/null \
    -w 'http_code=%{http_code} time_total=%{time_total} ssl_verify_result=%{ssl_verify_result}' \
    https://patrick-9936.github.io/termux-packages-android4/apt/dists/stable/Release 2>&1)"
  curl_rc=$?
  printf '%s\n' "$curl_out"
  if [ "$curl_rc" -eq 0 ]; then
    pass "curl HTTPS request to apt repository succeeded"
  else
    net_fail "curl HTTPS request to apt repository failed (exit $curl_rc)"
  fi
  rm -f "$curl_file"
fi

# ---------------------------------------------------------------------------
section "5. apt update"
# ---------------------------------------------------------------------------
if [ "$NETWORK_MODE" = "skip" ]; then
  skip "apt update skipped (--skip-network)"
else
  apt_log="$TMPDIR/smoke-apt-update.log"
  DEBIAN_FRONTEND=noninteractive run_timeout 300 apt update </dev/null 2>&1 | tee "$apt_log"
  apt_rc=${PIPESTATUS[0]}
  if [ "$apt_rc" -eq 0 ]; then
    pass "apt update (exit 0)"
  else
    net_fail "apt update failed (exit $apt_rc)"
  fi
  info "apt lists: $(find "$PREFIX/var/lib/apt/lists" -maxdepth 1 -type f 2>/dev/null | wc -l | tr -d ' ') files, $(du -sh "$PREFIX/var/lib/apt/lists" 2>/dev/null | awk '{print $1}')"
  rm -f "$apt_log"
fi

# ---------------------------------------------------------------------------
section "6. pkg install and installed binary"
# ---------------------------------------------------------------------------
if [ "$NETWORK_MODE" = "skip" ]; then
  skip "pkg install skipped (--skip-network)"
elif [ -z "$PACKAGE" ]; then
  skip "no package requested"
else
  pkg_log="$TMPDIR/smoke-pkg-install.log"
  DEBIAN_FRONTEND=noninteractive run_timeout 600 pkg install -y "$PACKAGE" </dev/null 2>&1 | tee "$pkg_log"
  pkg_rc=${PIPESTATUS[0]}
  if [ "$pkg_rc" -eq 0 ]; then
    pass "pkg install -y $PACKAGE (exit 0)"
  else
    net_fail "pkg install -y $PACKAGE failed (exit $pkg_rc)"
  fi
  rm -f "$pkg_log"

  if run_timeout 30 dpkg -s "$PACKAGE" 2>/dev/null | grep -q '^Status: install ok installed'; then
    pass "dpkg reports $PACKAGE installed"
    info "dpkg version: $(run_timeout 30 dpkg -s "$PACKAGE" 2>/dev/null | grep '^Version:' | head -n 1)"
  else
    net_fail "dpkg status for $PACKAGE is not 'install ok installed'"
  fi

  case "$PACKAGE" in
    ncurses-utils)
      if have tput; then
        tput_v="$(run_timeout 20 tput -V 2>&1)"; tput_rc=$?
        printf 'tput -V -> %s\n' "$tput_v"
        if [ "$tput_rc" -eq 0 ]; then pass "tput -V runs"; else fail "tput -V failed (exit $tput_rc)"; fi
        tput_c="$(run_timeout 20 tput -T xterm colors 2>&1)"; tput_crc=$?
        printf 'tput -T xterm colors -> %s\n' "$tput_c"
        if [ "$tput_crc" -eq 0 ]; then pass "tput reads terminfo database"; else fail "tput failed to read terminfo (exit $tput_crc)"; fi
      else
        fail "tput not found in PATH after installing ncurses-utils"
      fi
      if have infocmp; then
        info "infocmp -V -> $(run_timeout 20 infocmp -V 2>&1 | take_first_line)"
        if run_timeout 20 infocmp -V >/dev/null 2>&1; then pass "infocmp -V runs"; else fail "infocmp -V failed"; fi
      else
        fail "infocmp not found in PATH after installing ncurses-utils"
      fi
      ls -l "$PREFIX/bin/tput" "$PREFIX/bin/infocmp" "$PREFIX/bin/tic" 2>&1 || true
      ;;
    *)
      info "no package-specific binary check for $PACKAGE"
      ;;
  esac
fi

# ---------------------------------------------------------------------------
section "7. logcat (if readable)"
# ---------------------------------------------------------------------------
if have logcat; then
  lc_out="$(tmpfile)"
  lc_err="$(tmpfile)"
  if run_timeout 25 logcat -d >"$lc_out" 2>"$lc_err"; then
    lc_lines="$(wc -l < "$lc_out" | tr -d ' ')"
    pass "logcat -d readable ($lc_lines lines)"
    echo "--- recent Termux / crash-related logcat lines ---"
    grep -iE 'termux|AndroidRuntime|FATAL EXCEPTION|linker|dlopen' "$lc_out" 2>/dev/null | tail -n 40 || true
  else
    lc_rc=$?
    warn "logcat -d not accessible (exit $lc_rc): $(tail -n 3 "$lc_err" 2>/dev/null | tr '\n' ' ')"
  fi
  rm -f "$lc_out" "$lc_err"
else
  warn "logcat not found in PATH"
fi

# ---------------------------------------------------------------------------
section "Summary"
# ---------------------------------------------------------------------------
export_ascii_report() {
  [ "$EXPORT" = "1" ] || return 0
  if [ -z "${REPORT_FILE:-}" ] || [ ! -r "$REPORT_FILE" ]; then
    echo "WARN: no report file to export"
    return 0
  fi
  sleep_safe 1
  mkdir -p "$EXPORT_DIR" 2>/dev/null || true
  if [ -d "$EXPORT_DIR" ] && [ -w "$EXPORT_DIR" ]; then
    if tr -cd '\11\12\15\40-\176' < "$REPORT_FILE" > "$EXPORT_FILE.tmp" 2>/dev/null && mv "$EXPORT_FILE.tmp" "$EXPORT_FILE" 2>/dev/null; then
      echo "ASCII report exported: $EXPORT_FILE ($(wc -c < "$EXPORT_FILE" 2>/dev/null | tr -d ' ') bytes)"
      return 0
    fi
  fi
  echo "WARN: could not write $EXPORT_FILE (export skipped; see $REPORT_FILE)"
}

echo "PASS=$PASS FAIL=$FAIL WARN=$WARN SKIP=$SKIP"
echo "Finished: $(date 2>/dev/null || echo unknown)"
if [ "$FAIL" -eq 0 ]; then
  if [ "$WARN" -gt 0 ]; then
    echo "RESULT: PASS (with $WARN warning(s))"
  else
    echo "RESULT: PASS"
  fi
  if [ -n "${REPORT_FILE:-}" ]; then echo "Report saved: $REPORT_FILE"; fi
  export_ascii_report
  exit 0
else
  echo "RESULT: FAIL ($FAIL failed check(s))"
  if [ -n "${REPORT_FILE:-}" ]; then echo "Report saved: $REPORT_FILE"; fi
  export_ascii_report
  exit 1
fi
