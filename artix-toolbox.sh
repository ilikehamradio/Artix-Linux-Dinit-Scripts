#!/usr/bin/env bash
# Artix Linux Toolbox
# One program that sets up an Artix install, on any of its init systems (dinit,
# OpenRC, runit, s6): move between the COSMIC,
# KDE Plasma and GNOME desktops, and pick from the general tweaks and apps.
# Every step is additive and safe to re-run: what's already done is left alone.
#
#   ./artix-toolbox.sh                 menus (whiptail, or dialog)
#   ./artix-toolbox.sh --list          every task id
#   ./artix-toolbox.sh --desktop cosmic --yes        no menus, defaults
#   ./artix-toolbox.sh --only ufw,numlock --yes      just those tasks
#
# Run it as your normal user; it asks for your sudo password when it needs it.
#
# Desktop notes
# - Moving to a new desktop removes the old ones entirely: packages, login
#   screen, config, caches and theme leftovers. While you're still logged into
#   the old desktop that step waits (pulling a desktop out from under its own
#   session can kill the terminal mid-pacman), and the run queues it: the first
#   time you log into the new desktop a terminal opens on its own and finishes
#   the move there (see queue_finish).
# - GNOME: Artix stopped supporting GNOME at 49 (forum.artixlinux.org topic
#   8700). gnome-session leaves starting gnome-shell and the settings daemons to
#   systemd; gnome-session-sysvinit supplies that piece instead. Galaxy's build
#   of it conflicts with GDM, and GDM has no account to run its login screen
#   as. The gnome-artix repo (github.com/ilikehamradio/gnome-artix-packages)
#   carries a build that works with GDM, plus gdm-artix-support for the
#   account and login setup, each tested on an Artix VM before it is published.
#   So GNOME logs in through GDM. greetd + regreet (a graphical login screen run
#   inside a minimal sway; Artix doesn't package cage) stays as an optional
#   fallback for when a GNOME update breaks GDM.

TOOLBOX_NAME="Artix Linux Toolbox"
TOOLBOX_VERSION="1.0.0"

# =============================================================================
# Helpers. Re-running only does what's missing: packages already installed,
# services already enabled, files already in place and settings already chosen
# are left alone.
# =============================================================================

# Install only the packages that aren't installed yet (groups go to pacman as-is)
pkg_install() {
  local missing
  # pacman -T exits 127 when something is missing: not an error here (and
  # mustn't trip set -e in the build steps that use this)
  missing=$(pacman -T "$@" 2>/dev/null) || true
  [[ -z $missing ]] || pacman_get $missing
}

# pacman -S --needed --noconfirm, once more when a cached package failed its
# checksum: a repo that rebuilt a package without a new version leaves the old
# file in pacman's cache, which pacman then rejects (and deletes, so the second
# try downloads the new one). Also once more after a full update when the
# mirrors no longer have the files pacman asks for: its package lists are older
# than the mirrors (a bare -Sy would leave a half-upgraded system, so -Syu).
pacman_get() {
  local out rc=0
  out=$(mktemp)
  # shellcheck disable=SC2024 # the copy of the output is the user's own file
  sudo pacman -S --needed --noconfirm "$@" > >(tee "$out") 2>&1 || rc=$?
  wait $! 2>/dev/null || true
  if (( rc )) && grep -q 'is corrupted (invalid or corrupted package' "$out"; then
    echo "a cached package was out of date; downloading it again"
    rc=0
    sudo pacman -S --needed --noconfirm "$@" || rc=$?
  elif (( rc )) && grep -q 'failed to retrieve some files' "$out"; then
    echo "the package lists are older than the mirrors; updating the system, then trying again"
    rc=0
    sudo pacman -Syu --noconfirm && sudo pacman -S --needed --noconfirm "$@" || rc=$?
  fi
  rm -f "$out"
  return $rc
}

# True when every named package is installed
have_pkg() { pacman -Q "$@" &>/dev/null; }

# Print the named packages that are installed
installed_of() {
  local p
  for p; do pacman -Q "$p" &>/dev/null && echo "$p"; done
  return 0
}

# Mark installed packages as explicitly installed, so a -Rs removal of something
# that pulled them in as a dependency keeps them
mark_explicit() {
  local p
  for p; do pacman -Q "$p" &>/dev/null && sudo pacman -D --asexplicit "$p" >/dev/null; done
  return 0
}

# Remove dependencies nothing needs any more (repeat: removing one can orphan
# another). Only call this right after removing something, so a re-run never
# touches orphans you had before.
drop_orphans() {
  local orphans _
  for _ in 1 2 3; do
    orphans=$(pacman -Qdtq) || break
    sudo pacman -Rns --noconfirm $orphans || break
  done
  return 0
}

# Install only the Flathub apps that aren't installed yet
flatpak_install() {
  local app missing=()
  flatpak_dbus_services
  for app; do flatpak info "$app" &>/dev/null || missing+=("$app"); done
  (( ${#missing[@]} )) && sudo flatpak install -y --noninteractive flathub "${missing[@]}"
  return 0
}

# Let the session bus D-Bus-activate Flatpak apps. A launcher with
# DBusActivatable=true (Extension Manager, many GNOME apps) is started by name
# through the session bus, not by its Exec= line. The bus finds the Flatpak
# .service files through XDG_DATA_DIRS, but without systemd it starts before
# /etc/profile.d/flatpak.sh sets that, so clicking such an app does nothing
# ("ServiceUnknown ... not provided by any .service files"). Naming the export
# dirs in the bus's own config fixes it; reloading applies it right away.
flatpak_dbus_services() {
  put_file --sudo /etc/dbus-1/session.d/flatpak.conf <<EOF || return 0
<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-BUS Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <servicedir>/var/lib/flatpak/exports/share/dbus-1/services</servicedir>
  <servicedir>$HOME/.local/share/flatpak/exports/share/dbus-1/services</servicedir>
</busconfig>
EOF
  [[ -n ${DBUS_SESSION_BUS_ADDRESS:-} ]] && dbus-send --session --dest=org.freedesktop.DBus --type=method_call \
    /org/freedesktop/DBus org.freedesktop.DBus.ReloadConfig 2>/dev/null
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
  sudo grep -qE "^${key}([[:space:]=]|$)" "$file" 2>/dev/null && return 0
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

# -----------------------------------------------------------------------------
# Init systems. Artix ships four (dinit, OpenRC, runit, s6) and the toolbox
# works on each: everything that touches a service goes through the svc_*
# helpers below, and tasks never name an init's files or commands themselves.
#
#                 service lives in            starts at boot when
#   dinit         /etc/dinit.d/NAME           linked in /etc/dinit.d/boot.d
#   OpenRC        /etc/init.d/NAME            in the "default" runlevel
#   runit         /etc/runit/sv/NAME/run      linked in /etc/runit/runsvdir/default
#   s6            /etc/s6/sv/NAME[-srv]       enabled in the current set (s6 set)
# -----------------------------------------------------------------------------

# The init this machine runs: what is running now, else what is installed (a
# chroot or container). ARTIX_INIT overrides. Empty when it is none of the four.
detect_init() {
  if [[ -n ${ARTIX_INIT:-} ]]; then echo "$ARTIX_INIT"
  elif [[ -e /run/dinitctl ]]; then echo dinit
  elif [[ -e /run/openrc/softlevel ]]; then echo openrc
  elif [[ -L /run/runit/service ]]; then echo runit
  elif [[ -e /run/s6-rc ]]; then echo s6
  elif [[ -d /etc/dinit.d/boot.d ]]; then echo dinit
  elif [[ -d /etc/runlevels/default ]]; then echo openrc
  elif [[ -d /etc/runit/runsvdir ]]; then echo runit
  elif [[ -d /etc/s6/sv ]]; then echo s6
  fi
}
INIT=$(detect_init)
declare -A INIT_NAME=([dinit]=dinit [openrc]=OpenRC [runit]=runit [s6]=s6)

# Service packages Artix doesn't have; the toolbox writes those services itself
NO_SVC_PKG=" greetd-s6 "

# svc_pkg NAME... : the packages carrying this init's services (sddm -> sddm-openrc)
svc_pkg() {
  local n
  for n; do [[ $NO_SVC_PKG == *" $n-$INIT "* ]] || echo "$n-$INIT"; done
}

# All four inits' service packages for NAME... (for removal lists)
svc_pkg_any() {
  local n i
  for n; do for i in dinit openrc runit s6; do echo "$n-$i"; done; done
}

# True when this init has a service called $1
svc_exists() {
  case $INIT in
    dinit)  [[ -e /etc/dinit.d/$1 ]] ;;
    openrc) [[ -e /etc/init.d/$1 ]] ;;
    runit)  [[ -e /etc/runit/sv/$1/run ]] ;;
    s6)     [[ -e /etc/s6/sv/$1/type || -e /etc/s6/sv/$1-srv/type ]] ;;
    *)      return 1 ;;
  esac
}

# runit starts a service the moment it is linked and stops it the moment the
# link goes, and a login screen must not change under the desktop it is
# running. So on a running runit those changes are noted here and made by
# /etc/local.d/toolbox-services.start, which runit runs at boot before any
# service starts (and its .stop twin at shutdown, after they have all stopped).
RUNIT_PENDING=/etc/runit/toolbox-pending
runit_live() { [[ -L /run/runit/service ]]; }
runit_pending() {
  local line=$1 name=${1#?}
  put_file --sudo /etc/local.d/toolbox-services.start 755 <<'EOF' || true
#!/bin/sh
# Written by the Artix Linux Toolbox (see artix-toolbox.sh, runit_pending):
# service changes that had to wait for the services to be stopped.
f=/etc/runit/toolbox-pending
sv=/etc/runit/sv
[ -f "$f" ] || exit 0
while read -r l; do
  n=${l#?}
  [ -n "$n" ] || continue
  case $l in
    +*) [ -e "$sv/$n/run" ] && ln -sfn "$sv/$n" "/etc/runit/runsvdir/default/$n" ;;
    -*) unlink "/etc/runit/runsvdir/default/$n" 2>/dev/null
        # what a removed package's service leaves behind (its supervise directory)
        [ -e "$sv/$n/run" ] || { rm -rf "$sv/$n/supervise"; rmdir "$sv/$n" 2>/dev/null; } ;;
  esac
done < "$f"
unlink "$f"
EOF
  [[ -L /etc/local.d/toolbox-services.stop ]] || sudo ln -sfn toolbox-services.start /etc/local.d/toolbox-services.stop
  # The newest note for a service is the one that counts
  sudo sed -i "/^[+-]$name\$/d" "$RUNIT_PENDING" 2>/dev/null
  echo "$line" | sudo tee -a "$RUNIT_PENDING" >/dev/null
}

# s6 compiles its services into a database: commit the set, and switch the
# running system to it. That starts and stops nothing by itself.
s6_apply() {
  sudo s6 set commit >/dev/null || return 1
  [[ ! -e /run/s6-rc ]] || sudo s6 live install >/dev/null
}
# True when s6 service $1 is enabled in the current set ("sddm" is sddm-srv + sddm-log)
s6_enabled() { sudo s6 set status "$1" 2>/dev/null | grep -q '/active$'; }

# True when service $1 is set to start at boot
svc_at_boot_p() {
  case $INIT in
    dinit)  [[ -e /etc/dinit.d/boot.d/$1 || -L /etc/dinit.d/boot.d/$1 ]] ;;
    openrc) compgen -G "/etc/runlevels/*/$1" >/dev/null ;;
    runit)
      if grep -qx -- "+$1" "$RUNIT_PENDING" 2>/dev/null; then return 0; fi
      if grep -qx -- "-$1" "$RUNIT_PENDING" 2>/dev/null; then return 1; fi
      [[ -L /etc/runit/runsvdir/default/$1 ]] ;;
    s6)     s6_enabled "$1" ;;
    *)      return 1 ;;
  esac
}

# svc_at_boot NAME... : start at boot, without starting anything now. Takes
# effect on reboot.
svc_at_boot() {
  local s changed=
  for s; do
    svc_at_boot_p "$s" && continue
    case $INIT in
      dinit)  sudo ln -sfn "../$s" "/etc/dinit.d/boot.d/$s" ;;
      openrc) sudo rc-update add "$s" default >/dev/null ;;
      runit)
        if runit_live; then runit_pending "+$s"
        else sudo ln -sfn "/etc/runit/sv/$s" "/etc/runit/runsvdir/default/$s"; fi ;;
      s6)     sudo s6 set enable -p "$s" >/dev/null && changed=1 ;;
    esac
  done
  [[ -z $changed ]] || s6_apply
  return 0
}

# svc_not_at_boot NAME... : no longer start at boot; one that is running is
# left running until then.
svc_not_at_boot() {
  local s changed= link
  for s; do
    [[ -n $s ]] || continue
    case $INIT in
      dinit)  sudo rm -f "/etc/dinit.d/boot.d/$s" ;;
      openrc)
        for link in /etc/runlevels/*/"$s"; do
          [[ -L $link ]] || continue
          # rc-update wants the script; a removed package's link is just a link
          sudo rc-update del "$s" "$(basename "${link%/*}")" &>/dev/null || sudo unlink "$link"
        done ;;
      runit)
        if [[ -L /etc/runit/runsvdir/default/$s ]] && runit_live; then
          grep -qx -- "-$s" "$RUNIT_PENDING" 2>/dev/null || runit_pending "-$s"
        else
          sudo rm -f "/etc/runit/runsvdir/default/$s"
          sudo sed -i "/^+$s\$/d" "$RUNIT_PENDING" 2>/dev/null
        fi ;;
      s6)     s6_enabled "$s" && sudo s6 set disable "$s" >/dev/null && changed=1 ;;
    esac
  done
  [[ -z $changed ]] || s6_apply
  return 0
}

# Enable (start at boot) and start a system service, if not already
enable_svc() {
  local svc i
  for svc; do
    case $INIT in
      dinit)
        [[ -e /etc/dinit.d/boot.d/$svc ]] || sudo dinitctl enable "$svc"
        sudo dinitctl is-started "$svc" &>/dev/null || sudo dinitctl start "$svc" ;;
      openrc)
        svc_at_boot_p "$svc" || sudo rc-update add "$svc" default >/dev/null
        sudo rc-service "$svc" status &>/dev/null || sudo rc-service "$svc" start ;;
      runit)
        # The link is the switch: runsvdir starts what it finds within 5 seconds
        sudo sed -i "/^[+-]$svc\$/d" "$RUNIT_PENDING" 2>/dev/null
        [[ -L /etc/runit/runsvdir/default/$svc ]] \
          || sudo ln -sfn "/etc/runit/sv/$svc" "/etc/runit/runsvdir/default/$svc"
        if runit_live; then
          for (( i = 0; i < 70; i++ )); do
            sudo sv status "$svc" &>/dev/null && break
            sleep 0.1
          done
          sudo sv up "$svc" >/dev/null || true
        fi ;;
      s6)
        if ! s6_enabled "$svc"; then sudo s6 set enable -p "$svc" >/dev/null && s6_apply; fi
        [[ ! -e /run/s6-rc ]] || sudo s6 live start "$svc" >/dev/null ;;
    esac
  done
}

# svc_define NAME process|oneshot COMMAND [--stop CMD] [--need SVC]...
#            [--want SVC]... [--before SVC] [--log FILE] <<'EOF' dinit service EOF
# A service the toolbox supplies itself, for whichever init runs here. "process"
# is a daemon kept running; "oneshot" runs COMMAND at boot and --stop's at
# shutdown. --need must be up first, --want only goes first when it is there.
# dinit takes its service file as written (stdin); the others are built from
# the arguments. --before only orders anything on dinit and OpenRC, and --log
# is for inits that would put the output on the console (the rest log it).
svc_define() {
  local name=$1 kind=$2 cmd=$3 stop= before= log= s d changed=
  local needs=() wants=()
  shift 3
  while (( $# )); do
    case $1 in
      --stop) stop=$2 ;; --before) before=$2 ;; --log) log=$2 ;;
      --need) needs+=("$2") ;; --want) wants+=("$2") ;;
    esac
    shift 2
  done
  case $INIT in
    dinit) put_file --sudo "/etc/dinit.d/$name" || true ;;
    openrc)
      {
        printf '#!/usr/bin/openrc-run\n# Written by the Artix Linux Toolbox\n\n'
        if [[ $kind == process ]]; then
          printf 'supervisor=supervise-daemon\ncommand="%s"\n' "${cmd%% *}"
          [[ $cmd != *" "* ]] || printf 'command_args="%s"\n' "${cmd#* }"
          [[ -z $log ]] || printf 'output_log="%s"\nerror_log="%s"\n' "$log" "$log"
        else
          printf 'start() {\n    ebegin "Starting %s"\n    %s\n    eend $?\n}\n' "$name" "$cmd"
          [[ -z $stop ]] || printf '\nstop() {\n    ebegin "Stopping %s"\n    %s\n    eend $?\n}\n' "$name" "$stop"
        fi
        printf '\ndepend() {\n'
        (( ${#needs[@]} )) && printf '    need %s\n' "${needs[*]}"
        (( ${#wants[@]} )) && printf '    use %s\n' "${wants[*]}"
        [[ -z $before ]] || printf '    before %s\n' "$before"
        # (a depend() with nothing in it is a syntax error)
        printf '    after localmount\n}\n'
      } | put_file --sudo "/etc/init.d/$name" 755 || true ;;
    runit)
      {
        printf '#!/bin/sh\n# Written by the Artix Linux Toolbox\n'
        for s in "${needs[@]}"; do printf 'sv check %s >/dev/null || exit 1\n' "$s"; done
        if [[ $kind == process ]]; then
          printf 'exec %s %s2>&1\n' "$cmd" "${log:+>>$log }"
        else
          printf '%s\nexec chpst -b %s pause\n' "$cmd" "$name"
        fi
      } | put_file --sudo "/etc/runit/sv/$name/run" 755 || true
      [[ -z $stop ]] || printf '#!/bin/sh\nexec %s\n' "$stop" | put_file --sudo "/etc/runit/sv/$name/finish" 755 || true ;;
    s6)
      d=/etc/s6/sv/$name
      if [[ $kind == process ]]; then
        echo longrun | put_file --sudo "$d/type" && changed=1
        printf '#!/bin/execlineb -P\n%sfdmove -c 2 1\n%s\n' "${log:+redirfd -a 1 $log }" "$cmd" \
          | put_file --sudo "$d/run" 755 && changed=1
      else
        echo oneshot | put_file --sudo "$d/type" && changed=1
        echo "$cmd" | put_file --sudo "$d/up" && changed=1
        if [[ -n $stop ]]; then echo "$stop" | put_file --sudo "$d/down" && changed=1; fi
      fi
      # A dependency that isn't there stops the whole database from compiling
      for s in "${needs[@]}" "${wants[@]}"; do
        svc_exists "$s" || continue
        [[ -e $d/dependencies.d/$s ]] || { sudo install -D -m 644 /dev/null "$d/dependencies.d/$s"; changed=1; }
      done
      # Show the new service to s6's repository, and to the running system
      [[ -z $changed ]] || { sudo s6 repository sync >/dev/null && s6_apply; } ;;
  esac
  return 0
}

# svc_undefine NAME... : take out services svc_define wrote (and their boot links)
svc_undefine() {
  local s changed=
  for s; do
    [[ -n $s ]] || continue
    case $INIT in
      dinit)  sudo rm -f "/etc/dinit.d/$s" "/etc/dinit.d/boot.d/$s" ;;
      openrc) [[ -e /etc/init.d/$s ]] || continue
              svc_not_at_boot "$s"; sudo rm -f "/etc/init.d/$s" ;;
      runit)  [[ -d /etc/runit/sv/$s ]] || continue
              sudo rm -f "/etc/runit/runsvdir/default/$s"; sudo rm -rf "/etc/runit/sv/$s"
              sudo sed -i "/^[+-]$s\$/d" "$RUNIT_PENDING" 2>/dev/null ;;
      s6)     [[ -d /etc/s6/sv/$s ]] || continue
              s6_enabled "$s" && sudo s6 set disable "$s" >/dev/null
              sudo rm -rf "/etc/s6/sv/$s"; changed=1 ;;
    esac
  done
  [[ -z $changed ]] || { sudo s6 repository sync >/dev/null && s6_apply; }
  return 0
}

# Add $USER to each group that exists and they're not already in
add_groups() {
  local grp
  for grp; do
    getent group "$grp" >/dev/null || continue
    getent group "$grp" | cut -d: -f4 | tr , '\n' | grep -qx "$USER" && continue
    # Recorded so the summary can say to log out and back in
    sudo usermod -aG "$grp" "$USER" && [[ -n ${NOTES_FILE:-} ]] && echo "$grp" >> "$NOTES_FILE.groups"
  done
  return 0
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

# Apps that come with a desktop. A default naming one was that desktop's
# choice, so it goes when you switch to another desktop.
DESKTOP_APPS_RE='^(org\.kde\.|org\.gnome\.|com\.system76\.Cosmic)'

# mime_fresh NAME : start NAME's default apps as a fresh install would. The
# first time the toolbox sets defaults for a desktop other than the last one,
# every entry in your mimeapps.list naming a desktop's own app, or an app that
# isn't installed, is dropped (the old file is kept beside it). The new
# desktop's shipped list then decides, and mime_default fills what it leaves
# open. Later runs for the same desktop touch nothing: what you pick stays.
# Defaults for other apps (browser, GIMP, ...) are kept across a switch.
mime_fresh() {
  local name=$1 state=${XDG_STATE_HOME:-$HOME/.local/state}/artix-toolbox
  local list=${XDG_CONFIG_HOME:-$HOME/.config}/mimeapps.list line app keep out= apps
  [[ $(cat "$state/default-apps" 2>/dev/null) == "$name" ]] && return 0
  if [[ -f $list ]]; then
    while IFS= read -r line || [[ -n $line ]]; do
      if [[ $line == *=* && $line != \#* ]]; then
        keep=
        IFS=';' read -ra apps <<< "${line#*=}"
        for app in "${apps[@]}"; do
          [[ -n $app && ! $app =~ $DESKTOP_APPS_RE ]] && desktop_exists "$app" && keep+="$app;"
        done
        [[ -n $keep ]] || continue
        [[ $line == *\; ]] || keep=${keep%;}
        line="${line%%=*}=$keep"
      fi
      out+=$line$'\n'
    done < "$list"
    if [[ $out != "$(cat "$list")"$'\n' ]]; then
      cp -p "$list" "$list.before-$name"
      printf '%s' "$out" > "$list"
      echo "default apps reset for $name (old list: $list.before-$name)"
    fi
  fi
  mkdir -p "$state"
  echo "$name" > "$state/default-apps"
}

# mime_current TYPE : the installed app explicitly set as TYPE's default, by
# you or by the list the desktop being set up ships (MIME_DESKTOP: kde, gnome,
# cosmic). Read from the files, not asked of xdg-mime: that answers for the
# desktop you're logged into, and guesses when nothing is set.
mime_current() {
  local cfg=${XDG_CONFIG_HOME:-$HOME/.config} d=${MIME_DESKTOP:-} f app apps
  for f in ${d:+"$cfg/$d-mimeapps.list"} "$cfg/mimeapps.list" \
           ${d:+"/etc/xdg/$d-mimeapps.list"} /etc/xdg/mimeapps.list \
           ${d:+"/usr/share/applications/$d-mimeapps.list"} /usr/share/applications/mimeapps.list; do
    [[ -f $f ]] || continue
    IFS=';' read -ra apps <<< "$(awk -F= -v t="$1" \
      '/^\[/ { d = ($0 == "[Default Applications]") } d && $1 == t { print $2; exit }' "$f")"
    for app in "${apps[@]}"; do
      [[ -n $app ]] && desktop_exists "$app" && { echo "$app"; return 0; }
    done
  done
  return 1
}

# mime_default APP TYPE... : set APP as the default for each type that has no
# default yet, or whose default points at an app that isn't installed any more.
# A default you picked, or that the desktop ships, for an installed app is kept.
mime_default() {
  local app=$1 type
  shift
  desktop_exists "$app" || return 0
  for type; do
    mime_current "$type" >/dev/null || xdg-mime default "$app" "$type"
  done
  return 0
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

# True while logged into a desktop whose XDG_CURRENT_DESKTOP contains $1
in_desktop() { [[ "${XDG_CURRENT_DESKTOP:-}" == *"$1"* ]]; }

# Back up ~/.config once, before a new desktop writes its own settings
backup_config() { mkdir -p ~/.config; [[ -d ~/.config.$1 ]] || cp -a ~/.config ~/.config."$1"; }

# An init's display manager service packages conflict with one another (s6's
# don't), so the old one has to go before the new one can install. A failed
# switch must never leave the machine booting to no login screen, so:
#   dm_fetch   downloads the new one first, while the old is still installed
#              (-w leaves the conflict alone); the swap then needs no network
#   dm_remove  notes what it took out and which login screens were set to start
#   dm_restore puts that back if the new one still fails to install
# Neither stops the login screen that is running: every init keeps a started
# service going once its package's files are gone, except s6, where removing
# one recompiles the service database and stops it. There the old package
# stays (nothing conflicts) and goes later, with the rest of the old desktop.
DM_SERVICES=(sddm gdm greetd cosmic-greeter-daemon)
dm_fetch() {
  pacman -Q "$@" &>/dev/null && return 0
  sudo pacman -Sw --noconfirm "$@" && return 0
  echo "ERROR: could not download $*; leaving the current login screen alone." >&2
  return 2
}
DM_REMOVED=() DM_LINKS=()
dm_remove() {
  local p s
  DM_REMOVED=() DM_LINKS=()
  for s in "${DM_SERVICES[@]}"; do
    svc_at_boot_p "$s" && DM_LINKS+=("$s")
  done
  [[ $INIT != s6 ]] || return 0
  for p; do
    pacman -Q "$p" &>/dev/null && sudo pacman -Rdd --noconfirm "$p" && DM_REMOVED+=("$p")
  done
  return 0
}
# dm_restore NEW-PKG: NEW-PKG (a service package) didn't make it; undo dm_remove
dm_restore() {
  local p s f
  ((${#DM_REMOVED[@]})) || return 0
  [[ -n $1 ]] && pacman -Q "$1" &>/dev/null && sudo pacman -Rdd --noconfirm "$1"
  for p in "${DM_REMOVED[@]}"; do
    sudo pacman -S --needed --noconfirm "$p" && continue
    # No network: the copy pacman kept when it was first installed
    f=$(ls -t /var/cache/pacman/pkg/"$p"-[0-9]*.pkg.tar.zst 2>/dev/null | head -n1)
    [[ -n $f ]] && sudo pacman -U --noconfirm "$f"
  done
  for s in "${DM_LINKS[@]}"; do
    svc_exists "$s" && svc_at_boot "$s"
  done
  if pacman -Q "${DM_REMOVED[@]}" &>/dev/null; then
    echo "put back the login screen that was there before (${DM_REMOVED[*]})"
  else
    echo "ERROR: could not put ${DM_REMOVED[*]} back: no login screen is set to start. Reinstall it before rebooting:  sudo pacman -S ${DM_REMOVED[*]}" >&2
  fi
  DM_REMOVED=() DM_LINKS=()
}

# dm_at_boot SERVICE... : these, and no other login screen, start at boot. Set
# for the next boot only (not "dinitctl enable" and the like, which start the
# service now and take the screen from the desktop this is running in).
dm_at_boot() {
  local s
  for s in "${DM_SERVICES[@]}"; do
    [[ " $* " == *" $s "* ]] || svc_not_at_boot "$s"
  done
  svc_at_boot "$@"
}

# Start greetd at boot
greetd_at_boot() {
  dm_at_boot greetd "$@"
  # Old name of the per-user service starter; userspawn replaced it and the
  # leftover link makes dinit warn at every boot
  [[ -L /etc/dinit.d/boot.d/dinit-user-spawn && ! -e /etc/dinit.d/boot.d/dinit-user-spawn ]] \
    && sudo rm -f /etc/dinit.d/boot.d/dinit-user-spawn
  return 0
}

# Artix has no greetd service for s6, so the toolbox supplies it there
greetd_service() {
  [[ $INIT == s6 ]] || return 0
  svc_define greetd process /usr/bin/greetd --need dbus --need logind < /dev/null
}

# The gnome-artix pacman repo: gnome-session-sysvinit built to work with GDM,
# and gdm-artix-support. It goes above [system] because pacman takes a package
# from the first repo that lists it, and galaxy has a gnome-session-sysvinit of
# its own that can't be installed next to GDM. Packages and database are signed,
# and the key is trusted for pacman here (it signs nothing else).
GNOME_ARTIX_SERVER=https://github.com/ilikehamradio/gnome-artix-packages/releases/download/stable
# The key its packages and database are signed with (used for nothing else).
# Carried here, not downloaded, so trusting it doesn't hinge on the network.
GNOME_ARTIX_KEY=95344B0F9B714C4C41178FCCC43771DEC5DBD0EF
gnome_artix_key() {
  sudo pacman-key --list-keys "$GNOME_ARTIX_KEY" &>/dev/null && return 0
  local key
  key=$(mktemp) || return 2
  cat > "$key" <<'KEY'
-----BEGIN PGP PUBLIC KEY BLOCK-----

mDMEayQoDxYJKwYBBAHaRw8BAQdAQ9a6b5XT9M8pUHsvHnda/6Ly2axrR1ovDIbH
I88rupq0WWdub21lLWFydGl4LXBhY2thZ2VzIChwYWNrYWdlIHNpZ25pbmcpIDwy
NDAwMDc2NDcraWxpa2VoYW1yYWRpb0B1c2Vycy5ub3JlcGx5LmdpdGh1Yi5jb20+
iJAEExYKADgWIQSVNEsPm3FMTEEXj8zEN3HexdvQ7wUCayQoDwIbAwULCQgHAgYV
CgkICwIEFgIDAQIeAQIXgAAKCRDEN3HexdvQ74EOAP9+Tgc9Vt3pnxh/Pb4Zv2Ue
k4quKKI0ZEf5DLfTTS9ijwEAvdL2lz2MoTWpmxU2MEa7hqnO82Oipx9ohYMDByBz
LAw=
=CHWx
-----END PGP PUBLIC KEY BLOCK-----
KEY
  if ! sudo pacman-key --add "$key" &>/dev/null; then
    rm -f "$key"
    echo "ERROR: could not add the gnome-artix signing key to pacman's keyring (has pacman-key --init been run?)." >&2
    return 2
  fi
  rm -f "$key"
  # Signing needs the keyring's own master key; a system set up without
  # "pacman-key --init" has none yet, and --init only adds what is missing
  if ! sudo pacman-key --lsign-key "$GNOME_ARTIX_KEY" &>/dev/null &&
    ! { sudo pacman-key --init &>/dev/null && sudo pacman-key --lsign-key "$GNOME_ARTIX_KEY" &>/dev/null; }; then
    sudo pacman-key --delete "$GNOME_ARTIX_KEY" &>/dev/null
    echo "ERROR: could not mark the gnome-artix signing key as trusted." >&2
    return 2
  fi
  echo "trusted the gnome-artix signing key $GNOME_ARTIX_KEY"
}
gnome_artix_repo() {
  local conf=/etc/pacman.conf
  gnome_artix_key || return 2
  if ! grep -q '^\[gnome-artix\]' "$conf"; then
    if grep -q '^\[system\]' "$conf"; then
      sudo sed -i "0,/^\[system\]/s||[gnome-artix]\nSigLevel = Required\nServer = $GNOME_ARTIX_SERVER\n\n[system]|" "$conf"
    else
      echo "ERROR: no [system] repo in $conf to put [gnome-artix] above; add it by hand." >&2
      return 2
    fi
    echo "added the [gnome-artix] repo to $conf"
  fi
  # -Syu, not -Sy: installing from a freshly synced database onto packages
  # that weren't upgraded with it is a partial upgrade
  sudo pacman -Syu --noconfirm || return 2
  if ! pacman -Sl gnome-artix &>/dev/null; then
    echo "ERROR: the [gnome-artix] repo did not sync; check $conf and your connection." >&2
    return 2
  fi
}

# Unlock gnome-keyring at login so apps like Nextcloud, Brave and gh stay
# signed in after a reboot. Without systemd nothing starts or unlocks the
# keyring: it starts locked the first time an app asks for a secret, and the
# app treats that as being signed out. greetd runs PAM under the service named
# in its config (default "greetd"), and pam_gnome_keyring unlocks the keyring
# named "login" with your login password.
greetd_pam_keyring() {
  local pam
  pam=$(sed -n 's/^[[:space:]]*service[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' /etc/greetd/config.toml 2>/dev/null | head -1)
  pam=/etc/pam.d/${pam:-greetd}
  [[ -f $pam ]] && ! grep -q pam_gnome_keyring "$pam" || return 0
  sudo cp "$pam" "$pam.bak"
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
    }' "$pam.bak" | sudo tee "$pam" >/dev/null
}

# Sound without user services. dinit starts PipeWire from the user's own dinit
# (userspawn or turnstile). The other inits have nothing that does: Artix's
# artix-pipewire-launcher is meant to be put in the desktop's autostart on
# runit and s6, and refuses to run on OpenRC. So one autostart entry for every
# desktop starts PipeWire, its PulseAudio side and WirePlumber inside the login
# session, after the session bus is up. Left out when something else is already
# set to start PipeWire (the launcher in an autostart entry, or OpenRC user
# services), and under GNOME, whose session leader starts them itself.
session_audio() {
  local d
  for d in /etc/xdg/autostart "${XDG_CONFIG_HOME:-$HOME/.config}/autostart"; do
    grep -qs artix-pipewire-launcher "$d"/*.desktop && return 0
  done
  [[ -e ${XDG_CONFIG_HOME:-$HOME/.config}/rc/runlevels/default/pipewire ]] && return 0
  pkg_install pipewire pipewire-pulse wireplumber || return 0
  put_file --sudo /usr/local/lib/session-audio 755 <<'EOF' || true
#!/bin/sh
# Start PipeWire for this login session (see artix-toolbox.sh, session_audio).
# Does nothing when it is already running.
pgrep -u "$(id -u)" -x pipewire >/dev/null && exit 0
pipewire >/dev/null 2>&1 &
pipewire -c pipewire-pulse.conf >/dev/null 2>&1 &
# WirePlumber needs PipeWire's socket
i=0
while [ ! -S "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/pipewire-0" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
pgrep -u "$(id -u)" -x wireplumber >/dev/null || wireplumber >/dev/null 2>&1 &
exit 0
EOF
  put_file --sudo /etc/xdg/autostart/session-audio.desktop <<'EOF' || true
[Desktop Entry]
Type=Application
Name=PipeWire
Comment=Sound for this login session
Exec=/usr/local/lib/session-audio
NoDisplay=true
NotShowIn=GNOME;
X-KDE-autostart-phase=1
EOF
  return 0
}

# One session bus at $XDG_RUNTIME_DIR/bus, shared by the desktop, pipewire /
# wireplumber and gnome-keyring's org.freedesktop.secrets, instead of a second,
# private one that can't see pipewire or the keyring. COSMIC's start-cosmic and
# GNOME's gnome-session both go through a login shell, and the hook below
# starts the bus there.
#
# It must run inside the elogind login session, not under userspawn's dinit:
# apps the bus starts (D-Bus activation: GNOME Console, Files...) land in the
# bus's cgroup, and outside the session's cgroup polkit sees them as neither
# active nor local. Then e.g. "flatpak install" fails with "Flatpak system
# operation Deploy not allowed for user", with no password prompt. So the hook
# starts the bus, and replaces one left outside a live session (dinit's own,
# or one from an earlier login); the user dinit "dbus" service only waits for it.
#
# Not under GDM ($GDMSESSION): by the time the login shell runs, GDM and
# gnome-session are already connected to a bus, and replacing it there ends the
# login. gnome-session-sysvinit from gnome-artix starts the in-session bus at
# the same path itself.
dbus_user_bus() {
  local cfg="${XDG_CONFIG_HOME:-$HOME/.config}/dinit.d" changed=
  put_file --sudo /etc/profile.d/dbus-user-bus.sh <<'EOF' && changed=1
# Session D-Bus for a graphical login, run inside the elogind login session so
# polkit sees the apps it starts as active and local (see artix-toolbox.sh)
if [ -z "$GDMSESSION" ] && [ -z "$DBUS_SESSION_BUS_ADDRESS" ] && [ -n "$XDG_RUNTIME_DIR" ] && [ -n "$XDG_SESSION_ID" ]; then
  case $XDG_SESSION_TYPE in wayland|x11)
    _bus=$XDG_RUNTIME_DIR/bus
    # PID of the bus already on that socket, if any
    _pid=$(dbus-send --bus="unix:path=$_bus" --dest=org.freedesktop.DBus --print-reply=literal \
      /org/freedesktop/DBus org.freedesktop.DBus.GetConnectionUnixProcessID string:org.freedesktop.DBus 2>/dev/null)
    _pid=${_pid##* }
    if [ -n "$_pid" ]; then
      # Keep it only if it lives in a session that is still logged in
      _cg=$(sed -n 's|^0::/||p' /proc/"$_pid"/cgroup 2>/dev/null)
      case $_cg in
        '' | *[!0-9]*) _state= ;;
        *) _state=$(loginctl show-session "$_cg" -p State --value 2>/dev/null) ;;
      esac
      case $_state in active | online) ;; *)
        kill "$_pid" 2>/dev/null
        _i=0
        while kill -0 "$_pid" 2>/dev/null && [ $_i -lt 30 ]; do sleep 0.1; _i=$((_i + 1)); done
        _pid= ;;
      esac
    fi
    if [ -z "$_pid" ]; then
      rm -f "$_bus"
      dbus-daemon --session --fork --address="unix:path=$_bus" >/dev/null 2>&1
      _i=0
      while [ ! -S "$_bus" ] && [ $_i -lt 50 ]; do sleep 0.1; _i=$((_i + 1)); done
    fi
    [ -S "$_bus" ] && export DBUS_SESSION_BUS_ADDRESS="unix:path=$_bus"
    unset _bus _pid _cg _state _i
    ;;
  esac
fi
EOF

  if [[ $INIT != dinit ]]; then
    session_audio
    [[ -n $changed ]] && note "Session bus moved into the login session: log out and back in for it to take effect."
    return 0
  fi
  put_file --sudo /usr/local/lib/wait-session-bus 755 <<'EOF' && changed=1
#!/bin/sh
# User dinit "dbus" service (see artix-toolbox.sh): the login session starts the
# session bus (/etc/profile.d/dbus-user-bus.sh); this waits for it so pipewire
# and wireplumber start after it. Never fails: without one (a text-console
# login) they start without a session bus.
bus=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/bus
i=0
while [ $i -lt 150 ]; do
  if dbus-send --bus="unix:path=$bus" --dest=org.freedesktop.DBus --print-reply \
       /org/freedesktop/DBus org.freedesktop.DBus.GetId >/dev/null 2>&1; then
    DBUS_SESSION_BUS_ADDRESS="unix:path=$bus" dinitctl setenv DBUS_SESSION_BUS_ADDRESS || :
    exit 0
  fi
  sleep 0.1
  i=$((i + 1))
done
exit 0
EOF

  # Shadows /etc/dinit.d/user/dbus (dbus-dinit-user): user dinit reads
  # ~/.config/dinit.d first, and pipewire's "depends-on = dbus" finds this one.
  # Not reloaded now: stopping the running bus would take the desktop with it.
  put_file "$cfg/dbus" <<'EOF' && changed=1
# Written by the Artix Linux Toolbox. The session bus belongs to the login
# session (/etc/profile.d/dbus-user-bus.sh); this only waits for it.
type    = scripted
command = /usr/local/lib/wait-session-bus
EOF
  [[ -n $changed ]] && note "Session bus moved into the login session: log out and back in for it to take effect."
  return 0
}

# A keyring made before the PAM fix (e.g. "Default_Keyring") won't be unlocked
# by PAM. Rename it to "login" and give it your login password in Seahorse.
keyring_name_note() {
  if [[ -d ~/.local/share/keyrings && ! -f ~/.local/share/keyrings/login.keyring ]] \
     && compgen -G ~/.local/share/keyrings/'*.keyring' >/dev/null; then
    note "Your keyring is not named 'login', so login won't unlock it. Close apps using it, then:
  pkill -x gnome-keyring-d; cd ~/.local/share/keyrings
  mv <Name>.keyring login.keyring; printf login > default
and in Seahorse set its password to your login password."
  fi
  return 0
}

# Remove KDE / Plasma, then its leftover config, data and cache. $1 names the
# ~/.config backup that still has the config. Returns 1 when pacman failed;
# the config is then left alone, so KDE isn't left installed but unconfigured.
remove_kde() {
  local backup=$1 kde_pkgs qt_pkgs
  # Keep these GPU tools when their KDE parent goes
  mark_explicit mesa-utils vulkan-tools

  kde_pkgs=$( { pacman -Qqg plasma kde-applications 2>/dev/null; \
    printf '%s\n' kwallet artix-plasma-splash artix-sddm-theme kaccounts-providers kaccounts-integration \
      kio-gdrive kdialog kdoctools kwayland-integration sddm $(svc_pkg_any sddm) powerdevil print-manager \
      spectacle partitionmanager transmission-qt akonadi kdepim-runtime akonadi-calendar; } | sort -u | while read -r p; do pacman -Q "$p" &>/dev/null && echo "$p"; done )
  # -c (cascade): KDE libraries outside these lists (kio, libkgapi, pimcommon,
  # purpose...) depend on kwallet/plasma-activities/kaccounts, and without it
  # pacman refuses the whole transaction and nothing is removed.
  if [[ -n $kde_pkgs ]] && ! sudo pacman -Rnsc --noconfirm $kde_pkgs; then
    echo "warning: KDE package removal failed; check pacman output above" >&2
    return 1
  fi

  qt_pkgs=$(installed_of accounts-qml-module plasma-wayland-protocols qt6-sensors qt5-quickcontrols \
    artix-community-presets artix-qt-presets qt6gtk2)
  [[ -n $qt_pkgs ]] && { sudo pacman -Rns --noconfirm $qt_pkgs || echo "warning: leftover Qt package removal failed" >&2; }

  # GTK torrent client in place of the Qt one
  pkg_install transmission-gtk

  # What plasma_kwallet set up: with ksecretd gone, its claim on the secret
  # service would keep gnome-keyring from starting on demand
  grep -qs ksecretd ~/.local/share/dbus-1/services/org.freedesktop.secrets.service \
    && rm -f ~/.local/share/dbus-1/services/org.freedesktop.secrets.service
  rm -f ~/.config/autostart/zz-kwallet-pam-unlock.desktop
  # SDDM's account and what it remembered
  if ! have_pkg sddm; then
    drop_account sddm sddm
    sudo rm -rf /var/lib/sddm
  fi

  # No KDE left to remove (cleaned up on an earlier run): leave config that
  # other apps have since created alone
  [[ -n $kde_pkgs ]] || return 0
  drop_orphans

  # Leftover KDE config, data and cache (~/.config.$backup still has the config)
  (cd ~/.config && rm -rf arkrc baloofileinformationrc baloofilerc dolphinrc gwenviewrc kactivitymanagerdrc \
    kactivitymanagerd-statsrc kate kate-externaltoolspluginrc katerc kateschemarc katevirc kcminputrc \
    kconf_updaterc kded5rc kdedefaults kdeglobals kglobalshortcutsrc kiorc konsolerc konsolesshconfig \
    konversationrc kservicemenurc ksmserverrc ktimezonedrc ktrashrc kwalletrc kwinoutputconfig.json kwinrc \
    kwinrulesrc kwriterc okularpartrc okularrc plasma-localerc plasmanotifyrc \
    plasma-org.kde.plasma.desktop-appletsrc plasmaparc plasmashellrc plasma-welcomerc plasma-workspace \
    powermanagementprofilesrc spectaclerc Trolltech.conf xdg-desktop-portal-kderc \
    akonadi akonadi_*rc akonadi-firstrunrc bluedevilglobalrc emaildefaults kalendaracrc katemetainfos KDE \
    kdeglobals.bak* kmail2rc kmailsearchindexingrc korganizerrc merkurorc krdcrc okular-generator-popplerrc plasma-nm \
    powerdevil.notifyrc powerdevilrc qt5ct session gtkrc gtkrc-2.0 xsettingsd)
  # kwalletd is not in this list: the wallet with the saved passwords stays,
  # like gnome-keyring's files do
  (cd ~/.local/share && rm -rf baloo dolphin gwenview kactivitymanagerd kate kded6 kio klipper knewstuff3 \
    konsole krunnerstaterc okular plasma plasma-systemmonitor sddm \
    akonadi akonadi_* ark color-schemes contacts kmail2 krdc kscreen kwin kwrite local-mail \
    user-places.xbel.bak user-places.xbel.tbcache)
  rm -rf ~/.cache/{akonadi_*,kcmshell6,KDE,kmail2,org.kde.*,plasma.emojier,qtshadercache-*} \
    ~/.gtkrc-2.0 ~/.gtkrc-2.0-kde4 ~/.kde ~/.kde4
  rm -rf ~/.cache/{kpackage-knshandler,krunner,kscreenlocker_greet,kscreen_osd_service,ksmserver-logout-greeter,ksplash,ksvg-elements,kwin,kwinsession.kcache,plasmashell,plasma-systemmonitor,plasma_theme_default.kcache,plasma_theme_oxygen.kcache} ~/.cache/ksycoca6_*
  rm -f ~/kscreenlocker-*-patched.pkg.tar.zst
  sudo rm -f /etc/pam.d/kde
  echo "removed KDE (its config is backed up in ~/.config.$backup)"
}

# Remove GNOME: groups gnome and gnome-extra plus the pieces the GNOME tasks
# install, minus KEEP (packages, or patterns like 'gvfs.*'). Anything a package
# outside GNOME still needs is kept. dconf is left alone: GTK apps share it.
# Sets REMOVED; returns 1 when pacman failed.
remove_gnome() {
  local keep pkgs
  keep=$(IFS='|'; echo "$*")
  pkgs=$( { pacman -Sgq gnome gnome-extra 2>/dev/null; printf '%s\n' gnome-session-sysvinit gnome-shell \
      mutter gnome-shell-extensions gnome-tweaks gnome-browser-connector extension-manager esettingsd \
      greetd-tuigreet greetd-regreet sway gdm $(svc_pkg_any gdm) gdm-artix-support; } | sort -u | grep -vxE "${keep:-^$}" )
  if ! remove_set $pkgs; then
    echo "warning: GNOME package removal failed; check pacman output above" >&2
    return 1
  fi
  # The gnome-artix repo only carries GNOME's login pieces; drop it with them
  if ! have_pkg gnome-session-sysvinit && ! have_pkg gdm-artix-support && grep -q '^\[gnome-artix\]' /etc/pacman.conf 2>/dev/null; then
    sudo sed -i '/^\[gnome-artix\]$/,/^$/d' /etc/pacman.conf
    echo "removed the [gnome-artix] repo from /etc/pacman.conf"
    # and the key it was trusted with
    sudo pacman-key --list-keys "$GNOME_ARTIX_KEY" &>/dev/null && sudo pacman-key --delete "$GNOME_ARTIX_KEY" &>/dev/null
  fi
  # The login screen's and remote login's accounts and state
  if ! have_pkg gdm; then
    drop_account gdm gdm gdm-greeter
    sudo rm -rf /var/lib/gdm
  fi
  if ! have_pkg gnome-remote-desktop; then
    drop_account gnome-remote-desktop gnome-remote-desktop
    sudo rm -rf /var/lib/gnome-remote-desktop
  fi
  # esettingsd replaced blocaled; put it back for locale and keyboard settings
  [[ " $REMOVED " == *" esettingsd "* ]] && ! have_pkg esettingsd && pkg_install blocaled
  [[ -n $REMOVED ]] || return 0
  drop_orphans
  # GNOME Shell extensions (and Extension Manager), the Files shred script,
  # the login screen's memory and config
  rm -rf ~/.local/share/gnome-shell ~/.local/share/nautilus ~/.config/nautilus \
    ~/.local/share/gnome-settings-daemon ~/.local/share/gnome-remote-desktop ~/.cache/gnome-software
  # GNOME Shell's, Mutter's and the GNOME apps' settings (extensions, dash,
  # window rules). The appearance keys GTK apps share stay: the new desktop's
  # look task resets those. dconf needs a session bus.
  if [[ -n ${DBUS_SESSION_BUS_ADDRESS:-} ]]; then
    local k
    for k in shell mutter nautilus Console TextEditor Loupe software; do dconf reset -f "/org/gnome/$k/"; done
  fi
  flatpak info com.mattjakeman.ExtensionManager &>/dev/null \
    && sudo flatpak uninstall -y --noninteractive com.mattjakeman.ExtensionManager
  sudo rm -rf /var/cache/tuigreet /var/lib/regreet /var/log/regreet /etc/greetd/sway-config /etc/greetd/regreet.toml
  echo "removed GNOME"
}

# Remove SnapPea (COSMIC's screenshot tool, built from source and installed
# with "just install", so no package tracks it) and its source checkout
remove_snappea() {
  local f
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
  return 0
}

# Everything COSMIC leaves outside its packages: the login helper's service,
# account and data, the session log hook, the polkit link, Network+ and
# SnapPea files, portal config, the Flatpak remote, generated GTK theme files,
# Qt color schemes, file associations, and its config, state and cache. For
# use once COSMIC's packages are gone; ~/.config.pre-* still has the config.
# pacman leaves the accounts a package's sysusers file made, and the state
# they own. drop_account PACKAGE ACCOUNT... removes them once PACKAGE is gone.
drop_account() {
  local pkg=$1 a; shift
  have_pkg "$pkg" && return 0
  for a; do
    getent passwd "$a" >/dev/null && sudo userdel "$a"
    getent group "$a" >/dev/null && sudo groupdel "$a"
  done
  return 0
}

# What greetd leaves once its package is gone: edited config (pacman keeps it
# as .pacsave), its "greeter" account, its log, and on s6 the service written
# for it here.
purge_greetd() {
  have_pkg greetd && return 0
  sudo rm -rf /etc/greetd /var/lib/greetd /var/log/dinit/greetd.log
  [[ $INIT != s6 ]] || svc_undefine greetd
  drop_account greetd greeter
}

purge_cosmic_files() {
  local f
  purge_greetd
  svc_undefine cosmic-greeter-daemon
  sudo rm -f /var/log/cosmic-greeter-daemon.log \
    /var/log/dinit/cosmic-greeter-daemon.log /etc/profile.d/cosmic-session-log.sh \
    /etc/greetd/cosmic-greeter.toml.pacsave
  # cosmic-greeter's system account and home (pacman leaves sysusers accounts)
  if ! have_pkg cosmic-greeter; then
    getent passwd cosmic-greeter >/dev/null && sudo userdel cosmic-greeter
    getent group cosmic-greeter >/dev/null && sudo groupdel cosmic-greeter
    sudo rm -rf /var/lib/cosmic-greeter
  fi
  # The Num Lock default written for cosmic-comp (and anything else left in
  # /usr/share/cosmic once the packages that own it are gone)
  if ! have_pkg cosmic-comp && [[ -d /usr/share/cosmic ]] && ! pacman -Qo /usr/share/cosmic &>/dev/null; then
    sudo rm -rf /usr/share/cosmic
  fi

  # polkit helper link COSMIC's agent needed (only ours: no package owns it)
  if [[ -L /usr/libexec/polkit-agent-helper-1 ]] && ! pacman -Qo /usr/libexec/polkit-agent-helper-1 &>/dev/null; then
    sudo rm -f /usr/libexec/polkit-agent-helper-1
  fi

  # Network+: its nm-connection-editor shim and the connection editor copied
  # in by hand before it was packaged
  grep -qs cosmic-connection-editor /usr/local/bin/nm-connection-editor && sudo rm -f /usr/local/bin/nm-connection-editor
  for f in /usr/bin/cosmic-connection-editor /usr/share/applications/io.github.ilikehamradio.CosmicConnectionEditor.desktop; do
    [[ -e $f ]] && ! pacman -Qo "$f" &>/dev/null && sudo rm -f "$f"
  done
  # Stale VPN prompt fields COSMIC's applet stored, which make NetworkManager
  # reuse an old MFA challenge and fail the login
  if sudo grep -qsE '^x-(vpn-message|dynamic-challenge)' /etc/NetworkManager/system-connections/*.nmconnection; then
    sudo sed -i -E '/^x-(vpn-message|dynamic-challenge)/d' /etc/NetworkManager/system-connections/*.nmconnection
    sudo nmcli connection reload
  fi

  remove_snappea
  remove_cosmic_flatpaks

  # Portal config. portals.conf was a copy of cosmic-portals.conf; left in
  # place it makes the portal skip the new desktop's file pickers and screenshots.
  rm -f ~/.config/xdg-desktop-portal/cosmic-portals.conf ~/.config/xdg-desktop-portal/portals.conf.cosmic
  grep -qs 'default=cosmic' ~/.config/xdg-desktop-portal/portals.conf && rm -f ~/.config/xdg-desktop-portal/portals.conf
  rmdir ~/.config/xdg-desktop-portal 2>/dev/null

  # GTK theme files COSMIC generated: they override the new desktop's colors in
  # every GTK app
  for f in ~/.config/gtk-3.0/gtk.css ~/.config/gtk-3.0/gtk-dark.css ~/.config/gtk-4.0/gtk.css ~/.config/gtk-4.0/gtk-dark.css; do
    [[ "$(head -1 "$f" 2>/dev/null)" == '/* GENERATED BY COSMIC */' ]] && rm -f "$f"
    # gtk.css can be a link into the folder removed below
    [[ -L $f && "$(readlink "$f")" == */gtk-4.0/cosmic/* ]] && rm -f "$f"
  done
  rm -rf ~/.config/gtk-4.0/cosmic

  # Qt color schemes COSMIC wrote for qt5ct/qt6ct, and the settings using them
  rm -f ~/.config/qt5ct/colors/Cosmic*.conf ~/.config/qt6ct/colors/Cosmic*.conf
  for f in ~/.config/qt5ct/qt5ct.conf ~/.config/qt6ct/qt6ct.conf; do
    grep -qs '^color_scheme_path=.*/Cosmic' "$f" && sed -i '/^color_scheme_path=.*\/Cosmic/d' "$f"
  done
  # Without qt5ct/qt6ct installed nothing reads those settings: COSMIC wrote
  # them, the user did not
  for f in qt5ct qt6ct; do
    have_pkg "$f" && continue
    rm -f ~/.config/"$f/$f.conf"
    rmdir ~/.config/"$f"/colors ~/.config/"$f" 2>/dev/null || true
  done

  # File associations pointing at COSMIC apps (the new desktop's defaults are
  # set later in the run)
  rm -f ~/.config/cosmic-mimeapps.list
  if grep -qs 'com\.system76\.Cosmic' ~/.config/mimeapps.list; then
    sed -i -E 's/com\.system76\.Cosmic[A-Za-z]*\.desktop;?//g; /^[^=[]+=$/d' ~/.config/mimeapps.list
  fi

  # COSMIC config, state, data and cache (panel, dock, theme, session log,
  # launcher, its dconf database)
  rm -rf ~/.config/cosmic ~/.config/cosmic-initial-setup-done ~/.config/dconf/cosmic \
    ~/.local/state/cosmic ~/.local/state/cosmic-comp ~/.local/state/cosmic-session.log* \
    ~/.local/state/pop-launcher ~/.local/share/cosmic ~/.local/share/pop-launcher \
    ~/.cache/cosmic-* ~/.cache/pop-launcher
  return 0
}

# --- Appearance -------------------------------------------------------------
# Each desktop leaves theme settings behind that the next one picks up (KDE's
# GTK settings.ini and Breeze cursor, COSMIC's generated gtk.css, Artix's
# presets). The look tasks put a desktop back on its own defaults. Nothing is
# deleted: old files are moved into a dated backup folder.

look_backup_dir() { echo "${XDG_STATE_HOME:-$HOME/.local/state}/artix-toolbox/look-backup-$(date +%Y%m%d)"; }

# move_aside PATH... : move each that exists into the backup folder, under the
# same path relative to $HOME
move_aside() {
  local dir p rel
  dir=$(look_backup_dir)
  for p; do
    [[ -e $p || -L $p ]] || continue
    rel=${p#"$HOME"/}
    mkdir -p "$dir/$(dirname "$rel")"
    rm -rf "${dir:?}/$rel"
    mv -f "$p" "$dir/$rel" && echo "moved aside: $p"
  done
  return 0
}

# Artix's GTK presets replace GNOME's defaults system-wide (Artix-dark theme,
# "Premium" cursor, matefaenza icons, Artix wallpaper, window-list extension),
# so resetting your own settings would land on those again
drop_artix_presets() {
  have_pkg artix-gtk-presets || return 0
  remove_set artix-gtk-presets artix-desktop-presets || return 1
  sudo dconf update 2>/dev/null
  sudo glib-compile-schemas /usr/share/glib-2.0/schemas 2>/dev/null
  return 0
}

# GTK and Qt theme files any desktop or theming tool left in your home, a
# fontconfig override (e.g. LXQt's, which forces DPI and hinting) and a Qt
# platform theme forced on every session. GTK's Files bookmarks are kept.
reset_toolkit_look() {
  move_aside ~/.config/gtk-3.0/{gtk.css,gtk-dark.css,colors.css,settings.ini,gtk.css.bak} \
    ~/.config/gtk-4.0/{gtk.css,gtk-dark.css,colors.css,settings.ini,gtk.css.bak,libadwaita.css,libadwaita-tweaks.css,cosmic} \
    ~/.gtkrc-2.0 ~/.gtkrc-2.0-kde4 ~/.config/gtkrc ~/.config/gtkrc-2.0 \
    ~/.icons/default/index.theme ~/.local/share/icons/default/index.theme \
    ~/.config/qt5ct ~/.config/qt6ct ~/.config/Kvantum \
    ~/.config/fontconfig/fonts.conf
  if grep -q '^QT_QPA_PLATFORMTHEME=' /etc/environment 2>/dev/null; then
    [[ -f /etc/environment.toolbox.bak ]] || sudo cp /etc/environment /etc/environment.toolbox.bak
    sudo sed -i '/^QT_QPA_PLATFORMTHEME=/d' /etc/environment
    echo "removed QT_QPA_PLATFORMTHEME from /etc/environment (backup: /etc/environment.toolbox.bak)"
  fi
  return 0
}

# set_default_terminal DESKTOP APP.desktop : the terminal apps and desktops
# open (xdg-terminal-exec spec, which GLib and the desktops follow)
set_default_terminal() {
  local cfg=${XDG_CONFIG_HOME:-$HOME/.config}
  mkdir -p "$cfg"
  printf '%s\n' "$2" > "$cfg/$1-xdg-terminals.list"
  printf '%s\n' "$2" > "$cfg/xdg-terminals.list"
  echo "default terminal: $2"
}

# Apps installed from COSMIC's Flatpak remote, and the remote
remove_cosmic_flatpaks() {
  flatpak remotes --user --columns=name 2>/dev/null | grep -qx cosmic || return 0
  local apps
  apps=$(flatpak list --user --app --columns=application,origin 2>/dev/null | awk '$2 == "cosmic" { print $1 }')
  [[ -n $apps ]] && flatpak uninstall --user -y --noninteractive $apps
  flatpak remote-delete --user --force cosmic
  return 0
}

# GNOME's appearance keys, which GTK apps on every desktop read, back to their
# defaults. Needs a session bus.
reset_gnome_keys() {
  local k
  for k in gtk-theme icon-theme cursor-theme cursor-size color-scheme accent-color font-name \
           document-font-name monospace-font-name; do
    gsettings reset org.gnome.desktop.interface "$k" 2>/dev/null
  done
  for k in picture-uri picture-uri-dark picture-options primary-color secondary-color color-shading-type; do
    gsettings reset org.gnome.desktop.background "$k" 2>/dev/null
    gsettings reset org.gnome.desktop.screensaver "$k" 2>/dev/null
  done
  for k in theme button-layout titlebar-font; do
    gsettings reset org.gnome.desktop.wm.preferences "$k" 2>/dev/null
  done
  gsettings reset org.gnome.shell.extensions.user-theme name 2>/dev/null
  return 0
}

# Install paru (AUR helper) if it isn't installed yet
ensure_paru() {
  command -v paru >/dev/null && return 0
  pkg_install base-devel git || return 1
  local dir rc
  dir=$(mktemp -d)
  git clone https://aur.archlinux.org/paru.git "$dir/paru" && (cd "$dir/paru" && makepkg -si --noconfirm)
  rc=$?
  rm -rf "$dir"
  return $rc
}

# Install packages from the AUR (or the repos) through paru
aur_install() { ensure_paru && paru -S --needed --noconfirm "$@"; }

# Messages for the summary at the end of the run (tasks run in subshells)
note() { [[ -n ${NOTES_FILE:-} ]] && printf '%s\n' "$*" >> "$NOTES_FILE"; echo "NOTE: $*"; return 0; }

# A task that can only finish from inside the new desktop: say why (in the
# log) and return 3, which the summary shows as waiting for the next run.
# Use as: defer "reason"; return
defer() { echo "LATER: $*"; return 3; }

# --- Saved passwords: gnome-keyring <-> KWallet -------------------------------
# GNOME and COSMIC keep saved passwords in gnome-keyring, Plasma in KWallet.
# Both answer the Secret Service API on the session bus, so a move to or from
# Plasma can carry them over without touching either store's files: read them
# from the old store while still in the old desktop, write them into the new
# store at the first login to the new desktop. In between (there is a reboot)
# they wait in a file only the user can read, which is wiped whether the copy
# works or not. The old store's files are never changed or deleted.
SECRETS_TRANSFER=${XDG_STATE_HOME:-$HOME/.local/state}/artix-toolbox/secrets-transfer.json
declare -gA SECRETS_NAME=([gnome-keyring]="gnome-keyring" [kwallet]="KWallet")
declare -gA SECRETS_FILES=([gnome-keyring]="$HOME/.local/share/keyrings" [kwallet]="$HOME/.local/share/kwalletd")

# Which store answers org.freedesktop.secrets: gnome-keyring, kwallet, or
# nothing. Asking starts the store the session is set up for.
secrets_owner() {
  local pid
  [[ -n ${DBUS_SESSION_BUS_ADDRESS:-} ]] || return 0
  dbus-send --session --dest=org.freedesktop.secrets --print-reply /org/freedesktop/secrets \
    org.freedesktop.DBus.Peer.Ping &>/dev/null || true
  pid=$(dbus-send --session --dest=org.freedesktop.DBus --print-reply=literal /org/freedesktop/DBus \
    org.freedesktop.DBus.GetConnectionUnixProcessID string:org.freedesktop.secrets 2>/dev/null | awk '{print $2}')
  [[ -n $pid ]] || return 0
  case $(ps -o comm= -p "$pid" 2>/dev/null) in
    gnome-keyring*) echo gnome-keyring ;;
    ksecretd*|kwalletd*) echo kwallet ;;
  esac
  return 0
}

secrets_wipe() {
  [[ -e $SECRETS_TRANSFER ]] || return 0
  shred -u "$SECRETS_TRANSFER" 2>/dev/null || rm -f "$SECRETS_TRANSFER"
}

# secrets_helper export FILE: every item of every unlocked collection -> FILE
#   (mode 600); prints "COPIED SKIPPED".
# secrets_helper import FILE: FILE -> the default collection; prints
#   "COPIED FAILED"; exits 3 when the store stays locked, 4 when items failed.
secrets_helper() {
  python3 - "$@" <<'PY'
import base64, json, os, sys
import secretstorage

cmd, path = sys.argv[1], sys.argv[2]
conn = secretstorage.dbus_init()

def items_of(col):
    # One by one: a store can list an item that is gone by the time it is
    # read (gnome-keyring does), and that must not end the whole copy.
    for p in col._collection.get_property("Items"):
        try:
            yield secretstorage.Item(conn, p, col.session)
        except Exception:
            yield None

def unlocked(col):
    if col.is_locked():
        try:
            col.unlock()
        except Exception:
            pass
    return not col.is_locked()

if cmd == "export":
    items, skipped = [], 0
    for col in secretstorage.get_all_collections(conn):
        if col.collection_path.endswith("/session"):
            continue
        if not unlocked(col):
            skipped += len(list(items_of(col)))
            continue
        for it in items_of(col):
            if it is None:
                skipped += 1
                continue
            try:
                items.append({
                    "label": it.get_label(),
                    "attributes": dict(it.get_attributes()),
                    "secret": base64.b64encode(it.get_secret()).decode(),
                    "content_type": it.get_secret_content_type(),
                })
            except Exception:
                skipped += 1
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(items, f)
    print(len(items), skipped)
elif cmd == "import":
    with open(path) as f:
        items = json.load(f)
    col = secretstorage.get_default_collection(conn)
    if not unlocked(col):
        sys.exit(3)
    done = failed = 0
    for e in items:
        try:
            col.create_item(e["label"], e["attributes"], base64.b64decode(e["secret"]),
                            replace=bool(e["attributes"]),
                            content_type=e.get("content_type") or "text/plain")
            done += 1
        except Exception:
            failed += 1
    print(done, failed)
    sys.exit(4 if failed else 0)
PY
}

# migrate_secrets FROM TO DESKTOP: FROM and TO are gnome-keyring or kwallet,
# DESKTOP the one being moved to. Run twice: in the old desktop it copies out
# and waits; in the new one it copies in.
migrate_secrets() {
  local from=$1 to=$2 desktop=$3 f=$SECRETS_TRANSFER owner out n=0 bad=0 rc=0
  owner=$(secrets_owner)
  if [[ ! -e $f ]]; then
    if [[ $(current_desktop) == "$desktop" ]]; then
      echo "already on the new desktop with nothing copied out of ${SECRETS_NAME[$from]}; nothing to do"
      return 0
    fi
    if [[ $owner != "$from" ]]; then
      echo "${SECRETS_NAME[$from]} is not the password store in use here; nothing to copy"
      return 0
    fi
    if ! have_pkg python-secretstorage; then
      pkg_install python-secretstorage || return 1
      mkdir -p "${f%/*}" && : > "$f.pkg"
    fi
    mkdir -p "${f%/*}"
    if ! out=$(secrets_helper export "$f"); then
      secrets_wipe
      echo "ERROR: could not read the saved passwords from ${SECRETS_NAME[$from]}; nothing was copied (they are untouched)." >&2
      return 1
    fi
    read -r n bad <<<"$out"
    (( bad )) && echo "warning: $bad saved passwords in ${SECRETS_NAME[$from]} could not be read (locked, or gone) and were left out" >&2
    if (( ! n )); then
      secrets_wipe
      echo "${SECRETS_NAME[$from]} holds no saved passwords; nothing to copy"
      return 0
    fi
    echo "copied $n saved passwords out of ${SECRETS_NAME[$from]}"
    defer "they go into ${SECRETS_NAME[$to]} at the first login to the new desktop"; return
  fi
  if [[ $(current_desktop) != "$desktop" ]]; then
    defer "the saved passwords go into ${SECRETS_NAME[$to]} at the first login to the new desktop"; return
  fi
  # The old store's service can still hold the bus name after its package went
  if [[ $owner == "$from" ]]; then
    case $from in
      gnome-keyring) have_pkg gnome-keyring || pkill -x -u "$USER" gnome-keyring-d ;;
      kwallet) have_pkg kwallet || pkill -x -u "$USER" ksecretd ;;
    esac
    sleep 2
    owner=$(secrets_owner)
  fi
  if [[ $owner == "$to" ]]; then
    out=$(secrets_helper import "$f") || rc=$?
    read -r n bad <<<"${out:-0 0}"
  else
    rc=5
  fi
  secrets_wipe
  if [[ -e $f.pkg ]]; then
    rm -f "$f.pkg"
    sudo pacman -Rns --noconfirm python-secretstorage &>/dev/null || true
  fi
  if (( rc == 0 )); then
    echo "copied $n saved passwords into ${SECRETS_NAME[$to]}"
    note "Your saved passwords were copied into ${SECRETS_NAME[$to]}. Apps that look them up through the Secret Service (libsecret, secret-tool, gh) find them as before. Browsers do not: Brave, Chrome and Chromium keep their own key in a way that does not carry over, so they ask you to sign in to sites once more."
    return 0
  fi
  case $rc in
    3) echo "ERROR: ${SECRETS_NAME[$to]} stayed locked, so nothing was copied in." >&2 ;;
    4) echo "ERROR: $bad of $((n + bad)) saved passwords could not be written into ${SECRETS_NAME[$to]}." >&2 ;;
    5) echo "ERROR: ${SECRETS_NAME[$to]} is not answering as the password store in this session, so nothing was copied in." >&2 ;;
    *) echo "ERROR: copying the saved passwords into ${SECRETS_NAME[$to]} failed." >&2 ;;
  esac
  note "Not all saved passwords reached ${SECRETS_NAME[$to]}. Nothing is lost: the originals are still in ${SECRETS_FILES[$from]} (${SECRETS_NAME[$from]}'s own files, untouched). The copy made for the move was deleted."
  return 1
}

# =============================================================================
# Task registry. Tasks run in the order they're registered here, which is the
# order the old per-desktop scripts ran them in: system update, the desktop's
# own setup, the general tasks, then the desktop's late steps (dock/dash pins
# after Brave is installed, removing the old desktops, default apps).
# =============================================================================
TASK_IDS=()
declare -gA TASK_SECTION=() TASK_LABEL=() TASK_DEFAULT=()

# task ID SECTION LABEL [on|off]
task() {
  TASK_IDS+=("$1")
  TASK_SECTION[$1]=$2
  TASK_LABEL[$1]=$3
  TASK_DEFAULT[$1]=${4:-on}
}

DESKTOPS=(cosmic plasma gnome)
declare -gA DESKTOP_NAME=([cosmic]=COSMIC [plasma]="KDE Plasma" [gnome]=GNOME)
declare -gA DESKTOP_XDG=([cosmic]=COSMIC [plasma]=KDE [gnome]=GNOME)

# --- System -------------------------------------------------------------------
task update general "System update first (pacman -Syu)"
# Bring the system up to date first: installing onto a stale package database
# is a partial upgrade, which Arch-based systems don't support.
task_update() { sudo pacman -Syu --noconfirm; }

# =============================================================================
# COSMIC
# =============================================================================
task cosmic_desktop cosmic "Install COSMIC (without COSMIC Store)"
task_cosmic_desktop() {
  # From Artix's galaxy repo. The whole cosmic group except cosmic-store: Haul
  # replaces it.
  pkg_install $(pacman -Sgq cosmic | grep -vx cosmic-store) cosmic-session gnome-keyring || return 2
  backup_config pre-cosmic
}

task cosmic_greeter cosmic "Login screen: greetd + cosmic-greeter on VT 7"
task_cosmic_greeter() {
  dm_fetch greetd $(svc_pkg greetd) cosmic-greeter || return 2
  dm_remove $(svc_pkg sddm gdm)
  pkg_install greetd $(svc_pkg greetd) cosmic-greeter
  greetd_service
  if ! svc_exists greetd; then
    echo "ERROR: greetd-$INIT did not install." >&2
    dm_restore "$(svc_pkg greetd)"
    return 2
  fi
  if ! grep -q 'cosmic-greeter-start' /etc/greetd/config.toml 2>/dev/null; then
    [[ -f /etc/greetd/config.toml ]] && sudo cp /etc/greetd/config.toml /etc/greetd/config.toml.bak
    sudo cp /etc/greetd/cosmic-greeter.toml /etc/greetd/config.toml
  fi
  grep -q '^vt = 7$' /etc/greetd/config.toml || sudo sed -i 's/^vt = .*/vt = 7/' /etc/greetd/config.toml

  # COSMIC's login helper comes with no service, so add one. Its output goes to
  # a log file: without one dinit prints it on the console, so its "failed to
  # connect to journald" (no systemd) showed on screen before the login screen.
  # Started before greetd so the greeter doesn't wait for it.
  svc_define cosmic-greeter-daemon process /usr/bin/cosmic-greeter-daemon --need dbus --before greetd \
    --log /var/log/cosmic-greeter-daemon.log <<'EOF'
type = process
command = /usr/bin/cosmic-greeter-daemon
depends-on = dbus
before = greetd
logfile = /var/log/dinit/cosmic-greeter-daemon.log
EOF

  # The same journald complaint from cosmic-session lands on the screen at
  # logout: start-cosmic runs the session through a login shell, so that shell
  # sends the session's output to a log file instead (kept under 5 MB).
  put_file --sudo /etc/profile.d/cosmic-session-log.sh <<'EOF'
# Send COSMIC's session output to a log instead of the screen (see artix-toolbox.sh)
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

  greetd_at_boot cosmic-greeter-daemon
}

task cosmic_polkit cosmic "Password prompts: polkit helper link for cosmic-osd"
task_cosmic_polkit() {
  # cosmic-osd is COSMIC's polkit agent. It reaches polkit's helper through a
  # systemd socket, or else runs /usr/libexec/polkit-agent-helper-1. Artix has
  # no systemd and keeps the helper in /usr/lib/polkit-1, so with no link every
  # pkexec fails with "Not authorized" without showing a prompt.
  [[ -e /usr/libexec/polkit-agent-helper-1 ]] \
    || { sudo mkdir -p /usr/libexec && sudo ln -sfn /usr/lib/polkit-1/polkit-agent-helper-1 /usr/libexec/polkit-agent-helper-1; }
}

task cosmic_keyring cosmic "Unlock gnome-keyring at login (PAM + session bus)"
task_cosmic_keyring() {
  # cosmic-greeter uses PAM's "login" service, named in greetd's config.
  # PAM alone isn't enough: start-cosmic runs "gnome-keyring-daemon --start"
  # before it has a session bus, then makes a private one with dbus-run-session,
  # so the keyring never registers org.freedesktop.secrets. dbus_user_bus starts
  # the shared session bus in the login shell start-cosmic runs first.
  pkg_install seahorse gnome-keyring
  greetd_pam_keyring
  dbus_user_bus
  keyring_name_note
}

task cosmic_flatpak_remote cosmic "COSMIC Flatpak remote (COSMIC Store applets/extras)"
task_cosmic_flatpak_remote() {
  pkg_install flatpak
  flatpak remote-add --if-not-exists --user cosmic https://apt.pop-os.org/cosmic/cosmic.flatpakrepo
  flatpak_dbus_services
}

task cosmic_apps cosmic "GTK companion apps: Evince, File Roller, GParted"
task_cosmic_apps() { pkg_install evince file-roller gparted; }

task cosmic_launcher cosmic "Launcher: 'brave' opens the app, not a web search"
task_cosmic_launcher() {
  # Typing "brave" shows a "Brave Search:" web result above the Brave app. The
  # web plugin merges every config it finds, so a user config can't drop a
  # keyword; instead a user copy of the plugin only takes queries that start
  # with one of its other keywords. Brave Search stays on "bs".
  local web_kws
  web_kws=$(grep -oE 'matches: \[[^]]*\]' /usr/lib/pop-launcher/plugins/web/config.ron 2>/dev/null \
    | grep -oE '"[^"]+"' | tr -d '"' | grep -vx brave | paste -sd'|')
  [[ -n $web_kws ]] || return 0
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
  return 0
}

task cosmic_snappea cosmic "SnapPea screenshots / screen recording (built from source)"
task_cosmic_snappea() {
  # Builds upstream main. Skipped once SnapPea is installed and set as the
  # screenshot portal.
  # The GNOME setup moves portals.conf aside (GNOME uses its own portals); put it back
  local portals=~/.config/xdg-desktop-portal/portals.conf
  [[ -f $portals.cosmic && ! -f $portals ]] && mv "$portals.cosmic" "$portals"
  command -v snappea >/dev/null && [[ -f $portals ]] && return 0
  pkg_install base-devel git just jq curl \
    gstreamer gst-plugins-base gst-plugins-good gst-plugins-bad-libs \
    wayland mesa libdrm glib2 gtk3 dbus libxkbcommon ffmpeg tesseract tesseract-data-eng
  # cargo: rustup's, with a default toolchain, unless Rust is already here
  # (the general dev tools task may not have run)
  command -v cargo >/dev/null || pkg_install rustup
  if command -v rustup >/dev/null; then rustup default &>/dev/null || rustup default stable; fi
  (
    set -e
    upstream=hojjatabdollahi/snappea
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

    just build-release
    sudo just install
    # Make SnapPea the screenshot portal (writes ~/.config/xdg-desktop-portal/cosmic-portals.conf)
    just install-portal
    # Without systemd, start-cosmic never exports XDG_CURRENT_DESKTOP to D-Bus
    # activation, so xdg-desktop-portal starts with no desktop name, skips
    # cosmic-portals.conf and falls back to gtk (no Screenshot backend), and
    # the Print key fails with PortalNotFound. portals.conf is the fallback
    # the portal reads when no desktop name is set.
    cp ~/.config/xdg-desktop-portal/cosmic-portals.conf ~/.config/xdg-desktop-portal/portals.conf
    # Fix the current session's activation environment too (no-op outside a session)
    dbus-update-activation-environment XDG_CURRENT_DESKTOP=COSMIC XDG_SESSION_DESKTOP=COSMIC \
      XDG_SESSION_TYPE=wayland 2>/dev/null || true
  )
}

task cosmic_networkplus cosmic "Network+ panel applet and connection editor"
task_cosmic_networkplus() {
  # Network+ (github.com/ilikehamradio/cosmic-applet-network-plus): Disconnect
  # on every connection, real states, VPN MFA prompts that work, notifications,
  # connection details, hotspot, mobile broadband. A separate package next to
  # the stock applets, installed from its latest release (SHA-256 checked) when
  # that's newer than what's installed.
  # The stock applet saved its wrong answers into the VPN connection; with
  # those in place the VPN plugin refuses to start. Remove them; the saved
  # password stays.
  if sudo grep -qsE '^x-(vpn-message|dynamic-challenge)' /etc/NetworkManager/system-connections/*.nmconnection; then
    sudo sed -i -E '/^x-(vpn-message|dynamic-challenge)/d' /etc/NetworkManager/system-connections/*.nmconnection
    sudo nmcli connection reload
  fi
  (
    set -e
    pkg_install curl jq zenity nm-connection-editor
    # A hand-copied applet binary in place of the stock symlink: back to stock
    if LC_ALL=C pacman -Qkk cosmic-applets 2>/dev/null | grep -q 'cosmic-applet-network (File type mismatch)'; then
      sudo pacman -S --noconfirm cosmic-applets
    fi
    asset=$(curl -fsSL https://api.github.com/repos/ilikehamradio/cosmic-applet-network-plus/releases/latest \
      | jq -r '.assets[] | select(.name | endswith("-x86_64.pkg.tar.zst")) | "\(.browser_download_url) \(.digest)"' | head -1)
    url=${asset%% *} sha=${asset##* sha256:}
    if [[ -z $url || $url == null ]]; then
      echo "warning: Network+ has no package released yet; skipped" >&2
      exit 0
    fi
    dir=$(mktemp -d)
    trap 'rm -rf "$dir"' EXIT
    pkg=$dir/${url##*/}
    curl -fsSL -o "$pkg" "$url"
    echo "$sha  $pkg" | sha256sum -c --quiet -
    new=$(pacman -Qp "$pkg" | awk '{print $2}')
    old=$(pacman -Q cosmic-applet-network-plus 2>/dev/null | awk '{print $2}')
    if [[ -z $old ]] || (( $(vercmp "$new" "$old") > 0 )); then
      # --overwrite: only its own files, in case they were copied in by hand
      sudo pacman -U --noconfirm \
        --overwrite /usr/bin/cosmic-connection-editor \
        --overwrite '/usr/share/applications/io.github.ilikehamradio.*' \
        --overwrite '/usr/share/cosmic-connection-editor/*' \
        "$pkg"
      # The panel starts it again
      pkill -x cosmic-applet-network-plus 2>/dev/null || true
    else
      echo "Network+ $old is the latest release"
    fi

    # Swap the stock Network applet for Network+ in the panel, once: if
    # Network+ is in a panel already, the panel is left as you have it.
    panels=~/.config/cosmic
    if ! grep -qs '"io.github.ilikehamradio.CosmicAppletNetworkPlus"' "$panels"/com.system76.CosmicPanel.*/v1/plugins_*; then
      for f in /usr/share/cosmic/com.system76.CosmicPanel.*/v1/plugins_*; do
        [[ -e $f ]] || continue
        mine=$panels/${f#/usr/share/cosmic/}
        [[ -e $mine ]] || install -D -m644 "$f" "$mine"
      done
      sed -i 's/"com\.system76\.CosmicAppletNetwork"/"io.github.ilikehamradio.CosmicAppletNetworkPlus"/' \
        "$panels"/com.system76.CosmicPanel.*/v1/plugins_* 2>/dev/null || true
    fi
  ) || return 1

  # COSMIC Settings runs nm-connection-editor to edit a connection. This shim,
  # shipped in the Network+ package, sends that to cosmic-connection-editor and
  # everything else to the real one; /usr/local/bin is ahead of /usr/bin on
  # PATH. Remove /usr/local/bin/nm-connection-editor to undo.
  if [[ -f /usr/share/cosmic-connection-editor/nm-connection-editor ]]; then
    put_file --sudo /usr/local/bin/nm-connection-editor 755 \
      < /usr/share/cosmic-connection-editor/nm-connection-editor
  fi
  return 0
}

task cosmic_greeter_fix cosmic "Login screen: Enter key fix with two+ monitors (rebuild)"
task_cosmic_greeter_fix() {
  # The greeter ignores Enter (and Backspace) with two or more monitors: it
  # hands keyboard focus to a menu surface instead of the password box.
  # pop-os/cosmic-greeter#589. Rebuild the installed version as a pacman
  # package with the fix, the way Arch/Artix build it. Skipped once our patched
  # build is installed, or when the repo version already has the fix. A repo
  # update replaces it; run this task again to patch again.
  have_pkg cosmic-greeter || { echo "cosmic-greeter is not installed; skipped"; return 0; }
  pacman -Qi cosmic-greeter | grep -q '^Validated By *: None' && return 0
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
}

# =============================================================================
# KDE Plasma (early: display manager, desktop, removing COSMIC and GNOME)
# =============================================================================
# SDDM with nothing remembered offers the first session by name, which is
# GNOME Classic while GNOME is still installed; the first login after a move
# to Plasma would land back in GNOME. A Plasma session already remembered
# (Wayland or X11) is left alone.
sddm_offer_plasma() {
  local state=/var/lib/sddm/state.conf session=/usr/share/wayland-sessions/plasma.desktop
  sudo grep -qE "^Session=.*/plasma[^/]*\.desktop\$" "$state" 2>/dev/null && return 0
  sudo mkdir -p /var/lib/sddm
  if sudo grep -q "^Session=" "$state" 2>/dev/null; then
    sudo sed -i "s|^Session=.*|Session=$session|" "$state"
  else
    printf "[Last]\nSession=%s\n" "$session" | sudo tee "$state" >/dev/null
  fi
  sudo chown sddm:sddm /var/lib/sddm "$state" 2>/dev/null || true
  echo "SDDM will offer the Plasma session at the next login"
}

task plasma_sddm plasma "Login screen: SDDM (takes over from greetd)"
task_plasma_sddm() {
  # Install explicitly instead of relying on the ISO, and take over from greetd
  # if COSMIC or GNOME was set up before (only one display manager can own the VT).
  dm_fetch sddm $(svc_pkg sddm) || return 2
  dm_remove $(svc_pkg greetd gdm)
  pkg_install sddm $(svc_pkg sddm)
  if ! svc_exists sddm; then
    echo "ERROR: sddm-$INIT did not install." >&2
    dm_restore "$(svc_pkg sddm)"
    return 2
  fi
  # Set for the next boot, not started now: starting SDDM right now
  # takes the screen from the desktop this is running in, mid-run. It
  # takes effect on reboot.
  dm_at_boot sddm
  sddm_offer_plasma
}

task plasma_desktop plasma "Install Plasma and its everyday apps"
task_plasma_desktop() {
  # The Plasma ISO ships these, but the COSMIC/GNOME setups remove all of KDE,
  # so put back the desktop, its apps and the pieces that tie GTK apps, Wi-Fi,
  # the wallet and the screen setup into Plasma. The plasma group minus Discover
  # (pacman and the toolbox handle software here).
  have_pkg discover && sudo pacman -Rns --noconfirm discover
  pkg_install $(pacman -Sgq plasma | grep -vx discover) dolphin konsole kate ark okular gwenview kcalc filelight spectacle \
    kwalletmanager kwallet-pam kde-gtk-config breeze-gtk sddm-kcm plasma-nm print-manager \
    xdg-desktop-portal-kde xdg-desktop-portal-gtk ffmpegthumbs kdegraphics-thumbnailers \
    artix-sddm-theme artix-plasma-splash || return 2
}

task plasma_apps plasma "KDE extras: Partition Manager, Powerdevil, online accounts"
task_plasma_apps() {
  pkg_install partitionmanager powerdevil print-manager kio-gdrive kaccounts-integration kaccounts-providers
}

task plasma_pim plasma "Gmail and Google Calendar notifications (Akonadi, KMail, Merkuro)"
task_plasma_pim() {
  # Akonadi with its Google and IMAP resources and the new-mail notifier
  # (kdepim-runtime), the calendar reminder daemon kalendarac (akonadi-calendar,
  # autostarted by Plasma; it brings Akonadi up at login), KMail and Merkuro to
  # add accounts and read mail and calendars, and events in the panel clock's
  # calendar (kdepim-addons). Signing in to Google is yours to do.
  local had=1
  have_pkg akonadi kdepim-runtime akonadi-calendar kmail merkuro kdepim-addons || had=0
  pkg_install akonadi kdepim-runtime akonadi-calendar kmail merkuro kdepim-addons || return 1
  (( had )) || note "Gmail and Google Calendar notifications: open KMail and add your Gmail address (mail), then Merkuro > Settings > Calendars > Add > Google Groupware (calendar reminders). Each opens a Google sign-in in your browser."
  return 0
}

task plasma_session_bus plasma "One session bus for Plasma and PipeWire (sound, volume widget)"
task_plasma_session_bus() {
  # Without it Plasma starts a private bus (plasma-dbus-run-session-if-needed),
  # and pipewire and wireplumber, started outside it, get none: they start
  # late, without portals, media keys or realtime scheduling, and the volume
  # widget can lose them ("Connection to the Sound Service Lost"). SDDM's
  # session script runs a login shell, so the profile.d hook starts the bus in
  # the login session and Plasma uses it.
  dbus_user_bus
}

task plasma_cosmic_leftovers plasma "Remove COSMIC leftovers (config, SnapPea, Network+ shim)"
task_plasma_cosmic_leftovers() {
  # Undoes the COSMIC setup's files. Each step only acts on what's there, so
  # this is a no-op on a machine that never had COSMIC. Not from inside COSMIC:
  # its running session would write much of it straight back.
  if in_desktop COSMIC; then
    defer "you're logged into COSMIC; its leftovers are removed from inside Plasma"; return
  fi
  local pam
  # pam_gnome_keyring lines added for greetd's login service. KWallet unlocks
  # through kwallet-pam under SDDM instead.
  for pam in /etc/pam.d/login /etc/pam.d/greetd; do
    [[ -f $pam ]] || continue
    if grep -qxE 'auth       optional     pam_gnome_keyring\.so|session    optional     pam_gnome_keyring\.so auto_start|password   optional     pam_gnome_keyring\.so' "$pam"; then
      sudo sed -i -E '/^(auth       optional     pam_gnome_keyring\.so|session    optional     pam_gnome_keyring\.so auto_start|password   optional     pam_gnome_keyring\.so)$/d' "$pam"
      echo "removed pam_gnome_keyring from $pam"
    fi
    # The backup is now redundant
    [[ -f $pam.bak ]] && sudo cmp -s "$pam" "$pam.bak" && sudo rm -f "$pam.bak"
  done

  purge_cosmic_files
}

task plasma_remove_gnome plasma "Remove GNOME (keeps GNOME Boxes)"
task_plasma_remove_gnome() {
  # Before COSMIC's packages: regreet needs greetd, which that step removes.
  if in_desktop GNOME; then
    defer "you're logged into GNOME; GNOME is removed from inside Plasma"; return
  fi
  mark_explicit gnome-boxes
  remove_gnome gnome-boxes || return 1
  rm -f ~/.config/xdg-desktop-portal/portals.conf.cosmic
  [[ -n $REMOVED ]] && note "Apps that kept sign-ins in gnome-keyring (browsers, Nextcloud, gh) will ask you to sign in once more; KWallet keeps them from now on."
  return 0
}

task plasma_remove_cosmic plasma "Remove COSMIC packages, greetd and gnome-keyring"
task_plasma_remove_cosmic() {
  # After Plasma is installed, so -s never takes a library KDE still needs.
  # Skipped while logged into COSMIC (or GNOME, which logs in through the same
  # greetd). gnome-keyring goes too: under Plasma, KWallet is the secret store,
  # and two services claiming org.freedesktop.secrets fight over it. Its data
  # in ~/.local/share/keyrings is kept.
  if in_desktop COSMIC || in_desktop GNOME; then
    defer "you're logged into ${XDG_CURRENT_DESKTOP}; COSMIC is removed from inside Plasma"; return
  fi
  local cosmic_pkgs p
  cosmic_pkgs=$( { pacman -Qqg cosmic 2>/dev/null; pacman -Qq | grep -E '^cosmic-|^xdg-desktop-portal-cosmic$'; \
    printf '%s\n' cosmic-session cosmic-greeter greetd greetd-agreety $(svc_pkg_any greetd) pop-launcher \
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
    drop_orphans
    note "Apps that kept sign-ins in gnome-keyring (browsers, Nextcloud, gh) will ask you to sign in once more; KWallet keeps them from now on."
  fi
  # Config greetd left behind (pacman keeps edited files as .pacsave), its
  # "greeter" account and log (pacman leaves sysusers accounts), and what the
  # COSMIC packages left
  purge_greetd
  installed_of cosmic-session cosmic-comp | grep -q . || purge_cosmic_files
  return 0
}

task plasma_restore_config plasma "Restore KDE config backed up by the COSMIC/GNOME setup"
task_plasma_restore_config() {
  # Only files that are missing now, so anything Plasma has written since is
  # kept. (KDE data in ~/.local/share had no backup, so the wallet starts
  # fresh: name it "kdewallet", use your login password and Blowfish, and
  # kwallet-pam opens it at login.)
  local backup f
  for backup in ~/.config.pre-cosmic ~/.config.pre-gnome; do
    [[ -d $backup ]] || continue
    (cd "$backup" && for f in arkrc baloofileinformationrc baloofilerc dolphinrc gwenviewrc \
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
  done
  return 0
}

# =============================================================================
# GNOME (early: desktop, login screen, keyring, settings)
# =============================================================================
task gnome_desktop gnome "Install GNOME (session leader from the gnome-artix repo)"
task_gnome_desktop() {
  # gnome-session-sysvinit has to come from gnome-artix: galaxy's conflicts
  # with GDM. With the repo above [system], pacman picks the right one, and
  # upgrades galaxy's if that is what's installed.
  gnome_artix_repo || return 2
  # The whole gnome group except gdm (the login screen task installs it, so
  # GNOME can also be set up with the greetd fallback), gnome-software (Haul
  # replaces it), epiphany (Brave is the browser) and gnome-tour.
  # geocode-glib is named first: Artix's repos still carry the old split
  # geocode-glib-2 and geocode-glib-common, which the newer geocode-glib
  # replaces (and provides geocode-glib-2). Left to resolve gnome-clocks,
  # gnome-maps and gnome-settings-daemon's "geocode-glib-2" itself, pacman picks
  # the stale package and the whole install fails on the conflict.
  pkg_install geocode-glib $(pacman -Sgq gnome | grep -vxE 'gdm|gnome-software|epiphany|gnome-tour') \
    gnome-session-sysvinit gnome-shell-extensions gnome-tweaks file-roller seahorse gnome-keyring
  if [[ ! -x /usr/lib/gnome-session-init-worker || ! -x /usr/bin/gnome-shell ]]; then
    echo "ERROR: GNOME or gnome-session-sysvinit did not install; leaving the login screen alone." >&2
    return 2
  fi
  backup_config pre-gnome
}

task gnome_esettingsd gnome "Date & Time and device name panels (esettingsd)"
task_gnome_esettingsd() {
  # Date & Time (time zone, automatic time) and the device name in About use
  # systemd's timedated/hostnamed, which esettingsd provides here. It provides
  # localed too, so it replaces blocaled (both ship the same D-Bus service file).
  have_pkg esettingsd && return 0
  have_pkg blocaled && sudo pacman -Rdd --noconfirm blocaled
  pkg_install esettingsd || pkg_install blocaled
}

task gnome_greeter gnome "Login screen: GDM"
task_gnome_greeter() {
  gnome_artix_repo || return 2
  dm_fetch gdm $(svc_pkg gdm) gdm-artix-support || return 2
  dm_remove $(svc_pkg sddm greetd)
  # gdm-artix-support creates the gdm-greeter account GDM's login screen runs
  # as, sets up GDM's PAM stacks, and pulls in the session leader.
  pkg_install gdm $(svc_pkg gdm) gdm-artix-support
  if ! svc_exists gdm || [[ ! -x /usr/lib/gnome-session-init-worker ]] || ! id gdm-greeter &>/dev/null; then
    echo "ERROR: gdm, gdm-$INIT or gdm-artix-support did not install." >&2
    dm_restore "$(svc_pkg gdm)"
    return 2
  fi
  if [[ $(pacman -Qi gnome-session-sysvinit 2>/dev/null | sed -n 's/^Conflicts With *: *//p') == *gdm* ]]; then
    echo "ERROR: gnome-session-sysvinit is galaxy's build, which conflicts with GDM; [gnome-artix] must be above [system] in /etc/pacman.conf." >&2
    dm_restore "$(svc_pkg gdm)"
    return 2
  fi
  dm_at_boot gdm
}

task gnome_greeter_greetd gnome "Login screen: greetd + regreet in place of GDM (fallback)" off
task_gnome_greeter_greetd() {
  dm_fetch greetd $(svc_pkg greetd) sway greetd-regreet || return 2
  dm_remove $(svc_pkg sddm gdm)
  # regreet needs a Wayland compositor to run in: a minimal sway that exits once
  # you've logged in. libseat gets the seat from elogind, so no seatd service.
  pkg_install greetd $(svc_pkg greetd) sway greetd-regreet
  greetd_service
  if ! svc_exists greetd || ! command -v regreet &>/dev/null || ! command -v sway &>/dev/null; then
    echo "ERROR: greetd-$INIT, sway or regreet did not install." >&2
    dm_restore "$(svc_pkg greetd)"
    return 2
  fi
  # regreet's log, and where it remembers the last user and session. Its
  # tmpfiles rule only makes them at the next boot.
  sudo install -d -m 755 -o greeter -g greeter /var/log/regreet /var/lib/regreet
  put_file --sudo /etc/greetd/sway-config <<'EOF' || true
# Minimal sway that only runs the regreet login screen, then exits
input * xkb_numlock enabled
exec "regreet; swaymsg exit"
EOF
  put_file --sudo --keep /etc/greetd/regreet.toml <<'EOF' || true
[GTK]
application_prefer_dark_theme = true
EOF
  # No "service" line: greetd logs you in through PAM's "greetd" (/etc/pam.d/greetd).
  # A tuigreet config from an older run is replaced (kept as config.toml.bak).
  if ! grep -q 'sway --config /etc/greetd/sway-config' /etc/greetd/config.toml 2>/dev/null; then
    [[ -f /etc/greetd/config.toml ]] && sudo cp /etc/greetd/config.toml /etc/greetd/config.toml.bak
    put_file --sudo /etc/greetd/config.toml <<'EOF' || true
[terminal]
vt = 7

[default_session]
command = "sway --config /etc/greetd/sway-config"
user = "greeter"
EOF
  fi
  # Swap SDDM / GDM / COSMIC's greeter for greetd + regreet at boot
  greetd_at_boot
}

task gnome_keyring gnome "Unlock gnome-keyring at login (PAM + session bus)"
task_gnome_keyring() {
  # GDM's own PAM stacks unlock the keyring; the greetd fallback's needs the
  # lines added. dbus_user_bus gives the user's dinit a "dbus" service that waits
  # for the session bus (GNOME's session leader starts it under GDM, the login
  # shell hook under greetd), so PipeWire shares the desktop's bus.
  pkg_install seahorse gnome-keyring
  greetd_pam_keyring
  dbus_user_bus
  keyring_name_note
}

task gnome_portals gnome "Portals: move COSMIC's portals.conf aside"
task_gnome_portals() {
  # Screenshots, screen sharing and file pickers go through GNOME's portals.
  # COSMIC's ~/.config/xdg-desktop-portal/portals.conf (COSMIC + SnapPea) would
  # win over GNOME's own settings, so it's moved aside; the COSMIC setup puts
  # it back.
  local portals=~/.config/xdg-desktop-portal/portals.conf
  grep -qs cosmic "$portals" && mv -f "$portals" "$portals.cosmic"
  return 0
}

task gnome_settings gnome "Center new windows; Files 'Delete Permanently' menu item"
task_gnome_settings() {
  # Each is set once, only while it's still at GNOME's default, so anything you
  # change afterwards is kept. Needs a session bus.
  if [[ -z ${DBUS_SESSION_BUS_ADDRESS:-} ]]; then
    defer "GNOME settings need a desktop session"; return
  fi
  [[ -n $(dconf read /org/gnome/mutter/center-new-windows) ]] \
    || gsettings set org.gnome.mutter center-new-windows true
  [[ -n $(dconf read /org/gnome/nautilus/preferences/show-delete-permanently) ]] \
    || gsettings set org.gnome.nautilus.preferences show-delete-permanently true
  return 0
}

task gnome_shred gnome "Files: right-click > Scripts > Shred (secure delete)"
task_gnome_shred() {
  # Note: shred can't reliably destroy data on SSDs or copy-on-write filesystems (btrfs/ZFS).
  pkg_install zenity
  put_file ~/.local/share/nautilus/scripts/'Shred (secure delete)' 755 <<'EOF'
#!/bin/sh
[ $# -gt 0 ] || exit 0
zenity --question --icon=dialog-warning --title="Shred" \
  --text="Shred $# file(s)? This cannot be undone." || exit 0
for f; do [ -f "$f" ] && shred -u -z -n 3 -- "$f"; done
EOF
  return 0
}

task gnome_apps gnome "GParted partition editor"
task_gnome_apps() { pkg_install gparted; }

# =============================================================================
# General: apps, services and tweaks for any desktop
# =============================================================================
task flatpak general "Flatpak with the Flathub remote"
task_flatpak() {
  pkg_install flatpak
  sudo flatpak remote-add --if-not-exists flathub https://flathub.org/repo/flathub.flatpakrepo
  flatpak_dbus_services
}

FLATPAK_APPS=(com.nomachine.nxplayer com.protonvpn.www.Locale com.vscodium.codium io.github.seadve.Kooha
  com.etlegacy.ETLegacy com.github.unrud.VideoDownloader it.mijorus.gearlever com.github.tchx84.Flatseal
  io.dbeaver.DBeaverCommunity com.spotify.Client com.slack.Slack com.nextcloud.desktopclient.nextcloud
  com.valvesoftware.Steam net.lutris.Lutris org.signal.Signal)
task flatpak_apps general "Flatpak apps (VSCodium, Steam, Signal, Spotify, ... ${#FLATPAK_APPS[@]} apps)"
task_flatpak_apps() {
  pkg_install flatpak
  sudo flatpak remote-add --if-not-exists flathub https://flathub.org/repo/flathub.flatpakrepo
  flatpak_install "${FLATPAK_APPS[@]}"
  grep -q "alias gearlever=" ~/.bashrc 2>/dev/null || echo "alias gearlever='flatpak run it.mijorus.gearlever'" >> ~/.bashrc
  return 0
}

task devtools general "Dev SDKs and tools (Rust, .NET, Node, JDK, LibreOffice, VLC, ...)"
task_devtools() {
  pkg_install rustup dotnet-sdk-8.0 nodejs lld npm dotnet-sdk-9.0 dotnet-sdk-10.0 aspnet-targeting-pack \
    jdk-openjdk libreoffice-fresh system-config-printer traceroute ntfs-3g unzip sshpass vlc vlc-plugins-extra \
    7zip unrar
  # Default Rust toolchain
  rustup default &>/dev/null || rustup default stable
}

task haul general "Haul app store (pacman, AUR, Flatpak, AppImage)"
task_haul() {
  # Haul replaces COSMIC Store / GNOME Software, which only do Flatpak here
  # (there's no PackageKit)
  have_pkg cosmic-store && sudo pacman -Rs --noconfirm cosmic-store
  have_pkg gnome-software && sudo pacman -Rs --noconfirm gnome-software
  # Prebuilt package from its continuous release, checked against the SHA-256
  # GitHub publishes. Skipped when any Haul is installed; after that Haul
  # updates itself.
  command -v haul &>/dev/null && return 0
  pkg_install curl jq
  local asset url sha dir pkg rc=0
  asset=$(curl -fsSL https://api.github.com/repos/ilikehamradio/haul/releases/tags/continuous \
    | jq -r '.assets[] | select(.name | endswith("-x86_64.pkg.tar.zst")) | "\(.browser_download_url) \(.digest)"' | head -1)
  url=${asset%% *}
  sha=${asset##* sha256:}
  # The download directory is kept in its own variable: with no URL,
  # "dirname" of the package path would be /tmp itself
  dir=$(mktemp -d)
  pkg=$dir/${url##*/}
  if [[ -n $url && $url != null ]] && curl -fsSL -o "$pkg" "$url" && echo "$sha  $pkg" | sha256sum -c --quiet -; then
    sudo pacman -U --needed --noconfirm "$pkg" || rc=1
  else
    echo "warning: could not download or verify Haul; skipped" >&2
    rc=1
  fi
  rm -rf "$dir"
  return $rc
}

task power general "Power profiles (power-profiles-daemon, TLP)"
task_power() {
  pkg_install tlp power-profiles-daemon $(svc_pkg power-profiles-daemon)
  enable_svc power-profiles-daemon
}

task backlight general "Remember screen brightness across reboots"
task_backlight() {
  # Nothing here does what systemd-backlight does and the desktops don't restore
  # it, so the panel comes up at the firmware default every boot. Save at
  # shutdown, restore at boot, never below 5% so the screen can't come up black.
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
  svc_define backlight oneshot "/usr/local/lib/backlight-state restore" --stop "/usr/local/lib/backlight-state save" <<'EOF'
type         = scripted
command      = /usr/local/lib/backlight-state restore
stop-command = /usr/local/lib/backlight-state save
EOF
  # Seed with the current level the first time only
  compgen -G '/var/lib/backlight/*' >/dev/null || sudo /usr/local/lib/backlight-state save
  enable_svc backlight
}

task ufw general "UFW firewall, on at boot"
task_ufw() {
  pkg_install ufw $(svc_pkg ufw)
  # dinit's and s6's services turn the firewall on themselves. OpenRC's and
  # runit's only load it once "ufw enable" has been run, and OpenRC's fails to
  # start until then.
  case $INIT in openrc | runit)
    sudo grep -qx 'ENABLED=yes' /etc/ufw/ufw.conf 2>/dev/null || sudo ufw --force enable >/dev/null || return 1 ;;
  esac
  enable_svc ufw
}

task numlock general "Num Lock on at startup (consoles, login screen, desktop)"
task_numlock() {
  # Text consoles (regreet's sway sets Num Lock itself)
  pkg_install kbd
  put_file --sudo /usr/local/lib/numlock-on 755 <<'EOF'
#!/bin/sh
# Turn Num Lock on for the text consoles (and a login screen running on one)
for tty in /dev/tty1 /dev/tty2 /dev/tty3 /dev/tty4 /dev/tty5 /dev/tty6 /dev/tty7; do
  [ -e "$tty" ] && setleds -D +num < "$tty" 2>/dev/null
done
exit 0
EOF
  svc_define numlock oneshot /usr/local/lib/numlock-on <<'EOF'
type    = scripted
command = /usr/local/lib/numlock-on
EOF
  enable_svc numlock

  # COSMIC: cosmic-comp defaults to off. The system-wide default covers the
  # login screen (the greeter runs its own cosmic-comp) and new users; the
  # per-user file is only written if Settings hasn't already saved a choice.
  if have_pkg cosmic-comp; then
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
  fi

  # SDDM's login screen
  if have_pkg sddm; then
    put_file --sudo /etc/sddm.conf.d/10-numlock.conf <<'EOF'
[General]
Numlock=on
EOF
  fi

  # Plasma: NumLock=0 means "turn on" at Plasma startup. Only while unset, so a
  # choice made in System Settings is kept.
  if have_pkg plasma-workspace; then
    if command -v kwriteconfig6 &>/dev/null; then
      [[ -n $(kreadconfig6 --file kcminputrc --group Keyboard --key NumLock 2>/dev/null) ]] \
        || kwriteconfig6 --file kcminputrc --group Keyboard --key NumLock 0
    fi
  fi

  # GNOME: on at login, and remember the state from then on
  if have_pkg gnome-shell; then
    if [[ -n ${DBUS_SESSION_BUS_ADDRESS:-} ]]; then
      gsettings set org.gnome.desktop.peripherals.keyboard remember-numlock-state true
      gsettings set org.gnome.desktop.peripherals.keyboard numlock-state true
    else
      defer "GNOME's Num Lock setting needs a desktop session (the rest is done)"; return
    fi
  fi
  return 0
}

task wacom general "Remove the KDE wacomtablet package"
task_wacom() { have_pkg wacomtablet && sudo pacman -R --noconfirm wacomtablet; return 0; }

task openvpn general "OpenVPN support for NetworkManager"
task_openvpn() { pkg_install networkmanager-openvpn; }

task wget general "wget"
task_wget() { pkg_install wget; }

task kvm general "Basic VM support: KVM/QEMU, libvirt, virt-manager, GNOME Boxes"
task_kvm() {
  pkg_install spice-gtk spice-vdagent virt-manager gnome-boxes libvirt $(svc_pkg libvirt)
  enable_svc virtlogd libvirtd
  add_groups kvm libvirt wheel storage
}

task quickemu general "Quickemu (quick Windows, macOS and Linux VMs)"
task_quickemu() {
  command -v quickemu &>/dev/null && return 0
  # From the repos when it's there, else the AUR
  if pacman -Si quickemu &>/dev/null; then
    pkg_install quickemu
  else
    aur_install quickemu
  fi
}

task virtualbox general "VirtualBox"
task_virtualbox() {
  pkg_install virtualbox \
    $([[ $(uname -r) == *"-arch"* ]] && echo "virtualbox-host-modules-arch" || echo "virtualbox-host-dkms linux-headers")
  lsmod | grep -q "^vboxdrv " || sudo modprobe vboxdrv vboxnetadp vboxnetflt || true
  printf 'vboxdrv\nvboxnetadp\nvboxnetflt\n' | put_file --sudo /etc/modules-load.d/virtualbox.conf
  add_groups vboxusers
}

task printing general "Printing: CUPS, network printer discovery, auto queues"
task_printing() {
  # CUPS discovers IPP printers over Avahi. ipp-usb's udev rule starts itself
  # when a USB printer is plugged in. cups-browsed (AUR) creates the permanent
  # queues Mint shows in the printer list.
  pkg_install \
    cups $(svc_pkg cups) cups-filters ghostscript \
    avahi $(svc_pkg avahi) nss-mdns \
    cups-pk-helper \
    ipp-usb
  enable_svc avahi-daemon cupsd
  grep -q "mdns_minimal" /etc/nsswitch.conf || sudo sed -i 's/hosts: \(.*\)dns/hosts: \1mdns_minimal [NOTFOUND=return] dns/' /etc/nsswitch.conf
  add_groups lp

  have_pkg cups-browsed-git || aur_install cups-browsed-git || return 1
  svc_define cups-browsed process /usr/bin/cups-browsed --need cupsd --want avahi-daemon <<'EOF'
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
}

task syncthing general "Syncthing and SyncThingy tray app"
task_syncthing() {
  pkg_install $(svc_pkg syncthing) syncthing && flatpak_install com.github.zocker_160.SyncThingy
}

task appimagetool general "appimagetool (build AppImages)"
task_appimagetool() {
  # Continues on individual failures. Skipped when already installed.
  [[ -x /usr/local/lib/appimagetool/appimagetool.AppImage && -x /usr/local/bin/appimagetool ]] && return 0
  local ok=0 tmp
  _fail() { echo "warning: $*" >&2; ok=1; }

  pkg_install squashfs-tools fuse2 fuse3 curl \
    || _fail "pacman could not install squashfs-tools/fuse2/fuse3/curl"
  [[ -f /etc/modules-load.d/fuse.conf ]] || echo fuse | sudo tee /etc/modules-load.d/fuse.conf >/dev/null \
    || _fail "could not write /etc/modules-load.d/fuse.conf"
  sudo modprobe fuse \
    || _fail "modprobe fuse failed (continuing; wrapper uses APPIMAGE_EXTRACT_AND_RUN)"
  sudo mkdir -p /usr/local/lib/appimagetool /usr/local/bin \
    || _fail "could not create /usr/local/{lib/appimagetool,bin}"

  tmp=$(mktemp)
  if curl -fsSL "https://github.com/AppImage/appimagetool/releases/download/continuous/appimagetool-x86_64.AppImage" \
       -o "$tmp"; then
    sudo install -m 755 "$tmp" /usr/local/lib/appimagetool/appimagetool.AppImage \
      || _fail "could not install appimagetool.AppImage into /usr/local/lib"
  else
    _fail "download of appimagetool continuous AppImage failed"
  fi
  rm -f "$tmp"

  put_file --sudo /usr/local/bin/appimagetool 755 <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
export APPIMAGE_EXTRACT_AND_RUN="${APPIMAGE_EXTRACT_AND_RUN:-1}"
exec /usr/local/lib/appimagetool/appimagetool.AppImage "$@"
EOF
  rm -f "${HOME}/.local/bin/appimagetool"

  command -v appimagetool >/dev/null 2>&1 || _fail "appimagetool not on PATH after install"
  command -v mksquashfs >/dev/null 2>&1 || _fail "mksquashfs not on PATH after install"
  appimagetool --version >/dev/null 2>&1 || _fail "appimagetool --version failed"
  [[ -e /dev/fuse ]] || _fail "/dev/fuse missing (packaging can still work via extract-and-run)"

  if (( ok == 0 )); then
    echo "appimagetool: OK ($(command -v appimagetool))"
  else
    echo "appimagetool: completed with warnings" >&2
  fi
  return 0
}

task rclone general "rclone (Proton Drive and other cloud storage)"
task_rclone() { pkg_install rclone; }

task ollama general "Ollama local AI, Vulkan + iGPU, as a user service"
task_ollama() {
  # Vulkan plus the iGPU flag: Ollama finds an AMD iGPU (e.g. 780M) and skips it
  # unless both are set. On dinit: user dinit reads ~/.config/dinit.d before
  # /etc/dinit.d/user, so both copies are installed.
  command -v ollama >/dev/null || curl -fsSL https://ollama.com/install.sh | sh || return 1

  # Only dinit has per-user services here. On the other inits it starts with
  # your desktop session instead.
  if [[ $INIT != dinit ]]; then
    put_file "${XDG_CONFIG_HOME:-$HOME/.config}/autostart/ollama.desktop" <<'EOF' || true
[Desktop Entry]
Type=Application
Name=Ollama
Comment=Local AI server
Exec=/usr/bin/env OLLAMA_VULKAN=1 OLLAMA_IGPU_ENABLE=1 /usr/local/bin/ollama serve
NoDisplay=true
EOF
    return 0
  fi

  local cfg="${XDG_CONFIG_HOME:-$HOME/.config}/dinit.d" changed= dest
  mkdir -p "$cfg/boot.d"
  for dest in /etc/dinit.d/user "$cfg"; do
    local run=()
    [[ $dest == /etc/* ]] && run=(--sudo)
    put_file "${run[@]}" "$dest/ollama.env" <<'EOF' && changed=1
OLLAMA_VULKAN=1
OLLAMA_IGPU_ENABLE=1
EOF
    put_file "${run[@]}" "$dest/ollama" <<'EOF' && changed=1
type            = process
command         = /usr/bin/env OLLAMA_VULKAN=1 OLLAMA_IGPU_ENABLE=1 /usr/local/bin/ollama serve
env-file        = ollama.env
restart         = false
smooth-recovery = true
log-type        = buffer
EOF
  done
  [[ -L $cfg/boot.d/ollama ]] || ln -sfn ../ollama "$cfg/boot.d/ollama"

  # Reload the running service only when its files changed
  if [[ -n $changed ]] && dinitctl status ollama >/dev/null 2>&1; then
    dinitctl rm-dep waits-for boot ollama 2>/dev/null || true
    dinitctl stop ollama || true
    dinitctl unload ollama || true
    dinitctl start ollama
    dinitctl add-dep waits-for boot ollama 2>/dev/null || true
  fi
  return 0
}

task paru general "paru AUR helper, with clean chroot builds"
task_paru() {
  ensure_paru || return 1
  # Native chroot build support via artools isolation shims
  pkg_install artools-pkg
  [[ -e /usr/local/bin/makechrootpkg ]] || sudo ln -sf /usr/bin/mkchrootpkg /usr/local/bin/makechrootpkg
  [[ -e /usr/local/bin/mkarchroot ]] || sudo ln -sf /usr/bin/mkchroot /usr/local/bin/mkarchroot
  # arch-nspawn: artools' chroot-run without pacman's CheckSpace. chroot-run
  # doesn't make the chroot's / a mount point, so pacman's free-space check
  # fails and every chroot build stops. The host's pacman.conf keeps CheckSpace.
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
  local opt
  for opt in PgpFetch Devel Provides "DevelSuffixes = -git -cvs -svn -bzr -darcs -always -hg -fossil" \
             UseAsk SaveChanges CleanAfter UpgradeMenu Chroot; do
    ensure_option /etc/paru.conf "$opt"
  done
  return 0
}

task starship general "Starship shell prompt"
task_starship() {
  pkg_install starship
  mkdir -p ~/.config
  grep -q "starship init bash" ~/.bashrc 2>/dev/null || echo 'eval "$(starship init bash)"' >> ~/.bashrc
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
  return 0
}

task session_fixes general "Desktop fixes: Flatpak GTK_MODULES, X11 session bus address"
task_session_fixes() {
  # Flatpak apps complain about canberra-gtk-module
  command -v flatpak &>/dev/null && flatpak override --user --unset-env=GTK_MODULES
  # DBUS_SESSION_BUS_ADDRESS set to "disabled:" in X11 sessions
  grep -q "DBUS_SESSION_BUS_ADDRESS" ~/.xprofile 2>/dev/null \
    || echo 'export DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$UID/bus' >> ~/.xprofile
  return 0
}

task brave general "Brave Origin browser (AUR)"
task_brave() { have_pkg brave-origin-bin || aur_install brave-origin-bin; }

task gaming_limits general "Gaming: raise the open-file limit (nofile 524288)"
task_gaming_limits() {
  sudo grep -q "^${USER}[[:space:]]\+hard[[:space:]]\+nofile[[:space:]]\+524288$" /etc/security/limits.conf \
    || echo "$USER hard nofile 524288" | sudo tee -a /etc/security/limits.conf >/dev/null
}

# The AMD Ryzen AI NPU this task knows: Hawk Point (Ryzen 7 250 and kin), PCI 1022:1502
npu_present() {
  local d
  for d in /sys/bus/pci/devices/*; do
    [[ $(cat "$d/vendor" 2>/dev/null) == 0x1022 && $(cat "$d/device" 2>/dev/null) == 0x1502 ]] && return 0
  done
  return 1
}

xrt_ready() { [[ -f /opt/xilinx/xrt/setup.sh ]] && compgen -G '/opt/xilinx/xrt/lib/libxrt_driver_xdna.so.2*' >/dev/null; }

# XRT and the NPU plugin from the repos when they carry them, otherwise built
# from amd/xdna-driver (several minutes)
npu_xrt() {
  xrt_ready && return 0
  if pacman -Si xrt-base &>/dev/null && pacman -Si xrt-plugin-amdxdna &>/dev/null; then
    pkg_install xrt-base xrt-npu xrt-plugin-amdxdna
    return
  fi
  local src=${XDG_CACHE_HOME:-$HOME/.cache}/artix-toolbox/xdna-driver
  pkg_install base-devel git cmake ninja jq boost libdrm ocl-icd protobuf rapidjson python pybind11 elfutils libffi || return 1
  if [[ -d $src/.git ]]; then
    git -C "$src" submodule update --init --recursive || return 1
  else
    mkdir -p "${src%/*}" && git clone --recursive https://github.com/amd/xdna-driver.git "$src" || return 1
  fi
  (cd "$src" && sudo ./tools/amdxdna_deps.sh) || return 1
  (cd "$src/xrt/build" && ./build.sh -npu -opt) || return 1
  (cd "$src/build" && XRT_FLAVOR=arch ./build.sh -release) || return 1
  (cd "$src/xrt/build/arch" && makepkg -p PKGBUILD-xrt-base --noconfirm --skipchecksums \
    && sudo pacman -U --noconfirm xrt-base-*.pkg.tar.zst \
    && makepkg -p PKGBUILD-xrt-npu --noconfirm --skipchecksums \
    && sudo pacman -U --noconfirm xrt-npu-*.pkg.tar.zst) || return 1
  # --nodeps: the plugin package asks for the DKMS driver; the kernel's own amdxdna is used
  (cd "$src/build/arch" && makepkg -p PKGBUILD-xrt-plugin-amdxdna --noconfirm --skipchecksums --nodeps \
    && sudo pacman -U --noconfirm --nodeps xrt-plugin-amdxdna-*.pkg.tar.zst) || return 1
  xrt_ready
}

task npu general "AMD Ryzen AI NPU: driver, firmware, XRT (only where there is one)"
task_npu() {
  # For the Hawk Point NPU (PCI 1022:1502) with the kernel's own amdxdna driver
  # (Linux 7.0+). Nothing on Linux runs models on this NPU yet (not Ollama
  # either); this gets the driver stack ready for when something does.
  if ! npu_present; then
    echo "no AMD NPU (1022:1502) in this machine"; return 0
  fi
  if ! modinfo amdxdna &>/dev/null; then
    echo "warning: this kernel has no amdxdna driver (needs Linux 7.0 or newer)" >&2; return 1
  fi
  local fw=/lib/firmware/amdnpu/1502_00 grub=/etc/default/grub rc=0 reboot=

  # The NPU needs the IOMMU on for its memory transfers
  if ! { grep -q 'amd_iommu=on' /proc/cmdline && grep -q 'iommu=pt' /proc/cmdline; }; then
    reboot=1
    if sudo grep -qE "^GRUB_CMDLINE_LINUX_DEFAULT=(['\"]).*\1[[:space:]]*$" "$grub" 2>/dev/null; then
      if ! sudo grep -q '^GRUB_CMDLINE_LINUX_DEFAULT=.*amd_iommu=on' "$grub"; then
        sudo sed -i -E "s/^(GRUB_CMDLINE_LINUX_DEFAULT=)(['\"])(.*)\2[[:space:]]*$/\1\2\3 amd_iommu=on iommu=pt\2/" "$grub"
        command -v grub-mkconfig >/dev/null && sudo grub-mkconfig -o /boot/grub/grub.cfg
      fi
      note "Reboot for the NPU: the kernel options amd_iommu=on iommu=pt were added to GRUB."
    else
      note "The NPU needs the kernel options amd_iommu=on iommu=pt; add them to your bootloader (no GRUB_CMDLINE_LINUX_DEFAULT found in $grub)."
    fi
  fi

  # Firmware, and the two links the driver loads it by when they're missing or dangling
  pkg_install linux-firmware-other || return 1
  if [[ -d $fw ]]; then
    [[ -e $fw/npu.sbin.zst ]] || sudo ln -sf npu.sbin.1.5.2.380.zst "$fw/npu.sbin.zst"
    [[ -e $fw/npu_7.sbin.zst ]] || sudo ln -sf npu.sbin.1.5.5.391.zst "$fw/npu_7.sbin.zst"
  fi

  npu_xrt || { echo "warning: XRT (the NPU's userspace) could not be installed" >&2; rc=1; }

  # Driver at boot, the device open to the render group, and no cap on locked memory
  echo amdxdna | put_file --sudo /etc/modules-load.d/amdxdna.conf || true
  put_file --sudo /etc/udev/rules.d/70-amdxdna.rules <<'EOF' || true
SUBSYSTEM=="accel", KERNEL=="accel*", GROUP="render", MODE="0666"
EOF
  put_file --sudo /etc/security/limits.d/99-amdxdna.conf <<'EOF' && note "Log out and back in for the NPU's memory-lock limit to apply."
* soft memlock unlimited
* hard memlock unlimited
EOF

  sudo modprobe amdxdna || { echo "warning: could not load amdxdna; check dmesg" >&2; return 1; }
  sudo udevadm control --reload-rules
  sudo udevadm trigger --subsystem-match=accel --action=add
  sudo udevadm settle
  # Without the IOMMU options the device only shows up after the reboot
  if [[ -z $reboot && ! -e /dev/accel/accel0 ]]; then
    echo "warning: /dev/accel/accel0 is missing; the NPU is not usable until it appears (check dmesg)" >&2; rc=1
  fi
  return $rc
}

task steam_link general "Link Flatpak Steam's games to ~/Games/Steam/common"
task_steam_link() {
  mkdir -p ~/Games/Steam
  [[ -L ~/Games/Steam/common ]] || ln -sfn ~/.var/app/com.valvesoftware.Steam/.steam/steam/steamapps/common ~/Games/Steam
}

task serial_groups general "Serial ports: add you to dialout and uucp"
task_serial_groups() {
  local grp
  for grp in dialout uucp; do getent group "$grp" >/dev/null || sudo groupadd "$grp"; done
  add_groups dialout uucp
}

# =============================================================================
# Late desktop steps (after the general tasks: Brave is installed, then the old
# desktops are removed, then default apps are set)
# =============================================================================
task plasma_kwin plasma "KWin: center new windows (drops old tiling layouts once)"
task_plasma_kwin() {
  # Once only: skipped when placement is already Centered, so tiling layouts you
  # set up afterwards are kept
  [[ $(kreadconfig6 --file kwinrc --group Windows --key Placement 2>/dev/null) == Centered ]] && return 0
  kwriteconfig6 --file kwinrc --group Windows --key Placement Centered || return 1
  if [[ -f ~/.config/kwinrc ]]; then
    awk '/^\[Tiling/ { skip=1; next } /^\[/ { skip=0 } !skip { print }' ~/.config/kwinrc > ~/.config/kwinrc.tmp \
      && mv ~/.config/kwinrc.tmp ~/.config/kwinrc
  fi
  qdbus6 org.kde.KWin /KWin reconfigure 2>/dev/null
  return 0
}

task plasma_previews plasma "Dolphin: no previews on removable drives (kioworker bug)"
task_plasma_previews() {
  if command -v kwriteconfig6 &>/dev/null; then
    kwriteconfig6 --file kdeglobals --group PreviewSettings --key SkipRemovableDevices true
    kwriteconfig6 --file kdeglobals --group PreviewSettings --key Tooltips false
  else
    mkdir -p ~/.config
    touch ~/.config/kdeglobals
    sed -i '/\[PreviewSettings\]/,/^\[/ { /SkipRemovableDevices=/d; /Tooltips=/d; }' ~/.config/kdeglobals
    grep -q "\[PreviewSettings\]" ~/.config/kdeglobals || echo -e "\n[PreviewSettings]" >> ~/.config/kdeglobals
    sed -i '/\[PreviewSettings\]/a SkipRemovableDevices=true\nTooltips=false' ~/.config/kdeglobals
  fi
  return 0
}

task plasma_print_key plasma "Print key: select a region and copy it, no Spectacle window"
task_plasma_print_key() {
  # Print normally starts Spectacle in its GUI mode, which opens the viewer
  # window after Ctrl+C even with "Quit after saving or copying" on (KDE bugs
  # 528519 and 507177). Background mode (-b) never makes that window: select a
  # region, Enter or Ctrl+C copies it, Ctrl+S saves it, and Spectacle exits.
  # Meta+Shift+S still opens Spectacle normally. StartupNotify=false drops the
  # bouncing launch cursor.
  local app=net.local.spectacle-region-clipboard.desktop
  mkdir -p ~/.local/share/applications
  put_file ~/.local/share/applications/$app <<'EOF' || true
[Desktop Entry]
Type=Application
Name=Screenshot: region to clipboard
Comment=Select a region and copy it, without opening Spectacle's window
Icon=spectacle
Exec=/usr/bin/spectacle -b -c -r
NoDisplay=true
StartupNotify=false
X-KDE-GlobalAccel-CommandShortcut=true
EOF
  kbuildsycoca6 >/dev/null 2>&1 || true
  if qdbus6 org.kde.kglobalaccel /kglobalaccel >/dev/null 2>&1; then
    # Plasma is running: it owns kglobalshortcutsrc and would write over an
    # edit, so change the shortcuts through it
    pkg_install python-dbus
    kglobalaccel_print "$app"
  else
    # Read at the next Plasma login. Spectacle's own launcher keeps Meta+Shift+S.
    kwriteconfig6 --file kglobalshortcutsrc --group services --group "$app" --key _launch Print
    kwriteconfig6 --file kglobalshortcutsrc --group services --group org.kde.spectacle.desktop --key _launch Meta+Shift+S
  fi
}

# Move Print from "Launch Spectacle" to the .desktop launcher $1, in the running
# Plasma's global shortcuts. doRegister makes kglobalaccel load the launcher,
# which brings its own _launch shortcut and adds a second, inactive one;
# SetPresent makes the one that gets Print active, or the key does nothing.
kglobalaccel_print() {
  python3 -I - "$1" <<'PY'
import sys
import dbus

PRINT, SET_PRESENT, NO_AUTOLOADING = 0x01000009, 0x2, 0x4
ga = dbus.Interface(dbus.SessionBus().get_object("org.kde.kglobalaccel", "/kglobalaccel"),
                    "org.kde.KGlobalAccel")

def seq(key):
    return dbus.Struct([dbus.Array([dbus.Int32(key), 0, 0, 0], signature="i")])

def first_keys(action):
    return [int(s[0][0]) for s in ga.shortcutKeys(action) if len(s[0]) and int(s[0][0])]

app = sys.argv[1]
launcher = [app, "_launch", "Screenshot: region to clipboard", "Screenshot: region to clipboard"]
spectacle = ["org.kde.spectacle.desktop", "_launch", "Spectacle", "Launch Spectacle"]

if PRINT in first_keys(spectacle):
    rest = [k for k in first_keys(spectacle) if k != PRINT]
    ga.setShortcutKeys(spectacle, dbus.Array([seq(k) for k in rest], signature="(ai)"), dbus.UInt32(NO_AUTOLOADING))
owners = [str(i[2]) for i in ga.globalShortcutsByKey(seq(PRINT), dbus.Struct([dbus.Int32(0)]))]
if owners != [app]:
    ga.doRegister(launcher)
    ga.setShortcutKeys(launcher, dbus.Array([seq(PRINT)], signature="(ai)"),
                       dbus.UInt32(SET_PRESENT | NO_AUTOLOADING))
owners = [str(i[2]) for i in ga.globalShortcutsByKey(seq(PRINT), dbus.Struct([dbus.Int32(0)]))]
if app not in owners:
    sys.exit("Print key: kglobalaccel did not take the new shortcut")
PY
}

task plasma_dolphin plasma "Dolphin: 'Delete' and 'Shred (secure delete)' menu items"
task_plasma_dolphin() {
  # "Delete" (skip trash) in the right-click menu
  kwriteconfig6 --file kdeglobals --group KDE --key ShowDeleteCommand true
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
  return 0
}

task plasma_lockscreen_pam plasma "Lock screen: stop false 'Failed login' lockouts after resume"
task_plasma_lockscreen_pam() {
  # kscreenlocker cancels PAM on suspend/resume and pam_faillock treats that
  # as real failed logins (instant "Failed login", multi-minute lockouts).
  # Override only the lock-screen stack; SDDM/console/sudo keep faillock.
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
  return 0
}

task plasma_kwallet plasma "KWallet: opens with your login, no password prompts"
task_plasma_kwallet() {
  # KWallet's password window steals focus whenever an app asks for a secret
  # while the wallet is closed. kwallet-pam opens the wallet at login when its
  # password is your login password; this keeps it open for the session, makes
  # ksecretd the secret service apps talk to, and hands it the login password
  # before anything asks. Only kwalletrc's [Wallet] keys below are changed.
  local kv
  for kv in 'Enabled=true' 'First Use=false' 'Close When Idle=false' 'Close on Screensaver=false' \
            'Leave Open=true' 'Prompt on Open=false' 'Idle Time=999999' 'Launch Manager=false'; do
    kwriteconfig6 --file kwalletrc --group Wallet --key "${kv%%=*}" "${kv#*=}"
  done
  put_file ~/.local/share/dbus-1/services/org.freedesktop.secrets.service <<'EOF' || true
[D-BUS Service]
Name=org.freedesktop.secrets
Exec=/usr/bin/ksecretd
EOF
  # Early in Plasma's startup, and only in Plasma
  put_file ~/.config/autostart/zz-kwallet-pam-unlock.desktop <<'EOF' || true
[Desktop Entry]
Type=Application
Name=KWallet silent PAM unlock
Comment=Unlock KWallet from login credentials without prompting
Exec=/bin/sh -c 'if [ -n "$PAM_KWALLET5_LOGIN" ]; then /usr/bin/ksecretd >/dev/null 2>&1 & sleep 0.4; /usr/lib/pam_kwallet_init; fi'
NoDisplay=true
OnlyShowIn=KDE;
X-KDE-autostart-phase=0
X-KDE-StartupNotify=false
EOF
  return 0
}

task plasma_secrets plasma "Saved passwords: gnome-keyring -> KWallet (browsers may ask again)" off
task_plasma_secrets() { migrate_secrets gnome-keyring kwallet plasma; }

task plasma_defaults plasma "Default apps: Dolphin, Gwenview, Okular, Ark, Kate, your browser"
task_plasma_defaults() {
  # A switch from another desktop starts from KDE's own defaults; after that
  # mime_default only fills types with no working default
  local MIME_DESKTOP=kde
  mime_fresh plasma
  mime_default org.kde.dolphin.desktop inode/directory inode/mount-point
  mime_default org.kde.gwenview.desktop image/jpeg image/jpg image/pjpeg image/png image/gif image/bmp \
    image/x-bmp image/webp image/tiff image/svg+xml image/svg+xml-compressed image/avif image/heic \
    image/heif image/x-icon image/vnd.microsoft.icon image/jxl image/x-portable-pixmap \
    image/x-portable-graymap image/x-portable-bitmap
  mime_default org.kde.okular.desktop $PDF_TYPES
  mime_default org.kde.ark.desktop application/zip application/x-zip-compressed application/x-tar \
    application/x-compressed-tar application/x-bzip-compressed-tar application/x-xz-compressed-tar \
    application/zstd application/x-zstd-compressed-tar application/x-7z-compressed application/vnd.rar \
    application/x-rar application/x-rar-compressed application/gzip application/x-gzip \
    application/x-bzip2 application/x-xz
  mime_default org.kde.kate.desktop text/plain application/x-zerosize text/markdown text/x-log text/xml \
    text/x-csrc text/x-chdr text/x-python text/x-shellscript application/x-shellscript application/json \
    text/css application/x-yaml application/toml
  # GTK apps (Electron ones too) open Plasma's file picker through the portal
  # instead of GTK's own. Read at login.
  put_file ~/.config/plasma-workspace/env/gtk-portal.sh <<'EOF' || true
# GTK apps use Plasma's file picker (through the portal) instead of GTK's own
export GTK_USE_PORTAL=1
export GDK_DEBUG=portals
EOF
  plasma_browser
}

# Make the default browser Plasma's browser too, and put it on the panel: the
# panel's "preferred://browser" launcher shows an empty icon when no browser is
# set. Launchers and shortcuts for apps that aren't installed (Firefox, Discover)
# go. The panel is changed through plasmashell, which would overwrite an edit
# to its file while it runs.
plasma_browser() {
  local browser cfg=${XDG_CONFIG_HOME:-$HOME/.config} f
  browser=$(default_browser)
  if [[ -n $browser ]]; then
    kwriteconfig6 --file kdeglobals --group General --key BrowserApplication "$browser"
    mime_default "$browser" text/html application/xhtml+xml x-scheme-handler/http x-scheme-handler/https
  else
    sed -i '/^BrowserApplication=/d' "$cfg/kdeglobals" 2>/dev/null || true
  fi
  # Dead shortcuts and default-app entries for Firefox. Only an installed
  # Firefox counts: a launcher left in ~/.local/share/applications is one of
  # the dead shortcuts.
  if ! have_pkg firefox && [[ ! -f /usr/share/applications/firefox.desktop && ! -f /usr/local/share/applications/firefox.desktop ]]; then
    rm -f ~/.local/share/applications/firefox*.desktop ~/Desktop/firefox*.desktop
    [[ -f $cfg/mimeapps.list ]] && sed -i -E '/^[^=]+=firefox[^;]*\.desktop;?$/d; s/(=|;)firefox[^;]*\.desktop;?/\1/g' "$cfg/mimeapps.list"
  fi
  local js
  js="var b='${browser}';
panels().forEach(function (p) { p.widgets().forEach(function (w) {
  if (w.type != 'org.kde.plasma.taskmanager' && w.type != 'org.kde.plasma.icontasks') return;
  w.currentConfigGroup = ['General'];
  var l = String(w.readConfig('launchers', '')).split(',').filter(function (x) { return x; });
  var n = [];
  l.forEach(function (x) {
    if (x == 'preferred://browser') x = b ? 'applications:' + b : '';
    if (/firefox|discover/i.test(x)) x = '';
    if (x && n.indexOf(x) < 0) n.push(x);
  });
  if (n.join(',') != l.join(',')) { w.writeConfig('launchers', n); w.reloadConfig(); }
}); });"
  if pgrep -u "$USER" -x plasmashell >/dev/null && [[ -n ${DBUS_SESSION_BUS_ADDRESS:-} ]]; then
    qdbus6 org.kde.plasmashell /PlasmaShell org.kde.PlasmaShell.evaluateScript "$js" >/dev/null
  else
    f=$cfg/plasma-org.kde.plasma.desktop-appletsrc
    # No panel yet: Plasma builds it at first login, and its browser launcher
    # then finds the browser set above
    [[ -f $f ]] || return 0
    local launch=
    [[ -n $browser ]] && launch="applications:$browser"
    sed -i -E "/^launchers=/{ s#preferred://browser#${launch}#; s#applications:[^,]*(firefox|discover)[^,]*##Ig; s/,,+/,/g; s/=,/=/; s/,$//; }" "$f"
  fi
  return 0
}

# Set the default browser from xdg-settings, else Brave Origin if installed.
# One whose .desktop file is gone (Firefox, removed with its desktop) doesn't
# count. Prints the browser's .desktop name (empty when there's none).
default_browser() {
  local browser d
  browser=$(xdg-settings get default-web-browser 2>/dev/null)
  [[ -n $browser ]] && ! desktop_exists "$browser" && browser=
  if [[ -z $browser ]]; then
    for d in /usr/share/applications /var/lib/flatpak/exports/share/applications; do
      [[ -f $d/brave-origin.desktop ]] && { browser=brave-origin.desktop; break; }
    done
    [[ -n $browser ]] && xdg-settings set default-web-browser "$browser" >&2
  fi
  echo "$browser"
}

task cosmic_dock cosmic "Dock: pin your default browser in place of Firefox"
task_cosmic_dock() {
  # A dock that no longer pins Firefox is left alone
  local browser fav
  browser=$(default_browser)
  browser=${browser%.desktop}
  [[ -n $browser && $browser != firefox ]] || return 0
  fav=~/.config/cosmic/com.system76.CosmicAppList/v1/favorites
  mkdir -p "$(dirname "$fav")"
  [[ -f $fav ]] || cp /usr/share/cosmic/com.system76.CosmicAppList/v1/favorites "$fav" 2>/dev/null || return 0
  sed -i "s/\"firefox\"/\"$browser\"/" "$fav"
}

# --- GNOME extensions -----------------------------------------------------
# Popular extensions offered when GNOME is the target: id|uuid|label|default.
# Installed from extensions.gnome.org, which serves the build made for the
# running GNOME version. An empty uuid is the Extension Manager app (Flathub).
GNOME_EXTENSIONS=(
  "extension-manager||Extension Manager app: browse, update and set up extensions|on"
  "appindicator|appindicatorsupport@rgcjonas.gmail.com|AppIndicator: tray icons (Nextcloud, Steam, Syncthing...)|on"
  "dash-to-dock|dash-to-dock@micxgx.gmail.com|Dash to Dock: the dash as an always-there dock|on"
  "dash-to-panel|dash-to-panel@jderose9.github.com|Dash to Panel: one Windows-style taskbar (not with a dock)|off"
  "arcmenu|arcmenu@arcmenu.com|ArcMenu: a start menu|off"
  "blur-my-shell|blur-my-shell@aunetx|Blur my Shell: blurred top bar, overview and dash|off"
  "caffeine|caffeine@patapon.info|Caffeine: keep the screen awake on demand|off"
  "clipboard|clipboard-indicator@tudmotu.com|Clipboard Indicator: clipboard history|off"
  "vitals|Vitals@CoreCoding.com|Vitals: CPU, memory and temperatures in the top bar|off"
  "just-perfection|just-perfection-desktop@just-perfection|Just Perfection: hide or tweak any part of the shell|off"
  "tiling-assistant|tiling-assistant@leleat-on-github|Tiling Assistant: Windows-style window snapping|off"
  "gsconnect|gsconnect@andyholmes.github.io|GSConnect: KDE Connect for your phone|off"
  "desktop-icons|ding@rastersoft.com|Desktop Icons NG: files and icons on the desktop|off"
  "quick-settings|quick-settings-tweaks@qwreey|Quick Settings Tweaks: more in the quick settings menu|off"
  "bluetooth-battery|Bluetooth-Battery-Meter@maniacx.github.com|Bluetooth Battery Meter: headset battery levels|off"
  "weather|openweather-extension@penguin-teal.github.io|OpenWeather Refined: weather in the top bar|off"
  "search-light|search-light@icedman.github.com|Search Light: Spotlight-style search popup|off"
  "burn-my-windows|burn-my-windows@schneegans.github.com|Burn My Windows: window open and close effects|off"
)
EXT_IDS=()
declare -gA EXT_UUID=() EXT_LABEL=() EXT_DEFAULT=() EXT_SELECTED=()
for _e in "${GNOME_EXTENSIONS[@]}"; do
  IFS='|' read -r _id _uuid _label _def <<<"$_e"
  EXT_IDS+=("$_id"); EXT_UUID[$_id]=$_uuid; EXT_LABEL[$_id]=$_label; EXT_DEFAULT[$_id]=$_def
done
unset _e _id _uuid _label _def

ext_select_defaults() {
  local id
  EXT_SELECTED=()
  for id in "${EXT_IDS[@]}"; do [[ ${EXT_DEFAULT[$id]} == on ]] && EXT_SELECTED[$id]=1; done
  return 0
}

# Picked extension ids, in list order
selected_extensions() {
  local id
  for id in "${EXT_IDS[@]}"; do [[ -n ${EXT_SELECTED[$id]:-} ]] && echo "$id"; done
  return 0
}

# Add UUIDs to GNOME's enabled extensions (they load at the next login)
enable_extensions() {
  local cur u list=() new
  cur=$(gsettings get org.gnome.shell enabled-extensions 2>/dev/null)
  mapfile -t list < <(grep -o "'[^']*'" <<<"$cur" | tr -d "'")
  for u; do [[ " ${list[*]} " == *" $u "* ]] || list+=("$u"); done
  new=$(printf "'%s', " "${list[@]}")
  gsettings set org.gnome.shell enabled-extensions "[${new%, }]"
  gsettings set org.gnome.shell disable-user-extensions false
}

task gnome_extensions gnome "Popular GNOME extensions (you pick which)"
task_gnome_extensions() {
  local ids=() id uuid ver dir tmp url enable=() failed=()
  mapfile -t ids < <(selected_extensions)
  (( ${#ids[@]} )) || { echo "no extensions picked"; return 0; }
  ver=$(gnome-shell --version 2>/dev/null | grep -oE '[0-9]+' | head -1)
  [[ -n $ver ]] || { echo "error: gnome-shell isn't installed" >&2; return 1; }
  pkg_install curl jq unzip
  dir=${XDG_DATA_HOME:-$HOME/.local/share}/gnome-shell/extensions
  tmp=$(mktemp -d)
  for id in "${ids[@]}"; do
    uuid=${EXT_UUID[$id]}
    if [[ -z $uuid ]]; then
      pkg_install flatpak
      sudo flatpak remote-add --if-not-exists flathub https://flathub.org/repo/flathub.flatpakrepo
      flatpak_install com.mattjakeman.ExtensionManager
      continue
    fi
    if [[ -f $dir/$uuid/metadata.json ]]; then
      echo "${EXT_LABEL[$id]%%:*}: already installed"
      enable+=("$uuid")
      continue
    fi
    # The build for this GNOME version, if the author has made one
    url=$(curl -fsSL "https://extensions.gnome.org/extension-info/?uuid=$uuid&shell_version=$ver" 2>/dev/null \
      | jq -r '.download_url // empty' 2>/dev/null)
    if [[ -n $url ]] && curl -fsSL -o "$tmp/ext.zip" "https://extensions.gnome.org$url" \
        && mkdir -p "$dir/$uuid" && unzip -qo "$tmp/ext.zip" -d "$dir/$uuid"; then
      [[ -d $dir/$uuid/schemas ]] && glib-compile-schemas "$dir/$uuid/schemas"
      echo "${EXT_LABEL[$id]%%:*}: installed"
      enable+=("$uuid")
    else
      rm -rf "${dir:?}/$uuid"
      echo "warning: ${EXT_LABEL[$id]%%:*}: no build for GNOME $ver, or the download failed" >&2
      failed+=("${EXT_LABEL[$id]%%:*}")
    fi
    rm -f "$tmp/ext.zip"
  done
  rm -rf "$tmp"
  (( ${#failed[@]} )) && note "Not installed (no build for GNOME $ver yet, or no network): ${failed[*]}. Extension Manager can add them once they're updated."
  if (( ${#enable[@]} )); then
    [[ -n ${DBUS_SESSION_BUS_ADDRESS:-} ]] || { defer "extensions are switched on from a desktop session"; return; }
    enable_extensions "${enable[@]}"
    note "Your GNOME extensions turn on at your next login. Set them up in Extension Manager (or the Extensions app)."
  fi
  (( ${#failed[@]} == 0 ))
}

task gnome_dash gnome "Dash: pin your browser in place of Epiphany, drop Software"
task_gnome_dash() {
  # A dash that pins neither is left alone
  local browser fav new
  browser=$(default_browser)
  [[ -n $browser ]] || return 0
  [[ -n ${DBUS_SESSION_BUS_ADDRESS:-} ]] || { defer "the dash can only be changed from a desktop session"; return; }
  fav=$(gsettings get org.gnome.shell favorite-apps 2>/dev/null)
  new=$(sed -e "s/'org\.gnome\.Epiphany\.desktop'/'$browser'/" \
            -e "s/, *'org\.gnome\.Software\.desktop'//; s/'org\.gnome\.Software\.desktop', *//" <<<"$fav")
  [[ -n $fav && $new != "$fav" ]] && gsettings set org.gnome.shell favorite-apps "$new"
  return 0
}

task cosmic_remove_others cosmic "Remove KDE Plasma and GNOME"
task_cosmic_remove_others() {
  # Only from outside a Plasma or GNOME session
  if in_desktop KDE || in_desktop GNOME; then
    defer "you're logged into ${XDG_CURRENT_DESKTOP}; KDE and GNOME are removed from inside COSMIC"; return
  fi
  local rc=0 portals=~/.config/xdg-desktop-portal/portals.conf
  remove_kde pre-cosmic || rc=1
  # GNOME. Kept: what COSMIC uses (gnome-keyring, seahorse, evince, file-roller,
  # gnome-boxes) and gvfs, which COSMIC Files mounts phones and network shares
  # through. Marked explicit so -s doesn't take them as GNOME's dependencies.
  mark_explicit gnome-keyring seahorse evince file-roller gnome-boxes $(pacman -Qq | grep '^gvfs')
  [[ -f $portals.cosmic && ! -f $portals ]] && mv "$portals.cosmic" "$portals"
  remove_gnome gnome-keyring seahorse evince file-roller gnome-boxes 'gvfs.*' || rc=1
  return $rc
}

task cosmic_secrets cosmic "Saved passwords: KWallet -> gnome-keyring (browsers may ask again)" off
task_cosmic_secrets() { migrate_secrets kwallet gnome-keyring cosmic; }

task gnome_remove_others gnome "Remove KDE Plasma and COSMIC with all their apps, and SnapPea"
task_gnome_remove_others() {
  # Only from outside both (log into GNOME first)
  if in_desktop KDE || in_desktop COSMIC; then
    defer "you're logged into ${XDG_CURRENT_DESKTOP}; KDE and COSMIC are removed from inside GNOME"; return
  fi
  local rc=0
  remove_kde pre-gnome || rc=1

  # COSMIC, with every app it brought and the dependencies nothing else needs.
  # Haul is kept (it works on any desktop). switcheroo-control (GNOME's "Launch
  # using Discrete GPU") and alsa-utils came in with COSMIC but GNOME uses them.
  mark_explicit switcheroo-control alsa-utils
  if ! remove_set $( { pacman -Sgq cosmic 2>/dev/null; pacman -Qq | grep -E '^cosmic-|^xdg-desktop-portal-cosmic$'; \
        printf '%s\n' cosmic-session cosmic-greeter cosmic-icon-theme cosmic-applet-network-plus \
        xdg-desktop-portal-cosmic pop-launcher; } | sort -u ); then
    echo "warning: COSMIC package removal failed; check pacman output above" >&2
    rc=1
  else
    [[ -n $REMOVED ]] && drop_orphans
    # Its files outside the packages (~/.config.pre-gnome still has the
    # config), also when the packages went on an earlier run
    installed_of cosmic-session cosmic-comp | grep -q . || purge_cosmic_files
  fi
  return $rc
}

task gnome_secrets gnome "Saved passwords: KWallet -> gnome-keyring (browsers may ask again)" off
task_gnome_secrets() { migrate_secrets kwallet gnome-keyring gnome; }

# Default apps every GTK desktop here shares (LibreOffice, Brave, File Roller, VLC)
common_defaults() {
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
  mime_default brave-origin.desktop text/html application/xhtml+xml x-scheme-handler/http \
    x-scheme-handler/https x-scheme-handler/about x-scheme-handler/unknown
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
}

IMAGE_TYPES="image/jpeg image/jpg image/pjpeg image/png image/gif image/bmp image/x-bmp image/webp
  image/tiff image/svg+xml image/svg+xml-compressed image/avif image/heic image/heif image/x-icon
  image/vnd.microsoft.icon image/jxl image/x-portable-pixmap image/x-portable-graymap image/x-portable-bitmap"
PDF_TYPES="application/pdf application/x-bzpdf application/x-gzpdf application/postscript image/vnd.djvu
  application/x-cbz application/x-cbr application/epub+zip"
TEXT_TYPES="text/plain text/markdown text/x-log text/xml application/xml application/json application/x-yaml
  application/toml text/x-python application/x-shellscript text/x-shellscript text/x-csrc text/x-chdr
  text/x-c++src text/rust text/css text/javascript application/javascript application/x-zerosize"

task cosmic_look cosmic "Look: COSMIC's defaults (theme, fonts, cursor, wallpaper, terminal)"
task_cosmic_look() {
  drop_artix_presets
  reset_toolkit_look
  # COSMIC's default fonts (Open Sans, Noto Sans Mono) and terminal
  pkg_install ttf-opensans noto-fonts cosmic-terminal
  set_default_terminal cosmic com.system76.CosmicTerm.desktop
  # COSMIC writes its default theme, wallpaper and interface settings (icons,
  # fonts) back at the next login when these are missing
  move_aside ~/.config/cosmic/com.system76.CosmicTheme.* ~/.config/cosmic/com.system76.CosmicThemeBundle.* \
    ~/.config/cosmic/com.system76.CosmicBackground* ~/.config/cosmic/com.system76.CosmicTk \
    ~/.config/cosmic/com.system76.CosmicTerm
  [[ -n ${DBUS_SESSION_BUS_ADDRESS:-} ]] && reset_gnome_keys
  note "COSMIC's default look comes back at your next login. Your old theme files are in $(look_backup_dir)."
  return 0
}

task plasma_look plasma "Look: Plasma's defaults (Breeze, fonts, cursor, wallpaper, terminal)"
task_plasma_look() {
  drop_artix_presets
  reset_toolkit_look
  # Plasma's default fonts (Noto Sans, Hack) and terminal (Konsole, default profile)
  pkg_install noto-fonts ttf-hack konsole
  local k
  for k in font fixed smallestReadableFont toolBarFont menuFont; do
    kwriteconfig6 --file kdeglobals --group General --key "$k" --delete
  done
  kwriteconfig6 --file kdeglobals --group WM --key activeFont --delete
  kwriteconfig6 --file kdeglobals --group General --key TerminalApplication konsole
  kwriteconfig6 --file kdeglobals --group General --key TerminalService org.kde.konsole.desktop
  move_aside ~/.config/konsolerc ~/.local/share/konsole
  set_default_terminal kde org.kde.konsole.desktop
  # The plasma-apply tools talk to the running Plasma shell
  in_desktop KDE || { defer "Plasma's look is applied from inside Plasma"; return; }
  [[ -n ${DBUS_SESSION_BUS_ADDRESS:-} ]] && reset_gnome_keys
  plasma-apply-lookandfeel --apply org.kde.breeze.desktop
  plasma-apply-colorscheme BreezeLight
  plasma-apply-cursortheme breeze_cursors
  plasma-apply-desktoptheme default
  kwriteconfig6 --file kdeglobals --group Icons --key Theme breeze
  kwriteconfig6 --file kdeglobals --group KDE --key widgetStyle Breeze
  local next=/usr/share/wallpapers/Next
  [[ -d $next ]] && plasma-apply-wallpaperimage "$next"
  note "Plasma is back on its default Breeze look. Log out and back in for every app to pick it up. Your old theme files are in $(look_backup_dir)."
  return 0
}

task gnome_look gnome "Look: GNOME's defaults (Adwaita, fonts, cursor, wallpaper, terminal)"
task_gnome_look() {
  drop_artix_presets
  reset_toolkit_look
  # GNOME's default fonts (Adwaita Sans, Adwaita Mono), icons, wallpapers and
  # terminal (Console)
  pkg_install adwaita-icon-theme adwaita-fonts gnome-backgrounds gnome-console
  set_default_terminal gnome org.gnome.Console.desktop
  [[ -n ${DBUS_SESSION_BUS_ADDRESS:-} ]] || { defer "GNOME's look is reset from a desktop session"; return; }
  reset_gnome_keys
  # Console back on its defaults (system font, follows the system style)
  dconf reset -f /org/gnome/Console/
  gsettings set org.gnome.desktop.default-applications.terminal exec kgx 2>/dev/null
  note "GNOME is back on its default look. Log out and back in for every app to pick it up. Your old theme files are in $(look_backup_dir)."
  return 0
}

task cosmic_defaults cosmic "Default apps: COSMIC Files/Viewer/Edit, Evince, LibreOffice, VLC"
task_cosmic_defaults() {
  # Runs after the KDE/GNOME removal so defaults left pointing at removed apps
  # get replaced in the same run. A switch from another desktop starts fresh;
  # after that anything you picked yourself is kept.
  local MIME_DESKTOP=cosmic
  mime_fresh cosmic
  mime_default com.system76.CosmicViewer.desktop $IMAGE_TYPES
  mime_default org.gnome.Evince.desktop $PDF_TYPES
  mime_default com.system76.CosmicEdit.desktop $TEXT_TYPES
  mime_default com.system76.CosmicFiles.desktop inode/directory inode/mount-point
  common_defaults
}

task gnome_defaults gnome "Default apps: Files, Loupe, Papers, Text Editor, LibreOffice, VLC"
task_gnome_defaults() {
  local MIME_DESKTOP=gnome
  mime_fresh gnome
  mime_default org.gnome.Loupe.desktop $IMAGE_TYPES
  mime_default org.gnome.Papers.desktop $PDF_TYPES
  mime_default org.gnome.TextEditor.desktop $TEXT_TYPES
  mime_default org.gnome.Nautilus.desktop inode/directory inode/mount-point
  common_defaults
}

# =============================================================================
# Selection
# =============================================================================
declare -gA SELECTED=()
DESKTOP=
DRY_RUN=0
ASSUME_YES=0
LIST_ONLY=0
ONLY=
SKIP=
WITH=
EXTENSIONS=
NO_GENERAL=0
FORCE=0

# Task ids in SECTION, in run order
section_tasks() {
  local id
  for id in "${TASK_IDS[@]}"; do [[ ${TASK_SECTION[$id]} == "$1" ]] && echo "$id"; done
  return 0
}

is_task() { [[ -n ${TASK_SECTION[$1]+x} ]]; }

# Select SECTION's tasks that are on by default
select_defaults() {
  local id
  for id in $(section_tasks "$1"); do
    [[ ${TASK_DEFAULT[$id]} == on ]] && SELECTED[$id]=1
  done
  return 0
}

# Deselect every task in SECTION
clear_section() {
  local id
  for id in $(section_tasks "$1"); do unset "SELECTED[$id]"; done
  return 0
}

# Selected task ids, in run order
selected_tasks() {
  local id
  for id in "${TASK_IDS[@]}"; do [[ -n ${SELECTED[$id]:-} ]] && echo "$id"; done
  return 0
}

count_selected() {
  local id n=0
  for id in $(section_tasks "$1"); do [[ -n ${SELECTED[$id]:-} ]] && ((n++)); done
  echo "$n"
}

# The desktop you're logged into (cosmic, plasma, gnome), or nothing
current_desktop() {
  local d
  for d in "${DESKTOPS[@]}"; do in_desktop "${DESKTOP_XDG[$d]}" && { echo "$d"; return 0; }; done
  return 0
}

# Build SELECTED (and the GNOME extensions) from the command line (no menus)
select_from_args() {
  local id
  ext_select_defaults
  if [[ -n $EXTENSIONS ]]; then
    EXT_SELECTED=()
    [[ $EXTENSIONS == none ]] || for id in ${EXTENSIONS//,/ }; do
      [[ -n ${EXT_UUID[$id]+x} ]] || { echo "error: unknown extension '$id' (see --list)" >&2; return 1; }
      EXT_SELECTED[$id]=1
    done
  fi
  if [[ -n $ONLY ]]; then
    for id in ${ONLY//,/ }; do
      is_task "$id" || { echo "error: unknown task '$id' (see --list)" >&2; return 1; }
      SELECTED[$id]=1
    done
  else
    (( NO_GENERAL )) || select_defaults general
    [[ -n $DESKTOP ]] && select_defaults "$DESKTOP"
  fi
  for id in ${WITH//,/ }; do
    is_task "$id" || { echo "error: unknown task '$id' (see --list)" >&2; return 1; }
    SELECTED[$id]=1
  done
  for id in ${SKIP//,/ }; do
    is_task "$id" || { echo "error: unknown task '$id' (see --list)" >&2; return 1; }
    unset "SELECTED[$id]"
  done
  return 0
}

# Refuse a selection that mixes two desktops' tasks
check_selection() {
  local d found=()
  for d in "${DESKTOPS[@]}"; do (( $(count_selected "$d") )) && found+=("$d"); done
  if (( ${#found[@]} > 1 )); then
    echo "error: the selection mixes desktops (${found[*]}); pick one desktop to migrate to" >&2
    return 1
  fi
  (( ${#SELECTED[@]} )) || { echo "Nothing selected."; return 1; }
  return 0
}

# =============================================================================
# Terminal UI (whiptail, or dialog)
# =============================================================================
UI=
BACKTITLE="$TOOLBOX_NAME $TOOLBOX_VERSION  --  Artix + ${INIT_NAME[${INIT:-dinit}]} setup"
# Green-phosphor terminal look for whiptail (no blue: many terminal themes
# draw it as a washed-out light blue)
export NEWT_COLORS='
root=green,black
roottext=green,black
helpline=green,black
border=green,black
window=lightgray,black
shadow=black,black
title=brightgreen,black
button=black,green
actbutton=black,brightgreen
compactbutton=lightgray,black
checkbox=lightgray,black
actcheckbox=black,green
entry=lightgray,black
label=lightgray,black
listbox=lightgray,black
actlistbox=black,green
sellistbox=brightgreen,black
actsellistbox=black,brightgreen
textbox=lightgray,black
acttextbox=black,green
emptyscale=,black
fullscale=,green
disentry=gray,black
'

ui_detect() {
  if command -v whiptail &>/dev/null; then UI=whiptail
  elif command -v dialog &>/dev/null; then UI=dialog
  else
    echo "The menus need whiptail (package libnewt). Installing it..."
    sudo pacman -S --needed --noconfirm libnewt && UI=whiptail
  fi
  [[ -n $UI ]]
}

# Screen-filling box sizes
ui_size() {
  local lines cols
  lines=$(tput lines 2>/dev/null || echo 24)
  cols=$(tput cols 2>/dev/null || echo 80)
  UI_H=$(( lines - 4 )); (( UI_H < 15 )) && UI_H=15
  UI_W=$(( cols - 6 )); (( UI_W > 96 )) && UI_W=96; (( UI_W < 60 )) && UI_W=60
  UI_L=$(( UI_H - 9 )); (( UI_L < 4 )) && UI_L=4
  return 0
}

# ui TITLE WIDGET-ARGS... : runs the widget; its answer goes to stdout
ui() {
  local title=$1
  shift
  "$UI" --backtitle "$BACKTITLE" --title " $title " "$@" 3>&1 1>&2 2>&3
}

# Normalise checklist output (whiptail quotes each tag, dialog doesn't)
ui_tags() { local out=${1//\"/}; printf '%s\n' $out; }

# Checklist of SECTION's tasks; updates SELECTED. Returns 1 on Cancel.
ui_pick_section() {
  local section=$1 title=$2 text=$3 id out items=()
  for id in $(section_tasks "$section"); do
    items+=("$id" "${TASK_LABEL[$id]}" "$([[ -n ${SELECTED[$id]:-} ]] && echo ON || echo OFF)")
  done
  ui_size
  out=$(ui "$title" --separate-output --checklist "$text" "$UI_H" "$UI_W" "$UI_L" "${items[@]}") || return 1
  clear_section "$section"
  for id in $(ui_tags "$out"); do SELECTED[$id]=1; done
  return 0
}

ui_desktop() {
  local cur d out items=()
  cur=$(current_desktop)
  for d in "${DESKTOPS[@]}"; do
    items+=("$d" "${DESKTOP_NAME[$d]}$([[ $d == "$cur" ]] && echo "  (you're logged into it)")" \
      "$([[ $d == "${DESKTOP:-}" ]] && echo ON || echo OFF)")
  done
  items+=(none "No desktop change" "$([[ -z $DESKTOP ]] && echo ON || echo OFF)")
  ui_size
  out=$(ui "Desktop migration" --radiolist \
"Which desktop should this machine end up on? It is installed, gets its login
screen, and the other desktops are removed (that part waits until you're
logged into the new one: reboot and run the toolbox again).
Space selects, Enter confirms." "$UI_H" "$UI_W" "$UI_L" "${items[@]}") || return 0
  out=${out//\"/}
  for d in "${DESKTOPS[@]}"; do clear_section "$d"; done
  if [[ $out == none || -z $out ]]; then
    DESKTOP=
    return 0
  fi
  DESKTOP=$out
  select_defaults "$DESKTOP"
  ui_pick_section "$DESKTOP" "${DESKTOP_NAME[$DESKTOP]} tweaks" \
"Everything the ${DESKTOP_NAME[$DESKTOP]} migration does. Untick what you don't want.
Space toggles, Enter confirms." || { clear_section "$DESKTOP"; DESKTOP=; return 0; }
  [[ $DESKTOP == gnome && -n ${SELECTED[gnome_extensions]:-} ]] && ui_extensions
  return 0
}

ui_extensions() {
  local id out items=()
  for id in "${EXT_IDS[@]}"; do
    items+=("$id" "${EXT_LABEL[$id]}" "$([[ -n ${EXT_SELECTED[$id]:-} ]] && echo ON || echo OFF)")
  done
  ui_size
  out=$(ui "GNOME extensions" --separate-output --checklist \
"Popular extensions to install from extensions.gnome.org (the build for your
GNOME version). They switch on at your next login. Space toggles, Enter confirms." \
    "$UI_H" "$UI_W" "$UI_L" "${items[@]}") || return 0
  EXT_SELECTED=()
  for id in $(ui_tags "$out"); do EXT_SELECTED[$id]=1; done
  return 0
}

ui_general() {
  ui_pick_section general "General setup" \
"Apps, services and tweaks for any desktop. Untick what you don't want.
Space toggles, Enter confirms."
  return 0
}

# Show the selection; returns 0 to apply
ui_review() {
  local id n=0 text
  text="These tasks run in this order:\n\n"
  for id in $(selected_tasks); do
    ((n++))
    text+=$(printf '%3d. %s' "$n" "${TASK_LABEL[$id]}")"\n"
    if [[ $id == gnome_extensions ]]; then
      local e
      for e in $(selected_extensions); do text+="       - ${EXT_LABEL[$e]%%:*}\n"; done
    fi
  done
  if (( n == 0 )); then
    ui "Nothing to do" --msgbox "Nothing is selected yet." 8 50
    return 1
  fi
  text+="\nApply now? You'll be asked for your sudo password."
  ui_size
  ui "Review and apply" --scrolltext --yes-button Apply --no-button Back \
    --yesno "$(printf '%b' "$text")" "$UI_H" "$UI_W"
}

ui_main() {
  local choice dname ext_item
  ui_detect || { echo "error: no whiptail or dialog; use --yes with --desktop/--only" >&2; return 1; }
  select_defaults general
  ext_select_defaults
  while :; do
    dname=${DESKTOP:+${DESKTOP_NAME[$DESKTOP]} ($(count_selected "$DESKTOP") tasks)}
    ext_item=()
    [[ $DESKTOP == gnome ]] && ext_item=(extensions "GNOME extensions     [$(selected_extensions | wc -l) picked]")
    ui_size
    choice=$(ui "Main menu" --menu \
"Set up this Artix + ${INIT_NAME[${INIT:-dinit}]} machine. Pick a section, then Review and apply.
Nothing changes until you apply." "$UI_H" "$UI_W" "$UI_L" \
      desktop "Desktop migration    [${dname:-no change}]" \
      general "General setup        [$(count_selected general) of $(section_tasks general | wc -l) selected]" \
      "${ext_item[@]}" \
      apply   "Review and apply" \
      about   "About" \
      quit    "Quit without changes") || return 1
    case $choice in
      desktop) ui_desktop ;;
      general) ui_general ;;
      extensions) ui_extensions ;;
      apply)   ui_review && { clear; return 0; } ;;
      about)   ui "About" --msgbox \
"$TOOLBOX_NAME $TOOLBOX_VERSION

Moves an Artix Linux install (dinit, OpenRC, runit or s6) between COSMIC, KDE Plasma and GNOME, and
sets up apps, services and fixes. Every task is safe to run again: what's
already done is left alone.

A full log of each run is kept in ~/.local/state/artix-toolbox/.

Unofficial: not affiliated with the Artix Linux project. Use at your own risk." 17 "$UI_W" ;;
      quit|*)  return 1 ;;
    esac
  done
}

# =============================================================================
# Running
# =============================================================================
declare -gA RESULT=()
LOG_FILE=
NOTES_FILE=

c_bold=$'\e[1m' c_banner=$'\e[1;30;42m' c_green=$'\e[32m' c_red=$'\e[31m' c_yellow=$'\e[33m' c_off=$'\e[0m'
[[ -t 1 ]] || { c_bold= c_banner= c_green= c_red= c_yellow= c_off=; }

banner() { printf '\n%s %-76s %s\n' "$c_banner" "$*" "$c_off"; }

# Keep sudo's timestamp fresh for long runs
sudo_keepalive() {
  sudo -v || return 1
  ( while kill -0 "$$" 2>/dev/null; do sleep 50; sudo -n true 2>/dev/null; done ) &
  SUDO_KEEPALIVE_PID=$!
}

run_tasks() {
  local ids=() id n=0 rc total
  mapfile -t ids < <(selected_tasks)
  total=${#ids[@]}
  for id in "${ids[@]}"; do
    ((n++))
    banner "[$n/$total] ${TASK_LABEL[$id]}"
    if (( DRY_RUN )); then
      echo "(dry run: task_$id not run)"
      RESULT[$id]=dry
      continue
    fi
    ( cd ~ && "task_$id" )
    rc=$?
    case $rc in
      0) RESULT[$id]=ok;     echo "${c_green}done${c_off}" ;;
      3) RESULT[$id]=later;  echo "${c_yellow}waits for the next run${c_off}" ;;
      2) RESULT[$id]=fatal;  echo "${c_red}failed: stopping here so nothing builds on a half-done step${c_off}"; break ;;
      *) RESULT[$id]=failed; echo "${c_yellow}finished with errors (exit $rc); carrying on${c_off}" ;;
    esac
  done
}

# Results by state: sets SUM_OK (count) and the SUM_LATER, SUM_FAILED and
# SUM_NOTRUN arrays of task ids
tally() {
  local id
  SUM_OK=0 SUM_LATER=() SUM_FAILED=() SUM_NOTRUN=()
  for id in $(selected_tasks); do
    case ${RESULT[$id]:-} in
      ok|dry) ((SUM_OK++)) ;;
      later) SUM_LATER+=("$id") ;;
      failed|fatal) SUM_FAILED+=("$id") ;;
      *) SUM_NOTRUN+=("$id") ;;
    esac
  done
  return 0
}

# Every task and how it went (for the log)
results_list() {
  local id tag
  for id in $(selected_tasks); do
    case ${RESULT[$id]:-} in
      ok) tag=" OK  " ;; dry) tag=" DRY " ;; later) tag="LATER" ;; failed|fatal) tag="FAIL " ;; *) tag="SKIP " ;;
    esac
    printf '  [%s] %s\n' "$tag" "${TASK_LABEL[$id]}"
  done
}

# --- Finishing in the new desktop ---------------------------------------------
# A move started from inside the old desktop can't remove that desktop there
# and then (it would take the session, and this terminal, with it mid-pacman),
# and some steps need the new desktop's own session. Those wait (exit 3).
# Rather than leave them to be remembered, the run queues them: an autostart
# entry that only fires in the new desktop opens a terminal at your first login
# there and runs them, asking for your sudo password, which removes the old
# desktop then and there. The entry deletes itself before it runs; a step that
# still can't finish queues itself again.
FINISH_QUEUED=

finish_dir() { echo "${XDG_STATE_HOME:-$HOME/.local/state}/artix-toolbox/finish"; }
finish_autostart() { echo "${XDG_CONFIG_HOME:-$HOME/.config}/autostart/artix-toolbox-finish.desktop"; }

# The desktop the waiting tasks need: the one being moved to, or else the
# section of the first waiting desktop task. Needs tally.
later_desktop() {
  local id
  [[ -n $DESKTOP ]] && { echo "$DESKTOP"; return 0; }
  for id in "${SUM_LATER[@]}"; do
    [[ ${TASK_SECTION[$id]} != general ]] && { echo "${TASK_SECTION[$id]}"; return 0; }
  done
  return 0
}

# Queue the waiting tasks (SUM_LATER, from tally) for the first login into
# their desktop. Sets FINISH_QUEUED to that desktop. Not when you're already
# in it: running again there is the next step, and the summary says so.
queue_finish() {
  local d dir self ids launch
  FINISH_QUEUED=
  (( ${#SUM_LATER[@]} )) || return 0
  d=$(later_desktop)
  [[ -n $d && $(current_desktop) != "$d" ]] || return 0
  dir=$(finish_dir)
  self=$(realpath "${BASH_SOURCE[0]}" 2>/dev/null) || return 0
  mkdir -p "$dir" "$(dirname "$(finish_autostart)")"
  # A copy, so it still runs if the checkout moves or changes meanwhile
  [[ $self == "$dir/artix-toolbox.sh" ]] || install -m 755 "$self" "$dir/artix-toolbox.sh"
  ids=$(IFS=,; echo "${SUM_LATER[*]}")

  cat > "$dir/finish" <<EOF
#!/bin/bash
# Written by the $TOOLBOX_NAME: finishes the move to ${DESKTOP_NAME[$d]}.
# Runs once, from the autostart entry, at your first login there. Only one at
# a time: it has been started twice at a first GNOME login, and that
# had two runs fighting over pacman's lock, with one of them failing.
exec 9> '$dir/lock'
flock -n 9 || exit 0
rm -f '$(finish_autostart)'
echo 'Finishing the move to ${DESKTOP_NAME[$d]}: removing the old desktop and the steps that needed this one.'
echo
'$dir/artix-toolbox.sh' --desktop $d --only $ids --yes
echo
read -rp 'Press Enter to close this window. '
EOF
  chmod 755 "$dir/finish"

  # The first terminal found, preferring the new desktop's own
  launch=$dir/launch
  cat > "$launch" <<EOF
#!/bin/sh
# Opens a terminal running $dir/finish (see artix-toolbox.sh)
sleep 3
f='$dir/finish'
command -v xdg-terminal-exec >/dev/null && exec xdg-terminal-exec "\$f"
for t in kgx gnome-terminal konsole cosmic-term xterm; do
  command -v \$t >/dev/null || continue
  case \$t in
    kgx|gnome-terminal) exec \$t -- "\$f" ;;
    *) exec \$t -e "\$f" ;;
  esac
done
EOF
  chmod 755 "$launch"

  # Quoted only when it has to be: cosmic-session takes a quoted Exec as a
  # program whose name starts with a quote, and starts nothing
  local exec_line=$launch
  [[ $launch =~ ^[A-Za-z0-9_.\/@%+-]+$ ]] || exec_line="\"$launch\""
  cat > "$(finish_autostart)" <<EOF
[Desktop Entry]
Type=Application
Name=Finish moving to ${DESKTOP_NAME[$d]} ($TOOLBOX_NAME)
Exec=$exec_line
OnlyShowIn=${DESKTOP_XDG[$d]};
NoDisplay=true
X-GNOME-Autostart-enabled=true
EOF
  echo "queued for your first login into ${DESKTOP_NAME[$d]}: $ids"
  FINISH_QUEUED=$d
}

# True when pacman replaced the running kernel (its modules are gone)
kernel_updated() { [[ ! -d /usr/lib/modules/$(uname -r) ]]; }

# Did this run hand the next boot to a different login screen?
login_screen_changed() {
  local id
  for id in cosmic_greeter gnome_greeter plasma_sddm; do
    [[ ${RESULT[$id]:-} == ok ]] && return 0
  done
  return 1
}

# How to get to DESKTOP at its login screen
login_how() {
  case $1 in
    gnome)  echo "At the login screen, pick GNOME from the session list, then log in." ;;
    cosmic) echo "At the COSMIC login screen, log in (COSMIC is the session)." ;;
    plasma) echo "At the SDDM login screen, choose Plasma (bottom left), then log in." ;;
  esac
}

# The numbered "What to do next" steps
next_steps() {
  local self steps=() groups= reboot=0 there=0 d=${DESKTOP:-$FINISH_QUEUED}
  self=$(realpath "$0" 2>/dev/null || echo "$0")
  [[ -s ${NOTES_FILE:-}.groups ]] && groups=$(sort -u "$NOTES_FILE.groups" | paste -sd, | sed 's/,/, /g')
  [[ -n $d && $(current_desktop) == "$d" ]] && there=1

  if (( ${#SUM_FAILED[@]} )); then
    local redo=("${SUM_FAILED[@]}" "${SUM_NOTRUN[@]}")
    steps+=("Some tasks failed. Their errors are in the log: $LOG_FILE
   Fix the cause, then run those (and any not run) again:
   $self --only $(IFS=,; echo "${redo[*]}") --yes")
  fi
  if (( ${#SUM_LATER[@]} )) || login_screen_changed || kernel_updated; then
    reboot=1
  fi
  if (( reboot )); then
    if kernel_updated; then
      steps+=("Reboot (the kernel was updated):  sudo reboot")
    else
      steps+=("Reboot:  sudo reboot")
    fi
    [[ -n $d ]] && (( ! there )) && steps+=("$(login_how "$d")")
    if (( ${#SUM_LATER[@]} )); then
      if [[ -n $FINISH_QUEUED ]]; then
        steps+=("When you log into ${DESKTOP_NAME[$FINISH_QUEUED]}, a terminal opens on its own and finishes the
   move, removing the old desktop. Type your password there when it asks.
   If no terminal opens, run:  $(finish_dir)/finish")
      elif [[ -n $d ]]; then
        steps+=("Open a terminal in ${DESKTOP_NAME[$d]} and finish the migration:
   $self --desktop $d --no-general --yes")
      else
        steps+=("Run the toolbox again to finish:
   $self --only $(IFS=,; echo "${SUM_LATER[*]}") --yes")
      fi
    fi
  elif [[ -n $groups ]]; then
    steps+=("Log out and back in, so your new groups ($groups) take effect.")
  fi
  (( ${#steps[@]} )) || steps+=("Nothing. You're all set.")

  local i
  for i in "${!steps[@]}"; do printf ' %d. %s\n' $((i + 1)) "${steps[$i]}"; done
}

# What the run did and what to do next (shown on screen and in the menus)
summary() {
  local id total
  tally
  total=$(selected_tasks | wc -l)
  if [[ -n $DESKTOP ]]; then
    printf '%s migration: %d of %d tasks done' "${DESKTOP_NAME[$DESKTOP]}" "$SUM_OK" "$total"
  else
    printf '%d of %d tasks done' "$SUM_OK" "$total"
  fi
  (( ${#SUM_LATER[@]} )) && printf ', %d waiting for the next run' "${#SUM_LATER[@]}"
  (( ${#SUM_FAILED[@]} )) && printf ', %d failed' "${#SUM_FAILED[@]}"
  printf '.\n'

  if (( ${#SUM_FAILED[@]} )); then
    printf '\nFailed:\n'
    for id in "${SUM_FAILED[@]}"; do printf '  - %s\n' "${TASK_LABEL[$id]}"; done
  fi
  if (( ${#SUM_NOTRUN[@]} )); then
    printf '\nNot run (the run stopped at a failure): %d tasks\n' "${#SUM_NOTRUN[@]}"
  fi
  if (( ${#SUM_LATER[@]} )); then
    if [[ -n $DESKTOP ]]; then
      printf '\nWaiting until you are logged into %s:\n' "${DESKTOP_NAME[$DESKTOP]}"
    else
      printf '\nWaiting for the next run:\n'
    fi
    for id in "${SUM_LATER[@]}"; do printf '  - %s\n' "${TASK_LABEL[$id]}"; done
  fi

  if (( ! DRY_RUN )); then
    printf '\nWhat to do next:\n'
    next_steps
  fi

  if [[ -s ${NOTES_FILE:-} ]]; then
    printf '\nGood to know:\n'
    sort -u "$NOTES_FILE" | fold -s -w 74 | sed 's/^/  /'
  fi
  [[ -n $LOG_FILE ]] && printf '\nFull log (every task and its output): %s\n' "$LOG_FILE"
  (( ${#SUM_FAILED[@]} == 0 ))
}

usage() {
  cat <<EOF
$TOOLBOX_NAME $TOOLBOX_VERSION

Usage: ${0##*/} [options]

With no options, opens the menus.

  --desktop NAME   migrate to NAME: cosmic, plasma or gnome (its tasks, all on)
  --only IDS       run just these tasks (comma-separated ids, see --list)
  --skip IDS       leave these tasks out
  --with IDS       add these tasks to the selection (the ones off by default)
  --no-general     leave out the general tasks
  --extensions IDS GNOME extensions to install (see --list; "none" for none;
                   default: the ones marked *)
  -y, --yes        no menus: run the selection straight away
  -n, --dry-run    show what would run, change nothing
  -l, --list       list every task id and what it does
  --force          run on a system that isn't Artix
  -h, --help       this help
  -V, --version    version

Examples:
  ${0##*/} --desktop gnome --yes
  ${0##*/} --desktop gnome --extensions appindicator,caffeine,vitals --yes
  ${0##*/} --only quickemu,kvm,numlock --yes
  ${0##*/} --desktop cosmic --skip cosmic_greeter_fix,ollama --dry-run
EOF
}

list_tasks() {
  local section id
  for section in general "${DESKTOPS[@]}"; do
    printf '%s\n' "${c_bold}[${section}]${c_off}"
    for id in $(section_tasks "$section"); do
      printf '  %-24s %s\n' "$id" "${TASK_LABEL[$id]}"
    done
  done
  printf '%s\n' "${c_bold}[gnome extensions]${c_off} (--extensions; * = picked by default)"
  for id in "${EXT_IDS[@]}"; do
    printf '  %-22s %s %s\n' "$id" "$([[ ${EXT_DEFAULT[$id]} == on ]] && echo '*' || echo ' ')" "${EXT_LABEL[$id]}"
  done
}

parse_args() {
  while (( $# )); do
    case $1 in
      --desktop) DESKTOP=${2:-}; shift ;;
      --desktop=*) DESKTOP=${1#*=} ;;
      --only) ONLY=${2:-}; shift ;;
      --only=*) ONLY=${1#*=} ;;
      --skip) SKIP=${2:-}; shift ;;
      --skip=*) SKIP=${1#*=} ;;
      --with) WITH=${2:-}; shift ;;
      --with=*) WITH=${1#*=} ;;
      --extensions) EXTENSIONS=${2:-}; shift ;;
      --extensions=*) EXTENSIONS=${1#*=} ;;
      --no-general) NO_GENERAL=1 ;;
      -y|--yes) ASSUME_YES=1 ;;
      -n|--dry-run) DRY_RUN=1 ;;
      -l|--list) LIST_ONLY=1 ;;
      --force) FORCE=1 ;;
      -h|--help) usage; exit 0 ;;
      -V|--version) echo "$TOOLBOX_NAME $TOOLBOX_VERSION"; exit 0 ;;
      *) echo "error: unknown option '$1'" >&2; usage >&2; return 1 ;;
    esac
    shift
  done
  DESKTOP=${DESKTOP,,}
  [[ $DESKTOP == kde ]] && DESKTOP=plasma
  if [[ -n $DESKTOP && -z ${DESKTOP_NAME[$DESKTOP]+x} ]]; then
    echo "error: --desktop must be cosmic, plasma or gnome" >&2
    return 1
  fi
  return 0
}

# This sets up your user (config, AUR, Flatpaks, builds) and calls sudo where
# it needs root. Run as root, it would configure /root, and makepkg/paru refuse
# to build.
refuse_root() {
  (( EUID == 0 )) || return 0
  if [[ -n ${SUDO_USER:-} ]]; then
    echo "error: don't run this with sudo. Run it as $SUDO_USER:" >&2
    echo "  $0" >&2
  else
    echo "error: don't run this as root. Log in as your normal user and run it again." >&2
  fi
  echo "It asks for your sudo password when it needs it." >&2
  return 1
}

check_system() {
  (( FORCE )) && return 0
  if ! grep -qsx 'ID=artix' /etc/os-release; then
    echo "error: this is meant for Artix Linux (use --force to run anyway)" >&2
    return 1
  fi
  if [[ -z $INIT ]]; then
    echo "error: could not tell which init this system runs (dinit, OpenRC, runit or s6); set ARTIX_INIT to one of them" >&2
    return 1
  fi
  return 0
}

main() {
  parse_args "$@" || return 1
  USER=${USER:-$(id -un)}
  if (( LIST_ONLY )); then list_tasks; return 0; fi
  refuse_root || return 1
  check_system || return 1

  if (( ASSUME_YES || DRY_RUN )) || [[ -n $ONLY ]] || [[ ! -t 0 || ! -t 1 ]]; then
    select_from_args || return 1
  else
    [[ -n $DESKTOP ]] && select_defaults "$DESKTOP"
    ui_main || { clear; echo "Nothing changed."; return 0; }
  fi
  check_selection || return 1

  local state=${XDG_STATE_HOME:-$HOME/.local/state}/artix-toolbox rc
  NOTES_FILE=$(mktemp)
  if (( ! DRY_RUN )); then
    mkdir -p "$state"
    LOG_FILE=$state/$(date +%Y%m%d-%H%M%S).log
    sudo_keepalive || { echo "error: sudo is needed" >&2; return 1; }
    exec 5>&1 6>&2
    exec > >(tee -a "$LOG_FILE") 2>&1
  fi

  run_tasks
  if (( ! DRY_RUN )); then
    tally
    queue_finish
  fi
  banner "Results"
  results_list
  summary > "$NOTES_FILE.summary"
  rc=$?
  banner "Summary"
  cat "$NOTES_FILE.summary"

  if (( ! DRY_RUN )); then
    exec 1>&5 2>&6 5>&- 6>&-
    [[ -n ${SUDO_KEEPALIVE_PID:-} ]] && kill "$SUDO_KEEPALIVE_PID" 2>/dev/null
    if [[ -n $UI && -t 1 ]]; then
      ui_size
      ui "Finished" --scrolltext --msgbox "$(cat "$NOTES_FILE.summary")" "$UI_H" "$UI_W"
      clear
      cat "$NOTES_FILE.summary"
    fi
  fi
  rm -f "$NOTES_FILE" "$NOTES_FILE.summary" "$NOTES_FILE.groups"
  return $rc
}

# Run main unless sourced (the tests source this file to call its functions)
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
  exit $?
fi
