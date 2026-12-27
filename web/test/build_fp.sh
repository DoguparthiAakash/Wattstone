#!/bin/sh
# Build the official F and D tests, and the CSR tests with the FPU enabled,
# for the JavaScript model.
# Usage: build_fp.sh <riscv-tests checkout> <output directory>
set -eu
T=$1 OUT=$2
CROSS=${CROSS_USER:-riscv64-unknown-elf-}
mkdir -p "$OUT"
flags="-march=rv64imafdc_zicsr_zifencei -mabi=lp64 -mcmodel=medany -static -fvisibility=hidden -nostdlib -nostartfiles"
for set in uf ud; do
    for src in "$T"/isa/rv64$set/*.S; do
        base=$(basename "$src" .S)
        "${CROSS}gcc" $flags -I"$T/env/p" -I"$T/isa/macros/scalar" -T"$T/env/p/link.ld" \
            "$src" -o "$OUT/rv64$set-p-$base.elf"
        "${CROSS}gcc" $flags --specs=picolibc.specs -nostdlib -std=gnu99 -O2 -DENTROPY=0x1234567 \
            -I"$T/env/v" -I"$T/isa/macros/scalar" -T"$T/env/v/link.ld" \
            "$T/env/v/entry.S" "$T"/env/v/*.c "$src" -o "$OUT/rv64$set-v-$base.elf"
    done
done
for set in mi si; do
    "${CROSS}gcc" $flags -I"$T/env/p" -I"$T/isa/macros/scalar" -T"$T/env/p/link.ld" \
        "$T/isa/rv64$set/csr.S" -o "$OUT/rv64$set-p-csr.elf"
done
