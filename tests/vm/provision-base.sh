#!/bin/bash
# Runs inside an artixlinux/artixlinux:base-<init> container. The container's
# filesystem becomes the test VM's disk, so this only installs what is needed
# to boot and be reached over SSH; the desktop is installed from inside the VM.
#   provision-base.sh <dinit|openrc|runit|s6>
set -euxo pipefail
init=${1:?init}
. /svc.sh
pacman -Syu --noconfirm
pacman -S --noconfirm --needed mkinitcpio
sed -i 's/^MODULES=.*/MODULES=(virtio_blk virtio_pci virtio_net virtio_gpu ext4)/' /etc/mkinitcpio.conf
pacman -S --noconfirm --needed linux base "$init" "elogind-$init" "dbus-$init" "openssh-$init" "dhcpcd-$init" sudo
ls /boot/initramfs-linux-fallback.img 2>/dev/null ||
  mkinitcpio -k "$(ls /usr/lib/modules | head -n1)" -S autodetect -g /boot/initramfs-linux-fallback.img
echo '/dev/vda / ext4 rw,relatime 0 1' > /etc/fstab
install -d -m700 /root/.ssh
install -m600 /key.pub /root/.ssh/authorized_keys
ssh-keygen -A
echo 'en_US.UTF-8 UTF-8' > /etc/locale.gen
locale-gen
echo 'LANG=en_US.UTF-8' > /etc/locale.conf
# /etc/hosts, hostname, resolv.conf and the mirrorlist are bind mounts in a
# container and export empty, so keep copies to restore on first boot.
install -Dm644 /etc/pacman.d/mirrorlist /var/lib/lab/mirrorlist
echo "$init" > /var/lib/lab/init
# The image's s6 service repository still points at the paths it was built in.
[ "$init" != s6 ] || s6 repository init -f
case "$init" in
  openrc) ln -sf /etc/init.d/elogind /etc/runlevels/boot/elogind; svc_enable openrc dbus sshd dhcpcd ;;
  runit)  svc_enable runit dbus elogind sshd dhcpcd ;;
  *)      svc_enable "$init" dbus elogind sshd dhcpcd ;;
esac
svc_commit "$init" container
if [ "$init" = s6 ]; then
  # The container image carries the supervision tree's FIFOs as plain files,
  # which leaves shutdown and reboot without a way to reach PID 1's helpers.
  for f in /etc/s6/current/run-image/service/*/fifo; do
    [ -p "$f" ] || { rm -f "$f"; mkfifo -m 600 "$f"; }
  done
fi
