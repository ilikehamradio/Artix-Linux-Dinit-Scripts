#!/usr/bin/env bats
# End to end, as a normal user with sudo, against the container's real Artix
# install: real pacman (from the Artix mirrors), real files. Only dinitctl is a
# recorder (no init system runs in a container).

TOOLBOX=/src/artix-toolbox.sh
CHEAP=ufw,numlock,starship,gaming_limits,serial_groups,steam_link,session_fixes,wget,rclone,backlight

setup_file() {
  export HOME=/home/tester
  sudo rm -f /tmp/dinitctl.log
}

@test "refuses to run as root" {
  run sudo "$TOOLBOX" --yes --only wget
  [ "$status" -eq 1 ]
  [[ $output == *"don't run this with sudo"* ]]
}

@test "dry run lists the desktop migration and changes nothing" {
  run "$TOOLBOX" --desktop gnome --dry-run
  [ "$status" -eq 0 ]
  [[ $output == *"Install GNOME (session leader from the gnome-artix repo)"* ]]
  [[ $output == *"Login screen: GDM"* ]]
  [[ $output == *"Remove KDE Plasma and COSMIC with all their apps"* ]]
  [[ $output == *"GNOME migration: "*" tasks done."* ]]
  ! pacman -Q gnome-shell
}

@test "mixing desktops is refused" {
  run "$TOOLBOX" --yes --only cosmic_greeter,plasma_sddm
  [ "$status" -eq 1 ]
  [[ $output == *"mixes desktops"* ]]
}

@test "applies the cheap general tasks for real" {
  run "$TOOLBOX" --yes --only "$CHEAP"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ $output == *"10 of 10 tasks done."* ]]
  # The container runs the host's kernel, so it counts as "kernel updated"
  # (reboot); on a real install it's a log out for the new groups
  [[ $output == *"Log out and back in, so your new groups (dialout, uucp) take effect."* \
     || $output == *"Reboot (the kernel was updated)"* ]]
  pacman -Q ufw ufw-dinit starship wget rclone kbd
  grep -q 'dinitctl enable ufw' /tmp/dinitctl.log
  grep -q 'dinitctl enable numlock' /tmp/dinitctl.log
  [ -x /usr/local/lib/numlock-on ] && [ -f /etc/dinit.d/numlock ]
  [ -x /usr/local/lib/backlight-state ] && [ -f /etc/dinit.d/backlight ]
  grep -qx 'tester hard nofile 524288' /etc/security/limits.conf
  id -nG tester | tr ' ' '\n' | grep -qx dialout
  id -nG tester | tr ' ' '\n' | grep -qx uucp
  grep -q 'starship init bash' ~/.bashrc
  [ -f ~/.config/starship.toml ]
  [ -L ~/Games/Steam/common ]
  ls ~/.local/state/artix-toolbox/*.log
}

@test "a second run changes nothing" {
  run "$TOOLBOX" --yes --only "$CHEAP"
  [ "$status" -eq 0 ]
  [[ $output != *"wrote "* ]]
  [[ $output != *"installing"* ]]
  [ "$(grep -cx 'tester hard nofile 524288' /etc/security/limits.conf)" -eq 1 ]
  [ "$(grep -c 'starship init bash' ~/.bashrc)" -eq 1 ]
}

@test "numlock-on runs cleanly without consoles" {
  run sudo /usr/local/lib/numlock-on
  [ "$status" -eq 0 ]
}

@test "the menus come up and Cancel leaves without changes" {
  command -v script >/dev/null || skip "no script(1)"
  # Drive whiptail through a pseudo-terminal: wait for the main menu, then
  # Tab, Tab (to <Cancel>) and Enter
  run bash -c "(sleep 3; printf '\\t'; sleep 0.5; printf '\\t'; sleep 0.5; printf '\\r'; sleep 3) | TERM=xterm timeout 30 script -qfec '$TOOLBOX' /dev/null"
  [[ $output == *"Main menu"* ]]
  [[ $output == *"Desktop migration"* && $output == *"General setup"* ]]
  [[ $output == *"Nothing changed."* ]]
}
