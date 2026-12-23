<!-- SPDX-License-Identifier: GPL-2.0-only -->
# QEMU checks of the hosted kernel, at EL1 and at EL2

No Apple hardware and no Apple binaries: `qemu-system-aarch64 -M virt` with `-cpu max` (PAC), Linux at EL1
(`virtualization=off`) or at EL2 with VHE (`virtualization=on`), and the collection without Apple's kexts
(`kc-free.bin`, `scripts/free-kc/build.sh`, with `XNU_PAGE=4096` or `16384`). `.github/workflows/qemu-smoke.yml` runs
them for a pull request that changes what they check.

| Script | What |
|---|---|
| `build-kernel.sh SRC OUT 4k-48\|16k-48\|16k-47` | a minimal guest kernel fki.ko and xnu.ko load on |
| `run-iface.sh KDIR WORK` | `fki-ko/test/iface` (enter, cpus, mem, window, fault, undef, and guard: a foreign kernel that hangs or crashes in eight ways, after each of which Linux has its CPUs back) at EL1 and EL2, and Linux suspended to idle with its foreign kernel running (`suspend`: gone through, or refused where it cannot be stopped); then `mem` and `lend` on an fki.ko with a reservation (`reserve_mb` of a `cma=` area): lent to Linux, taken back, taken in part where a page in it cannot be moved, unloaded |
| `run-xnu.sh KDIR KC 4k\|16k WORK [CPUS [cma\|suspend\|crash]]` | XNU from an HFS+ disk, running `launchd.c` at EL0, at EL1 and EL2, in a carve-out or (`cma`) in a reservation that is Linux's before and after, the balloon lending and taking back in between, or (`suspend`) with Linux suspended to idle twice and XNU's clocks compared after it, or (`crash`) going wrong in each way `xnu.ko`'s `crash=` has, Linux going on and starting it again each time; refused when KC's granule is not the guest kernel's |

`kc-free.bin` must come from the same tree as `xnu-ko/` (`LINUX64_ABI_VERSION`): a release's collection is refused by
a newer `xnu.ko`.

On a host that is not arm64, cross-build: `ARCH=arm64 LLVM=1 CC="clang --target=aarch64-linux-gnu -fuse-ld=lld"`.
