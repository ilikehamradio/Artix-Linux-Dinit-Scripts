#!/usr/bin/env bash
# The two COSMIC tasks that build from source (SnapPea, the cosmic-greeter
# rebuild): new VM straight to COSMIC with them. Heavy Rust builds: 6 GB VM,
# and one at a time across all lanes.   builds.sh <init>
cd "$(dirname "$0")" || exit 1
init=${1:?init}
r() { ./run.sh "$init" "$@"; }
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; }
ok() { local d=$1; shift; if "$@" >/dev/null 2>&1; then pass "$d"; else fail "$d"; fi; }
exec 7>>.vm/build.lock; flock 7
export BUILDS=1 LAB_MEM=6G
. ./vmgate.sh; vm_gate
r fresh || exit 1
r switch cosmic
ok "cosmic: SnapPea is installed" r ssh "test -x /usr/bin/snappea"
ok "cosmic: SnapPea is the screenshot portal" r ssh "grep -qi snappea /home/tester/.config/xdg-desktop-portal/*.conf"
ok "cosmic: cosmic-greeter is the patched local build" r ssh "pacman -Qi cosmic-greeter | grep -q '^Validated By *: None'"
r stop
echo "STEP finished"
