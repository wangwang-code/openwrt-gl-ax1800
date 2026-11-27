#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

repo=$(pwd)
source_config="$repo/.github/zn-m2-macvlan/kernel.config"
build=$(mktemp -d "${RUNNER_TEMP:?}/m2-macvlan-build.XXXXXX")
output="$RUNNER_TEMP/m2-macvlan-output"
mkdir -p "$output"

archive="$repo/dl/linux-4.4.60.tar.xz"
printf '%s  %s\n' '10f619f7f9ab9f2776d0e34d37138b1ca14e9a026b91790dbdb1eb6c8d15edc6' "$archive" | sha256sum --check
tar -xJf "$archive" -C "$build"
kernel="$build/linux-4.4.60"

# Match this fork's Kernel/Patch/Default for ipq60xx. It uses the
# generic and platform file overlays followed by the platform patches.
cp -a "$repo/target/linux/generic/files/." "$kernel/"
cp -a "$repo/target/linux/ipq60xx/files-4.4/." "$kernel/"
bash "$repo/scripts/patch-kernel.sh" "$kernel" "$repo/target/linux/ipq60xx/patches-4.4"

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
