#!/usr/bin/env bash
# GNOME with the greetd + regreet login screen (the off-by-default fallback)
# in place of GDM.   greetd-gnome.sh <init>
cd "$(dirname "$0")" || exit 1
init=${1:?init}
r() { ./run.sh "$init" "$@"; }
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; }
ok() { local d=$1; shift; if "$@" >/dev/null 2>&1; then pass "$d"; else fail "$d"; fi; }
wait_for() { local t=$1 i; shift; for ((i = 0; i < t; i++)); do r ssh "$@" >/dev/null 2>&1 && return 0; sleep 3; done; return 1; }
. ./vmgate.sh; vm_gate
r fresh || exit 1
log=.vm/greetd-$init-$(date +%H%M%S).log
echo "STEP gnome+regreet: toolbox run (from no desktop)"
r push ../../artix-toolbox.sh /home/tester/artix-toolbox.sh; r push checks.sh /root/checks.sh
r ssh "chmod 755 /home/tester/artix-toolbox.sh"
r ssh "su - tester -c 'TERM=dumb ./artix-toolbox.sh --desktop gnome --no-general --skip gnome_greeter --with gnome_greeter_greetd --yes'" > "$log" 2>&1
ok "gnome+regreet: toolbox run exits cleanly (log $log)" test $? = 0
ok "gnome+regreet: no task failed" sh -c "! grep -q '\[FAIL' $log"
echo "STEP gnome+regreet: reboot to its login screen"
r reboot 300 || { fail "gnome+regreet: VM comes back after the reboot"; exit 1; }
if wait_for 50 "pgrep -x regreet"; then pass "gnome+regreet: regreet login screen comes up"
else fail "gnome+regreet: regreet login screen comes up"; r shot "nogreeter-$init-regreet" >/dev/null; fi
ok "gnome+regreet: gdm is not installed" r ssh "! pacman -Q gdm"
r ssh "bash /root/checks.sh $init boot cosmic" | sed -n 's/cosmic: greetd/gnome+regreet: greetd/p' | grep greetd
sleep 12; r shot "greeter-$init-regreet" >/dev/null
echo "STEP gnome+regreet: log in"
r type tester; r key tab; r type lab; r key ret
if wait_for 40 "pgrep -u tester -x gnome-shell"; then pass "gnome+regreet: login starts GNOME"
else
  r key ret; sleep 2; r type lab; r key ret
  if wait_for 30 "pgrep -u tester -x gnome-shell"; then pass "gnome+regreet: login starts GNOME"
  else fail "gnome+regreet: login starts GNOME"; r shot "nologin-$init-regreet" >/dev/null
       echo "INFO  sessions on the machine: $(r ssh 'ls /usr/share/wayland-sessions' | tr '\n' ' '), running: $(r ssh 'pgrep -u tester -a . | cut -c1-40 | tr "\n" ";"')"; fi
fi
echo "STEP gnome+regreet: desktop settles, the move finishes"
sleep 45
wait_for 100 "[ ! -e /home/tester/.config/autostart/artix-toolbox-finish.desktop ] && ! pgrep -f \"[a]rtix-toolbox.sh --\""
r shot "session-$init-regreet" >/dev/null
r ssh "bash /root/checks.sh $init session gnome"
r ssh "bash /root/checks.sh $init moved gnome" | grep -v '^LEFT'
res=$(r ssh 'for p in gnome-session-sysvinit gnome-remote-desktop; do h=$(pacman -Q $p 2>/dev/null | cut -d" " -f2); g=$(pacman -Si gnome-artix/$p 2>/dev/null | sed -n "s/^Version *: *//p"); [ -n "$h" ] && [ "$h" = "$g" ] && echo "ok $p $h" || echo "BAD $p installed=${h:-none} gnome-artix=${g:-none}"; done' | tr "\n" ";")
case $res in *BAD*|"") fail "gnome+regreet: session packages are the gnome-artix builds: $res" ;; *) pass "gnome+regreet: session packages are the gnome-artix builds" ;; esac
echo "INFO  versions: $res"
r stop
echo "STEP finished"
