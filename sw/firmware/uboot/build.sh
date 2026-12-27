#!/bin/sh
# Build U-Boot (GPL-2.0, not part of this repository) as UEFI firmware for the
# JavaScript model: it runs in supervisor mode under OpenSBI.
# Usage: build.sh <U-Boot v2026.10 source tree> <output directory>
set -eu
SRC=$1 OUT=$2
export CROSS_COMPILE=${CROSS_COMPILE:-riscv64-linux-gnu-}
make -C "$SRC" O="$OUT" qemu-riscv64_smode_defconfig
"$SRC/scripts/config" --file "$OUT/.config" \
    -e CMD_EFICONFIG -e CMD_BOOTMENU --set-val BOOTDELAY 5 -d UNIT_TEST
make -C "$SRC" O="$OUT" olddefconfig
grep -q '^CONFIG_CMD_EFICONFIG=y' "$OUT/.config"
make -C "$SRC" O="$OUT" -j"$(nproc)" u-boot.bin
ls -l "$OUT/u-boot.bin"
