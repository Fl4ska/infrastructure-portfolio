#!/usr/bin/env bash
set -euo pipefail

LAB="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
RUN="$(mktemp -d -- "${TMPDIR:-/tmp}/portfolio-ansible.XXXXXXXX")"
trap 'rm -rf -- "$RUN"' EXIT

# Run the source in a private copy so the checkout's .state is never used.
mkdir -- "$RUN"/{playbooks,scripts,templates,tests}
cp -- "$LAB/inventory.ini" "$RUN/"
cp -- "$LAB/playbooks/"*.yml "$RUN/playbooks/"
cp -- "$LAB/scripts/config_ops.py" "$RUN/scripts/"
cp -- "$LAB/templates/"*.j2 "$RUN/templates/"
cp -- "$LAB/tests/"test_*.py "$RUN/tests/"
cd -- "$RUN"
printf '[defaults]\n' > ansible.cfg
export ANSIBLE_CONFIG="$RUN/ansible.cfg" ANSIBLE_NOCOLOR=1 ANSIBLE_STDOUT_CALLBACK=default
export ANSIBLE_LOCAL_TEMP="$RUN/ansible-local" ANSIBLE_REMOTE_TEMP="$RUN/ansible-remote"
export PYTHONDONTWRITEBYTECODE=1

ansible=(python3 -m ansible.cli.playbook -i inventory.ini)
deploy=("${ansible[@]}" playbooks/deploy.yml)
rollback=("${ansible[@]}" playbooks/rollback.yml)
live=.state/live/service.json
stage=.state/staging/service.json
backup=.state/backup/service.json

require_no_changes() {
  printf '%s\n' "$1"
  if ! grep -Eq '^localhost[[:space:]]+:[[:space:]]+ok=[0-9]+[[:space:]]+changed=0[[:space:]]+unreachable=0[[:space:]]+failed=0' <<<"$1"; then
    echo 'Expected localhost to report changed=0, unreachable=0 and failed=0.' >&2
    return 1
  fi
}

expect_task_failure() {
  local task="$1" diagnostic="$2" status=0 log="$RUN/expected-failure.log"
  shift 2
  "$@" >"$log" 2>&1 || status=$?
  if [[ $status != 2 ]] ||
    ! grep -Fq "TASK [$task]" "$log" ||
    ! grep -Fq -- "$diagnostic" "$log"; then
    cat -- "$log" >&2
    printf 'Expected Ansible task failure in "%s" with diagnostic "%s" (exit %s).\n' \
      "$task" "$diagnostic" "$status" >&2
    return 1
  fi
}

check_port() {
  python3 - "$1" "$2" <<'PY'
import json
from pathlib import Path
import sys

path, expected = Path(sys.argv[1]), int(sys.argv[2])
port = json.loads(path.read_bytes())["port"]
if type(port) is not int or port != expected:
    sys.exit(f"{path}: expected integer port {expected}, got {port!r}")
PY
}

echo '[1/8] Python unit tests'
python3 -m unittest discover -s tests -v

echo '[2/8] Ansible syntax checks'
"${deploy[@]}" --syntax-check
"${rollback[@]}" --syntax-check

echo '[3/8] Initial deployment'
"${deploy[@]}"
check_port "$live" 8080
cmp -- "$stage" "$live"
test ! -e "$backup"
cp -- "$live" initial.json

echo '[4/8] Idempotence on the second run'
second="$("${deploy[@]}")"
require_no_changes "$second"
cmp -- initial.json "$live"
test ! -e "$backup"

echo '[5/8] Reject invalid original ports before changing any configuration'
for invalid in \
  'service_port=8080.5' \
  'service_port=abc' \
  '{"service_port":8080.5}' \
  '{"service_port":true}' \
  '{"service_port":-1}' \
  '{"service_port":1023}' \
  '{"service_port":65536}'; do
  expect_task_failure 'Validate original service port' '"msg": "INVALID_SERVICE_PORT:' \
    "${deploy[@]}" -e "$invalid"
  cmp -- initial.json "$live"
  cmp -- initial.json "$stage"
  test ! -e "$backup"
  printf 'Rejected %s at the original port check.\n' "$invalid"
done

echo '[6/8] Change via key=value and verify the previous-state backup'
"${deploy[@]}" -e service_port=8081
check_port "$live" 8081
cmp -- "$stage" "$live"
cmp -- initial.json "$backup"

echo '[7/8] Roll back, repeat without changes and verify recovery boundaries'
"${rollback[@]}"
cmp -- initial.json "$live"
cmp -- initial.json "$backup"
repeat="$("${rollback[@]}")"
require_no_changes "$repeat"
printf 'damaged live\n' > "$live"
"${rollback[@]}"
cmp -- initial.json "$live"
cmp -- initial.json "$backup"
printf 'damaged backup\n' > damaged-backup.txt
cp -- damaged-backup.txt "$backup"
expect_task_failure 'Restore verified previous configuration explicitly' '"stderr": "FAILED: Expecting value:' \
  "${rollback[@]}"
cmp -- initial.json "$live"
cmp -- damaged-backup.txt "$backup"

echo '[8/8] Reject symlinked staging before Ansible can write outside .state'
mkdir -- outside
printf 'outside sentinel\n' > outside/service.json
cp -- outside/service.json outside-before.txt
mv -- .state/staging .state/staging-original
ln -s -- "$RUN/outside" .state/staging
expect_task_failure 'Check lab paths before writing files' '"stderr": "FAILED: symlink is not allowed' \
  "${deploy[@]}"
cmp -- outside-before.txt outside/service.json
cmp -- initial.json "$live"
test -L .state/staging

echo 'PASS: isolated deployment, validation, idempotence, backup, rollback and path checks'
