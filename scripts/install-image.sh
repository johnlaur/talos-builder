#!/usr/bin/env bash
#
# Install a Talos disk image onto the running node by replacing the contents
# of the EFI and BOOT partitions with the ones from the image. Run this INSIDE
# a privileged pod on the target node (the one with /host bind-mounted to the
# host rootfs). The Talos META and BIOS (uboot env on pi5) partitions are left
# alone.
#
# Usage:  install-image.sh <path-to-image.raw.xz>
#
# After it finishes, reboot the node to boot into the new image.

set -euo pipefail

die() { echo "error: $*" >&2; exit 1; }
step() { echo; echo ">>> $*"; }

need() {
    command -v "$1" >/dev/null 2>&1 || die "required tool not found: $1"
}

for t in xz losetup mount umount rsync mountpoint sfdisk blkid lsblk findmnt sync rmdir; do
    need "$t"
done

[[ $EUID -eq 0 ]] || die "must run as root"

DRY_RUN=0
while [[ $# -gt 0 ]]; do
    case $1 in
        -d|--dry-run) DRY_RUN=1; shift ;;
        -h|--help)
            echo "usage: $0 [-d|--dry-run] <path-to-image.raw.xz>"
            exit 0 ;;
        --) shift; break ;;
        -*) die "unknown flag: $1" ;;
        *)  break ;;
    esac
done

if [[ $# -ne 1 ]]; then
    echo "usage: $0 [-d|--dry-run] <path-to-image.raw.xz>" >&2
    exit 2
fi

XZ_PATH=$1
[[ -f $XZ_PATH ]] || die "$XZ_PATH not found"
[[ $XZ_PATH == *.raw.xz ]] || die "expected a .raw.xz file, got $XZ_PATH"

RAW_PATH=${XZ_PATH%.xz}
[[ -e $RAW_PATH ]] && die "$RAW_PATH already exists; remove it first"

WORK=/host/var/tmp
[[ -d /host/var ]] || die "/host/var does not exist (is /host mounted?)"
mkdir -p "$WORK" || die "failed to create $WORK"

HOST_EFI=$WORK/host-efi.$$
HOST_BOOT=$WORK/host-boot.$$
IMG_EFI=$WORK/img-efi.$$
IMG_BOOT=$WORK/img-boot.$$
LOOP=

cleanup() {
    set +e
    for m in "$IMG_EFI" "$IMG_BOOT"; do
        [[ -n $m ]] && mountpoint -q "$m" && umount "$m"
    done
    [[ -n $LOOP ]] && losetup -d "$LOOP"
    for m in "$HOST_EFI" "$HOST_BOOT"; do
        [[ -n $m ]] && mountpoint -q "$m" && umount "$m"
    done
    for d in "$IMG_EFI" "$IMG_BOOT" "$HOST_EFI" "$HOST_BOOT"; do
        [[ -n $d && -d $d ]] && rmdir "$d" 2>/dev/null
    done
}
trap cleanup EXIT

verify_mount() {
    local mp=$1 label=$2
    mountpoint -q "$mp" || die "$label: $mp is not a mountpoint"
    local src
    src=$(findmnt -no SOURCE "$mp") || die "$label: findmnt failed for $mp"
    echo "    $label: $mp  <-  $src"
}

verify_nonempty_dir() {
    local mp=$1 label=$2
    [[ -n "$(ls -A "$mp" 2>/dev/null)" ]] || die "$label: $mp is empty, refusing to continue"
}

verify_efi_layout() {
    local mp=$1 label=$2
    [[ -d $mp/EFI ]] || die "$label: $mp has no EFI/ directory, does not look like an ESP"
}

# Wait for at least one partition block-node to appear under $1 (the loop
# device). losetup --partscan creates the nodes synchronously in devtmpfs but
# we poll briefly in case there's a propagation lag. No udev required.
wait_for_partitions() {
    local loop=$1 tries=50 p
    while (( tries-- > 0 )); do
        for p in "${loop}"p*; do
            [[ -b $p ]] && return 0
        done
        sleep 0.1
    done
    return 1
}

# Find a partition on $LOOP whose filesystem LABEL matches $2. We scan the
# loop device's partitions directly (blkid on each $LOOPpN) instead of using
# `blkid -L`, because host and image share the same labels and the global
# by-label index is ambiguous after --partscan.
#
# Uses `blkid -c /dev/null` to bypass the cache (which can return stale
# entries for a recycled /dev/loopN) and retries briefly, because the
# partition block-node can appear a moment before blkid can read its
# superblock.
find_loop_part_by_label() {
    local loop=$1 want=$2 p lbl tries=50
    while (( tries-- > 0 )); do
        for p in "${loop}"p*; do
            [[ -b $p ]] || continue
            lbl=$(blkid -c /dev/null -o value -s LABEL "$p" 2>/dev/null || true)
            if [[ $lbl == "$want" ]]; then
                echo "$p"
                return 0
            fi
        done
        sleep 0.1
    done
    return 1
}

if [[ $DRY_RUN -eq 1 ]]; then
    echo ">>> DRY RUN: rsync will use --dry-run; no files on EFI/BOOT will be modified"
fi

step "preflight: verifying xz integrity of $XZ_PATH"
xz -t "$XZ_PATH" || die "xz integrity check failed"

step "preflight: resolving host partition labels"
EFI_DEV=$(blkid -L EFI)  || die "no block device with label EFI on host"
BOOT_DEV=$(blkid -L BOOT) || die "no block device with label BOOT on host"
echo "    host EFI  -> $EFI_DEV"
echo "    host BOOT -> $BOOT_DEV"

step "decompressing $XZ_PATH"
xz -d "$XZ_PATH"
[[ -f $RAW_PATH ]] || die "$RAW_PATH missing after xz -d"
[[ -s $RAW_PATH ]] || die "$RAW_PATH is empty"

step "verifying partition table on $RAW_PATH"
sfdisk -l "$RAW_PATH" >/dev/null 2>&1 || die "$RAW_PATH has no readable partition table"
# require at least 4 partitions (EFI, BIOS, BOOT, META)
PART_COUNT=$(sfdisk -l -o Device "$RAW_PATH" 2>/dev/null | awk '/^[^ ]+[0-9]+ *$/' | wc -l)
[[ $PART_COUNT -ge 4 ]] || die "$RAW_PATH has $PART_COUNT partitions, expected >= 4"

step "mounting host EFI and BOOT (before losetup to avoid by-label collision)"
mkdir -p "$HOST_EFI" "$HOST_BOOT"
mount "$EFI_DEV"  "$HOST_EFI"  || die "failed to mount host EFI"
mount "$BOOT_DEV" "$HOST_BOOT" || die "failed to mount host BOOT"
verify_mount "$HOST_EFI"  "host-efi"
verify_mount "$HOST_BOOT" "host-boot"
verify_efi_layout "$HOST_EFI" "host-efi"
verify_nonempty_dir "$HOST_BOOT" "host-boot"

step "attaching $RAW_PATH as a loop device"
LOOP=$(losetup -f --show --partscan "$RAW_PATH") || die "losetup failed"
[[ -b $LOOP ]] || die "loop device $LOOP is not a block device"
echo "    loop device: $LOOP"
wait_for_partitions "$LOOP" || die "no partition nodes appeared under $LOOP"

step "locating EFI and BOOT partitions on $LOOP by label"
IMG_EFI_DEV=$(find_loop_part_by_label  "$LOOP" EFI)  || die "no partition labelled EFI found on $LOOP"
IMG_BOOT_DEV=$(find_loop_part_by_label "$LOOP" BOOT) || die "no partition labelled BOOT found on $LOOP"
[[ -b $IMG_EFI_DEV  ]] || die "$IMG_EFI_DEV is not a block device"
[[ -b $IMG_BOOT_DEV ]] || die "$IMG_BOOT_DEV is not a block device"
echo "    image EFI  -> $IMG_EFI_DEV"
echo "    image BOOT -> $IMG_BOOT_DEV"

step "mounting image EFI ($IMG_EFI_DEV) and BOOT ($IMG_BOOT_DEV)"
mkdir -p "$IMG_EFI" "$IMG_BOOT"
mount -o ro            "$IMG_EFI_DEV"  "$IMG_EFI"  || die "failed to mount image EFI"
# -o nouuid because the image BOOT (xfs) has the same UUID as the host BOOT
# and xfs refuses to mount duplicate UUIDs.
mount -o ro,nouuid "$IMG_BOOT_DEV" "$IMG_BOOT" || die "failed to mount image BOOT"
verify_mount "$IMG_EFI"  "img-efi"
verify_mount "$IMG_BOOT" "img-boot"
verify_efi_layout "$IMG_EFI" "img-efi"
verify_nonempty_dir "$IMG_BOOT" "img-boot"

# sanity: host and image EFI/BOOT must be different block devices
[[ "$(findmnt -no SOURCE "$HOST_EFI")"  != "$(findmnt -no SOURCE "$IMG_EFI")"  ]] \
    || die "host and image EFI resolved to the same device, aborting"
[[ "$(findmnt -no SOURCE "$HOST_BOOT")" != "$(findmnt -no SOURCE "$IMG_BOOT")" ]] \
    || die "host and image BOOT resolved to the same device, aborting"

RSYNC_OPTS=(-a -v -i --delete --no-owner --no-group --inplace --stats)
DRY_TAG=""
if [[ $DRY_RUN -eq 1 ]]; then
    RSYNC_OPTS+=(--dry-run)
    DRY_TAG=" [DRY RUN]"
fi

step "syncing EFI  ($IMG_EFI/ -> $HOST_EFI/)$DRY_TAG"
rsync "${RSYNC_OPTS[@]}" "$IMG_EFI/"  "$HOST_EFI/"  || die "rsync EFI failed"
[[ $DRY_RUN -eq 1 ]] || verify_efi_layout "$HOST_EFI" "host-efi (post-sync)"

step "syncing BOOT ($IMG_BOOT/ -> $HOST_BOOT/)$DRY_TAG"
rsync "${RSYNC_OPTS[@]}" "$IMG_BOOT/" "$HOST_BOOT/" || die "rsync BOOT failed"
[[ $DRY_RUN -eq 1 ]] || verify_nonempty_dir "$HOST_BOOT" "host-boot (post-sync)"

sync

step "unmounting image partitions and detaching loop"
umount "$IMG_EFI"  || die "failed to umount $IMG_EFI"
umount "$IMG_BOOT" || die "failed to umount $IMG_BOOT"
! mountpoint -q "$IMG_EFI"  || die "$IMG_EFI still mounted"
! mountpoint -q "$IMG_BOOT" || die "$IMG_BOOT still mounted"
losetup -d "$LOOP" || die "losetup -d $LOOP failed"
[[ ! -b $IMG_EFI_DEV  ]] || die "$IMG_EFI_DEV still present after losetup -d"
[[ ! -b $IMG_BOOT_DEV ]] || die "$IMG_BOOT_DEV still present after losetup -d"
LOOP=

step "unmounting host partitions"
umount "$HOST_EFI"  || die "failed to umount $HOST_EFI"
umount "$HOST_BOOT" || die "failed to umount $HOST_BOOT"
! mountpoint -q "$HOST_EFI"  || die "$HOST_EFI still mounted"
! mountpoint -q "$HOST_BOOT" || die "$HOST_BOOT still mounted"

rmdir "$IMG_EFI" "$IMG_BOOT" "$HOST_EFI" "$HOST_BOOT"

step "removing $RAW_PATH"
rm -f "$RAW_PATH"

step "removing self (${BASH_SOURCE[0]})"
rm -f "${BASH_SOURCE[0]}"

trap - EXIT
echo
if [[ $DRY_RUN -eq 1 ]]; then
    echo ">>> DRY RUN complete. no changes were made to EFI/BOOT."
else
    echo ">>> done. reboot the node to boot the new image."
fi
