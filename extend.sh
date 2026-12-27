#!/bin/bash
set -euo pipefail

INPUT="${1:?Input ISO required}"
OUTPUT="${2:?Output ISO required}"
shift 2

[ "$#" -gt 0 ] || set -- iwd iwd-openrc dbus-openrc

# Detect version and architecture from ISO filename
if [[ "${INPUT##*/}" =~ -([0-9]+\.[0-9]+)\.[0-9]+-([a-zA-Z0-9_]+)\.iso$ ]]; then
    VERSION="v${BASH_REMATCH[1]}"
    ARCH="${BASH_REMATCH[2]}"
else
    echo "Cannot detect Alpine version or architecture" >&2
    exit 1
fi

MIRROR="https://dl-cdn.alpinelinux.org/alpine"
KEYS="/usr/share/distribution-gpg-keys/alpine-linux"

[ -f "$INPUT" ]
[ ! -e "$OUTPUT" ]
[ -d "$KEYS" ]

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/apks"

echo "Alpine release: $VERSION"
echo "Architecture:   $ARCH"

# Use modern APK v3 repository indexes
cat > "$TMP/repositories" <<EOF
v3 $MIRROR/$VERSION/main
v3 $MIRROR/$VERSION/community
EOF

# Download packages using Fedora's Alpine signing keys
if ! apk \
    --arch "$ARCH" \
    --keys-dir "$KEYS" \
    --repositories-file "$TMP/repositories" \
    --no-cache \
    fetch --recursive --output "$TMP/apks" "$@"
then
    echo "APK download failed. Aborting." >&2
    exit 1
fi

# Make sure packages were actually downloaded
if ! compgen -G "$TMP/apks/*.apk" > /dev/null; then
    echo "No APK packages downloaded. Aborting." >&2
    exit 1
fi

echo "Downloaded packages:"
ls -lh "$TMP/apks"

# Repack ISO
xorriso \
    -indev "$INPUT" \
    -outdev "$OUTPUT" \
    -map "$TMP/apks" /extra-apks \
    -boot_image any replay \
    -compliance no_emul_toc \
    -padding included

sha256sum "$OUTPUT"
cat << EOF
apk add --no-network /media/cdrom/extra-apks/*.apk

rc-service dbus start
rc-service iwd start

iwctl

/etc/iwd/main.conf
[General]
EnableNetworkConfiguration=true

[Network]
NameResolvingService=resolvconf


iwctl device list
iwctl station wlan0 scan
iwctl station wlan0 get-networks
iwctl station wlan0 connect "MyWiFi"


lsblk
sudo dd if=alpine-extend.iso of=/dev/sdb bs=4M status=progress conv=fsync

EOF
