#!/usr/bin/env bash
# The optional general tasks on one init, in a Plasma session:
# KVM/libvirt, printing (CUPS, Avahi, cups-browsed), Syncthing, Ollama.
#   optional.sh <init>
cd "$(dirname "$0")" || exit 1
init=${1:?init}
r() { ./run.sh "$init" "$@"; }
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; }
ok() { local d=$1; shift; if "$@" >/dev/null 2>&1; then pass "$d"; else fail "$d"; fi; }
wait_for() { local t=$1 i; shift; for ((i = 0; i < t; i++)); do r ssh "$@" >/dev/null 2>&1 && return 0; sleep 3; done; return 1; }
at_boot() { case $init in
  openrc) echo "rc-update show default | grep -qw $1" ;;
  runit)  echo "[ -L /etc/runit/runsvdir/default/$1 ]" ;;
  s6)     echo "s6 set status $1 | grep -q /active\$" ;;
  dinit)  echo "[ -e /etc/dinit.d/boot.d/$1 ]" ;; esac; }
up() { case $init in
  openrc) echo "rc-service $1 status" ;;
  runit)  echo "sv status $1 | grep -q ^run:" ;;
  s6)     echo "s6 live status $1 | grep -q /up" ;;
  dinit)  echo "dinitctl is-started $1" ;; esac; }
services() { # when
  local s
  for s in libvirtd virtlogd cupsd avahi-daemon cups-browsed; do
    ok "$1: $s starts at boot" r ssh "$(at_boot $s)"
    ok "$1: $s is up" r ssh "$(up $s)"
  done
}
. ./vmgate.sh; vm_gate
r fresh || exit 1
r switch plasma
echo "STEP optional: toolbox run (kvm, printing, syncthing, ollama)"
log=.vm/optional-$init-$(date +%H%M%S).log
r push ../../artix-toolbox.sh /home/tester/artix-toolbox.sh
r ssh "INSESS_PROC=plasmashell insess env TERM=dumb ./artix-toolbox.sh --only kvm,printing,syncthing,ollama --yes" > "$log" 2>&1
ok "optional: toolbox run exits cleanly (log $log)" test $? = 0
ok "optional: no task failed" sh -c "! grep -q '\[FAIL' $log"
services "before reboot"
ok "syncthing is installed" r ssh "command -v syncthing"
ok "SyncThingy (Flatpak) is installed" r ssh "flatpak info com.github.zocker_160.SyncThingy"
ok "ollama is installed" r ssh "test -x /usr/local/bin/ollama"
ok "ollama starts with the desktop session" r ssh "grep -q 'ollama serve' /home/tester/.config/autostart/ollama.desktop"
echo "STEP optional: reboot and log in"
r reboot 300 || { fail "VM comes back after the reboot"; exit 1; }
wait_for 50 "pgrep -f sddm-greeter" || fail "login screen comes up"
sleep 12; r type lab; r key ret
wait_for 40 "pgrep -u tester -x plasmashell" && pass "login starts Plasma" || fail "login starts Plasma"
sleep 30
services "after reboot"
ok "tester may use libvirt's system connection" r ssh "INSESS_PROC=plasmashell insess virsh -c qemu:///system list"
ok "/dev/kvm is usable by tester" r ssh "INSESS_PROC=plasmashell insess test -w /dev/kvm"
ok "CUPS answers" r ssh "lpstat -r | grep -q 'is running'"
ok "mDNS lookups go through Avahi" r ssh "grep -q mdns_minimal /etc/nsswitch.conf"
if wait_for 20 "curl -s 127.0.0.1:11434 | grep -q 'Ollama is running'"; then pass "ollama answers after login"
else fail "ollama answers after login"; fi
r stop
echo "STEP finished"
