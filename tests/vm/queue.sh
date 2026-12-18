#!/bin/bash
# Run the full test for each init given, at most 1 VM (or the number in .vm/cap) at a time.
cd "$(dirname "$0")"
# the cap can be changed while this runs: echo N > .vm/cap
for i in "$@"; do
  while [ "$(pgrep -fc 'run.sh [a-z0-9]+ all$')" -ge "$(cat .vm/cap 2>/dev/null || echo 1)" ]; do sleep 10; done
  ( ./run.sh "$i" all > ".vm/all-$i.out" 2>&1; echo "DONE rc=$?" >> ".vm/all-$i.out"; ./run.sh "$i" stop ) &
  sleep 5
done
wait
