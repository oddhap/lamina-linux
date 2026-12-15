#!/bin/bash
# Build a bootable Xubuntu USB image for the Lamina Awon Pro / ECS LIVA QC710.
# Run as root on an arm64 Ubuntu 26.04 machine or virtual machine with 35 GB free.
#   ./build.sh <folder with firmware copied from Windows> [output.img]
# Settings (environment): LAMINA_LOCALE LAMINA_KEYMAP LAMINA_TIMEZONE
set -Eeuo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); FW=${1:-}; OUT=$(realpath -m "${2:-$HERE/lamina.img}")
LOCALE=${LAMINA_LOCALE:-en_US.UTF-8}; KEYMAP=${LAMINA_KEYMAP:-us}; ZONE=${LAMINA_TIMEZONE:-Etc/UTC}
# 7.0.0-48 is the kernel tested most on this machine. Ubuntu drops it from the archive
# when a newer one comes, so 7.0.0-14 (always there) is the fallback.
KERNEL=7.0.0-14-generic TESTED=7.0.0-48-generic SUITE=resolute
die() { echo "ERROR: $*" >&2; exit 1; }
[ -d "$FW" ] || die "usage: $0 <firmware folder> [output.img]"
[ "$(id -u)" = 0 ] || die "run as root"
[ "$(dpkg --print-architecture)" = arm64 ] || die "needs an arm64 Ubuntu system"
[ ! -e "$OUT" ] || die "$OUT already exists"
[ -f "/usr/share/zoneinfo/$ZONE" ] || die "unknown time zone $ZONE"
export DEBIAN_FRONTEND=noninteractive LC_ALL=C.UTF-8
# Work in a private mount namespace, so that no service started meanwhile keeps our mounts busy.
[ -n "${LAMINA_NS:-}" ] || LAMINA_NS=1 exec unshare --mount --propagation private "$BASH" "$0" "$@"
apt-get update -q; apt-get install -qy mmdebstrap gdisk dosfstools e2fsprogs device-tree-compiler curl gpg udev
W=$(mktemp -d "$(dirname "$OUT")/lamina-build.XXXXXX"); T=$W/root

# --- firmware -----------------------------------------------------------------
FD=$W/fw/qcom/sc7180/ecs/liva-qc710; mkdir -p "$FD" "$W/fw/ath10k/WCN3990/hw1.0" "$T"
for f in adspr.jsn adspua.jsn cdspr.jsn modemr.jsn modemuw.jsn ipa_fws.elf qcadsp7180.mbn qccdsp7180.mbn \
         qcdxkmsuc7180.mbn qcmpss7180.mbn qcmpss7180_nm.mbn qcvss7180.mbn wlanmdsp.mbn; do
    mapfile -t C < <(find "$FW" -type f -iname "$f" -printf '%T@ %p\n' | sort -rn | cut -d' ' -f2-)
    [ ${#C[@]} -gt 0 ] || die "firmware file $f not found in $FW (see README)"
    [ "$(sha256sum "${C[@]}" | cut -c1-64 | sort -u | wc -l)" = 1 ] || echo "NOTE: several versions of $f, using ${C[0]}"
    install -m644 "${C[0]}" "$FD/$f"
done
cp "$FD/wlanmdsp.mbn" "$W/fw/ath10k/WCN3990/hw1.0/"

# --- partitions ---------------------------------------------------------------
L=
cleanup() { for m in dev/pts dev proc sys boot/efi ''; do mountpoint -q "$T/$m" && umount "$T/$m"; done; [ -z "$L" ] || losetup -d "$L"; }
trap cleanup EXIT; trap 'echo "ERROR: a command failed on line $LINENO" >&2' ERR
truncate -s 14G "$OUT"
sgdisk -n1:2048:+512M -t1:ef00 -c1:LAMINA-EFI -n2:0:0 -t2:8305 -c2:lamina-root "$OUT"
L=$(losetup -fP --show "$OUT"); udevadm settle
mkfs.vfat -F32 -n LAMINA-EFI "${L}p1"; mkfs.ext4 -q -L lamina-root -m 1 "${L}p2"
mount "${L}p2" "$T"; c() { chroot "$T" "$@"; }

# --- base system --------------------------------------------------------------
A=http://archive.ubuntu.com/ubuntu; K="main universe restricted multiverse"
mmdebstrap --variant=apt --aptopt='APT::Install-Recommends "false"' \
    --include=ubuntu-minimal,ca-certificates,gpg,zstd,initramfs-tools $SUITE "$T" \
    "deb $A $SUITE $K" "deb $A $SUITE-updates $K" "deb http://security.ubuntu.com/ubuntu $SUITE-security $K"
rm -f "${T:?}/etc/apt/apt.conf.d/99mmdebstrap"
mkdir -p "$T/boot/efi"; mount "${L}p1" "$T/boot/efi"
for d in dev dev/pts proc sys; do mount --bind /$d "$T/$d"; done
printf '#!/bin/sh\nexit 101\n' >"$T/usr/sbin/policy-rc.d"; chmod +x "$T/usr/sbin/policy-rc.d"
rm -f "${T:?}/etc/resolv.conf"; cat /etc/resolv.conf >"$T/etc/resolv.conf"
[ ! -e /run/systemd/resolve/resolv.conf ] || cat /run/systemd/resolve/resolv.conf >"$T/etc/resolv.conf"
printf '%s\n' 'grub-efi-arm64 grub2/update_nvram boolean false' \
    'grub-efi-arm64 grub2/force_efi_extra_removable boolean true' \
    'lightdm shared/default-x-display-manager select lightdm' | c debconf-set-selections
c apt-get update -q
c apt-get install -qy --no-install-recommends \
    linux-image-$KERNEL linux-image-generic linux-firmware-minimal linux-firmware-qualcomm-wireless \
    linux-firmware-qualcomm-graphics linux-firmware-qualcomm-misc linux-firmware-realtek wireless-regdb \
    grub-efi-arm64 grub-efi-arm64-bin efibootmgr binutils busybox-static cloud-guest-utils rsync gdisk dosfstools \
    ubuntu-standard systemd-resolved rfkill network-manager wpasupplicant iw python3 zstd bluez blueman rmtfs tqftpserv \
    qrtr-tools zram-tools chrony whiptail console-setup keyboard-configuration curl mesa-utils \
    libgl1-mesa-dri mesa-vulkan-drivers pipewire-pulse wireplumber libspa-0.2-bluetooth pavucontrol "language-pack-${LOCALE%%_*}"
c apt-mark manual linux-image-$KERNEL linux-modules-$KERNEL
if c apt-get install -qy --no-install-recommends linux-image-$TESTED; then
    c apt-mark manual linux-image-$TESTED linux-modules-$TESTED; DEFAULT=$TESTED
else
    echo "NOTE: $TESTED is no longer in the archive, starting $KERNEL by default"; DEFAULT=$KERNEL
fi

# Firefox as a normal package from Mozilla (Ubuntu only has it as a snap).
curl -fsSL https://packages.mozilla.org/apt/repo-signing-key.gpg -o "$T/etc/apt/keyrings/packages.mozilla.org.asc"
fp=$(gpg --show-keys --with-colons "$T/etc/apt/keyrings/packages.mozilla.org.asc" 2>/dev/null | awk -F: '/^fpr/{print $10;exit}')
[ "$fp" = 35BAA0B33E9EB396F59CA838C0BA5CE6DC6315A3 ] || die "Mozilla signing key mismatch: $fp"
echo 'deb [signed-by=/etc/apt/keyrings/packages.mozilla.org.asc] https://packages.mozilla.org/apt mozilla main' >"$T/etc/apt/sources.list.d/mozilla.list"
printf 'Package: *\nPin: origin packages.mozilla.org\nPin-Priority: 100\n\nPackage: firefox*\nPin: origin packages.mozilla.org\nPin-Priority: 1001\n' >"$T/etc/apt/preferences.d/mozilla"
c apt-get update -q; c apt-get install -qy firefox
c apt-get install -qy --install-recommends xubuntu-desktop

# --- our files ----------------------------------------------------------------
cp -r --no-preserve=ownership "$HERE/rootfs/." "$T/"; chmod 600 "$T/etc/netplan/01-network-manager-all.yaml"
sed -i "s/^LAMINA_KERNEL=.*/LAMINA_KERNEL=$DEFAULT/" "$T/etc/default/lamina"
chmod 755 "$T"/usr/local/sbin/lamina-* "$T/etc/grub.d/09_lamina" "$T"/etc/kernel/post*.d/zz-lamina-wide \
    "$T"/etc/initramfs-tools/hooks/lamina-watchdog "$T"/etc/initramfs-tools/scripts/init-bottom/lamina-watchdog
install -m755 "$HERE/install-internal.sh" "$T/usr/local/sbin/lamina-install-internal"
mkdir -p "$T/boot/lamina"; dtc -q -I dts -O dtb "$HERE/dts/lamina.dts" -o "$T/boot/lamina/lamina.dtb"
cp -r --no-preserve=ownership "$W/fw/." "$T/usr/lib/firmware/"
cat >"$T/etc/fstab" <<F
UUID=$(blkid -s UUID -o value "${L}p2") / ext4 defaults,noatime,commit=30,errors=remount-ro 0 1
UUID=$(blkid -s UUID -o value "${L}p1") /boot/efi vfat umask=0077 0 1
F
echo lamina >"$T/etc/hostname"; printf '127.0.0.1 localhost\n127.0.1.1 lamina\n::1 localhost ip6-localhost ip6-loopback\n' >"$T/etc/hosts"
c locale-gen "$LOCALE" en_US.UTF-8 >/dev/null; echo "LANG=$LOCALE" >"$T/etc/default/locale"; cp "$T/etc/default/locale" "$T/etc/locale.conf" 2>/dev/null || true
ln -sf "/usr/share/zoneinfo/$ZONE" "$T/etc/localtime"; echo "$ZONE" >"$T/etc/timezone"
printf 'XKBMODEL="pc105"\nXKBLAYOUT="%s"\nXKBVARIANT=""\nXKBOPTIONS=""\nBACKSPACE="guess"\n' "$KEYMAP" >"$T/etc/default/keyboard"

# --- services and boot --------------------------------------------------------
c systemctl enable lamina-display lamina-remoteproc lamina-clock lamina-clock-save.timer lamina-speed lamina-bluetooth lamina-grow lamina-firstboot rmtfs tqftpserv NetworkManager bluetooth systemd-resolved zramswap lightdm
# Suspend is untested. Nothing may update firmware behind our back. Not a cloud machine.
c systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target systemd-networkd-wait-online.service \
    NetworkManager-wait-online.service fwupd.service fwupd-refresh.timer secureboot-db.service
mkdir -p "$T/etc/cloud"; touch "$T/etc/cloud/cloud-init.disabled"
c systemctl set-default graphical.target
chmod -x "$T"/etc/grub.d/10_linux "$T"/etc/grub.d/20_* 2>/dev/null || true
c update-initramfs -u -k all
c grub-install --target=arm64-efi --efi-directory=/boot/efi --bootloader-id=ubuntu --removable --no-nvram --no-uefi-secure-boot --recheck
c update-grub
grep -q 'devicetree /boot/lamina/lamina.dtb' "$T/boot/grub/grub.cfg" || die "boot menu is incomplete"
[ -z "$(c dpkg --audit)" ] || die "unfinished packages"

# --- close the image ----------------------------------------------------------
c apt-get clean
for d in var/lib/apt/lists tmp var/tmp var/log/apt var/log/journal; do
    [ ! -d "${T:?}/$d" ] || find "${T:?}/$d" -xdev -mindepth 1 -delete
done
rm -f "${T:?}/usr/sbin/policy-rc.d" "${T:?}/var/lib/systemd/random-seed" "${T:?}/etc/resolv.conf" "${T:?}/root/.bash_history" "${T:?}"/etc/ssh/ssh_host_*
ln -s ../run/systemd/resolve/stub-resolv.conf "$T/etc/resolv.conf"
: >"$T/etc/machine-id"; mkdir -p "$T/var/lib/dbus" "$T/var/log/journal"; ln -sf /etc/machine-id "$T/var/lib/dbus/machine-id"
sync; fstrim "$T" || true; P=${L}p2; for m in dev/pts dev proc sys boot/efi ''; do umount "$T/$m"; done
e2fsck -fp "$P" || [ $? = 1 ]; losetup -d "$L"; L=; trap - EXIT ERR
rm -r --one-file-system "${W:?}/fw"; rmdir "$T" "$W"; sgdisk -v "$OUT"
echo "DONE: $OUT"; echo "Do not share this image: it contains Qualcomm firmware from your Windows."
