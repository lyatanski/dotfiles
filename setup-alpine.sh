#!/bin/sh
# Experimental dual-root Alpine installer, x86_64 UEFI / NVMe.
# Target: Alpine 3.25.x Standard live ISO; online installation only.
# Run only from a disposable VM first. This is not a plausible-deniability system.
# It installs two independently encrypted ext4 roots with one public EFI
# partition. Do not mount the other root in either running installation.
# The shared kernel is pinned in BOTH APK worlds. See the maintenance notes at
# the bottom before changing it. The EFI partition is not auto-mounted.
# No Secure Boot support, no TPM unlock, no hibernation, no swap, no Wi-Fi
# configuration, no disk erasure until exact interactive confirmation.
# US keyboard layout during early boot. Use strong, distinct ASCII phrases.
set +x
set -eu
umask 077
export PATH=/sbin:/bin:/usr/sbin:/usr/bin
export LC_ALL=C

die() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }
say() { printf '\n%s\n' "$*"; }
ask() { printf '%s' "$1" >&2; IFS= read -r ANSWER </dev/tty || die "Input cancelled"; }
usage() {
    cat <<'HELP'
Usage: sh setup-alpine.sh [--help]
       sh setup-alpine.sh --plan

Run as root, from an Alpine 3.25.x x86_64 Standard ISO booted in UEFI mode.
Requires internet and a wired network (or manually configured networking).
--plan prints the proposed layout without writing anything.
Normal mode asks for the NVMe disk, decoy size, passwords and exact erase
confirmation. All existing data on the selected disk will be lost.
Secure Boot is not supported. Partitioning is NOT a secure SSD sanitize.
Test in an NVMe/UEFI VM before real use.
HELP
}
case "${1:-}" in
    --help|-h) usage; exit 0 ;;
    --plan) printf '%s\n' "GPT: 1 GiB FAT32 EFI partition + selected-size LUKS2/ext4 root + remaining LUKS2/ext4 root." "No swap; one shared linux-lts kernel and password-selecting initramfs." "No writes performed."; exit 0 ;;
    "") ;;
    *) usage >&2; exit 2 ;;
esac
[ "$#" -eq 0 ] || die "Unexpected arguments"
[ "$(id -u)" -eq 0 ] || die "Run as root"
[ -t 0 ] && [ -t 1 ] || die "An interactive console is required"
[ -r /etc/alpine-release ] || die "Not running Alpine Linux"
case "$(cat /etc/alpine-release)" in 3.25.*) ;; *) die "Use Alpine 3.25.x live ISO; this script does not mix release branches" ;; esac
[ "$(uname -m)" = x86_64 ] || die "x86_64 only"
[ -d /sys/firmware/efi ] || die "Boot the ISO in UEFI mode"
[ ! -r /sys/firmware/efi/fw_platform_size ] || [ "$(cat /sys/firmware/efi/fw_platform_size)" = 64 ] || die "64-bit UEFI required"
# Refuse an ordinary installed system; Standard ISO boots from tmpfs.
case "$(awk '$2=="/" {print $3; exit}' /proc/mounts)" in tmpfs|rootfs|ramfs) ;; *) die "Expected a diskless Alpine live system (RAM root)" ;; esac
for v in /sys/firmware/efi/efivars/SecureBoot-*; do
    [ -r "$v" ] || continue
    sb=$(od -An -tu1 -j4 -N1 "$v" | tr -d '[:space:]')
    [ "$sb" != 1 ] || die "Secure Boot is enabled; this unsigned boot image cannot be used"
done
say "EXPERIMENTAL: NOT a hidden-volume or forensic-deniability solution."
say "Back up everything. Test both boot passwords on a VM first."
ask "Type I UNDERSTAND to proceed (or Ctrl-C to stop): "
[ "$ANSWER" = "I UNDERSTAND" ] || die "Cancelled. Test this installer in an NVMe UEFI VM first."

# Prepare trusted release repositories and networking, before touching disks.
REPO=https://dl-cdn.alpinelinux.org/alpine/v3.25/main
say "Checking Alpine package repository..."
if ! apk --repositories-file /dev/null --repository "$REPO" update; then
    say "Configure internet access with setup-interfaces (wired DHCP recommended)."
    setup-interfaces
    rc-service networking restart || die "Network setup failed"
    apk --repositories-file /dev/null --repository "$REPO" update || die "Cannot reach Alpine repositories"
fi
# No --allow-untrusted; packages remain signature-verified.
apk --repositories-file /dev/null --repository "$REPO" add parted dosfstools e2fsprogs cryptsetup util-linux blkid grub grub-efi efibootmgr || die "Could not install live tools"
for cmd in parted partprobe lsblk blkid wipefs cryptsetup mkfs.vfat mkfs.ext4 grub-install grub-script-check efibootmgr cpio mountpoint; do
    command -v "$cmd" >/dev/null || die "Missing required tool: $cmd"
done

say "Available disks (check MODEL and SERIAL carefully):"
lsblk -d -o NAME,SIZE,MODEL,SERIAL,TYPE,TRAN
ask "Enter full NVMe disk path, e.g. /dev/nvme0n1 (not a partition): "
DISK="$ANSWER"
printf '%s\n' "$DISK" | grep -Eq '^/dev/nvme[0-9]+n[0-9]+$' || die "Expected a whole NVMe namespace"
[ -b "$DISK" ] || die "Not a block device"

check_disk_safe() {
    [ "$(lsblk -dnro TYPE "$DISK")" = disk ] || die "Not a whole disk"
    [ "$(lsblk -dnro RO "$DISK")" = 0 ] || die "Disk is read-only"
    mounts=$(lsblk -nrpo MOUNTPOINTS "$DISK") || die "Cannot inspect mountpoints"
    [ -z "$(printf '%s' "$mounts" | tr -d '[:space:]')" ] || die "Disk or descendant is mounted or in use as swap"
    types=$(lsblk -nrpo TYPE "$DISK") || die "Cannot inspect disk topology"
    if printf '%s\n' "$types" | grep -Ev '^(disk|part)$' | grep -q .; then
        die "Disk has active encrypted, LVM, RAID or other stacked devices"
    fi
    for node in $(lsblk -nrpo NAME "$DISK"); do
        # Reject any sysfs holder even when lsblk omits it.
        for holder in "/sys/class/block/${node##*/}/holders/"*; do
            [ ! -e "$holder" ] || die "Device has an active holder: $node"
        done
        # Also compare swap sources by device path.
        if awk 'NR>1 {print $1}' /proc/swaps | grep -Fxq "$node"; then
            die "Active swap on $node"
        fi
    done
}
check_disk_safe
DISK_BYTES=$(lsblk -bdnro SIZE "$DISK")
case "$DISK_BYTES" in ''|*[!0-9]*) die "Cannot read disk size" ;; esac
TOTAL_MIB=$((DISK_BYTES / 1048576))
[ "$TOTAL_MIB" -ge 33000 ] || die "Need at least about 33 GiB (16 GiB per OS plus EFI)"
MAX_GIB=$(((TOTAL_MIB - 1025 - 16384 - 32) / 1024))
say "Proposed partitioning: 1 GiB EFI + a decoy root + the remaining private root."
ask "Decoy root size in GiB (integer 16-$MAX_GIB): "
DECOY_GIB="$ANSWER"
printf '%s\n' "$DECOY_GIB" | grep -Eq '^[1-9][0-9]{0,7}$' || die "Invalid integer"
[ "$DECOY_GIB" -ge 16 ] && [ "$DECOY_GIB" -le "$MAX_GIB" ] || die "Decoy size outside permitted range"
DECOY_END=$((1025 + DECOY_GIB * 1024))
PRIVATE_GIB=$(((TOTAL_MIB - DECOY_END - 32) / 1024))
say "Optional installed-network configuration (same interface in both systems)."
ip -brief link || ip link
ask "Wired DHCP interface name (e.g. eth0), or Enter for no network: "
NIC="$ANSWER"
if [ -n "$NIC" ]; then
    printf '%s\n' "$NIC" | grep -Eq '^[A-Za-z0-9_.-]+$' || die "Invalid interface name"
    [ "$NIC" != lo ] && [ -d "/sys/class/net/$NIC" ] || die "Interface not found"
fi
ask "Hostname for both systems [alpine]: "
HOST="${ANSWER:-alpine}"
printf '%s\n' "$HOST" | grep -Eq '^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$' || die "Invalid hostname"

TTY_STATE=$(stty -g </dev/tty)
WORK=$(mktemp -d /mnt/dual-alpine.XXXXXX)
A="$WORK/a"; B="$WORK/b"; ESP="$WORK/esp"
MAP_A=dual-install-a; MAP_B=dual-install-b
[ ! -e "/dev/mapper/$MAP_A" ] && [ ! -e "/dev/mapper/$MAP_B" ] || die "Installer mapper names already in use"
mkdir -p "$A" "$B" "$ESP"
OPEN_A=0; OPEN_B=0; COMPLETE=0
cleanup() {
    rc=$?
    trap - EXIT INT TERM HUP
    set +e
    stty "$TTY_STATE" </dev/tty 2>/dev/null
    unset SECRET P1 P2 CONFIRM
    sync
    for root in "$B" "$A"; do
        for mp in "$root/dev/pts" "$root/dev" "$root/proc" "$root/sys" "$root"; do
            if mountpoint -q "$mp"; then umount "$mp" || rc=1; fi
        done
    done
    if mountpoint -q "$ESP"; then umount "$ESP" || rc=1; fi
    [ "$OPEN_B" -eq 0 ] || cryptsetup close "$MAP_B" || rc=1
    [ "$OPEN_A" -eq 0 ] || cryptsetup close "$MAP_A" || rc=1
    if [ -d "$WORK/cache" ]; then rm -f "$WORK/cache/"*.apk; rmdir "$WORK/cache" 2>/dev/null; fi
    rm -f "$WORK/initramfs-list"
    rmdir "$B" "$A" "$ESP" "$WORK" 2>/dev/null || true
    if [ "$COMPLETE" -ne 1 ]; then
        printf '\nInstallation stopped; if erasure began, the selected disk may now be incomplete. Do not reboot expecting a working system.\n' >&2
    fi
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

read_secret() {
    printf '%s' "$1" >&2
    stty -echo </dev/tty
    if ! IFS= read -r SECRET </dev/tty; then
        stty "$TTY_STATE" </dev/tty
        die "Password input cancelled"
    fi
    stty "$TTY_STATE" </dev/tty
    printf '\n' >&2
    [ "${#SECRET}" -ge 12 ] || die "Use a strong passphrase of at least 12 ASCII characters"
    # Early boot uses US keyboard; allow printable ASCII only.
    if printf '%s' "$SECRET" | grep -q '[^ -~]'; then die "Use printable ASCII only"; fi
}
say "Early boot uses US keyboard layout. Prefer long, distinct ASCII passphrases; avoid layout-dependent symbols."
read_secret "Decoy disk passphrase: "; P1="$SECRET"
read_secret "Confirm decoy disk passphrase: "; [ "$P1" = "$SECRET" ] || die "Decoy passwords differ"
read_secret "Private disk passphrase: "; P2="$SECRET"
read_secret "Confirm private disk passphrase: "; [ "$P2" = "$SECRET" ] || die "Private passwords differ"
unset SECRET
[ "$P1" != "$P2" ] || die "The two disk passphrases MUST be different"

# Identify the exact stable kernel package before irreversible actions.
# Both installations use the same signed repository and exact kernel version.
say "Resolving the shared kernel version..."
CACHE="$WORK/cache"; mkdir "$CACHE"
apk --repositories-file /dev/null --repository "$REPO" fetch --output "$CACHE" linux-lts || die "Package preflight failed"
# Pin precisely the kernel package version from the preflight download.
set -- "$CACHE"/linux-lts-[0-9]*.apk
[ "$#" -eq 1 ] && [ -f "$1" ] || die "Expected exactly one linux-lts package"
KPKG="${1##*/}"; KPKG="${KPKG#linux-lts-}"; KPKG="${KPKG%.apk}"
printf '%s\n' "$KPKG" | grep -Eq '^[A-Za-z0-9._+-]+$' || die "Unexpected kernel package version"
rm -f "$CACHE"/*.apk
rmdir "$CACHE"
say "Kernel package: linux-lts=$KPKG (both installations must use this exact build)"
apk --repositories-file /dev/null --repository "$REPO" add --simulate alpine-base "linux-lts=$KPKG" mkinitfs cryptsetup blkid e2fsprogs ca-certificates ifupdown-ng || die "Target package resolution failed"
say "FINAL REVIEW:"
lsblk -o NAME,SIZE,MODEL,SERIAL,TYPE,MOUNTPOINTS "$DISK"
printf 'EFI: 1 GiB\nDecoy: %s GiB\nPrivate: approximately %s GiB\n' "$DECOY_GIB" "$PRIVATE_GIB"
printf 'WARNING: ALL existing partitions and data on %s will be erased.\n' "$DISK"
ask "To authorize erasure, type ERASE $DISK exactly: "
[ "$ANSWER" = "ERASE $DISK" ] || die "No erasure authorized"
check_disk_safe

say "Partitioning the selected NVMe disk..."
parted -s "$DISK" mklabel gpt \
    mkpart ESP fat32 1MiB 1025MiB set 1 esp on \
    mkpart root-a ext4 1025MiB "${DECOY_END}MiB" \
    mkpart root-b ext4 "${DECOY_END}MiB" 100%
partprobe "$DISK"
P_EFI="${DISK}p1"; P_A="${DISK}p2"; P_B="${DISK}p3"
for i in 1 2 3 4 5 6 7 8 9 10; do
    mdev -s
    if [ -b "$P_EFI" ] && [ -b "$P_A" ] && [ -b "$P_B" ]; then break; fi
    sleep 1
done
for p in "$P_EFI" "$P_A" "$P_B"; do
    [ -b "$p" ] || die "Partition not visible: $p"
    [ "$(lsblk -dnro PKNAME "$p")" = "${DISK##*/}" ] || die "Unexpected partition parent"
    wipefs -a "$p"
done
mkfs.vfat -F 32 -n ALPINE "$P_EFI"
# Passphrases are passed via a pipe, never command-line arguments or disk files.
# Formatting and opening both containers is deliberately explicit.
say "Creating two independent LUKS2 containers..."
printf '%s' "$P1" | cryptsetup luksFormat --type luks2 --pbkdf argon2id --batch-mode --key-file - "$P_A"
printf '%s' "$P2" | cryptsetup luksFormat --type luks2 --pbkdf argon2id --batch-mode --key-file - "$P_B"
printf '%s' "$P1" | cryptsetup open --key-file - "$P_A" "$MAP_A"
OPEN_A=1
printf '%s' "$P2" | cryptsetup open --key-file - "$P_B" "$MAP_B"
OPEN_B=1
unset P1 P2
UUID_A=$(cryptsetup luksUUID "$P_A")
UUID_B=$(cryptsetup luksUUID "$P_B")
[ "$UUID_A" != "$UUID_B" ] || die "Duplicate LUKS UUIDs"
for u in "$UUID_A" "$UUID_B"; do
    printf '%s\n' "$u" | grep -Eq '^[0-9a-fA-F-]{36}$' || die "Invalid LUKS UUID"
done
mkfs.ext4 -F "/dev/mapper/$MAP_A"
mkfs.ext4 -F "/dev/mapper/$MAP_B"
mount "/dev/mapper/$MAP_A" "$A"
mount "/dev/mapper/$MAP_B" "$B"
mount "$P_EFI" "$ESP"

install_root() {
    target="$1"
    name="$2"
    say "Installing $name Alpine root..."
    umask 022
    mkdir -p "$target/etc/apk/keys" "$target/dev" "$target/proc" "$target/sys" "$target/boot" "$target/etc/ssl/certs"
    if [ -r /etc/ssl/certs/ca-certificates.crt ]; then cp -L /etc/ssl/certs/ca-certificates.crt "$target/etc/ssl/certs/ca-certificates.crt"; fi
    cp /etc/apk/keys/* "$target/etc/apk/keys/"
    printf '%s\n' "$REPO" > "$target/etc/apk/repositories"
    cp -L /etc/resolv.conf "$target/etc/resolv.conf"
    mount --bind /dev "$target/dev"
    mount --bind /dev/pts "$target/dev/pts"
    mount -t proc proc "$target/proc"
    mount -t sysfs sysfs "$target/sys"
    # Exact same kernel package in each APK world. No disk bootloader hooks
    # will see the EFI partition mounted here; /boot is within each root.
    apk --root "$target" --initdb add alpine-base "linux-lts=$KPKG" mkinitfs cryptsetup blkid e2fsprogs ca-certificates ifupdown-ng
    # Keep kernel version constraint to prevent uncoordinated upgrades.
    grep -Fxq "linux-lts=$KPKG" "$target/etc/apk/world" || die "Kernel version is not pinned in APK world"
    printf '%s\n' "$HOST" > "$target/etc/hostname"
    printf '127.0.0.1 localhost %s\n::1 localhost\n' "$HOST" > "$target/etc/hosts"
    cat > "$target/etc/fstab" <<'FSTAB'
/dev/mapper/root / ext4 defaults 0 1
tmpfs /tmp tmpfs nosuid,nodev 0 0
FSTAB
    cat > "$target/etc/network/interfaces" <<'NET'
auto lo
iface lo inet loopback
NET
    if [ -n "$NIC" ]; then
        printf '\nauto %s\niface %s inet dhcp\n' "$NIC" "$NIC" >> "$target/etc/network/interfaces"
    fi
    # Initialize the OpenRC runlevels as in a normal system installation.
    for service in devfs dmesg mdev hwdrivers; do
        [ ! -x "$target/etc/init.d/$service" ] || chroot "$target" rc-update add "$service" sysinit
    done
    for service in modules sysctl hostname bootmisc syslog hwclock root fsck; do
        [ ! -x "$target/etc/init.d/$service" ] || chroot "$target" rc-update add "$service" boot
    done
    for service in killprocs mount-ro savecache; do
        [ ! -x "$target/etc/init.d/$service" ] || chroot "$target" rc-update add "$service" shutdown
    done
    for service in local networking; do
        [ ! -x "$target/etc/init.d/$service" ] || chroot "$target" rc-update add "$service" default
    done
    [ ! -x "$target/etc/init.d/localmount" ] || chroot "$target" rc-update add localmount boot
    say "Set a separate root LOGIN password for the $name installation."
    chroot "$target" passwd root || die "Root login password setup failed"
    # Leave EFI unmounted at runtime. No root can accidentally boot a newly
    # generated kernel that the other root does not support.
    mkdir -p "$target/etc/dual-boot"
    cat > "$target/etc/dual-boot/README" <<'NOTE'
Both Alpine installations share one EFI kernel and custom initramfs.
DO NOT independently upgrade linux-lts, remove its exact APK world
constraint, or copy a new kernel to EFI from only one installation.
The exact kernel pin prevents uncoordinated module upgrades, but also
requires manual coordinated security maintenance. Update both roots from
trusted rescue media, confirm identical kernel packages and modules,
rebuild the custom initramfs and publish the matching kernel/initramfs
pair to EFI. Keep a known-good backup and test both boot passwords.
The EFI partition is deliberately not auto-mounted.
The two encrypted partitions are visible. This is not a hidden volume.
NOTE
    umask 077
}
install_root "$A" decoy
install_root "$B" private

# Find and compare both installed kernel module versions.
set -- "$A"/lib/modules/*
[ "$#" -eq 1 ] && [ -d "$1" ] || die "Unexpected kernel module layout in decoy root"
KVER="${1##*/}"
[ -d "$B/lib/modules/$KVER" ] || die "Installed module versions do not match"
[ -s "$A/boot/vmlinuz-lts" ] && [ -s "$B/boot/vmlinuz-lts" ] || die "Missing installed kernels"
cmp -s "$A/boot/vmlinuz-lts" "$B/boot/vmlinuz-lts" || die "Kernel binaries differ"

# Build a purpose-specific early init. It uses standard mkinitfs features,
# plus explicit inclusion of cryptsetup and util-linux blkid (and their libs).
# The UUIDs below identify the encrypted containers; they are NOT secrets.
say "Preparing the shared password-selecting initramfs..."
# Use actual installed paths and put them before early init code.
CRYPT_PATH=$(chroot "$A" /bin/sh -c 'command -v cryptsetup')
BLKID_PATH=$(chroot "$A" /bin/sh -c 'command -v blkid')
MODPROBE_PATH=$(chroot "$A" /bin/sh -c 'command -v modprobe')
for bin in "$CRYPT_PATH" "$BLKID_PATH" "$MODPROBE_PATH"; do
    case "$bin" in /*) ;; *) die "Missing early boot executable" ;; esac
    [ -x "$A$bin" ] || die "Missing binary $bin"
done
# Ensure util-linux blkid, not the limited BusyBox applet.
chroot "$A" "$BLKID_PATH" --help | grep -q -- '--uuid' || die "Expected util-linux blkid with UUID lookup"
cat > "$A/etc/dual-boot/init" <<INIT_HEADER
#!/bin/sh
UUID_A='$UUID_A'
UUID_B='$UUID_B'
CRYPTSETUP='$CRYPT_PATH'
BLKID='$BLKID_PATH'
MODPROBE='$MODPROBE_PATH'
INIT_HEADER
cat >> "$A/etc/dual-boot/init" <<'EARLY_INIT'
# PID 1; BusyBox ash. No tracing or passphrase persistence.
set +x
PATH=/sbin:/bin:/usr/sbin:/usr/bin
export PATH
BB=/bin/busybox
fail() {
    printf '\nBoot failed: %s\nReboot with trusted rescue media.\n' "$*"
    while :; do "$BB" sleep 60; done
}
"$BB" mkdir -p /proc /sys /dev /run /newroot
"$BB" mount -t proc proc /proc || fail "proc"
"$BB" mount -t sysfs sysfs /sys || fail "sysfs"
"$BB" mount -t devtmpfs devtmpfs /dev || fail "devtmpfs"
exec </dev/console >/dev/console 2>&1
"$BB" mount -t tmpfs -o mode=0755 tmpfs /run || fail "run"
"$BB" mkdir -p /run/cryptsetup /dev/mapper
# Modules that are built into the kernel need no modprobe. Missing optional
# modules are tolerated; actual disk/mapper/mount availability is checked.
for m in vmd nvme dm_mod dm_crypt ext4 xhci_pci xhci_hcd ehci_pci usbhid hid_generic i8042 atkbd; do
    "$MODPROBE" "$m" 2>/dev/null || true
done
"$BB" mdev -s
# Resolve by LUKS UUID rather than the NVMe controller numbering.
ADEV=""; BDEV=""; count=0
while [ "$count" -lt 30 ]; do
    ADEV=$("$BLKID" -c /dev/null -U "$UUID_A" 2>/dev/null) || ADEV=""
    BDEV=$("$BLKID" -c /dev/null -U "$UUID_B" 2>/dev/null) || BDEV=""
    if [ -b "$ADEV" ] && [ -b "$BDEV" ] && [ "$ADEV" != "$BDEV" ]; then break; fi
    "$BB" sleep 1
    "$BB" mdev -s
    count=$((count+1))
done
[ -b "$ADEV" ] && [ -b "$BDEV" ] && [ "$ADEV" != "$BDEV" ] || fail "Encrypted roots not found"
tty_state=$("$BB" stty -g) || fail "Console is not interactive"
while :; do
    printf 'Enter disk passphrase: '
    "$BB" stty -echo || fail "Could not disable password echo"
    if ! IFS= read -r password; then
        "$BB" stty "$tty_state"
        printf '\n'
        continue
    fi
    "$BB" stty "$tty_state"
    printf '\n'
    # Never use the passphrase as a process argument. No newline is appended.
    # Both roots use the same mapper name, but only one is ever opened.
    # A wrong password never boots anything and never destroys any data.
    if [ -n "$password" ]; then
        if printf '%s' "$password" | "$CRYPTSETUP" open --key-file - "$ADEV" root 2>/dev/null; then
            unset password
            break
        fi
        if printf '%s' "$password" | "$CRYPTSETUP" open --key-file - "$BDEV" root 2>/dev/null; then
            unset password
            break
        fi
    fi
    unset password
    printf 'Unlock failed. Try again.\n'
    "$BB" sleep 1
done
"$BB" mdev -s
[ -b /dev/mapper/root ] || fail "Mapper missing"
"$BB" mount -t ext4 -o ro /dev/mapper/root /newroot || fail "Root mount"
[ -x /newroot/sbin/init ] || fail "Alpine init missing"
for fs in dev proc sys run; do
    "$BB" mkdir -p "/newroot/$fs"
    "$BB" mount --move "/$fs" "/newroot/$fs" || fail "Moving $fs"
done
exec "$BB" switch_root /newroot /sbin/init
fail "switch_root"
EARLY_INIT
chmod 700 "$A/etc/dual-boot/init"
# These are ordinary mkinitfs feature files. mkinitfs includes ELF dependencies.
mkdir -p "$A/etc/mkinitfs/features.d"
printf '%s\n' "$CRYPT_PATH" "$BLKID_PATH" "$MODPROBE_PATH" > "$A/etc/mkinitfs/features.d/dual-select.files"
# Module paths are relative to /lib/modules/<kernel>. Include VMD if supplied;
# standard nvme, usb, cryptsetup and ext4 features supply remaining dependencies.
cat > "$A/etc/mkinitfs/features.d/dual-select.modules" <<'MODS'
kernel/drivers/pci/controller/vmd.ko*
kernel/drivers/input/keyboard/atkbd.ko*
kernel/drivers/input/serio/i8042.ko*
MODS
FEATURES="base nvme ext4 cryptsetup usb kms dual-select"
# Verify required standard features are present in this release before building.
for f in base nvme ext4 cryptsetup usb kms; do
    if [ ! -f "$A/etc/mkinitfs/features.d/$f.files" ] && [ ! -f "$A/etc/mkinitfs/features.d/$f.modules" ]; then
        die "mkinitfs feature not found: $f"
    fi
done
cp "$A/etc/dual-boot/init" "$B/etc/dual-boot/init"
mkdir -p "$B/etc/mkinitfs/features.d"
cp "$A/etc/mkinitfs/features.d/dual-select."* "$B/etc/mkinitfs/features.d/"
chroot "$A" /bin/sh -n /etc/dual-boot/init
for app in mount mkdir mdev stty sleep switch_root; do
    chroot "$A" /bin/busybox --list | grep -Fxq "$app" || die "BusyBox lacks required applet: $app"
done
chroot "$A" mkinitfs -F "$FEATURES" -C gzip -i /etc/dual-boot/init -o /boot/initramfs-dual "$KVER"
[ -s "$A/boot/initramfs-dual" ] || die "Custom initramfs was not generated"
# Structural validation of the initramfs, not a substitute for boot testing.
gzip -t "$A/boot/initramfs-dual"
gzip -dc "$A/boot/initramfs-dual" | cpio -it > "$WORK/initramfs-list"
# Alpine initramfs can be usr-merged (bin/sbin are symlinks).
sed -i 's|^\./||' "$WORK/initramfs-list"
archive_has() { grep -Fxq "$1" "$WORK/initramfs-list"; }
for member in init bin/busybox "${CRYPT_PATH#/}" "${BLKID_PATH#/}" "${MODPROBE_PATH#/}"; do
    if archive_has "$member"; then continue; fi
    case "$member" in
        bin/*) archive_has bin && archive_has "usr/$member" || die "Initramfs lacks $member" ;;
        sbin/*) archive_has sbin && archive_has "usr/$member" || die "Initramfs lacks $member" ;;
        *) die "Initramfs lacks $member" ;;
    esac
done
rm -f "$WORK/initramfs-list"

say "Installing the shared UEFI bootloader..."
cp "$A/boot/vmlinuz-lts" "$ESP/vmlinuz-lts"
cp "$A/boot/initramfs-dual" "$ESP/initramfs-dual"
cmp -s "$A/boot/vmlinuz-lts" "$ESP/vmlinuz-lts" || die "EFI kernel copy verification failed"
cmp -s "$A/boot/initramfs-dual" "$ESP/initramfs-dual" || die "EFI initramfs copy verification failed"
grub-install --target=x86_64-efi --efi-directory="$ESP" --boot-directory="$ESP" --removable --no-nvram
mkdir -p "$ESP/grub"
EFI_UUID=$(blkid -s UUID -o value "$P_EFI")
printf '%s\n' "$EFI_UUID" | grep -Eq '^[A-Fa-f0-9]{4}-[A-Fa-f0-9]{4}$' || die "Unexpected EFI UUID"
cat > "$ESP/grub/grub.cfg" <<GRUB
set default=0
set timeout=0
menuentry 'Alpine Linux' {
    search --no-floppy --fs-uuid --set=root $EFI_UUID
    linux /vmlinuz-lts root=/dev/mapper/root rootfstype=ext4 ro quiet
    initrd /initramfs-dual
}
GRUB
grub-script-check "$ESP/grub/grub.cfg"
[ -s "$ESP/EFI/BOOT/BOOTX64.EFI" ] || die "UEFI boot file not present"
# An NVRAM entry is useful on fixed disks; leave all existing entries intact.
# The standard fallback EFI path is also present if the firmware rejects this.
if ! efibootmgr -c -d "$DISK" -p 1 -L "Alpine Linux" -l '\EFI\BOOT\BOOTX64.EFI'; then
    say "WARNING: firmware entry could not be created. Select the NVMe fallback boot file in UEFI."
fi
sync
COMPLETE=1
say "Installation files written successfully. Cleanup will close both encrypted roots."
say "Remove the live USB after shutdown. First test both passwords on reboot."
say "Do not trust this as a duress solution until you verify wrong-password behavior and that only one root is unlocked."
say "Kernel updates MUST be coordinated across both systems; see /etc/dual-boot/README."
# No automatic reboot. Cleanup trap unmounts and closes both containers.
exit 0
