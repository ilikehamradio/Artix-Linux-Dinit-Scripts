# Shared setup for the unit tests. They run as root inside the test container
# (tests/Dockerfile), with the toolbox sourced and every command that would
# touch packages, services or the network replaced by a fake that records its
# calls in $STUB_LOG. Files the tasks write land on the container's real
# filesystem, which is thrown away after the run.

TOOLBOX=${TOOLBOX:-/src/artix-toolbox.sh}

# Paths tasks write outside $HOME; cleared before every test
TOUCHED=(/var/lib/sddm /etc/dinit.d /etc/init.d /etc/runlevels /etc/runit /etc/s6 /etc/local.d /etc/xdg/autostart/session-audio.desktop /usr/local/lib/session-audio /var/log/cosmic-greeter-daemon.log /etc/pacman.conf /etc/dbus-1/session.d /etc/greetd /etc/pam.d/greetd /etc/pam.d/greetd.bak /etc/pam.d/kde /etc/profile.d/dbus-user-bus.sh
  /etc/profile.d/cosmic-session-log.sh /etc/sddm.conf.d /etc/paru.conf /etc/cups /etc/modules-load.d
  /usr/local/lib/backlight-state /usr/local/lib/numlock-on /usr/local/lib/wait-session-bus /usr/local/bin/arch-nspawn
  /usr/local/bin/nm-connection-editor /usr/local/bin/makechrootpkg /usr/local/bin/mkarchroot /usr/libexec/polkit-agent-helper-1
  /usr/share/cosmic /usr/lib/pop-launcher /var/lib/backlight /var/cache/tuigreet /var/lib/regreet /var/log/regreet /usr/lib/gnome-session-init-worker
  /usr/bin/gnome-shell /usr/share/applications /usr/local/share/applications /etc/security/limits.conf)

reset_root() {
  rm -rf "${TOUCHED[@]}"
  mkdir -p /etc/dinit.d/boot.d /usr/share/applications /etc/security
  : > /etc/security/limits.conf
  # restore files a test edits in place
  [[ -f /etc/nsswitch.conf.orig ]] || cp /etc/nsswitch.conf /etc/nsswitch.conf.orig
  cp /etc/nsswitch.conf.orig /etc/nsswitch.conf
  [[ -f /etc/environment.orig ]] || cp /etc/environment /etc/environment.orig
  cp /etc/environment.orig /etc/environment
  rm -f /etc/environment.toolbox.bak
  [[ -f /etc/pacman.conf.orig ]] || printf '[options]\nArchitecture = auto\n\n[system]\nInclude = /etc/pacman.d/mirrorlist\n\n[world]\nInclude = /etc/pacman.d/mirrorlist\n' > /etc/pacman.conf.orig
  cp /etc/pacman.conf.orig /etc/pacman.conf
}

common_setup() {
  reset_root
  export HOME=$BATS_TEST_TMPDIR/home
  mkdir -p "$HOME/.config"
  export USER=tester XDG_CONFIG_HOME= XDG_CURRENT_DESKTOP= DBUS_SESSION_BUS_ADDRESS=
  unset XDG_CONFIG_HOME
  export STUB_LOG=$BATS_TEST_TMPDIR/calls.log
  : > "$STUB_LOG"
  # Commands found on PATH by "command -v" (paru, haul, ...) go here
  STUB_BIN=$BATS_TEST_TMPDIR/bin
  mkdir -p "$STUB_BIN"
  export PATH="$STUB_BIN:$PATH"

  # shellcheck source=/dev/null
  source "$TOOLBOX"
  # The container runs no init; tests pick one with use_init (default dinit)
  INIT=dinit
  NOTES_FILE=$BATS_TEST_TMPDIR/notes
  : > "$NOTES_FILE"

  declare -gA FAKE_PKGS=() FAKE_GROUP=() FAKE_REQBY=() FAKE_REPO=() FAKE_KEYS=()
  FAKE_FAIL_KEY=0
  FAKE_FAIL_REMOVE=0
  FAKE_FAIL_INSTALL=0
  FAKE_FAIL_PKG=
  FAKE_FAIL_FETCH=0
}

# Mark packages installed in the fake package database
installed() { local p; for p; do FAKE_PKGS[$p]=1; done; }

# Put a command on PATH (for "command -v" checks); it records its calls
stub_cmd() {
  printf '#!/bin/sh\necho "%s $*" >> "%s"\nexit %s\n' "$1" "$STUB_LOG" "${2:-0}" > "$STUB_BIN/$1"
  chmod +x "$STUB_BIN/$1"
}

# Was a command called with these words (in this order, as one line prefix)?
called() { grep -qF -- "$*" "$STUB_LOG"; }
not_called() { ! called "$@"; }
call_count() { grep -cF -- "$*" "$STUB_LOG" || true; }

log_call() { echo "$*" >> "$STUB_LOG"; }

# t CMD... : run a task or helper the way the toolbox does, without errexit
# (bats runs test bodies under set -e; the toolbox doesn't). Returns its status.
t() { if "$@"; then return 0; else return $?; fi; }

# --- Fakes -------------------------------------------------------------------
sudo() { "$@"; }

# pacman's keyring: FAKE_KEYS holds the trusted fingerprints, FAKE_FAIL_KEY=1 fails --add
pacman-key() {
  log_call "pacman-key $*"
  case $1 in
    --list-keys) [[ -n ${FAKE_KEYS[$2]:-} ]] ;;
    --add) [[ $FAKE_FAIL_KEY == 0 ]] && grep -q "BEGIN PGP PUBLIC KEY BLOCK" "$2" ;;
    --lsign-key) FAKE_KEYS[$2]=1 ;;
    --delete) unset "FAKE_KEYS[$2]" ;;
  esac
}
# Accounts are only recorded: later tests still need the container's greeter user
userdel() { log_call "userdel $*"; }
groupdel() { log_call "groupdel $*"; }

pacman() {
  log_call "pacman $*"
  local op=$1 p rc=0
  shift
  case $op in
    -Q)
      for p; do
        if [[ -n ${FAKE_PKGS[$p]:-} ]]; then echo "$p 1.0-1"; else rc=1; fi
      done
      return $rc ;;
    -T)
      for p; do [[ -n ${FAKE_PKGS[$p]:-} ]] || { echo "$p"; rc=127; }; done
      return $rc ;;
    -Qq) printf '%s\n' "${!FAKE_PKGS[@]}" | sort ;;
    -Qqg|-Sgq) for p; do [[ -n ${FAKE_GROUP[$p]:-} ]] && printf '%s\n' ${FAKE_GROUP[$p]}; done; return 0 ;;
    -Qi)
      [[ -n ${FAKE_PKGS[$1]:-} ]] || return 1
      printf 'Name            : %s\nRequired By     : %s\nValidated By    : Signature\n' "$1" "${FAKE_REQBY[$1]:-None}" ;;
    -Si) [[ -n ${FAKE_REPO[$1]:-} ]] ;;
    -Qdtq|-Qo|-Qkk) return 1 ;;
    -Sw) (( FAKE_FAIL_FETCH )) && return 1; return 0 ;;
    -S|-Syu|-U)
      (( FAKE_FAIL_INSTALL )) && return 1
      [[ -n ${FAKE_FAIL_PKG:-} && " $* " == *" $FAKE_FAIL_PKG "* ]] && return 1
      for p; do [[ $p == -* ]] || FAKE_PKGS[$p]=1; done ;;
    -R*)
      (( FAKE_FAIL_REMOVE )) && return 1
      for p; do [[ $p == -* ]] || unset "FAKE_PKGS[$p]"; done ;;
    -D) return 0 ;;
    *) return 0 ;;
  esac
}

# Recording fakes for everything else a task may run
dinitctl() {
  log_call "dinitctl $*"
  [[ $1 == is-started ]] && return "${FAKE_STARTED:-1}"
  return 0
}

for _cmd in flatpak usermod groupadd curl git paru makepkg modprobe lsmod chronyc nmcli xdg-mime \
            ufw xdg-settings kwriteconfig6 kreadconfig6 qdbus6 gsettings dconf rustup pkill gtk-update-icon-cache \
            update-desktop-database setleds glib-compile-schemas plasma-apply-lookandfeel plasma-apply-colorscheme plasma-apply-cursortheme plasma-apply-desktoptheme plasma-apply-wallpaperimage dbus-update-activation-environment just vercmp; do
  eval "$_cmd() { log_call \"$_cmd \$*\"; return 0; }"
done
unset _cmd

# Fakes whose output matters, overridable per test
xdg-mime() {
  log_call "xdg-mime $*"
  [[ $1 == query ]] && echo "${FAKE_MIME_DEFAULT:-}"
  return 0
}
xdg-settings() {
  log_call "xdg-settings $*"
  [[ $1 == get ]] && echo "${FAKE_BROWSER:-}"
  return 0
}
kreadconfig6() { log_call "kreadconfig6 $*"; echo "${FAKE_KREAD:-}"; }
dconf() { log_call "dconf $*"; echo "${FAKE_DCONF:-}"; }
gsettings() {
  log_call "gsettings $*"
  [[ $1 == get ]] && echo "${FAKE_GSETTINGS_GET:-}"
  return 0
}
flatpak() {
  log_call "flatpak $*"
  case $1 in
    info) [[ " ${FAKE_FLATPAKS:-} " == *" $2 "* ]] ;;
    remotes) printf '%s\n' ${FAKE_FLATPAK_REMOTES:-} ;;
    *) return 0 ;;
  esac
}
# Network is off in the unit tests
curl() { log_call "curl $*"; return 1; }

# --- The other inits ---------------------------------------------------------
# use_init openrc|runit|s6 : the layout that init's base install has, and the
# toolbox told to use it. Nothing is "running": the live-system paths
# (/run/runit/service, /run/s6-rc) are absent unless a test sets RUNIT_LIVE.
use_init() {
  INIT=$1
  runit_live() { [[ -n ${RUNIT_LIVE:-} ]]; }
  case $1 in
    openrc) mkdir -p /etc/init.d /etc/runlevels/default /etc/runlevels/boot ;;
    runit)  mkdir -p /etc/runit/sv /etc/runit/runsvdir/default /etc/local.d ;;
    s6)     mkdir -p /etc/s6/sv; : > /etc/s6/enabled ;;
  esac
}
# svc_installed NAME... : a service as that init's package would install it
svc_installed() {
  local s
  for s; do
    case $INIT in
      dinit)  touch "/etc/dinit.d/$s" ;;
      openrc) touch "/etc/init.d/$s" ;;
      runit)  mkdir -p "/etc/runit/sv/$s"; touch "/etc/runit/sv/$s/run" ;;
      s6)     mkdir -p "/etc/s6/sv/$s-srv"; echo longrun > "/etc/s6/sv/$s-srv/type" ;;
    esac
  done
}

rc-update() {
  log_call "rc-update $*"
  case $1 in
    add) [[ -e /etc/init.d/$2 ]] || return 1; ln -sfn "/etc/init.d/$2" "/etc/runlevels/$3/$2" ;;
    del) [[ -e /etc/init.d/$2 && -L /etc/runlevels/$3/$2 ]] || return 1; unlink "/etc/runlevels/$3/$2" ;;
  esac
}
rc-service() { log_call "rc-service $*"; [[ $2 == status ]] && return "${FAKE_STARTED:-1}"; return 0; }
sv() { log_call "sv $*"; return 0; }
# s6-frontend: the enabled set is a file of names
s6() {
  log_call "s6 $*"
  case "$1 $2" in
    "set enable")  [[ $3 == -p ]] || return 1; [[ -d /etc/s6/sv/$4 || -d /etc/s6/sv/$4-srv ]] || return 1; echo "$4" >> /etc/s6/enabled ;;
    "set disable") sed -i "/^$3\$/d" /etc/s6/enabled ;;
    "set status")  if grep -qx "$3" /etc/s6/enabled; then echo "$3/active"; else echo "$3/usable"; fi ;;
  esac
  return 0
}
