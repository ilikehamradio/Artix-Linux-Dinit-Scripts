# COSMIC version of ArtixPlasmaDinitScripts.sh
# Start from the Artix Plasma (or base) dinit ISO. This installs COSMIC, swaps
# SDDM for greetd + cosmic-greeter, then removes KDE/Plasma.
# KDE removal is skipped while you're still logged into Plasma (pulling Plasma
# out from under a running session can kill the terminal mid-pacman). Reboot,
# log into COSMIC, and run this script again to finish. Re-running is safe.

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
# -----------------------------------------------------------------------------

# Bring the system up to date first: installing onto a stale package database
# is a partial upgrade, which Arch-based systems don't support.
sudo pacman -Syu --noconfirm

# COSMIC desktop (from Artix's galaxy repo, no Arch repos needed)
# The whole cosmic group except cosmic-store: Haul replaces it (see below)
pkg_install $(pacman -Sgq cosmic | grep -vx cosmic-store) cosmic-session gnome-keyring

# Back up ~/.config once before COSMIC writes its own settings
[[ -d ~/.config.pre-cosmic ]] || cp -a ~/.config ~/.config.pre-cosmic

# greetd + cosmic-greeter on VT 7
# greetd-dinit conflicts with sddm-dinit (both provide init-displaymanager), and
# --noconfirm answers "no" to removing it, so the install silently fails and the
# machine boots with no display manager. Remove sddm-dinit first.
pacman -Q sddm-dinit &>/dev/null && sudo pacman -Rdd --noconfirm sddm-dinit
pkg_install greetd greetd-dinit cosmic-greeter
if [[ ! -f /etc/dinit.d/greetd ]]; then
  echo "ERROR: greetd-dinit did not install; leaving the current display manager alone." >&2
  exit 1
fi
if ! grep -q 'cosmic-greeter-start' /etc/greetd/config.toml 2>/dev/null; then
  [[ -f /etc/greetd/config.toml ]] && sudo cp /etc/greetd/config.toml /etc/greetd/config.toml.bak
  sudo cp /etc/greetd/cosmic-greeter.toml /etc/greetd/config.toml
fi
grep -q '^vt = 7$' /etc/greetd/config.toml || sudo sed -i 's/^vt = .*/vt = 7/' /etc/greetd/config.toml

# COSMIC's login helper has no dinit service, so add one. Its output goes to
# a log file: without one dinit prints it on the console, so its "failed to
# connect to journald" (no systemd) showed on screen before the login screen.
# Started before greetd so the greeter doesn't wait for it.
put_file --sudo /etc/dinit.d/cosmic-greeter-daemon <<'EOF'
type = process
command = /usr/bin/cosmic-greeter-daemon
depends-on = dbus
before = greetd
logfile = /var/log/dinit/cosmic-greeter-daemon.log
EOF

# The same journald complaint from cosmic-session lands on the screen at
# logout: start-cosmic runs the session through a login shell, so that
# shell sends the session's output to a log file instead (kept under 5 MB).
put_file --sudo /etc/profile.d/cosmic-session-log.sh <<'EOF'
# Send COSMIC's session output to a log instead of the screen (see ArtixCosmicDinitScripts.sh)
case "${BASH_EXECUTION_STRING:-}" in
  *start-cosmic*--in-login-shell*)
    _log="$HOME/.local/state/cosmic-session.log"
    mkdir -p "${_log%/*}"
    [ "$(stat -c %s "$_log" 2>/dev/null || echo 0)" -gt 5000000 ] && mv -f "$_log" "$_log.old"
    exec >>"$_log" 2>&1
    unset _log
    ;;
esac
EOF

# Swap SDDM for greetd at boot (takes effect on reboot)
[[ -e /etc/dinit.d/boot.d/sddm ]] && sudo rm -f /etc/dinit.d/boot.d/sddm
[[ -L /etc/dinit.d/boot.d/greetd ]] || sudo ln -sfn ../greetd /etc/dinit.d/boot.d/greetd
[[ -L /etc/dinit.d/boot.d/cosmic-greeter-daemon ]] || sudo ln -sfn ../cosmic-greeter-daemon /etc/dinit.d/boot.d/cosmic-greeter-daemon
# Old name of the per-user service starter; userspawn replaced it and the
# leftover link makes dinit warn at every boot
[[ -L /etc/dinit.d/boot.d/dinit-user-spawn && ! -e /etc/dinit.d/boot.d/dinit-user-spawn ]] && sudo rm -f /etc/dinit.d/boot.d/dinit-user-spawn

# Num Lock on at boot. cosmic-comp defaults to off. The system-wide default
# covers the login screen (the greeter runs its own cosmic-comp) and new users;
# the per-user file is only written if Settings hasn't already saved a choice.
put_file --sudo --keep /usr/share/cosmic/com.system76.CosmicComp/v1/keyboard_config <<'EOF'
(
    numlock_state: BootOn,
)
EOF
put_file --keep ~/.config/cosmic/com.system76.CosmicComp/v1/keyboard_config <<'EOF'
(
    numlock_state: BootOn,
)
EOF

# Password prompts (pkexec, Haul's updates): cosmic-osd is COSMIC's polkit
# agent. It reaches polkit's helper through a systemd socket, or else runs
# /usr/libexec/polkit-agent-helper-1. Artix has no systemd and keeps the helper
# in /usr/lib/polkit-1, so with no link every pkexec fails with "Not
# authorized. This incident has been reported." without showing a prompt.
[[ -e /usr/libexec/polkit-agent-helper-1 ]] || { sudo mkdir -p /usr/libexec && sudo ln -sfn /usr/lib/polkit-1/polkit-agent-helper-1 /usr/libexec/polkit-agent-helper-1; }

# Unlock gnome-keyring at login so apps like Nextcloud, Brave and gh stay
# signed in after a reboot. Without systemd nothing starts or unlocks the
# keyring under COSMIC: it starts locked the first time an app asks for a
# secret, and the app treats that as being signed out. greetd runs PAM under
# the service named in its config (cosmic-greeter uses "login"), and
# pam_gnome_keyring unlocks the keyring named "login" with your login password.
pkg_install seahorse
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
# PAM alone isn't enough: start-cosmic runs "gnome-keyring-daemon --start" before
# it has a session bus (DBUS_SESSION_BUS_ADDRESS is empty), then makes a private
# one with dbus-run-session. The daemon only takes the bus address on that first
# --start, so it never registers org.freedesktop.secrets and every app sees no
# keyring (gh then reports its stored tokens as invalid). dinit's userspawn
# already runs a user bus at $XDG_RUNTIME_DIR/bus; point the session at it from
# the login shell start-cosmic runs first, so the keyring registers there and
# start-cosmic uses that bus instead of making its own.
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

# Flatpak Framework
pkg_install flatpak
sudo flatpak remote-add --if-not-exists flathub https://flathub.org/repo/flathub.flatpakrepo
# COSMIC Store applets/extras
flatpak remote-add --if-not-exists --user cosmic https://apt.pop-os.org/cosmic/cosmic.flatpakrepo

# Install Flatpaks
flatpak_install com.nomachine.nxplayer com.protonvpn.www.Locale com.vscodium.codium io.github.seadve.Kooha com.etlegacy.ETLegacy com.github.unrud.VideoDownloader it.mijorus.gearlever com.github.tchx84.Flatseal io.dbeaver.DBeaverCommunity com.spotify.Client com.slack.Slack com.nextcloud.desktopclient.nextcloud com.valvesoftware.Steam net.lutris.Lutris org.signal.Signal

# Development SDKs and Native Tools
pkg_install rustup dotnet-sdk-8.0 nodejs lld npm dotnet-sdk-9.0 dotnet-sdk-10.0 aspnet-targeting-pack jdk-openjdk libreoffice-fresh system-config-printer traceroute gparted ntfs-3g unzip sshpass vlc vlc-plugins-extra evince file-roller 7zip unrar

# Haul replaces COSMIC Store: it handles pacman, AUR, Flatpak and AppImages
# (COSMIC Store only does Flatpak here, since there's no PackageKit)
pacman -Q cosmic-store &>/dev/null && sudo pacman -Rs --noconfirm cosmic-store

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

# Launcher: typing "brave" shows a "Brave Search:" web result above the Brave
# app. The web plugin merges every config it finds, so a user config can't drop
# a keyword; instead a user copy of the plugin only takes queries that start
# with one of its other keywords. Brave Search stays on "bs".
web_kws=$(grep -oE 'matches: \[[^]]*\]' /usr/lib/pop-launcher/plugins/web/config.ron 2>/dev/null \
  | grep -oE '"[^"]+"' | tr -d '"' | grep -vx brave | paste -sd'|')
if [[ -n $web_kws ]]; then
  mkdir -p ~/.local/share/pop-launcher/plugins/web
  ln -sfn /usr/lib/pop-launcher/plugins/web/web ~/.local/share/pop-launcher/plugins/web/web
  put_file ~/.local/share/pop-launcher/plugins/web/plugin.ron <<EOF
(
    name: "Web search",
    description: "Syntax: { ddg | google | ... } <keywords>\nExample: ddg how to install Pop!_OS",
    query: (help: "ddg ", priority: High, regex: "^($web_kws)( |\$)"),
    bin: (path: "web"),
    icon: Name("system-search"),
    history: true,
)
EOF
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
# dinit has no systemd-backlight equivalent and COSMIC doesn't restore it, so the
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

# SnapPea screenshot / screen recording tool, built from source.
# Builds upstream main plus the fixes from my fork that are still open as PRs:
#   #50 fix/portal-restart-without-systemd  restart xdg-desktop-portal without systemctl
#   #51 feat/copy-and-save-as-shortcuts     Ctrl+C to copy, Ctrl+S to save as
# A PR upstream has merged is skipped so their version is used; once both are
# merged this is just upstream main. Skipped once SnapPea is installed and set
# as the screenshot portal.
if ! command -v snappea >/dev/null || [[ ! -f ~/.config/xdg-desktop-portal/portals.conf ]]; then
pkg_install base-devel git just jq curl \
  gstreamer gst-plugins-base gst-plugins-good gst-plugins-bad-libs \
  wayland mesa libdrm glib2 gtk3 dbus libxkbcommon ffmpeg tesseract tesseract-data-eng
(
  set -e
  upstream=hojjatabdollahi/snappea
  fork=https://github.com/ilikehamradio/snappea.git
  src=~/.local/src/snappea
  if [[ -d $src/.git ]]; then
    git -C "$src" fetch --quiet origin main
  else
    mkdir -p "$(dirname "$src")"
    git clone --quiet "https://github.com/$upstream.git" "$src"
  fi
  cd "$src"
  git merge --abort 2>/dev/null || true
  git checkout --quiet -B main origin/main
  git reset --quiet --hard origin/main

  for pr in 50:fix/portal-restart-without-systemd 51:feat/copy-and-save-as-shortcuts; do
    num=${pr%%:*} branch=${pr#*:}
    merged=$(curl -fsSL "https://api.github.com/repos/$upstream/pulls/$num" | jq -r .merged) || merged=unknown
    if [[ $merged == true ]]; then
      echo "snappea: PR #$num is merged upstream, using upstream's version"
      continue
    fi
    if ! git fetch --quiet "$fork" "$branch"; then
      echo "warning: snappea: could not fetch $branch from fork, building without it" >&2
      continue
    fi
    # Also a no-op if upstream already has these commits (e.g. API was unreachable)
    if git -c user.name=build -c user.email=build@localhost merge --quiet --no-edit FETCH_HEAD; then
      echo "snappea: applied PR #$num ($branch)"
    else
      git merge --abort
      echo "warning: snappea: $branch no longer merges cleanly with upstream, building without it" >&2
    fi
  done

  just build-release
  sudo just install
  # Make SnapPea the screenshot portal (writes ~/.config/xdg-desktop-portal/cosmic-portals.conf)
  just install-portal
  # Without systemd, start-cosmic never exports XDG_CURRENT_DESKTOP to D-Bus
  # activation, so xdg-desktop-portal starts with no desktop name, skips
  # cosmic-portals.conf and falls back to gtk (no Screenshot backend), and
  # cosmic-screenshot / the Print key fails with PortalNotFound.
  # portals.conf is the fallback the portal reads when no desktop name is set.
  cp ~/.config/xdg-desktop-portal/cosmic-portals.conf ~/.config/xdg-desktop-portal/portals.conf
  # Fix the current session's activation environment too (no-op outside a session)
  dbus-update-activation-environment XDG_CURRENT_DESKTOP=COSMIC XDG_SESSION_DESKTOP=COSMIC \
    XDG_SESSION_TYPE=wayland 2>/dev/null || true
)
(( $? == 0 )) || echo "warning: SnapPea build/install failed; check output above" >&2
fi

# cosmic-applets fixes. Rebuilds the installed version as a pacman package
# with whichever of these the repo version still lacks. A repo update to an
# unpatched version replaces it; re-run the script to patch again.
#
# 1. Battery applet shows a keyboard backlight slider reading "NaN%" on laptops
#    with no kernel kbd_backlight LED (e.g. Acer Nitro: acer_wmi doesn't expose
#    one). UPower reports max brightness 0 and the applet divides by it. Fixed
#    upstream in pop-os/cosmic-applets#1640 (a4459afc), after epoch-1.12.0.
#    Wanted on machines without a keyboard backlight; harmless on the rest.
# 2. Network applet can't answer a VPN's MFA prompt (OpenVPN "type p for a
#    push or enter your one-time code"): the box has no label and keeps coming
#    back. NetworkManager's hints for it are "x-vpn-message:<text>" and
#    "x-dynamic-challenge[-echo]:<secret name>"; the applet replied using the
#    whole hint as the secret's name, so the plugin never got an answer.
#    The fix also asks in a dialog of its own (zenity) instead of a box inside
#    the applet; without zenity it falls back to that box.
applets_need=
# Our build with the VPN fix has this string in the binary
grep -aq 'x-dynamic-challenge-echo:' /usr/bin/cosmic-applets 2>/dev/null || applets_need=vpn
if ! compgen -G '/sys/class/leds/*kbd_backlight*' >/dev/null &&
   ! pacman -Qi cosmic-applets | grep -q '^Validated By *: None'; then
  applets_need=kbd
fi
if [[ -n $applets_need ]]; then
(
  set -e
  ver=$(pacman -Q cosmic-applets | awk '{print $2}')   # e.g. 1:1.12.0-1
  epoch=${ver%%:*} rest=${ver#*:} pkgver=${rest%-*} pkgrel=${rest##*-}
  tag=epoch-$pkgver
  build=$(mktemp -d)
  trap 'rm -rf "$build"' EXIT
  cat > "$build/cosmic-applets-vpn-challenge.patch" <<'EOF'
diff --git a/cosmic-applet-network/src/app.rs b/cosmic-applet-network/src/app.rs
index e9f3f38..2ada5b5 100644
--- a/cosmic-applet-network/src/app.rs
+++ b/cosmic-applet-network/src/app.rs
@@ -312,7 +312,13 @@ pub enum NmAgentEvent {
 pub enum AgentSetting {
     WifiPsk { ssid: String },
     WifiEap,
-    Vpn { secret_keys: Vec<String> },
+    Vpn {
+        secret_keys: Vec<String>,
+        /// Text the VPN plugin wants shown with the prompt (e.g. an MFA challenge)
+        message: Option<String>,
+        /// The answer is not secret and may be shown while typing
+        echo: bool,
+    },
     Other,
 }
 
@@ -997,13 +1003,42 @@ fn secret_agent_task(
     }))
 }
 
+/// Splits NetworkManager's VPN hints into the secret names to reply with, the
+/// plugin's message, and whether the answer may be echoed. Besides plain
+/// secret names (`password`), plugins send `x-vpn-message:<text>` and, for an
+/// MFA challenge, `x-dynamic-challenge[-echo]:<secret name>`. Replying under
+/// the raw hint makes the plugin ask again forever.
+fn parse_vpn_hints(hints: &[String]) -> (Vec<String>, Option<String>, bool) {
+    let mut keys = Vec::new();
+    let mut message = None;
+    let mut echo = false;
+    for hint in hints {
+        if let Some(text) = hint.strip_prefix("x-vpn-message:") {
+            message = Some(text.to_owned());
+        } else if let Some(key) = hint.strip_prefix("x-dynamic-challenge-echo:") {
+            keys.push(key.to_owned());
+            echo = true;
+        } else if let Some(key) = hint.strip_prefix("x-dynamic-challenge:") {
+            keys.push(key.to_owned());
+        } else {
+            keys.push(hint.clone());
+        }
+    }
+    (keys, message, echo)
+}
+
 fn secret_request_to_event(req: SecretRequest) -> NmAgentEvent {
     let setting = match req.setting {
         SecretSetting::WifiPsk { ssid } => AgentSetting::WifiPsk { ssid },
         SecretSetting::WifiEap { .. } => AgentSetting::WifiEap,
-        SecretSetting::Vpn { .. } => AgentSetting::Vpn {
-            secret_keys: req.hints.clone(),
-        },
+        SecretSetting::Vpn { .. } => {
+            let (secret_keys, message, echo) = parse_vpn_hints(&req.hints);
+            AgentSetting::Vpn {
+                secret_keys,
+                message,
+                echo,
+            }
+        }
         _ => AgentSetting::Other,
     };
 
@@ -1027,6 +1062,38 @@ fn release_responder(responder: SecretResponderHandle) -> Task<cosmic::Action<Me
     })
 }
 
+/// How the standalone VPN prompt dialog ended.
+#[derive(Debug, Clone, Copy)]
+pub enum VpnDialogResult {
+    /// The request carries the answer in `password`
+    Answered,
+    Cancelled,
+    /// No dialog could be shown: prompt inline in the applet instead
+    Unavailable,
+}
+
+/// Asks for a VPN secret (password or MFA answer) in a `zenity` dialog.
+async fn vpn_prompt_dialog(mut request: RequestedVpn) -> Message {
+    let mut cmd = std::process::Command::new("zenity");
+    cmd.args(["--entry", "--title", "VPN", "--timeout", "180", "--text"])
+        .arg(request.description.as_deref().unwrap_or("VPN"));
+    if request.password_hidden {
+        cmd.arg("--hide-text");
+    }
+    let result = match tokio::task::spawn_blocking(move || cmd.output()).await {
+        Ok(Ok(output)) if output.status.success() => {
+            let answer = String::from_utf8_lossy(&output.stdout);
+            request.password = SecureString::from(answer.trim_end_matches('\n').to_owned());
+            VpnDialogResult::Answered
+        }
+        // Closed, cancelled or timed out
+        Ok(Ok(_)) => VpnDialogResult::Cancelled,
+        // zenity is missing or could not start
+        _ => VpnDialogResult::Unavailable,
+    };
+    Message::VpnDialog(request, result)
+}
+
 #[derive(Debug, Clone)]
 pub(crate) enum Message {
     TogglePopup,
@@ -1080,6 +1147,8 @@ pub(crate) enum Message {
     Refresh,
     ToggleVPNPasswordVisibility,
     ConnectVPNWithPassword,
+    /// The answer from the VPN prompt dialog
+    VpnDialog(RequestedVpn, VpnDialogResult),
     VPNPasswordUpdate(SecureString),
     CancelVPNConnection,
     /// Selects a device to display connections from
@@ -1504,7 +1573,7 @@ impl cosmic::Application for CosmicNetworkApplet {
                         .known_vpns
                         .contains_key(connection_uuid.as_str());
 
-                    let mut consumed = false;
+                    let consumed = false;
 
                     if let Some(state) = self.new_connection.as_mut() {
                         match state {
@@ -1536,19 +1605,30 @@ impl cosmic::Application for CosmicNetworkApplet {
                             }
                         }
                     } else if known_vpn {
-                        let secret_keys = match &setting {
-                            AgentSetting::Vpn { secret_keys } => secret_keys.clone(),
-                            _ => Vec::new(),
+                        let (secret_keys, message, echo) = match &setting {
+                            AgentSetting::Vpn {
+                                secret_keys,
+                                message,
+                                echo,
+                            } => (secret_keys.clone(), message.clone(), *echo),
+                            _ => (Vec::new(), None, false),
                         };
-                        self.nm_state.requested_vpn = Some(RequestedVpn {
+                        // Show the plugin's message (the MFA challenge) under the name
+                        let description = match (description, message) {
+                            (Some(name), Some(message)) => Some(format!("{name}\n{message}")),
+                            (name, message) => name.or(message),
+                        };
+                        let request = RequestedVpn {
                             uuid: connection_uuid.into(),
                             description,
                             password: SecureString::from(String::new()),
-                            password_hidden: true,
+                            password_hidden: !echo,
                             responder: responder.clone(),
                             secret_keys,
-                        });
-                        consumed = true;
+                        };
+                        // Ask in a dialog of its own, so the prompt shows without
+                        // the applet being open
+                        return Task::future(vpn_prompt_dialog(request)).map(cosmic::Action::App);
                     }
 
                     // The applet's Wi-Fi flow re-issues the password through
@@ -1610,6 +1690,18 @@ impl cosmic::Application for CosmicNetworkApplet {
                     requested_vpn.password = secure_string;
                 }
             }
+            Message::VpnDialog(request, result) => {
+                self.nm_state.requested_vpn = Some(request);
+                match result {
+                    VpnDialogResult::Answered => {
+                        return self.update(Message::ConnectVPNWithPassword);
+                    }
+                    VpnDialogResult::Cancelled => {
+                        return self.update(Message::CancelVPNConnection);
+                    }
+                    VpnDialogResult::Unavailable => {}
+                }
+            }
             Message::CancelVPNConnection => {
                 if let Some(req) = self.nm_state.requested_vpn.take() {
                     return Task::future(async move {
EOF
  git clone --quiet --depth 1 --branch "$tag" https://github.com/pop-os/cosmic-applets.git "$build/check"
  kbd_fix=1 vpn_fix=1
  grep -q 'max_kbd_brightness.filter(|&max| max > 0)' "$build/check/cosmic-applet-battery/src/app.rs" && kbd_fix=0
  if grep -q 'x-dynamic-challenge' "$build/check/cosmic-applet-network/src/app.rs"; then
    vpn_fix=0
  elif ! git -C "$build/check" apply --check "$build/cosmic-applets-vpn-challenge.patch" 2>/dev/null; then
    echo "warning: cosmic-applets VPN MFA prompt fix doesn't apply to $tag; skipped" >&2
    vpn_fix=0
  fi
  if (( !vpn_fix )) && { (( !kbd_fix )) || [[ $applets_need != kbd ]]; }; then
    echo "cosmic-applets $tag needs no rebuild"
    exit 0
  fi
  pkg_install base-devel git just rustup clang mold
  pkg_install zenity   # the VPN prompt dialog
  # Keep the repo package's runtime deps (Artix: libelogind, not systemd-libs)
  deps=$(LC_ALL=C pacman -Qi cosmic-applets | sed -n 's/^Depends On *: //p')

  # Same as Arch's PKGBUILD, plus the fixes in prepare()
  cat > "$build/PKGBUILD" <<EOF
pkgname=cosmic-applets
pkgver=$pkgver
pkgrel=$pkgrel
epoch=$epoch
pkgdesc='Applets for COSMIC Panel'
arch=(x86_64)
url=https://github.com/pop-os/cosmic-applets
license=(GPL-3.0-only)
groups=(cosmic)
depends=($deps)
makedepends=(cargo clang git just mold)
source=(git+https://github.com/pop-os/cosmic-applets.git#tag=$tag
        cosmic-applets-vpn-challenge.patch)
b2sums=(SKIP SKIP)
_kbd_fix=$kbd_fix
_vpn_fix=$vpn_fix
EOF
  cat >> "$build/PKGBUILD" <<'EOF'

prepare() {
  cd cosmic-applets
  if (( _kbd_fix )); then
    local app=cosmic-applet-battery/src/app.rs
    # Hide the slider, and don't pick the keyboard icon, when max brightness is 0.
    # The upstream diff doesn't apply to 1.12.0 (older nested if), so sed it:
    # works on both forms.
    sed -i \
      -e 's/\(if let Some(max_kbd_brightness) = self\.max_kbd_brightness\)\( {\)\{0,1\}$/\1.filter(|\&max| max > 0)\2/' \
      -e 's/} else if self\.kbd_brightness\.is_some() {$/} else if self.kbd_brightness.is_some() \&\& self.max_kbd_brightness.is_some_and(|max| max > 0) {/' \
      "$app"
    grep -q 'max_kbd_brightness.filter(|&max| max > 0)' "$app"
    grep -q 'is_some_and(|max| max > 0)' "$app"
  fi
  if (( _vpn_fix )); then
    patch -Np1 -i ../cosmic-applets-vpn-challenge.patch
  fi
  cargo fetch --locked
  sed 's/lto = "fat"/lto = "thin"/' -i Cargo.toml
}

build() {
  cd cosmic-applets
  RUSTFLAGS+=" -C link-arg=-fuse-ld=mold"
  just build-release --frozen
}

package() {
  cd cosmic-applets
  just rootdir="${pkgdir}" install
}
EOF
  cd "$build"
  makepkg -s --noconfirm
  sudo pacman -U --noconfirm "$build"/cosmic-applets-[0-9]*.pkg.tar.*
  # Restart the panel applets so the fixes show without logging out
  # The panel starts them as plain "cosmic-applet-*" (no path); it respawns them
  pkill '^cosmic-applet-' 2>/dev/null || true
)
# Checked on its own line: "( ... ) || ..." would switch off set -e inside
(( $? == 0 )) || echo "warning: cosmic-applets fixes failed; check output above" >&2
fi

# Login screen ignores Enter (and Backspace) with two or more monitors: the
# greeter hands keyboard focus to a menu surface instead of the password box,
# and its fallback key handler only types characters. You had to click the eye
# icon before Enter worked. pop-os/cosmic-greeter#589.
# Rebuild the installed version as a pacman package with the fix, the same way
# Arch/Artix build it (PAM revert, thin LTO, no systemd units). Skipped once our
# patched build is installed, or when the repo version already has the fix. A
# repo update replaces it; re-run the script to patch again.
if ! pacman -Qi cosmic-greeter | grep -q '^Validated By *: None'; then
(
  set -e
  ver=$(pacman -Q cosmic-greeter | awk '{print $2}')   # e.g. 1:1.12.0-1
  epoch=${ver%%:*} rest=${ver#*:} pkgver=${rest%-*} pkgrel=${rest##*-}
  tag=epoch-$pkgver
  build=$(mktemp -d)
  trap 'rm -rf "$build"' EXIT
  cat > "$build/cosmic-greeter-enter-fix.patch" <<'EOF'
diff --git a/src/common.rs b/src/common.rs
index 0a768cf..a1b92f3 100644
--- a/src/common.rs
+++ b/src/common.rs
@@ -2,7 +2,7 @@ use cosmic::app::{Core, Task};
 use cosmic::iced::core::SmolStr;
 use cosmic::iced::event::wayland::{Event as WaylandEvent, OutputEvent, SessionLockEvent};
 use cosmic::iced::event::{self};
-use cosmic::iced::keyboard::{Event as KeyEvent, Key, Modifiers};
+use cosmic::iced::keyboard::{Event as KeyEvent, Key, Modifiers, key::Named};
 use cosmic::iced::platform_specific::shell::commands::blur::blur;
 use cosmic::iced::runtime::core::window::Id as SurfaceId;
 use cosmic::iced::runtime::platform_specific::wayland::CornerRadius;
@@ -265,16 +265,23 @@ impl<M: From<Message> + Send + 'static> Common<M> {
                 }
             }
             Message::Key(modifiers, key, text) => {
-                // Uncaptured keys with only shift modifiers go to the password box
+                // Uncaptured keys with only shift modifiers go to the password box.
+                // With several outputs, keyboard focus can end up on a surface
+                // without the text input (pop-os/cosmic-greeter#589), so editing
+                // keys are handled here too; Enter is handled by the app, see
+                // `fallback_submit`.
+                let is_backspace = matches!(key, Key::Named(Named::Backspace));
                 if !modifiers.logo()
                     && !modifiers.control()
                     && !modifiers.alt()
-                    && matches!(key, Key::Character(_))
+                    && (matches!(key, Key::Character(_)) || is_backspace)
                 {
-                    if let Some(text) = text
-                        && let Some((_, _, Some(value))) = &mut self.prompt_opt
-                    {
-                        value.push_str(&text);
+                    if let Some((_, _, Some(value))) = &mut self.prompt_opt {
+                        if is_backspace {
+                            value.pop();
+                        } else if let Some(text) = text {
+                            value.push_str(&text);
+                        }
                     }
 
                     if let Some(surface_id) = self.active_surface_id_opt
@@ -487,6 +494,24 @@ impl<M: From<Message> + Send + 'static> Common<M> {
 }
 
 impl<M> Common<M> {
+    /// The password to submit when Enter reaches the app uncaptured: the
+    /// text input didn't have keyboard focus (another output's surface did,
+    /// pop-os/cosmic-greeter#589), so its `on_submit` never ran. `None` for
+    /// any other message, or when there is no text prompt.
+    pub fn fallback_submit(&self, message: &Message) -> Option<String> {
+        match message {
+            Message::Key(modifiers, Key::Named(Named::Enter), _)
+                if !modifiers.logo() && !modifiers.control() && !modifiers.alt() =>
+            {
+                match &self.prompt_opt {
+                    Some((_, _, Some(value))) => Some(value.clone()),
+                    _ => None,
+                }
+            }
+            _ => None,
+        }
+    }
+
     fn update_battery(&mut self, mut percent: f64, on_battery: bool) {
         percent = percent.clamp(0.0, 100.0);
         self.on_battery = on_battery;
diff --git a/src/greeter.rs b/src/greeter.rs
index 2ca3ff2..a7b172c 100644
--- a/src/greeter.rs
+++ b/src/greeter.rs
@@ -1237,6 +1237,12 @@ impl cosmic::Application for App {
                     self.send_request(Request::PostAuthMessageResponse { response: None });
                 }
 
+                // Enter the password box didn't get: submit as its on_submit would
+                if !self.authenticating
+                    && let Some(value) = self.common.fallback_submit(&common_message)
+                {
+                    return self.update(Message::Auth(Some(value)));
+                }
                 return self.common.update(common_message);
             }
             Message::OutputEvent(output_event, output) => {
diff --git a/src/locker.rs b/src/locker.rs
index 23f538c..14e951d 100644
--- a/src/locker.rs
+++ b/src/locker.rs
@@ -746,6 +746,12 @@ impl cosmic::Application for App {
                     self.authenticating = false;
                     self.common.prompt_opt = None;
                 }
+                // Enter the password box didn't get: submit as its on_submit would
+                if !self.authenticating
+                    && let Some(value) = self.common.fallback_submit(&common_message)
+                {
+                    return self.update(Message::Submit(value));
+                }
                 return self.common.update(common_message);
             }
             Message::OutputEvent(output_event, output) => {
EOF
  GIT_LFS_SKIP_SMUDGE=1 git clone --quiet --depth 1 --branch "$tag" \
    https://github.com/pop-os/cosmic-greeter.git "$build/check"
  if git -C "$build/check" apply -R --check "$build/cosmic-greeter-enter-fix.patch" 2>/dev/null; then
    echo "cosmic-greeter $tag already has the Enter key fix"
    exit 0
  elif ! git -C "$build/check" apply --check "$build/cosmic-greeter-enter-fix.patch" 2>/dev/null; then
    echo "warning: cosmic-greeter Enter key fix doesn't apply to $tag; skipped (see pop-os/cosmic-greeter#589)" >&2
    exit 0
  fi
  pkg_install base-devel git git-lfs just rustup clang lld
  # Keep the repo package's runtime deps
  deps=$(LC_ALL=C pacman -Qi cosmic-greeter | sed -n 's/^Depends On *: //p')

  cat > "$build/PKGBUILD" <<EOF
pkgname=cosmic-greeter
pkgver=$pkgver
pkgrel=$pkgrel
epoch=$epoch
pkgdesc='COSMIC greeter for greetd'
arch=(x86_64)
url=https://github.com/pop-os/cosmic-greeter
license=(GPL-3.0-only)
groups=(cosmic)
depends=($deps)
makedepends=(cargo clang git git-lfs just lld)
backup=(etc/greetd/cosmic-greeter.toml)
source=(git+https://github.com/pop-os/cosmic-greeter.git#tag=$tag
        cosmic-greeter-enter-fix.patch)
b2sums=(SKIP SKIP)
EOF
  cat >> "$build/PKGBUILD" <<'EOF'

prepare() {
  cd cosmic-greeter
  git lfs install --local
  git remote add network-origin "${url}"
  git lfs fetch network-origin
  git lfs checkout
  # Same as Arch/Artix: PAM service "login" instead of a custom one
  git revert -n ef1253aa2393666bb2a0b0132b722f51ec7ebbf3
  cargo fetch --locked
  grep -q '^\[profile\.release\]' Cargo.toml || printf '\n[profile.release]\nlto = "thin"\n' >> Cargo.toml
  patch -Np1 -i ../cosmic-greeter-enter-fix.patch
}

build() {
  cd cosmic-greeter
  RUSTFLAGS+=" -C link-arg=-fuse-ld=lld"
  just build-release --frozen
}

package() {
  cd cosmic-greeter
  just rootdir="${pkgdir}" install
  install -Dm 644 cosmic-greeter.toml -t "${pkgdir}"/etc/greetd/
}
EOF
  cd "$build"
  makepkg -s --noconfirm
  sudo pacman -U --noconfirm "$build"/cosmic-greeter-[0-9]*.pkg.tar.*
  echo "cosmic-greeter Enter key fix installed; it takes effect at the next login screen"
)
(( $? == 0 )) || echo "warning: cosmic-greeter Enter key fix failed; check output above" >&2
fi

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

# Dock: swap COSMIC's default Firefox pin for the system's default browser.
# Uses the default from xdg-settings, else the first installed of the browsers
# this script installs. A dock that no longer pins Firefox is left alone.
browser=$(xdg-settings get default-web-browser 2>/dev/null)
if [[ -z $browser ]]; then
  for b in brave-origin.desktop; do
    for d in /usr/share/applications /var/lib/flatpak/exports/share/applications; do
      [[ -f $d/$b ]] && { browser=$b; break 2; }
    done
  done
  [[ -n $browser ]] && xdg-settings set default-web-browser "$browser"
fi
browser=${browser%.desktop}
fav=~/.config/cosmic/com.system76.CosmicAppList/v1/favorites
if [[ -n $browser && $browser != firefox ]]; then
  mkdir -p "$(dirname "$fav")"
  [[ -f $fav ]] || cp /usr/share/cosmic/com.system76.CosmicAppList/v1/favorites "$fav"
  sed -i "s/\"firefox\"/\"$browser\"/" "$fav"
fi

#hard limits for gaming
sudo grep -q "^$USER[[:space:]]\+hard[[:space:]]\+nofile[[:space:]]\+524288$" /etc/security/limits.conf || echo "$USER hard nofile 524288" | sudo tee -a /etc/security/limits.conf >/dev/null

#flatpak steam symlink
mkdir -p ~/Games/Steam
[[ -L ~/Games/Steam/common ]] || ln -sfn ~/.var/app/com.valvesoftware.Steam/.steam/steam/steamapps/common ~/Games/Steam

for grp in dialout uucp; do getent group "$grp" >/dev/null || sudo groupadd "$grp"; done
add_groups dialout uucp

# Remove KDE / Plasma
# Only runs from outside a Plasma session. Each list keeps only what's installed,
# so a missing package doesn't abort the whole removal.
if [[ "${XDG_CURRENT_DESKTOP:-}" == *KDE* ]]; then
  echo -e "\n*** Still in Plasma: skipped KDE removal. Reboot, log into COSMIC, and run this script again. ***"
  kde_removed=0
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

  # Leftover KDE config, data and cache (~/.config.pre-cosmic still has the config).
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
fi

# Default file associations. Leftovers from KDE/LXQt point at apps that are no
# longer installed. mime_default only fills in types with no working default,
# so anything you picked yourself is kept. Runs after the KDE removal above so
# defaults left pointing at removed KDE apps get replaced in the same run.
mime_default com.system76.CosmicViewer.desktop image/jpeg image/jpg image/pjpeg image/png \
  image/gif image/bmp image/x-bmp image/webp image/tiff image/svg+xml image/svg+xml-compressed \
  image/avif image/heic image/heif image/x-icon image/vnd.microsoft.icon image/jxl \
  image/x-portable-pixmap image/x-portable-graymap image/x-portable-bitmap
mime_default org.gnome.Evince.desktop application/pdf application/x-bzpdf application/x-gzpdf \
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
mime_default com.system76.CosmicEdit.desktop text/plain text/markdown text/x-log text/xml \
  application/xml application/json application/x-yaml application/toml text/x-python \
  application/x-shellscript text/x-shellscript text/x-csrc text/x-chdr text/x-c++src text/rust \
  text/css text/javascript application/javascript application/x-zerosize
mime_default brave-origin.desktop text/html application/xhtml+xml x-scheme-handler/http \
  x-scheme-handler/https x-scheme-handler/about x-scheme-handler/unknown
mime_default com.system76.CosmicFiles.desktop inode/directory inode/mount-point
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
if [[ "$kde_removed" -eq 0 ]]; then
  echo "Reboot now. You'll land on the COSMIC greeter. Log in and run this script again to remove KDE."
elif [[ "$kde_removed" -eq 2 ]]; then
  echo "KDE packages could not be removed (see pacman errors above); KDE config was left alone. Fix and run this script again."
else
  echo -e "Note: If the kernel was updated during this process, please reboot.\nOtherwise, just log out and back in to refresh your group permissions."
fi
