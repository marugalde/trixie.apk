#!/bin/sh

set -eu

if [ "$#" -ne 2 ]; then
    echo "Usage: $0 FULL_IMAGE.tar.xz LIGHT_IMAGE.tar.xz" >&2
    exit 2
fi

if [ "$(id -u)" -ne 0 ]; then
    echo "Run this script as root so tar can preserve the image's owners." >&2
    exit 1
fi

source_image=$(readlink -f "$1")
[ -f "$source_image" ] || { echo "Image not found: $1" >&2; exit 1; }

output_dir=$(dirname "$2")
mkdir -p "$output_dir"
output_dir=$(cd "$output_dir" && pwd)
output="${output_dir}/$(basename "$2")"
[ "$source_image" != "$output" ] || { echo "Input and output must be different files." >&2; exit 1; }

case "$(basename "$output")" in
    trixie-lite.tar.xz|trixie32-lite.tar.xz) ;;
    *) echo "Output must be trixie-lite.tar.xz or trixie32-lite.tar.xz." >&2; exit 1 ;;
esac

work=$(mktemp -d "${TMPDIR:-/tmp}/trixie-lite.XXXXXX")
temporary_output=$(mktemp "${output}.tmp.XXXXXX")
trap 'rm -rf "$work"; rm -f "$temporary_output"' 0
trap 'exit 1' HUP INT TERM

rootfs="${work}/rootfs"
mkdir -p "$rootfs"
tar --numeric-owner -xJpf "$source_image" -C "$rootfs"
[ -f "$rootfs/var/lib/dpkg/status" ] || {
    echo "The input is not a Debian root filesystem image." >&2
    exit 1
}

architecture=$(chroot "$rootfs" dpkg --print-architecture)
case "${architecture}:$(basename "$output")" in
    arm64:trixie-lite.tar.xz|armhf:trixie32-lite.tar.xz) ;;
    *) echo "Image architecture ${architecture} does not match $(basename "$output")." >&2; exit 1 ;;
esac

for package in openssh-server trixie-init; do
    status=$(chroot "$rootfs" dpkg-query -W -f='${db:Status-Status}' "$package" 2>/dev/null || true)
    [ "$status" = installed ] || {
        echo "The source image must have ${package} installed." >&2
        exit 1
    }
done
[ -x "$rootfs/usr/sbin/sshd" ] || {
    echo "The source image has no OpenSSH server executable." >&2
    exit 1
}
[ -x "$rootfs/usr/bin/apt-mark" ] || {
    echo "The source image has no apt-mark command." >&2
    exit 1
}
chroot "$rootfs" apt-mark manual openssh-server trixie-init >/dev/null
[ ! -e "$rootfs/usr/sbin/policy-rc.d" ] || {
    echo "The source image already has usr/sbin/policy-rc.d; refusing to replace it." >&2
    exit 1
}

mkdir -p "$rootfs/usr/sbin"
printf '#!/bin/sh\nexit 101\n' > "$rootfs/usr/sbin/policy-rc.d"
chmod 755 "$rootfs/usr/sbin/policy-rc.d"

excluded='^(task-xfce-desktop|xfce4($|-)|xfwm4$|xfdesktop4$|libxfce4.*|libxfce.*|libthunar.*|libgarcon.*|libexo.*|thunar($|-)|xrdp($|-)|xorgxrdp$|xserver-xorg.*|xserver-common$|xorg($|-)|x11-.*|xinit$|xwayland$|chromium($|-)|qterminal$|qt6ct$|mousepad$|pulseaudio($|-)|pavucontrol$|pihole($|-)|unbound($|-)|samba($|-)|wsdd$|shairport-sync$|nqptp$|avahi-daemon$|avahi-utils$|cron$|nextcloud.*|ncp($|-).*|mariadb.*|mysql.*|nginx.*|apache2.*|lighttpd.*|php.*|nfs-kernel-server$|scrcpy$|trixie-scrcpy$)'
packages=$(chroot "$rootfs" dpkg-query -W -f='${db:Status-Status} ${binary:Package}\n' |
    awk -v excluded="$excluded" '$1 == "installed" { name = $2; sub(/:.*/, "", name); if (name ~ excluded) print $2 }')

if [ -n "$packages" ]; then
    set -- $packages
    chroot "$rootfs" /usr/bin/env DEBIAN_FRONTEND=noninteractive \
        apt-get purge --yes --no-install-recommends "$@"
fi
chroot "$rootfs" /usr/bin/env DEBIAN_FRONTEND=noninteractive apt-get autoremove --purge --yes
chroot "$rootfs" apt-get clean

for path in \
    etc/pihole \
    etc/.pihole \
    var/lib/pihole \
    var/log/pihole \
    var/cache/pihole \
    usr/local/bin/pihole \
    usr/local/bin/pihole-FTL \
    usr/bin/pihole-FTL \
    etc/xrdp \
    var/tmp/pihole-update \
    etc/apt/sources.list.d/pihole.list \
    etc/apt/sources.list.d/pihole.sources \
    usr/share/keyrings/pihole-archive-keyring.gpg
do
    rm -rf "$rootfs/$path"
done

for unit in \
    pihole-FTL.service \
    xrdp.service \
    xrdp-sesman.service \
    shairport-sync.service \
    unbound.service \
    avahi-daemon.service \
    avahi-daemon.socket \
    android-mdns.service \
    android-pulseaudio.service \
    cron.service \
    nqptp.service \
    nextcloudpi-mdns.service
do
    rm -f "$rootfs/etc/systemd/system/$unit"
    rm -f "$rootfs/etc/systemd/system/multi-user.target.wants/$unit"
done

rm -f "$rootfs/usr/sbin/policy-rc.d"

[ -x "$rootfs/usr/sbin/sshd" ] || {
    echo "OpenSSH was removed while purging optional packages." >&2
    exit 1
}

remaining=$(chroot "$rootfs" dpkg-query -W -f='${db:Status-Status} ${binary:Package}\n' |
    awk -v excluded="$excluded" '$1 == "installed" { name = $2; sub(/:.*/, "", name); if (name ~ excluded) print $2 }')
[ -z "$remaining" ] || {
    echo "Excluded packages remain installed:${remaining}" >&2
    exit 1
}

if [ -f "$rootfs/usr/lib/systemd/system/ssh.service" ]; then
    ssh_unit=/usr/lib/systemd/system/ssh.service
elif [ -f "$rootfs/lib/systemd/system/ssh.service" ]; then
    ssh_unit=/lib/systemd/system/ssh.service
else
    echo "The source image has no SSH service unit." >&2
    exit 1
fi
mkdir -p "$rootfs/etc/systemd/system/multi-user.target.wants"
ln -sfn "$ssh_unit" "$rootfs/etc/systemd/system/multi-user.target.wants/ssh.service"

mkdir -p "$(dirname "$output")"
tar --numeric-owner -cJpf "$temporary_output" -C "$rootfs" .
mv -f "$temporary_output" "$output"
sha256sum "$output"
echo "Created ${output}"
