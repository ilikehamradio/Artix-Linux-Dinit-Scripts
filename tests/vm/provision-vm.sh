#!/bin/bash
# Runs once inside a fresh test VM: a bare Artix with a sudo user to run the
# toolbox as, and what a desktop install would already have (graphics, sound).
#   provision-vm.sh <dinit|openrc|runit|s6>
set -euo pipefail
init=$1
cp /var/lib/lab/mirrorlist /etc/pacman.d/mirrorlist
echo labvm > /etc/hostname
printf '127.0.0.1 localhost labvm\n::1 localhost\n' > /etc/hosts
# The VM boots the kernel the image was built with (handed to qemu); a newer
# linux package would leave it without modules (no kvm, no new drivers).
grep -q '^IgnorePkg *= *linux$' /etc/pacman.conf || sed -i 's/^\[options\]$/[options]\nIgnorePkg = linux/' /etc/pacman.conf
pacman -Syu --noconfirm >/dev/null
pacman -S --noconfirm --needed sudo mesa xorg-xwayland pipewire pipewire-pulse wireplumber xdg-utils >/dev/null
if [ "$init" = dinit ]; then
  # Artix's dinit desktops run per-user services (sound among them)
  pacman -S --noconfirm --needed userspawn userspawn-dinit dbus-dinit-user \
    pipewire-dinit pipewire-pulse-dinit wireplumber-dinit >/dev/null
  ln -sf ../userspawn /etc/dinit.d/boot.d/userspawn
fi
# The base image enables elogind twice on runit (as "logind", which is a link to
# it, and as "elogind"); the second copy restarts every second and wipes
# /run/user/UID under the session. An installed system only has "logind".
[ "$init" != runit ] || unlink /etc/runit/runsvdir/default/elogind 2>/dev/null || true
id tester >/dev/null 2>&1 || useradd -m -G wheel,video,audio tester
echo tester:lab | chpasswd
echo 'tester ALL=(ALL:ALL) NOPASSWD: ALL' > /etc/sudoers.d/tester
install -m755 /root/insess /usr/local/bin/insess
# The image build loses the setuid bit D-Bus needs to start system services
# (polkit among them) on demand
chown root:dbus /usr/lib/dbus-daemon-launch-helper; chmod 4750 /usr/lib/dbus-daemon-launch-helper
if [ "$init" = dinit ]; then
  # as Artix's desktop installs have it: sound as the user's own services
  install -d -o tester -g tester /home/tester/.config /home/tester/.config/dinit.d /home/tester/.config/dinit.d/boot.d
  for s in pipewire pipewire-pulse wireplumber; do ln -sfn "/etc/dinit.d/user/$s" "/home/tester/.config/dinit.d/boot.d/$s"; done
fi
sync
