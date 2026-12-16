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

# SDDM display manager, started at boot
# Install explicitly instead of relying on the ISO, and take over from greetd if
# the COSMIC or GNOME script was run before (only one display manager can own the VT).
# sddm-dinit conflicts with greetd-dinit and gdm-dinit, and --noconfirm would
# refuse to swap them.
sudo rm -f /etc/dinit.d/boot.d/greetd /etc/dinit.d/boot.d/cosmic-greeter-daemon /etc/dinit.d/boot.d/gdm
for p in greetd-dinit gdm-dinit; do pacman -Q "$p" &>/dev/null && sudo pacman -Rdd --noconfirm "$p"; done
pkg_install sddm sddm-dinit
[[ -e /etc/dinit.d/boot.d/sddm ]] || sudo dinitctl enable sddm

# --- Plasma itself -------------------------------------------------------------
# The Plasma ISO ships these, but the COSMIC script removes all of KDE, so put
# back the desktop, its everyday apps and the pieces that tie GTK apps, Wi-Fi,
# the wallet and the screen setup into Plasma.
pkg_install plasma dolphin konsole kate ark okular gwenview kcalc filelight spectacle \
  kwalletmanager kwallet-pam kde-gtk-config breeze-gtk sddm-kcm plasma-nm print-manager \
  xdg-desktop-portal-kde xdg-desktop-portal-gtk ffmpegthumbs kdegraphics-thumbnailers \
  artix-sddm-theme artix-plasma-splash

# --- Remove every trace of COSMIC ----------------------------------------------
# Undoes what ArtixCosmicDinitScripts.sh set up. Each step only acts on what's
# there, so this is a no-op on a machine that never had COSMIC.
in_cosmic=0
[[ "${XDG_CURRENT_DESKTOP:-}" == *COSMIC* ]] && in_cosmic=1
in_gnome=0
[[ "${XDG_CURRENT_DESKTOP:-}" == *GNOME* ]] && in_gnome=1

# Login screen leftovers (greetd's own service went with the SDDM swap above)
sudo rm -f /etc/dinit.d/cosmic-greeter-daemon /var/log/dinit/cosmic-greeter-daemon.log
sudo rm -f /etc/profile.d/cosmic-session-log.sh /etc/profile.d/dbus-user-bus.sh
sudo rm -f /usr/local/bin/nm-connection-editor   # Network+ editor shim

# polkit helper link COSMIC's agent needed (only ours: no package owns it)
if [[ -L /usr/libexec/polkit-agent-helper-1 ]] && ! pacman -Qo /usr/libexec/polkit-agent-helper-1 &>/dev/null; then
  sudo rm -f /usr/libexec/polkit-agent-helper-1
fi

# Network+ connection editor copied in by hand before it was packaged
for f in /usr/bin/cosmic-connection-editor /usr/share/applications/io.github.ilikehamradio.CosmicConnectionEditor.desktop; do
  [[ -e $f ]] && ! pacman -Qo "$f" &>/dev/null && sudo rm -f "$f"
done

# pam_gnome_keyring lines the COSMIC script added for greetd's login service.
# KWallet unlocks through kwallet-pam under SDDM instead.
for pam in /etc/pam.d/login /etc/pam.d/greetd; do
  [[ -f $pam ]] || continue
  if grep -qxE 'auth       optional     pam_gnome_keyring\.so|session    optional     pam_gnome_keyring\.so auto_start|password   optional     pam_gnome_keyring\.so' "$pam"; then
    sudo sed -i -E '/^(auth       optional     pam_gnome_keyring\.so|session    optional     pam_gnome_keyring\.so auto_start|password   optional     pam_gnome_keyring\.so)$/d' "$pam"
    echo "removed pam_gnome_keyring from $pam"
  fi
  # The script's backup is now redundant
  [[ -f $pam.bak ]] && sudo cmp -s "$pam" "$pam.bak" && sudo rm -f "$pam.bak"
done

# Network manager: drop the stale VPN prompt fields COSMIC's applet stored,
# which make NetworkManager reuse an old MFA challenge and fail the login
if sudo grep -qsE '^x-(vpn-message|dynamic-challenge)' /etc/NetworkManager/system-connections/*.nmconnection; then
  sudo sed -i -E '/^x-(vpn-message|dynamic-challenge)/d' /etc/NetworkManager/system-connections/*.nmconnection
  sudo nmcli connection reload
fi

# SnapPea (installed with "just install", so no package tracks it)
if [[ -x /usr/bin/snappea || -f /usr/share/applications/io.github.hojjatabdollahi.snappea.desktop ]]; then
  sudo rm -f /usr/bin/snappea /usr/bin/snappea-edit \
    /usr/share/applications/io.github.hojjatabdollahi.snappea{,.edit}.desktop \
    /usr/share/metainfo/io.github.hojjatabdollahi.snappea.metainfo.xml \
    /usr/share/icons/hicolor/scalable/apps/io.github.hojjatabdollahi.snappea.svg \
    /usr/share/xdg-desktop-portal/portals/snappea.portal \
    /usr/share/dbus-1/services/io.github.hojjatabdollahi.snappea.service
  if [[ -d ~/.local/src/snappea/snappea/data/icons/scalable/actions ]]; then
    for f in ~/.local/src/snappea/snappea/data/icons/scalable/actions/*.svg; do
      sudo rm -f "/usr/share/icons/hicolor/scalable/actions/${f##*/}"
    done
  fi
  sudo gtk-update-icon-cache -q -t /usr/share/icons/hicolor 2>/dev/null
  sudo update-desktop-database -q /usr/share/applications 2>/dev/null
  echo "removed SnapPea"
fi
rm -rf ~/.local/src/snappea
rmdir ~/.local/src 2>/dev/null

# Portal config SnapPea wrote. portals.conf was a copy of cosmic-portals.conf;
# left in place it makes the portal skip KDE's file pickers and screenshots.
rm -f ~/.config/xdg-desktop-portal/cosmic-portals.conf
grep -qs 'default=cosmic' ~/.config/xdg-desktop-portal/portals.conf && rm -f ~/.config/xdg-desktop-portal/portals.conf
rmdir ~/.config/xdg-desktop-portal 2>/dev/null

# COSMIC's Flatpak remote and anything installed from it
if flatpak remotes --user --columns=name 2>/dev/null | grep -qx cosmic; then
  cosmic_apps=$(flatpak list --user --app --columns=application,origin 2>/dev/null | awk '$2 == "cosmic" { print $1 }')
  [[ -n $cosmic_apps ]] && flatpak uninstall --user -y --noninteractive $cosmic_apps
  flatpak remote-delete --user --force cosmic
fi

# GTK theme files COSMIC generated. They override Breeze's colors in every GTK
# app; Plasma's GTK settings module writes its own on the next login.
for f in ~/.config/gtk-3.0/gtk.css ~/.config/gtk-3.0/gtk-dark.css ~/.config/gtk-4.0/gtk.css ~/.config/gtk-4.0/gtk-dark.css; do
  [[ "$(head -1 "$f" 2>/dev/null)" == '/* GENERATED BY COSMIC */' ]] && rm -f "$f"
done
rm -rf ~/.config/gtk-4.0/cosmic

# File associations pointing at COSMIC apps (KDE defaults are set further down)
rm -f ~/.config/cosmic-mimeapps.list
if grep -qs 'com\.system76\.Cosmic' ~/.config/mimeapps.list; then
  sed -i -E 's/com\.system76\.Cosmic[A-Za-z]*\.desktop;?//g; /^[^=[]+=$/d' ~/.config/mimeapps.list
fi

# COSMIC config, state, data and cache (panel, dock, theme, session log, launcher)
rm -rf ~/.config/cosmic ~/.config/cosmic-initial-setup-done \
  ~/.local/state/cosmic ~/.local/state/cosmic-comp ~/.local/state/cosmic-session.log* \
  ~/.local/share/cosmic ~/.local/share/pop-launcher ~/.cache/cosmic-*

# --- Remove GNOME --------------------------------------------------------------
# Undoes ArtixGnomeDinitScripts.sh. Before COSMIC's packages below: tuigreet
# needs greetd, which that step removes. Skipped while logged into GNOME, for
# the same reason as COSMIC. Kept: gnome-boxes (installed further down), and
# anything a package outside GNOME still needs.
gnome_removed=0
if (( ! in_gnome )); then
  pacman -Q gnome-boxes &>/dev/null && sudo pacman -D --asexplicit gnome-boxes >/dev/null
  if remove_set $( { pacman -Sgq gnome gnome-extra 2>/dev/null; printf '%s\n' gnome-session-sysvinit gnome-shell \
        mutter gnome-shell-extensions gnome-tweaks gnome-browser-connector extension-manager esettingsd \
        greetd-tuigreet gdm gdm-dinit; } | sort -u | grep -vx gnome-boxes ); then
    if [[ -n $REMOVED ]]; then
      for _ in 1 2 3; do
        orphans=$(pacman -Qdtq) || break
        sudo pacman -Rns --noconfirm $orphans || break
      done
      # GNOME Shell extensions, the Files shred script, tuigreet's memory, the
      # COSMIC portal config the GNOME script moved aside
      rm -rf ~/.local/share/gnome-shell ~/.local/share/nautilus
      rm -f ~/.config/xdg-desktop-portal/portals.conf.cosmic
      sudo rm -rf /var/cache/tuigreet
      gnome_removed=1
    fi
  else
    echo "warning: GNOME package removal failed; check pacman output above" >&2
  fi
  # esettingsd replaced blocaled; put it back for locale and keyboard settings
  [[ " $REMOVED " == *" esettingsd "* ]] && ! pacman -Q esettingsd &>/dev/null && pkg_install blocaled
fi

# Packages: after Plasma is installed above, so -s never takes a library KDE
# still needs. Skipped while logged into COSMIC (or GNOME, which logs in through
# the same greetd): pulling the desktop out from under its own session crashes
# it halfway through.
# gnome-keyring goes too: under Plasma, KWallet is the secret store, and two
# services claiming org.freedesktop.secrets fight over it. Its data in
# ~/.local/share/keyrings is kept.
cosmic_removed=0
if (( in_cosmic || in_gnome )); then
  echo -e "\n*** Still in ${XDG_CURRENT_DESKTOP}: skipped removing COSMIC/GNOME packages. Reboot, log into Plasma, and run this script again. ***"
else
  cosmic_pkgs=$( { pacman -Qqg cosmic 2>/dev/null; \
    printf '%s\n' cosmic-session cosmic-greeter greetd greetd-agreety greetd-dinit pop-launcher \
      xdg-desktop-portal-cosmic cosmic-applet-network-plus gnome-keyring seahorse; } \
    | sort -u | while read -r p; do pacman -Q "$p" &>/dev/null && echo "$p"; done )
  if [[ -n $cosmic_pkgs ]]; then
    if ! sudo pacman -Rns --noconfirm $cosmic_pkgs; then
      # Something else needs one of them: remove the rest one by one
      for p in $cosmic_pkgs; do
        pacman -Q "$p" &>/dev/null || continue
        sudo pacman -Rns --noconfirm "$p" || echo "warning: kept $p (something else needs it)" >&2
      done
    fi
    # Dependencies only COSMIC used (repeat: removing one can orphan another)
    for _ in 1 2 3; do
      orphans=$(pacman -Qdtq) || break
      sudo pacman -Rns --noconfirm $orphans || break
    done
    cosmic_removed=1
  fi
  # Config greetd left behind (pacman keeps edited files as .pacsave)
  pacman -Q greetd &>/dev/null || sudo rm -rf /etc/greetd
fi

# KDE config the COSMIC script deleted: put back what it backed up in
# ~/.config.pre-cosmic. Only files that are missing now, so anything Plasma has
# written since is kept. (Its KDE data in ~/.local/share had no backup, so the
# wallet starts fresh: name it "kdewallet", use your login password and
# Blowfish, and kwallet-pam opens it at login.)
if [[ -d ~/.config.pre-cosmic ]]; then
  (cd ~/.config.pre-cosmic && for f in arkrc baloofileinformationrc baloofilerc dolphinrc gwenviewrc \
    kactivitymanagerdrc kactivitymanagerd-statsrc kate kate-externaltoolspluginrc katerc kateschemarc \
    katevirc kcminputrc kconf_updaterc kded5rc kdedefaults kdeglobals kglobalshortcutsrc kiorc konsolerc \
    konsolesshconfig konversationrc kservicemenurc ksmserverrc ktimezonedrc ktrashrc kwalletrc \
    kwinoutputconfig.json kwinrc kwinrulesrc kwriterc okularpartrc okularrc plasma-localerc \
    plasmanotifyrc plasma-org.kde.plasma.desktop-appletsrc plasmaparc plasmashellrc plasma-welcomerc \
    plasma-workspace powermanagementprofilesrc spectaclerc Trolltech.conf xdg-desktop-portal-kderc \
    bluedevilglobalrc emaildefaults KDE plasma-nm powerdevil.notifyrc powerdevilrc session \
    gtkrc gtkrc-2.0 xsettingsd; do
      [[ -e $f && ! -e ~/.config/$f ]] && cp -a "$f" ~/.config/ && echo "restored ~/.config/$f"
    done)
fi

# KDE apps as defaults for the types COSMIC's apps (now gone) used to open.
# mime_default only replaces defaults that point at apps no longer installed.
mime_default org.kde.dolphin.desktop inode/directory inode/mount-point
mime_default org.kde.gwenview.desktop image/jpeg image/jpg image/pjpeg image/png image/gif image/bmp \
  image/x-bmp image/webp image/tiff image/svg+xml image/svg+xml-compressed image/avif image/heic \
  image/heif image/x-icon image/vnd.microsoft.icon image/jxl image/x-portable-pixmap \
  image/x-portable-graymap image/x-portable-bitmap
mime_default org.kde.okular.desktop application/pdf application/postscript image/vnd.djvu \
  application/x-cbz application/x-cbr application/epub+zip
mime_default org.kde.ark.desktop application/zip application/x-zip-compressed application/x-tar \
  application/x-compressed-tar application/x-bzip-compressed-tar application/x-xz-compressed-tar \
  application/zstd application/x-zstd-compressed-tar application/x-7z-compressed application/vnd.rar
mime_default org.kde.kate.desktop text/x-log text/xml text/x-csrc text/x-chdr text/x-python \
  text/x-shellscript application/x-shellscript application/json text/css application/x-yaml application/toml
# -----------------------------------------------------------------------------

# Flatpak Framework
pkg_install flatpak
sudo flatpak remote-add --if-not-exists flathub https://flathub.org/repo/flathub.flatpakrepo

# Install Flatpaks
flatpak_install com.nomachine.nxplayer com.protonvpn.www.Locale com.vscodium.codium io.github.seadve.Kooha com.etlegacy.ETLegacy com.github.unrud.VideoDownloader it.mijorus.gearlever com.github.tchx84.Flatseal io.dbeaver.DBeaverCommunity com.spotify.Client com.slack.Slack com.nextcloud.desktopclient.nextcloud com.valvesoftware.Steam net.lutris.Lutris org.signal.Signal

# Development SDKs and Native Tools
pkg_install rustup dotnet-sdk-8.0 nodejs lld npm dotnet-sdk-9.0 dotnet-sdk-10.0 aspnet-targeting-pack jdk-openjdk spectacle libreoffice-fresh system-config-printer traceroute partitionmanager ntfs-3g unzip sshpass vlc vlc-plugins-extra

#alias for gearlever
grep -q "alias gearlever=" ~/.bashrc 2>/dev/null || echo "alias gearlever='flatpak run it.mijorus.gearlever'" >> ~/.bashrc
source ~/.bashrc

# Set default Rust / Cargo
rustup default &>/dev/null || rustup default stable

# Power profile daemon
pkg_install tlp power-profiles-daemon powerdevil power-profiles-daemon-dinit

# Enable power profile daemon
enable_svc power-profiles-daemon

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
pkg_install spice-gtk spice-vdagent virt-manager gnome-boxes libvirt
add_groups kvm libvirt wheel storage

#fix retarded Kwin default window placement rules
# Once only: skipped when placement is already Centered, so tiling layouts you
# set up afterwards are kept
[[ $(kreadconfig6 --file kwinrc --group Windows --key Placement 2>/dev/null) == Centered ]] || {
kwriteconfig6 --file kwinrc --group Windows --key Placement Centered && \
awk '
  /^\[Tiling/ { skip=1; next }
  /^\[/ { skip=0 }
  !skip { print }
' "$HOME/.config/kwinrc" > "$HOME/.config/kwinrc.tmp" && \
mv "$HOME/.config/kwinrc.tmp" "$HOME/.config/kwinrc" && \
qdbus6 org.kde.KWin /KWin reconfigure
}

# Printing
# CUPS discovers IPP printers over Avahi. ipp-usb's udev rule starts itself
# when a USB printer is plugged in. cups-browsed, which creates the permanent
# queues Mint shows in the printer list, is installed after paru.
pkg_install \
  cups cups-dinit cups-filters ghostscript \
  avahi avahi-dinit nss-mdns \
  print-manager cups-pk-helper \
  ipp-usb
enable_svc avahi-daemon cupsd
grep -q "mdns_minimal" /etc/nsswitch.conf || sudo sed -i 's/hosts: \(.*\)dns/hosts: \1mdns_minimal [NOTFOUND=return] dns/' /etc/nsswitch.conf
add_groups lp

#Syncthing & Syncthingy
pkg_install syncthing-dinit syncthing && flatpak_install com.github.zocker_160.SyncThingy

# Online account integration
pkg_install kio-gdrive kaccounts-integration kaccounts-providers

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

# KDE Kioworker Removable Device Preview Bug workaround
if command -v kwriteconfig6 &>/dev/null; then
  kwriteconfig6 --file kdeglobals --group PreviewSettings --key SkipRemovableDevices true
  kwriteconfig6 --file kdeglobals --group PreviewSettings --key Tooltips false
else
  mkdir -p ~/.config
  touch ~/.config/kdeglobals
  sed -i '/\[PreviewSettings\]/,/^\[/ { /SkipRemovableDevices=/d; /Tooltips=/d; }' ~/.config/kdeglobals
  if ! grep -q "\[PreviewSettings\]" ~/.config/kdeglobals; then
    echo -e "\n[PreviewSettings]" >> ~/.config/kdeglobals
  fi
  sed -i '/\[PreviewSettings\]/a SkipRemovableDevices=true\nTooltips=false' ~/.config/kdeglobals
fi

# Dolphin: "Delete" (skip trash) in the right-click menu
kwriteconfig6 --file kdeglobals --group KDE --key ShowDeleteCommand true

# Dolphin: "Shred (secure delete)" right-click action for files
# Note: shred can't reliably destroy data on SSDs or copy-on-write filesystems (btrfs/ZFS).
pkg_install kdialog
put_file ~/.local/share/kio/servicemenus/shred-secure.desktop 755 << 'EOF'
[Desktop Entry]
Type=Service
MimeType=all/allfiles;
Actions=shred

[Desktop Action shred]
Name=Shred (secure delete)
Icon=edit-delete-shred
Exec=sh -c 'kdialog --warningcontinuecancel "Shred $# file(s)? This cannot be undone." && shred -u -z -n 3 "$@"' _ %F
EOF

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

# Kate as the text editor, for types with no working default yet
mime_default org.kde.kate.desktop text/plain application/x-zerosize text/markdown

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

#hard limits for gaming
sudo grep -q "^$USER[[:space:]]\+hard[[:space:]]\+nofile[[:space:]]\+524288$" /etc/security/limits.conf || echo "$USER hard nofile 524288" | sudo tee -a /etc/security/limits.conf >/dev/null

#flatpak steam symlink
mkdir -p ~/Games/Steam
[[ -L ~/Games/Steam/common ]] || ln -sfn ~/.var/app/com.valvesoftware.Steam/.steam/steam/steamapps/common ~/Games/Steam

for grp in dialout uucp; do getent group "$grp" >/dev/null || sudo groupadd "$grp"; done
add_groups dialout uucp

#PAM fix
# KDE lock screen: kscreenlocker cancels PAM on suspend/resume and pam_faillock
# treats that as real failed logins (instant "Failed login", multi-minute lockouts).
# Override only the lock-screen stack; SDDM/console/sudo keep system-auth faillock.
put_file --sudo /etc/pam.d/kde << 'EOF'
#%PAM-1.0
auth required pam_shells.so
auth requisite pam_nologin.so
auth required pam_unix.so try_first_pass nullok
auth optional pam_permit.so
auth required pam_env.so
account include system-local-login
password include system-local-login
session include system-local-login
EOF

if (( in_cosmic )); then
  echo -e "\n*** COSMIC is still installed. Reboot, pick Plasma at the SDDM login screen, and run this script again to finish removing COSMIC. ***"
elif (( in_gnome )); then
  echo -e "\n*** GNOME is still installed. Reboot, pick Plasma at the SDDM login screen, and run this script again to finish removing GNOME. ***"
elif (( cosmic_removed || gnome_removed )); then
  echo -e "\nCOSMIC/GNOME removed. Apps that kept sign-ins in gnome-keyring (browsers, Nextcloud, gh) will ask you to sign in once; KWallet stores them from now on."
fi

echo -e "\n--- Installation & Configuration Complete ---\nNote: If the kernel was updated during this process, please reboot.\nOtherwise, just log out and back in to refresh your group permissions."
