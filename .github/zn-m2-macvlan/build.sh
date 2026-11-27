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
  "https://releases.linaro.org/components/toolchain/binaries/7.5-2019.12/aarch64-linux-gnu/$toolchain.tar.xz"
  "https://huggingface.co/csukuangfj/sherpa-ncnn-toolchains/resolve/main/$toolchain.tar.xz"
)
for url in "${urls[@]}"; do
    if curl --fail --location --silent --show-error --connect-timeout 10 --max-time 90 -o "$toolchain_archive" "$url" &&
       printf '%s  %s\n' 30c7a2ef1a268d1231fb441ee832eb6f "$toolchain_archive" | md5sum --check; then
        break
    fi
    rm -f "$toolchain_archive"
done
test -s "$toolchain_archive"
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

# Build vmlinux to verify the module's required exports. Keep the running
# config exactly as it was and compile macvlan as an external Kbuild module.
"${kmake[@]}" -j"$(nproc)" vmlinux
if [[ ! -s "$kernel/Module.symvers" ]]; then
    (cd "$kernel" && scripts/mod/modpost -o Module.symvers vmlinux)
fi
module="$build/module"
mkdir -p "$module"
cp "$kernel/drivers/net/macvlan.c" "$module/"
printf 'obj-m := macvlan.o\n' > "$module/Kbuild"
"${kmake[@]}" -j"$(nproc)" M="$module" modules

install -m 0644 "$module/macvlan.ko" "$output/macvlan.ko"
readelf -h "$output/macvlan.ko" | grep -E 'Machine:.*AArch64'
vermagic=$(modinfo -F vermagic "$output/macvlan.ko" | xargs)
[[ "$vermagic" == '4.4.60 SMP preempt mod_unload aarch64' ]]
"${cross}nm" -u "$output/macvlan.ko" | awk '$(NF-1)=="U" {print $NF}' | sort -u > "$output/module-imports.txt"
awk '$3=="vmlinux" {print $2}' "$kernel/Module.symvers" | sort -u > "$build/kernel-exports.txt"
comm -23 "$output/module-imports.txt" "$build/kernel-exports.txt" | tee "$output/missing-kernel-exports.txt"
test ! -s "$output/missing-kernel-exports.txt"

{
    printf 'Source commit: %s\n' "$(git -C "$repo" rev-parse HEAD)"
    printf 'Reference OpenWrt kernel package: 4.4.60-1-7d7f1851ba56f7e52a00b5c1c527323c\n'
    "${cross}gcc" --version | head -n 1
    modinfo "$output/macvlan.ko"
} | tee "$output/build-info.txt"
(cd "$output" && sha256sum macvlan.ko > SHA256SUMS)
