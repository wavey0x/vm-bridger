#!/usr/bin/env bash
set -euo pipefail

if [[ -f .env ]]; then
  set -a
  # shellcheck disable=SC1091
  source .env
  set +a
fi

forge fmt --check
forge lint --deny notes
forge build --sizes --force
forge test --force -vvv
