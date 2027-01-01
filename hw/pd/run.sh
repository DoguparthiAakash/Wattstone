#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Places and routes the chip on the open SkyWater 130 nm cells, the way larger
# chips are built: each section is finished as a block of its own, then the
# blocks are placed on the die and wired together. Runs inside the openroad/orfs
# container:
#   hw/pd/run.sh <cpu|gpu|neural> <wattstone_soc.v> <output directory>
#   hw/pd/run.sh chip <wattstone_soc.v> <output directory> <blocks directory>
# The Verilog comes from: SV2V_FLAGS=-DWATTSTONE_HARD_BLOCKS
# hw/synth/synth.sh --convert <directory>. A blocks directory holds the .lef,
# _typ.lib and .gds.gz of all three blocks (the "abstract" directories).
# The result shows the design as silicon. It is not fit to manufacture: see
# release/MANUFACTURING.md.
set -e
block=${1:?block} verilog=$(realpath "${2:?verilog}") out=$(mkdir -p "${3:?output}" && realpath "$3")
here=$(cd "$(dirname "$0")" && pwd)
flow=/OpenROAD-flow-scripts/flow
blocks="wattstone_cpu_cluster wattstone_gpu_cluster wattstone_neural_engine"

case $block in
    cpu) top=wattstone_cpu_cluster ;;
    gpu) top=wattstone_gpu_cluster ;;
    neural) top=wattstone_neural_engine ;;
    chip) top=wattstone_soc ;;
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
export SDC_FILE = $out/constraint.sdc
export SYNTH_MEMORY_MAX_BITS = 65536
export TNS_END_PERCENT = 5
EOT

if [ "$block" != chip ]; then
    cat >> "$out/config.mk" <<EOT
export VERILOG_FILES = $verilog
export CORE_UTILIZATION = 40
export CORE_MARGIN = 10
export MAX_ROUTING_LAYER = met4
export PDN_TCL = $here/pdn_block.tcl
EOT
    # The CPU's caches would be SRAM macros in a real chip.
    [ "$block" != cpu ] || echo 'export VERILOG_TOP_PARAMS = ICACHE 0 DCACHE 0' >> "$out/config.mk"
else
    have=$(realpath "${4:?blocks directory}")
    mkdir -p "$out/blocks"
    cp "$have"/*.lef "$have"/*_typ.lib "$out/blocks/"
    lefs= libs= gds=
    for b in $blocks; do
        gzip -dc "$have/$b.gds.gz" > "$out/blocks/$b.gds"
        lefs="$lefs $out/blocks/$b.lef"
        libs="$libs $out/blocks/${b}_typ.lib"
        gds="$gds $out/blocks/$b.gds"
    done
    # The blocks' own logic is left out, so that synthesis takes the finished
    # blocks in its place.
    awk -v blocks="$blocks" '
        BEGIN { n = split(blocks, a, " "); for (i = 1; i <= n; i++) drop[a[i]] = 1 }
        /^module / { name = $2; sub(/[ (#;].*/, "", name); if (name in drop) skip = 1 }
        !skip { print }
        /^endmodule/ { skip = 0 }' "$verilog" > "$out/chip.v"
    python3 "$here/floorplan.py" "$out/blocks" "$out"
    cat "$out/area.mk" >> "$out/config.mk"
    # The shared cache is 2 sets of 2 ways: in a real chip it is SRAM macros.
    cat >> "$out/config.mk" <<EOT
export VERILOG_FILES = $out/chip.v
export VERILOG_TOP_PARAMS = SETS 2 WAYS 2
export ADDITIONAL_LEFS = $lefs
export ADDITIONAL_LIBS = $libs
export SYNTH_MACRO_LIBS = $libs
export ADDITIONAL_GDS = $gds
export MACRO_PLACEMENT_TCL = $out/macros.tcl
export PLACE_DENSITY = 0.45
export DETAILED_ROUTE_ARGS = -droute_end_iter 6
EOT
fi

. /OpenROAD-flow-scripts/env.sh
status=0
run() { make -C $flow DESIGN_CONFIG="$out/config.mk" WORK_HOME="$out/work" "$@"; }
run || status=$?
results=$out/work/results/sky130hd/$block/base

# A block also leaves what the chip needs to place it: outline and pins (.lef),
# timing (.lib) and layout.
if [ "$block" != chip ] && [ $status = 0 ]; then
    if run generate_abstract; then
        mkdir -p "$out/abstract"
        cp "$results/$top.lef" "$results/${top}_typ.lib" "$out/abstract/"
        gzip -9 -c "$results/6_final.gds" > "$out/abstract/$top.gds.gz"
    else
        status=1
    fi
fi

# Keep what there is, even if a late stage failed.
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
rm -rf "$out/work" "$out/blocks"
exit $status
