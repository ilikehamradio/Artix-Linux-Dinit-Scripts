# Artix Linux Toolbox

One program to set up an Artix Linux (dinit) install: move between the COSMIC,
KDE Plasma and GNOME desktops, and pick from a pile of general tweaks, fixes
and apps. It replaces the old `ArtixCosmicDinitScripts.sh`,
`ArtixPlasmaDinitScripts.sh` and `ArtixGnomeDinitScripts.sh`.

```
./artix-toolbox.sh
```

Old-school terminal menus (whiptail, or dialog):

- **Desktop migration**: move to COSMIC, KDE Plasma or GNOME. Every tweak for
  that desktop is listed and ticked; untick what you don't want. The move
  removes the other desktops entirely (packages, login screen, config, caches),
  but not while you're still logged into one of them: that part is queued, and
  the first time you log into the new desktop a terminal opens on its own and
  finishes the job.
- **General setup**: one entry per piece of the old scripts (system update,
  UFW, time sync, basic VM support, Quickemu, VirtualBox, Num Lock at startup,
  printing, paru, Flatpak apps, Ollama, Starship, ...), all ticked by default.
  That includes the Haul app store (pacman, AUR, Flatpak, AppImage), which is
  offered whichever desktop you pick.
- **GNOME extensions**: when GNOME is the desktop, pick which of the popular
  extensions get installed.

What each desktop gets, roughly:

- **COSMIC**: greetd + cosmic-greeter login screen, keyring unlock at login,
  SnapPea screenshots, the Network+ applet, launcher and dock fixes.
- **KDE Plasma**: SDDM, the everyday KDE apps (no Discover), Gmail and Google
  Calendar notifications (Akonadi, KMail, Merkuro), a shared session bus so
  sound works, and Dolphin, KWin, Print key and lock screen fixes.
- **GNOME**: Artix dropped GNOME support at 49, so the session leader and the
  GDM glue come from the
  [gnome-artix](https://github.com/ilikehamradio/gnome-artix-packages) repo,
  which the toolbox adds to pacman. GDM is the login screen (greetd + regreet
  stays as a fallback task), plus settings panel fixes and extensions.

Run it as your normal user, not root or with sudo; it asks for your sudo
password when needed. Every task is safe to run again: what's already done is
left alone. Each run is logged to `~/.local/state/artix-toolbox/`. It refuses
to run on anything that isn't Artix unless you pass `--force`.

Without the menus:

```
./artix-toolbox.sh --list                              # every task id
./artix-toolbox.sh --desktop gnome --yes               # migrate + general, no questions
./artix-toolbox.sh --desktop plasma --no-general --yes # just the desktop's tasks
./artix-toolbox.sh --only quickemu,kvm,numlock --yes   # just these
./artix-toolbox.sh --desktop cosmic --skip ollama --dry-run
./artix-toolbox.sh --desktop gnome --extensions appindicator,caffeine,vitals --yes
```

`--help` has the full list of options.

## Other scripts

Standalone, not part of the toolbox:

- `aur-atomic-arch-audit.sh`: audits a machine for the June 2026 "Atomic Arch"
  AUR supply-chain attack.
- `fixkdewalletannoyance.sh`: stops KWallet's focus-stealing password prompts
  on Plasma.
- `fix-cursor-classic-ide.sh`: makes Cursor open as the classic IDE with a
  clean empty session.
- `setup-npu-artix.sh`: enables the AMD NPU (Hawk Point) on Artix + dinit.

## Tests

`tests/run-tests.sh` builds a throwaway Artix container and runs shellcheck,
the bats unit tests (every task, with pacman/sudo/services faked) and the
integration tests (real pacman as a sudo user, menus driven through a
pseudo-terminal). Needs Docker.

Unofficial: not affiliated with the Artix Linux project.

## Background

This started off as a list of running tweaks I made to my Artix install to try to make it a little more out-of-the-box friendly like EndeavourOS (shout out to those wonderful folks at that project).

I switched entirely due to systemd. Once the politicians started pushing age attestation / verification and systemd decided to just... roll over and take it (big dust up over adding a variable or two and others trying to get them removed), that was it for me. Kinda opened my eyes to how bloated it is and suddenly I understood the hatred for systemd.

Anyway, this is just my way of trying to pay it forward. 

Again, use at your own risk. To that end, you may want to look at `--dry-run` first, or run one task at a time with `--only`, for safe measure.
