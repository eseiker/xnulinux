<!-- SPDX-License-Identifier: GPL-2.0-only -->
# Setting the hosted system up on a Linux host

`tools/xnulinux` does it on an arm64 Linux with 4K or 16K pages and a CPU with pointer authentication: a Mac under Asahi
Linux, another machine, or a virtual machine. It is one command around scripts that can each be used alone.

    tools/xnulinux setup --from DIR    # DIR: what tools/asahi/mac/prepare.sh made in macOS (tools/asahi/README.md)
    xnulinux boot                      # movablecore=50% in the next boot, once; `boot always`: in every one
    sudo reboot
    xnulinux start                     # then `xnulinux view`, or `xnulinux vt`; `xnulinux stop`
    xnulinux status                    # what is there and what is missing

`setup` can be run again, after `git pull` too: what is there stays. The kernel kit is the latest release's for the
kernel's page size (`apple-kc-kit.tar.gz`, `apple-kc-kit-16k.tar.gz`); `--kit FILE` takes another.

This and the services of `docs/hosted-service.md` (`scripts/vm-install-fki-service.sh`, which gives the hosted system
memory Linux never has) are two ways to do the same: one machine takes one of them.

## What it knows

| | |
|---|---|
| packages (`distro.sh`) | `dnf` (Fedora, CentOS, RHEL), `apt` (Debian, Ubuntu), `pacman` (Arch), `zypper` (openSUSE). On another distribution `setup` names what is missing and goes on once it is there |
| the modules | DKMS (`tools/dkms/install.sh`), with the headers of the running kernel and, where they are a package of their own, of the ones after it. Where `/usr` is an image's: `tools/bootc/install.sh` |
| boot arguments (`tools/asahi/host/boot-once.sh`) | `movablecore=50%`, and on a Mac `xhci_hcd.quirks=0x80` (USB drives outlast a sleep). GRUB with grubby (Fedora, CentOS), GRUB with a generated menu (Debian, Ubuntu, Arch, openSUSE: `grub.sh`), systemd-boot and boot loaders compatible with it (`entries.sh`). With another one it says what to add by hand |
| Secure Boot | is said, not worked around: Linux loads modules built here only with DKMS's key enrolled |

What has run: `setup` in containers of CentOS Stream 10, Fedora 44, Debian 13 and openSUSE Tumbleweed, and on Ubuntu 24.04
with its own kernel and GRUB, up to the reboot (`.github/workflows/setup.yml`). Of Arch only the packages' names are checked.
No machine but a Mac has been started this way yet.

With a generated GRUB menu, `boot` writes one more entry into GRUB's `custom.cfg`, a copy of the booted one, and `boot always`
a line into `/etc/default/grub`. Where GRUB cannot write its own environment (`/boot` on btrfs or LVM) it would start the
entry for one boot again and again, so there the entry is to be picked in the menu.

## On a system whose /usr is an image's (bootc)

The same commands; what differs is where things go, as nothing can be installed there:

- `fki.ko` and `xnu.ko` are in `/var/lib/xnulinux/modules/<kernel>`, not DKMS's (`tools/bootc/install.sh`, which can be used
  alone). When an update of the image brings another kernel, a systemd unit (`xnulinux-modules.service`) builds them for it at
  its first boot, with the network; `xnulinux status` says when they are there. They are not to be built into the image:
  `xnu.ko` is not passed on.
- What compiles is a container of the same distribution (`distro.sh`), with this system's repositories for the kernel's
  headers: podman's, or docker's where there is no podman. `BUILD_IMAGE=` is another image than the one it takes. For a kernel
  the repositories no longer have: `KDIR=<unpacked kernel-16k-devel>/usr/src/kernels/$(uname -r)` before `setup` or
  `install.sh`.
- The image has to have podman or docker, python3 and the libraries the GPU bridge and `xnu-vt` load (`setup` names those that
  are missing), and for `xnulinux view` GTK 4 and its Python bindings. The command is in `~/.local/bin` where `/usr/local` is
  read-only.
- `xnulinux boot` adds the arguments to the entries where they are (`entries.sh`): `/boot`, `/sysroot/boot`, or an EFI system
  partition that nothing mounted. grubby writes them where the image has it, else `entries.sh` itself. `boot always` writes
  them into every entry, and an update of the image keeps them, since bootc copies the booted entry's options. `boot` makes
  one more entry for the next boot, by systemd-boot's one-shot entry (`bootctl`, and boot loaders compatible with it) or
  GRUB's `next_entry`, and a systemd unit removes it at that boot. bootupd's own `grub.cfg` does not read `next_entry`: there
  the entry is to be picked in GRUB's menu. While an update waits for the reboot, `boot` asks for that reboot first.
- A unified kernel image has its arguments inside: `xnulinux boot` says which they are, and they have to go into the image.

This has run in CI only (`.github/workflows/bootc.yml`: real containers and kernels, a stand-in for the host).
