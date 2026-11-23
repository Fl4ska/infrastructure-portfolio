#!/usr/bin/env bash
set -euo pipefail
[[ $# == 1 ]] || { echo 'Usage: diagnose-conflict.sh VM_DIR' >&2; exit 2; }
run="$(realpath -e -- "$1")"
[[ -O $run && $(stat -c %a -- "$run") == 700 && -f $run/lab-id ]] || exit 2
remote=(ssh -F "$run/ssh_config" portfolio-vm)
[[ $("${remote[@]}" cat /etc/portfolio-lab-id) == "$(<"$run/lab-id")" ]] || exit 2
mapfile -t ports < "$run/ports"
http="http://127.0.0.1:${ports[1]}/healthz"
guest_http='http://127.0.0.1:18080/healthz'

status() {
  curl --noproxy '*' -sS --max-time 5 -H 'Host: portfolio.test' -o /dev/null -w '%{http_code}' "$1"
}

[[ $(status "$http") == 200 ]] || exit 1
"${remote[@]}" systemctl is-active --quiet portfolio-nginx.service
if "${remote[@]}" systemctl cat portfolio-port-conflict.service >/dev/null 2>&1; then
  echo 'Existing test unit found; resolve it before running the drill.' >&2
  exit 1
fi

cleanup() {
  "${remote[@]}" sudo systemctl stop portfolio-port-conflict.service >/dev/null 2>&1 || true
  "${remote[@]}" sudo systemctl reset-failed portfolio-nginx.service >/dev/null 2>&1 || true
  "${remote[@]}" sudo systemctl start portfolio-nginx.service
}
trap cleanup EXIT
"${remote[@]}" sudo systemctl stop portfolio-nginx.service
"${remote[@]}" 'sudo systemd-run --collect --unit=portfolio-port-conflict --property=DynamicUser=yes \
  --property=RuntimeDirectory=portfolio-port-conflict /usr/bin/python3 -m http.server 18080 \
  --bind 0.0.0.0 --directory /run/portfolio-port-conflict' >/dev/null 2>&1

for attempt in {1..15}; do
  [[ $(status "$http" 2>/dev/null) == 404 ]] && break
  sleep 1
done
[[ $(status "$http") == 404 ]]
# Type=exec acknowledges execve before nginx attempts to bind the port.
"${remote[@]}" sudo systemctl start portfolio-nginx.service > /dev/null 2>&1 || true
for attempt in {1..15}; do
  [[ $("${remote[@]}" systemctl is-failed portfolio-nginx.service || :) == failed ]] && break
  sleep 1
done
[[ $("${remote[@]}" systemctl is-failed portfolio-nginx.service || :) == failed ]]
journal="$("${remote[@]}" 'sudo journalctl -b -u portfolio-nginx.service -n 30 --no-pager -o cat')"
grep -Fq 'Address already in use' <<<"$journal"
owner="$("${remote[@]}" 'sudo ss -H -ltnp "sport = :18080"')"
grep -Fq '"python3"' <<<"$owner"
conflict_pid="$("${remote[@]}" systemctl show --property=MainPID --value portfolio-port-conflict.service)"
[[ $conflict_pid =~ ^[1-9][0-9]*$ ]] && grep -Fq "pid=$conflict_pid," <<<"$owner"
[[ $("${remote[@]}" ps -p "$conflict_pid" -o comm=) == python3 ]]
local_status="$("${remote[@]}" "curl --noproxy '*' -sS --max-time 5 -H 'Host: portfolio.test' -o /dev/null -w '%{http_code}' '$guest_http'")"
[[ $local_status == 404 && $(status "$http") == 404 ]]
printf 'DIAG before: nginx unit failed, journal reported Address already in use, listener belonged to python3, guest and controller returned 404\n'
cleanup
trap - EXIT
for attempt in {1..15}; do
  [[ $(status "$http" 2>/dev/null) == 200 ]] && break
  sleep 1
done
"${remote[@]}" systemctl is-active --quiet portfolio-nginx.service
owner="$("${remote[@]}" 'sudo ss -H -ltnp "sport = :18080"')"
grep -Fq '"nginx"' <<<"$owner"
local_status="$("${remote[@]}" "curl --noproxy '*' -sS --max-time 5 -H 'Host: portfolio.test' -o /dev/null -w '%{http_code}' '$guest_http'")"
[[ $local_status == 200 && $(status "$http") == 200 ]]
printf 'PASS diagnosis: stopped only the test unit, nginx owns the listener again, guest and controller returned HTTP 200\n'
