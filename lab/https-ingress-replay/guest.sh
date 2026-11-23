#!/usr/bin/env bash
# Run through the SSH controller only, on a fresh guest created by the P1 helper.
set -euo pipefail
root=/run/portfolio-ingress-replay
primary=portfolio-replay-primary.service
fallback=portfolio-replay-fallback.service
primary_file="/run/systemd/system/$primary"
fallback_file="/run/systemd/system/$fallback"
port=18080

die() { echo "$*" >&2; exit 1; }
[[ $# == 2 && $EUID == 0 && $1 =~ ^portfolio-[a-f0-9]{32}$ &&
   $(</etc/portfolio-lab-id) == "$1" ]] || die 'Not the requested lab VM'
[[ $(systemd-detect-virt) =~ ^(qemu|kvm)$ ]] || die 'A dedicated QEMU VM is required'
if systemctl cat portfolio-nginx.service >/dev/null 2>&1; then
  die 'Use a fresh VM. The P1 nginx unit is present.'
fi

listener() { ss -H -ltnp "sport = :$port"; }

cleanup() {
  [[ -d $root ]] || return 0
  [[ -f $root/instance && $(<"$root/instance") == "$1" ]] || die 'Unexpected replay directory'
  systemctl stop "$primary" >/dev/null 2>&1 || true
  systemctl stop "$fallback" >/dev/null 2>&1 || true
  [[ -z $(listener) ]] || die 'Replay listener still active. Keep the VM for inspection.'
  rm -f -- "$primary_file" "$fallback_file" "$root/server.py" "$root/instance"
  rmdir -- "$root"
  systemctl daemon-reload
  systemctl reset-failed "$primary" "$fallback" >/dev/null 2>&1 || true
  echo 'PASS replay units removed and guest port released'
}

if [[ $2 == cleanup ]]; then
  cleanup "$1"
  exit
fi
[[ $2 == run && ! -e $root && ! -e $primary_file && ! -e $fallback_file && -z $(listener) ]] ||
  die 'Replay requires fresh state and an unused guest port'
umask 077
mkdir -- "$root"
printf '%s\n' "$1" > "$root/instance"

cat > "$root/server.py" <<'PY'
from http.server import BaseHTTPRequestHandler, HTTPServer
import signal
import sys

mode, port = sys.argv[1], int(sys.argv[2])
if mode == "primary":
    signal.signal(signal.SIGTERM, signal.SIG_IGN)


class Health(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response((200 if mode == "primary" else 503) if self.path == "/healthz" else 404)
        self.end_headers()
        self.wfile.write(f"portfolio {mode}\n".encode())


HTTPServer(("0.0.0.0", port), Health).serve_forever()
PY
cat > "$primary_file" <<EOF
[Unit]
OnFailure=$fallback
[Service]
Type=exec
ExecStart=/usr/bin/python3 $root/server.py primary $port
TimeoutStopSec=1s
Restart=no
EOF
cat > "$fallback_file" <<EOF
[Service]
Type=exec
ExecStart=/usr/bin/python3 $root/server.py fallback $port
Restart=no
EOF
systemd-analyze verify "$primary_file" "$fallback_file"
systemctl daemon-reload

expect_listener() {
  local unit="$1" pid socket
  for attempt in {1..30}; do
    pid="$(systemctl show "$unit" --property=MainPID --value)"
    socket="$(listener)"
    if [[ $pid =~ ^[1-9][0-9]*$ && $socket == *"pid=$pid,"* ]]; then
      return 0
    fi
    sleep .2
  done
  die "Expected listener owner: $unit"
}

expect_http() {
  python3 - "$port" "$1" "$2" <<'PY'
from http.client import HTTPConnection
import sys

port, status, mode = sys.argv[1:]
client = HTTPConnection("127.0.0.1", int(port), timeout=3)
try:
    client.request("GET", "/healthz")
    response = client.getresponse()
    body = response.read()
    if (response.status, body) != (int(status), f"portfolio {mode}\n".encode()):
        sys.exit(f"Unexpected guest HTTP response: {response.status} {body!r}")
finally:
    client.close()
PY
}

journal_has() {
  local messages
  messages="$(journalctl -b -u "$primary" --no-pager -o cat)"
  grep -Fq "$1" <<<"$messages"
}

systemctl start "$primary"
expect_listener "$primary"
expect_http 200 primary
printf 'OBS ss (primary): %s\n' "$(listener)"
echo 'PASS before fault: primary owns the socket and returns HTTP 200'

# The fixture deliberately ignores TERM. Observe the actual timeout and automatic fallback.
systemctl stop "$primary" || true
[[ $(systemctl show "$primary" --property=Result --value) == timeout ]] || die 'Expected stop timeout'
journal_has 'timed out. Killing.'
expect_listener "$fallback"
expect_http 503 fallback
printf 'OBS systemctl primary Result: %s\n' "$(systemctl show "$primary" --property=Result --value)"
printf 'OBS ss (fallback): %s\n' "$(listener)"
echo 'PASS timeout: systemd recorded timeout, OnFailure started fallback, HTTP 503'

# Select the historical losing interleaving without a timing-dependent race.
systemctl start "$primary" || true
for attempt in {1..30}; do
  [[ $(systemctl is-failed "$primary" || :) == failed ]] && break
  sleep .2
done
[[ $(systemctl is-failed "$primary" || :) == failed ]] || die 'Expected primary bind failure'
journal_has 'Address already in use'
expect_listener "$fallback"
expect_http 503 fallback
printf 'OBS systemctl primary ActiveState: %s\n' "$(systemctl show "$primary" --property=ActiveState --value)"
printf 'OBS journal (bind): %s\n' "$(journalctl -b -u "$primary" --no-pager -o cat | grep -F 'Address already in use' | tail -n 1)"
printf 'OBS ss (conflict): %s\n' "$(listener)"
echo 'PASS conflict: journal reported Address already in use; fallback still owns the socket'

# Add just the handoff. Do not remove OnFailure or change TimeoutStopSec.
printf 'ExecStartPre=/usr/bin/systemctl stop %s\n' "$fallback" >> "$primary_file"
systemd-analyze verify "$primary_file" "$fallback_file"
systemctl daemon-reload
systemctl start "$primary"
expect_listener "$primary"
[[ $(systemctl show "$fallback" --property=MainPID --value) == 0 ]] || die 'Fallback still running'
expect_http 200 primary
printf 'OBS systemctl fallback MainPID: %s\n' "$(systemctl show "$fallback" --property=MainPID --value)"
printf 'OBS ss (restored primary): %s\n' "$(listener)"
echo 'PASS ordered handoff: fallback stopped before bind; primary again owns the socket and returns HTTP 200'
