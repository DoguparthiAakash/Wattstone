#!/bin/sh
# Build and run the official rv64ui, rv64um, rv64ua and rv64uc tests on Wattstone.
# Usage: run_isa.sh <riscv-tests checkout> <simulator> <tool prefix>
set -eu
T=$1 SIM=$2 CROSS=$3
mkdir -p isa
pass=0 fail=0
for src in "$T"/isa/rv64ui/*.S "$T"/isa/rv64um/*.S "$T"/isa/rv64ua/*.S "$T"/isa/rv64uc/*.S; do
    name=$(basename "$(dirname "$src")")-$(basename "$src" .S)
    # ma_data needs hardware misaligned access, which Wattcore traps instead.
    [ "$name" = rv64ui-ma_data ] && continue
    "${CROSS}gcc" -march=rv64imac_zicsr_zifencei -mabi=lp64 -mcmodel=medany -static \
        -fvisibility=hidden -nostdlib -nostartfiles -I"$T/env/p" -I"$T/isa/macros/scalar" \
        -T"$T/env/p/link.ld" "$src" -o "isa/$name.elf"
    "${CROSS}objcopy" -O binary "isa/$name.elf" "isa/$name.bin"
    python3 -c "import sys; d=open(sys.argv[1],'rb').read(); d+=bytes(-len(d)%32); print('\n'.join(d[i:i+32][::-1].hex() for i in range(0,len(d),32)))" "isa/$name.bin" > "isa/$name.hex"
    tohost=$("${CROSS}nm" "isa/$name.elf" | awk '$3=="tohost"{print $1}')
    if "$SIM" "+hex=isa/$name.hex" "+tohost=$tohost" > "isa/$name.log" 2>&1; then
        pass=$((pass+1))
    else
        fail=$((fail+1)); echo "FAIL $name"; grep -E 'FAIL|TIMEOUT' "isa/$name.log" || true
    fi
done
echo "ISA tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ] && [ "$pass" -gt 0 ]
