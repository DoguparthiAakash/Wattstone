#!/bin/bash
# Runs the chip as far as global routing with changed settings, in a few
# minutes, to compare floorplans. Runs inside the openroad/orfs container:
#   chip.sh <wattstone_soc.v> <output> <blocks> <gap um> <margin um> <config lines>
set -e
cp -r /src/hw/pd /tmp/pd
cp /src/.github/trial/floorplan.py /tmp/pd/floorplan.py
sed -i "s/^MARGIN = [0-9]*/MARGIN = $5/; s/^GAP = [0-9]*/GAP = $4/" /tmp/pd/floorplan.py
# The package pins go along the bottom edge, where no block is in the way.
export EXTRA="export IO_CONSTRAINTS = $2/io.tcl\\n$6"
sed -i 's|^\. /OpenROAD-flow-scripts/env.sh$|printf "%b\\n" "$EXTRA" >> "$out/config.mk"\n&|' /tmp/pd/run.sh
sed -i 's|^run \|\| status=\$?$|run grt \|\| status=$?\nmkdir -p "$out/lefs"; cp "$out"/blocks/*.lef "$out/lefs/"\ncp -r "$out/work/reports/sky130hd/chip/base" "$out/reports" 2>/dev/null \|\| true\nrm -rf "$out/work" "$out/blocks"\nexit 0|' /tmp/pd/run.sh
grep -q '^run grt' /tmp/pd/run.sh
/tmp/pd/run.sh chip "$1" "$2" "$3"
python3 /src/.github/trial/report.py "$2"
