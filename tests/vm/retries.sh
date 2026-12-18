#!/usr/bin/env bash
# The toolbox's two install retries, against real failures in a fresh VM:
#  - a cached package that fails its checksum (wget, bytes overwritten in the
#    cache) is thrown away and downloaded again;
#  - package lists older than the mirrors (rclone listed at a version the
#    mirrors don't have, so the download 404s) are brought up to date with a
#    full update, then the install goes through.
#   retries.sh [init]   (default dinit)
cd "$(dirname "$0")" || exit 1
init=${1:-dinit}
r() { ./run.sh "$init" "$@"; }
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; }
ok() { local d=$1; shift; if "$@" >/dev/null 2>&1; then pass "$d"; else fail "$d"; fi; }
. ./vmgate.sh; vm_gate
r fresh || exit 1

echo "STEP corrupted cached package"
r ssh "pacman -Q wget && pacman -Rdd --noconfirm wget; rm -f /var/cache/pacman/pkg/wget-*" >/dev/null 2>&1
r ssh "pacman -Sw --noconfirm wget" >/dev/null 2>&1
# Overwrite 4 KiB in the middle of the cached file; its size stays the same
ok "the cached wget is changed, same size" r ssh '
  f=$(ls /var/cache/pacman/pkg/wget-[0-9]*.pkg.tar.zst) && s=$(stat -c %s "$f") && h=$(sha256sum < "$f") &&
  dd if=/dev/urandom of="$f" bs=4096 count=1 seek=8 conv=notrunc status=none &&
  [ "$(stat -c %s "$f")" = "$s" ] && [ "$(sha256sum < "$f")" != "$h" ]'
log=.vm/retries-$init-cache.log
r tb --only wget --yes > "$log" 2>&1
ok "toolbox run exits cleanly (log $log)" test $? = 0
ok "pacman rejected the cached file" grep -q 'is corrupted (invalid or corrupted package' "$log"
ok "the toolbox downloaded it again" grep -q 'a cached package was out of date; downloading it again' "$log"
ok "wget is installed" r ssh "pacman -Q wget"

echo "STEP package lists older than the mirrors"
r ssh "pacman -Q rclone && pacman -Rdd --noconfirm rclone; rm -f /var/cache/pacman/pkg/rclone-*" >/dev/null 2>&1
# List rclone at 0.1-1 in its repo's database; dated 2020 so a refresh replaces it
r ssh '
  set -e
  repo=$(pacman -Si rclone | awk -F": " "/^Repository/ {print \$2}")
  db=/var/lib/pacman/sync/$repo.db
  t=$(mktemp -d); cd "$t"; bsdtar -xf "$db"
  d=$(ls -d rclone-[0-9]*)
  awk "p==\"V\" {\$0=\"0.1-1\"} p==\"F\" {\$0=\"rclone-0.1-1-x86_64.pkg.tar.zst\"} {p=\"\"} /^%VERSION%\$/ {p=\"V\"} /^%FILENAME%\$/ {p=\"F\"} {print}" "$d/desc" > desc.new
  mv desc.new "$d/desc"; mv "$d" rclone-0.1-1
  bsdtar -czf "$db" -- *
  touch -d 2020-01-01 "$db"; rm -f "$db.sig"; cd /; rm -rf "$t"' >/dev/null 2>&1
ok "pacman now asks for an rclone the mirrors don't have" r ssh "pacman -Si rclone | grep -q '^Version *: 0.1-1\$'"
ok "a plain install fails: the mirrors 404 the file" r ssh "pacman -Sw --noconfirm rclone 2>&1 | grep -q 'failed to retrieve some files'"
log=.vm/retries-$init-mirror.log
r tb --only rclone --yes > "$log" 2>&1
ok "toolbox run exits cleanly (log $log)" test $? = 0
ok "pacman could not get the file" grep -q 'failed to retrieve some files' "$log"
ok "the toolbox updated the package lists and tried again" grep -q 'the package lists are older than the mirrors; updating the system, then trying again' "$log"
ok "rclone is installed, at the mirrors' version" r ssh "pacman -Q rclone && ! pacman -Q rclone | grep -q ' 0.1-1\$'"
r stop
echo "STEP finished"
