# Artix Linux Toolbox

One program to set up an Artix Linux install, on any of its init systems
(dinit, OpenRC, runit, s6): move between the COSMIC,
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
  printing, paru, Flatpak apps, Ollama, Starship, the AMD Ryzen AI NPU driver
  stack on machines that have one, ...), all ticked by default.
  That includes the Haul app store (pacman, AUR, Flatpak, AppImage), which is
  offered whichever desktop you pick.
- **GNOME extensions**: when GNOME is the desktop, pick which of the popular
  extensions get installed.

What each desktop gets, roughly:

- **COSMIC**: greetd + cosmic-greeter login screen, keyring unlock at login,
  SnapPea screenshots, the Network+ applet, launcher and dock fixes.
- **KDE Plasma**: SDDM, the everyday KDE apps (no Discover), Gmail and Google
  Calendar notifications (Akonadi, KMail, Merkuro), a shared session bus so
  sound works, a KWallet that opens with your login instead of prompting, and
  Dolphin, KWin, Print key and lock screen fixes.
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

Saved passwords: GNOME and COSMIC keep them in gnome-keyring, Plasma in
KWallet. A move to or from Plasma can copy them across (`--with
plasma_secrets`, `gnome_secrets` or `cosmic_secrets`, or tick the task in
the menu; off by default). The old store is never changed; browsers keep
their own key in a way that does not carry over (Brave, Chrome, Chromium),
so they ask you to sign in to sites once more.

`--help` has the full list of options.

## Init systems

It works on all four inits Artix ships, and finds out which one is running by
itself (`ARTIX_INIT=openrc` and so on overrides that, for a chroot):

| | Service packages | Starts at boot through | Notes |
|---|---|---|---|
| dinit | `*-dinit` | a link in `/etc/dinit.d/boot.d` | Sound and Ollama run as user services |
| OpenRC | `*-openrc` | the `default` runlevel | |
| runit | `*-runit` | a link in `/etc/runit/runsvdir/default` | Login screen switches are made at the next boot (below) |
| s6 | `*-s6` | `s6 set enable` | Artix has no greetd service for s6; the toolbox adds one |

Services Artix has no package for (Num Lock, screen brightness, cups-browsed,
COSMIC's login helper) are written in the running init's own format.

Switching login screens never touches the one you are logged in through; the
new one takes over at the next boot. How that is done differs:

- dinit, OpenRC: the boot link / runlevel entry changes, nothing is started or
  stopped.
- runit starts and stops a service the moment its link changes, so the change
  is noted in `/etc/runit/toolbox-pending` and made by
  `/etc/local.d/toolbox-services.start` at boot, before services start.
- s6 stops a running service when its package is removed, so the old login
  screen's service package stays until the old desktop is removed.

On OpenRC, runit and s6 nothing runs per-user services, so PipeWire is started
by an autostart entry inside the desktop session (`/etc/xdg/autostart/session-audio.desktop`),
unless you already start it yourself, and Ollama starts the same way.

## Other script

Standalone, not part of the toolbox:

- `aur-atomic-arch-audit.sh`: audits a machine for the June 2026 "Atomic Arch"
  AUR supply-chain attack.

## Tests

`tests/run-tests.sh` builds a throwaway Artix container and runs shellcheck,
the bats unit tests (every task, with pacman/sudo/services faked) and the
integration tests (real pacman as a sudo user, menus driven through a
pseudo-terminal). Needs Docker.

`tests/vm/run.sh <dinit|openrc|runit|s6> all` runs the toolbox for real in a
VM booted on that init: the service tasks, then Plasma, COSMIC, GNOME and back
to Plasma, logging in through each login screen. Needs Docker, QEMU and KVM;
nothing on the host is changed.

`tests/vm/secrets.sh <init>` checks the saved-password copy both ways, and
`tests/vm/greetd-gnome.sh <init>` GNOME with the greetd + regreet login screen.

### What has been tested

The toolbox has been run for real, in fresh Artix VMs, on all four inits:
dinit, OpenRC, runit and s6. On each one:

- First install of each desktop (Plasma, COSMIC, GNOME) on a machine with none.
- Every switch between the three desktops, in both directions (all six). After
  each switch, nothing of the old desktop is left: no packages, enabled
  services, system accounts, files under `/etc` and `/var/lib`, extra pacman
  repo or settings that change the new desktop.
- The first login on a login screen that has never been used, arriving from
  each of the other desktops, lands in the new desktop.
- GNOME gets its login and session packages from the
  [gnome-artix](https://github.com/ilikehamradio/gnome-artix-packages) repo,
  at the versions that repo carries, and removes them cleanly when you switch away.
- Saved passwords copy both ways between gnome-keyring and KWallet, and the
  original store is never touched.
- The optional tasks work and survive a reboot: KVM and libvirt (`/dev/kvm`
  usable), printing (CUPS, Avahi, cups-browsed), Syncthing, Ollama, SnapPea and
  the cosmic-greeter rebuild.

Also tested: GNOME with the greetd + regreet login screen in place of GDM
(runit), and installs recovering by themselves from a corrupted download or an
out-of-date package list (dinit). The unit tests (276) and shellcheck pass.

Not covered: real hardware (GPU drivers, Wi-Fi, Bluetooth, laptop lid,
multiple monitors). After a password copy to or from KWallet, Brave, Chrome
and Chromium ask you to sign in once more.

Unofficial: not affiliated with the Artix Linux project.

## Background

This started off as a list of running tweaks I made to my Artix install to try to make it a little more out-of-the-box friendly like EndeavourOS (shout out to those wonderful folks at that project).

I switched entirely due to systemd. Once the politicians started pushing age attestation / verification and systemd decided to just... roll over and take it (big dust up over adding a variable or two and others trying to get them removed), that was it for me. Kinda opened my eyes to how bloated it is and suddenly I understood the hatred for systemd.

Anyway, this is just my way of trying to pay it forward. 

Again, use at your own risk. To that end, you may want to look at `--dry-run` first, or run one task at a time with `--only`, for safe measure.
