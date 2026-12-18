#!/bin/bash
# Checks run inside a test VM as root; one PASS/FAIL line each.
#   checks.sh <init> general <label>
#   checks.sh <init> boot <plasma|cosmic|gnome>      which login screen starts at boot
#   checks.sh <init> session <plasma|cosmic|gnome>   the logged-in desktop
#   checks.sh <init> moved <plasma|cosmic|gnome>     the old desktops are gone
init=$1 what=$2 arg=${3:-}
fails=0
chk() {
  local d=$1; shift
  if "$@" >/dev/null 2>&1; then echo "PASS  $arg: $d"; else echo "FAIL  $arg: $d"; fails=$((fails + 1)); fi
}
no() { ! "$@"; }
# Asked of the init itself: is a service set to start at boot / up right now
at_boot() {
  case $init in
    dinit)  [ -e "/etc/dinit.d/boot.d/$1" ] ;;
    openrc) rc-update show default | grep -qw "$1" ;;
    runit)  [ -L "/etc/runit/runsvdir/default/$1" ] ;;
    s6)     s6 set status "$1" | grep -q '/active$' ;;
  esac
}
up() {
  case $init in
    dinit)  dinitctl is-started "$1" ;;
    openrc) rc-service "$1" status ;;
    runit)  sv status "$1" | grep -q '^run:' ;;
    s6)     s6 live status "$1" | grep -q '/up' ;;
  esac
}
case $arg in
  plasma) proc=plasmashell dm=sddm ;;
  cosmic) proc=cosmic-panel dm=greetd ;;
  gnome)  proc=gnome-shell dm=gdm ;;
esac
export INSESS_PROC=${proc:-}
H=/home/tester

case $what in
general)
  for s in ufw power-profiles-daemon numlock backlight; do
    chk "$s starts at boot" at_boot "$s"
    chk "$s is up" up "$s"
  done
  chk "firewall is active" sh -c 'ufw status | grep -q "Status: active"'
  chk "power-profiles-daemon runs" pgrep -x power-profiles-
  chk "brightness helper is installed" test -x /usr/local/lib/backlight-state
  chk "nothing of dinit's on another init" sh -c "[ $init = dinit ] || [ ! -e /etc/dinit.d ]"
  ;;
boot)
  for s in sddm gdm greetd; do
    if [ "$s" = "$dm" ]; then
      chk "$s starts at boot" at_boot "$s"
      chk "$s is up" up "$s"
    else
      chk "$s does not start at boot" no at_boot "$s"
      chk "$s is not running" no pgrep -x "$s"
    fi
  done
  if [ "$arg" = cosmic ]; then
    chk "cosmic-greeter-daemon starts at boot" at_boot cosmic-greeter-daemon
    chk "cosmic-greeter-daemon runs" pgrep -x cosmic-greeter-
  else
    chk "cosmic-greeter-daemon does not start at boot" no at_boot cosmic-greeter-daemon
  fi
  chk "no service change is still waiting (runit)" test ! -e /etc/runit/toolbox-pending
  ;;
session)
  chk "desktop is up ($proc)" pgrep -u tester -x "$proc"
  chk "exactly one PipeWire" sh -c '[ "$(pgrep -u tester -c -x pipewire)" = 2 ] || [ "$(pgrep -u tester -c -x pipewire)" = 1 ]'
  chk "WirePlumber runs" pgrep -u tester -x wireplumber
  chk "a sound device is there" insess sh -c 'wpctl status | grep -qiE "sink|output"'
  chk "session bus is inside the login session" insess sh -c '
    p=$(dbus-send --session --dest=org.freedesktop.DBus --print-reply=literal /org/freedesktop/DBus \
        org.freedesktop.DBus.GetConnectionUnixProcessID string:org.freedesktop.DBus)
    [ "$(cat /proc/${p##* }/cgroup)" = "$(cat /proc/self/cgroup)" ]'
  chk "login session is active and local" insess sh -c '
    [ "$(loginctl show-session "$XDG_SESSION_ID" -p Active --value)" = yes ] &&
    [ "$(loginctl show-session "$XDG_SESSION_ID" -p Remote --value)" = no ]'
  chk "polkit treats the session as active (no password to mount)" insess sh -c '
    pkcheck --action-id org.freedesktop.udisks2.filesystem-mount --process $$'
  chk "a portal is running" pgrep -u tester -f xdg-desktop-portal
  chk "no core dumps" sh -c '[ -z "$(ls /var/lib/systemd/coredump /var/lib/coredump 2>/dev/null)" ]'
  ;;
moved)
  chk "the move finished (nothing queued)" sh -c "[ ! -e $H/.config/autostart/artix-toolbox-finish.desktop ] && ! pgrep -f \"[a]rtix-toolbox.sh --\""
  chk "no task failed in the last toolbox run" sh -c "f=\$(ls -t $H/.local/state/artix-toolbox/*.log | head -1); ! grep -q '\\[FAIL' \"\$f\""
  [ "$arg" = plasma ] || chk "Plasma is gone" sh -c '[ "$(pacman -Qq | grep -cE "^(plasma-workspace|kwin|sddm)$")" = 0 ]'
  [ "$arg" = cosmic ] || chk "COSMIC is gone" sh -c '[ "$(pacman -Qq | grep -cE "^cosmic-(session|comp|greeter)$")" = 0 ]'
  [ "$arg" = gnome ]  || chk "GNOME is gone" sh -c '[ "$(pacman -Qq | grep -cE "^(gnome-shell|gdm)$")" = 0 ]'
  chk "no other init's service packages installed" sh -c \
    "[ -z \"\$(pacman -Qq | grep -E -- '-(dinit|openrc|runit|s6)\$' | grep -vE -- '-$init\$' | grep -vE '^(s6|dinit|runit|openrc)-|^elogind-|^turnstile-')\" ]"
  chk "desktop still up after the move" pgrep -u tester -x "$proc"
  ;;
esac
exit $((fails > 0))
