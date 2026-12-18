#!/usr/bin/env bats
# The same tasks on OpenRC, runit and s6: services go through that init's own
# files and tools, and nothing of dinit's is touched.

load helpers

setup() { common_setup; }

no_dinit() {
  not_called "dinitctl"
  [ -z "$(ls -A /etc/dinit.d/boot.d)" ]
  [ -z "$(find /etc/dinit.d -type f)" ]
}

@test "detect_init: ARTIX_INIT wins, else the installed layout" {
  [ "$(ARTIX_INIT=s6 detect_init)" = s6 ]
  [ "$(detect_init)" = dinit ]
  rm -rf /etc/dinit.d; mkdir -p /etc/runlevels/default
  [ "$(detect_init)" = openrc ]
  rm -rf /etc/runlevels; mkdir -p /etc/runit/runsvdir
  [ "$(detect_init)" = runit ]
  rm -rf /etc/runit; mkdir -p /etc/s6/sv
  [ "$(detect_init)" = s6 ]
  rm -rf /etc/s6
  [ -z "$(detect_init)" ]
}

@test "check_system refuses an init it does not know" {
  FORCE=0 INIT=
  run check_system
  [ "$status" -eq 1 ]
  [[ $output == *"which init"* || $output == *"Artix"* ]]
}

@test "svc_pkg names this init's service packages, and skips the one Artix lacks" {
  use_init openrc; [ "$(svc_pkg sddm ufw | xargs)" = "sddm-openrc ufw-openrc" ]
  use_init runit;  [ "$(svc_pkg greetd)" = greetd-runit ]
  use_init s6;     [ -z "$(svc_pkg greetd)" ]; [ "$(svc_pkg gdm)" = gdm-s6 ]
}

@test "openrc: enable_svc adds to the default runlevel and starts" {
  use_init openrc; svc_installed ufw
  t enable_svc ufw
  [ -L /etc/runlevels/default/ufw ]
  called "rc-service ufw start"
  t enable_svc ufw
  [ "$(call_count "rc-update add ufw")" = 1 ]
  no_dinit
}

@test "openrc: a login screen is set for the next boot and the others dropped" {
  use_init openrc; svc_installed sddm greetd
  ln -s /etc/init.d/sddm /etc/runlevels/default/sddm
  ln -s /etc/init.d/gdm /etc/runlevels/default/gdm      # its package is gone
  t greetd_at_boot
  [ -L /etc/runlevels/default/greetd ]
  [ ! -L /etc/runlevels/default/sddm ]
  [ ! -L /etc/runlevels/default/gdm ]
  not_called "rc-service"
}

@test "openrc: svc_define writes an openrc-run script" {
  use_init openrc
  t svc_define demo process "/usr/bin/demo --flag" --need dbus --want avahi-daemon --before greetd --log /var/log/demo.log < /dev/null
  [ -x /etc/init.d/demo ]
  head -1 /etc/init.d/demo | grep -qx '#!/usr/bin/openrc-run'
  grep -qx 'command="/usr/bin/demo"' /etc/init.d/demo
  grep -qx 'command_args="--flag"' /etc/init.d/demo
  grep -q '^    need dbus$' /etc/init.d/demo
  grep -q '^    use avahi-daemon$' /etc/init.d/demo
  grep -q '^    before greetd$' /etc/init.d/demo
  bash -n /etc/init.d/demo
  t svc_define once oneshot "/usr/local/lib/x restore" --stop "/usr/local/lib/x save" < /dev/null
  grep -q '^start() {$' /etc/init.d/once
  grep -q '^stop() {$' /etc/init.d/once
  grep -q '^    /usr/local/lib/x save$' /etc/init.d/once
  bash -n /etc/init.d/once
}

@test "runit: enable_svc links the service" {
  use_init runit; svc_installed ufw
  t enable_svc ufw
  [ "$(readlink /etc/runit/runsvdir/default/ufw)" = /etc/runit/sv/ufw ]
  no_dinit
}

@test "runit, not running: a login screen switch is made directly" {
  use_init runit; svc_installed sddm greetd
  ln -s /etc/runit/sv/sddm /etc/runit/runsvdir/default/sddm
  t greetd_at_boot
  [ -L /etc/runit/runsvdir/default/greetd ]
  [ ! -L /etc/runit/runsvdir/default/sddm ]
  [ ! -e "$RUNIT_PENDING" ]
}

@test "runit, running: a login screen switch waits for the next boot" {
  use_init runit; svc_installed sddm greetd; RUNIT_LIVE=1
  ln -s /etc/runit/sv/sddm /etc/runit/runsvdir/default/sddm
  t greetd_at_boot
  # nothing moves under the running desktop
  [ -L /etc/runit/runsvdir/default/sddm ]
  [ ! -L /etc/runit/runsvdir/default/greetd ]
  grep -qx -- '-sddm' "$RUNIT_PENDING"
  grep -qx -- '+greetd' "$RUNIT_PENDING"
  svc_at_boot_p greetd
  if svc_at_boot_p sddm; then false; fi
  [ -x /etc/local.d/toolbox-services.start ]
  [ -L /etc/local.d/toolbox-services.stop ]
  # running it again adds nothing
  t greetd_at_boot
  [ "$(wc -l < "$RUNIT_PENDING")" = 2 ]
  # the old package goes, leaving only its supervise directory
  rm /etc/runit/sv/sddm/run; mkdir /etc/runit/sv/sddm/supervise
  # boot: the script makes the change and clears the list
  sh /etc/local.d/toolbox-services.start
  [ -L /etc/runit/runsvdir/default/greetd ]
  [ ! -L /etc/runit/runsvdir/default/sddm ]
  [ ! -e /etc/runit/sv/sddm ]
  [ ! -e "$RUNIT_PENDING" ]
  sh /etc/local.d/toolbox-services.start
}

@test "runit, running: switching back before a reboot cancels the wait" {
  use_init runit; svc_installed sddm greetd; RUNIT_LIVE=1
  ln -s /etc/runit/sv/sddm /etc/runit/runsvdir/default/sddm
  t dm_at_boot greetd
  t dm_at_boot sddm
  sh /etc/local.d/toolbox-services.start
  [ -L /etc/runit/runsvdir/default/sddm ]
  [ ! -L /etc/runit/runsvdir/default/greetd ]
}

@test "runit: svc_define writes run and finish" {
  use_init runit
  t svc_define once oneshot "/usr/local/lib/x restore" --stop "/usr/local/lib/x save" --need dbus < /dev/null
  [ -x /etc/runit/sv/once/run ]
  [ -x /etc/runit/sv/once/finish ]
  grep -qx 'sv check dbus >/dev/null || exit 1' /etc/runit/sv/once/run
  grep -qx 'exec chpst -b once pause' /etc/runit/sv/once/run
  grep -qx 'exec /usr/local/lib/x save' /etc/runit/sv/once/finish
  t svc_define demo process /usr/bin/demo < /dev/null
  grep -qx 'exec /usr/bin/demo 2>&1' /etc/runit/sv/demo/run
  sh -n /etc/runit/sv/demo/run
}

@test "s6: enable_svc enables in the set and commits" {
  use_init s6; svc_installed ufw
  t enable_svc ufw
  grep -qx ufw /etc/s6/enabled
  called "s6 set commit"
  t enable_svc ufw
  [ "$(call_count "s6 set enable -p ufw")" = 1 ]
  no_dinit
}

@test "s6: svc_define writes a service directory and syncs the repository" {
  use_init s6; svc_installed dbus
  t svc_define demo process /usr/bin/demo --need dbus --want nothere < /dev/null
  [ "$(cat /etc/s6/sv/demo/type)" = longrun ]
  [ -x /etc/s6/sv/demo/run ]
  [ -e /etc/s6/sv/demo/dependencies.d/dbus ]
  [ ! -e /etc/s6/sv/demo/dependencies.d/nothere ]
  called "s6 repository sync"
  : > "$STUB_LOG"
  t svc_define demo process /usr/bin/demo --need dbus --want nothere < /dev/null
  not_called "s6 repository sync"
  t svc_define once oneshot /usr/local/lib/x --stop "/usr/local/lib/x save" < /dev/null
  [ "$(cat /etc/s6/sv/once/type)" = oneshot ]
  [ "$(cat /etc/s6/sv/once/up)" = /usr/local/lib/x ]
  [ "$(cat /etc/s6/sv/once/down)" = "/usr/local/lib/x save" ]
}

@test "s6: the old login screen's package stays during a switch" {
  use_init s6; svc_installed sddm gdm; installed sddm-s6
  echo sddm >> /etc/s6/enabled
  t dm_remove $(svc_pkg sddm greetd)
  not_called "pacman -Rdd"
  [ "${DM_LINKS[*]}" = sddm ]
  t dm_at_boot gdm
  grep -qx gdm /etc/s6/enabled
  if grep -qx sddm /etc/s6/enabled; then false; fi
  not_called "s6 live start"
}

@test "s6: greetd gets a service from the toolbox" {
  use_init s6; svc_installed dbus
  t greetd_service
  [ -x /etc/s6/sv/greetd/run ]
  grep -qx /usr/bin/greetd /etc/s6/sv/greetd/run
  use_init openrc
  t greetd_service
  [ ! -e /etc/init.d/greetd ]
}

@test "every init: the general service tasks use its packages and services" {
  local i
  for i in openrc runit s6; do
    reset_root; mkdir -p /etc/dinit.d/boot.d; : > "$STUB_LOG"; FAKE_PKGS=()
    use_init "$i"; svc_installed ufw power-profiles-daemon virtlogd libvirtd cupsd avahi-daemon dbus
    t task_ufw
  t task_power
  t task_kvm
  t task_backlight
  t task_numlock
    have_pkg "ufw-$i" "power-profiles-daemon-$i" "libvirt-$i"
    for s in ufw power-profiles-daemon virtlogd libvirtd backlight numlock; do svc_at_boot_p "$s"; done
    no_dinit
  done
}

@test "every init: login screen tasks install that init's service package" {
  local i
  for i in openrc runit; do
    reset_root; mkdir -p /etc/dinit.d/boot.d; : > "$STUB_LOG"; FAKE_PKGS=()
    use_init "$i"; svc_installed sddm
    installed "greetd-$i"
    t task_plasma_sddm
    have_pkg sddm "sddm-$i"
    if have_pkg "greetd-$i"; then false; fi
    svc_at_boot_p sddm
    no_dinit
  done
}

@test "session_audio: an autostart entry, unless something already starts PipeWire" {
  use_init runit
  t session_audio
  [ -x /usr/local/lib/session-audio ]
  grep -q '^NotShowIn=GNOME;$' /etc/xdg/autostart/session-audio.desktop
  sh -n /usr/local/lib/session-audio
  rm -f /etc/xdg/autostart/session-audio.desktop
  mkdir -p "$HOME/.config/autostart"
  echo 'Exec=artix-pipewire-launcher' > "$HOME/.config/autostart/pw.desktop"
  t session_audio
  [ ! -e /etc/xdg/autostart/session-audio.desktop ]
}

@test "dbus_user_bus: dinit's user service only on dinit" {
  use_init openrc
  t dbus_user_bus
  [ -f /etc/profile.d/dbus-user-bus.sh ]
  [ -f /etc/xdg/autostart/session-audio.desktop ]
  [ ! -e "$HOME/.config/dinit.d/dbus" ]
  [ ! -e /usr/local/lib/wait-session-bus ]
}

@test "ollama: starts with the session where there are no user services" {
  use_init s6; stub_cmd ollama
  t task_ollama
  grep -q 'ollama serve' "$HOME/.config/autostart/ollama.desktop"
  [ ! -e "$HOME/.config/dinit.d/ollama" ]
}

# --- saved passwords: gnome-keyring <-> KWallet -------------------------------
secrets_env() {
  export DBUS_SESSION_BUS_ADDRESS=unix:path=/nonexistent
  SECRETS_TRANSFER=$HOME/.local/state/artix-toolbox/secrets-transfer.json
  installed python-secretstorage
  OWNER=$1
  secrets_owner() { echo "$OWNER"; }
  secrets_helper() {
    log_call "secrets_helper $1"
    case $1 in
      export) echo secret > "$2"; echo "${EXPORTED:-3} 0" ;;
      import) echo "${IMPORTED:-3 0}"; return "${IMPORT_RC:-0}" ;;
    esac
  }
}

@test "the secrets tasks are off by default and --with adds one" {
  [ "${TASK_DEFAULT[plasma_secrets]}" = off ]
  [ "${TASK_DEFAULT[gnome_secrets]}" = off ]
  [ "${TASK_DEFAULT[cosmic_secrets]}" = off ]
  DESKTOP=plasma NO_GENERAL=1 WITH=plasma_secrets
  select_from_args
  [ -n "${SELECTED[plasma_secrets]:-}" ]
  [ -n "${SELECTED[plasma_sddm]:-}" ]
}

@test "migrate_secrets copies out in the old desktop and waits for the new one" {
  secrets_env gnome-keyring
  XDG_CURRENT_DESKTOP=GNOME
  run migrate_secrets gnome-keyring kwallet plasma
  [ "$status" -eq 3 ]
  [ -e "$SECRETS_TRANSFER" ]
  [[ $output == *"copied 3 saved passwords out of gnome-keyring"* ]]
  # a second run before the move still waits, and keeps the copy
  run migrate_secrets gnome-keyring kwallet plasma
  [ "$status" -eq 3 ]
  [ -e "$SECRETS_TRANSFER" ]
}

@test "migrate_secrets does nothing when the old store isn't the one in use, or is empty" {
  secrets_env kwallet
  XDG_CURRENT_DESKTOP=KDE
  run migrate_secrets gnome-keyring kwallet plasma
  [ "$status" -eq 0 ]
  [ ! -e "$SECRETS_TRANSFER" ]
  secrets_env gnome-keyring
  XDG_CURRENT_DESKTOP=GNOME EXPORTED=0
  run migrate_secrets gnome-keyring kwallet plasma
  [ "$status" -eq 0 ]
  [ ! -e "$SECRETS_TRANSFER" ]
}

@test "migrate_secrets copies in on the new desktop and wipes the copy" {
  secrets_env kwallet
  XDG_CURRENT_DESKTOP=KDE
  mkdir -p "${SECRETS_TRANSFER%/*}"; echo secret > "$SECRETS_TRANSFER"
  run migrate_secrets gnome-keyring kwallet plasma
  [ "$status" -eq 0 ]
  [ ! -e "$SECRETS_TRANSFER" ]
  [[ $output == *"copied 3 saved passwords into KWallet"* ]]
}

@test "migrate_secrets wipes the copy and says the originals are safe when the copy in fails" {
  secrets_env kwallet
  XDG_CURRENT_DESKTOP=KDE IMPORTED="1 2" IMPORT_RC=4
  mkdir -p "${SECRETS_TRANSFER%/*}"; echo secret > "$SECRETS_TRANSFER"
  run migrate_secrets gnome-keyring kwallet plasma
  [ "$status" -eq 1 ]
  [ ! -e "$SECRETS_TRANSFER" ]
  [[ $output == *"Nothing is lost"* ]]
  # the new store not answering: same outcome, nothing imported
  secrets_env ""
  : > "$STUB_LOG"
  echo secret > "$SECRETS_TRANSFER"
  run migrate_secrets gnome-keyring kwallet plasma
  [ "$status" -eq 1 ]
  [ ! -e "$SECRETS_TRANSFER" ]
  if grep -q "secrets_helper import" "$STUB_LOG"; then false; fi
}

@test "remove_kde keeps the wallet's own files" {
  mkdir -p "$HOME/.local/share/kwalletd" "$HOME/.local/share/konsole"
  touch "$HOME/.local/share/kwalletd/kdewallet.kwl"
  installed plasma-workspace
  FAKE_GROUP[plasma]="plasma-workspace"
  t remove_kde pre-test
  [ -e "$HOME/.local/share/kwalletd/kdewallet.kwl" ]
  [ ! -e "$HOME/.local/share/konsole" ]
}
