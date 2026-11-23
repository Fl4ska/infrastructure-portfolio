#!/usr/bin/env bash
set -euo pipefail
umask 077
scripts="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
repo="$(cd -- "$scripts/../../.." && pwd -P)"
image_name=ubuntu-24.04-minimal-cloudimg-amd64.img
image_url=https://cloud-images.ubuntu.com/minimal/releases/noble/release-20261105

die() { printf '%s\n' "$*" >&2; exit 1; }

safe_path() {
  local path
  path="$(realpath -m -- "$1")"
  [[ $path =~ ^/[A-Za-z0-9_./-]+$ ]] || die 'Use a Linux path without spaces or punctuation other than . _ - /'
  [[ $path != "$repo" && $path != "$repo/"* ]] || die 'Keep VM disks, keys and inventory outside the Git checkout.'
  printf '%s\n' "$path"
}

verify_image() {
  (
    cd -- "$1"
    gpgv --keyring /usr/share/keyrings/ubuntu-cloudimage-keyring.gpg SHA256SUMS.gpg SHA256SUMS
    awk -v image="$image_name" '$2 == "*" image || $2 == image { print; ++count } END {exit count != 1}' \
      SHA256SUMS > image.sha256
    sha256sum --check --strict image.sha256
  )
}

qemu() {
  LD_LIBRARY_PATH="${LAB_QEMU_LIBS:-${LD_LIBRARY_PATH:-}}" "$@"
}

owned_run() {
  [[ -d $run && ! -L $run && -O $run && -f $run/lab-id && ! -L $run/lab-id &&
     $(stat -c %a -- "$run") == 700 &&
     $(<"$run/lab-id") =~ ^portfolio-[0-9a-f]{32}$ ]] || die 'Expected a private VM directory created by vm.sh.'
}

create() {
  local cache="$1" instance ssh_port http_port
  ssh_port="${LAB_SSH_PORT:-22222}"
  http_port="${LAB_HTTP_PORT:-18080}"
  for port in "$ssh_port" "$http_port"; do
    [[ $port =~ ^[1-9][0-9]{3,4}$ ]] && (( port >= 1024 && port <= 65535 )) || die 'Invalid forwarded port.'
  done
  [[ $ssh_port != "$http_port" && ${#run} -le 72 ]] || die 'Use distinct ports and a short VM directory.'
  for tool in qemu-img qemu-system-x86_64 cloud-localds ssh-keygen; do
    command -v "$tool" >/dev/null || die "Missing command: $tool"
  done
  verify_image "$cache"
  mkdir -- "$run"
  instance="portfolio-$(python3 -c 'import uuid; print(uuid.uuid4().hex)')"
  printf '%s\n' "$instance" > "$run/lab-id"
  ssh-keygen -q -t ed25519 -N '' -C portfolio-client -f "$run/client"
  ssh-keygen -q -t ed25519 -N '' -C portfolio-host -f "$run/host"
  printf '[127.0.0.1]:%s %s\n' "$ssh_port" "$(awk '{print $1, $2}' "$run/host.pub")" > "$run/known_hosts"
  cat > "$run/ssh_config" <<EOF
Host portfolio-vm 127.0.0.1
    HostName 127.0.0.1
    Port $ssh_port
    User portfolio
    IdentityFile $run/client
    IdentityAgent none
    IdentitiesOnly yes
    UserKnownHostsFile $run/known_hosts
    GlobalKnownHostsFile /dev/null
    StrictHostKeyChecking yes
    PasswordAuthentication no
    BatchMode yes
    ConnectTimeout 4
    ControlMaster auto
    ControlPersist 30s
    ControlPath $run/ssh-%p
EOF
  cat > "$run/inventory.ini" <<EOF
[portfolio]
portfolio-vm ansible_host=127.0.0.1 ansible_port=$ssh_port ansible_user=portfolio

[portfolio:vars]
ansible_connection=ssh
ansible_pipelining=true
ansible_python_interpreter=/usr/bin/python3
ansible_ssh_args='-F $run/ssh_config'
lab_vm_id=$instance
lab_listen_address=0.0.0.0
lab_listen_port=18080
lab_probe_host=127.0.0.1
lab_probe_port=$http_port
lab_server_name=portfolio.test
EOF
  printf 'instance-id: %s\nlocal-hostname: portfolio-vm\n' "$instance" > "$run/meta-data"
  cat > "$run/user-data" <<EOF
#cloud-config
disable_root: true
ssh_pwauth: false
users:
  - name: portfolio
    shell: /bin/bash
    lock_passwd: true
    sudo: ALL=(ALL) NOPASSWD:ALL
    ssh_authorized_keys:
      - $(<"$run/client.pub")
ssh_deletekeys: true
ssh_genkeytypes: [ed25519]
ssh_keys:
  ed25519_private: |
$(sed 's/^/    /' "$run/host")
  ed25519_public: $(<"$run/host.pub")
write_files:
  - path: /etc/portfolio-lab-id
    owner: root:root
    permissions: '0644'
    content: "$instance"
EOF
  qemu cloud-localds "$run/seed.iso" "$run/user-data" "$run/meta-data"
  rm -- "$run/user-data" "$run/host"
  qemu qemu-img create -q -f qcow2 -F qcow2 -b "$cache/$image_name" "$run/guest.qcow2"
  printf '%s\n%s\n' "$ssh_port" "$http_port" > "$run/ports"
  boot
}

boot() {
  owned_run
  [[ ! -e $run/qmp.sock ]] || die 'This VM already has a QMP socket. Stop it before starting again.'
  local -a ports firmware=()
  mapfile -t ports < "$run/ports"
  if [[ -n ${LAB_QEMU_DATA:-} ]]; then firmware+=(-L "$LAB_QEMU_DATA" -bios "$LAB_QEMU_BIOS"); fi
  qemu qemu-system-x86_64 "${firmware[@]}" \
    -name portfolio-linux-lab -machine q35,accel=tcg -cpu max -smp 2 -m 1536 \
    -nodefaults -display none -serial "file:$run/console.log" -monitor none \
    -drive "if=virtio,format=qcow2,file=$run/guest.qcow2" \
    -drive "if=virtio,format=raw,readonly=on,file=$run/seed.iso" \
    -netdev "user,id=lab,ipv6=off,hostfwd=tcp:127.0.0.1:${ports[0]}-:22,hostfwd=tcp:127.0.0.1:${ports[1]}-:18080" \
    -device virtio-net-pci,netdev=lab,romfile= \
    -qmp "unix:$run/qmp.sock,server=on,wait=off" -daemonize
  printf 'VM started. Inventory: %s/inventory.ini\n' "$run"
}

wait_for_ssh() {
  owned_run
  local deadline=$((SECONDS + 240))
  while (( SECONDS < deadline )); do
    if timeout 12 ssh -F "$run/ssh_config" portfolio-vm \
      'cloud-init status --wait >/dev/null && cat /etc/portfolio-lab-id' > "$run/ssh-ready.log" 2>&1 &&
      [[ $(<"$run/ssh-ready.log") == "$(<"$run/lab-id")" ]]; then
      echo 'SSH is ready. Cloud-init and the VM marker were verified.'
      return 0
    fi
    sleep 2
  done
  die 'SSH/cloud-init did not become ready. See the private console.log and ssh-ready.log.'
}

[[ $# == 2 || $# == 3 ]] || die 'Usage: vm.sh fetch NEW_CACHE | create NEW_VM CACHE | start|wait|stop|destroy VM'
run="$(safe_path "$2")"
case "$1" in
  fetch)
    [[ $# == 2 ]] || die 'Usage: vm.sh fetch NEW_CACHE'
    mkdir -- "$run"
    for file in SHA256SUMS SHA256SUMS.gpg "$image_name"; do
      curl --noproxy '*' --proto '=https' --proto-redir '=https' --fail --silent --show-error --location \
        --connect-timeout 15 --max-time 300 --retry 2 --output "$run/$file" "$image_url/$file"
    done
    verify_image "$run"
    ;;
  create) [[ $# == 3 ]] || die 'Usage: vm.sh create NEW_VM CACHE'; create "$(safe_path "$3")" ;;
  start) boot ;;
  wait) wait_for_ssh ;;
  stop) owned_run; python3 "$scripts/qmp_shutdown.py" "$run/qmp.sock" ;;
  destroy)
    owned_run
    python3 "$scripts/qmp_shutdown.py" "$run/qmp.sock"
    # Remove only the artifacts made by this script. Preserve any files the operator added.
    for file in client client.pub host host.pub known_hosts ssh_config inventory.ini meta-data user-data \
      seed.iso guest.qcow2 ports console.log ssh-ready.log lab-id; do
      rm -f -- "$run/$file"
    done
    rmdir -- "$run" || echo 'VM artifacts removed. The directory contains other files and was preserved.'
    ;;
  *) die 'Unknown VM operation.' ;;
esac
