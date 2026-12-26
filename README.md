# Tunic

USB-free OS swapper. Boots an OS installer straight from your disk, with no flash drive
or BIOS changes. Needs a 64-bit UEFI/GPT machine.

| From | To | How |
| --- | --- | --- |
| Windows 10/11 | Fedora, Ubuntu, Mint | Open `tunic.exe`: dual boot, erase the disk, or custom |
| Linux | Linux | `sudo ./tunic stage distro.iso --create-on /dev/nvme0n1` |
| Linux | Windows | Same, with a Windows ISO (needs `rsync` and `wimlib-imagex`) |

From Linux, you need unallocated disk space for the ISO. Add `--dry-run` to preview without
changing anything, and run `tunic help` for the other commands.

**Back up first.** Tunic changes partitions and bootloaders and can destroy data. This
rewrite has not been through a real install yet, so try it in a VM or on a spare machine.

## Build

Install [Blood 0.0.23](https://github.com/anomalyco/blood/releases/tag/v0.0.23) and
Clang/LLD (on Windows, also the MSVC Build Tools and Windows SDK), then:

```
blood pkg fetch
blood build
```

On Windows, keep `files/` next to `tunic.exe`.

## Thanks

Tunic was created by [Michael Slattery](https://github.com/mikeslattery/tunic). This is a
rewrite of that project in [Blood](https://blood-lang.org/), and it would not exist without
the original. Thank you to Michael and everyone who contributed to it.

Copyright (c) 2020 Michael Slattery and contributors.
[GPL-3.0](LICENSE), with no warranty.
