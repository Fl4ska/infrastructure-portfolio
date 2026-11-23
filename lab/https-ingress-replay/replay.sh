#!/usr/bin/env bash
set -euo pipefail
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
[[ $# == 1 ]] || { echo 'Usage: replay.sh FRESH_VM_DIR' >&2; exit 2; }
vm="$(realpath -e -- "$1")"
[[ -O $vm && $(stat -c %a -- "$vm") == 700 && -f $vm/lab-id ]] || exit 2
instance="$(<"$vm/lab-id")"
[[ $instance =~ ^portfolio-[a-f0-9]{32}$ ]] || exit 2
mapfile -t ports < "$vm/ports"
[[ ${ports[1]} =~ ^[0-9]{4,5}$ ]] || exit 2
remote=(ssh -F "$vm/ssh_config" portfolio-vm sudo bash -s --)
guest() {
  "${remote[@]}" "$instance" "$1" < "$here/guest.sh"
}
cleanup() {
  guest cleanup
}
trap cleanup EXIT
guest run
body="$(curl --noproxy '*' --fail --silent --show-error --max-time 5 \
  "http://127.0.0.1:${ports[1]}/healthz")"
[[ $body == 'portfolio primary' ]]
echo 'PASS controller HTTP 200 with primary body'
cleanup
trap - EXIT
