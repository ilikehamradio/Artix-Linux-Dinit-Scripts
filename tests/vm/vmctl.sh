#!/bin/bash
# Controls a headless test VM.
#   start [init] | stop | wait [seconds] | ssh [cmd] | push <file> <remote> | reboot
#   shot <name> | key <qemu-key> | type <text> | qmp <json> | status
# LAB_INSTANCE (default 0) selects one of several VMs that can run side by side;
# each has its own disk, sockets and forwarded ports (SSH 22630+n, RDP 33890+n).
D="$(cd "$(dirname "$0")" && pwd)"; V="$D/.vm"; I=${LAB_INSTANCE:-0}
PORT=$((22740 + I)); RDP=$((33990 + I))
SSHOPTS=(-q -i "$V/id_lab" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR)
qmp() { { echo '{"execute":"qmp_capabilities"}'; cat; sleep 0.5; } | socat - UNIX-CONNECT:"$V/qmp-$I.sock"; }
hmp() { echo "{\"execute\":\"human-monitor-command\",\"arguments\":{\"command-line\":\"$1\"}}" | qmp >/dev/null; }
case "$1" in
start)
  init=${2:-$(cat "$V/init-$I" 2>/dev/null || echo dinit)}; echo "$init" > "$V/init-$I"
  [ -f "$V/run-$I.qcow2" ] || qemu-img create -q -f qcow2 -b "base-$init.qcow2" -F qcow2 "$V/run-$I.qcow2"
  if [ -w /dev/kvm ]; then accel=(-enable-kvm -cpu host); else accel=(-accel tcg,thread=multi -cpu max); echo "vmctl: no KVM, using slow emulation" >&2; fi
  : > "$V/audio-$I.wav"
  nice -n 19 ionice -c3 qemu-system-x86_64 -name "artix-toolbox-test-$I" "${accel[@]}" -smp "${LAB_CPUS:-4}" -m "${LAB_MEM:-3G}" \
    -kernel "$V/vmlinuz-$init" -initrd "$V/initramfs-$init.img" \
    -append "root=/dev/vda rw console=tty0 console=ttyS0 loglevel=4" \
    -drive file="$V/run-$I.qcow2",if=virtio,format=qcow2,cache=unsafe,throttling.bps-write=209715200 \
    -device virtio-vga -display none \
    -device intel-hda -device hda-output,audiodev=snd -audiodev wav,id=snd,path="$V/audio-$I.wav" \
    -device qemu-xhci,id=xhci \
    -device virtio-keyboard-pci -device virtio-tablet-pci \
    -nic user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:$PORT-:22,hostfwd=tcp:127.0.0.1:$RDP-:3389 \
    -serial file:"$V/serial-$I.log" -qmp unix:"$V/qmp-$I.sock",server,nowait \
    -pidfile "$V/qemu-$I.pid" -daemonize ;;
stop) [ -f "$V/qemu-$I.pid" ] && kill "$(cat "$V/qemu-$I.pid")" 2>/dev/null; rm -f "$V/qemu-$I.pid" ;;
wait) t=${2:-180}; until ssh "${SSHOPTS[@]}" -p "$PORT" root@127.0.0.1 true 2>/dev/null; do t=$((t-3)); [ "$t" -le 0 ] && { echo "vmctl: VM did not answer over SSH" >&2; exit 1; }; sleep 3; done ;;
ssh) shift; ssh "${SSHOPTS[@]}" -p "$PORT" root@127.0.0.1 "$@" ;;
push) scp "${SSHOPTS[@]}" -P "$PORT" -r "$2" "root@127.0.0.1:$3" ;;
reboot) ssh "${SSHOPTS[@]}" -p "$PORT" root@127.0.0.1 'sync; (sleep 1; reboot) >/dev/null 2>&1 &'; sleep 10; "$0" wait "${2:-240}" ;;
shot) mkdir -p "$V/shots"; echo "{\"execute\":\"screendump\",\"arguments\":{\"filename\":\"$V/shots/$2.png\",\"format\":\"png\"}}" | qmp >/dev/null; echo "$V/shots/$2.png" ;;
key) hmp "sendkey $2" ;;
type) for ((i=0;i<${#2};i++)); do c="${2:i:1}"; case "$c" in ' ') c=spc;; '-') c=minus;; '.') c=dot;; '/') c=slash;; [A-Z]) c="shift-${c,,}";; esac; hmp "sendkey $c"; done ;;
qmp) echo "$2" | qmp ;;
status) echo '{"execute":"query-status"}' | qmp | grep -o '"status": *"[a-z-]*"' | cut -d'"' -f4 ;;
rdpport) echo "$RDP" ;;
*) sed -n '2,6p' "$0"; exit 2 ;;
esac
