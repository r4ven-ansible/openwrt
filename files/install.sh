#!/bin/bash
set -Eeuo pipefail
umask 077
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

disk=$1 mode=$2 release=$3 wan=$4 device=$5 ip=$6 mask=$7 gateway=$8 dns=$9 admin=${10}
test -f /run/openwrt-ram-rescue
work=$(mktemp -d /tmp/openwrt-install.XXXXXX)
trap 'umount "$work/root" 2>/dev/null || true; umount "$work/boot" 2>/dev/null || true; rm -f "$work"/*.gz "$work/sha256sums" "$work/grub-roots"; rmdir "$work/root" "$work/boot" "$work" 2>/dev/null || true' EXIT
mkdir "$work/root" "$work/boot"
cd "$work"
image="openwrt-${release}-x86-64-generic-ext4-combined"
[[ "$mode" == bios ]] || image+=-efi
image+=.img.gz
mv -- /tmp/openwrt-payload/"$image" /tmp/openwrt-payload/sha256sums .
rmdir /tmp/openwrt-payload
awk -v image="$image" '$2 == image || $2 == "*" image {print; found++} END {exit found != 1}' sha256sums | sha256sum -c - >&2
gzip -t "$image"

lsblk -o NAME,TYPE,SIZE,MOUNTPOINTS "$disk" >&2
[[ $(lsblk -dnro TYPE "$disk") == disk && $(lsblk -dnro RO "$disk") == 0 ]]
[[ -z $(lsblk -nro MOUNTPOINTS "$disk" | tr -d '[:space:]') ]]
[[ $(wc -l < /proc/swaps) == 1 ]]
lsblk -nro TYPE "$disk" | awk '$1 != "disk" && $1 != "part" {exit 1}'
image_bytes=$(gzip -dc "$image" | wc -c)
(( $(blockdev --getsize64 "$disk") > image_bytes ))
gzip -dc "$image" | dd of="$disk" bs=4M conv=fsync
blockdev --flushbufs "$disk"
partprobe "$disk"

# PARTN from lsblk can be empty without udev in the RAM rescue.
part() {
    local entry
    for entry in /sys/class/block/"${disk##*/}"/*/partition; do
        [[ -f "$entry" && $(cat "$entry") == "$1" ]] || continue
        entry=${entry%/partition}
        printf '/dev/%s\n' "${entry##*/}"
        return
    done
    return 1
}
uuid() { blkid -c /dev/null -s PARTUUID -o value "$1"; }
boot=$(part 1) root=$(part 2)
boot_uuid=$(uuid "$boot") root_uuid=$(uuid "$root")
[[ -n "$boot_uuid" && -n "$root_uuid" ]]
if [[ "$mode" == uefi ]]; then
    sgdisk -e "$disk" >&2
    partprobe "$disk"
    sgdisk -v "$disk" | grep -F 'No problems found' >&2
fi
parted --script "$disk" resizepart 2 100%
partprobe "$disk"
[[ $(uuid "$boot") == "$boot_uuid" && $(uuid "$root") == "$root_uuid" ]]
if [[ "$mode" == uefi ]]; then
    sgdisk -v "$disk" | grep -F 'No problems found' >&2
    mount -t vfat -o ro,iocharset=iso8859-1 "$boot" "$work/boot"
else
    mount -o ro "$boot" "$work/boot"
fi
grep -o 'root=PARTUUID=[^[:space:]]*' "$work/boot/boot/grub/grub.cfg" > "$work/grub-roots"
[[ $(sort -u "$work/grub-roots") == "root=PARTUUID=$root_uuid" ]]
rm "$work/grub-roots"
umount "$work/boot"
status=0
e2fsck -fp "$root" >&2 || status=$?
(( status <= 1 ))
resize2fs "$root" >&2
mount -t ext4 "$root" "$work/root"
config="$work/root/etc/config"
grep -Fx "DISTRIB_ID='OpenWrt'" "$work/root/etc/openwrt_release" >&2
cat > "$config/network" <<EOF
config interface 'loopback'
    option device 'lo'
    option proto 'static'
    option ipaddr '127.0.0.1'
    option netmask '255.0.0.0'

config interface 'wan'
    option device '$device'
    option proto '$wan'
EOF
if [[ "$wan" == static ]]; then
    printf "    option ipaddr '%s'\n    option netmask '%s'\n    option gateway '%s'\n" "$ip" "$mask" "$gateway" >> "$config/network"
    IFS=, read -ra servers <<< "$dns"
    printf "    list dns '%s'\n" "${servers[@]}" >> "$config/network"
fi
cat > "$config/firewall" <<EOF
config defaults
    option input 'REJECT'
    option output 'ACCEPT'
    option forward 'REJECT'
    option synflood_protect '1'

config zone
    option name 'wan'
    list network 'wan'
    option input 'REJECT'
    option output 'ACCEPT'
    option forward 'REJECT'

config rule
    option name 'Allow-SSH-admin'
    option src 'wan'
    option src_ip '$admin'
    option proto 'tcp'
    option dest_port '22'
    option family 'ipv4'
    option target 'ACCEPT'
EOF
if [[ "$wan" == dhcp ]]; then
    cat >> "$config/firewall" <<'EOF'

config rule
    option name 'Allow-DHCP-client'
    option src 'wan'
    option proto 'udp'
    option dest_port '68'
    option family 'ipv4'
    option target 'ACCEPT'
EOF
fi
cat > "$config/dropbear" <<'EOF'
config dropbear
    option PasswordAuth 'off'
    option RootPasswordAuth 'off'
    option Port '22'
EOF
# Service configs must remain readable by OpenWrt's service users.
chmod 644 "$config/network" "$config/firewall" "$config/dropbear"
keys="$work/root/etc/dropbear"
install -d -m 700 "$keys"
install -m 600 /root/.ssh/authorized_keys "$keys/authorized_keys"
dropbearkey -t ed25519 -f "$keys/dropbear_ed25519_host_key" >&2
dropbearkey -y -f "$keys/dropbear_ed25519_host_key" | grep '^ssh-ed25519 '
sync
umount "$work/root"
