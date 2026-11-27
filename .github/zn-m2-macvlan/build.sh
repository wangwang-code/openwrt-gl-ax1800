#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

repo=$(pwd)
source_config="$repo/.github/zn-m2-macvlan/kernel.config"
build=$(mktemp -d "${RUNNER_TEMP:?}/m2-macvlan-build.XXXXXX")
output="$RUNNER_TEMP/m2-macvlan-output"
mkdir -p "$output"

archive="$repo/dl/linux-4.4.60.tar.xz"
# The archived source in this backup differs from the upstream tarball
# named in kernel-version.mk. Pin its original Git blob and report its SHA-256.
test "$(git hash-object --no-filters "$archive")" = dad90990d59dbca4553ece538898ce7da7ac04ea
sha256sum "$archive" | tee "$output/kernel-source-sha256.txt"
tar -xJf "$archive" -C "$build"
kernel="$build/linux-4.4.60"
test -f "$kernel/Makefile"

# Match this fork's Kernel/Patch/Default for ipq60xx. It uses the
# generic and platform file overlays followed by the platform patches.
cp -a "$repo/target/linux/generic/files/." "$kernel/"
cp -a "$repo/target/linux/ipq60xx/files-4.4/." "$kernel/"
for kernel_patch in "$repo/target/linux/ipq60xx/patches-4.4/"*.patch; do
    if patch -d "$kernel" -p1 --force --dry-run --no-backup-if-mismatch < "$kernel_patch" >/dev/null; then
        patch -d "$kernel" -p1 --force --no-backup-if-mismatch < "$kernel_patch"
    elif patch -d "$kernel" -p1 --force --reverse --dry-run < "$kernel_patch" >/dev/null; then
        printf 'Archive already includes %s\n' "${kernel_patch##*/}"
    else
        printf 'Unable to verify the state of %s\n' "${kernel_patch##*/}" >&2
        patch -d "$kernel" -p1 --force --dry-run --no-backup-if-mismatch < "$kernel_patch"
    fi
done

toolchain=gcc-linaro-7.5.0-2019.12-x86_64_aarch64-linux-gnu
toolchain_archive="$build/$toolchain.tar.xz"
urls=(
  "https://huggingface.co/csukuangfj/sherpa-ncnn-toolchains/resolve/main/$toolchain.tar.xz"
  "https://releases.linaro.org/components/toolchain/binaries/7.5-2019.12/aarch64-linux-gnu/$toolchain.tar.xz"
)
for url in "${urls[@]}"; do
    if curl --fail --location --silent --show-error --connect-timeout 10 --max-time 90 -o "$toolchain_archive" "$url" &&
       printf '%s  %s\n' 3b6465fb91564b54bbdf9578b4cc3aa198dd363f7a43820eab06ea2932c8e0bf "$toolchain_archive" | sha256sum --check; then
        break
    fi
    rm -f "$toolchain_archive"
done
test -s "$toolchain_archive"
sha256sum "$toolchain_archive" | tee "$output/toolchain-sha256.txt"
tar -xJf "$toolchain_archive" -C "$build"
cross="$build/$toolchain/bin/aarch64-linux-gnu-"
test "$("${cross}gcc" -dumpfullversion)" = 7.5.0

cp "$source_config" "$kernel/.config"
kmake=(make -C "$kernel" ARCH=arm64 CROSS_COMPILE="$cross")
"${kmake[@]}" olddefconfig
test "$("${kmake[@]}" --no-print-directory -s kernelrelease)" = 4.4.60

# Compare enabled settings while ignoring generated comments and ordering.
diff -u --label running-kernel --label rebuilt-kernel \
    <(grep '^CONFIG_' "$source_config" | sort) \
    <(grep '^CONFIG_' "$kernel/.config" | sort) | tee "$output/kernel-config.diff"

# Prepare the build headers with the running config and compile only macvlan.
"${kmake[@]}" -j"$(nproc)" modules_prepare
module="$build/module"
mkdir -p "$module"
cp "$kernel/drivers/net/macvlan.c" "$module/"
cat > "$module/Kbuild" <<'EOF'
obj-m := macvlan.o
# Enable MACVLAN's inline helpers in this object even though the running
# kernel's configuration has MACVLAN disabled.
CFLAGS_macvlan.o := -DCONFIG_MACVLAN_MODULE=1
EOF
"${kmake[@]}" -j"$(nproc)" M="$module" modules

install -m 0644 "$module/macvlan.ko" "$output/macvlan.ko"
readelf -h "$output/macvlan.ko" | grep -E 'Machine:.*AArch64'
"${cross}objdump" -d "$output/macvlan.ko" \
    | sed -n '/<macvlan_get_link_net>:/,/^$/p' \
    | tee "$output/macvlan_get_link_net.txt"
grep -Eq '[[:space:]]ldr[[:space:]]' "$output/macvlan_get_link_net.txt"
if grep -Eq '[[:space:]]brk[[:space:]]' "$output/macvlan_get_link_net.txt"; then
    printf 'macvlan_get_link_net still contains a kernel BUG trap\n' >&2
    exit 1
fi
module_info=$(modinfo "$output/macvlan.ko")
vermagic=$(printf '%s\n' "$module_info" | sed -n 's/^vermagic:[[:space:]]*//p' | xargs)
if [[ -z "$vermagic" ]] && grep -qx 'CONFIG_MODULE_STRIPPED=y' "$source_config"; then
    printf 'The running config uses CONFIG_MODULE_STRIPPED=y; the module has no vermagic field.\n'
else
    printf 'Module vermagic: %s\n' "$vermagic"
    [[ "$vermagic" == '4.4.60 SMP preempt mod_unload aarch64' ]]
fi
printf '%s\n' "$module_info" | grep -Eq '^license:[[:space:]]+GPL'
"${cross}nm" -u "$output/macvlan.ko" | awk 'NF>=2 && $(NF-1)=="U" {print $NF}' | sort -u > "$output/module-imports.txt"
test -s "$output/module-imports.txt"

{
    printf 'Source commit: %s\n' "$(git -C "$repo" rev-parse HEAD)"
    printf 'Reference OpenWrt kernel package: 4.4.60-1-7d7f1851ba56f7e52a00b5c1c527323c\n'
    "${cross}gcc" --version | head -n 1
    printf 'Kernel config module metadata: %s\n' "$(grep '^CONFIG_MODULE_STRIPPED=' "$source_config")"
    printf '%s\n' "$module_info"
} | tee "$output/build-info.txt"
(cd "$output" && sha256sum macvlan.ko > SHA256SUMS)

if [[ "${M2_MACVLAN_SMOKE:-0}" == 1 ]]; then
    bash "$repo/.github/zn-m2-macvlan/smoke.sh" "$kernel" "$cross" "$output"
fi
