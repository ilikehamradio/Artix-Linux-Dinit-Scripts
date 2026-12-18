#!/bin/bash
# One line per running test: checks done, failures, the step it is on.
cd "$(dirname "$0")"
for i in dinit openrc runit s6; do
  f=.vm/all-$i.out; [ -s "$f" ] || continue
  printf '[%s] done=%s fail=%s step: %s | last: %s || ' "$i" "$(grep -cE '^(PASS|FAIL)' "$f")" "$(grep -c '^FAIL' "$f")" \
    "$(grep '^STEP' "$f" | tail -n 1 | cut -c6-60)" "$(tail -n 1 "$f" | cut -c1-70)"
done
echo
