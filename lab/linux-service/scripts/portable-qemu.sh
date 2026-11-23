#!/usr/bin/env bash
# Prepare an unprivileged QEMU tool directory on Ubuntu 26.04 amd64.
set -euo pipefail
umask 077
test "$#" -eq 1 || { echo 'Usage: portable-qemu.sh NEW_TOOL_DIR' >&2; exit 2; }
. /etc/os-release
[[ $ID == ubuntu && $VERSION_ID == 26.04 && $(dpkg --print-architecture) == amd64 ]] ||
  { echo 'Use installed QEMU tools on other controller platforms.' >&2; exit 2; }
destination="$(realpath -m -- "$1")"
[[ $destination =~ ^/[A-Za-z0-9_./-]+$ ]] || exit 2
mkdir -- "$destination"
cd -- "$destination"
mkdir packages root
packages=(qemu-system-x86 qemu-utils cloud-image-utils)
apt-get --simulate --no-install-recommends install "${packages[@]}" > package-plan.txt
mapfile -t missing < <(awk '/^Inst / {print $2}' package-plan.txt)
(
  cd packages
  apt-get download "${packages[@]}" "${missing[@]}"
)
for package in packages/*.deb; do
  dpkg-deb -x "$package" root
done

cat > env.sh <<EOF
export LAB_QEMU_DATA='$destination/root/usr/share/qemu'
export LAB_QEMU_BIOS='$destination/root/usr/share/seabios/bios-256k.bin'
export LAB_QEMU_LIBS='$destination/root/usr/lib/x86_64-linux-gnu:$destination/root/lib/x86_64-linux-gnu'
export PATH='$destination/root/usr/bin':"\$PATH"
EOF
source env.sh
LD_LIBRARY_PATH="$LAB_QEMU_LIBS" qemu-system-x86_64 --version | sed -n '1p'
test -r "$LAB_QEMU_BIOS"
printf 'Activate with: source %s/env.sh\n' "$destination"
