#!/usr/bin/env bash
# Saved passwords carried between gnome-keyring and KWallet, both directions.
#   secrets.sh <init>
# New VM -> GNOME (store an item) -> Plasma with plasma_secrets (item is in
# KWallet; store a second) -> GNOME with gnome_secrets (both are in
# gnome-keyring). The copy made for the move must be gone each time.
cd "$(dirname "$0")" || exit 1
init=${1:?init}
r() { ./run.sh "$init" "$@"; }
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; }
# in the logged-in desktop session of the test user
sess() { r ssh "INSESS_PROC=$1 insess $2"; }
store() { sess "$1" "sh -c 'printf %s $3 | secret-tool store --label=toolbox-$2 app artix-toolbox-test name $2'"; }
look() { sess "$1" "secret-tool lookup app artix-toolbox-test name $2" 2>/dev/null; }
owner() { sess "$1" "sh -c 'ps -o comm= -p \$(dbus-send --session --dest=org.freedesktop.DBus --print-reply=literal /org/freedesktop/DBus org.freedesktop.DBus.GetConnectionUnixProcessID string:org.freedesktop.secrets | tr -s \" \" | cut -d\" \" -f3)'" 2>/dev/null; }
expect() { # desktop-process item value description
  local got; got=$(look "$1" "$2")
  if [ "$got" = "$3" ]; then pass "$4"; else fail "$4 (got '${got:-nothing}')"; fi
}
gone() { if r ssh 'ls /home/tester/.local/state/artix-toolbox/secrets-transfer.json*' >/dev/null 2>&1; then fail "$1: the copy made for the move is gone"; else pass "$1: the copy made for the move is gone"; fi; }

. ./vmgate.sh; vm_gate
r fresh || exit 1
r switch gnome
echo "STEP secrets: store one in gnome-keyring"
store gnome-shell one first-secret
expect gnome-shell one first-secret "gnome: an item stored in gnome-keyring reads back"
echo "INFO  store in GNOME: $(owner gnome-shell)"

TB_EXTRA="--with plasma_secrets" r switch plasma
echo "STEP secrets: read it in Plasma"
echo "INFO  store in Plasma: $(owner plasmashell)"
case $(owner plasmashell) in ksecretd*|kwalletd*) pass "plasma: KWallet is the password store" ;; *) fail "plasma: KWallet is the password store" ;; esac
expect plasmashell one first-secret "plasma: the item from gnome-keyring is in KWallet"
gone plasma
if r ssh 'ls /home/tester/.local/share/keyrings/*.keyring' >/dev/null 2>&1; then pass "plasma: gnome-keyring's own files are untouched"; else fail "plasma: gnome-keyring's own files are untouched"; fi
r ssh 'pacman -Q python-secretstorage' >/dev/null 2>&1 && fail "plasma: the helper library was removed again" || pass "plasma: the helper library was removed again"
store plasmashell two second-secret
expect plasmashell two second-secret "plasma: an item stored in KWallet reads back"

TB_EXTRA="--with gnome_secrets" r switch gnome
echo "STEP secrets: read both in GNOME"
echo "INFO  store in GNOME: $(owner gnome-shell)"
case $(owner gnome-shell) in gnome-keyring*) pass "gnome: gnome-keyring is the password store" ;; *) fail "gnome: gnome-keyring is the password store" ;; esac
expect gnome-shell two second-secret "gnome: the item from KWallet is in gnome-keyring"
expect gnome-shell one first-secret "gnome: the first item is still there"
gone gnome
if r ssh 'ls /home/tester/.local/share/kwalletd/*' >/dev/null 2>&1; then pass "gnome: KWallet's own files are untouched"; else fail "gnome: KWallet's own files are untouched"; fi
r stop
echo "STEP finished"
