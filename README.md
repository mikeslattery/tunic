# Tunic

**USB-free OS swapper.** Boots an OS installer straight from your disk, with no flash drive
or BIOS changes.

| From | To | How |
| :-- | :-- | :-- |
| **Windows 10/11** | Fedora, Ubuntu, Mint | Open `tunic.exe`: dual boot, erase the disk, or custom |
| **Linux** | Linux | `tunic stage` with a Linux ISO |
| **Linux** | Windows | `tunic stage` with a Windows ISO (needs `rsync` and `wimlib-imagex`) |

Needs a 64-bit UEFI/GPT machine. From Linux, you also need unallocated disk space for the ISO.

> [!WARNING]
> **Back up first.** Tunic changes partitions and bootloaders and can destroy data. This
> rewrite has not been through a real install yet, so try it in a VM or on a spare machine.

## CLI

Add `--dry-run` to preview without changing anything.

**Linux**

```bash
sudo ./tunic list-space                                  # find free space
sudo ./tunic stage distro.iso --create-on /dev/nvme0n1   # boot this ISO next
sudo ./tunic cleanup                                     # remove what stage added
```

**Windows**, in an administrator PowerShell

```powershell
.\tunic.exe install --iso fedora.iso --mode dual --dry-run | Out-Host
.\tunic.exe uninstall --dry-run | Out-Host
```

`tunic help` lists every command.

## Build

1. Install [Blood 0.0.23](https://github.com/anomalyco/blood/releases/tag/v0.0.23) and Clang/LLD.
   On Windows, also the MSVC Build Tools and Windows SDK.
2. Then:

   ```bash
   blood pkg fetch
   blood build
   ```

On Windows, keep `files/` next to `tunic.exe`.

## Thanks

Tunic was created by [Michael Slattery](https://github.com/mikeslattery/tunic). This is a
rewrite of that project with expanded capabilities, and it would not exist without the original.

---

Copyright (c) 2020 Michael Slattery and contributors. [GPL-3.0](LICENSE), with no warranty.
