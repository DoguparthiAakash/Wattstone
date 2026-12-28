#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Places and routes one block, or the whole SoC, on the open SkyWater 130 nm
# cells and writes its GDSII and a picture of it. Runs inside the
# openroad/orfs container:
#   hw/pd/run.sh <block> <wattstone_soc.v from sv2v> <output directory>
# The result shows the design as silicon. It is not fit to manufacture: see
# release/MANUFACTURING.md.
set -e
block=${1:?block} verilog=$(realpath "${2:?verilog}") out=$(mkdir -p "${3:?output}" && realpath "$3")
here=$(cd "$(dirname "$0")" && pwd)
flow=/OpenROAD-flow-scripts/flow
util=40 params= extra=
case $block in
    gpu) top=wattstone_gpu_mmio ;;
    npu) top=wattstone_npu ;;
    tpu) top=wattstone_tpu ;;
    fpu) top=wattcore_fpu ;;
    cpu) top=wattcore params='ICACHE 0 DCACHE 0' ;;
    # The shared cache is 2 sets of 2 ways and the CPU has no caches of its
    # own: they would all be SRAM macros in a real chip.
    soc) top=wattstone_soc params='SETS 2 WAYS 2 ICACHE 0 DCACHE 0' util=35
         extra='export DETAILED_ROUTE_ARGS = -droute_end_iter 6' ;;
    *) echo "unknown block $block" >&2; exit 1 ;;
esac

# A slow clock keeps the tools from spending hours on timing repair; the timing
# report still says how long the longest path is.
cat > "$out/constraint.sdc" <<EOT
set clock_port [get_ports clk]
create_clock -name clk -period 100.0 \$clock_port
EOT
cat > "$out/config.mk" <<EOT
export PLATFORM = sky130hd
export DESIGN_NAME = $top
export DESIGN_NICKNAME = $block
export VERILOG_FILES = $verilog
export SDC_FILE = $out/constraint.sdc
export CORE_UTILIZATION = $util
export CORE_MARGIN = 10
export SYNTH_MEMORY_MAX_BITS = 65536
export TNS_END_PERCENT = 5
export VERILOG_TOP_PARAMS = $params
$extra
EOT

. /OpenROAD-flow-scripts/env.sh
status=0
make -C $flow DESIGN_CONFIG="$out/config.mk" WORK_HOME="$out/work" || status=$?

# Keep what there is, even if a late stage failed.
results=$out/work/results/sky130hd/$block/base
cp -r "$out/work/reports/sky130hd/$block/base" "$out/reports" 2>/dev/null || true
if [ -f "$results/6_final.gds" ]; then
    gzip -9 -c "$results/6_final.gds" > "$out/wattstone-$block.gds.gz"
    # The container has KLayout as a Python module, not as a program.
    /opt/orfs-python/bin/python3 "$here/render.py" "$results/6_final.gds" \
        $flow/platforms/sky130hd/sky130hd.lyp "$out/wattstone-$block.png" ||
        echo "::warning::could not draw the picture of $block"
else
    status=1
fi
rm -rf "$out/work"
exit $status
