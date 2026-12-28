#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH}"

fail() {
    printf 'ERROR: %s\n' "$1" >&2
    exit 1
}

[[ "$(id -u)" == 0 ]] || fail 'Run this script as root'
[[ "$(uname -m)" == x86_64 ]] || fail 'The x86_64 architecture is required'

KERNEL=$(uname -r)
RESCUE_DIR=${1:?Specify the staging directory}
KEY_FILE="$RESCUE_DIR/authorized_keys"
[[ -s "$KEY_FILE" ]] || fail "Public key file is missing or empty: $KEY_FILE"
[[ "$(awk 'END {print NR}' "$KEY_FILE")" == 1 ]] || fail 'The file must contain exactly one public key'
[[ -s "/boot/vmlinuz-$KERNEL" ]] || fail "Kernel image /boot/vmlinuz-$KERNEL not found. Boot into the installed kernel first."
[[ -d "/lib/modules/$KERNEL" ]] || fail "No modules found for kernel $KERNEL"

for tool in awk bash busybox cpio curl depmod dropbear dropbearkey e2fsck find findmnt gzip install ip ldd lsblk modprobe parted partprobe readlink resize2fs sgdisk ss zstd xz; do
    command -v "$tool" > /dev/null 2>&1 || fail "Command not found: $tool"
done

BUSYBOX=$(command -v busybox)
if ldd "$BUSYBOX" 2>&1 | grep -q '=>'; then
    fail 'A statically linked BusyBox is required. Install busybox-static.'
fi

ROOT="$RESCUE_DIR/root"
mkdir -p "$ROOT"/{bin,sbin,usr/bin,usr/sbin,lib,lib64,etc/dropbear,etc/ssl/certs,proc,sys,dev/pts,run,tmp,root/.ssh,var/run,mnt}
chmod 1777 "$ROOT/tmp"
chmod 700 "$ROOT/root" "$ROOT/root/.ssh" "$ROOT/etc/dropbear"

install -m 755 "$BUSYBOX" "$ROOT/bin/busybox"
chroot "$ROOT" /bin/busybox --install -s /bin
[[ -L "$ROOT/bin/sh" && -x "$ROOT/bin/sh" ]] || fail 'BusyBox did not create /bin/sh'

copy_binary() {
    local name="$1" source dependency
    source=$(command -v "$name") || fail "Command not found: $name"
    install -D -m 755 "$(readlink -f "$source")" "$ROOT$source"
    while read -r dependency; do
        [[ -f "$dependency" ]] || continue
        case "$dependency" in
            "$ROOT"*) continue ;;
        esac
        install -D -m 755 "$(readlink -f "$dependency")" "$ROOT$dependency"
    done < <(ldd "$source" | awk '/=> \// {print $3} /^[[:space:]]*\// {print $1}')
}

for tool in bash dropbear dropbearkey modprobe ip ss curl parted partprobe sgdisk blockdev blkid findmnt lsblk e2fsck resize2fs gzip dd swapon; do
    copy_binary "$tool"
done
install -d "$ROOT/bin"
ln -sfn "$(command -v bash)" "$ROOT/bin/bash"
ln -sfn "$(command -v dropbearkey)" "$ROOT/bin/dropbearkey"

for library in /lib/x86_64-linux-gnu/libnss_dns.so* /lib/x86_64-linux-gnu/libnss_files.so* /lib/x86_64-linux-gnu/libresolv.so*; do
    [[ -e "$library" ]] || continue
    install -D -m 755 "$(readlink -f "$library")" "$ROOT$library"
done

install -m 644 /etc/ssl/certs/ca-certificates.crt "$ROOT/etc/ssl/certs/ca-certificates.crt"
install -m 600 "$KEY_FILE" "$ROOT/root/.ssh/authorized_keys"

cat > "$ROOT/etc/passwd" << 'EOF'
root:x:0:0:root:/root:/bin/bash
EOF
cat > "$ROOT/etc/group" << 'EOF'
root:x:0:
EOF
cat > "$ROOT/etc/nsswitch.conf" << 'EOF'
passwd: files
group: files
hosts: files dns
EOF
cat > "$ROOT/etc/hosts" << 'EOF'
127.0.0.1 localhost
EOF
cat > "$ROOT/etc/shells" << 'EOF'
/bin/sh
/bin/bash
EOF
cat > "$ROOT/etc/profile" << 'EOF'
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
EOF
cat > "$ROOT/etc/inittab" << 'EOF'
::respawn:/bin/cttyhack /bin/bash -l
::restart:/bin/busybox init
::ctrlaltdel:/bin/busybox reboot
EOF

dropbearkey -t ed25519 -f "$ROOT/etc/dropbear/dropbear_ed25519_host_key" > /dev/null
chmod 600 "$ROOT/etc/dropbear/dropbear_ed25519_host_key"
printf 'Record this rescue SSH host key fingerprint before switching to rescue:\n'
dropbearkey -y -f "$ROOT/etc/dropbear/dropbear_ed25519_host_key" | grep '^Fingerprint:'

MODULE_DIR="$ROOT/lib/modules/$KERNEL"
mkdir -p "$MODULE_DIR"
for metadata in modules.order modules.builtin modules.builtin.modinfo; do
    [[ ! -f "/lib/modules/$KERNEL/$metadata" ]] || install -m 644 "/lib/modules/$KERNEL/$metadata" "$MODULE_DIR/$metadata"
done

for module in nvme virtio_pci virtio_blk virtio_scsi virtio_net net_failover failover ahci sd_mod sr_mod e1000 e1000e ext4 crc32c_generic crc32c_intel crc32c_intel_glue libcrc32c crc32c crc32c-vpmsum vfat nls_cp437 nls_iso8859-1; do
    while read -r kind module_path _; do
        [[ "$kind" == insmod && -f "$module_path" ]] || continue
        relative=${module_path#/}
        case "$relative" in
            *.ko.zst)
                destination="$ROOT/${relative%.zst}"
                mkdir -p "$(dirname "$destination")"
                zstd -dc "$module_path" > "$destination"
                chmod 644 "$destination"
                ;;
            *.ko.xz)
                destination="$ROOT/${relative%.xz}"
                mkdir -p "$(dirname "$destination")"
                xz -dc "$module_path" > "$destination"
                chmod 644 "$destination"
                ;;
            *.ko.gz)
                destination="$ROOT/${relative%.gz}"
                mkdir -p "$(dirname "$destination")"
                gzip -dc "$module_path" > "$destination"
                chmod 644 "$destination"
                ;;
            *)
                install -D -m 644 "$module_path" "$ROOT/$relative"
                ;;
        esac
    done < <(modprobe -S "$KERNEL" --show-depends "$module" 2> /dev/null || true)
done

for required in nvme virtio_pci virtio_net ext4; do
    if [[ -n "$(find "$MODULE_DIR" -type f -name "$required.ko" -print -quit)" ]]; then
        continue
    fi
    # Built-ins may be listed outside kernel/drivers (e.g. kernel/fs/ext4/ext4.ko).
    if grep -Eq "(^|/)${required}\.ko$" "$MODULE_DIR/modules.builtin" 2> /dev/null; then
        continue
    fi
    fail "Required module was neither copied nor found among kernel built-ins: $required"
done

depmod -a -b "$ROOT" "$KERNEL"

cat > "$ROOT/init" << 'EOF'
#!/bin/sh
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev
mkdir -p /dev/pts
mount -t devpts devpts /dev/pts
mount -t tmpfs -o size=64m tmpfs /run
mount -t tmpfs -o size=256m tmpfs /tmp

rescue_ip=
rescue_gateway=
rescue_mac=
rescue_dns=
set -f
for argument in $(cat /proc/cmdline); do
    case "$argument" in
        rescue_ip=*) rescue_ip=${argument#rescue_ip=} ;;
        rescue_gateway=*) rescue_gateway=${argument#rescue_gateway=} ;;
        rescue_mac=*) rescue_mac=${argument#rescue_mac=} ;;
        rescue_dns=*) rescue_dns=${argument#rescue_dns=} ;;
    esac
done
set +f

for module in virtio_pci virtio_net virtio_blk virtio_scsi nvme ahci sd_mod sr_mod e1000 e1000e ext4 crc32c_generic crc32c_intel crc32c_intel_glue libcrc32c crc32c crc32c-vpmsum vfat nls_cp437 nls_iso8859-1; do
    modprobe "$module" 2> /dev/null || true
done

ip link set lo up
interface=
attempt=0
while [ "$attempt" -lt 20 ] && [ -z "$interface" ]; do
    for device in /sys/class/net/*; do
        name=${device##*/}
        [ "$name" != lo ] || continue
        address=$(cat "$device/address" 2> /dev/null || true)
        [ -n "$rescue_mac" ] || { interface=$name; break; }
        [ "$(printf '%s' "$address" | tr 'A-Z' 'a-z')" = "$(printf '%s' "$rescue_mac" | tr 'A-Z' 'a-z')" ] || continue
        interface=$name
        break
    done
    [ -n "$interface" ] || { attempt=$((attempt + 1)); sleep 0.5; }
done

if [ -z "$interface" ] || [ -z "$rescue_ip" ]; then
    echo 'ERROR: rescue_ip is missing or no matching network interface was found. Check the kernel parameters.'
    exec /bin/busybox sh
else
    ip link set "$interface" up
    ip addr add "$rescue_ip" dev "$interface"
    [ -z "$rescue_gateway" ] || ip route replace default via "$rescue_gateway" dev "$interface" onlink
    if [ -n "$rescue_dns" ]; then
        old_ifs=$IFS
        IFS=,
        for server in $rescue_dns; do
            printf 'nameserver %s\n' "$server" >> /etc/resolv.conf
        done
        IFS=$old_ifs
    fi
    touch /run/openwrt-ram-rescue
    dropbear -R -E -s -g -j -k -r /etc/dropbear/dropbear_ed25519_host_key -p 22
    echo "RAM_RESCUE_READY iface=$interface ip=$rescue_ip"
fi

exec /bin/busybox init
EOF
chmod 755 "$ROOT/init"

cp -L "/boot/vmlinuz-$KERNEL" "$RESCUE_DIR/vmlinuz"
(cd "$ROOT" && find . -print0 | cpio --null -o -H newc --quiet | gzip -1) > "$RESCUE_DIR/rescue.cpio.gz"
chmod 600 "$RESCUE_DIR/rescue.cpio.gz" "$RESCUE_DIR/vmlinuz"
printf 'RESCUE_DIR=%s\n' "$RESCUE_DIR"
du -sh "$ROOT"
ls -lh "$RESCUE_DIR/vmlinuz" "$RESCUE_DIR/rescue.cpio.gz"
