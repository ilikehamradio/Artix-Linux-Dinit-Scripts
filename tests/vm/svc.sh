# Sourced by the provisioning scripts: enabling boot services on each Artix init.
#   svc_enable <init> <service>...   enable at boot, without starting anything now
#   svc_disable <init> <service>...
#   svc_commit <init> <container|live>   s6 only: compile and install the service set
svc_enable() {
  local init=$1 s; shift
  for s; do
    case "$init" in
      dinit)  mkdir -p /etc/dinit.d/boot.d; [ -e "/etc/dinit.d/$s" ] && ln -sf "../$s" "/etc/dinit.d/boot.d/$s" ;;
      openrc) [ -e "/etc/init.d/$s" ] && ln -sf "/etc/init.d/$s" "/etc/runlevels/default/$s" ;;
      runit)  [ -d "/etc/runit/sv/$s" ] && ln -sfn "/etc/runit/sv/$s" "/etc/runit/runsvdir/default/$s" ;;
      s6)     s6 set enable "$s" ;;
    esac || { echo "svc_enable: no $init service called $s" >&2; return 1; }
  done
}
svc_disable() {
  local init=$1 s; shift
  for s; do
    case "$init" in
      dinit)  rm -f "/etc/dinit.d/boot.d/$s" ;;
      openrc) rm -f "/etc/runlevels/default/$s" ;;
      runit)  rm -f "/etc/runit/runsvdir/default/$s" ;;
      s6)     s6 set disable "$s" || true ;;
    esac
  done
}
svc_commit() {
  [ "$1" = s6 ] || return 0
  s6 set commit
  if [ "$2" = container ]; then s6 live install --init; else s6 live install; fi
}
