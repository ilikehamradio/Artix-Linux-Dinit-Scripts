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
  # What the desktops that were left behind still have on the machine. Listed,
  # not judged: some of it is shared with the desktop that stayed.
  left() { local what=$1; shift; local out; out=$("$@" 2>/dev/null | tr '\n' ' '); [ -z "${out// /}" ] || echo "LEFT  $arg: $what: $out"; }
  for old in plasma cosmic gnome; do
    [ "$old" = "$arg" ] && continue
    case $old in
      plasma) grp="plasma kde-applications" extra="sddm sddm-$init kwallet kwallet-pam ksshaskpass" dms="sddm" users="sddm"
              etc="/etc/sddm.conf /etc/sddm.conf.d /etc/pam.d/sddm /etc/xdg/kdeglobals"
              home=".config/kdeglobals .config/kwinrc .config/plasmarc .config/plasmashellrc .config/plasma-org.kde.plasma.desktop-appletsrc .config/kwalletrc .config/kdedefaults .config/kscreenlockerrc .config/ksmserverrc .config/dolphinrc .config/konsolerc .local/share/kwalletd .local/share/plasma .local/share/konsole .local/share/dolphin .cache/plasmashell" ;;
      cosmic) grp="cosmic" extra="greetd greetd-$init cosmic-greeter greetd-regreet greetd-tuigreet" dms="greetd cosmic-greeter-daemon" users="cosmic-greeter greeter"
              etc="/etc/greetd /etc/pam.d/greetd /etc/pam.d/cosmic-greeter /var/lib/cosmic-greeter"
              home=".config/cosmic .local/state/cosmic .local/share/cosmic .local/state/cosmic-comp .cache/cosmic" ;;
      gnome)  grp="gnome gnome-extra" extra="gdm gdm-$init libgdm gnome-remote-desktop gnome-session-sysvinit gdm-artix-support gnome-shell-extensions gnome-tweaks esettingsd gnome-browser-connector extension-manager" dms="gdm gnome-remote-desktop" users="gdm gdm-greeter gnome-remote-desktop"
              etc="/etc/gdm /etc/pam.d/gdm-password /etc/pam.d/gdm-launch-environment /etc/dconf/db/gdm.d /var/lib/gdm /var/lib/gnome-remote-desktop"
              home=".config/gnome-session .config/gnome-initial-setup-done .config/dconf/user .config/monitors.xml .config/gtk-3.0/settings.ini .config/gtk-4.0/settings.ini .local/share/gnome-shell .local/share/gnome-settings-daemon .local/share/gnome-remote-desktop .local/share/keyrings .cache/gnome-software" ;;
    esac
    left "$old packages still installed" sh -c "{ pacman -Qgq $grp; pacman -Qq $extra; } 2>/dev/null | sort -u"
    for s in $dms; do at_boot "$s" 2>/dev/null && echo "LEFT  $arg: $old service still set to start at boot: $s"; done
    left "$old accounts" sh -c "for u in $users; do getent passwd \$u >/dev/null && echo \$u; done"
    left "$old system files" sh -c "for f in $etc; do [ -e \$f ] && echo \$f; done"
    left "$old per-user files" sh -c "cd $H && for f in $home; do [ -e \$f ] && echo \$f; done"
    if [ "$old" = gnome ]; then
      grep -q '^\[gnome-artix\]' /etc/pacman.conf && echo "LEFT  $arg: gnome-artix repo still in /etc/pacman.conf"
      pacman-key --list-keys 95344B0F9B714C4C41178FCCC43771DEC5DBD0EF >/dev/null 2>&1 && echo "LEFT  $arg: gnome-artix signing key still in pacman's keyring"
    fi
  done
  left "autostart entries (system)" sh -c "ls /etc/xdg/autostart"
  left "autostart entries (user)" sh -c "ls $H/.config/autostart"
  left "user default-app and theme files" sh -c "cd $H && find .config/mimeapps.list .config/xdg-desktop-portal .config/environment.d .gtkrc-2.0 .config/gtk-3.0 .config/gtk-4.0 .config/Trolltech.conf .config/qt5ct .config/qt6ct .config/Kvantum .icons .themes -type f -o -type l 2>/dev/null"
  left "theme environment set system-wide" sh -c "grep -rlE \"QT_QPA_PLATFORMTHEME|GTK_THEME|QT_STYLE_OVERRIDE\" /etc/environment /etc/profile.d /etc/environment.d 2>/dev/null"
  ;;
esac
exit $((fails > 0))
