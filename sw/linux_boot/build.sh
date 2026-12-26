#!/bin/sh
# Build a small RISC-V kernel with sw/linux_boot/init.c as its only program.
# Usage: build.sh <linux source tree> <output directory>
set -eu
LINUX=$1
mkdir -p "$2"
OUT=$(cd "$2" && pwd)
HERE=$(cd "$(dirname "$0")" && pwd)
CROSS=${LINUX_CROSS:-riscv64-linux-gnu-}
USER_CROSS=${CROSS_USER:-riscv64-unknown-elf-}

"${USER_CROSS}gcc" -march=rv64imac_zicsr -mabi=lp64 -O2 -static -ffreestanding -nostdlib \
    -fno-tree-loop-distribute-patterns "$HERE/init.c" -o "$OUT/userinit"

cat > "$OUT/initramfs.list" <<LIST
dir /dev 755 0 0
nod /dev/console 600 0 0 c 5 1
nod /dev/vda 600 0 0 b 254 0
file /init $OUT/userinit 755 0 0
LIST

kmake() { make -C "$LINUX" O="$OUT" ARCH=riscv CROSS_COMPILE="$CROSS" "$@"; }
kmake -s tinyconfig
"$LINUX/scripts/kconfig/merge_config.sh" -m -O "$OUT" "$OUT/.config" "$HERE/wattstone.config" >/dev/null
"$LINUX/scripts/config" --file "$OUT/.config" --set-str INITRAMFS_SOURCE "$OUT/initramfs.list"
kmake -s olddefconfig

# Kconfig silently drops options whose dependencies are missing.
grep '^CONFIG_' "$HERE/wattstone.config" | while read -r want; do
    grep -qx "$want" "$OUT/.config" || { echo "not set in the kernel: $want" >&2; exit 1; }
done

kmake -s -j"$(nproc)" Image
ls -l "$OUT/arch/riscv/boot/Image"
