# Sourced before a VM is started: wait for a free slot. The cap in .vm/cap is
# written by the coordinating session from live host load; at least 8 GB must
# stay free. One start at a time: the lock stays held 45 s after a slot is
# taken, so the next check sees the new VM.
vm_gate() {
  local v mem n cap
  v=$(dirname "${BASH_SOURCE[0]}")/.vm
  exec 8>>"$v/gate.lock"; flock 8
  while :; do
    mem=$(awk '/MemAvailable/ {print int($2/1048576)}' /proc/meminfo)
    n=$(pgrep -fc '[q]emu-system.*artix-toolbox-test')
    cap=$(cat "$v/cap" 2>/dev/null || echo 1)
    [ "$mem" -ge 8 ] && [ "$n" -lt "$cap" ] && break
    sleep 15
  done
  sleep 45 &
  exec 8>&-
}
