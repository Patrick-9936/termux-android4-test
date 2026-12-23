#!/usr/bin/env bash
# Install the Android SDK pieces needed to boot an API 17 armeabi-v7a AVD on an
# x86_64 Ubuntu runner without KVM.
#
# Key facts:
#  - Google still publishes system-images;android-17;default;armeabi-v7a (rev 6).
#  - Current Android emulator releases (35+) removed 32-bit ARM guest support
#    ("CPU Architecture 'arm' is not supported by the QEMU2 emulator").
#  - Emulator 34.1.19 (build 11525734) still ships qemu-system-arm and boots
#    API 17 ARM32 images via software TCG. It is pinned and checksum-verified.
set -euo pipefail

SDK="${ANDROID_SDK_ROOT:?ANDROID_SDK_ROOT must be set}"
mkdir -p "$SDK" "$SDK/cmdline-tools"

CMDLINE_URL="${CMDLINE_TOOLS_URL:-https://dl.google.com/android/repository/commandlinetools-linux-11076708_latest.zip}"
EMULATOR_URL="${EMULATOR_URL:-https://dl.google.com/android/repository/emulator-linux_x64-11525734.zip}"
EMULATOR_SHA256="7e2244a13c3a4c932c74bc198885034052d77d4b7fa0f8ab9e4d2ac5a066674d"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
cd "$TMP"

echo "== cmdline-tools =="
curl -fsSL --retry 3 -o cmdline-tools.zip "$CMDLINE_URL"
rm -rf "$SDK/cmdline-tools/latest" "$SDK/cmdline-tools/cmdline-tools"
unzip -q cmdline-tools.zip -d "$SDK/cmdline-tools"
mv "$SDK/cmdline-tools/cmdline-tools" "$SDK/cmdline-tools/latest"

export PATH="$SDK/cmdline-tools/latest/bin:$SDK/platform-tools:$PATH"
SDKMANAGER="$SDK/cmdline-tools/latest/bin/sdkmanager"
AVDMANAGER="$SDK/cmdline-tools/latest/bin/avdmanager"

echo "== Accept SDK licenses =="
set +o pipefail
yes | "$SDKMANAGER" --sdk_root="$SDK" --licenses >/dev/null 2>&1 || true
set -o pipefail

echo "== Install platform-tools, API 17 armeabi-v7a system image, and emulator package metadata =="
# sdkmanager installs the current emulator; we keep its package.xml (so
# avdmanager sees the emulator package) and then replace the binaries with the
# pinned 34.1.19 archive below.
if ! "$SDKMANAGER" --sdk_root="$SDK" --install \
  "platform-tools" \
  "platforms;android-17" \
  "emulator" \
  "system-images;android-17;default;armeabi-v7a" > "$TMP/sdkmanager.log" 2>&1; then
  echo "sdkmanager install failed:"
  tr '\r' '\n' < "$TMP/sdkmanager.log" | tail -n 80
  exit 1
fi
tr '\r' '\n' < "$TMP/sdkmanager.log" | grep -E 'done\.|100%|Installing|Warning|Error' | tail -n 20 || true

echo "== Install pinned emulator 34.1.19 (build 11525734) =="
EMU_PKG_XML="$TMP/emulator-package.xml"
if [ -f "$SDK/emulator/package.xml" ]; then
  cp "$SDK/emulator/package.xml" "$EMU_PKG_XML"
else
  echo "WARN: sdkmanager did not create emulator/package.xml"
fi
curl -fsSL --retry 3 -o emulator.zip "$EMULATOR_URL"
echo "$EMULATOR_SHA256  emulator.zip" | sha256sum -c -
rm -rf "$SDK/emulator"
unzip -q emulator.zip -d "$SDK"
if [ -f "$EMU_PKG_XML" ]; then
  cp "$EMU_PKG_XML" "$SDK/emulator/package.xml"
  python3 - "$SDK/emulator/package.xml" <<'PY'
import re, sys
path = sys.argv[1]
text = open(path).read()
text = re.sub(
    r"<revision>.*?</revision>",
    "<revision><major>34</major><minor>1</minor><micro>19</micro></revision>",
    text, count=1, flags=re.S)
open(path, "w").write(text)
PY
fi

if [ ! -x "$SDK/emulator/emulator" ]; then
  echo "ERROR: emulator binary not found at $SDK/emulator/emulator after unzip"
  find "$SDK" -maxdepth 3 -type f -name emulator -o -name qemu-system-arm | head -20
  exit 1
fi

echo "== Installed emulator =="
"$SDK/emulator/emulator" -version || true
echo "== Bundled QEMU binaries =="
ls -la "$SDK/emulator/qemu/linux-x86_64/" || true
QEMU_ARM_BIN="$(ls "$SDK"/emulator/qemu/linux-x86_64/qemu-system-arm* 2>/dev/null | head -n 1 || true)"
if [ -z "$QEMU_ARM_BIN" ] || [ ! -x "$QEMU_ARM_BIN" ]; then
  echo "ERROR: qemu-system-arm* (32-bit ARM guest engine) missing from emulator 34.1.19 package"
  exit 1
fi
echo "32-bit ARM guest engine: $QEMU_ARM_BIN"
echo "== Missing shared libraries (if any) =="
ldd "$SDK/emulator/emulator" | grep -i "not found" || echo "none"
ldd "$QEMU_ARM_BIN" | grep -i "not found" || echo "none"

echo "== API 17 system image files =="
IMAGE_DIR="$SDK/system-images/android-17/default/armeabi-v7a"
ls -la "$IMAGE_DIR"
for f in system.img ramdisk.img kernel-ranchu kernel-qemu build.prop; do
  [ -f "$IMAGE_DIR/$f" ] || { echo "ERROR: missing $IMAGE_DIR/$f"; exit 1; }
done

echo "== Target/device profiles =="
"$AVDMANAGER" list target | sed -n '1,60p' || true
