# GNOME version of ArtixPlasmaDinitScripts.sh
# Start from the Artix Plasma or COSMIC (or base) dinit ISO. This installs
# GNOME, swaps the login screen for greetd + tuigreet, then removes KDE/Plasma
# and COSMIC.
#
# Artix stopped supporting GNOME at GNOME 49 (forum.artixlinux.org topic 8700):
# gnome-session now leaves starting gnome-shell and the settings daemons to
# systemd. Artix still builds GNOME against elogind, and galaxy's
# gnome-session-sysvinit supplies the piece systemd would (it starts them
# itself). It can't work with GDM, hence greetd + tuigreet.
#
# KDE/COSMIC removal is skipped while you're still logged into either (pulling a
# desktop out from under a running session can kill the terminal mid-pacman).
# Reboot, log into GNOME, and run this script again to finish. Re-running is safe.

# --- Don't run as root -------------------------------------------------------
# This script sets up your user (config, AUR, Flatpaks, builds) and calls sudo
# itself where it needs root. Run as root, it configures /root instead and
# makepkg/paru refuse to build.
if (( EUID == 0 )); then
  if [[ -n $SUDO_USER ]]; then
    echo "error: don't run this script with sudo. Run it as $SUDO_USER:" >&2
    echo "  ${0}" >&2
  else
    echo "error: don't run this script as root. Log in as your normal user and run it again." >&2
  fi
  echo "It asks for your sudo password when it needs it." >&2
  exit 1
fi

# --- Additive helpers --------------------------------------------------------
# Re-running this script on an existing install only does what's missing:
# packages already installed, services already enabled, files already in place
# and settings already chosen are left alone.

# Install only the packages that aren't installed yet (groups go to pacman as-is)
pkg_install() {
  local missing
  missing=$(pacman -T "$@" 2>/dev/null)
  [[ -z $missing ]] || sudo pacman -S --needed --noconfirm $missing
}

# Install only the Flathub apps that aren't installed yet
flatpak_install() {
  local app missing=()
  for app; do flatpak info "$app" &>/dev/null || missing+=("$app"); done
  (( ${#missing[@]} )) && sudo flatpak install -y --noninteractive flathub "${missing[@]}"
  return 0
}

# put_file [--sudo] [--keep] DEST [MODE] <<'EOF' ... EOF
# Writes DEST only when it's missing or its content differs. With --keep, a
# file that already exists is never touched (for config you may have edited).
# Returns 0 when it wrote the file, 1 when it left it alone.
put_file() {
  local run= keep= tmp
  while [[ $1 == --* ]]; do
    case $1 in --sudo) run=sudo ;; --keep) keep=1 ;; esac
    shift
  done
  local dest=$1 mode=${2:-644}
  tmp=$(mktemp)
  cat > "$tmp"
  if { [[ -n $keep && -e $dest ]] || cmp -s "$tmp" "$dest"; }; then
    rm -f "$tmp"
    return 1
  fi
  $run install -D -m "$mode" "$tmp" "$dest"
  rm -f "$tmp"
  echo "wrote $dest"
}

# Add a setting under [options] in an ini-style file unless that key is
# already set (commented-out defaults don't count)
ensure_option() {
  local file=$1 line=$2 key=${2%% *}
  sudo grep -qE "^${key}([[:space:]=]|$)" "$file" 2>/dev/null && return
  if sudo grep -q '^\[options\]' "$file" 2>/dev/null; then
    sudo sed -i "/^\[options\]/a $line" "$file"
  else
    printf '[options]\n%s\n' "$line" | sudo tee -a "$file" >/dev/null
  fi
}

# Add a line to a file unless a line starting with the same key is there
ensure_line() {
  local file=$1 line=$2 key=${2%% *}
  sudo grep -qE "^${key}([[:space:]]|$)" "$file" 2>/dev/null || echo "$line" | sudo tee -a "$file" >/dev/null
}

# Enable (start at boot) and start a system dinit service, if not already
enable_svc() {
  local svc
  for svc; do
    [[ -e /etc/dinit.d/boot.d/$svc ]] || sudo dinitctl enable "$svc"
    sudo dinitctl is-started "$svc" &>/dev/null || sudo dinitctl start "$svc"
  done
}

# Add $USER to each group that exists and they're not already in
add_groups() {
  local grp
  for grp; do
    getent group "$grp" >/dev/null || continue
    getent group "$grp" | cut -d: -f4 | tr , '\n' | grep -qx "$USER" || sudo usermod -aG "$grp" "$USER"
  done
}

# True when a .desktop file of that name is installed (natively or as a Flatpak)
desktop_exists() {
  local d
  for d in ~/.local/share/applications /usr/local/share/applications /usr/share/applications \
           /var/lib/flatpak/exports/share/applications ~/.local/share/flatpak/exports/share/applications; do
    [[ -f $d/$1 ]] && return 0
  done
  return 1
}

# mime_default APP TYPE... : set APP as the default for each type that has no
# default yet, or whose default points at an app that isn't installed any more.
# A default you picked for an installed app is kept.
mime_default() {
  local app=$1 type cur
  shift
  desktop_exists "$app" || return 0
  for type; do
    # Your own mimeapps.list entry wins; xdg-mime query silently skips a dead one
    cur=$(awk -F= -v t="$type" '/^\[/ { d = ($0 == "[Default Applications]") } d && $1 == t { print $2; exit }' \
      "${XDG_CONFIG_HOME:-$HOME/.config}/mimeapps.list" 2>/dev/null)
    [[ -n $cur ]] || cur=$(xdg-mime query default "$type" 2>/dev/null)
    cur=${cur%%;*}
    [[ -n $cur ]] && desktop_exists "$cur" && continue
    xdg-mime default "$app" "$type"
  done
}

# remove_set PKG... : remove the ones installed, with the dependencies nothing
# else needs. One that a package outside the list still needs is left installed
# (and named), so a shared package doesn't make pacman refuse the whole removal.
# Sets REMOVED to what it removed; returns pacman's failure.
remove_set() {
  local -A want=()
  local p r changed=1 kept=()
  REMOVED=
  for p; do pacman -Q "$p" &>/dev/null && want[$p]=1; done
  while (( changed )); do
    changed=0
    for p in "${!want[@]}"; do
      for r in $(LC_ALL=C pacman -Qi "$p" | awk '/^Required By/ { f = 1; sub(/^[^:]*: */, ""); print; next }
                                                  f && /^[^ ]/ { exit } f { print }'); do
        [[ $r == None || -n ${want[$r]} ]] && continue
        unset "want[$p]"; kept+=("$p"); changed=1
        break
      done
    done
  done
  (( ${#kept[@]} )) && echo "kept, other packages still need them: ${kept[*]}"
  (( ${#want[@]} )) || return 0
  REMOVED="${!want[*]}"
  sudo pacman -Rns --noconfirm "${!want[@]}"
}
# -----------------------------------------------------------------------------

# Bring the system up to date first: installing onto a stale package database
# is a partial upgrade, which Arch-based systems don't support.
sudo pacman -Syu --noconfirm

# GNOME desktop
# GDM can't run here: gnome-session-sysvinit conflicts with it (GDM needs
# systemd to run its login screen). Take it out if it was installed, since
# --noconfirm answers "no" to removing a conflict and the install would fail.
for p in gdm-dinit gdm; do pacman -Q "$p" &>/dev/null && sudo pacman -Rdd --noconfirm "$p"; done
sudo rm -f /etc/dinit.d/boot.d/gdm
# The whole gnome group except gdm (above), gnome-remote-desktop (needs
# systemd), gnome-software (Haul replaces it, see below), epiphany (Brave is
# the browser) and gnome-tour
pkg_install $(pacman -Sgq gnome | grep -vxE 'gdm|gnome-remote-desktop|gnome-software|epiphany|gnome-tour') \
  gnome-session-sysvinit gnome-shell-extensions gnome-tweaks file-roller seahorse gnome-keyring
if [[ ! -x /usr/lib/gnome-session-init-worker || ! -x /usr/bin/gnome-shell ]]; then
  echo "ERROR: GNOME or gnome-session-sysvinit did not install; leaving the login screen alone." >&2
  exit 1
fi

# Date & Time (time zone, automatic time) and the device name in About use
# systemd's timedated/hostnamed, which esettingsd provides here. It provides
# localed too, so it replaces blocaled (both ship the same D-Bus service file).
if ! pacman -Q esettingsd &>/dev/null; then
  pacman -Q blocaled &>/dev/null && sudo pacman -Rdd --noconfirm blocaled
  pkg_install esettingsd || pkg_install blocaled
fi

# Back up ~/.config once before GNOME writes its own settings
[[ -d ~/.config.pre-gnome ]] || cp -a ~/.config ~/.config.pre-gnome

# greetd + tuigreet on VT 7
# greetd-dinit conflicts with sddm-dinit (both provide init-displaymanager), and
# --noconfirm answers "no" to removing it, so the install silently fails and the
# machine boots with no display manager. Remove sddm-dinit first.
pacman -Q sddm-dinit &>/dev/null && sudo pacman -Rdd --noconfirm sddm-dinit
pkg_install greetd greetd-dinit greetd-tuigreet
if [[ ! -f /etc/dinit.d/greetd ]] || ! command -v tuigreet &>/dev/null; then
  echo "ERROR: greetd-dinit or tuigreet did not install; leaving the current display manager alone." >&2
  exit 1
fi
# Where tuigreet remembers the last user and session. Its tmpfiles rule only
# makes it at the next boot.
sudo install -d -m 755 -o greeter -g greeter /var/cache/tuigreet
# No "service" line: greetd logs you in through PAM's "greetd" (/etc/pam.d/greetd)
if ! grep -q tuigreet /etc/greetd/config.toml 2>/dev/null; then
  [[ -f /etc/greetd/config.toml ]] && sudo cp /etc/greetd/config.toml /etc/greetd/config.toml.bak
  put_file --sudo /etc/greetd/config.toml <<'EOF'
[terminal]
vt = 7

[default_session]
command = "tuigreet --time --remember --remember-session --asterisks"
user = "greeter"
EOF
fi

# Swap SDDM / COSMIC's greeter for greetd + tuigreet at boot (takes effect on reboot)
sudo rm -f /etc/dinit.d/boot.d/sddm /etc/dinit.d/boot.d/cosmic-greeter-daemon
[[ -L /etc/dinit.d/boot.d/greetd ]] || sudo ln -sfn ../greetd /etc/dinit.d/boot.d/greetd
# Old name of the per-user service starter; userspawn replaced it and the
# leftover link makes dinit warn at every boot
[[ -L /etc/dinit.d/boot.d/dinit-user-spawn && ! -e /etc/dinit.d/boot.d/dinit-user-spawn ]] && sudo rm -f /etc/dinit.d/boot.d/dinit-user-spawn

# Unlock gnome-keyring at login so apps like Nextcloud, Brave and gh stay
# signed in after a reboot. GDM's PAM setup would do this; greetd's doesn't.
# pam_gnome_keyring unlocks the keyring named "login" with your login password.
greetd_pam=$(sed -n 's/^[[:space:]]*service[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' /etc/greetd/config.toml | head -1)
greetd_pam=/etc/pam.d/${greetd_pam:-greetd}
if [[ -f $greetd_pam ]] && ! grep -q pam_gnome_keyring "$greetd_pam"; then
  sudo cp "$greetd_pam" "$greetd_pam.bak"
  awk '
    { line[NR] = $0 }
    $1 == "auth"     { a = NR }
    $1 == "session"  { s = NR }
    $1 == "password" { p = NR }
    END {
      for (i = 1; i <= NR; i++) {
        print line[i]
        if (i == a) print "auth       optional     pam_gnome_keyring.so"
        if (i == s) print "session    optional     pam_gnome_keyring.so auto_start"
        if (i == p) print "password   optional     pam_gnome_keyring.so"
      }
      if (!p) print "password   optional     pam_gnome_keyring.so"
    }' "$greetd_pam.bak" | sudo tee "$greetd_pam" >/dev/null
fi
# One session bus: dinit's userspawn already runs one at $XDG_RUNTIME_DIR/bus
# (pipewire and wireplumber are on it). gnome-session restarts itself through a
# login shell, so pointing the login shell at that bus makes all of GNOME use it
# instead of starting a second, private one that can't see pipewire or the keyring.
# (Same file as the COSMIC script writes.)
put_file --sudo /etc/profile.d/dbus-user-bus.sh <<'EOF'
# Use dinit's per-user D-Bus as the session bus (see ArtixCosmicDinitScripts.sh)
if [ -z "$DBUS_SESSION_BUS_ADDRESS" ] && [ -n "$XDG_RUNTIME_DIR" ]; then
  _i=0
  while [ ! -S "$XDG_RUNTIME_DIR/bus" ] && [ $_i -lt 50 ]; do sleep 0.1; _i=$((_i + 1)); done
  [ -S "$XDG_RUNTIME_DIR/bus" ] && export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"
  unset _i
fi
EOF

# A keyring made before this fix (e.g. "Default_Keyring") won't be unlocked by
# PAM. Rename it to "login" and give it your login password in Seahorse.
if [[ -d ~/.local/share/keyrings && ! -f ~/.local/share/keyrings/login.keyring ]] \
   && compgen -G ~/.local/share/keyrings/'*.keyring' >/dev/null; then
  echo "NOTE: existing keyring is not named 'login'. Close apps using it, then:"
  echo "  pkill -x gnome-keyring-d; cd ~/.local/share/keyrings"
  echo "  mv <Name>.keyring login.keyring; printf login > default"
  echo "  then in Seahorse set its password to your login password."
fi

# Screenshots, screen sharing and file pickers go through GNOME's portals. The
# COSMIC script's ~/.config/xdg-desktop-portal/portals.conf (COSMIC + SnapPea)
# would win over GNOME's own settings, so it's moved aside; the COSMIC script
# puts it back.
portals=~/.config/xdg-desktop-portal/portals.conf
grep -qs cosmic "$portals" && mv -f "$portals" "$portals.cosmic"

# GNOME settings. Each is set once, only while it's still at GNOME's default,
# so anything you change afterwards is kept. Needs a session bus.
if [[ -n $DBUS_SESSION_BUS_ADDRESS ]]; then
  # Open new windows in the middle of the screen
  [[ -n $(dconf read /org/gnome/mutter/center-new-windows) ]] \
    || gsettings set org.gnome.mutter center-new-windows true
  # Files: "Delete Permanently" (skip trash) in the right-click menu
  [[ -n $(dconf read /org/gnome/nautilus/preferences/show-delete-permanently) ]] \
    || gsettings set org.gnome.nautilus.preferences show-delete-permanently true
fi

# Files: right-click > Scripts > "Shred (secure delete)"
# Note: shred can't reliably destroy data on SSDs or copy-on-write filesystems (btrfs/ZFS).
pkg_install zenity
put_file ~/.local/share/nautilus/scripts/'Shred (secure delete)' 755 <<'EOF'
#!/bin/sh
[ $# -gt 0 ] || exit 0
zenity --question --icon=dialog-warning --title="Shred" \
  --text="Shred $# file(s)? This cannot be undone." || exit 0
for f; do [ -f "$f" ] && shred -u -z -n 3 -- "$f"; done
EOF

# Flatpak Framework
pkg_install flatpak
sudo flatpak remote-add --if-not-exists flathub https://flathub.org/repo/flathub.flatpakrepo

# Install Flatpaks
flatpak_install com.nomachine.nxplayer com.protonvpn.www.Locale com.vscodium.codium io.github.seadve.Kooha com.etlegacy.ETLegacy com.github.unrud.VideoDownloader it.mijorus.gearlever com.github.tchx84.Flatseal io.dbeaver.DBeaverCommunity com.spotify.Client com.slack.Slack com.nextcloud.desktopclient.nextcloud com.valvesoftware.Steam net.lutris.Lutris org.signal.Signal

# Development SDKs and Native Tools
pkg_install rustup dotnet-sdk-8.0 nodejs lld npm dotnet-sdk-9.0 dotnet-sdk-10.0 aspnet-targeting-pack jdk-openjdk libreoffice-fresh system-config-printer traceroute gparted ntfs-3g unzip sshpass vlc vlc-plugins-extra 7zip unrar

# Haul replaces GNOME Software: it handles pacman, AUR, Flatpak and AppImages
# (GNOME Software only does Flatpak here, since there's no PackageKit)
pacman -Q gnome-software &>/dev/null && sudo pacman -Rs --noconfirm gnome-software

# Haul: prebuilt package from its continuous release, checked against the
# SHA-256 GitHub publishes. Skipped when any Haul is installed (package or
# source checkout); after that Haul updates itself.
if ! command -v haul &>/dev/null; then
  pkg_install curl jq
  haul_asset=$(curl -fsSL https://api.github.com/repos/ilikehamradio/haul/releases/tags/continuous \
    | jq -r '.assets[] | select(.name | endswith("-x86_64.pkg.tar.zst")) | "\(.browser_download_url) \(.digest)"' | head -1)
  haul_url=${haul_asset%% *}
  haul_sha=${haul_asset##* sha256:}
  haul_pkg=$(mktemp -d)/${haul_url##*/}
  if [[ -n $haul_url ]] && curl -fsSL -o "$haul_pkg" "$haul_url" \
      && echo "$haul_sha  $haul_pkg" | sha256sum -c --quiet -; then
    sudo pacman -U --needed --noconfirm "$haul_pkg"
  else
    echo "warning: could not download or verify Haul; skipped" >&2
  fi
  rm -rf "$(dirname "$haul_pkg")"
fi

#alias for gearlever
grep -q "alias gearlever=" ~/.bashrc 2>/dev/null || echo "alias gearlever='flatpak run it.mijorus.gearlever'" >> ~/.bashrc
source ~/.bashrc

# Set default Rust / Cargo
rustup default &>/dev/null || rustup default stable

# Power profile daemon
pkg_install tlp power-profiles-daemon power-profiles-daemon-dinit

# Enable power profile daemon
enable_svc power-profiles-daemon

# Remember screen brightness across reboots
# dinit has no systemd-backlight equivalent and GNOME doesn't restore it, so the
# panel comes up at the firmware default every boot. Save at shutdown, restore at
# boot, never below 5% so the screen can't come up black.
sudo install -d /var/lib/backlight
put_file --sudo /usr/local/lib/backlight-state 755 <<'EOF'
#!/bin/sh
# usage: backlight-state save|restore
dir=/var/lib/backlight
for dev in /sys/class/backlight/*; do
  [ -e "$dev/brightness" ] || continue
  name=${dev##*/}
  case $1 in
    save) cat "$dev/brightness" > "$dir/$name" ;;
    restore)
      [ -f "$dir/$name" ] || continue
      max=$(cat "$dev/max_brightness"); val=$(cat "$dir/$name")
      min=$((max / 20))
      [ "$val" -lt "$min" ] && val=$min
      [ "$val" -gt "$max" ] && val=$max
      echo "$val" > "$dev/brightness" ;;
  esac
done
exit 0
EOF
put_file --sudo /etc/dinit.d/backlight <<'EOF'
type         = scripted
command      = /usr/local/lib/backlight-state restore
stop-command = /usr/local/lib/backlight-state save
EOF
# Seed with the current level the first time only
compgen -G '/var/lib/backlight/*' >/dev/null || sudo /usr/local/lib/backlight-state save
[[ -e /etc/dinit.d/boot.d/backlight ]] || sudo dinitctl enable backlight

# UFW Firewall
pkg_install ufw ufw-dinit
enable_svc ufw

# Remove wacomtablet safely
pacman -Q wacomtablet &>/dev/null && sudo pacman -R --noconfirm wacomtablet

# OpenVPN support
pkg_install networkmanager-openvpn

# wget
pkg_install wget

# KVM/QEMU Virtualization Permissions and Tools
pkg_install spice-gtk spice-vdagent virt-manager gnome-boxes libvirt libvirt-dinit
enable_svc virtlogd libvirtd
add_groups kvm libvirt wheel storage

# Printing
# CUPS discovers IPP printers over Avahi. ipp-usb's udev rule starts itself
# when a USB printer is plugged in. cups-browsed, which creates the permanent
# queues Mint shows in the printer list, is installed after paru.
pkg_install \
  cups cups-dinit cups-filters ghostscript \
  avahi avahi-dinit nss-mdns \
  cups-pk-helper \
  ipp-usb
enable_svc avahi-daemon cupsd
grep -q "mdns_minimal" /etc/nsswitch.conf || sudo sed -i 's/hosts: \(.*\)dns/hosts: \1mdns_minimal [NOTFOUND=return] dns/' /etc/nsswitch.conf
add_groups lp

#Syncthing & Syncthingy
pkg_install syncthing-dinit syncthing && flatpak_install com.github.zocker_160.SyncThingy

# appimagetool support
# Continues on individual failures; does not abort the parent script.
# Skipped when appimagetool is already installed.
[[ -x /usr/local/lib/appimagetool/appimagetool.AppImage && -x /usr/local/bin/appimagetool ]] ||
(
  _ok=0
  _fail() { echo "warning: $*" >&2; _ok=1; }

  pkg_install squashfs-tools fuse2 fuse3 curl \
    || _fail "pacman could not install squashfs-tools/fuse2/fuse3/curl"

  [[ -f /etc/modules-load.d/fuse.conf ]] || echo fuse | sudo tee /etc/modules-load.d/fuse.conf >/dev/null \
    || _fail "could not write /etc/modules-load.d/fuse.conf"
  sudo modprobe fuse \
    || _fail "modprobe fuse failed (continuing; wrapper uses APPIMAGE_EXTRACT_AND_RUN)"

  sudo mkdir -p /usr/local/lib/appimagetool /usr/local/bin \
    || _fail "could not create /usr/local/{lib/appimagetool,bin}"

  if curl -fsSL \
    "https://github.com/AppImage/appimagetool/releases/download/continuous/appimagetool-x86_64.AppImage" \
    -o /tmp/appimagetool-x86_64.AppImage
  then
    sudo install -m 755 /tmp/appimagetool-x86_64.AppImage \
      /usr/local/lib/appimagetool/appimagetool.AppImage \
      || _fail "could not install appimagetool.AppImage into /usr/local/lib"
  else
    _fail "download of appimagetool continuous AppImage failed"
  fi
  rm -f /tmp/appimagetool-x86_64.AppImage

  if sudo tee /usr/local/bin/appimagetool >/dev/null <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
export APPIMAGE_EXTRACT_AND_RUN="${APPIMAGE_EXTRACT_AND_RUN:-1}"
exec /usr/local/lib/appimagetool/appimagetool.AppImage "$@"
EOF
  then
    sudo chmod 755 /usr/local/bin/appimagetool \
      || _fail "could not chmod /usr/local/bin/appimagetool"
  else
    _fail "could not write /usr/local/bin/appimagetool wrapper"
  fi

  rm -f "${HOME}/.local/bin/appimagetool"

  command -v appimagetool >/dev/null 2>&1 \
    || _fail "appimagetool not on PATH after install"
  command -v mksquashfs >/dev/null 2>&1 \
    || _fail "mksquashfs not on PATH after install"
  appimagetool --version >/dev/null 2>&1 \
    || _fail "appimagetool --version failed"
  [[ -e /dev/fuse ]] \
    || _fail "/dev/fuse missing (packaging can still work via extract-and-run)"

  if [[ "${_ok}" -eq 0 ]]; then
    echo "appimagetool: OK ($(command -v appimagetool))"
  else
    echo "appimagetool: completed with warnings" >&2
  fi
  exit 0
)

#chronyd for system clock
pkg_install chrony chrony-dinit
if [[ ! -e /etc/dinit.d/boot.d/chronyd ]]; then
  enable_svc chronyd \
    && sleep 2 \
    && sudo chronyc burst 4/4 \
    && sudo chronyc makestep \
    && chronyc tracking
fi

# ProtonDrive rclone engine support
pkg_install rclone

# Ollama local AI deployment
# Vulkan plus the iGPU flag. Ollama finds the 780M and skips it unless both are set.
# User dinit reads ~/.config/dinit.d before /etc/dinit.d/user, so both copies are installed.
command -v ollama >/dev/null || curl -fsSL https://ollama.com/install.sh | sh

cfg="${XDG_CONFIG_HOME:-$HOME/.config}/dinit.d"
mkdir -p "$cfg/boot.d"

ollama_changed=
put_file --sudo /etc/dinit.d/user/ollama.env <<'EOF' && ollama_changed=1
OLLAMA_VULKAN=1
OLLAMA_IGPU_ENABLE=1
EOF
put_file --sudo /etc/dinit.d/user/ollama <<'EOF' && ollama_changed=1
type            = process
command         = /usr/bin/env OLLAMA_VULKAN=1 OLLAMA_IGPU_ENABLE=1 /usr/local/bin/ollama serve
env-file        = ollama.env
restart         = false
smooth-recovery = true
log-type        = buffer
EOF

put_file "$cfg/ollama.env" <<'EOF' && ollama_changed=1
OLLAMA_VULKAN=1
OLLAMA_IGPU_ENABLE=1
EOF
put_file "$cfg/ollama" <<'EOF' && ollama_changed=1
type            = process
command         = /usr/bin/env OLLAMA_VULKAN=1 OLLAMA_IGPU_ENABLE=1 /usr/local/bin/ollama serve
env-file        = ollama.env
restart         = false
smooth-recovery = true
log-type        = buffer
EOF
[[ -L $cfg/boot.d/ollama ]] || ln -sfn ../ollama "$cfg/boot.d/ollama"

# Reload the running service only when its files changed
if [[ -n $ollama_changed ]] && dinitctl status ollama >/dev/null 2>&1; then
  dinitctl rm-dep waits-for boot ollama 2>/dev/null || true
  dinitctl stop ollama || true
  dinitctl unload ollama || true
  dinitctl start ollama
  dinitctl add-dep waits-for boot ollama 2>/dev/null || true
fi

# Virtualbox deployment
pkg_install virtualbox \
  $([[ $(uname -r) == *"-arch"* ]] && echo "virtualbox-host-modules-arch" || echo "virtualbox-host-dkms linux-headers")
lsmod | grep -q "^vboxdrv " || sudo modprobe vboxdrv vboxnetadp vboxnetflt || true
printf 'vboxdrv\nvboxnetadp\nvboxnetflt\n' | put_file --sudo /etc/modules-load.d/virtualbox.conf
add_groups vboxusers

# Paru AUR Helper Installation
pkg_install base-devel git
if ! command -v paru >/dev/null; then
  rm -rf /tmp/paru && mkdir -p /tmp/paru
  git clone https://aur.archlinux.org/paru.git /tmp/paru
  (cd /tmp/paru && makepkg -si --noconfirm)
  rm -rf /tmp/paru
fi

# Mint-style automatic network printer queues
pacman -Q cups-browsed-git &>/dev/null || paru -S --needed --noconfirm cups-browsed-git

put_file --sudo /etc/dinit.d/cups-browsed <<'EOF'
type            = process
command         = /usr/bin/cups-browsed
depends-on      = cupsd
waits-for       = avahi-daemon
waits-for       = network.target
smooth-recovery = true
EOF

# Add these settings unless the conf already sets them
ensure_line /etc/cups/cups-browsed.conf "BrowseRemoteProtocols dnssd"
ensure_line /etc/cups/cups-browsed.conf "CreateIPPPrinterQueues All"

enable_svc cups-browsed

# Paru optimization — native chroot build support via artools isolation shims
pkg_install artools-pkg
[[ -e /usr/local/bin/makechrootpkg ]] || sudo ln -sf /usr/bin/mkchrootpkg /usr/local/bin/makechrootpkg
[[ -e /usr/local/bin/mkarchroot ]] || sudo ln -sf /usr/bin/mkchroot /usr/local/bin/mkarchroot
# arch-nspawn: artools' chroot-run without pacman's CheckSpace. chroot-run
# doesn't make the chroot's / a mount point, so pacman's free-space check fails
# ("could not determine root mount point /", "not enough free disk space") and
# every chroot build stops. The host's pacman.conf keeps CheckSpace.
[[ -L /usr/local/bin/arch-nspawn ]] && sudo rm /usr/local/bin/arch-nspawn
put_file --sudo /usr/local/bin/arch-nspawn 755 <<'EOF'
#!/bin/bash
args=() conf=
while (( $# )); do
  if [[ $1 == -C && -n $2 ]]; then
    conf=$(mktemp)
    sed '/^[[:space:]]*CheckSpace/d' "$2" > "$conf"
    args+=(-C "$conf")
    shift 2
  else
    args+=("$1")
    shift
  fi
done
chroot-run "${args[@]}"
rc=$?
[[ -n $conf ]] && rm -f "$conf"
exit $rc
EOF

# Add each paru option under [options] unless paru.conf already sets it
for opt in PgpFetch Devel Provides "DevelSuffixes = -git -cvs -svn -bzr -darcs -always -hg -fossil" \
           UseAsk SaveChanges CleanAfter UpgradeMenu Chroot; do
  ensure_option /etc/paru.conf "$opt"
done

# Shell Theming via Starship Prompt engine
pkg_install starship
mkdir -p ~/.config

# Prevent duplicate starship init hooks if script runs multiple times
grep -q "starship init bash" ~/.bashrc || echo 'eval "$(starship init bash)"' >> ~/.bashrc

# Only written if you have no starship.toml yet, so your edits are kept
put_file --keep ~/.config/starship.toml << 'EOF'
"$schema" = 'https://starship.rs/config-schema.json'
format = """
┌─$username$hostname$directory$git_branch$git_status$rust$python$nodejs$java$package
└─▪ """

[username]
format = "[$user]($style)"
style_user = "bold green"
style_root = "bold red"
show_always = true

[hostname]
format = "[@$hostname]($style)"
style = "green"
ssh_only = false

[directory]
format = "[ $path]($style)[$read_only]($read_only_style)"
style = "cyan"
truncation_length = 4
truncate_to_repo = true

[git_branch]
format = "[ $symbol$branch]($style)"
symbol = "±"
style = "bold green"

[git_status]
format = "[$all_status$ahead_behind]($style)"
style = "bold yellow"
conflicted = " ✗"
ahead = " ⇡${count}"
behind = " ⇣${count}"
diverged = " ⇕⇡${ahead_count}⇣${behind_count}"
untracked = " ?"
stashed = " $"
modified = " !"
staged = " +"
renamed = " »"
deleted = " ✘"

[rust]
format = "[ $symbol$version]($style)"
style = "bold red"

[python]
format = "[ $symbol$version]($style)"
style = "bold yellow"
detect_files = ["requirements.txt", "pyproject.toml", "setup.py", "setup.cfg", "Pipfile", ".python-version"]
detect_extensions = ["py"]
detect_folders = [".venv", "venv"]

[nodejs]
format = "[ $symbol$version]($style)"
style = "bold green"

[java]
format = "[ $symbol$version]($style)"
style = "bold red"

[package]
format = "[ $symbol$version]($style)"
style = "bold blue"

[line_break]
disabled = true
EOF

# Desktop Environment Fixes
# Fix flatpak apps complaining about canberra-gtk-module
flatpak override --user --unset-env=GTK_MODULES

# Fix DBUS_SESSION_BUS_ADDRESS being set to "disabled:" on X11 environment pipelines
grep -q "DBUS_SESSION_BUS_ADDRESS" ~/.xprofile 2>/dev/null || echo 'export DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$UID/bus' >> ~/.xprofile

# Brave Origin (the only Brave installed; not the Flatpak com.brave.Browser)
paru -S --needed --noconfirm brave-origin-bin

# Dash: pin the system's default browser where GNOME pins Epiphany (not
# installed), and drop GNOME Software (Haul replaces it). Uses the default from
# xdg-settings, else the browser this script installs. A dash that pins neither
# is left alone.
browser=$(xdg-settings get default-web-browser 2>/dev/null)
if [[ -z $browser ]]; then
  for d in /usr/share/applications /var/lib/flatpak/exports/share/applications; do
    [[ -f $d/brave-origin.desktop ]] && { browser=brave-origin.desktop; break; }
  done
  [[ -n $browser ]] && xdg-settings set default-web-browser "$browser"
fi
if [[ -n $DBUS_SESSION_BUS_ADDRESS && -n $browser ]]; then
  fav=$(gsettings get org.gnome.shell favorite-apps 2>/dev/null)
  new=$(sed -e "s/'org\.gnome\.Epiphany\.desktop'/'$browser'/" \
            -e "s/, *'org\.gnome\.Software\.desktop'//; s/'org\.gnome\.Software\.desktop', *//" <<<"$fav")
  [[ -n $fav && $new != "$fav" ]] && gsettings set org.gnome.shell favorite-apps "$new"
fi

#hard limits for gaming
sudo grep -q "^$USER[[:space:]]\+hard[[:space:]]\+nofile[[:space:]]\+524288$" /etc/security/limits.conf || echo "$USER hard nofile 524288" | sudo tee -a /etc/security/limits.conf >/dev/null

#flatpak steam symlink
mkdir -p ~/Games/Steam
[[ -L ~/Games/Steam/common ]] || ln -sfn ~/.var/app/com.valvesoftware.Steam/.steam/steam/steamapps/common ~/Games/Steam

for grp in dialout uucp; do getent group "$grp" >/dev/null || sudo groupadd "$grp"; done
add_groups dialout uucp

# Remove KDE / Plasma and COSMIC
# Only runs from outside both (log into GNOME first). Each list keeps only
# what's installed, so a missing package doesn't abort the whole removal.
if [[ "${XDG_CURRENT_DESKTOP:-}" == *KDE* || "${XDG_CURRENT_DESKTOP:-}" == *COSMIC* ]]; then
  echo -e "\n*** Still in ${XDG_CURRENT_DESKTOP}: skipped removing KDE and COSMIC. Reboot, log into GNOME, and run this script again. ***"
  old_removed=0
else
  # Keep these GPU tools when their KDE parent goes
  for p in mesa-utils vulkan-tools; do pacman -Q "$p" &>/dev/null && sudo pacman -D --asexplicit "$p"; done

  kde_pkgs=$( { pacman -Qqg plasma kde-applications 2>/dev/null; \
    printf '%s\n' kwallet artix-plasma-splash artix-sddm-theme kaccounts-providers kaccounts-integration \
      kio-gdrive kdialog kdoctools kwayland-integration sddm sddm-dinit powerdevil print-manager \
      spectacle partitionmanager transmission-qt; } | sort -u | while read -r p; do pacman -Q "$p" &>/dev/null && echo "$p"; done )
  # -c (cascade): KDE libraries outside these lists (kio, libkgapi, pimcommon,
  # purpose...) depend on kwallet/plasma-activities/kaccounts, and without it
  # pacman refuses the whole transaction and nothing is removed.
  kde_ok=1
  if [[ -n "$kde_pkgs" ]] && ! sudo pacman -Rnsc --noconfirm $kde_pkgs; then
    kde_ok=0
    echo "warning: KDE package removal failed; check pacman output above" >&2
  fi

  qt_pkgs=$(for p in accounts-qml-module plasma-wayland-protocols qt6-sensors qt5-quickcontrols artix-community-presets artix-qt-presets qt6gtk2; do pacman -Q "$p" &>/dev/null && echo "$p"; done)
  [[ -n "$qt_pkgs" ]] && { sudo pacman -Rns --noconfirm $qt_pkgs || echo "warning: leftover Qt package removal failed" >&2; }

  # Dependencies nothing needs any more (repeat: removing one can orphan another)
  # Only after removing KDE this run, so a re-run never touches your other orphans
  [[ -n "$kde_pkgs" ]] && for _ in 1 2 3; do
    orphans=$(pacman -Qdtq) || break
    sudo pacman -Rns --noconfirm $orphans || break
  done

  # GTK torrent client in place of the Qt one
  pkg_install transmission-gtk

  # Leftover KDE config, data and cache (~/.config.pre-gnome still has the config).
  # Skipped if the packages are still there, so a failed removal doesn't leave KDE
  # installed but with its config (and KWallet data) wiped.
  # Also skipped when there was no KDE left to remove (cleaned up on an earlier
  # run), so config that other apps have since created is never deleted.
  if [[ $kde_ok -eq 0 ]]; then
    kde_removed=2
  elif [[ -z "$kde_pkgs" ]]; then
    kde_removed=1
  else
  (cd ~/.config && rm -rf arkrc baloofileinformationrc baloofilerc dolphinrc gwenviewrc kactivitymanagerdrc \
    kactivitymanagerd-statsrc kate kate-externaltoolspluginrc katerc kateschemarc katevirc kcminputrc \
    kconf_updaterc kded5rc kdedefaults kdeglobals kglobalshortcutsrc kiorc konsolerc konsolesshconfig \
    konversationrc kservicemenurc ksmserverrc ktimezonedrc ktrashrc kwalletrc kwinoutputconfig.json kwinrc \
    kwinrulesrc kwriterc okularpartrc okularrc plasma-localerc plasmanotifyrc \
    plasma-org.kde.plasma.desktop-appletsrc plasmaparc plasmashellrc plasma-welcomerc plasma-workspace \
    powermanagementprofilesrc spectaclerc Trolltech.conf xdg-desktop-portal-kderc \
    akonadi akonadi_*rc akonadi-firstrunrc bluedevilglobalrc emaildefaults kalendaracrc katemetainfos KDE \
    kdeglobals.bak* kmail2rc kmailsearchindexingrc korganizerrc krdcrc okular-generator-popplerrc plasma-nm \
    powerdevil.notifyrc powerdevilrc qt5ct session gtkrc gtkrc-2.0 xsettingsd)
  (cd ~/.local/share && rm -rf baloo dolphin gwenview kactivitymanagerd kate kded6 kio klipper knewstuff3 \
    konsole krunnerstaterc kwalletd okular plasma plasma-systemmonitor sddm \
    akonadi akonadi_* ark color-schemes contacts kmail2 krdc kscreen kwin kwrite local-mail \
    user-places.xbel.bak user-places.xbel.tbcache)
  rm -rf ~/.cache/{akonadi_*,kcmshell6,KDE,kmail2,org.kde.*,plasma.emojier,qtshadercache-*} \
    ~/.gtkrc-2.0 ~/.gtkrc-2.0-kde4 ~/.kde ~/.kde4
  rm -rf ~/.cache/{kpackage-knshandler,krunner,kscreenlocker_greet,kscreen_osd_service,ksmserver-logout-greeter,ksplash,ksvg-elements,kwin,kwinsession.kcache,plasmashell,plasma-systemmonitor,plasma_theme_default.kcache,plasma_theme_oxygen.kcache} ~/.cache/ksycoca6_*
  rm -f ~/kscreenlocker-*-patched.pkg.tar.zst
  sudo rm -f /etc/pam.d/kde
  kde_removed=1
  fi

  # COSMIC. Haul and SnapPea are kept (built from source, not COSMIC packages).
  cosmic_ok=1
  if ! remove_set $( { pacman -Sgq cosmic 2>/dev/null; printf '%s\n' cosmic-session cosmic-greeter \
        cosmic-icon-theme cosmic-applet-network-plus xdg-desktop-portal-cosmic pop-launcher; } | sort -u ); then
    cosmic_ok=0
    echo "warning: COSMIC package removal failed; check pacman output above" >&2
  fi
  cosmic_pkgs=$REMOVED

  # Dependencies nothing needs any more (repeat: removing one can orphan another)
  # Only after removing COSMIC this run, so a re-run never touches your other orphans
  [[ $cosmic_ok -eq 1 && -n "$cosmic_pkgs" ]] && for _ in 1 2 3; do
    orphans=$(pacman -Qdtq) || break
    sudo pacman -Rns --noconfirm $orphans || break
  done

  # Leftover COSMIC config, state and cache (~/.config.pre-gnome still has the
  # config), the greeter's dinit service and the COSMIC script's session log
  # hook. Same rules as for KDE: only right after COSMIC was removed.
  if [[ $cosmic_ok -eq 1 && -n "$cosmic_pkgs" ]]; then
    rm -rf ~/.config/cosmic ~/.config/cosmic-initial-setup-done ~/.config/cosmic-mimeapps.list \
      ~/.local/state/cosmic ~/.local/state/cosmic-comp ~/.local/state/cosmic-session.log* \
      ~/.local/share/pop-launcher ~/.cache/cosmic-settings ~/.cache/cosmic-store ~/.cache/pop-launcher \
      ~/.config/xdg-desktop-portal/cosmic-portals.conf ~/.config/xdg-desktop-portal/portals.conf.cosmic
    sudo rm -f /etc/dinit.d/cosmic-greeter-daemon /etc/dinit.d/boot.d/cosmic-greeter-daemon \
      /etc/profile.d/cosmic-session-log.sh
    # Network+'s nm-connection-editor shim: nothing left to hand connections to
    grep -qs cosmic-connection-editor /usr/local/bin/nm-connection-editor \
      && sudo rm -f /usr/local/bin/nm-connection-editor
  fi

  if [[ $kde_removed -eq 2 || $cosmic_ok -eq 0 ]]; then old_removed=2; else old_removed=1; fi
fi

# Default file associations. Leftovers from KDE/COSMIC point at apps that are no
# longer installed. mime_default only fills in types with no working default,
# so anything you picked yourself is kept. Runs after the removals above so
# defaults left pointing at removed apps get replaced in the same run.
mime_default org.gnome.Loupe.desktop image/jpeg image/jpg image/pjpeg image/png \
  image/gif image/bmp image/x-bmp image/webp image/tiff image/svg+xml image/svg+xml-compressed \
  image/avif image/heic image/heif image/x-icon image/vnd.microsoft.icon image/jxl \
  image/x-portable-pixmap image/x-portable-graymap image/x-portable-bitmap
mime_default org.gnome.Papers.desktop application/pdf application/x-bzpdf application/x-gzpdf \
  application/postscript image/vnd.djvu application/x-cbz application/x-cbr application/epub+zip
mime_default libreoffice-writer.desktop application/msword application/rtf text/rtf \
  application/vnd.openxmlformats-officedocument.wordprocessingml.document \
  application/vnd.openxmlformats-officedocument.wordprocessingml.template \
  application/vnd.ms-word.document.macroenabled.12 application/vnd.ms-word.template.macroenabled.12 \
  application/vnd.oasis.opendocument.text application/vnd.oasis.opendocument.text-template \
  application/vnd.oasis.opendocument.text-flat-xml application/vnd.wordperfect application/x-doc
mime_default libreoffice-calc.desktop application/vnd.ms-excel \
  application/vnd.openxmlformats-officedocument.spreadsheetml.sheet \
  application/vnd.openxmlformats-officedocument.spreadsheetml.template \
  application/vnd.ms-excel.sheet.macroenabled.12 application/vnd.ms-excel.sheet.binary.macroenabled.12 \
  application/vnd.oasis.opendocument.spreadsheet application/vnd.oasis.opendocument.spreadsheet-template \
  application/vnd.oasis.opendocument.spreadsheet-flat-xml text/csv text/tab-separated-values
mime_default libreoffice-impress.desktop application/vnd.ms-powerpoint \
  application/vnd.openxmlformats-officedocument.presentationml.presentation \
  application/vnd.openxmlformats-officedocument.presentationml.slideshow \
  application/vnd.openxmlformats-officedocument.presentationml.template \
  application/vnd.ms-powerpoint.presentation.macroenabled.12 \
  application/vnd.oasis.opendocument.presentation application/vnd.oasis.opendocument.presentation-template
mime_default libreoffice-draw.desktop application/vnd.oasis.opendocument.graphics \
  application/vnd.visio application/vnd.ms-visio.drawing.main+xml
mime_default libreoffice-math.desktop application/vnd.oasis.opendocument.formula
mime_default org.gnome.TextEditor.desktop text/plain text/markdown text/x-log text/xml \
  application/xml application/json application/x-yaml application/toml text/x-python \
  application/x-shellscript text/x-shellscript text/x-csrc text/x-chdr text/x-c++src text/rust \
  text/css text/javascript application/javascript application/x-zerosize
mime_default brave-origin.desktop text/html application/xhtml+xml x-scheme-handler/http \
  x-scheme-handler/https x-scheme-handler/about x-scheme-handler/unknown
mime_default org.gnome.Nautilus.desktop inode/directory inode/mount-point
mime_default org.gnome.FileRoller.desktop application/zip application/x-zip-compressed \
  application/x-7z-compressed application/x-rar application/vnd.rar application/x-rar-compressed \
  application/x-tar application/x-compressed-tar application/x-bzip-compressed-tar \
  application/x-xz-compressed-tar application/x-zstd-compressed-tar application/gzip \
  application/x-gzip application/x-bzip2 application/x-xz application/zstd
mime_default vlc.desktop video/mp4 video/x-matroska video/webm video/quicktime video/x-msvideo \
  video/avi video/x-avi video/mpeg video/x-mpeg video/x-mpeg2 video/ogg video/3gpp video/3gpp2 \
  video/x-flv video/flv video/x-m4v video/x-ms-wmv video/x-ms-asf video/mp2t video/dv \
  application/x-matroska audio/mpeg audio/x-mp3 audio/mp4 audio/x-m4a audio/aac audio/flac \
  audio/x-flac audio/ogg audio/x-vorbis+ogg audio/opus audio/webm audio/x-wav audio/x-ms-wma \
  audio/mpegurl audio/x-mpegurl audio/x-scpls
echo -e "\n--- Installation & Configuration Complete ---"
if [[ "$old_removed" -eq 0 ]]; then
  echo "Reboot now. You'll land on the tuigreet login screen: pick GNOME (F3), log in, and run this script again to remove KDE and COSMIC."
elif [[ "$old_removed" -eq 2 ]]; then
  echo "KDE or COSMIC packages could not be removed (see pacman errors above); their config was left alone. Fix and run this script again."
else
  echo -e "Note: If the kernel was updated during this process, please reboot.\nOtherwise, just log out and back in to refresh your group permissions."
fi
