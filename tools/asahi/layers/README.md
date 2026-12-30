<!-- SPDX-License-Identifier: GPL-2.0-only -->
# macOS as layers, on an HFS+ disk (a trial)

macOS's files as OCI layers instead of a whole disk image: `layers.py` packs them on a Mac and puts them onto an HFS+
volume, new or as an update that keeps the user's files. HFS+, because an APFS system volume cannot be put together from
files outside Apple's installer, and because XNU mounts an HFS+ root as it is (`xnu-patches/0003`).

**Nothing here has started a real macOS yet.** What is open is whether macOS 27.3 reaches an automatically logged-in
desktop from an HFS+ root, and whether macOS accepts the files that an update keeps.

The layers hold Apple's files. They stay on your own machines: not in a public registry, a release or a CI artifact.

## The trial

In macOS, `prepare.sh` first (`tools/asahi/README.md`); its disk is only read. About 80 GB free are wanted.

    L=~/xnulinux-mac/layers
    bash tools/asahi/layers/export.sh ~/xnulinux-mac/disk $L/tar
    sudo bash tools/asahi/layers/disk.sh new $L/one $L/tar
    COPYFILE_DISABLE=1 tar -C $L/one -cSf /Volumes/DRIVE/one.tar .     # leaves the disk's empty part out

In Linux, in a directory of its own, beside the one that is in use (whose kernel collection must be for the same macOS):

    mkdir ~/xnuvm-layers && cp -a ~/xnuvm/host ~/xnuvm-layers/ && tar -C ~/xnuvm-layers -xSf /run/media/$USER/DRIVE/one.tar
    cp ~/xnuvm-layers/trustcache.bin ~/xnuvm-layers/host/fw/xnu/trustcache-mac.bin
    XNUVM=~/xnuvm-layers tools/xnulinux start

Then the update: make a file in the home and in `/Applications`, change `/etc/hosts`, shut macOS down from the Apple menu, and

    sudo bash tools/asahi/layers/disk.sh update $L/one $L/two $L/tar $L/tar/change/40-change.tar

makes a second disk with the small layer on top: Chess is gone, `/Applications/layer-2.txt` is there, and what you made
is as it was. `update` with `$L/tar` alone goes back. It runs on Linux too where the kernel has hfsplus and `fsck.hfsplus` is there.
RHEL's kernels have no hfsplus: there, carry `one` back to the Mac for it.

## What an update keeps

HFS+ has no firmlinks and no second volume that would hold the user's side, so `layers.py` goes by path, from the list
of what it put there the last time (kept on the volume) and Apple's own list of what is the user's side
(`/usr/share/firmlinks`):

| | an update |
|---|---|
| the system: `/System`, `/usr`, `/bin`, `/sbin` | makes it what the layers say; files that no layer brought stay |
| `/Applications`, `/Library`, `/private/etc`, `/opt`, `/usr/local`, ... | follows the layers for files nobody changed; what was changed, removed or added here stays, and is named |
| `/Users`, `/private/var`, `/Library/Keychains`, `/Library/Preferences` | leaves it alone, and adds only what never was there |

It works on a copy (a clone on APFS, a reflink on btrfs and XFS), so the old disk is the way back. A disk that was not shut
down cleanly is refused: Linux does not replay HFS+'s journal, and XNU would replay it over what Linux wrote.

Extended attributes, ACLs and BSD flags are not kept.
