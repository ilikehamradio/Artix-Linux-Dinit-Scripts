#!/usr/bin/env bats
# The shared helpers every task builds on

load helpers

setup() { common_setup; }

@test "pkg_install installs only what's missing" {
  installed a
  t pkg_install a b c
  called "pacman -S --needed --noconfirm b c"
  not_called "pacman -S --needed --noconfirm a"
}

@test "pkg_install does nothing when everything is installed" {
  installed a b
  t pkg_install a b
  not_called "pacman -S"
}

@test "have_pkg and installed_of" {
  installed a c
  have_pkg a
  ! have_pkg b
  [ "$(installed_of a b c | xargs)" = "a c" ]
}

@test "put_file writes a new file with the mode, then leaves an identical one alone" {
  run put_file "$HOME/x/f" 755 <<<"hello"
  [ "$status" -eq 0 ]
  [ "$output" = "wrote $HOME/x/f" ]
  [ "$(cat "$HOME/x/f")" = hello ]
  [ "$(stat -c %a "$HOME/x/f")" = 755 ]
  run put_file "$HOME/x/f" 755 <<<"hello"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}

@test "put_file rewrites a file whose content changed" {
  echo old > "$HOME/f"
  put_file "$HOME/f" <<<"new"
  [ "$(cat "$HOME/f")" = new ]
}

@test "put_file --keep never touches an existing file" {
  echo mine > "$HOME/f"
  run put_file --keep "$HOME/f" <<<"theirs"
  [ "$status" -eq 1 ]
  [ "$(cat "$HOME/f")" = mine ]
}

@test "ensure_option adds under [options] once and skips keys already set" {
  printf '[options]\n#Devel\nBottomUp\n' > /etc/paru.conf
  t ensure_option /etc/paru.conf Devel
  t ensure_option /etc/paru.conf Devel
  t ensure_option /etc/paru.conf BottomUp
  t ensure_option /etc/paru.conf "DevelSuffixes = -git"
  [ "$(grep -c '^Devel$' /etc/paru.conf)" -eq 1 ]
  [ "$(grep -c '^BottomUp$' /etc/paru.conf)" -eq 1 ]
  grep -q '^#Devel$' /etc/paru.conf
  grep -q '^DevelSuffixes = -git$' /etc/paru.conf
}

@test "ensure_option creates [options] when the file has none" {
  t ensure_option /etc/paru.conf Chroot
  [ "$(cat /etc/paru.conf)" = $'[options]\nChroot' ]
}

@test "ensure_line appends a line once" {
  mkdir -p /etc/cups
  t ensure_line /etc/cups/cups-browsed.conf "CreateIPPPrinterQueues All"
  t ensure_line /etc/cups/cups-browsed.conf "CreateIPPPrinterQueues None"
  [ "$(cat /etc/cups/cups-browsed.conf)" = "CreateIPPPrinterQueues All" ]
}

@test "enable_svc enables services without a boot.d link and starts them" {
  touch /etc/dinit.d/ufw
  ln -s ../ufw /etc/dinit.d/boot.d/ufw
  t enable_svc ufw cupsd
  not_called "dinitctl enable ufw"
  called "dinitctl enable cupsd"
  called "dinitctl is-started ufw"
}

@test "add_groups adds the user only to groups that exist and they're not in" {
  command groupadd -f tbx_in && command groupadd -f tbx_out
  command gpasswd -a tester tbx_in >/dev/null
  t add_groups tbx_in tbx_out tbx_missing
  called "usermod -aG tbx_out tester"
  not_called "usermod -aG tbx_in"
  not_called "usermod -aG tbx_missing"
}

@test "mime_default sets a default when there is none" {
  touch /usr/share/applications/app.desktop
  t mime_default app.desktop text/plain
  called "xdg-mime default app.desktop text/plain"
}

@test "mime_default keeps a default pointing at an installed app" {
  touch /usr/share/applications/app.desktop /usr/share/applications/mine.desktop
  printf '[Default Applications]\ntext/plain=mine.desktop;\n' > "$HOME/.config/mimeapps.list"
  t mime_default app.desktop text/plain
  not_called "xdg-mime default"
}

@test "mime_default replaces a default pointing at an app that's gone" {
  touch /usr/share/applications/app.desktop
  printf '[Default Applications]\ntext/plain=gone.desktop\n' > "$HOME/.config/mimeapps.list"
  t mime_default app.desktop text/plain
  called "xdg-mime default app.desktop text/plain"
}

@test "mime_default does nothing when the app isn't installed" {
  t mime_default nothere.desktop text/plain
  not_called "xdg-mime"
}

@test "remove_set keeps packages something outside the set needs" {
  installed a b c outsider
  FAKE_REQBY[a]="b"
  FAKE_REQBY[c]="outsider"
  t remove_set a b c
  [ "$(tr ' ' '\n' <<<"$REMOVED" | sort | xargs)" = "a b" ]
  have_pkg c
  ! have_pkg a
}

@test "remove_set keeps a package whose dependent is itself kept" {
  installed a b outsider
  FAKE_REQBY[a]="b"
  FAKE_REQBY[b]="outsider"
  t remove_set a b
  [ -z "$REMOVED" ]
  not_called "pacman -Rns"
}

@test "remove_set does nothing when none are installed" {
  t remove_set x y
  [ -z "$REMOVED" ]
  not_called "pacman -R"
}

@test "remove_set returns pacman's failure" {
  installed a
  FAKE_FAIL_REMOVE=1
  run remove_set a
  [ "$status" -ne 0 ]
}

@test "in_desktop matches XDG_CURRENT_DESKTOP" {
  XDG_CURRENT_DESKTOP=ubuntu:GNOME
  in_desktop GNOME
  ! in_desktop KDE
}

@test "backup_config copies ~/.config once" {
  echo 1 > "$HOME/.config/a"
  t backup_config pre-test
  echo 2 > "$HOME/.config/a"
  t backup_config pre-test
  [ "$(cat "$HOME/.config.pre-test/a")" = 1 ]
}

@test "dm_remove force-removes only the installed display-manager services" {
  installed sddm-dinit
  t dm_remove sddm-dinit gdm-dinit
  called "pacman -Rdd --noconfirm sddm-dinit"
  not_called "pacman -Rdd --noconfirm gdm-dinit"
}

@test "greetd_at_boot links greetd and drops the other display managers" {
  touch /etc/dinit.d/sddm
  ln -s ../sddm /etc/dinit.d/boot.d/sddm
  ln -s ../gdm /etc/dinit.d/boot.d/gdm
  ln -s ../nowhere /etc/dinit.d/boot.d/dinit-user-spawn
  t greetd_at_boot
  [ "$(readlink /etc/dinit.d/boot.d/greetd)" = ../greetd ]
  [ ! -e /etc/dinit.d/boot.d/sddm ] && [ ! -L /etc/dinit.d/boot.d/gdm ]
  [ ! -L /etc/dinit.d/boot.d/dinit-user-spawn ]
}

@test "dm_at_boot gdm links gdm and drops the other display managers" {
  touch /etc/dinit.d/gdm
  ln -s ../sddm /etc/dinit.d/boot.d/sddm
  ln -s ../greetd /etc/dinit.d/boot.d/greetd
  ln -s ../cosmic-greeter-daemon /etc/dinit.d/boot.d/cosmic-greeter-daemon
  t dm_at_boot gdm
  [ "$(readlink /etc/dinit.d/boot.d/gdm)" = ../gdm ]
  [ ! -L /etc/dinit.d/boot.d/sddm ] && [ ! -L /etc/dinit.d/boot.d/greetd ] && [ ! -L /etc/dinit.d/boot.d/cosmic-greeter-daemon ]
}

@test "gnome_artix_repo puts the repo above [system], once, and upgrades with it" {
  t gnome_artix_repo
  [ "$(grep -n '^\[' /etc/pacman.conf | sed -n 2p)" = "$(grep -n '^\[gnome-artix\]' /etc/pacman.conf)" ]
  (( $(grep -n '^\[gnome-artix\]' /etc/pacman.conf | cut -d: -f1) < $(grep -n '^\[system\]' /etc/pacman.conf | cut -d: -f1) ))
  grep -qx "Server = $GNOME_ARTIX_SERVER" /etc/pacman.conf
  grep -qx 'SigLevel = Required' /etc/pacman.conf
  ! grep -q TrustAll /etc/pacman.conf
  called "pacman-key --lsign-key $GNOME_ARTIX_KEY"
  [ "$(call_count 'pacman-key --add')" -eq 1 ]
  called "pacman -Syu --noconfirm"
  t gnome_artix_repo
  [ "$(grep -c '^\[gnome-artix\]' /etc/pacman.conf)" -eq 1 ]
  [ "$(grep -c '^\[system\]' /etc/pacman.conf)" -eq 1 ]
  [ "$(call_count 'pacman-key --add')" -eq 1 ]
}

@test "gnome_artix_repo leaves pacman.conf alone when the signing key can't be trusted" {
  FAKE_FAIL_KEY=1
  run gnome_artix_repo
  [ "$status" -eq 2 ]
  ! grep -q gnome-artix /etc/pacman.conf
  not_called "pacman -Syu"
}

@test "gnome_artix_repo refuses a pacman.conf with no [system] repo" {
  printf '[options]\n\n[core]\nInclude = /etc/pacman.d/mirrorlist\n' > /etc/pacman.conf
  run gnome_artix_repo
  [ "$status" -eq 2 ]
  ! grep -q gnome-artix /etc/pacman.conf
}

@test "the session bus hook stands down under GDM" {
  dbus_user_bus >/dev/null
  grep -q '^if \[ -z "\$GDMSESSION" \] && ' /etc/profile.d/dbus-user-bus.sh
}

@test "greetd_pam_keyring adds pam_gnome_keyring after the last auth/session/password lines, once" {
  mkdir -p /etc/greetd
  printf '[default_session]\ncommand = "x"\n' > /etc/greetd/config.toml
  printf '#%%PAM-1.0\nauth include system-login\naccount include system-login\nsession include system-login\n' > /etc/pam.d/greetd
  t greetd_pam_keyring
  t greetd_pam_keyring
  expected='#%PAM-1.0
auth include system-login
auth       optional     pam_gnome_keyring.so
account include system-login
session include system-login
session    optional     pam_gnome_keyring.so auto_start
password   optional     pam_gnome_keyring.so'
  [ "$(cat /etc/pam.d/greetd)" = "$expected" ]
  [ -f /etc/pam.d/greetd.bak ]
}

@test "greetd_pam_keyring uses the PAM service named in greetd's config" {
  mkdir -p /etc/greetd
  printf 'service = "tbxlogin"\n' > /etc/greetd/config.toml
  printf 'auth include system-login\n' > /etc/pam.d/tbxlogin
  t greetd_pam_keyring
  grep -q pam_gnome_keyring /etc/pam.d/tbxlogin
  rm -f /etc/pam.d/tbxlogin /etc/pam.d/tbxlogin.bak
}

@test "dbus_user_bus starts the bus in the login session; user dinit only waits for it" {
  t dbus_user_bus
  sh -n /etc/profile.d/dbus-user-bus.sh
  grep -q 'dbus-daemon --session --fork' /etc/profile.d/dbus-user-bus.sh
  [ -x /usr/local/lib/wait-session-bus ] && sh -n /usr/local/lib/wait-session-bus
  grep -q 'command = /usr/local/lib/wait-session-bus' "$HOME/.config/dinit.d/dbus"
  grep -q 'log out and back in' "$NOTES_FILE"
}

@test "dbus_user_bus leaves a graphical login's existing bus address and text logins alone" {
  t dbus_user_bus
  out=$(DBUS_SESSION_BUS_ADDRESS=unix:path=/x XDG_RUNTIME_DIR=/nonexistent XDG_SESSION_ID=1 \
    XDG_SESSION_TYPE=wayland sh -c '. /etc/profile.d/dbus-user-bus.sh; echo "$DBUS_SESSION_BUS_ADDRESS"')
  [ "$out" = unix:path=/x ]
  out=$(env -u DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR=/nonexistent XDG_SESSION_ID=1 \
    XDG_SESSION_TYPE=tty sh -c '. /etc/profile.d/dbus-user-bus.sh; echo "${DBUS_SESSION_BUS_ADDRESS:-none}"')
  [ "$out" = none ]
}

@test "keyring_name_note only speaks up for a keyring not named login" {
  mkdir -p "$HOME/.local/share/keyrings"
  t keyring_name_note
  [ ! -s "$NOTES_FILE" ]
  touch "$HOME/.local/share/keyrings/Default_Keyring.keyring"
  t keyring_name_note
  grep -q "not named 'login'" "$NOTES_FILE"
}

@test "remove_gnome honours the keep list and puts blocaled back for esettingsd" {
  FAKE_GROUP[gnome]="nautilus gnome-boxes gvfs-mtp"
  installed nautilus gnome-boxes gvfs-mtp esettingsd gnome-shell
  t remove_gnome gnome-boxes 'gvfs.*'
  have_pkg gnome-boxes && have_pkg gvfs-mtp
  ! have_pkg nautilus && ! have_pkg esettingsd && ! have_pkg gnome-shell
  have_pkg blocaled
}

@test "remove_gnome leaves leftovers alone when pacman fails" {
  installed gnome-shell
  mkdir -p "$HOME/.local/share/gnome-shell"
  FAKE_FAIL_REMOVE=1
  run remove_gnome
  [ "$status" -eq 1 ]
  [ -d "$HOME/.local/share/gnome-shell" ]
}

@test "remove_kde removes KDE and its config, keeping the GPU tools" {
  FAKE_GROUP[plasma]="plasma-desktop"
  installed plasma-desktop sddm mesa-utils
  echo x > "$HOME/.config/kdeglobals"
  echo x > "$HOME/.config/keepme"
  t remove_kde pre-test
  called "pacman -D --asexplicit mesa-utils"
  called "pacman -Rnsc --noconfirm"
  ! have_pkg plasma-desktop
  [ ! -e "$HOME/.config/kdeglobals" ] && [ -e "$HOME/.config/keepme" ]
  have_pkg transmission-gtk
}

@test "remove_kde keeps the config when pacman fails" {
  installed sddm
  echo x > "$HOME/.config/kdeglobals"
  FAKE_FAIL_REMOVE=1
  run remove_kde pre-test
  [ "$status" -eq 1 ]
  [ -e "$HOME/.config/kdeglobals" ]
}

@test "remove_kde on a machine with no KDE leaves config alone" {
  echo x > "$HOME/.config/kdeglobals"
  t remove_kde pre-test
  [ -e "$HOME/.config/kdeglobals" ]
  not_called "pacman -Rnsc"
}

@test "ensure_paru skips the build when paru is there" {
  ensure_paru
  not_called "git clone"
}

@test "ensure_paru builds paru from the AUR when it's missing" {
  unset -f paru
  PATH=/usr/bin:/bin ensure_paru || true
  called "git clone https://aur.archlinux.org/paru.git"
}

@test "note goes to the summary and the screen" {
  run note "hello there"
  [ "$output" = "NOTE: hello there" ]
  grep -q "hello there" "$NOTES_FILE"
}

@test "mime_default keeps the default the desktop being set up ships" {
  touch /usr/share/applications/app.desktop /usr/share/applications/shipped.desktop
  printf '[Default Applications]\ntext/plain=nothere.desktop;shipped.desktop\n' > /usr/share/applications/tbxtest-mimeapps.list
  MIME_DESKTOP=tbxtest t mime_default app.desktop text/plain text/x-log
  rm -f /usr/share/applications/tbxtest-mimeapps.list
  not_called "xdg-mime default app.desktop text/plain"
  called "xdg-mime default app.desktop text/x-log"
}

@test "mime_fresh: a switch drops other desktops' and removed apps, keeps the rest" {
  touch /usr/share/applications/{org.gnome.Evince,mine}.desktop
  printf '%s\n' '[Default Applications]' 'application/pdf=org.gnome.Evince.desktop' \
    'application/gzip=gone.desktop' 'text/html=mine.desktop' \
    '[Added Associations]' 'text/plain=org.kde.kate.desktop;mine.desktop;' > "$HOME/.config/mimeapps.list"
  t mime_fresh plasma
  ! grep -qE 'Evince|gone|kate' "$HOME/.config/mimeapps.list"
  grep -qx 'text/html=mine.desktop' "$HOME/.config/mimeapps.list"
  grep -qx 'text/plain=mine.desktop;' "$HOME/.config/mimeapps.list"
  grep -q Evince "$HOME/.config/mimeapps.list.before-plasma"
}

@test "mime_fresh leaves your picks alone on a later run for the same desktop" {
  touch /usr/share/applications/org.gnome.Evince.desktop
  t mime_fresh plasma
  printf '[Default Applications]\napplication/pdf=org.gnome.Evince.desktop\n' > "$HOME/.config/mimeapps.list"
  t mime_fresh plasma
  grep -q Evince "$HOME/.config/mimeapps.list"
  t mime_fresh gnome
  ! grep -q Evince "$HOME/.config/mimeapps.list"
}

@test "backup_config works for an account that has no ~/.config yet" {
  rm -rf "$HOME/.config"
  t backup_config pre-test
  [ -d "$HOME/.config.pre-test" ]
}

@test "pkg_install tries once more when a cached package failed its checksum" {
  real_pacman=$(declare -f pacman)
  eval "${real_pacman/pacman ()/pacman_fake ()}"
  CORRUPT=1
  pacman() {
    if [[ $1 == -S ]] && (( CORRUPT )); then
      log_call "pacman $*"; CORRUPT=0
      echo ":: File /var/cache/pacman/pkg/x-1-1-x86_64.pkg.tar.zst is corrupted (invalid or corrupted package (checksum))." >&2
      return 1
    fi
    pacman_fake "$@"
  }
  t pkg_install foo
  [ "$(grep -c 'pacman -S --needed --noconfirm foo' "$STUB_LOG")" = 2 ]
  have_pkg foo
}

@test "pkg_install updates the system and tries again when the mirrors dropped a file" {
  real_pacman=$(declare -f pacman)
  eval "${real_pacman/pacman ()/pacman_fake ()}"
  STALE=1
  pacman() {
    if [[ $1 == -S ]] && (( STALE )); then
      log_call "pacman $*"
      echo "error: failed retrieving file 'foo-1-1-x86_64.pkg.tar.zst' from m.example : The requested URL returned error: 404" >&2
      echo "warning: failed to retrieve some files" >&2
      return 1
    fi
    [[ $1 == -Syu ]] && STALE=0
    pacman_fake "$@"
  }
  t pkg_install foo
  [ "$(grep -c 'pacman -Syu --noconfirm' "$STUB_LOG")" = 1 ]
  [ "$(grep -c 'pacman -S --needed --noconfirm foo' "$STUB_LOG")" = 2 ]
  have_pkg foo
}

@test "pkg_install doesn't retry an ordinary failure" {
  FAKE_FAIL_INSTALL=1
  run pkg_install foo
  [ "$status" -ne 0 ]
  [ "$(grep -c 'pacman -S --needed --noconfirm foo' "$STUB_LOG")" = 1 ]
}
