#!/usr/bin/env bash
# Tunic Swap - Linux-to-Linux Distro Swapper (Generic UEFI ISO Staging)
# Stages a Linux ISO onto a temporary FAT32 partition (TUNIC_BOOT),
# detects its UEFI bootloader, creates an efibootmgr entry, and sets
# BootNext so the next reboot launches the new distro's installer
# without requiring a USB flash drive or BIOS changes.
#
# Copyright (c) 2026 Tunic contributors. Licensed under GPLv3 with NO warranty.
# See https://www.gnu.org/licenses/gpl-3.0.html#section15

set -euo pipefail

readonly VERSION="0.1.0"
readonly DEFAULT_PART_LABEL="TUNIC_BOOT"
readonly DEFAULT_BOOT_PREFIX="Tunic Swap"
readonly MARKER_FILE=".tunic-swap"
readonly OVERHEAD_MIB=512
readonly MIN_PART_MIB=1024
readonly FAT32_MAX_FILE_BYTES=4294967295
readonly WIM_SPLIT_MIB=3800

# Globals for cleanup trap and WIM splitting
ISO_MNT=""
BOOT_MNT=""
SPLIT_WIM_REL=""

cleanup_mounts() {
    local exit_code=$?
    set +e
    if [[ -n "$BOOT_MNT" ]] && mountpoint -q "$BOOT_MNT"; then
        umount "$BOOT_MNT" 2>/dev/null || true
    fi
    if [[ -n "$ISO_MNT" ]] && mountpoint -q "$ISO_MNT"; then
        umount "$ISO_MNT" 2>/dev/null || true
    fi
    [[ -n "$BOOT_MNT" && -d "$BOOT_MNT" ]] && rmdir "$BOOT_MNT" 2>/dev/null || true
    [[ -n "$ISO_MNT" && -d "$ISO_MNT" ]] && rmdir "$ISO_MNT" 2>/dev/null || true
    exit "$exit_code"
}
trap cleanup_mounts EXIT INT TERM

# --- Output helpers ---
info()  { printf '[INFO] %s\n' "$*"; }
warn()  { printf '[WARN] %s\n' "$*" >&2; }
err()   { printf '[ERROR] %s\n' "$*" >&2; }
die()   { err "$*"; exit 1; }

confirm() {
    local prompt="$1"
    local assume_yes="${2:-0}"
    if [[ "$assume_yes" -eq 1 ]]; then
        return 0
    fi
    local reply=""
    read -r -p "$prompt [y/N]: " reply
    [[ "$reply" =~ ^[Yy]([Ee][Ss])?$ ]]
}

usage() {
    cat <<EOF
Tunic Swap v${VERSION} - Boot another Linux ISO without a USB drive (UEFI/GPT)

Usage:
  sudo ./tunic-swap.sh stage <path/to/distro.iso> [options]
  sudo ./tunic-swap.sh <path/to/distro.iso> [options]   (shorthand for stage)
  sudo ./tunic-swap.sh status
  sudo ./tunic-swap.sh list-space
  sudo ./tunic-swap.sh cleanup [options]

Commands:
  stage <iso>     Extract an ISO to a FAT32 TUNIC_BOOT partition and set BootNext
  status          Show existing TUNIC_BOOT partition and Tunic Swap UEFI entries
  list-space      List GPT disks and unallocated free space gaps
  cleanup         Remove Tunic Swap UEFI entries (and optionally delete TUNIC_BOOT)

Options for 'stage':
  --partition <dev>   Use an existing partition (will be formatted as FAT32)
  --create-on <disk>  Create a new FAT32 partition in free space on <disk>
  --size <MiB>        Partition size when using --create-on (default: ISO + ${OVERHEAD_MIB} MiB)
  --label <name>      UEFI boot entry label (default: "${DEFAULT_BOOT_PREFIX} (<iso>)")
  --efi <path>        Override EFI loader path inside the ISO (e.g. /EFI/BOOT/BOOTX64.EFI)
  --no-bootnext       Create boot entry without setting one-time BootNext
  --no-reboot         Do not prompt to reboot after staging
  --dry-run           Show planned actions without modifying disks or NVRAM
  -y, --yes           Skip confirmation prompts

Options for 'cleanup':
  --keep-partition    Only remove UEFI boot entries; keep the TUNIC_BOOT partition
  -y, --yes           Skip confirmation prompts

General:
  -h, --help          Show this help message
  -v, --version       Show version

Notes:
  * Requires UEFI boot mode and a GPT disk.
  * Supports Windows 10/11 ISOs too: if sources/install.wim exceeds FAT32's
    4 GiB limit, it is automatically split into install.swm chunks using
    wimlib-imagex.
  * Does not shrink live mounted partitions. Free up unallocated space first
    (e.g. from a live USB or unused partition) or pass --partition <dev>.
  * Because BootNext is used, if you cancel the installer your current distro
    remains the default boot target.
EOF
}

require_cmd() {
    local cmd="$1"
    command -v "$cmd" >/dev/null 2>&1 || die "Required command not found: $cmd"
}

require_root() {
    if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
        die "This command must be run as root (use sudo)."
    fi
}

require_uefi() {
    if [[ ! -d /sys/firmware/efi ]]; then
        die "System is not booted in UEFI mode (/sys/firmware/efi not found)."
    fi
}

# Check if a partition is currently mounted at a critical system path
is_protected_mount() {
    local dev="$1"
    local mounts
    mounts="$(lsblk -no MOUNTPOINTS "$dev" 2>/dev/null || true)"
    if [[ -z "$mounts" ]]; then
        return 1
    fi
    while IFS= read -r mp; do
        case "$mp" in
            /|/boot|/boot/efi|/efi|/home|/usr|/var|/etc)
                return 0
                ;;
        esac
    done <<< "$mounts"
    return 1
}

# Return "parent_disk_path part_number", e.g. "/dev/nvme0n1 5"
get_disk_and_partnum() {
    local part="$1"
    local pkname partnum
    pkname="$(lsblk -no PKNAME "$part" | head -n1 | tr -d '[:space:]')"
    partnum="$(lsblk -no PARTNUM "$part" | head -n1 | tr -d '[:space:]')"
    [[ -n "$pkname" && -n "$partnum" ]] || die "Could not determine parent disk/partition number for $part"
    printf '/dev/%s %s\n' "$pkname" "$partnum"
}

# List existing Tunic Swap boot entry numbers (4 hex digits)
find_tunic_boot_entries() {
    efibootmgr 2>/dev/null | grep -E "^Boot[0-9A-Fa-f]{4}\*?[[:space:]]+${DEFAULT_BOOT_PREFIX}" | sed -E 's/^Boot([0-9A-Fa-f]{4}).*/\1/' || true
}

remove_tunic_boot_entries() {
    local dry_run="${1:-0}"
    local entries
    entries="$(find_tunic_boot_entries)"
    if [[ -z "$entries" ]]; then
        info "No existing '${DEFAULT_BOOT_PREFIX}' UEFI boot entries found."
        return 0
    fi
    while IFS= read -r num; do
        [[ -z "$num" ]] && continue
        if [[ "$dry_run" -eq 1 ]]; then
            info "[dry-run] Would delete UEFI entry Boot${num}: efibootmgr -b $num -B"
        else
            info "Removing old UEFI entry Boot${num}..."
            efibootmgr -b "$num" -B >/dev/null
        fi
    done <<< "$entries"
}

# Parse parted machine output for largest free gap on a GPT disk
# Outputs: "start_mib end_mib size_mib" or returns 1 if none fits
find_free_gap() {
    local disk="$1"
    local min_mib="$2"
    local output best_size=0 best_start="" best_end=""

    output="$(parted -s -m "$disk" unit MiB print free 2>/dev/null || true)"
    if ! printf '%s\n' "$output" | grep -q ':gpt:'; then
        warn "$disk does not appear to use a GPT partition table."
        return 1
    fi

    while IFS=: read -r num start end size rest; do
        [[ "$num" == "1" || "$num" =~ ^[0-9]+$ ]] || continue
        [[ "$rest" == "free;" || "$start" == *"free"* ]] || continue
        local s_val e_val sz_val
        s_val="${start%MiB}"
        e_val="${end%MiB}"
        sz_val="${size%MiB}"
        # Strip decimals for integer comparison
        local sz_int="${sz_val%%.*}"
        [[ "$sz_int" =~ ^[0-9]+$ ]] || continue
        if (( sz_int >= min_mib && sz_int > best_size )); then
            best_size="$sz_int"
            best_start="${s_val%%.*}"
            best_end="${e_val%%.*}"
        fi
    done <<< "$output"

    if (( best_size == 0 )); then
        return 1
    fi
    # Align start up to next 1 MiB boundary just in case
    local aligned_start=$(( best_start + 1 ))
    printf '%s %s %s\n' "$aligned_start" "$best_end" "$best_size"
}

cmd_list_space() {
    require_cmd parted
    require_cmd lsblk
    info "Scanning GPT disks for unallocated free space..."
    local found=0
    while IFS= read -r disk_name; do
        [[ -z "$disk_name" ]] && continue
        local disk="/dev/$disk_name"
        local ptype
        ptype="$(lsblk -no PTTYPE "$disk" 2>/dev/null | head -n1 || true)"
        [[ "$ptype" == "gpt" ]] || continue
        found=1
        printf '\nDisk: %s (%s)\n' "$disk" "$(lsblk -dno SIZE "$disk" 2>/dev/null || echo '?')"
        parted -s "$disk" unit MiB print free | awk '
            /Free Space/ { print "  FREE: " $0 }
            /^[[:space:]]*[0-9]+/ { print "  PART: " $0 }
        '
    done < <(lsblk -dno NAME,TYPE | awk '$2=="disk"{print $1}')

    if [[ "$found" -eq 0 ]]; then
        warn "No GPT disks found."
    fi
}

cmd_status() {
    require_cmd lsblk
    require_cmd blkid
    require_cmd efibootmgr

    printf '=== TUNIC_BOOT Partition ===\n'
    local part
    part="$(blkid -L "$DEFAULT_PART_LABEL" 2>/dev/null || true)"
    if [[ -n "$part" ]]; then
        lsblk -o NAME,PATH,SIZE,FSTYPE,LABEL,UUID,MOUNTPOINTS "$part"
    else
        printf 'None found.\n'
    fi

    printf '\n=== Tunic Swap UEFI Boot Entries ===\n'
    local entries
    entries="$(efibootmgr 2>/dev/null | grep -E "^Boot[0-9A-Fa-f]{4}\*?[[:space:]]+${DEFAULT_BOOT_PREFIX}" || true)"
    if [[ -n "$entries" ]]; then
        printf '%s\n' "$entries"
    else
        printf 'None found.\n'
    fi

    printf '\n=== BootNext / BootCurrent ===\n'
    efibootmgr 2>/dev/null | grep -E '^(BootCurrent|BootNext|BootOrder):' || true
}

cmd_cleanup() {
    local keep_part=0
    local assume_yes=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --keep-partition) keep_part=1; shift ;;
            -y|--yes) assume_yes=1; shift ;;
            -h|--help) usage; exit 0 ;;
            *) die "Unknown option for cleanup: $1" ;;
        esac
    done

    require_root
    require_uefi
    require_cmd efibootmgr
    require_cmd blkid
    require_cmd lsblk

    remove_tunic_boot_entries 0

    if [[ "$keep_part" -eq 1 ]]; then
        info "Keeping ${DEFAULT_PART_LABEL} partition (--keep-partition)."
        return 0
    fi

    local part
    part="$(blkid -L "$DEFAULT_PART_LABEL" 2>/dev/null || true)"
    if [[ -z "$part" ]]; then
        info "No ${DEFAULT_PART_LABEL} partition found."
        return 0
    fi

    if is_protected_mount "$part"; then
        die "$part is mounted on a critical system path; refusing to delete."
    fi

    # Verify marker file before deleting partition
    local mnt
    mnt="$(mktemp -d /tmp/tunic-swap-check.XXXXXX)"
    BOOT_MNT="$mnt"
    local has_marker=0
    if mountpoint -q "$part" 2>/dev/null; then
        local cur_mp
        cur_mp="$(lsblk -no MOUNTPOINTS "$part" | head -n1)"
        [[ -f "$cur_mp/$MARKER_FILE" ]] && has_marker=1
    else
        if mount -o ro "$part" "$mnt" 2>/dev/null; then
            [[ -f "$mnt/$MARKER_FILE" ]] && has_marker=1
            umount "$mnt"
        fi
    fi
    rmdir "$mnt" 2>/dev/null || true
    BOOT_MNT=""

    if [[ "$has_marker" -eq 0 ]]; then
        warn "$part has label ${DEFAULT_PART_LABEL} but is missing $MARKER_FILE marker."
        warn "Refusing to delete automatically for safety. Delete it manually if you are sure."
        return 0
    fi

    read -r disk partnum <<< "$(get_disk_and_partnum "$part")"
    if ! confirm "Delete partition $part (disk $disk, partition #$partnum)?" "$assume_yes"; then
        info "Skipped deleting $part."
        return 0
    fi

    require_cmd parted
    if lsblk -no MOUNTPOINTS "$part" | grep -q .; then
        info "Unmounting $part..."
        umount "$part"
    fi
    info "Deleting partition $partnum on $disk..."
    parted -s "$disk" rm "$partnum"
    partprobe "$disk" 2>/dev/null || true
    info "Cleanup complete. You can now reclaim the unallocated space if desired."
}

# Detect a UEFI x86_64 bootloader path relative to mount root
detect_efi_loader() {
    local root="$1"
    local override="${2:-}"

    if [[ -n "$override" ]]; then
        local norm="/${override#/}"
        if [[ -f "$root$norm" ]]; then
            printf '%s\n' "$norm"
            return 0
        fi
        die "Specified --efi path not found on staged ISO: $norm"
    fi

    local candidates=(
        "/EFI/BOOT/BOOTX64.EFI"
        "/EFI/BOOT/shimx64.efi"
        "/EFI/BOOT/grubx64.efi"
        "/EFI/fedora/shimx64.efi"
        "/EFI/ubuntu/shimx64.efi"
        "/EFI/debian/shimx64.efi"
        "/EFI/arch/grubx64.efi"
    )

    local rel found
    for rel in "${candidates[@]}"; do
        # Case-insensitive lookup inside root (handles bootx64.efi vs BOOTX64.EFI)
        found="$(find "$root" -maxdepth 4 -ipath "${root}${rel}" -type f 2>/dev/null | head -n1 || true)"
        if [[ -n "$found" ]]; then
            printf '%s\n' "${found#"$root"}"
            return 0
        fi
    done

    # Fallback: first .efi file under /EFI
    found="$(find "$root" -maxdepth 4 -ipath "${root}/EFI/*" -iname '*.efi' -type f 2>/dev/null | sort | head -n1 || true)"
    if [[ -n "$found" ]]; then
        printf '%s\n' "${found#"$root"}"
        return 0
    fi

    return 1
}

# Verify no single file in the ISO exceeds FAT32's 4 GiB limit.
# Special case: Windows ISOs with oversized sources/install.wim are flagged
# for automatic splitting into install.swm chunks via wimlib-imagex.
check_fat32_limits() {
    local iso_root="$1"
    SPLIT_WIM_REL=""
    local big_files
    big_files="$(find "$iso_root" -type f -size +${FAT32_MAX_FILE_BYTES}c 2>/dev/null || true)"
    [[ -z "$big_files" ]] && return 0

    while IFS= read -r big_file; do
        [[ -z "$big_file" ]] && continue
        local rel="${big_file#"$iso_root"}"
        local rel_lower="${rel,,}"
        local size_hr
        size_hr="$(du -h "$big_file" | cut -f1)"

        if [[ "$rel_lower" == "/sources/install.wim" ]]; then
            if ! command -v wimlib-imagex >/dev/null 2>&1; then
                die "Windows ISO has $rel ($size_hr > 4 GiB FAT32 limit), and wimlib-imagex is not installed.
Install it first:
  Fedora: sudo dnf install wimlib-utils
  Debian/Ubuntu: sudo apt install wimtools
  Arch: sudo pacman -S wimlib"
            fi
            SPLIT_WIM_REL="$rel"
            info "Detected oversized Windows image $rel ($size_hr) — will split into ${WIM_SPLIT_MIB} MiB install.swm chunks."
        else
            die "ISO contains a file larger than FAT32's 4 GiB limit: $rel ($size_hr). Cannot stage directly to FAT32."
        fi
    done <<< "$big_files"
}

cmd_stage() {
    local iso_path=""
    local target_part=""
    local create_disk=""
    local requested_size=""
    local boot_label=""
    local efi_override=""
    local set_bootnext=1
    local do_reboot=1
    local dry_run=0
    local assume_yes=0

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --partition)   target_part="$2"; shift 2 ;;
            --create-on)   create_disk="$2"; shift 2 ;;
            --size)        requested_size="$2"; shift 2 ;;
            --label)       boot_label="$2"; shift 2 ;;
            --efi)         efi_override="$2"; shift 2 ;;
            --no-bootnext) set_bootnext=0; shift ;;
            --no-reboot)   do_reboot=0; shift ;;
            --dry-run)     dry_run=1; shift ;;
            -y|--yes)      assume_yes=1; shift ;;
            -h|--help)     usage; exit 0 ;;
            -*)            die "Unknown option: $1" ;;
            *)
                if [[ -z "$iso_path" ]]; then
                    iso_path="$1"
                    shift
                else
                    die "Unexpected argument: $1"
                fi
                ;;
        esac
    done

    [[ -n "$iso_path" ]] || die "Missing ISO path. Usage: sudo ./tunic-swap.sh stage <path/to/distro.iso>"
    [[ -f "$iso_path" ]] || die "ISO file not found: $iso_path"

    iso_path="$(realpath "$iso_path")"
    local iso_base
    iso_base="$(basename "$iso_path")"
    local iso_stem="${iso_base%.iso}"
    [[ -n "$boot_label" ]] || boot_label="${DEFAULT_BOOT_PREFIX} (${iso_stem})"

    if [[ "$dry_run" -eq 0 ]]; then
        require_root
        require_uefi
    fi

    require_cmd lsblk
    require_cmd blkid
    require_cmd mkfs.vfat
    require_cmd efibootmgr

    local iso_bytes iso_mib req_mib
    iso_bytes="$(stat -c%s "$iso_path")"
    iso_mib=$(( (iso_bytes + 1048575) / 1048576 ))
    req_mib=$(( iso_mib + OVERHEAD_MIB ))
    (( req_mib < MIN_PART_MIB )) && req_mib="$MIN_PART_MIB"
    if [[ -n "$requested_size" ]]; then
        [[ "$requested_size" =~ ^[0-9]+$ ]] || die "--size must be an integer in MiB"
        (( requested_size >= iso_mib + 128 )) || die "--size ${requested_size} MiB is too small for ISO (${iso_mib} MiB)"
        req_mib="$requested_size"
    fi

    info "ISO: $iso_path (${iso_mib} MiB)"
    info "Required staging partition size: ~${req_mib} MiB"
    info "UEFI boot entry label: $boot_label"

    # Decide which partition to use
    local create_new=0
    local gap_start="" gap_end=""

    if [[ -n "$target_part" && -n "$create_disk" ]]; then
        die "Specify only one of --partition or --create-on."
    fi

    if [[ -n "$target_part" ]]; then
        [[ -b "$target_part" ]] || die "Not a block device: $target_part"
        is_protected_mount "$target_part" && die "$target_part is mounted on a critical system path; refusing to use."
        local p_mib
        p_mib=$(( $(lsblk -bno SIZE "$target_part" | head -n1) / 1048576 ))
        (( p_mib >= iso_mib + 128 )) || die "$target_part is only ${p_mib} MiB, too small for ISO (${iso_mib} MiB)."
        info "Using specified partition: $target_part (${p_mib} MiB) — will format as FAT32."
    elif [[ -n "$create_disk" ]]; then
        [[ -b "$create_disk" ]] || die "Not a block device: $create_disk"
        require_cmd parted
        local gap
        gap="$(find_free_gap "$create_disk" "$req_mib")" || die "No unallocated GPT free space >= ${req_mib} MiB found on $create_disk. Run 'list-space' to inspect."
        read -r gap_start gap_end _ <<< "$gap"
        local part_end=$(( gap_start + req_mib ))
        (( part_end > gap_end )) && part_end="$gap_end"
        gap_end="$part_end"
        create_new=1
        info "Will create new ${req_mib} MiB FAT32 partition on $create_disk (${gap_start}MiB..${gap_end}MiB)."
    else
        # Reuse existing TUNIC_BOOT if present
        local existing
        existing="$(blkid -L "$DEFAULT_PART_LABEL" 2>/dev/null || true)"
        if [[ -n "$existing" ]]; then
            is_protected_mount "$existing" && die "$existing is mounted on a critical system path; refusing to reuse."
            local p_mib
            p_mib=$(( $(lsblk -bno SIZE "$existing" | head -n1) / 1048576 ))
            if (( p_mib >= iso_mib + 128 )); then
                target_part="$existing"
                info "Found existing ${DEFAULT_PART_LABEL} partition: $target_part (${p_mib} MiB) — will re-format and reuse."
            else
                die "Existing ${DEFAULT_PART_LABEL} ($existing) is only ${p_mib} MiB, too small for ISO (${iso_mib} MiB). Delete it with 'cleanup' or pass --partition/--create-on."
            fi
        else
            err "No existing ${DEFAULT_PART_LABEL} partition found, and neither --partition nor --create-on was given."
            err "Run 'sudo ./tunic-swap.sh list-space' to check unallocated GPT free space."
            exit 1
        fi
    fi

    if [[ "$dry_run" -eq 1 ]]; then
        info "[dry-run] Would mount ISO at temporary directory and verify FAT32 4 GiB file limit."
        if [[ "$create_new" -eq 1 ]]; then
            info "[dry-run] Would run: parted -s $create_disk mkpart $DEFAULT_PART_LABEL fat32 ${gap_start}MiB ${gap_end}MiB"
        fi
        info "[dry-run] Would format target partition as FAT32 with label $DEFAULT_PART_LABEL"
        info "[dry-run] Would copy ISO contents and write /$MARKER_FILE"
        info "[dry-run] Would auto-detect EFI loader (override: ${efi_override:-auto})"
        remove_tunic_boot_entries 1
        info "[dry-run] Would create efibootmgr entry '$boot_label'$( [[ $set_bootnext -eq 1 ]] && echo ' and set BootNext' )"
        exit 0
    fi

    if [[ "$create_new" -eq 1 ]]; then
        confirm "Create a new FAT32 partition (${gap_start}MiB..${gap_end}MiB) on $create_disk?" "$assume_yes" || { info "Aborted."; exit 0; }
    else
        confirm "Format $target_part as FAT32 (${DEFAULT_PART_LABEL}) and ERASE all data on it?" "$assume_yes" || { info "Aborted."; exit 0; }
    fi

    # 1. Mount ISO and validate FAT32 compatibility before touching disks
    ISO_MNT="$(mktemp -d /tmp/tunic-swap-iso.XXXXXX)"
    info "Mounting ISO read-only..."
    mount -o loop,ro "$iso_path" "$ISO_MNT"

    info "Checking ISO for FAT32 4 GiB file size limit..."
    check_fat32_limits "$ISO_MNT"

    local efi_rel
    efi_rel="$(detect_efi_loader "$ISO_MNT" "$efi_override")" || die "No UEFI x86_64 bootloader (.efi) found in ISO. Use --efi <path> to specify one manually."
    info "Detected UEFI bootloader: $efi_rel"

    # 2. Create partition if requested
    if [[ "$create_new" -eq 1 ]]; then
        local before_parts after_parts
        before_parts="$(lsblk -lno PATH "$create_disk" | sort)"
        info "Creating partition on $create_disk..."
        parted -s "$create_disk" mkpart "$DEFAULT_PART_LABEL" fat32 "${gap_start}MiB" "${gap_end}MiB"
        partprobe "$create_disk" 2>/dev/null || true
        udevadm settle 2>/dev/null || sleep 2
        after_parts="$(lsblk -lno PATH "$create_disk" | sort)"
        target_part="$(comm -13 <(printf '%s\n' "$before_parts") <(printf '%s\n' "$after_parts") | head -n1)"
        [[ -b "$target_part" ]] || die "Could not detect the newly created partition on $create_disk."
        info "Created partition: $target_part"
    fi

    # 3. Unmount target if mounted, then format as FAT32
    if lsblk -no MOUNTPOINTS "$target_part" | grep -q .; then
        info "Unmounting $target_part..."
        umount "$target_part"
    fi

    info "Formatting $target_part as FAT32 (label: $DEFAULT_PART_LABEL)..."
    mkfs.vfat -F 32 -n "$DEFAULT_PART_LABEL" "$target_part" >/dev/null
    udevadm settle 2>/dev/null || sleep 1

    # 4. Mount target and extract ISO contents
    BOOT_MNT="$(mktemp -d /tmp/tunic-swap-boot.XXXXXX)"
    info "Mounting $target_part..."
    mount "$target_part" "$BOOT_MNT"

    info "Copying ISO contents to $target_part (this may take a minute)..."
    if [[ -n "$SPLIT_WIM_REL" ]]; then
        if command -v rsync >/dev/null 2>&1; then
            rsync -rtL --no-perms --no-owner --no-group --modify-window=1 \
                --exclude="/${SPLIT_WIM_REL#/}" \
                --info=progress2 "$ISO_MNT/" "$BOOT_MNT/"
        else
            # Copy everything except the oversized install.wim using tar or find
            (cd "$ISO_MNT" && find . -mindepth 1 -maxdepth 1 ! -iname 'sources' -exec cp -rL {} "$BOOT_MNT/" \;)
            local wim_src_dir="${SPLIT_WIM_REL%/*}"
            local wim_file_name="${SPLIT_WIM_REL##*/}"
            mkdir -p "$BOOT_MNT/${wim_src_dir#/}"
            (cd "$ISO_MNT/${wim_src_dir#/}" && find . -mindepth 1 -maxdepth 1 ! -iname "$wim_file_name" -exec cp -rL {} "$BOOT_MNT/${wim_src_dir#/}/" \;)
        fi

        local wim_dir="${SPLIT_WIM_REL%/*}"
        wim_dir="${wim_dir#/}"
        mkdir -p "$BOOT_MNT/$wim_dir"
        info "Splitting ${SPLIT_WIM_REL} into ${WIM_SPLIT_MIB} MiB SWM chunks with wimlib-imagex..."
        wimlib-imagex split "${ISO_MNT}${SPLIT_WIM_REL}" "${BOOT_MNT}/${wim_dir}/install.swm" "$WIM_SPLIT_MIB"
    else
        if command -v rsync >/dev/null 2>&1; then
            rsync -rtL --no-perms --no-owner --no-group --modify-window=1 --info=progress2 "$ISO_MNT/" "$BOOT_MNT/"
        else
            cp -rL "$ISO_MNT/." "$BOOT_MNT/"
        fi
    fi

    # Write safety marker for cleanup command
    cat > "$BOOT_MNT/$MARKER_FILE" <<EOF
iso=$iso_base
created_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
efi_loader=$efi_rel
wim_split=$( [[ -n "$SPLIT_WIM_REL" ]] && echo yes || echo no )
EOF

    sync
    info "ISO staged successfully on $target_part."

    # 5. Update UEFI boot entry and BootNext
    read -r disk partnum <<< "$(get_disk_and_partnum "$target_part")"
    local efi_win="${efi_rel//\//\\}"

    remove_tunic_boot_entries 0

    info "Creating UEFI boot entry '$boot_label' on $disk partition $partnum ($efi_win)..."
    local before_entries after_entries new_boot_num
    before_entries="$(efibootmgr 2>/dev/null | grep -oE '^Boot[0-9A-Fa-f]{4}' | sort || true)"
    efibootmgr --create \
        --disk "$disk" \
        --part "$partnum" \
        --label "$boot_label" \
        --loader "$efi_win" >/dev/null
    after_entries="$(efibootmgr 2>/dev/null | grep -oE '^Boot[0-9A-Fa-f]{4}' | sort || true)"
    new_boot_num="$(comm -13 <(printf '%s\n' "$before_entries") <(printf '%s\n' "$after_entries") | head -n1 | sed 's/^Boot//')"

    if [[ -z "$new_boot_num" ]]; then
        new_boot_num="$(find_tunic_boot_entries | head -n1)"
    fi
    [[ -n "$new_boot_num" ]] || die "Failed to determine newly created UEFI BootXXXX entry."

    if [[ "$set_bootnext" -eq 1 ]]; then
        info "Setting BootNext to Boot${new_boot_num} (one-time boot)..."
        efibootmgr --bootnext "$new_boot_num" >/dev/null
    fi

    # Unmount cleanly before reporting / rebooting
    umount "$BOOT_MNT"
    rmdir "$BOOT_MNT"
    BOOT_MNT=""
    umount "$ISO_MNT"
    rmdir "$ISO_MNT"
    ISO_MNT=""
    sync

    printf '\n========================================\n'
    printf '  Tunic Swap is ready!\n'
    printf '========================================\n'
    printf '  Partition : %s (%s)\n' "$target_part" "$DEFAULT_PART_LABEL"
    printf '  ISO       : %s\n' "$iso_base"
    if [[ -n "$SPLIT_WIM_REL" ]]; then
        printf '  WIM Split : %s -> install.swm (%s MiB chunks)\n' "$SPLIT_WIM_REL" "$WIM_SPLIT_MIB"
    fi
    printf '  EFI Loader: %s\n' "$efi_win"
    printf '  Boot Entry: Boot%s (%s)\n' "$new_boot_num" "$boot_label"
    if [[ "$set_bootnext" -eq 1 ]]; then
        printf '  BootNext  : Boot%s (next reboot only)\n' "$new_boot_num"
    fi
    printf '\n  When you finish (or cancel), run:\n'
    printf '    sudo ./tunic-swap.sh cleanup\n'
    printf '========================================\n\n'

    if [[ "$do_reboot" -eq 1 ]]; then
        if confirm "Reboot now into '$boot_label'?" "$assume_yes"; then
            info "Rebooting..."
            reboot
        else
            info "Not rebooting. Run 'sudo reboot' when ready."
        fi
    fi
}

main() {
    if [[ $# -eq 0 ]]; then
        usage
        exit 0
    fi

    local cmd="$1"
    case "$cmd" in
        stage)       shift; cmd_stage "$@" ;;
        status)      shift; cmd_status "$@" ;;
        list-space)  shift; cmd_list_space "$@" ;;
        cleanup|uninstall) shift; cmd_cleanup "$@" ;;
        -h|--help)   usage; exit 0 ;;
        -v|--version) printf 'tunic-swap %s\n' "$VERSION"; exit 0 ;;
        *.iso)       cmd_stage "$@" ;;
        *)           die "Unknown command: $cmd. Run with --help for usage." ;;
    esac
}

main "$@"
