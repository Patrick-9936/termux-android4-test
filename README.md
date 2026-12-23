# termux-android4-test

Automated Android 4.2.2 (API 17) smoke-test harness for the Termux Android 4 port
(`Patrick-9936/termux-app-android4`). It boots a real API 17 `armeabi-v7a` Android
emulator on a GitHub-hosted `ubuntu-latest` runner, installs the release APK, waits
for the embedded bootstrap to extract, and exercises the Termux prefix (bash, apt,
pkg install, installed binary) from inside the running app UID.

No local laptop or KVM is needed: everything runs on GitHub Actions. A standalone
`scripts/device-smoke-test.sh` is also included for running the same checks inside
Termux on the real Samsung SM-T110.

## Run the emulator test on GitHub

The workflow is `.github/workflows/emulator-smoke.yml` and is dispatched manually so
any APK URL can be tested (for example a future `android4-v0.3` asset):

```sh
gh workflow run emulator-smoke.yml -R Patrick-9936/termux-android4-test \
  -f apk_url='https://github.com/Patrick-9936/termux-app-android4/releases/download/android4-v0.2/termux-app_0.118.3-android4.2.2_armeabi-v7a-debug.apk'

gh run list -R Patrick-9936/termux-android4-test --workflow emulator-smoke.yml -L 3
gh run watch <run-id> -R Patrick-9936/termux-android4-test --exit-status
```

The `apk_url` input defaults to the `android4-v0.2` asset. Other inputs:

| Input | Default | Meaning |
|---|---|---|
| `apk_url` | v0.2 release asset | APK to download, install and test |
| `boot_timeout_seconds` | `2700` | Max wait for `sys.boot_completed=1` under software TCG |
| `bootstrap_timeout_seconds` | `900` | Max wait for bootstrap extraction (`usr/bin/bash` + `usr/bin/login`) |
| `require_network_tests` | `true` | Fail unless `apt update` and `pkg install -y ncurses-utils` succeed inside the guest |
| `emulator_cores` | `2` | Emulated CPU cores passed to the emulator (`-cores`) |

Every run uploads an `api17-emulator-smoke-<run_id>` artifact (logs, logcat,
screenshot, summary) and appends a results table to the job summary.

## What the workflow does

1. Installs Android SDK command-line tools, `platform-tools`, and the Google
   `system-images;android-17;default;armeabi-v7a` revision 6 image.
2. Installs **emulator 34.1.19 (build 11525734)** from Google's repository,
   pinned and SHA-256 verified. Current emulator releases (35+) refuse 32-bit ARM
   guests with `CPU Architecture 'arm' is not supported by the QEMU2 emulator`;
   34.1.19 still ships `qemu-system-arm` and boots API 17 ARM32 images.
3. Creates a `Nexus S`-based AVD with 1024 MB RAM, a 2 GB data partition, no SD
   card/audio/cameras, `swiftshader_indirect` GPU, and cold boot.
4. Launches headless with `-no-window -no-audio -no-boot-anim -no-snapshot
   -no-accel -gpu swiftshader_indirect` (software TCG, since GitHub-hosted
   runners do not expose `/dev/kvm`).
5. Waits for `sys.boot_completed=1`, unlocks with `input keyevent 82`, enables
   `install_non_market_apps`, disables package verifiers, keeps the screen on,
   and checks the NAT network (`eth0` 10.0.2.x, DNS, ping).
6. Downloads the APK on the host, checks its contents, and installs it with
   `adb install -r` (fallback: `adb push` + `pm install -r`).
7. Launches `com.termux/.app.TermuxActivity`, then polls via
   `run-as com.termux` until both `files/usr/bin/bash` and `files/usr/bin/login`
   exist, watching the crash logcat buffer for `com.termux`.
8. Pushes `scripts/device-smoke-test.sh` and `scripts/emulator-prefix-wrapper.sh`,
   runs the smoke test as the Termux app UID with the same environment `login`
   sets (`LD_PRELOAD=libandroid-compat.so:libtermux-exec-ld-preload.so`,
   `LD_LIBRARY_PATH`, `PREFIX`, `HOME`, `TMPDIR`), and captures full output.
9. Confirms the app process and terminal session process are still alive, the
   foreground activity is still Termux, and the crash buffer is still empty.
10. Collects logcat (full, crash, filtered), `ps`, `dumpsys activity top`,
    `getprop`, and a screenshot; uploads everything even when the job fails.

The in-guest smoke test (`device-smoke-test.sh`) checks:

- Android SDK = 17, ABI = `armeabi-v7a`, kernel ARM; env/LD_PRELOAD/prefix perms.
- Presence + executability of `bash`, `login`, `apt`, `dpkg`, `pkg`, `curl`,
  `sh`, `libandroid-compat.so`, `libtermux-exec-ld-preload.so`,
  `etc/apt/sources.list`, `etc/tls/cert.pem`; symlinks in `$PREFIX/bin`;
  versions of bash/apt/dpkg/curl; `bash -c` execution; `dpkg --audit`.
- HTTPS `curl` to the configured APT repo, then `apt update`.
- `pkg install -y ncurses-utils` (a small package present in the configured
  API 17 repo; `nano` is not in that repo), then `tput -V`,
  `tput -T xterm colors` and `infocmp -V` to prove the installed binary runs
  and reads the terminfo database.
- `logcat -d` readability from the app UID when permitted (reported as WARN if
  the OS denies app UID access; the host-side `adb logcat` capture is authoritative).

## Run the device smoke test on the SM-T110

Option 1 — push from a machine with `adb` (or use the same Termux on the tablet):

```sh
adb push scripts/device-smoke-test.sh /data/local/tmp/device-smoke-test.sh
adb shell "run-as com.termux sh -c 'export PREFIX=/data/data/com.termux/files/usr HOME=/data/data/com.termux/files/home PATH=\$PREFIX/bin:\$PATH LD_LIBRARY_PATH=\$PREFIX/lib LD_PRELOAD=\$PREFIX/lib/libandroid-compat.so:\$PREFIX/lib/libtermux-exec-ld-preload.so TMPDIR=\$PREFIX/tmp; exec \$PREFIX/bin/bash /data/local/tmp/device-smoke-test.sh'"
```

Option 2 — copy `scripts/device-smoke-test.sh` to the tablet and run it in a normal
Termux terminal:

```sh
bash ~/device-smoke-test.sh
```

The script writes `~/termux-smoke-YYYYMMDD-HHMMSS.txt` and prints it. Flags:
`--package NAME` (default `ncurses-utils`), `--require-network` (default),
`--optional-network` (attempt network/apt tests but only WARN on failure),
`--skip-network` (skip network/apt/pkg tests), `--report-dir DIR`.

If `logcat -d` is denied for the app UID, that is recorded as a WARN and the rest
of the report is still produced. For a host-side logcat capture on a real device:

```sh
adb logcat -d -v threadtime > termux-logcat.txt
adb shell dumpsys activity top > activity-top.txt
adb exec-out screencap -p > screen.png
```

## Files

| File | Purpose |
|---|---|
| `.github/workflows/emulator-smoke.yml` | Manual workflow taking `apk_url` and timeouts |
| `scripts/install-host-deps.sh` | Host emulator shared-library deps; reports `/dev/kvm` status |
| `scripts/setup-sdk.sh` | SDK cmdline-tools, API 17 ARM image, pinned emulator 34.1.19 |
| `scripts/run-emulator-smoke.sh` | AVD creation, launch, boot wait, install, bootstrap wait, prefix smoke, artifacts |
| `scripts/emulator-prefix-wrapper.sh` | Sets Termux login-like env then runs `device-smoke-test.sh` under prefix bash |
| `scripts/device-smoke-test.sh` | Standalone/emulator diagnostic smoke test |

## Notes and limits

- Software TCG is slow. Boot takes minutes, not seconds; adjust
  `boot_timeout_seconds` if needed (the job timeout is 300 minutes).
- `system-images;android-17;default;armeabi-v7a` rev 6 is the AOSP image
  (`default`); Google's repository does not list a `google_apis` ARM image for
  API 17. It contains both `kernel-qemu` and `kernel-ranchu`.
- The test APK is expected to be debuggable so `run-as com.termux` is available.
  Release builds without `debuggable` cannot use the in-prefix `run-as` smoke
  path; the workflow is written for the debug release candidates.
- Screenshots/artifacts are kept for 14 days on GitHub.
