#!/bin/bash
# Run the toolbox for real in a VM booted on one of Artix's inits.
#   run.sh <dinit|openrc|runit|s6> fresh        new VM (throws the old disk away)
#   run.sh <init> tb <toolbox args...>          push the working copy, run it as tester
#   run.sh <init> general                       the service tasks, a reboot, checks
#   run.sh <init> switch <plasma|cosmic|gnome>  move to that desktop, reboot, log in
#                                               through its login screen, checks
#   run.sh <init> all                           fresh, general, then plasma -> cosmic
#                                               -> gnome -> plasma
#   run.sh <init> ssh <cmd> | reboot | stop | shot <name>
# Each init has its own VM (SSH ports 22740-22743); base disks come from
# build-image.sh. Output: "STEP <name>" as each part starts, then one
# "PASS  <check>" or "FAIL  <check>" line per check.
set -uo pipefail
cd "$(dirname "$0")"
init=${1:?init}; what=${2:?what}; shift 2
case $init in s6) n=0 ;; runit) n=1 ;; openrc) n=2 ;; dinit) n=3 ;; *) echo "unknown init $init" >&2; exit 2 ;; esac
export LAB_INSTANCE=$n LAB_MEM=${LAB_MEM:-4G}
vm() { ./vmctl.sh "$@"; }
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; }
# ok "description" command... : one PASS/FAIL line from a command run here
ok() { local d=$1; shift; if "$@" >/dev/null 2>&1; then pass "$d"; else fail "$d"; fi; }
# Wait (up to $1 tries, 3 s apart) for a command in the VM to succeed
vm_wait() { local t=$1 i; shift; for ((i = 0; i < t; i++)); do vm ssh "$@" >/dev/null 2>&1 && return 0; sleep 3; done; return 1; }
session_proc() { case $1 in plasma) echo plasmashell ;; cosmic) echo cosmic-panel ;; gnome) echo gnome-shell ;; esac; }
# The desktop tester is logged into right now, if any
current_desktop() {
  local d
  for d in plasma cosmic gnome; do
    vm ssh "pgrep -u tester -x $(session_proc $d)" >/dev/null 2>&1 && { echo $d; return; }
  done
}

case $what in
fresh)
  echo "STEP new $init VM"
  [ -f ".vm/base-$init.qcow2" ] || ./build-image.sh "$init"
  vm stop; sleep 1; rm -f ".vm/run-$n.qcow2"
  vm start "$init" && vm wait 300 || { fail "VM boots and answers over SSH"; exit 1; }
  pass "VM boots and answers over SSH"
  vm push provision-vm.sh /root/provision-vm.sh; vm push insess /root/insess
  ok "base system set up" vm ssh "bash /root/provision-vm.sh $init" ;;
tb)
  vm push ../../artix-toolbox.sh /home/tester/artix-toolbox.sh
  vm ssh "chmod 755 /home/tester/artix-toolbox.sh; su - tester -c 'TERM=dumb ./artix-toolbox.sh $*'" ;;
general)
  echo "STEP general service tasks"
  tasks=ufw,numlock,backlight,power
  # the firewall would shut the test out
  vm ssh "pacman -S --noconfirm --needed ufw >/dev/null 2>&1; ufw allow 22/tcp >/dev/null"
  "$0" "$init" tb --only $tasks --yes > ".vm/general-$init.log" 2>&1
  ok "toolbox ran the service tasks without a failure" test $? = 0
  vm push checks.sh /root/checks.sh
  vm ssh "bash /root/checks.sh $init general 'before reboot'"
  echo "STEP general: reboot"
  vm reboot 300 || { fail "VM comes back after a reboot"; exit 1; }
  sleep 25   # sshd answers before the rest of the boot is through
  vm ssh "bash /root/checks.sh $init general 'after reboot'"
  "$0" "$init" tb --only $tasks --yes > ".vm/general-$init-2.log" 2>&1
  ok "second run succeeds" test $? = 0
  ok "second run changes nothing" sh -c "! grep -qE '^wrote |^installing ' .vm/general-$init-2.log" ;;
switch)
  d=${1:?desktop}; proc=$(session_proc "$d")
  case $d in
    plasma) greeter='pgrep -f sddm-greeter' ;;
    cosmic) greeter='pgrep -x cosmic-greeter' ;;
    gnome)  greeter='pgrep -u gdm-greeter -x gnome-shell' ;;
  esac
  from=$(current_desktop)
  log=.vm/switch-$init-$d-$(date +%H%M%S).log
  # The two COSMIC tasks that compile Rust for 20 minutes and several GB of RAM
  # have nothing to do with the init; BUILDS=1 runs them too
  skip=; [ "$d" = cosmic ] && [ -z "${BUILDS:-}" ] && skip="--skip cosmic_snappea,cosmic_greeter_fix"
  echo "STEP $d: toolbox run (from ${from:-no desktop})"
  vm push ../../artix-toolbox.sh /home/tester/artix-toolbox.sh; vm push checks.sh /root/checks.sh
  vm ssh "chmod 755 /home/tester/artix-toolbox.sh"
  if [ -n "$from" ]; then
    # inside the running desktop, as a terminal there would
    flock .vm/install.lock ./vmctl.sh ssh "INSESS_PROC=$(session_proc "$from") insess env TERM=dumb ./artix-toolbox.sh --desktop $d --no-general $skip --yes" > "$log" 2>&1
  else
    flock .vm/install.lock ./vmctl.sh ssh "su - tester -c 'TERM=dumb ./artix-toolbox.sh --desktop $d --no-general $skip --yes'" > "$log" 2>&1
  fi
  rc=$?
  ok "$d: toolbox run exits cleanly (log $log)" test $rc = 0
  ok "$d: no task failed" sh -c "! grep -q '\[FAIL' $log"
  if [ -n "$from" ]; then
    sleep 8   # runit acts on a changed link within 5 seconds
    ok "$d: the desktop it ran in ($from) is still up" vm ssh "pgrep -u tester -x $(session_proc "$from")"
  fi
  echo "STEP $d: reboot to its login screen"
  vm reboot 300 || { fail "$d: VM comes back after the reboot"; exit 1; }
  if vm_wait 50 "$greeter"; then pass "$d: login screen comes up"
  else fail "$d: login screen comes up"; vm shot "nogreeter-$init-$d" >/dev/null; fi
  sleep 12; vm shot "greeter-$init-$d" >/dev/null
  vm ssh "bash /root/checks.sh $init boot $d"
  echo "STEP $d: log in"
  [ "$d" = gnome ] && { vm key ret; sleep 2; }
  vm type lab; vm key ret
  if vm_wait 40 "pgrep -u tester -x $proc"; then pass "$d: login starts the desktop"
  else fail "$d: login starts the desktop"; vm shot "nologin-$init-$d" >/dev/null; fi
  echo "STEP $d: desktop settles, the move finishes"
  # the first login finishes the move in a terminal of its own (removes the old desktop)
  sleep 45
  vm_wait 100 "[ ! -e /home/tester/.config/autostart/artix-toolbox-finish.desktop ] && ! pgrep -f \"[a]rtix-toolbox.sh --\""
  vm shot "session-$init-$d" >/dev/null
  vm ssh "bash /root/checks.sh $init session $d"
  vm ssh "bash /root/checks.sh $init moved $d" ;;
all)
  "$0" "$init" fresh || exit 1
  "$0" "$init" general
  for d in plasma cosmic gnome plasma; do "$0" "$init" switch $d; done
  echo "STEP finished" ;;
ssh|reboot|stop|shot|key|type|wait|start|push) vm "$what" "$@" ;;
*) sed -n '2,13p' "$0"; exit 2 ;;
esac
