# SPDX-License-Identifier: Apache-2.0
# Power grid of a block that will be placed inside the chip: it stops at met4,
# so the chip's met5 straps can cross the block and connect to it.
set_voltage_domain -name {CORE} -power {VDD} -ground {VSS}
define_pdn_grid -name {grid} -voltage_domains {CORE} -pins {met4}
add_pdn_stripe -grid {grid} -layer {met1} -width {0.48} -pitch {5.44} -offset {0} -followpins
add_pdn_stripe -grid {grid} -layer {met4} -width {1.600} -pitch {27.140} -offset {13.570}
add_pdn_connect -grid {grid} -layers {met1 met4}
