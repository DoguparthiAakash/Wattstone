#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Cycles taken by the kernels in sw/bench, without and with the CPU's data cache
# and fetch-ahead. The simulated DRAM answers in one cycle, far faster than a
# real one, so these compare CPU designs and are not a prediction of a chip.
# Usage: run_bench.sh <simulator without> <simulator with> <tool prefix>
set -eu
BASE=$1 NEW=$2 CROSS=$3
S=../../sw
mkdir -p bench
echo "| kernel | cycles before | cycles after | speed-up | cycles per instruction |"
echo "|---|---|---|---|---|"
n=0
for name in arithmetic memory matrix branches; do
    gcc -O2 -DKERNEL=$n -DPRINT $S/bench/bench.c -o bench/host
    expect=$(./bench/host)
    "${CROSS}gcc" -march=rv64im -mabi=lp64 -mcmodel=medany -O2 -ffreestanding -nostdlib \
        -fno-tree-loop-distribute-patterns -DKERNEL=$n -DEXPECT="$expect" -T $S/firmware/link.ld \
        $S/bench/start.S $S/bench/bench.c -o bench/$name.elf
    "${CROSS}objcopy" -O binary bench/$name.elf bench/$name.bin
    python3 -c "import sys; d=open(sys.argv[1],'rb').read(); d+=bytes(-len(d)%32); print('\n'.join(d[i:i+32][::-1].hex() for i in range(0,len(d),32)))" bench/$name.bin > bench/$name.hex
    tohost=$("${CROSS}nm" bench/$name.elf | awk '$3=="tohost"{print $1}')
    for sim in "$BASE:before" "$NEW:after"; do
        "${sim%:*}" "+hex=bench/$name.hex" "+tohost=$tohost" > "bench/$name.${sim#*:}" 2>&1 ||
            { cat "bench/$name.${sim#*:}"; exit 1; }
    done
    awk -v name=$name '/^cycles/ { c[++i] = $2; n[i] = $4 }
        END { printf "| %s | %d | %d | %.2fx | %.2f to %.2f |\n",
              name, c[1], c[2], c[1] / c[2], c[1] / n[1], c[2] / n[2] }' \
        bench/$name.before bench/$name.after
    n=$((n + 1))
done
