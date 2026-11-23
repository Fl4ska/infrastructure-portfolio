#!/usr/bin/env bash
# Exercise the no-backup branch on a fresh portfolio VM.
set -euo pipefail
umask 077
lab="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
[[ $# == 1 ]] || { echo 'Usage: first-install-failure.sh VM_DIR' >&2; exit 2; }
run="$(realpath -e -- "$1")"
cd "$lab"
bash scripts/vm.sh wait "$run"
remote=(ssh -F "$run/ssh_config" portfolio-vm)
"${remote[@]}" 'sudo test ! -e /etc/portfolio-nginx/live.conf && sudo test ! -e /etc/portfolio-nginx/previous.conf'
log="$(mktemp -- "$run/first-install.XXXXXXXX.log")"
export ANSIBLE_NOCOLOR=1 ANSIBLE_STDOUT_CALLBACK=default
rc=0
ansible-playbook -i "$run/inventory.ini" deploy.yml -e lab_fault=http503 >"$log" 2>&1 || rc=$?
if [[ $rc != 2 ]] ||
  ! grep -Fq 'LAB_HTTP_MISMATCH expected=200 revision=v1 actual=503' "$log" ||
  ! grep -Fq 'recovery=first-install-stopped' "$log"; then
  printf 'FAIL: expected first-install application failure. Private log: %s\n' "$log" >&2
  exit 1
fi
"${remote[@]}" 'set -e
  if systemctl is-active --quiet portfolio-nginx.service ||
     systemctl is-enabled --quiet portfolio-nginx.service; then
    echo "First-install unit is still active or enabled." >&2
    exit 1
  fi
  sudo test ! -e /etc/portfolio-nginx/live.conf
  sudo test ! -e /etc/portfolio-nginx/previous.conf
  test -z "$(sudo ss -H -ltn "sport = :18080")"'
printf 'PASS failed first install: HTTP 503 detected; deploy exited 2; unit stopped and disabled, no live, backup or guest listener\n'
