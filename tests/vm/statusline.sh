#!/bin/bash
# One line: "<VMs running>/<cap> | <init: step, checks done/~144, failures> ... | queued: ..."
cd "$(dirname "$0")"
n=0; for p in $(pgrep -f '[q]emu-system'); do grep -qa artix-toolbox-test "/proc/$p/cmdline" && n=$((n + 1)); done
o="$n/$(cat .vm/cap 2>/dev/null || echo 2)"; q=
for i in runit s6 openrc dinit; do
  f=.vm/all-$i.out
  if [ ! -s "$f" ]; then q="$q $i"; continue; fi
  if grep -q '^DONE' "$f"; then s=finished; else s=$(grep '^STEP' "$f" | tail -n 1 | cut -c6-50); fi
  o="$o | $i: $s, $(grep -cE '^(PASS|FAIL)' "$f")/~144, fail=$(grep -c '^FAIL' "$f")"
done
echo "$o | queued:${q:- none} | $(date +%T)"
