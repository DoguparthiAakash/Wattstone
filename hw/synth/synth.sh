#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Turns the SoC into generic logic gates with Yosys and reports their number.
# It checks that the design can be synthesised; it is not a chip layout, and
# there is no timing, area or power result. Needs sv2v and yosys.
#   hw/synth/synth.sh [--convert] <output directory>
# With --convert it only writes the design as plain Verilog (no Yosys needed).
set -e
rtl=$(cd "$(dirname "$0")/../rtl" && pwd)
convert_only=
if [ "${1:-}" = --convert ]; then convert_only=1; shift; fi
out=${1:?output directory}
mkdir -p "$out"
"${SV2V:-sv2v}" -I"$rtl" \
    "$rtl"/cpu/wattcore_decompress.sv "$rtl"/cpu/wattcore_fpu.sv "$rtl"/cpu/wattcore.sv \
    "$rtl"/soc/wattstone_clint.sv "$rtl"/soc/wattstone_plic.sv "$rtl"/soc/wattstone_uart.sv \
    "$rtl"/interconnect/wattstone_axi_arbiter.sv "$rtl"/slc/system_level_cache.sv "$rtl"/wattstone_uncore.sv \
    "$rtl"/gpu/wattstone_gpu.sv "$rtl"/soc/wattstone_gpu_mmio.sv "$rtl"/soc/wattstone_npu.sv "$rtl"/soc/wattstone_tpu.sv \
    "$rtl"/soc/wattstone_soc.sv > "$out/wattstone_soc.v"
[ -z "$convert_only" ] || exit 0
# The shared cache is made tiny: a real chip uses SRAM macros for it, which
# generic synthesis does not have, so its size here would mean nothing.
yosys -q -l "$out/synth.log" -p "
    read_verilog $out/wattstone_soc.v
    chparam -set SETS 2 -set WAYS 2 wattstone_soc
    hierarchy -check -top wattstone_soc
    synth -top wattstone_soc
    check -assert
    tee -o $out/stat.txt stat
"
# A latch means some signal was left unassigned on a path. Loop counters inside
# functions are reported too; they are not hardware.
if grep 'Latch inferred' "$out/synth.log" | grep -v "sv2v_autoblock_[0-9]*[.]i'"; then
    exit 1
fi
cat "$out/stat.txt"
