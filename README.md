# Artix Linux Toolbox

One program to set up an Artix Linux (dinit) install. It replaces the old
`ArtixCosmicDinitScripts.sh`, `ArtixPlasmaDinitScripts.sh` and
`ArtixGnomeDinitScripts.sh`.

```
./artix-toolbox.sh
```

Old-school terminal menus (whiptail, or dialog):

- **Desktop migration**: move to COSMIC, KDE Plasma or GNOME. Every tweak for
  that desktop is listed and ticked; untick what you don't want. Removing the
  old desktops waits until you've rebooted into the new one; run the toolbox
  again from there.
- **General setup**: one entry per piece of the old scripts (system update,
  UFW, basic VM support, Quickemu, VirtualBox, Num Lock at startup, printing,
  paru, Flatpak apps, Ollama, Starship, ...), all ticked by default.

Run it as your normal user; it asks for your sudo password when needed. Every
task is safe to run again. Each run is logged to `~/.local/state/artix-toolbox/`.

Without the menus:

```
./artix-toolbox.sh --list                              # every task id
./artix-toolbox.sh --desktop gnome --yes               # migrate + general, no questions
./artix-toolbox.sh --only quickemu,kvm,numlock --yes   # just these
./artix-toolbox.sh --desktop cosmic --skip ollama --dry-run
```

## Tests

`tests/run-tests.sh` builds a throwaway Artix container and runs shellcheck,
the bats unit tests (every task, with pacman/sudo/services faked) and the
integration tests (real pacman as a sudo user, menus driven through a
pseudo-terminal). Needs Docker.

Unofficial: not affiliated with the Artix Linux project.

## Background

Figured I'd best update this since I've been modifying it just about every week.

This is just master script I run with each fresh Artix/dinit install to get shit setup how I like it and also to install my favorite applications. As indicated prior, I am constantly improving the script for one reason or another. For example, the latest Artix Plasma Dinit ISO apparently didn't come with any sort of NTP and as a result, the captchas wouldn't work nor would the MFA via Bitwarden. Minor annoyance, but easily fixed. Also, recently Artix shifted to xlibre as default over xorg. There for a week or so, xlibre was broken and compeltely fucked SDDM so I added code to replace xlibre with xorg as a work around. And then a week later on a fresh ISO, it was fixed. This is how it goes and best I can do is react when I see something.

Anyway, use at your own risk. I'm just doing this mostly out of self interest but also I like to kinda pay it forward and help out others as I can. With the world we live in under the survalience state and distros bending the knee to politicans who are too retarded to tell their ass from a hole in the ground at best or bought & paid for at worst, I very much expect more interest into the software that fights against this. For example, systemd was shit from the start but when some moron added in the entry for age attestation and the morons that head systemd refused the pull requests to strip that fuckery out, that was it for me and I jumped on the anti-systemd train. As such, my distro choices became limited. Artix with dinit was a Godsend. Anyway, I made / update this script so people have some easy-ish means of tweaking their Artix / dinit systems to be as smooth out the gate as EndeavourOS is.

Again, use at your own risk. To that end, you may want to run the commands one at a time for safe measure.
