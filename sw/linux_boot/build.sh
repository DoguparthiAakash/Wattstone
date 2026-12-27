#!/bin/sh
# Build a small RISC-V kernel with sw/linux_boot/init.c as its only program.
# Usage: build.sh <linux source tree> <output directory> [desktop]
# "desktop" builds the graphical test kernel for the JavaScript model.
set -eu
LINUX=$1
mkdir -p "$2"
OUT=$(cd "$2" && pwd)
HERE=$(cd "$(dirname "$0")" && pwd)
CROSS=${LINUX_CROSS:-riscv64-linux-gnu-}
USER_CROSS=${CROSS_USER:-riscv64-unknown-elf-}
CONFIGS=$HERE/wattstone.config
INIT=$HERE/init.c
ABI="-march=rv64imac_zicsr -mabi=lp64"
if [ "${3:-}" = desktop ]; then
    CONFIGS="$HERE/wattstone.config $HERE/desktop.config"
    INIT=$HERE/desktop_init.c
    ABI="-march=rv64imafdc_zicsr -mabi=lp64d"
fi

"${USER_CROSS}gcc" $ABI -O2 -static -ffreestanding -nostdlib \
    -fno-tree-loop-distribute-patterns -Wl,--no-relax "$INIT" -o "$OUT/userinit"

# The graphical test also runs the AI library's own test, against the C library.
EXTRA=
if [ "${3:-}" = desktop ]; then
    "${CROSS}gcc" -O2 -static "$HERE/../ai/wsai.c" "$HERE/../ai/wsai_test.c" -o "$OUT/wsai_test"
    EXTRA="dir /proc 755 0 0
dir /sys 755 0 0
nod /dev/mem 600 0 0 c 1 1
file /wsai_test $OUT/wsai_test 755 0 0"
fi

cat > "$OUT/initramfs.list" <<LIST
$EXTRA
dir /dev 755 0 0
nod /dev/console 600 0 0 c 5 1
nod /dev/vda 600 0 0 b 254 0
nod /dev/tty1 600 0 0 c 4 1
dir /dev/input 755 0 0
nod /dev/input/event0 600 0 0 c 13 64
nod /dev/input/event1 600 0 0 c 13 65
file /init $OUT/userinit 755 0 0
LIST

kmake() { make -C "$LINUX" O="$OUT" ARCH=riscv CROSS_COMPILE="$CROSS" "$@"; }
kmake -s tinyconfig
# The later file wins where both set an option.
cat $CONFIGS | awk '/^CONFIG_|^# CONFIG_/ { k = /^#/ ? $2 : substr($0, 1, index($0, "=") - 1); if (!(k in seen)) order[++n] = k; seen[k] = $0 }
    END { for (i = 1; i <= n; i++) print seen[order[i]] }' > "$OUT/wanted.config"
"$LINUX/scripts/kconfig/merge_config.sh" -m -O "$OUT" "$OUT/.config" "$OUT/wanted.config" >/dev/null
"$LINUX/scripts/config" --file "$OUT/.config" --set-str INITRAMFS_SOURCE "$OUT/initramfs.list"
kmake -s olddefconfig

# Kconfig silently drops options whose dependencies are missing.
grep '^CONFIG_' "$OUT/wanted.config" | while read -r want; do
    grep -qx "$want" "$OUT/.config" || { echo "not set in the kernel: $want" >&2; exit 1; }
done

kmake -s -j"$(nproc)" Image
ls -l "$OUT/arch/riscv/boot/Image"
