#!/bin/bash
# Builds a test VM base disk (tests/.vm/base-<init>.qcow2) without needing root:
# a container is provisioned, exported as a tar stream, and written straight
# into an ext4 image.
#   build-image.sh [dinit|openrc|runit|s6]
set -euo pipefail
cd "$(dirname "$0")"
init=${1:-dinit}
V=$PWD/.vm
mkdir -p "$V"
[ -f "$V/id_lab" ] || ssh-keygen -q -t ed25519 -N '' -C artix-toolbox-test -f "$V/id_lab"
img=artixlinux/artixlinux:base-$init
name=artix-toolbox-base-$init-$$
trap 'docker rm -f "$name" >/dev/null 2>&1 || true' EXIT
docker run --name "$name" \
  -v "$PWD/mirrorlist:/etc/pacman.d/mirrorlist:ro" \
  -v "$PWD/provision-base.sh:/provision-base.sh:ro" \
  -v "$PWD/svc.sh:/svc.sh:ro" \
  -v "$V/id_lab.pub:/key.pub:ro" \
  "$img" /provision-base.sh "$init"
docker cp "$name:/boot/vmlinuz-linux" "$V/vmlinuz-$init"
docker cp "$name:/boot/initramfs-linux-fallback.img" "$V/initramfs-$init.img"
chmod 644 "$V/vmlinuz-$init" "$V/initramfs-$init.img"
rm -f "$V/base-$init.raw" "$V/base-$init.qcow2"
# /.dockerenv has to go: OpenRC skips cgroups, udev and more when it sees it.
# mke2fs can populate a filesystem from a tar stream; use the Artix container's
# copy so this does not depend on the host's e2fsprogs version.
docker export "$name" | tar --delete -f - .dockerenv | docker run --rm -i -u "$(id -u):$(id -g)" -v "$V:/v" \
  "$img" mke2fs -q -t ext4 -L labroot -d - "/v/base-$init.raw" 24G
qemu-img convert -O qcow2 "$V/base-$init.raw" "$V/base-$init.qcow2"
rm -f "$V/base-$init.raw"
ls -lh "$V/base-$init.qcow2"
