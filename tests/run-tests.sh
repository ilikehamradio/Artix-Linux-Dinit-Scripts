#!/usr/bin/env bash
# Run the Artix Linux Toolbox test suite in a throwaway Artix container.
#   tests/run-tests.sh            shellcheck + unit + integration
#   tests/run-tests.sh unit       just the unit tests (no network needed)
#   tests/run-tests.sh integration
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(dirname "$here")
image=artix-toolbox-test
what=${1:-all}

docker build -q -t "$image" "$here" >/dev/null

if [[ $what == all || $what == lint ]]; then
  echo "== shellcheck"
  docker run --rm -v "$repo:/mnt:ro" koalaman/shellcheck:stable -S warning -e SC2046,SC1007 /mnt/artix-toolbox.sh
  echo "ok"
fi
if [[ $what == all || $what == unit ]]; then
  echo "== unit tests (root, every outside command stubbed)"
  docker run --rm --network none -v "$repo:/src:ro" "$image" bats --print-output-on-failure tests/unit
fi
if [[ $what == all || $what == integration ]]; then
  echo "== integration tests (as a sudo user, real pacman)"
  docker run --rm -v "$repo:/src:ro" "$image" su tester -c 'bats --print-output-on-failure tests/integration'
fi
