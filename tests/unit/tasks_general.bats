#!/usr/bin/env bats
# General-section tasks

load helpers

setup() { common_setup; }

@test "update upgrades the whole system" {
  t task_update
  called "pacman -Syu --noconfirm"
}

@test "flatpak adds Flathub" {
  t task_flatpak
  have_pkg flatpak
  called "flatpak remote-add --if-not-exists flathub"
}

@test "flatpak lets the session bus D-Bus-activate Flatpak apps, once" {
  t task_flatpak
  grep -qF "<servicedir>/var/lib/flatpak/exports/share/dbus-1/services</servicedir>" /etc/dbus-1/session.d/flatpak.conf
  grep -qF "<servicedir>$HOME/.local/share/flatpak/exports/share/dbus-1/services</servicedir>" /etc/dbus-1/session.d/flatpak.conf
  run flatpak_dbus_services
  [[ $output != *"wrote /etc/dbus-1/session.d/flatpak.conf"* ]]
}

@test "installing a Flatpak app also sets up D-Bus activation" {
  t flatpak_install com.github.tchx84.Flatseal
  [ -f /etc/dbus-1/session.d/flatpak.conf ]
}

@test "flatpak_apps installs only missing apps and adds the gearlever alias once" {
  FAKE_FLATPAKS="com.spotify.Client"
  t task_flatpak_apps
  t task_flatpak_apps
  called "flatpak install -y --noninteractive flathub com.nomachine.nxplayer"
  ! grep "flatpak install" "$STUB_LOG" | grep -q com.spotify.Client
  [ "$(grep -c 'alias gearlever=' "$HOME/.bashrc")" -eq 1 ]
}

@test "devtools installs the SDKs and sets a Rust toolchain" {
  rustup() { log_call "rustup $*"; [[ $# -eq 1 ]] && return 1; return 0; }
  t task_devtools
  have_pkg rustup && have_pkg dotnet-sdk-10.0 && have_pkg libreoffice-fresh && have_pkg 7zip
  called "rustup default stable"
}

@test "haul swaps out COSMIC Store and GNOME Software, and fails cleanly with no network" {
  installed cosmic-store gnome-software
  run task_haul
  [ "$status" -eq 1 ]
  called "pacman -Rs --noconfirm cosmic-store"
  called "pacman -Rs --noconfirm gnome-software"
  [[ $output == *"could not download or verify Haul"* ]]
}

@test "haul is skipped once installed" {
  stub_cmd haul
  t task_haul
  not_called "curl"
}

@test "power installs and enables power-profiles-daemon" {
  t task_power
  have_pkg tlp power-profiles-daemon power-profiles-daemon-dinit
  called "dinitctl enable power-profiles-daemon"
}

@test "backlight installs a working save/restore service" {
  t task_backlight
  [ -x /usr/local/lib/backlight-state ]
  sh -n /usr/local/lib/backlight-state
  grep -q 'stop-command = /usr/local/lib/backlight-state save' /etc/dinit.d/backlight
  called "dinitctl enable backlight"
}

@test "backlight-state keeps restored brightness between 5% and max" {
  t task_backlight
  local sys=$BATS_TEST_TMPDIR/sys/intel_backlight state=$BATS_TEST_TMPDIR/state
  mkdir -p "$sys" "$state"
  echo 1000 > "$sys/max_brightness"; echo 0 > "$sys/brightness"
  echo 3 > "$state/intel_backlight"
  sed -e "s#/sys/class/backlight#$BATS_TEST_TMPDIR/sys#" -e "s#^dir=.*#dir=$state#" \
    /usr/local/lib/backlight-state > "$BATS_TEST_TMPDIR/bl"
  sh "$BATS_TEST_TMPDIR/bl" restore
  [ "$(cat "$sys/brightness")" -eq 50 ]
  echo 700 > "$sys/brightness"
  sh "$BATS_TEST_TMPDIR/bl" save
  [ "$(cat "$state/intel_backlight")" -eq 700 ]
}

@test "ufw installs and enables the firewall" {
  t task_ufw
  have_pkg ufw ufw-dinit
  called "dinitctl enable ufw"
  called "dinitctl start ufw"
}

@test "numlock: console service for every desktop" {
  t task_numlock
  [ -x /usr/local/lib/numlock-on ]
  sh -n /usr/local/lib/numlock-on
  grep -q 'setleds -D +num' /usr/local/lib/numlock-on
  grep -q 'command = /usr/local/lib/numlock-on' /etc/dinit.d/numlock
  called "dinitctl enable numlock"
  [ ! -e /usr/share/cosmic ] && [ ! -e /etc/sddm.conf.d ]
  not_called "kwriteconfig6" && not_called "gsettings"
}

@test "numlock: COSMIC login screen and session, keeping a choice already made" {
  installed cosmic-comp
  mkdir -p "$HOME/.config/cosmic/com.system76.CosmicComp/v1"
  echo "(numlock_state: BootOff)" > "$HOME/.config/cosmic/com.system76.CosmicComp/v1/keyboard_config"
  t task_numlock
  grep -q 'numlock_state: BootOn' /usr/share/cosmic/com.system76.CosmicComp/v1/keyboard_config
  grep -q 'BootOff' "$HOME/.config/cosmic/com.system76.CosmicComp/v1/keyboard_config"
}

@test "numlock: SDDM and Plasma" {
  installed sddm plasma-workspace
  t task_numlock
  [ "$(cat /etc/sddm.conf.d/10-numlock.conf)" = $'[General]\nNumlock=on' ]
  called "kwriteconfig6 --file kcminputrc --group Keyboard --key NumLock 0"
}

@test "numlock: Plasma setting already chosen is kept" {
  installed plasma-workspace
  FAKE_KREAD=1
  t task_numlock
  not_called "kwriteconfig6"
}

@test "numlock: GNOME with a session bus" {
  installed gnome-shell
  DBUS_SESSION_BUS_ADDRESS=unix:path=/tmp/bus
  t task_numlock
  called "gsettings set org.gnome.desktop.peripherals.keyboard numlock-state true"
  called "gsettings set org.gnome.desktop.peripherals.keyboard remember-numlock-state true"
}

@test "numlock: GNOME without a session bus waits for the next run (the rest is done)" {
  installed gnome-shell
  run t task_numlock
  [ "$status" -eq 3 ]
  [[ $output == *"LATER: GNOME's Num Lock setting needs a desktop session"* ]]
  not_called "gsettings"
  [ -f /etc/dinit.d/numlock ]
}

@test "wacom removes wacomtablet only when installed" {
  t task_wacom
  not_called "pacman -R"
  installed wacomtablet
  t task_wacom
  called "pacman -R --noconfirm wacomtablet"
}

@test "openvpn and wget" {
  t task_openvpn; t task_wget
  have_pkg networkmanager-openvpn wget
}

@test "kvm: packages, services and groups" {
  t task_kvm
  have_pkg virt-manager libvirt libvirt-dinit gnome-boxes spice-vdagent
  called "dinitctl enable virtlogd"
  called "dinitctl enable libvirtd"
}

@test "quickemu comes from the repos when it's there" {
  FAKE_REPO[quickemu]=1
  t task_quickemu
  called "pacman -S --needed --noconfirm quickemu"
  not_called "paru"
}

@test "quickemu comes from the AUR otherwise" {
  t task_quickemu
  called "paru -S --needed --noconfirm quickemu"
}

@test "quickemu is skipped when already installed" {
  stub_cmd quickemu
  t task_quickemu
  not_called "pacman -S"
  not_called "paru -S"
}

@test "virtualbox: DKMS on a non-Arch kernel, modules loaded at boot, group" {
  uname() { echo 6.12.1-artix1-1; }
  t task_virtualbox
  have_pkg virtualbox virtualbox-host-dkms linux-headers
  [ "$(cat /etc/modules-load.d/virtualbox.conf)" = $'vboxdrv\nvboxnetadp\nvboxnetflt' ]
}

@test "virtualbox: prebuilt modules on an -arch kernel" {
  uname() { echo 6.12.1-arch1-1; }
  t task_virtualbox
  have_pkg virtualbox-host-modules-arch
  ! have_pkg virtualbox-host-dkms
}

@test "printing: CUPS, Avahi, mDNS lookup, cups-browsed" {
  mkdir -p /etc/cups
  printf 'hosts: mymachines resolve [!UNAVAIL=return] files myhostname dns\n' > /etc/nsswitch.conf
  t task_printing
  have_pkg cups cups-dinit avahi nss-mdns ipp-usb
  grep -q 'hosts: mymachines resolve \[!UNAVAIL=return\] files myhostname mdns_minimal \[NOTFOUND=return\] dns' /etc/nsswitch.conf
  called "paru -S --needed --noconfirm cups-browsed-git"
  grep -q 'depends-on      = cupsd' /etc/dinit.d/cups-browsed
  grep -qx 'BrowseRemoteProtocols dnssd' /etc/cups/cups-browsed.conf
  grep -qx 'CreateIPPPrinterQueues All' /etc/cups/cups-browsed.conf
  called "dinitctl enable cups-browsed"
}

@test "printing: running twice doesn't duplicate config" {
  mkdir -p /etc/cups
  t task_printing; t task_printing
  [ "$(grep -c mdns_minimal /etc/nsswitch.conf)" -eq 1 ]
  [ "$(wc -l < /etc/cups/cups-browsed.conf)" -eq 2 ]
}

@test "syncthing" {
  t task_syncthing
  have_pkg syncthing syncthing-dinit
  called "flatpak install -y --noninteractive flathub com.github.zocker_160.SyncThingy"
}

@test "appimagetool carries on through failures and writes its wrapper" {
  run task_appimagetool
  [ "$status" -eq 0 ]
  [[ $output == *"download of appimagetool continuous AppImage failed"* ]]
  [[ $output == *"completed with warnings"* ]]
  bash -n /usr/local/bin/appimagetool
  grep -q APPIMAGE_EXTRACT_AND_RUN /usr/local/bin/appimagetool
  rm -f /usr/local/bin/appimagetool /etc/modules-load.d/fuse.conf
  rm -rf /usr/local/lib/appimagetool
}

@test "rclone" {
  t task_rclone
  have_pkg rclone
}

@test "ollama: both service copies, enabled for the user, reloaded only on change" {
  stub_cmd ollama
  t task_ollama
  local f
  for f in /etc/dinit.d/user/ollama "$HOME/.config/dinit.d/ollama"; do
    grep -q 'OLLAMA_VULKAN=1 OLLAMA_IGPU_ENABLE=1 /usr/local/bin/ollama serve' "$f"
    grep -qx 'OLLAMA_IGPU_ENABLE=1' "$f.env"
  done
  [ "$(readlink "$HOME/.config/dinit.d/boot.d/ollama")" = ../ollama ]
  called "dinitctl stop ollama"
  : > "$STUB_LOG"
  t task_ollama
  not_called "dinitctl stop ollama"
  rm -rf /etc/dinit.d/user
}

@test "paru: chroot shims and options, once" {
  t task_paru
  t task_paru
  have_pkg artools-pkg
  [ -L /usr/local/bin/makechrootpkg ] && [ -L /usr/local/bin/mkarchroot ]
  bash -n /usr/local/bin/arch-nspawn
  grep -q 'CheckSpace' /usr/local/bin/arch-nspawn
  local opt
  for opt in PgpFetch Devel Provides UseAsk SaveChanges CleanAfter UpgradeMenu Chroot; do
    [ "$(grep -c "^$opt\$" /etc/paru.conf)" -eq 1 ]
  done
  grep -q '^DevelSuffixes = -git' /etc/paru.conf
}

@test "arch-nspawn drops CheckSpace from the chroot's pacman.conf" {
  t task_paru
  local dir=$BATS_TEST_TMPDIR
  printf '[options]\nCheckSpace\nColor\n' > "$dir/pacman.conf"
  printf '#!/bin/sh\ncat "$2" > %s/seen\n' "$dir" > "$STUB_BIN/chroot-run"
  chmod +x "$STUB_BIN/chroot-run"
  /usr/local/bin/arch-nspawn -C "$dir/pacman.conf" /chroot true
  [ "$(cat "$dir/seen")" = $'[options]\nColor' ]
}

@test "starship: prompt hook once, config kept when you have one" {
  t task_starship
  t task_starship
  [ "$(grep -c 'starship init bash' "$HOME/.bashrc")" -eq 1 ]
  grep -q '\[git_status\]' "$HOME/.config/starship.toml"
  echo mine > "$HOME/.config/starship.toml"
  t task_starship
  [ "$(cat "$HOME/.config/starship.toml")" = mine ]
}

@test "session_fixes: GTK_MODULES override and X11 bus address, once" {
  t task_session_fixes
  t task_session_fixes
  called "flatpak override --user --unset-env=GTK_MODULES"
  [ "$(grep -c DBUS_SESSION_BUS_ADDRESS "$HOME/.xprofile")" -eq 1 ]
}

@test "brave installs Brave Origin from the AUR unless installed" {
  t task_brave
  called "paru -S --needed --noconfirm brave-origin-bin"
  : > "$STUB_LOG"
  installed brave-origin-bin
  t task_brave
  not_called "paru"
}

@test "gaming_limits adds the nofile limit once" {
  t task_gaming_limits
  t task_gaming_limits
  [ "$(cat /etc/security/limits.conf)" = "tester hard nofile 524288" ]
}

@test "steam_link points at Flatpak Steam's games" {
  t task_steam_link
  [ "$(readlink "$HOME/Games/Steam/common")" = "$HOME/.var/app/com.valvesoftware.Steam/.steam/steam/steamapps/common" ]
}

@test "serial_groups creates missing groups and adds the user" {
  getent() { [[ $2 == dialout ]] && return 2; command getent "$@"; }
  t task_serial_groups
  called "groupadd dialout"
  not_called "groupadd uucp"
}

@test "npu does nothing on a machine without the NPU" {
  npu_present() { return 1; }
  t task_npu
  not_called "modprobe"
  [ ! -e /etc/modules-load.d/amdxdna.conf ]
}

@test "npu: firmware, driver at boot, device rule and memlock limit" {
  npu_present() { return 0; }
  xrt_ready() { return 0; }
  stub_cmd modinfo; stub_cmd udevadm
  t task_npu
  called "pacman -S --needed --noconfirm linux-firmware-other"
  [ "$(cat /etc/modules-load.d/amdxdna.conf)" = amdxdna ]
  grep -q 'SUBSYSTEM=="accel"' /etc/udev/rules.d/70-amdxdna.rules
  grep -q 'hard memlock unlimited' /etc/security/limits.d/99-amdxdna.conf
  called "modprobe amdxdna"
  called "udevadm trigger --subsystem-match=accel"
  rm -f /etc/udev/rules.d/70-amdxdna.rules /etc/security/limits.d/99-amdxdna.conf
}

@test "npu fails without the kernel driver" {
  npu_present() { return 0; }
  stub_cmd modinfo 1
  ! t task_npu
  not_called "modprobe amdxdna"
}
