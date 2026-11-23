#!/usr/bin/env bash
# Run on a newly created portfolio VM. Raw logs are private and stay beside the VM.
set -euo pipefail
umask 077
lab="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
[[ $# == 1 ]] || { echo 'Usage: acceptance.sh VM_DIR' >&2; exit 2; }
run="$(realpath -e -- "$1")"
[[ -O $run && $(stat -c %a -- "$run") == 700 && -f $run/lab-id ]] || exit 2
cd "$lab"
bash scripts/vm.sh wait "$run"
mapfile -t ports < "$run/ports"
http="http://127.0.0.1:${ports[1]}/healthz"
logs="$(mktemp -d -- "$run/acceptance.XXXXXXXX")"
export ANSIBLE_NOCOLOR=1 ANSIBLE_STDOUT_CALLBACK=default
export ANSIBLE_LOCAL_TEMP="$logs/ansible-local" ANSIBLE_REMOTE_TEMP=/tmp/portfolio-ansible
play=(ansible-playbook -i "$run/inventory.ini")
remote=(ssh -F "$run/ssh_config" portfolio-vm)
live=/etc/portfolio-nginx/live.conf
backup=/etc/portfolio-nginx/previous.conf

failed() {
  printf 'FAIL: %s. Private logs: %s\n' "$1" "$logs" >&2
  exit 1
}

run_play() {
  local label="$1"
  shift
  "${play[@]}" "$@" >"$logs/$label.log" 2>&1 || failed "$label"
}

fail_play() {
  local label="$1" expected="$2" task="$3" diagnostic="$4" rc=0
  shift 4
  "${play[@]}" "$@" >"$logs/$label.log" 2>&1 || rc=$?
  [[ $rc == "$expected" ]] &&
    grep -Fq "$task" "$logs/$label.log" &&
    grep -Fq "$diagnostic" "$logs/$label.log" || failed "$label (exit $rc)"
}

verify_http() {
  local revision="$1" code
  code="$(curl --noproxy '*' -sS --max-time 5 -H 'Host: portfolio.test' \
    -o "$logs/http-body.txt" -w '%{http_code}' "$http")"
  [[ $code == 200 ]] && cmp -s "$logs/http-body.txt" <(printf 'portfolio-nginx revision=%s\n' "$revision") ||
    failed "HTTP expected 200 and revision $revision, got $code"
}

fingerprint() {
  "${remote[@]}" "sudo sha256sum '$1'; sudo stat -c '%i %y %s' '$1'"
}

unit_snapshot() {
  "${remote[@]}" 'systemctl show -p MainPID -p ExecMainStartTimestampMonotonic portfolio-nginx.service
    sudo journalctl -b -u portfolio-nginx.service --no-pager -o cat |
    awk "/^Reloading portfolio-nginx.service/ {n++} END {print n+0}"'
}

check_unchanged() {
  grep -Eq '^portfolio-vm[[:space:]]+:[[:space:]]+ok=[0-9]+[[:space:]]+changed=0[[:space:]]+unreachable=0[[:space:]]+failed=0' \
    "$logs/$1.log" || failed "$1 changed the guest"
}

expect_default_host_rejected() {
  local code
  code="$(curl --noproxy '*' -sS --max-time 5 -H 'Host: wrong.test' -o /dev/null -w '%{http_code}' "$http")"
  [[ $code == 421 ]] || failed "wrong virtual host returned $code"
}

"${remote[@]}" "sudo test ! -e '$live' && sudo test ! -e '$backup'" || failed 'start with a fresh VM'
run_play initial deploy.yml
verify_http v1
expect_default_host_rejected
"${remote[@]}" "sudo test ! -e '$backup'" || failed 'unexpected backup after initial deployment'
printf 'PASS clean deploy: real HTTP 200 with revision v1, wrong Host returned 421, no backup on first install\n'

live_before="$(fingerprint "$live")"
unit_before="$(unit_snapshot)"
run_play repeat deploy.yml
check_unchanged repeat
[[ $(fingerprint "$live") == "$live_before" && $(unit_snapshot) == "$unit_before" ]] || failed 'repeat changed the file or unit'
"${remote[@]}" "sudo test ! -e '$backup'" || failed 'repeat unexpectedly created backup'
verify_http v1
printf 'PASS repeat deploy: changed=0; unchanged live bytes/inode/mtime, master start and reload count; HTTP 200 v1\n'

fail_play syntax 2 'TASK [Validate the staged candidate with nginx]' 'unknown directive \"portfolio_deliberately_invalid\"' \
  deploy.yml -e lab_revision=v2 -e lab_fault=syntax
[[ $(fingerprint "$live") == "$live_before" && $(unit_snapshot) == "$unit_before" ]] || failed 'syntax failure changed live or unit'
"${remote[@]}" "sudo test ! -e '$backup'" || failed 'syntax failure unexpectedly created backup'
verify_http v1
printf 'PASS candidate syntax: nginx rejected unknown directive before activation; HTTP 200 v1 unchanged\n'

fail_play http503 2 'TASK [Require HTTP 200 and the exact deployed revision]' 'LAB_HTTP_MISMATCH expected=200 revision=v2 actual=503' \
  deploy.yml -e lab_revision=v2 -e lab_fault=http503
grep -Fq 'LAB_DEPLOY_FAILED' "$logs/http503.log" &&
  grep -Fq 'recovery=restored:v1' "$logs/http503.log" &&
  grep -Fq 'LAB_HTTP_OK status=200 revision=v1' "$logs/http503.log" || failed 'the automatic recovery was not verified'
verify_http v1
"${remote[@]}" "sudo cmp '$live' '$backup'" || failed 'automatic recovery used unexpected bytes'
printf 'PASS runtime fault: activated v2 returned HTTP 503; deploy exited 2; automatic recovery verified HTTP 200 v1\n'

run_play update deploy.yml -e lab_revision=v2
verify_http v2
run_play rollback rollback.yml
verify_http v1
"${remote[@]}" "sudo cmp '$live' '$backup'" || failed 'explicit rollback used unexpected bytes'
live_after="$(fingerprint "$live")"
backup_after="$(fingerprint "$backup")"
unit_after="$(unit_snapshot)"
run_play rollback-repeat rollback.yml
check_unchanged rollback-repeat
[[ $(fingerprint "$live") == "$live_after" && $(fingerprint "$backup") == "$backup_after" &&
   $(unit_snapshot) == "$unit_after" ]] || failed 'repeat rollback changed files or unit'
verify_http v1
printf 'PASS explicit rollback: 200 v2 → 200 v1; repeat changed=0 with files and unit unchanged\n'

"${remote[@]}" "sudo cat '$backup'" >"$logs/previous.conf"
restore_backup() {
  "${remote[@]}" "sudo tee '$backup' >/dev/null" <"$logs/previous.conf"
}
trap restore_backup EXIT
printf 'portfolio_deliberately_invalid on;\n' |
  "${remote[@]}" "sudo tee '$backup' >/dev/null"
bad_before="$(fingerprint "$backup")"
fail_play bad-backup 2 'TASK [Validate the previous configuration with nginx]' 'unknown directive \"portfolio_deliberately_invalid\"' rollback.yml
[[ $(fingerprint "$live") == "$live_after" && $(fingerprint "$backup") == "$bad_before" &&
   $(unit_snapshot) == "$unit_after" ]] || failed 'invalid backup changed live, backup or unit'
verify_http v1
restore_backup
trap - EXIT
printf 'PASS invalid backup: rejected by nginx, live and runtime unchanged; HTTP 200 v1\n'

bash tests/diagnose-conflict.sh "$run"
verify_http v1

python3 - <<'PY'
import socket
with socket.socket() as probe:
    probe.settimeout(1)
    if probe.connect_ex(("127.0.0.1", 1)) == 0:
        raise SystemExit("Port 1 is already in use; cannot run the missing-SSH check.")
PY
fail_play no-ssh 4 'UNREACHABLE!' 'port 1: Connection refused' deploy.yml -e ansible_port=1
printf 'PASS missing SSH: Ansible exited 4 as UNREACHABLE\n'
printf 'PASS all Linux VM acceptance checks\n'
