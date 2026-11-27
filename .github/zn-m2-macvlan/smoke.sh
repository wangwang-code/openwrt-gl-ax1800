#!/usr/bin/env bash
set -euo pipefail

kernel=$1
cross=$2
output=$3
scratch=$(mktemp -d "${RUNNER_TEMP:?}/m2-macvlan-smoke.XXXXXX")
rootfs="$scratch/rootfs"
mkdir -p "$rootfs"/{bin,dev,proc,sys}

# Build a guest from the same vendor tree with drivers for QEMU's virt board.
# The module tested below is the artifact compiled with the router's config.
"$kernel/scripts/config" --file "$kernel/.config" \
    --enable SERIAL_AMBA_PL011 --enable SERIAL_AMBA_PL011_CONSOLE \
    --enable PCI_HOST_GENERIC --enable E1000 \
    --disable MTD_SPLIT_SQUASHFS_ROOT --disable MTD_SPLIT_FIT_FW
kmake=(make -C "$kernel" ARCH=arm64 CROSS_COMPILE="$cross")
"${kmake[@]}" olddefconfig
"${kmake[@]}" -j"$(nproc)" Image

busybox_package='busybox-static_1.35.0-4+deb12u1+b1_arm64.deb'
curl --fail --location --silent --show-error --retry 2 --max-time 45 \
    "https://deb.debian.org/debian/pool/main/b/busybox/$busybox_package" -o "$scratch/$busybox_package"
printf '%s  %s\n' 732c9135564fc71337e0e05fb4da4d11e6c28c1834bce3e405e575afef2a52f5 \
    "$scratch/$busybox_package" | sha256sum --check
dpkg-deb -x "$scratch/$busybox_package" "$scratch/busybox"
install -m 0755 "$scratch/busybox/bin/busybox" "$rootfs/bin/busybox"
for applet in sh mount ip insmod rmmod udhcpc grep cat poweroff; do
    ln -s busybox "$rootfs/bin/$applet"
done
install -m 0644 "$output/macvlan.ko" "$rootfs/macvlan.ko"
sudo mknod -m 0600 "$rootfs/dev/console" c 5 1

cat > "$rootfs/init" <<'EOF'
#!/bin/sh
set -eu
export PATH=/bin
trap 'echo MACVLAN_SMOKE_FAILED; poweroff -f' EXIT
mount -t proc proc /proc
mount -t sysfs sysfs /sys
ip link set eth0 up
insmod /macvlan.ko
mac=02:00:00:00:00:24
ip link add link eth0 name mv-smoke address "$mac" type macvlan
test "$(cat /sys/class/net/mv-smoke/address)" = "$mac"
test "$(cat /sys/class/net/eth0/address)" != "$mac"
ip link set mv-smoke up
udhcpc -B -f -n -q -t 3 -T 2 -i mv-smoke -s /dhcp
ip -4 addr show dev mv-smoke | grep -E 'inet 10\.0\.2\.[0-9]+/24'
ip link delete dev mv-smoke
rmmod macvlan
echo MACVLAN_SMOKE_PASSED
trap - EXIT
poweroff -f
EOF
cat > "$rootfs/dhcp" <<'EOF'
#!/bin/sh
if [ "$1" = bound ]; then
    test "$subnet" = 255.255.255.0 && ip addr add "$ip/24" dev "$interface"
fi
EOF
chmod 0755 "$rootfs/init" "$rootfs/dhcp"
(cd "$rootfs" && find . -print0 | cpio --null --create --format=newc --owner=0:0) > "$scratch/initramfs.cpio"

timeout 90s qemu-system-aarch64 -nodefaults -nographic -serial stdio -no-reboot \
    -machine virt,gic-version=2 -cpu cortex-a53 -smp 2 -m 768M \
    -kernel "$kernel/arch/arm64/boot/Image" -initrd "$scratch/initramfs.cpio" \
    -append 'console=ttyAMA0 rdinit=/init panic=-1 panic_on_oops=1' \
    -netdev user,id=wan,restrict=on -device e1000,netdev=wan \
    2>&1 | tee "$output/qemu-smoke.log"
grep -q '^MACVLAN_SMOKE_PASSED' "$output/qemu-smoke.log"
