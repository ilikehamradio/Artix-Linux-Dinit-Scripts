#!/usr/bin/env bats
# COSMIC, Plasma and GNOME tasks

load helpers

setup() { common_setup; }

# Files the desktop packages would have installed
fake_greetd() {
  installed greetd greetd-dinit
  mkdir -p /etc/greetd
  touch /etc/dinit.d/greetd
  printf '[terminal]\nvt = 1\n\n[default_session]\ncommand = "agreety --cmd /bin/sh"\nuser = "greeter"\n' > /etc/greetd/config.toml
}

# --- COSMIC ------------------------------------------------------------------
@test "cosmic_desktop installs the cosmic group without cosmic-store, and backs up config" {
  FAKE_GROUP[cosmic]="cosmic-comp cosmic-store cosmic-files"
  echo x > "$HOME/.config/kdeglobals"
  t task_cosmic_desktop
  have_pkg cosmic-comp cosmic-files cosmic-session gnome-keyring
  ! have_pkg cosmic-store
  [ -f "$HOME/.config.pre-cosmic/kdeglobals" ]
}

@test "cosmic_greeter is fatal when greetd-dinit didn't install" {
  installed sddm-dinit
  run task_cosmic_greeter
  [ "$status" -eq 2 ]
  called "pacman -Rdd --noconfirm sddm-dinit"
  [ ! -L /etc/dinit.d/boot.d/greetd ]
}

@test "cosmic_greeter swaps the login screen to greetd + cosmic-greeter" {
  fake_greetd
  printf '[terminal]\nvt = 1\n[default_session]\ncommand = "cosmic-greeter-start"\nuser = "cosmic-greeter"\n' \
    > /etc/greetd/cosmic-greeter.toml
  ln -s ../sddm /etc/dinit.d/boot.d/sddm
  t task_cosmic_greeter
  grep -q cosmic-greeter-start /etc/greetd/config.toml
  grep -qx 'vt = 7' /etc/greetd/config.toml
  [ -f /etc/greetd/config.toml.bak ]
  grep -q 'before = greetd' /etc/dinit.d/cosmic-greeter-daemon
  sh -n /etc/profile.d/cosmic-session-log.sh
  [ -L /etc/dinit.d/boot.d/greetd ] && [ -L /etc/dinit.d/boot.d/cosmic-greeter-daemon ]
  [ ! -L /etc/dinit.d/boot.d/sddm ]
  not_called "dinitctl enable greetd"
}

@test "cosmic_polkit links the polkit helper where cosmic-osd looks" {
  t task_cosmic_polkit
  [ "$(readlink /usr/libexec/polkit-agent-helper-1)" = /usr/lib/polkit-1/polkit-agent-helper-1 ]
}

@test "cosmic_keyring sets up PAM and the session bus" {
  fake_greetd
  printf 'service = "login"\n' >> /etc/greetd/config.toml
  cp /etc/pam.d/login /etc/pam.d/login.orig
  t task_cosmic_keyring
  grep -q 'auth       optional     pam_gnome_keyring.so' /etc/pam.d/login
  [ -f /etc/profile.d/dbus-user-bus.sh ]
  have_pkg seahorse
  mv /etc/pam.d/login.orig /etc/pam.d/login; rm -f /etc/pam.d/login.bak
}

@test "cosmic_flatpak_remote adds the COSMIC remote for the user" {
  t task_cosmic_flatpak_remote
  called "flatpak remote-add --if-not-exists --user cosmic https://apt.pop-os.org/cosmic/cosmic.flatpakrepo"
}

@test "cosmic_launcher: a user copy of the web plugin without the brave keyword" {
  mkdir -p /usr/lib/pop-launcher/plugins/web
  printf '(rules: [\n  (matches: ["bs", "brave"], queries: []),\n  (matches: ["ddg", "duckduckgo"], queries: []),\n])\n' \
    > /usr/lib/pop-launcher/plugins/web/config.ron
  t task_cosmic_launcher
  local ron=$HOME/.local/share/pop-launcher/plugins/web/plugin.ron
  grep -qF 'regex: "^(bs|ddg|duckduckgo)( |$)"' "$ron"
  [ -L "$HOME/.local/share/pop-launcher/plugins/web/web" ]
}

@test "cosmic_launcher does nothing without pop-launcher" {
  t task_cosmic_launcher
  [ ! -e "$HOME/.local/share/pop-launcher" ]
}

@test "cosmic_snappea puts back the portals.conf the GNOME setup moved aside, and is skipped once installed" {
  stub_cmd snappea
  mkdir -p "$HOME/.config/xdg-desktop-portal"
  echo "default=cosmic" > "$HOME/.config/xdg-desktop-portal/portals.conf.cosmic"
  t task_cosmic_snappea
  [ -f "$HOME/.config/xdg-desktop-portal/portals.conf" ]
  not_called "git clone"
}

@test "cosmic_networkplus clears stale VPN prompt fields, and skips cleanly with no release reachable" {
  mkdir -p /etc/NetworkManager/system-connections
  printf '[vpn]\nx-vpn-message:foo=1\npassword-flags=0\n' > /etc/NetworkManager/system-connections/w.nmconnection
  run task_cosmic_networkplus
  [ "$(cat /etc/NetworkManager/system-connections/w.nmconnection)" = $'[vpn]\npassword-flags=0' ]
  called "nmcli connection reload"
  [ "$status" -eq 0 ]
  [[ $output == *"Network+ has no package released yet"* ]]
  rm -rf /etc/NetworkManager/system-connections
}

@test "cosmic_greeter_fix is skipped without cosmic-greeter or once patched" {
  run task_cosmic_greeter_fix
  [ "$status" -eq 0 ] && [[ $output == *"not installed"* ]]
  installed cosmic-greeter
  pacman() { log_call "pacman $*"; [[ $1 == -Qi ]] && echo "Validated By    : None"; [[ $1 == -Q ]]; }
  t task_cosmic_greeter_fix
  not_called "git clone"
}

@test "cosmic_greeter_fix's patch is a well-formed diff" {
  local body
  body=$(declare -f task_cosmic_greeter_fix)
  [[ $body == *"src/common.rs"* && $body == *"fallback_submit"* && $body == *"src/locker.rs"* ]]
}

@test "cosmic_dock pins the default browser in place of Firefox" {
  mkdir -p /usr/share/cosmic/com.system76.CosmicAppList/v1
  printf '[\n    "com.system76.CosmicFiles",\n    "firefox",\n]\n' > /usr/share/cosmic/com.system76.CosmicAppList/v1/favorites
  FAKE_BROWSER=brave-origin.desktop
  touch /usr/share/applications/brave-origin.desktop
  t task_cosmic_dock
  grep -q '"brave-origin"' "$HOME/.config/cosmic/com.system76.CosmicAppList/v1/favorites"
  ! grep -q firefox "$HOME/.config/cosmic/com.system76.CosmicAppList/v1/favorites"
  rm -f /usr/share/applications/brave-origin.desktop
}

@test "cosmic_dock sets Brave as the default browser when there is none" {
  touch /usr/share/applications/brave-origin.desktop
  t task_cosmic_dock
  called "xdg-settings set default-web-browser brave-origin.desktop"
}

@test "cosmic_remove_others waits until you're out of Plasma" {
  XDG_CURRENT_DESKTOP=KDE
  installed plasma-desktop
  run t task_cosmic_remove_others
  [ "$status" -eq 3 ]
  [[ $output == *"KDE and GNOME are removed from inside COSMIC"* ]]
  have_pkg plasma-desktop
}

@test "cosmic_remove_others removes KDE and GNOME but keeps what COSMIC uses" {
  FAKE_GROUP[plasma]="plasma-desktop"
  FAKE_GROUP[gnome]="nautilus evince gvfs-mtp gnome-keyring"
  installed plasma-desktop sddm nautilus evince gvfs-mtp gnome-keyring gnome-shell
  t task_cosmic_remove_others
  ! have_pkg plasma-desktop && ! have_pkg nautilus && ! have_pkg gnome-shell
  have_pkg evince gvfs-mtp gnome-keyring
  called "pacman -D --asexplicit gvfs-mtp"
}

@test "cosmic_remove_others reports a failed removal" {
  installed sddm
  FAKE_FAIL_REMOVE=1
  run task_cosmic_remove_others
  [ "$status" -eq 1 ]
  [[ $output == *"KDE package removal failed"* ]]
}

@test "cosmic_defaults sets COSMIC and shared apps" {
  local d
  for d in com.system76.CosmicViewer com.system76.CosmicFiles com.system76.CosmicEdit org.gnome.Evince vlc \
           libreoffice-writer brave-origin; do
    touch "/usr/share/applications/$d.desktop"
  done
  t task_cosmic_defaults
  called "xdg-mime default com.system76.CosmicViewer.desktop image/png"
  called "xdg-mime default com.system76.CosmicFiles.desktop inode/directory"
  called "xdg-mime default org.gnome.Evince.desktop application/pdf"
  called "xdg-mime default com.system76.CosmicEdit.desktop text/plain"
  called "xdg-mime default vlc.desktop video/mp4"
  called "xdg-mime default brave-origin.desktop x-scheme-handler/https"
}

# --- Plasma ------------------------------------------------------------------
@test "plasma_sddm takes over from greetd" {
  installed greetd-dinit
  ln -s ../greetd /etc/dinit.d/boot.d/greetd
  ln -s ../cosmic-greeter-daemon /etc/dinit.d/boot.d/cosmic-greeter-daemon
  touch /etc/dinit.d/sddm
  t task_plasma_sddm
  called "pacman -Rdd --noconfirm greetd-dinit"
  [ ! -L /etc/dinit.d/boot.d/greetd ] && [ ! -L /etc/dinit.d/boot.d/cosmic-greeter-daemon ]
  have_pkg sddm sddm-dinit
  [ -L /etc/dinit.d/boot.d/sddm ]
  not_called "dinitctl enable sddm"
  not_called "dinitctl start sddm"
}

@test "plasma_sddm is fatal when sddm-dinit didn't install" {
  run task_plasma_sddm
  [ "$status" -eq 2 ]
}

@test "plasma_desktop and plasma_apps, without Discover" {
  FAKE_GROUP[plasma]="plasma-desktop kwin discover"
  installed discover
  t task_plasma_desktop; t task_plasma_apps
  called "pacman -Rns --noconfirm discover"
  ! have_pkg discover
  ! grep "pacman -S --needed" "$STUB_LOG" | grep -qw discover
  have_pkg plasma-desktop kwin dolphin kwallet-pam xdg-desktop-portal-kde partitionmanager powerdevil kio-gdrive
}

@test "plasma_pim installs Akonadi, the notifiers and the apps, and says to sign in once" {
  t task_plasma_pim
  have_pkg akonadi kdepim-runtime akonadi-calendar kmail merkuro kdepim-addons
  [ "$(grep -c "Google sign-in" "$NOTES_FILE")" -eq 1 ]
  t task_plasma_pim
  [ "$(grep -c "Google sign-in" "$NOTES_FILE")" -eq 1 ]
}

@test "plasma_session_bus shares one session bus between Plasma and user dinit" {
  t task_plasma_session_bus
  [ -f /etc/profile.d/dbus-user-bus.sh ] && [ -x /usr/local/lib/wait-session-bus ]
  grep -q 'command = /usr/local/lib/wait-session-bus' "$HOME/.config/dinit.d/dbus"
}

@test "plasma_cosmic_leftovers clears COSMIC's files, keeping other PAM lines" {
  mkdir -p /etc/profile.d "$HOME/.config/cosmic" "$HOME/.config/xdg-desktop-portal" "$HOME/.config/gtk-4.0"
  touch /etc/dinit.d/cosmic-greeter-daemon /etc/profile.d/cosmic-session-log.sh
  dbus_user_bus >/dev/null
  ln -s /usr/lib/polkit-1/polkit-agent-helper-1 /usr/libexec/polkit-agent-helper-1 2>/dev/null \
    || { mkdir -p /usr/libexec; ln -s /usr/lib/polkit-1/polkit-agent-helper-1 /usr/libexec/polkit-agent-helper-1; }
  printf 'auth include system-login\nauth       optional     pam_gnome_keyring.so\n' > /etc/pam.d/greetd
  echo "default=cosmic" > "$HOME/.config/xdg-desktop-portal/portals.conf"
  echo "/* GENERATED BY COSMIC */" > "$HOME/.config/gtk-4.0/gtk.css"
  printf '[Default Applications]\ntext/plain=com.system76.CosmicEdit.desktop;\nimage/png=org.kde.gwenview.desktop;\n' \
    > "$HOME/.config/mimeapps.list"
  t task_plasma_cosmic_leftovers
  [ ! -e /etc/dinit.d/cosmic-greeter-daemon ]
  # The shared session bus stays: Plasma and PipeWire use it too
  [ -f /etc/profile.d/dbus-user-bus.sh ] && [ -x /usr/local/lib/wait-session-bus ] && [ -f "$HOME/.config/dinit.d/dbus" ]
  [ ! -L /usr/libexec/polkit-agent-helper-1 ]
  [ "$(cat /etc/pam.d/greetd)" = "auth include system-login" ]
  [ ! -e "$HOME/.config/cosmic" ] && [ ! -e "$HOME/.config/xdg-desktop-portal" ] && [ ! -e "$HOME/.config/gtk-4.0/gtk.css" ]
  [ "$(cat "$HOME/.config/mimeapps.list")" = $'[Default Applications]\nimage/png=org.kde.gwenview.desktop;' ]
}

@test "plasma_cosmic_leftovers is a no-op on a clean machine" {
  run task_plasma_cosmic_leftovers
  [ "$status" -eq 0 ]
}

@test "plasma_remove_gnome waits until you're out of GNOME" {
  XDG_CURRENT_DESKTOP=GNOME
  installed gnome-shell
  run t task_plasma_remove_gnome
  [ "$status" -eq 3 ]
  have_pkg gnome-shell
}

@test "plasma_remove_gnome keeps GNOME Boxes" {
  FAKE_GROUP[gnome-extra]="gnome-boxes gnome-weather"
  installed gnome-boxes gnome-weather gnome-shell greetd-tuigreet greetd-regreet
  t task_plasma_remove_gnome
  have_pkg gnome-boxes
  ! have_pkg gnome-weather && ! have_pkg greetd-tuigreet && ! have_pkg greetd-regreet
}

@test "plasma_remove_cosmic waits until you're out of COSMIC or GNOME" {
  installed cosmic-session
  XDG_CURRENT_DESKTOP=COSMIC run t task_plasma_remove_cosmic
  [ "$status" -eq 3 ]
  XDG_CURRENT_DESKTOP=GNOME run t task_plasma_remove_cosmic
  [ "$status" -eq 3 ]
  have_pkg cosmic-session
}

@test "plasma_remove_cosmic removes COSMIC, greetd and gnome-keyring" {
  FAKE_GROUP[cosmic]="cosmic-comp"
  installed cosmic-comp cosmic-session greetd greetd-dinit gnome-keyring seahorse
  mkdir -p /etc/greetd /usr/share/cosmic/com.system76.CosmicComp/v1 /var/log/dinit
  touch /usr/share/cosmic/com.system76.CosmicComp/v1/keyboard_config /var/log/dinit/greetd.log
  t task_plasma_remove_cosmic
  ! have_pkg cosmic-comp && ! have_pkg greetd && ! have_pkg gnome-keyring
  [ ! -e /etc/greetd ] && [ ! -e /usr/share/cosmic ] && [ ! -e /var/log/dinit/greetd.log ]
  called "userdel greeter"
}

@test "plasma_remove_cosmic falls back to one package at a time" {
  installed cosmic-session greetd
  local n=0
  pacman() {
    log_call "pacman $*"
    case $1 in
      -Q) [[ -n ${FAKE_PKGS[$2]:-} ]] ;;
      -Qqg) return 0 ;;
      -Rns) [[ $# -gt 3 ]] && return 1; unset "FAKE_PKGS[$3]" ;;
      *) return 1 ;;
    esac
  }
  t task_plasma_remove_cosmic
  called "pacman -Rns --noconfirm cosmic-session"
  called "pacman -Rns --noconfirm greetd"
}

@test "plasma_restore_config restores only missing KDE files" {
  mkdir -p "$HOME/.config.pre-cosmic"
  echo old > "$HOME/.config.pre-cosmic/kdeglobals"
  echo old > "$HOME/.config.pre-cosmic/kwinrc"
  echo old > "$HOME/.config.pre-cosmic/not-kde"
  echo new > "$HOME/.config/kwinrc"
  t task_plasma_restore_config
  [ "$(cat "$HOME/.config/kdeglobals")" = old ] && [ "$(cat "$HOME/.config/kwinrc")" = new ]
  [ ! -e "$HOME/.config/not-kde" ]
}

@test "plasma_kwin centers windows and drops old tiling once" {
  printf '[Tiling][abc]\npadding=4\n[Windows]\nFoo=1\n' > "$HOME/.config/kwinrc"
  t task_plasma_kwin
  called "kwriteconfig6 --file kwinrc --group Windows --key Placement Centered"
  [ "$(cat "$HOME/.config/kwinrc")" = $'[Windows]\nFoo=1' ]
  : > "$STUB_LOG"
  FAKE_KREAD=Centered
  t task_plasma_kwin
  not_called "kwriteconfig6"
}

@test "plasma_print_key: launcher file, and Print moved through the running Plasma" {
  kglobalaccel_print() { log_call "kglobalaccel_print $*"; }
  t task_plasma_print_key
  f="$HOME/.local/share/applications/net.local.spectacle-region-clipboard.desktop"
  grep -qx 'Exec=/usr/bin/spectacle -b -c -r' "$f"
  grep -qx 'StartupNotify=false' "$f"
  called "kglobalaccel_print net.local.spectacle-region-clipboard.desktop"
  not_called "kwriteconfig6 --file kglobalshortcutsrc"
}

@test "plasma_print_key writes the shortcuts for the next login without Plasma running" {
  qdbus6() { log_call "qdbus6 $*"; return 1; }
  kglobalaccel_print() { log_call "kglobalaccel_print $*"; }
  t task_plasma_print_key
  called "kwriteconfig6 --file kglobalshortcutsrc --group services --group net.local.spectacle-region-clipboard.desktop --key _launch Print"
  called "kwriteconfig6 --file kglobalshortcutsrc --group services --group org.kde.spectacle.desktop --key _launch Meta+Shift+S"
  not_called "kglobalaccel_print"
}

@test "plasma_previews uses kwriteconfig6" {
  t task_plasma_previews
  called "kwriteconfig6 --file kdeglobals --group PreviewSettings --key SkipRemovableDevices true"
}

@test "plasma_previews edits kdeglobals by hand without kwriteconfig6" {
  unset -f kwriteconfig6
  PATH=/usr/bin:/bin
  printf '[PreviewSettings]\nTooltips=true\n' > "$HOME/.config/kdeglobals"
  t task_plasma_previews
  grep -qx 'SkipRemovableDevices=true' "$HOME/.config/kdeglobals"
  [ "$(grep -c '^Tooltips=' "$HOME/.config/kdeglobals")" -eq 1 ]
  grep -qx 'Tooltips=false' "$HOME/.config/kdeglobals"
}

@test "plasma_dolphin: Delete and Shred menu items" {
  t task_plasma_dolphin
  called "kwriteconfig6 --file kdeglobals --group KDE --key ShowDeleteCommand true"
  grep -q 'shred -u -z -n 3' "$HOME/.local/share/kio/servicemenus/shred-secure.desktop"
  have_pkg kdialog
}

@test "plasma_lockscreen_pam replaces only the lock screen's PAM stack" {
  t task_plasma_lockscreen_pam
  head -1 /etc/pam.d/kde | grep -q '#%PAM-1.0'
  ! grep -q faillock /etc/pam.d/kde
}

@test "plasma_defaults sets KDE apps" {
  touch /usr/share/applications/org.kde.{dolphin,gwenview,okular,ark,kate}.desktop
  t task_plasma_defaults
  called "xdg-mime default org.kde.dolphin.desktop inode/directory"
  called "xdg-mime default org.kde.kate.desktop text/plain"
  called "xdg-mime default org.kde.okular.desktop application/pdf"
}

@test "plasma_defaults: a switch takes PDFs from Evince (still installed), keeps your own app" {
  touch /usr/share/applications/org.kde.{okular,kate}.desktop /usr/share/applications/{org.gnome.Evince,mine}.desktop
  printf '[Default Applications]\napplication/pdf=org.gnome.Evince.desktop\ntext/plain=mine.desktop\n' > "$HOME/.config/mimeapps.list"
  t task_plasma_defaults
  called "xdg-mime default org.kde.okular.desktop application/pdf"
  not_called "xdg-mime default org.kde.kate.desktop text/plain"
  grep -q GTK_USE_PORTAL=1 "$HOME/.config/plasma-workspace/env/gtk-portal.sh"
}

@test "plasma_defaults: browser set for KDE, panel pins it, Firefox and Discover launchers go" {
  touch /usr/share/applications/brave-origin.desktop /usr/share/applications/a.desktop
  mkdir -p "$HOME/.local/share/applications"
  touch "$HOME/.local/share/applications/firefox.desktop"
  printf '[Default Applications]\ntext/html=firefox.desktop\nimage/png=a.desktop;firefox.desktop;\n' > "$HOME/.config/mimeapps.list"
  printf '[Containments][2][Applets][5][Configuration][General]\nlaunchers=applications:systemsettings.desktop,applications:org.kde.discover.desktop,preferred://filemanager,preferred://browser,applications:firefox.desktop\n' \
    > "$HOME/.config/plasma-org.kde.plasma.desktop-appletsrc"
  t task_plasma_defaults
  called "xdg-settings set default-web-browser brave-origin.desktop"
  called "kwriteconfig6 --file kdeglobals --group General --key BrowserApplication brave-origin.desktop"
  grep -qx 'launchers=applications:systemsettings.desktop,preferred://filemanager,applications:brave-origin.desktop' \
    "$HOME/.config/plasma-org.kde.plasma.desktop-appletsrc"
  [ ! -e "$HOME/.local/share/applications/firefox.desktop" ]
  ! grep -q firefox "$HOME/.config/mimeapps.list"
  grep -qx 'image/png=a.desktop;' "$HOME/.config/mimeapps.list"
  rm -f /usr/share/applications/brave-origin.desktop
}

@test "plasma_defaults drops the empty browser launcher when there's no browser" {
  printf '[General]\nlaunchers=preferred://filemanager,preferred://browser\n' > "$HOME/.config/plasma-org.kde.plasma.desktop-appletsrc"
  t task_plasma_defaults
  grep -qx 'launchers=preferred://filemanager' "$HOME/.config/plasma-org.kde.plasma.desktop-appletsrc"
}

# --- GNOME -------------------------------------------------------------------
@test "gnome_desktop adds the repo, leaves GDM to the login screen task, and is fatal if the session didn't install" {
  FAKE_GROUP[gnome]="gnome-shell nautilus gdm gnome-remote-desktop gnome-software epiphany gnome-tour"
  installed gdm gdm-dinit
  run task_gnome_desktop
  [ "$status" -eq 2 ]
  grep -q '^\[gnome-artix\]' /etc/pacman.conf
  ! grep -q "pacman -Rdd" "$STUB_LOG"
  grep "pacman -S --needed" "$STUB_LOG" | grep -q gnome-session-sysvinit
  ! grep "pacman -S --needed" "$STUB_LOG" | grep -qE ' (gdm|gnome-software|epiphany|gnome-tour)( |$)'
  grep "pacman -S --needed" "$STUB_LOG" | grep -q ' gnome-remote-desktop'
}

@test "gnome_desktop names geocode-glib so pacman doesn't pick the stale geocode-glib-2" {
  FAKE_GROUP[gnome]="gnome-maps"
  t task_gnome_desktop || true
  grep "pacman -S --needed" "$STUB_LOG" | grep -q ' geocode-glib '
}

@test "gnome_desktop backs up config once the session is there" {
  mkdir -p /usr/lib /usr/bin
  install -m 755 /dev/null /usr/lib/gnome-session-init-worker
  install -m 755 /dev/null /usr/bin/gnome-shell
  t task_gnome_desktop
  [ -d "$HOME/.config.pre-gnome" ]
}

@test "gnome_esettingsd replaces blocaled" {
  installed blocaled
  t task_gnome_esettingsd
  called "pacman -Rdd --noconfirm blocaled"
  have_pkg esettingsd
}

@test "gnome_esettingsd falls back to blocaled if esettingsd won't install" {
  installed blocaled
  pkg_install() { log_call "pkg_install $*"; [[ $1 != esettingsd ]]; }
  t task_gnome_esettingsd
  called "pkg_install blocaled"
}

@test "gnome_greeter is fatal without regreet" {
  fake_greetd
  stub_cmd sway
  run task_gnome_greeter
  [ "$status" -eq 2 ]
}

@test "gnome_greeter_greetd sets up regreet in sway on VT 7 without a PAM service line" {
  fake_greetd
  stub_cmd regreet
  stub_cmd sway
  installed sddm-dinit gdm-dinit
  ln -s ../sddm /etc/dinit.d/boot.d/sddm
  ln -s ../gdm /etc/dinit.d/boot.d/gdm
  t task_gnome_greeter_greetd
  called "pacman -Rdd --noconfirm sddm-dinit"
  called "pacman -Rdd --noconfirm gdm-dinit"
  grep -qx 'vt = 7' /etc/greetd/config.toml
  grep -qx 'command = "sway --config /etc/greetd/sway-config"' /etc/greetd/config.toml
  grep -qx 'exec "regreet; swaymsg exit"' /etc/greetd/sway-config
  ! grep -q '^service' /etc/greetd/config.toml
  [ -f /etc/greetd/config.toml.bak ]
  [ "$(stat -c '%U %a' /var/lib/regreet)" = "greeter 755" ]
  [ "$(stat -c '%U %a' /var/log/regreet)" = "greeter 755" ]
  [ -L /etc/dinit.d/boot.d/greetd ] && [ ! -L /etc/dinit.d/boot.d/sddm ] && [ ! -L /etc/dinit.d/boot.d/gdm ]
}

@test "gnome_greeter_greetd replaces an old tuigreet config, and leaves its own alone" {
  fake_greetd
  stub_cmd regreet
  stub_cmd sway
  printf '[default_session]\ncommand = "tuigreet --time"\n' > /etc/greetd/config.toml
  t task_gnome_greeter_greetd
  grep -q 'sway --config /etc/greetd/sway-config' /etc/greetd/config.toml
  grep -q tuigreet /etc/greetd/config.toml.bak
  printf '\n# mine\n' | tee -a /etc/greetd/config.toml >/dev/null
  t task_gnome_greeter_greetd
  grep -qx '# mine' /etc/greetd/config.toml
}

@test "gnome_keyring: PAM greetd service and session bus" {
  fake_greetd
  printf 'auth include system-login\nsession include system-login\n' > /etc/pam.d/greetd
  t task_gnome_keyring
  grep -q 'pam_gnome_keyring.so auto_start' /etc/pam.d/greetd
  [ -f /etc/profile.d/dbus-user-bus.sh ]
}

@test "gnome_portals moves COSMIC's portals.conf aside, and leaves others" {
  mkdir -p "$HOME/.config/xdg-desktop-portal"
  echo "default=cosmic;gtk" > "$HOME/.config/xdg-desktop-portal/portals.conf"
  t task_gnome_portals
  [ -f "$HOME/.config/xdg-desktop-portal/portals.conf.cosmic" ] && [ ! -f "$HOME/.config/xdg-desktop-portal/portals.conf" ]
  echo "default=gnome" > "$HOME/.config/xdg-desktop-portal/portals.conf"
  t task_gnome_portals
  [ -f "$HOME/.config/xdg-desktop-portal/portals.conf" ]
}

@test "gnome_settings: only defaults are changed, and only with a session bus" {
  run t task_gnome_settings
  [ "$status" -eq 3 ]
  not_called "gsettings"
  DBUS_SESSION_BUS_ADDRESS=unix:path=/tmp/bus
  t task_gnome_settings
  called "gsettings set org.gnome.mutter center-new-windows true"
  called "gsettings set org.gnome.nautilus.preferences show-delete-permanently true"
  : > "$STUB_LOG"
  FAKE_DCONF=false
  t task_gnome_settings
  not_called "gsettings set"
}

@test "gnome_shred: a Files script that asks first" {
  t task_gnome_shred
  local s="$HOME/.local/share/nautilus/scripts/Shred (secure delete)"
  [ -x "$s" ] && sh -n "$s"
  grep -q 'zenity --question' "$s"
}

@test "gnome_dash waits for a desktop session" {
  FAKE_BROWSER=brave-origin.desktop
  touch /usr/share/applications/brave-origin.desktop
  run t task_gnome_dash
  [ "$status" -eq 3 ]
  not_called "gsettings"
  rm -f /usr/share/applications/brave-origin.desktop
}

@test "gnome_dash swaps Epiphany for the browser and drops Software" {
  DBUS_SESSION_BUS_ADDRESS=unix:path=/tmp/bus
  FAKE_BROWSER=brave-origin.desktop
  touch /usr/share/applications/brave-origin.desktop
  FAKE_GSETTINGS_GET="['org.gnome.Epiphany.desktop', 'org.gnome.Nautilus.desktop', 'org.gnome.Software.desktop']"
  t task_gnome_dash
  called "gsettings set org.gnome.shell favorite-apps ['brave-origin.desktop', 'org.gnome.Nautilus.desktop']"
  rm -f /usr/share/applications/brave-origin.desktop
}

@test "gnome_remove_others waits until you're out of KDE or COSMIC" {
  installed plasma-desktop
  XDG_CURRENT_DESKTOP=COSMIC run t task_gnome_remove_others
  [ "$status" -eq 3 ]
  have_pkg plasma-desktop
}

@test "gnome_remove_others removes KDE and COSMIC and their leftovers" {
  FAKE_GROUP[cosmic]="cosmic-comp cosmic-files"
  installed cosmic-comp cosmic-files cosmic-greeter sddm
  mkdir -p "$HOME/.config/cosmic" /etc/profile.d
  touch /etc/dinit.d/cosmic-greeter-daemon /etc/profile.d/cosmic-session-log.sh
  t task_gnome_remove_others
  ! have_pkg cosmic-comp && ! have_pkg sddm
  [ ! -e "$HOME/.config/cosmic" ] && [ ! -e /etc/dinit.d/cosmic-greeter-daemon ]
}

@test "gnome_remove_others removes SnapPea, even when COSMIC went on an earlier run" {
  mkdir -p /usr/bin "$HOME/.local/src/snappea"
  install -m 755 /dev/null /usr/bin/snappea
  touch /usr/share/applications/io.github.hojjatabdollahi.snappea.desktop
  t task_gnome_remove_others
  [ ! -e /usr/bin/snappea ] && [ ! -e /usr/share/applications/io.github.hojjatabdollahi.snappea.desktop ]
  [ ! -e "$HOME/.local/src" ]
}

@test "plasma_cosmic_leftovers removes SnapPea" {
  mkdir -p /usr/bin
  install -m 755 /dev/null /usr/bin/snappea
  t task_plasma_cosmic_leftovers
  [ ! -e /usr/bin/snappea ]
}

@test "gnome_remove_others removes apps from COSMIC's Flatpak remote" {
  FAKE_FLATPAK_REMOTES=cosmic
  t task_gnome_remove_others
  called "flatpak remote-delete --user --force cosmic"
}

@test "gnome_defaults sets GNOME apps" {
  touch /usr/share/applications/org.gnome.{Loupe,Papers,TextEditor,Nautilus}.desktop
  t task_gnome_defaults
  called "xdg-mime default org.gnome.Loupe.desktop image/png"
  called "xdg-mime default org.gnome.Papers.desktop application/pdf"
  called "xdg-mime default org.gnome.Nautilus.desktop inode/directory"
}

# --- Appearance ----------------------------------------------------------------
# A home full of theme leftovers from KDE, COSMIC and LXAppearance
leftover_look() {
  mkdir -p "$HOME/.config/gtk-3.0" "$HOME/.config/gtk-4.0/cosmic" "$HOME/.icons/default"
  echo "file:///home/tester/Documents" > "$HOME/.config/gtk-3.0/bookmarks"
  printf '[Settings]\ngtk-theme-name=Artix-dark\ngtk-cursor-theme-name=breeze_cursors\n' > "$HOME/.config/gtk-3.0/settings.ini"
  cp "$HOME/.config/gtk-3.0/settings.ini" "$HOME/.config/gtk-4.0/settings.ini"
  echo "/* GENERATED BY COSMIC */" > "$HOME/.config/gtk-4.0/cosmic/dark.css"
  ln -s "$HOME/.config/gtk-4.0/cosmic/dark.css" "$HOME/.config/gtk-4.0/gtk.css"
  ln -s "$HOME/.config/gtk-4.0/cosmic/dark.css" "$HOME/.config/gtk-3.0/gtk.css"
  echo "x" > "$HOME/.config/gtk-4.0/libadwaita.css"
  printf '[Icon Theme]\nInherits=Premium\n' > "$HOME/.icons/default/index.theme"
  echo 'gtk-theme-name="Breeze"' > "$HOME/.gtkrc-2.0"
  mkdir -p "$HOME/.config/fontconfig"
  echo '<!-- created by lxqt-config-appearance -->' > "$HOME/.config/fontconfig/fonts.conf"
  echo "QT_QPA_PLATFORMTHEME=gtk4" >> /etc/environment
}

look_is_clean() {
  [ ! -e "$HOME/.config/gtk-3.0/settings.ini" ] && [ ! -e "$HOME/.config/gtk-4.0/settings.ini" ]
  [ ! -L "$HOME/.config/gtk-4.0/gtk.css" ] && [ ! -L "$HOME/.config/gtk-3.0/gtk.css" ]
  [ ! -e "$HOME/.config/gtk-4.0/libadwaita.css" ] && [ ! -e "$HOME/.config/gtk-4.0/cosmic" ]
  [ ! -e "$HOME/.icons/default/index.theme" ] && [ ! -e "$HOME/.gtkrc-2.0" ]
  [ ! -e "$HOME/.config/fontconfig/fonts.conf" ]
  ! grep -q QT_QPA_PLATFORMTHEME /etc/environment
  # Files' bookmarks are not theme
  [ -f "$HOME/.config/gtk-3.0/bookmarks" ]
}

@test "reset_toolkit_look moves theme leftovers into a backup, keeping bookmarks" {
  leftover_look
  t reset_toolkit_look
  look_is_clean
  local b; b=$(look_backup_dir)
  grep -q Artix-dark "$b/.config/gtk-3.0/settings.ini"
  grep -q Premium "$b/.icons/default/index.theme"
  [ -d "$b/.config/gtk-4.0/cosmic" ]
  grep -q QT_QPA_PLATFORMTHEME=gtk4 /etc/environment.toolbox.bak
}

@test "reset_toolkit_look on a clean home does nothing" {
  run t reset_toolkit_look
  [ "$status" -eq 0 ] && [ -z "$output" ]
  [ ! -e "$(look_backup_dir)" ]
}

@test "move_aside a second time the same day replaces the earlier backup copy" {
  echo one > "$HOME/.gtkrc-2.0"; t move_aside "$HOME/.gtkrc-2.0"
  echo two > "$HOME/.gtkrc-2.0"; t move_aside "$HOME/.gtkrc-2.0"
  [ "$(cat "$(look_backup_dir)/.gtkrc-2.0")" = two ]
}

@test "drop_artix_presets removes Artix's GTK presets and rebuilds the defaults" {
  installed artix-gtk-presets artix-desktop-presets
  FAKE_REQBY[artix-desktop-presets]=artix-gtk-presets
  t drop_artix_presets
  ! have_pkg artix-gtk-presets && ! have_pkg artix-desktop-presets
  called "dconf update"
  called "glib-compile-schemas /usr/share/glib-2.0/schemas"
}

@test "drop_artix_presets is a no-op without them" {
  t drop_artix_presets
  not_called "pacman -Rns"
}

@test "gnome_look: files and presets now, settings once in a desktop session" {
  leftover_look
  installed artix-gtk-presets
  run t task_gnome_look
  [ "$status" -eq 3 ]
  look_is_clean
  not_called "gsettings reset"
}

@test "gnome_look resets GNOME's appearance keys in a session" {
  DBUS_SESSION_BUS_ADDRESS=unix:path=/tmp/bus
  t task_gnome_look
  called "gsettings reset org.gnome.desktop.interface gtk-theme"
  called "gsettings reset org.gnome.desktop.interface cursor-theme"
  called "gsettings reset org.gnome.desktop.interface icon-theme"
  called "gsettings reset org.gnome.desktop.interface color-scheme"
  called "gsettings reset org.gnome.desktop.background picture-uri"
  called "gsettings reset org.gnome.desktop.interface font-name"
  called "gsettings reset org.gnome.desktop.interface monospace-font-name"
  called "dconf reset -f /org/gnome/Console/"
  have_pkg adwaita-icon-theme adwaita-fonts gnome-backgrounds gnome-console
  [ "$(cat "$HOME/.config/gnome-xdg-terminals.list")" = org.gnome.Console.desktop ]
  [ "$(cat "$HOME/.config/xdg-terminals.list")" = org.gnome.Console.desktop ]
  grep -q "default look" "$NOTES_FILE"
}

@test "plasma_look waits for a Plasma session, then applies Breeze" {
  leftover_look
  run t task_plasma_look
  [ "$status" -eq 3 ]
  look_is_clean
  not_called "plasma-apply-lookandfeel"
  # Fonts and terminal are set even before Plasma runs
  called "kwriteconfig6 --file kdeglobals --group General --key font --delete"
  called "kwriteconfig6 --file kdeglobals --group General --key fixed --delete"
  called "kwriteconfig6 --file kdeglobals --group General --key TerminalService org.kde.konsole.desktop"
  called "pacman -S --needed --noconfirm noto-fonts ttf-hack konsole"
  [ "$(cat "$HOME/.config/kde-xdg-terminals.list")" = org.kde.konsole.desktop ]
  XDG_CURRENT_DESKTOP=KDE t task_plasma_look
  called "plasma-apply-lookandfeel --apply org.kde.breeze.desktop"
  called "plasma-apply-cursortheme breeze_cursors"
  called "kwriteconfig6 --file kdeglobals --group Icons --key Theme breeze"
}

@test "cosmic_look moves COSMIC's theme, wallpaper and interface settings aside" {
  leftover_look
  local c="$HOME/.config/cosmic"
  mkdir -p "$c/com.system76.CosmicTheme.Dark" "$c/com.system76.CosmicTk" "$c/com.system76.CosmicBackground" "$c/com.system76.CosmicTerm" \
    "$c/com.system76.CosmicPanel.Panel" "$c/com.system76.CosmicComp"
  t task_cosmic_look
  look_is_clean
  [ ! -e "$c/com.system76.CosmicTheme.Dark" ] && [ ! -e "$c/com.system76.CosmicTk" ] && [ ! -e "$c/com.system76.CosmicBackground" ]
  # Panel layout and compositor settings (Num Lock) are not appearance
  [ -d "$c/com.system76.CosmicPanel.Panel" ] && [ -d "$c/com.system76.CosmicComp" ]
  [ -d "$(look_backup_dir)/.config/cosmic/com.system76.CosmicTheme.Dark" ]
  [ ! -e "$c/com.system76.CosmicTerm" ]
  have_pkg ttf-opensans noto-fonts cosmic-terminal
  [ "$(cat "$HOME/.config/cosmic-xdg-terminals.list")" = com.system76.CosmicTerm.desktop ]
}

@test "look tasks run after removing the old desktops and before default apps" {
  local i pos=()
  for i in "${!TASK_IDS[@]}"; do pos[$i]=${TASK_IDS[$i]}; done
  idx() { local i; for i in "${!TASK_IDS[@]}"; do [[ ${TASK_IDS[$i]} == "$1" ]] && echo "$i"; done; }
  (( $(idx gnome_remove_others) < $(idx gnome_look) && $(idx gnome_look) < $(idx gnome_defaults) ))
  (( $(idx cosmic_remove_others) < $(idx cosmic_look) && $(idx cosmic_look) < $(idx cosmic_defaults) ))
  (( $(idx plasma_remove_cosmic) < $(idx plasma_look) ))
}

# --- GNOME extensions -----------------------------------------------------------
# extensions.gnome.org, faked: extension-info answers for the uuids in
# $FAKE_EGO, downloads are a zip with a metadata.json and a schema
fake_ego() {
  local z=$BATS_TEST_TMPDIR/zip
  mkdir -p "$z/schemas"
  echo '{"uuid": "x", "shell-version": ["51"]}' > "$z/metadata.json"
  echo '<schemalist/>' > "$z/schemas/org.example.gschema.xml"
  (cd "$z" && zip -qr ../ext.zip .)
  stub_cmd gnome-shell
  printf '#!/bin/sh\necho "GNOME Shell 51.1"\n' > "$STUB_BIN/gnome-shell"
  curl() {
    log_call "curl $*"
    local url=${*: -1} out=
    [[ $2 == -o || $1 == -fsSL && $2 == -o ]] && out=$3
    if [[ $url == *extension-info* ]]; then
      local u=${url#*uuid=}; u=${u%%&*}
      [[ " ${FAKE_EGO:-} " == *" $u "* ]] || return 22
      echo "{\"download_url\": \"/download-extension/$u.shell-extension.zip\"}"
    elif [[ $url == *download-extension* ]]; then
      cp "$BATS_TEST_TMPDIR/ext.zip" "$out"
    else
      return 22
    fi
  }
}

@test "--extensions picks extensions; none and unknown ids" {
  EXTENSIONS=caffeine,vitals
  t select_from_args
  [ "$(selected_extensions | xargs)" = "caffeine vitals" ]
  EXTENSIONS=none
  t select_from_args
  [ -z "$(selected_extensions)" ]
  EXTENSIONS=nope
  run select_from_args
  [ "$status" -eq 1 ] && [[ $output == *"unknown extension 'nope'"* ]]
}

@test "the default extensions are Extension Manager, AppIndicator and Dash to Dock" {
  t select_from_args
  [ "$(selected_extensions | xargs)" = "extension-manager appindicator dash-to-dock" ]
}

@test "every extension has a label short enough for the menus, and ids are unique" {
  local id
  for id in "${EXT_IDS[@]}"; do (( ${#EXT_LABEL[$id]} <= 70 )); done
  [ "$(printf '%s\n' "${EXT_IDS[@]}" | sort | uniq -d)" = "" ]
}

@test "gnome_extensions with nothing picked does nothing" {
  EXT_SELECTED=()
  t task_gnome_extensions
  not_called "curl"
}

@test "gnome_extensions installs the build for this GNOME version and compiles its schemas" {
  fake_ego
  FAKE_EGO="caffeine@patapon.info"
  EXT_SELECTED=([caffeine]=1)
  run t task_gnome_extensions
  [ "$status" -eq 3 ]   # no session bus: switched on later
  local d=$HOME/.local/share/gnome-shell/extensions/caffeine@patapon.info
  [ -f "$d/metadata.json" ]
  called "extension-info/?uuid=caffeine@patapon.info&shell_version=51"
  called "glib-compile-schemas $d/schemas"
}

@test "gnome_extensions switches them on in a session, keeping ones already on" {
  fake_ego
  FAKE_EGO="caffeine@patapon.info Vitals@CoreCoding.com"
  EXT_SELECTED=([caffeine]=1 [vitals]=1)
  DBUS_SESSION_BUS_ADDRESS=unix:path=/tmp/bus
  FAKE_GSETTINGS_GET="['user-theme@gnome-shell-extensions.gcampax.github.com']"
  t task_gnome_extensions
  called "gsettings set org.gnome.shell enabled-extensions ['user-theme@gnome-shell-extensions.gcampax.github.com', 'caffeine@patapon.info', 'Vitals@CoreCoding.com']"
  called "gsettings set org.gnome.shell disable-user-extensions false"
  grep -q "turn on at your next login" "$NOTES_FILE"
}

@test "enable_extensions starts from an empty list" {
  FAKE_GSETTINGS_GET="@as []"
  t enable_extensions a@b
  called "gsettings set org.gnome.shell enabled-extensions ['a@b']"
}

@test "gnome_extensions skips one already installed, and reports one with no build" {
  fake_ego
  FAKE_EGO=""
  mkdir -p "$HOME/.local/share/gnome-shell/extensions/caffeine@patapon.info"
  echo '{}' > "$HOME/.local/share/gnome-shell/extensions/caffeine@patapon.info/metadata.json"
  EXT_SELECTED=([caffeine]=1 [vitals]=1)
  DBUS_SESSION_BUS_ADDRESS=unix:path=/tmp/bus
  run t task_gnome_extensions
  [ "$status" -eq 1 ]
  [[ $output == *"Caffeine: already installed"* ]]
  [[ $output == *"Vitals: no build for GNOME 51"* ]]
  [ ! -e "$HOME/.local/share/gnome-shell/extensions/Vitals@CoreCoding.com" ]
  grep -q "Not installed (no build for GNOME 51 yet, or no network): Vitals" "$NOTES_FILE"
}

@test "gnome_extensions installs Extension Manager from Flathub" {
  fake_ego
  EXT_SELECTED=([extension-manager]=1)
  t task_gnome_extensions
  called "flatpak install -y --noninteractive flathub com.mattjakeman.ExtensionManager"
}

@test "gnome_extensions needs GNOME installed" {
  EXT_SELECTED=([caffeine]=1)
  run t task_gnome_extensions
  [ "$status" -eq 1 ]
}

@test "gnome_greeter installs GDM with gdm-artix-support and starts it at boot" {
  installed sddm-dinit
  ln -s ../sddm /etc/dinit.d/boot.d/sddm
  touch /etc/dinit.d/gdm /usr/lib/gnome-session-init-worker
  chmod +x /usr/lib/gnome-session-init-worker
  id() { [[ $1 == gdm-greeter ]]; }
  t task_gnome_greeter
  grep -q '^\[gnome-artix\]' /etc/pacman.conf
  called "pacman -Rdd --noconfirm sddm-dinit"
  have_pkg gdm gdm-dinit gdm-artix-support
  [ "$(readlink /etc/dinit.d/boot.d/gdm)" = ../gdm ] && [ ! -L /etc/dinit.d/boot.d/sddm ]
}

@test "gnome_greeter is fatal, and keeps the current login screen, when the greeter account is missing" {
  ln -s ../sddm /etc/dinit.d/boot.d/sddm
  touch /etc/dinit.d/gdm /usr/lib/gnome-session-init-worker
  chmod +x /usr/lib/gnome-session-init-worker
  id() { return 1; }
  run task_gnome_greeter
  [ "$status" -eq 2 ]
  [ -L /etc/dinit.d/boot.d/sddm ] && [ ! -L /etc/dinit.d/boot.d/gdm ]
}

@test "gnome_greeter_greetd is off unless picked, and swaps GDM for greetd + regreet" {
  [ "${TASK_DEFAULT[gnome_greeter_greetd]}" = off ]
  installed gdm-dinit
  ln -s ../gdm /etc/dinit.d/boot.d/gdm
  touch /etc/dinit.d/greetd
  stub_cmd regreet; stub_cmd sway
  t task_gnome_greeter_greetd
  called "pacman -Rdd --noconfirm gdm-dinit"
  [ "$(readlink /etc/dinit.d/boot.d/greetd)" = ../greetd ] && [ ! -L /etc/dinit.d/boot.d/gdm ]
}

@test "removing GNOME drops gdm-artix-support and the gnome-artix repo" {
  t gnome_artix_repo
  installed gnome-shell gdm gdm-dinit gdm-artix-support gnome-session-sysvinit
  t remove_gnome
  ! have_pkg gdm-artix-support
  ! grep -q gnome-artix /etc/pacman.conf
  grep -q '^\[system\]' /etc/pacman.conf
}

@test "removing GNOME takes its extensions and Extension Manager" {
  installed gnome-shell
  FAKE_FLATPAKS=com.mattjakeman.ExtensionManager
  mkdir -p "$HOME/.local/share/gnome-shell/extensions/x"
  t remove_gnome
  [ ! -e "$HOME/.local/share/gnome-shell" ]
  called "flatpak uninstall -y --noninteractive com.mattjakeman.ExtensionManager"
}

# --- Removing the old desktop entirely ----------------------------------------
@test "purge_cosmic_files: greeter account, Qt colors, dconf database, gtk.css link into COSMIC's folder" {
  installed qt6ct
  getent() { [[ $1 == passwd || $1 == group ]] && [[ $2 == cosmic-greeter ]]; }
  userdel() { log_call "userdel $*"; }
  groupdel() { log_call "groupdel $*"; }
  mkdir -p /var/lib/cosmic-greeter "$HOME/.config/qt6ct/colors" "$HOME/.config/gtk-4.0/cosmic" "$HOME/.config/dconf" \
    "$HOME/.local/state/pop-launcher"
  touch "$HOME/.config/qt6ct/colors/CosmicDark.conf" "$HOME/.config/qt6ct/colors/Mine.conf" "$HOME/.config/dconf/cosmic" \
    "$HOME/.config/dconf/user" "$HOME/.config/gtk-4.0/cosmic/dark.css"
  printf '[Appearance]\ncolor_scheme_path=%s/.config/qt6ct/colors/CosmicDark.conf\nstyle=Fusion\n' "$HOME" \
    > "$HOME/.config/qt6ct/qt6ct.conf"
  ln -s "$HOME/.config/gtk-4.0/cosmic/dark.css" "$HOME/.config/gtk-4.0/gtk.css"
  t purge_cosmic_files
  called "userdel cosmic-greeter" && called "groupdel cosmic-greeter"
  [ ! -e /var/lib/cosmic-greeter ]
  [ ! -e "$HOME/.config/qt6ct/colors/CosmicDark.conf" ] && [ -e "$HOME/.config/qt6ct/colors/Mine.conf" ]
  [ "$(cat "$HOME/.config/qt6ct/qt6ct.conf")" = $'[Appearance]\nstyle=Fusion' ]
  [ ! -e "$HOME/.config/dconf/cosmic" ] && [ -e "$HOME/.config/dconf/user" ]
  [ ! -L "$HOME/.config/gtk-4.0/gtk.css" ] && [ ! -e "$HOME/.config/gtk-4.0/cosmic" ]
  [ ! -e "$HOME/.local/state/pop-launcher" ]
}

@test "purge_cosmic_files keeps the greeter's account while cosmic-greeter is installed" {
  installed cosmic-greeter
  getent() { return 0; }
  userdel() { log_call "userdel $*"; }
  mkdir -p /var/lib/cosmic-greeter
  t purge_cosmic_files
  not_called "userdel" && [ -d /var/lib/cosmic-greeter ]
  rm -rf /var/lib/cosmic-greeter
}

@test "plasma_cosmic_leftovers waits while you're logged into COSMIC" {
  mkdir -p "$HOME/.config/cosmic"
  XDG_CURRENT_DESKTOP=COSMIC run t task_plasma_cosmic_leftovers
  [ "$status" -eq 3 ] && [ -d "$HOME/.config/cosmic" ]
}

@test "gnome_remove_others takes every cosmic-* package, also ones outside the group, and keeps GNOME's GPU switcher" {
  FAKE_GROUP[cosmic]="cosmic-comp"
  installed cosmic-comp cosmic-osk cosmic-monitor xdg-desktop-portal-cosmic switcheroo-control
  t task_gnome_remove_others
  ! have_pkg cosmic-comp && ! have_pkg cosmic-osk && ! have_pkg cosmic-monitor && ! have_pkg xdg-desktop-portal-cosmic
  called "pacman -D --asexplicit switcheroo-control"
}

@test "gnome_remove_others leaves COSMIC's files alone when its packages couldn't be removed" {
  FAKE_GROUP[cosmic]="cosmic-comp"
  installed cosmic-comp
  FAKE_FAIL_REMOVE=1
  mkdir -p "$HOME/.config/cosmic"
  run t task_gnome_remove_others
  [ "$status" -eq 1 ] && [ -d "$HOME/.config/cosmic" ]
}

@test "plasma_remove_cosmic clears COSMIC's files once its packages are gone" {
  FAKE_GROUP[cosmic]="cosmic-comp"
  installed cosmic-comp
  mkdir -p "$HOME/.config/cosmic"
  t task_plasma_remove_cosmic
  [ ! -e "$HOME/.config/cosmic" ]
}

@test "removing GNOME resets GNOME Shell's and its apps' settings, with a session bus" {
  installed gnome-shell
  mkdir -p "$HOME/.config/nautilus"
  DBUS_SESSION_BUS_ADDRESS=unix:path=/x t remove_gnome
  called "dconf reset -f /org/gnome/shell/" && called "dconf reset -f /org/gnome/mutter/"
  not_called "dconf reset -f /org/gnome/desktop/"
  [ ! -e "$HOME/.config/nautilus" ]
}

@test "plasma_kwallet: wallet stays open, ksecretd is the secret service, unlock only in Plasma" {
  t task_plasma_kwallet
  called "kwriteconfig6 --file kwalletrc --group Wallet --key Prompt on Open false"
  called "kwriteconfig6 --file kwalletrc --group Wallet --key Leave Open true"
  grep -qx 'Exec=/usr/bin/ksecretd' "$HOME/.local/share/dbus-1/services/org.freedesktop.secrets.service"
  grep -qx 'OnlyShowIn=KDE;' "$HOME/.config/autostart/zz-kwallet-pam-unlock.desktop"
  grep -q pam_kwallet_init "$HOME/.config/autostart/zz-kwallet-pam-unlock.desktop"
}

# --- A failed login screen switch puts the old one back ----------------------
@test "gnome_greeter puts SDDM back when GDM's packages don't install" {
  installed sddm sddm-dinit
  touch /etc/dinit.d/sddm
  ln -s ../sddm /etc/dinit.d/boot.d/sddm
  FAKE_FAIL_PKG=gdm-artix-support
  local rc=0
  t task_gnome_greeter > "$BATS_TEST_TMPDIR/out" 2>&1 || rc=$?
  [ "$rc" -eq 2 ]
  have_pkg sddm-dinit
  ! have_pkg gdm-dinit
  [ "$(readlink /etc/dinit.d/boot.d/sddm)" = ../sddm ] && [ ! -L /etc/dinit.d/boot.d/gdm ]
  grep -q 'put back the login screen' "$BATS_TEST_TMPDIR/out"
}

@test "plasma_sddm keeps greetd set to start when SDDM doesn't install" {
  installed greetd greetd-dinit
  touch /etc/dinit.d/greetd /etc/dinit.d/cosmic-greeter-daemon
  ln -s ../greetd /etc/dinit.d/boot.d/greetd
  ln -s ../cosmic-greeter-daemon /etc/dinit.d/boot.d/cosmic-greeter-daemon
  FAKE_FAIL_PKG=sddm-dinit
  local rc=0
  t task_plasma_sddm > "$BATS_TEST_TMPDIR/out" 2>&1 || rc=$?
  [ "$rc" -eq 2 ]
  have_pkg greetd-dinit
  [ -L /etc/dinit.d/boot.d/greetd ] && [ -L /etc/dinit.d/boot.d/cosmic-greeter-daemon ] && [ ! -L /etc/dinit.d/boot.d/sddm ]
}

@test "cosmic_greeter says so plainly when the old login screen can't be put back either" {
  installed sddm sddm-dinit
  touch /etc/dinit.d/sddm
  ln -s ../sddm /etc/dinit.d/boot.d/sddm
  FAKE_FAIL_INSTALL=1
  local rc=0
  t task_cosmic_greeter > "$BATS_TEST_TMPDIR/out" 2>&1 || rc=$?
  [ "$rc" -eq 2 ]
  grep -q 'no login screen is set to start' "$BATS_TEST_TMPDIR/out"
  grep -q 'sudo pacman -S sddm-dinit' "$BATS_TEST_TMPDIR/out"
}

@test "a login screen that can't be downloaded leaves the current one untouched" {
  installed sddm sddm-dinit
  touch /etc/dinit.d/sddm
  ln -s ../sddm /etc/dinit.d/boot.d/sddm
  FAKE_FAIL_FETCH=1
  local task
  for task in task_cosmic_greeter task_gnome_greeter task_gnome_greeter_greetd; do
    run "$task"
    [ "$status" -eq 2 ]
    [[ $output == *"leaving the current login screen alone"* ]]
  done
  not_called "pacman -Rdd"
  [ -L /etc/dinit.d/boot.d/sddm ]
}

@test "plasma_sddm makes SDDM offer Plasma, and leaves a remembered Plasma session alone" {
  svc_installed sddm
  mkdir -p /var/lib/sddm
  printf '[Last]\nUser=me\nSession=/usr/share/wayland-sessions/gnome-classic.desktop\n' > /var/lib/sddm/state.conf
  t task_plasma_sddm
  grep -qx 'Session=/usr/share/wayland-sessions/plasma.desktop' /var/lib/sddm/state.conf
  grep -qx 'User=me' /var/lib/sddm/state.conf
  printf '[Last]\nSession=/usr/share/xsessions/plasmax11.desktop\n' > /var/lib/sddm/state.conf
  t task_plasma_sddm
  grep -qx 'Session=/usr/share/xsessions/plasmax11.desktop' /var/lib/sddm/state.conf
  rm /var/lib/sddm/state.conf
  t task_plasma_sddm
  grep -qx 'Session=/usr/share/wayland-sessions/plasma.desktop' /var/lib/sddm/state.conf
}

@test "purge_cosmic_files drops the Qt settings COSMIC wrote when qt5ct/qt6ct aren't installed" {
  installed qt6ct
  mkdir -p "$HOME/.config/qt5ct" "$HOME/.config/qt6ct"
  echo '[Appearance]' > "$HOME/.config/qt5ct/qt5ct.conf"
  echo '[Appearance]' > "$HOME/.config/qt6ct/qt6ct.conf"
  t purge_cosmic_files
  [ ! -e "$HOME/.config/qt5ct" ]
  [ -e "$HOME/.config/qt6ct/qt6ct.conf" ]
}

@test "plasma_defaults keeps Firefox's launchers and defaults while Firefox is installed" {
  installed firefox
  mkdir -p "$HOME/.local/share/applications"
  touch "$HOME/.local/share/applications/firefox.desktop"
  printf '[Default Applications]\nimage/png=a.desktop;firefox.desktop;\n' > "$HOME/.config/mimeapps.list"
  t task_plasma_defaults
  [ -e "$HOME/.local/share/applications/firefox.desktop" ]
  grep -q firefox "$HOME/.config/mimeapps.list"
}
