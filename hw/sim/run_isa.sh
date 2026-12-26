#!/bin/sh
# Build and run official riscv-tests on Wattstone.
#   p tests: bare machine mode (rv64ui um ua uc), plus rv64mi and rv64si
#   v tests: rv64ui um ua uc again, in user mode under Sv39 virtual memory
# Usage: run_isa.sh <riscv-tests checkout> <simulator> <tool prefix>
set -eu
T=$1 SIM=$2 CROSS=$3
mkdir -p isa
pass=0 fail=0

# Skipped because Wattcore does not implement the feature they require:
#   ma_data, *-misaligned : hardware misaligned access (Wattcore traps)
#   breakpoint            : debug triggers
#   pmpaddr               : physical memory protection
skip() {
    case $1 in
        *-ma_data|*-misaligned|*-breakpoint|*-pmpaddr) return 0 ;;
        *) return 1 ;;
    esac
}

run() {  # name source environment
    name=$1 src=$2 env=$3
    skip "$name" && return 0
    arch=rv64imac_zicsr_zifencei
    # The v environment names an FP instruction (fssr) that it never runs.
    [ "$env" = v ] && arch=rv64imafdc_zicsr_zifencei
    flags="-march=$arch -mabi=lp64 -mcmodel=medany -static -fvisibility=hidden -nostdlib -nostartfiles"
    if [ "$env" = v ]; then
        "${CROSS}gcc" $flags --specs=picolibc.specs -nostdlib -std=gnu99 -O2 -DENTROPY=0x1234567 \
            -I"$T/env/v" -I"$T/isa/macros/scalar" -T"$T/env/v/link.ld" \
            "$T/env/v/entry.S" "$T"/env/v/*.c "$src" -o "isa/$name.elf"
    else
        "${CROSS}gcc" $flags -I"$T/env/p" -I"$T/isa/macros/scalar" \
            -T"$T/env/p/link.ld" "$src" -o "isa/$name.elf"
    fi
    "${CROSS}objcopy" -O binary "isa/$name.elf" "isa/$name.bin"
    python3 -c "import sys; d=open(sys.argv[1],'rb').read(); d+=bytes(-len(d)%32); print('\n'.join(d[i:i+32][::-1].hex() for i in range(0,len(d),32)))" "isa/$name.bin" > "isa/$name.hex"
    tohost=$("${CROSS}nm" "isa/$name.elf" | awk '$3=="tohost"{print $1}')
    # v tests link tohost at a virtual address; the bus sees the physical one.
    tohost=$(python3 -c "print('%x' % (0x80000000 + (int('$tohost', 16) & 0xfffff)))")
    if "$SIM" "+hex=isa/$name.hex" "+tohost=$tohost" > "isa/$name.log" 2>&1; then
        pass=$((pass+1))
    else
        fail=$((fail+1)); echo "FAIL $name"; grep -E 'FAIL|TIMEOUT' "isa/$name.log" || true
    fi
}

for set in ui um ua uc; do
    for src in "$T"/isa/rv64$set/*.S; do
        base=$(basename "$src" .S)
        run "rv64$set-p-$base" "$src" p
        run "rv64$set-v-$base" "$src" v
    done
done
for set in mi si; do
    for src in "$T"/isa/rv64$set/*.S; do
        run "rv64$set-p-$(basename "$src" .S)" "$src" p
    done
done
echo "ISA tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ] && [ "$pass" -gt 0 ]
