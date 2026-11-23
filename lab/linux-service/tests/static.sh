#!/usr/bin/env bash
set -euo pipefail
lab="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$lab"
for script in scripts/*.sh tests/*.sh; do
  bash -n "$script"
done
python3 -B tests/test_static.py
ansible-playbook -i inventory.example.ini deploy.yml --syntax-check
ansible-playbook -i inventory.example.ini rollback.yml --syntax-check
