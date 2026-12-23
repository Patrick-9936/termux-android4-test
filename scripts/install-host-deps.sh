#!/usr/bin/env bash
# Install host packages needed by the headless Android emulator on ubuntu-latest.
set -euo pipefail

echo "== Host =="
uname -a
echo "CPUs: $(nproc)"
free -h || true
df -h . / 2>/dev/null || true

if [ -e /dev/kvm ]; then
  ls -l /dev/kvm || true
  echo "KVM device exists; ARM guest will still use software TCG."
else
  echo "/dev/kvm not present (expected on GitHub-hosted runners); ARM guest uses software TCG."
fi

sudo apt-get update -qq

# Required utilities (normally preinstalled on ubuntu-latest, but keep explicit).
sudo apt-get install -y --no-install-recommends ca-certificates curl unzip coreutils

# Emulator shared-library deps. Install individually so a package rename between
# Ubuntu releases does not abort the whole setup.
install_optional() {
  local pkg
  for pkg in "$@"; do
    if sudo apt-get install -y --no-install-recommends "$pkg" >/dev/null 2>&1; then
      echo "installed: $pkg"
      return 0
    fi
    echo "not available: $pkg"
  done
  return 1
}

for pkg in libpulse0 libx11-6 libxcomposite1 libxcursor1 libxi6 libxtst6 libxrandr2 libnss3 libgl1 libdbus-1-3; do
  install_optional "$pkg" || echo "WARN: optional host package missing: $pkg"
done
install_optional libasound2t64 libasound2 || echo "WARN: libasound2 not installed"
install_optional libglib2.0-0t64 libglib2.0-0 || echo "WARN: libglib2.0 not installed"
