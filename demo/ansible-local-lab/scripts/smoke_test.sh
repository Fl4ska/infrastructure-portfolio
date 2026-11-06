#!/usr/bin/env bash
set -euo pipefail
export ANSIBLE_NOCOLOR=1
LAB="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$LAB"
if [[ -L .state ]]; then
  echo "Refusing to run: .state is a symlink" >&2
  exit 1
fi
# The integration test is limited to disposable local demo state.
rm -rf -- "$LAB/.state"

echo "[1/7] Python unit tests"
python3 -m unittest discover -s tests -v

echo "[2/7] Ansible syntax checks"
ansible-playbook -i inventory.ini playbooks/deploy.yml --syntax-check
ansible-playbook -i inventory.ini playbooks/rollback.yml --syntax-check

echo "[3/7] Initial deployment"
ansible-playbook -i inventory.ini playbooks/deploy.yml

echo "[4/7] Idempotence on the second run"
second="$(ansible-playbook -i inventory.ini playbooks/deploy.yml)"
printf '%s\n' "$second"
if ! grep -Eq 'changed=0[[:space:]]+unreachable=0[[:space:]]+failed=0' <<<"$second"; then
  echo "Expected an idempotent second deployment" >&2
  exit 1
fi

echo "[5/7] Invalid candidate must be rejected"
if ansible-playbook -i inventory.ini playbooks/deploy.yml -e service_port=443 >"$LAB/.state/invalid-run.log" 2>&1; then
  echo "Invalid privileged port was accepted" >&2
  exit 1
fi
python3 - "$LAB/.state/live/service.json" 8080 <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as stream:
    assert json.load(stream)["port"] == int(sys.argv[2]), "unexpected live port"
PY

echo "[6/7] Changed configuration must create previous-state backup"
ansible-playbook -i inventory.ini playbooks/deploy.yml -e service_port=8081
python3 - "$LAB/.state/live/service.json" "$LAB/.state/backup/service.json" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as stream:
    assert json.load(stream)["port"] == 8081
with open(sys.argv[2], encoding="utf-8") as stream:
    assert json.load(stream)["port"] == 8080
PY

echo "[7/7] Explicit rollback"
ansible-playbook -i inventory.ini playbooks/rollback.yml
python3 - "$LAB/.state/live/service.json" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as stream:
    assert json.load(stream)["port"] == 8080
PY

echo "PASS: validation, idempotence, negative test, change, backup, rollback"
