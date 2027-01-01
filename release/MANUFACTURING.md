# Manufacturing readiness

**This design cannot be sent to a chip factory as it is.** It is RTL
(SystemVerilog source) that passes simulation, with trial layouts. A factory
needs a finished, checked layout of a complete chip, and there is none.

## What has been checked

- Simulation with Verilator: the official RISC-V tests (236 cases), 400,000
  floating-point vectors, 300 GPU kernels, random operations on the
  quantum-like unit, firmware using the GPU, NPU, TPU and quantum-like cores,
  and an OpenSBI boot. A minimal Linux boots in simulation.
- Generic synthesis with sv2v and Yosys (`hw/synth/synth.sh`): the design (measured
  before the quantum-like unit was added) turns
  into logic with no real latches. With the shared cache cut to 2 sets of 2
  ways it is about 454,000 generic cells: CPU core 308,000 (including its
  instruction cache, data cache and TLB as flip-flops), TPU 56,000, FPU 41,000,
  GPU 19,000, NPU 17,000, the rest under 15,000. These are not gates of any real
  process and say nothing about area, speed or power.
- A trial layout on SkyWater 130 nm with OpenROAD (`hw/pd/run.sh`): the CPU
  cluster, GPU and neural engine are built as blocks, then placed and wired on
  one die. It leaves out the CPU caches and most of the shared cache, has no
  pads and has not passed design rule or layout-against-schematic checks.

## What is missing before a chip can be made

| Area | Missing |
|---|---|
| Memories | The shared cache, instruction and data caches and GPU program memory are read combinationally. They must be redesigned around the factory's SRAM macros |
| External memory | No DRAM controller or PHY. The SoC ends at an AXI port |
| Physical interface | No pads, I/O cells, PLL, clock or reset tree, or power plan |
| Timing | No constraints and no timing analysis. Long paths, for example in the FPU and the integer and GPU dividers, have not been examined |
| Test and debug | No scan chains, memory BIST or RISC-V debug module |
| CPU | No PMP (memory protection) and no misaligned access support |
| Verification | No FPGA prototype, formal proofs, coverage measurement or gate-level simulation |
| Layout | No final floorplan or pads; antenna violations not fixed; no DRC/LVS sign-off |

## A sensible order

1. Run it on an FPGA with that board's DRAM controller.
2. Redesign the memories for synchronous SRAM and meet timing on the FPGA.
3. Pick a process with an open design kit and take it through an open RTL-to-GDS
   flow, or work with a design house.
4. Make a small test chip on a shared wafer run before anything larger.

## Licence

Everything in this archive is Wattstone's own work under Apache 2.0 (see
`LICENSE` and `NOTICE`). That licence covers the source; it is not a statement
about patents held by others, and RISC-V's name and logo have their own terms.
