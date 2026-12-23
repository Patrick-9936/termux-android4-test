#!/usr/bin/env bash
# Diagnostic: boot the API 17 armeabi-v7a system image under several emulator
# CPU / kernel variants and probe whether userspace VFP and NEON instructions
# execute. Used to find a configuration where libtermux.so's NEON code runs.
set -uo pipefail

SDK="${ANDROID_SDK_ROOT:?ANDROID_SDK_ROOT must be set}"
export ANDROID_SDK_ROOT="$SDK"
export ANDROID_HOME="$SDK"
export ANDROID_AVD_HOME="${ANDROID_AVD_HOME:-$HOME/.android/avd}"

ADB="$SDK/platform-tools/adb"
EMULATOR="$SDK/emulator/emulator"
AVDMANAGER="$SDK/cmdline-tools/latest/bin/avdmanager"
SYSTEM_IMAGE_DIR="$SDK/system-images/android-17/default/armeabi-v7a"
AVD_NAME="${AVD_NAME:-probe_api17}"
SERIAL="${ANDROID_SERIAL:-emulator-5554}"
ART="${ARTIFACTS_DIR:-$PWD/artifacts/probe}"
BOOT_TIMEOUT="${PROBE_BOOT_TIMEOUT:-150}"
mkdir -p "$ART" "$ANDROID_AVD_HOME"
: > "$ART/results.tsv"
rm -f "$ART/summary.md"

ADB_ONLINE=0
EMU_PID=""

emulator_alive() {
  if [ -n "$EMU_PID" ] && kill -0 "$EMU_PID" 2>/dev/null; then
    return 0
  fi
  pgrep -f "qemu-system-arm" >/dev/null 2>&1
}

stop_emulator() {
  if emulator_alive; then
    timeout 12 "$ADB" -s "$SERIAL" emu kill >/dev/null 2>&1 || true
    for _ in 1 2 3 4 5 6; do
      emulator_alive || break
      sleep 1
    done
    if emulator_alive; then
      [ -n "$EMU_PID" ] && kill "$EMU_PID" 2>/dev/null
      pkill -f "qemu-system-arm" 2>/dev/null
      sleep 1
      pkill -9 -f "qemu-system-arm" 2>/dev/null
    fi
    [ -n "$EMU_PID" ] && wait "$EMU_PID" 2>/dev/null
  fi
  EMU_PID=""
}

run_probe() {
  local name="$1" on_guest="$2" outfile="$3"
  local out
  out="$(timeout 20 "$ADB" -s "$SERIAL" shell "$on_guest" 2>&1 | tr -d '\000\r' | head -n 4 | tr '\n' ' ' | cut -c1-120 || true)"
  printf '%s\n' "$out" >> "$outfile"
  printf '%s' "$out"
}

run_variant() {
  local name="$1" kernel="$2" cpu="$3"
  local dir="$ART/$name"
  mkdir -p "$dir"
  echo "[probe] === variant $name (kernel=${kernel:-default} cpu=${cpu:-default}) ==="

  "$ADB" kill-server >/dev/null 2>&1 || true
  "$ADB" start-server >/dev/null 2>&1 || true
  rm -rf "$ANDROID_AVD_HOME/${AVD_NAME}.avd" "$ANDROID_AVD_HOME/${AVD_NAME}.ini"
  export PATH="$SDK/cmdline-tools/latest/bin:$SDK/platform-tools:$PATH"
  (echo no | "$AVDMANAGER" create avd -n "$AVD_NAME" -k "system-images;android-17;default;armeabi-v7a" -d "Nexus S" --force > "$dir/avd-create.log" 2>&1) || \
    (echo no | "$AVDMANAGER" create avd -n "$AVD_NAME" -k "system-images;android-17;default;armeabi-v7a" --force >> "$dir/avd-create.log" 2>&1) || true
  local cfg="$ANDROID_AVD_HOME/${AVD_NAME}.avd/config.ini"
  if [ -f "$cfg" ]; then
    cat >> "$cfg" <<'EOF'
hw.ramSize=1024
hw.cpu.ncore=2
hw.gpu.enabled=yes
hw.gpu.mode=swiftshader_indirect
hw.audioInput=no
hw.audioOutput=no
hw.camera.back=none
hw.camera.front=none
hw.keyboard=yes
hw.sdCard=no
disk.dataPartition.size=2048M
hw.lcd.width=480
hw.lcd.height=800
hw.lcd.density=240
fastboot.forceColdBoot=yes
fastboot.forceFastBoot=no
EOF
  fi

  local extra=()
  [ -n "$kernel" ] && extra+=(-kernel "$kernel")
  [ -n "$cpu" ] && extra+=(-qemu -cpu "$cpu")

  "$EMULATOR" -avd "$AVD_NAME" -port 5554 \
    -no-window -no-audio -no-boot-anim -no-snapshot -no-accel \
    -gpu swiftshader_indirect -memory 1024 -cores 2 \
    -netdelay none -netspeed full -show-kernel -verbose \
    "${extra[@]}" > "$dir/emulator.log" 2>&1 &
  EMU_PID=$!
  local start elapsed state boot
  start="$(date +%s)"
  boot=0
  state=""
  while :; do
    elapsed=$(( $(date +%s) - start ))
    if ! emulator_alive; then
      echo "[probe] $name: emulator exited after ${elapsed}s"
      break
    fi
    state="$(timeout 12 "$ADB" -s "$SERIAL" get-state 2>/dev/null | tr -d '\r' | tail -n 1 || true)"
    if [ "$state" = "device" ]; then
      boot="$(timeout 12 "$ADB" -s "$SERIAL" shell "getprop sys.boot_completed" 2>/dev/null | tr -d '\r\n ' || true)"
      if [ "$boot" = "1" ]; then
        boot=ok
        break
      fi
    fi
    if [ "$elapsed" -ge "$BOOT_TIMEOUT" ]; then
      echo "[probe] $name: boot timeout after ${elapsed}s (state=$state)"
      break
    fi
    sleep 4
  done

  if [ "$boot" != "ok" ]; then
    tail -n 12 "$dir/emulator.log" 2>/dev/null | tr -d '\000' | cut -c1-200 || true
    printf '%s\tboot=FAIL\tstate=%s\telapsed=%ss\n' "$name" "${state:-none}" "$elapsed" >> "$ART/results.tsv"
    stop_emulator
    return 0
  fi

  echo "[probe] $name: booted in ${elapsed}s"
  sleep 4
  timeout 20 "$ADB" -s "$SERIAL" shell "cat /proc/cpuinfo" 2>&1 | tr -d '\000\r' > "$dir/cpuinfo.txt" || true
  local feat
  feat="$(grep -a '^Features' "$dir/cpuinfo.txt" | head -n 1 | tr -s '\t' ' ' | cut -c1-170)"
  local dmesg_vfp
  dmesg_vfp="$(timeout 20 "$ADB" -s "$SERIAL" shell "dmesg" 2>&1 | tr -d '\000\r' | grep -a -E 'Linux version|VFP support|CPU: ARMv7' | head -n 3 | tr '\n' '|' | cut -c1-220 || true)"
  printf '%s\n' "$dmesg_vfp" > "$dir/dmesg-key.txt"

  local pf="$dir/probes.txt"
  : > "$pf"
  timeout 25 "$ADB" -s "$SERIAL" push scripts/vfp-probe.armv7 /data/local/tmp/vfp-probe >/dev/null 2>&1 || true
  timeout 25 "$ADB" -s "$SERIAL" push scripts/neon-probe.armv7 /data/local/tmp/neon-probe-arm >/dev/null 2>&1 || true
  timeout 25 "$ADB" -s "$SERIAL" push scripts/neon-probe-thumb.armv7 /data/local/tmp/neon-probe-thumb >/dev/null 2>&1 || true
  timeout 20 "$ADB" -s "$SERIAL" shell "chmod 755 /data/local/tmp/vfp-probe /data/local/tmp/neon-probe-arm /data/local/tmp/neon-probe-thumb" >/dev/null 2>&1 || true
  local vfp_out neon_arm_out neon_thumb_out
  vfp_out="$(run_probe "$name" "/data/local/tmp/vfp-probe" "$pf")"
  neon_arm_out="$(run_probe "$name" "/data/local/tmp/neon-probe-arm" "$pf")"
  neon_thumb_out="$(run_probe "$name" "/data/local/tmp/neon-probe-thumb" "$pf")"
  echo "[probe] $name: vfp='$vfp_out' neon_arm='$neon_arm_out' neon_thumb='$neon_thumb_out'"
  echo "[probe] $name: $feat"
  printf '%s\tboot=ok(%ss)\tvfp=%s\tneon_arm=%s\tneon_thumb=%s\t%s\n' \
    "$name" "$elapsed" "${vfp_out:-empty}" "${neon_arm_out:-empty}" "${neon_thumb_out:-empty}" "$feat" >> "$ART/results.tsv"
  stop_emulator
}

run_variant "default_cortex-a15" "" ""
run_variant "qemu_cpu_cortex-a9" "" "cortex-a9"
run_variant "qemu_cpu_cortex-a8" "" "cortex-a8"
run_variant "qemu_cpu_max" "" "max"
run_variant "legacy_kernel_qemu" "$SYSTEM_IMAGE_DIR/kernel-qemu" ""
# Note: newer API 22/23 images only ship kernel-qemu (<3.10), which the pinned
# emulator 34 QEMU2 backend rejects ("minimum kernel version 3.10+"), so they
# cannot be used as a NEON-enabled kernel swap for this API 17 system image.

{
  echo "# API 17 emulator CPU/kernel NEON probe"
  echo
  echo "| Variant | Result | Detail |"
  echo "|---|---|---|"
  while IFS=$'\t' read -r name result detail rest; do
    printf '| %s | %s | %s |\n' "$name" "$result" "${detail} ${rest}"
  done < "$ART/results.tsv"
} > "$ART/summary.md"
cat "$ART/summary.md"
