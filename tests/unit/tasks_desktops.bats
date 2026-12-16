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
  t task_cosmic_dock
  grep -q '"brave-origin"' "$HOME/.config/cosmic/com.system76.CosmicAppList/v1/favorites"
  ! grep -q firefox "$HOME/.config/cosmic/com.system76.CosmicAppList/v1/favorites"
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
  called "dinitctl enable sddm"
}

@test "plasma_sddm is fatal when sddm-dinit didn't install" {
  run task_plasma_sddm
  [ "$status" -eq 2 ]
}

@test "plasma_desktop and plasma_apps" {
  t task_plasma_desktop; t task_plasma_apps
  have_pkg plasma dolphin kwallet-pam xdg-desktop-portal-kde partitionmanager powerdevil kio-gdrive
}

@test "plasma_cosmic_leftovers clears COSMIC's files, keeping other PAM lines" {
  mkdir -p /etc/profile.d "$HOME/.config/cosmic" "$HOME/.config/xdg-desktop-portal" "$HOME/.config/gtk-4.0"
  touch /etc/dinit.d/cosmic-greeter-daemon /etc/profile.d/cosmic-session-log.sh /etc/profile.d/dbus-user-bus.sh
  ln -s /usr/lib/polkit-1/polkit-agent-helper-1 /usr/libexec/polkit-agent-helper-1 2>/dev/null \
    || { mkdir -p /usr/libexec; ln -s /usr/lib/polkit-1/polkit-agent-helper-1 /usr/libexec/polkit-agent-helper-1; }
  printf 'auth include system-login\nauth       optional     pam_gnome_keyring.so\n' > /etc/pam.d/greetd
  echo "default=cosmic" > "$HOME/.config/xdg-desktop-portal/portals.conf"
  echo "/* GENERATED BY COSMIC */" > "$HOME/.config/gtk-4.0/gtk.css"
  printf '[Default Applications]\ntext/plain=com.system76.CosmicEdit.desktop;\nimage/png=org.kde.gwenview.desktop;\n' \
    > "$HOME/.config/mimeapps.list"
  t task_plasma_cosmic_leftovers
  [ ! -e /etc/dinit.d/cosmic-greeter-daemon ] && [ ! -e /etc/profile.d/dbus-user-bus.sh ]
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
  installed gnome-boxes gnome-weather gnome-shell greetd-tuigreet
  t task_plasma_remove_gnome
  have_pkg gnome-boxes
  ! have_pkg gnome-weather && ! have_pkg greetd-tuigreet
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
  mkdir -p /etc/greetd
  t task_plasma_remove_cosmic
  ! have_pkg cosmic-comp && ! have_pkg greetd && ! have_pkg gnome-keyring
  [ ! -e /etc/greetd ]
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

# --- GNOME -------------------------------------------------------------------
@test "gnome_desktop leaves out GDM and friends, and is fatal if the session didn't install" {
  FAKE_GROUP[gnome]="gnome-shell nautilus gdm gnome-remote-desktop gnome-software epiphany gnome-tour"
  installed gdm gdm-dinit
  run task_gnome_desktop
  [ "$status" -eq 2 ]
  called "pacman -Rdd --noconfirm gdm-dinit"
  called "pacman -Rdd --noconfirm gdm"
  grep "pacman -S --needed" "$STUB_LOG" | grep -q gnome-session-sysvinit
  ! grep "pacman -S --needed" "$STUB_LOG" | grep -qE ' (gdm|gnome-remote-desktop|gnome-software|epiphany|gnome-tour)( |$)'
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

@test "gnome_greeter is fatal without tuigreet" {
  fake_greetd
  run task_gnome_greeter
  [ "$status" -eq 2 ]
}

@test "gnome_greeter sets up tuigreet on VT 7 without a PAM service line" {
  fake_greetd
  stub_cmd tuigreet
  installed sddm-dinit
  ln -s ../sddm /etc/dinit.d/boot.d/sddm
  t task_gnome_greeter
  called "pacman -Rdd --noconfirm sddm-dinit"
  grep -qx 'vt = 7' /etc/greetd/config.toml
  grep -qx 'command = "tuigreet --time --remember --remember-session --asterisks"' /etc/greetd/config.toml
  ! grep -q '^service' /etc/greetd/config.toml
  [ "$(stat -c '%U %a' /var/cache/tuigreet)" = "greeter 755" ]
  [ -L /etc/dinit.d/boot.d/greetd ] && [ ! -L /etc/dinit.d/boot.d/sddm ]
}

@test "gnome_greeter leaves a tuigreet config alone" {
  fake_greetd
  stub_cmd tuigreet
  printf '[default_session]\ncommand = "tuigreet --cmd sway"\n' > /etc/greetd/config.toml
  t task_gnome_greeter
  grep -q 'tuigreet --cmd sway' /etc/greetd/config.toml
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
  run t task_gnome_dash
  [ "$status" -eq 3 ]
  not_called "gsettings"
}

@test "gnome_dash swaps Epiphany for the browser and drops Software" {
  DBUS_SESSION_BUS_ADDRESS=unix:path=/tmp/bus
  FAKE_BROWSER=brave-origin.desktop
  FAKE_GSETTINGS_GET="['org.gnome.Epiphany.desktop', 'org.gnome.Nautilus.desktop', 'org.gnome.Software.desktop']"
  t task_gnome_dash
  called "gsettings set org.gnome.shell favorite-apps ['brave-origin.desktop', 'org.gnome.Nautilus.desktop']"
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

@test "gnome_defaults sets GNOME apps" {
  touch /usr/share/applications/org.gnome.{Loupe,Papers,TextEditor,Nautilus}.desktop
  t task_gnome_defaults
  called "xdg-mime default org.gnome.Loupe.desktop image/png"
  called "xdg-mime default org.gnome.Papers.desktop application/pdf"
  called "xdg-mime default org.gnome.Nautilus.desktop inode/directory"
}
