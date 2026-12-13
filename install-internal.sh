#!/bin/bash
# Move the running USB system to the internal disk, replacing Windows.
#   sudo lamina-install-internal                   show what would happen, change nothing
#   sudo lamina-install-internal --erase-windows   do it
#
# The machine's own firmware (boot loader, TrustZone, modem calibration) is on the
# SAME disk as Windows. This script never touches the partition table, and only
# writes to the EFI, Windows and Windows recovery partitions. Everything else is
# locked first and compared afterwards.
set -Eeuo pipefail
export LC_ALL=C.UTF-8
die() { echo "STOP: $*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || die "run with sudo"
case "${1:-}" in ''|--check) GO= ;; --erase-windows) GO=1 ;; *) die "usage: $0 [--check | --erase-windows]" ;; esac
# Work in a private mount namespace, so that no service started meanwhile keeps our mounts busy.
[ -n "${LAMINA_NS:-}" ] || LAMINA_NS=1 exec unshare --mount --propagation private "$BASH" "$0" "$@"

# --- is this the right machine, running from USB? -----------------------------
[ "$(cat /sys/class/dmi/id/board_name 2>/dev/null)" = QC710 ] || die "this is not an ECS QC710 board"
S=$(findmnt -no SOURCE /); SD=$(lsblk -no PKNAME "$S" | head -1)
[ "$(lsblk -dno TRAN "/dev/$SD")" = usb ] || die "start from the USB stick first (root is $S)"
D=; for b in /sys/bus/platform/devices/7c4000.mmc/mmc_host/mmc*/mmc*:*/block/mmcblk*; do [ -e "$b" ] && D=/dev/${b##*/}; done
[ -b "$D" ] || die "internal disk not found"
! grep -q "^$D" /proc/mounts /proc/swaps || die "something on $D is in use"

# --- find the partitions by what they are, not by number ----------------------
E=() W=() R=() ALL=() FW=(); XBL=
for s in /sys/class/block/"${D##*/}"/"${D##*/}"p*; do
    p=/dev/${s##*/}; ALL+=("$p"); PART_ENTRY_TYPE='' PART_ENTRY_NAME='' TYPE=''
    while IFS='=' read -r k v; do
        case $k in PART_ENTRY_TYPE|PART_ENTRY_NAME|TYPE) printf -v "$k" %s "$v" ;; esac
    done < <(blkid -p -o export "$p" || true)
    sz=$(blockdev --getsize64 "$p"); [ "$PART_ENTRY_NAME" = XBL ] && XBL=1
    case "$PART_ENTRY_TYPE:$TYPE" in
        c12a7328-f81f-11d2-ba4b-00a0c93ec93b:vfat) E+=("$p") ;;
        ebd0a0a2-b9e5-4433-87c0-68b6b72699c7:ntfs|ebd0a0a2-b9e5-4433-87c0-68b6b72699c7:BitLocker)
            if [ "$sz" -gt 20000000000 ]; then W+=("$p"); else FW+=("$p"); fi ;;
        de94bba4-06d1-4d40-a16a-bfd50179d6ac:ntfs) R+=("$p") ;;
        *) FW+=("$p") ;;
    esac
done
[ -n "$XBL" ] && [ ${#FW[@]} -ge 20 ] || die "unknown disk layout, no firmware partitions found"
[ ${#E[@]} = 1 ] || die "expected exactly one EFI partition, found ${#E[@]}"
[ ${#W[@]} = 1 ] || die "expected exactly one Windows partition, found ${#W[@]} (already installed?)"
[ ${#R[@]} = 1 ] || { FW+=("${R[@]}"); R=(); }
EP=${E[0]} WP=${W[0]} RP=${R[0]:-}; T=/mnt/lamina-new
need=$(( $(df -B1 --output=used / | tail -1) * 12 / 10 ))
[ "$(blockdev --getsize64 "$WP")" -gt "$need" ] || die "the Windows partition is too small"

size() { lsblk -dno SIZE "$1" | tr -d ' '; }
echo "Internal disk:     $D ($(size "$D"))"
echo "ERASED, new root:  $WP ($(size "$WP"), Windows)"
[ -z "$RP" ] || echo "ERASED, new swap:  $RP ($(size "$RP"), Windows recovery)"
echo "Boot files replaced on: $EP"
echo "Locked and checked: ${#FW[@]} firmware partitions and the partition table"
[ -n "$GO" ] || { echo; echo "Nothing was changed. Run with --erase-windows to install."; exit 0; }
echo; echo "Windows and all its files will be gone for good. Make a full backup first (see README)."
echo "Close all programs, connect power, and do not switch off before this says DONE."
read -r -p "Type ERASE WINDOWS to continue: " a; [ "$a" = "ERASE WINDOWS" ] || die "cancelled, nothing was changed"

# --- lock and fingerprint the firmware ----------------------------------------
fingerprint() { # both copies of the partition table, and every firmware partition
    local n; n=$(blockdev --getsz "$D"); sync; blockdev --flushbufs "$D"
    { dd if="$D" bs=512 count=34 status=none; dd if="$D" bs=512 skip=$((n - 33)) count=33 status=none; } | sha256sum
    for p in "${FW[@]}"; do blockdev --flushbufs "$p"; echo "$p $(sha256sum <"$p")"; done
}
relock() {
    sync; ! mountpoint -q $T || umount -R $T || true
    for p in "${ALL[@]}"; do blockdev --setro "$p" || true; done; blockdev --setro "$D" || true
}
trap relock EXIT; trap 'echo "STOP: a command failed on line $LINENO. The installation is not complete." >&2' ERR
for p in "${ALL[@]}"; do blockdev --setro "$p"; done
# A read-only disk makes every partition read-only, so the disk itself must be opened.
blockdev --setrw "$D" "$EP" "$WP" ${RP:+"$RP"}
for p in "${FW[@]}"; do [ "$(blockdev --getro "$p")" = 1 ] || die "$p could not be locked"; done
fingerprint >/run/lamina-fw.before
[ "$(wc -l </run/lamina-fw.before)" = $((${#FW[@]} + 1)) ] || die "could not read the firmware partitions"

# --- copy the system ----------------------------------------------------------
echo "Copying the system, this takes several minutes ..."
wipefs -aq "$WP"; mkfs.ext4 -qF -L lamina-root -m 1 "$WP"
mkdir -p $T; mount "$WP" $T
rc=0; rsync -aAXHx --numeric-ids --exclude=/lost+found --exclude='/tmp/*' --exclude='/var/tmp/*' \
    --exclude='/var/log/journal/*' --exclude=$T / $T/ || rc=$?
[ $rc = 0 ] || [ $rc = 24 ] || die "copy failed ($rc)"          # 24: a file vanished meanwhile
sync; echo 3 >/proc/sys/vm/drop_caches
for d in usr boot; do
    x=$(rsync -rlcnx --delete --exclude=/efi --out-format=%n /$d/ $T/$d/) || die "could not check /$d"
    [ -z "$(grep -v '/$' <<<"$x")" ] || die "/$d was not copied correctly"
done
echo "The copy is correct."

# --- boot loader --------------------------------------------------------------
mkdir -p $T/boot/efi; mount "$EP" $T/boot/efi; mountpoint -q $T/boot/efi || die "EFI partition not mounted"
find $T/boot/efi/EFI -xdev -mindepth 1 \( -ipath '*/EFI/Microsoft*' -o -ipath '*/EFI/Boot*' \) -delete
uuid() { blkid -p -s UUID -o value "$1"; }
{
    echo "UUID=$(uuid "$WP") / ext4 defaults,noatime,errors=remount-ro 0 1"
    echo "UUID=$(uuid "$EP") /boot/efi vfat umask=0077 0 1"
    if [ -n "$RP" ]; then
        wipefs -aq "$RP"; mkswap -L lamina-swap "$RP" >/dev/null
        echo "UUID=$(uuid "$RP") none swap sw,pri=1,nofail 0 0"
    fi
} >$T/etc/fstab
n="${EP##*p}|${WP##*p}${RP:+|${RP##*p}}"; rm -f $T/etc/udev/rules.d/60-lamina-internal-disk.rules
cat >$T/etc/udev/rules.d/60-lamina-firmware.rules <<F
# The internal disk also holds the machine's own firmware. Overwriting it can brick
# the machine, so only the EFI, root and swap partitions are writable. The disk as a
# whole must stay writable: a read-only disk makes every partition read-only.
# Never repartition or format the whole disk!
SUBSYSTEM=="block", KERNELS=="7c4000.mmc", ENV{DEVTYPE}=="partition", ENV{PARTN}!="$n", ENV{UDISKS_IGNORE}="1"
SUBSYSTEM=="block", KERNELS=="7c4000.mmc", ENV{DEVTYPE}=="partition", ENV{PARTN}!="$n", ACTION=="add", RUN+="/usr/sbin/blockdev --setro \$devnode"
F
: >$T/etc/machine-id; mkdir -p $T/var/lib/lamina; touch $T/var/lib/lamina/grown
for d in dev dev/pts proc sys; do mount --bind /$d $T/$d; done
chroot $T grub-install --target=arm64-efi --efi-directory=/boot/efi --removable --no-nvram --no-uefi-secure-boot
# This UEFI may keep starting the path Windows used; 09_lamina keeps the copy current.
mkdir -p $T/boot/efi/EFI/Microsoft/Boot
cp $T/boot/efi/EFI/BOOT/BOOTAA64.EFI $T/boot/efi/EFI/Microsoft/Boot/bootmgfw.efi
chroot $T update-grub
grep -q "root=UUID=$(uuid "$WP")" $T/boot/grub/grub.cfg || die "the boot menu is wrong"
sync; umount -R $T; e2fsck -fn "$WP" >/dev/null 2>&1 || die "file system check failed"

# --- verify -------------------------------------------------------------------
fingerprint >/run/lamina-fw.after
cmp /run/lamina-fw.before /run/lamina-fw.after || die "THE FIRMWARE CHANGED. Do not restart; restore it from your backup first."
echo "The firmware is unchanged."
echo "DONE. Shut down, remove the USB stick, and start the machine."
