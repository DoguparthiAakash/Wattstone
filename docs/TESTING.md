# Testing Wattstone

Everything here is simulation. Nothing has been synthesized or run on an FPGA.

## Run the tests (Ubuntu 24.04)

```sh
sudo apt-get install verilator gcc-riscv64-unknown-elf picolibc-riscv64-unknown-elf device-tree-compiler make python3 git
git clone https://github.com/riscv-software-src/riscv-tests /tmp/riscv-tests
git -C /tmp/riscv-tests checkout d11abcf43810c3f3abcb3e033d4b7de165cd07e7
git -C /tmp/riscv-tests submodule update --init env
make -C hw/sim test RISCV_TESTS=/tmp/riscv-tests
```

## What is covered

| Target | Checks |
|---|---|
| `test-uncore` | Arbiter and cache under random traffic from four masters |
| `test-gpu` | 300 random GPU kernels (branches, loops, part blocks, memory errors, aborts) against the JavaScript model |
| `test-soc` | C firmware: GPU, NPU, TPU jobs, timer, software and PLIC interrupts, serial port in and out, with and without the instruction cache |
| `test-dts` | The Linux device tree compiles |
| `test-linux` | A minimal Linux 6.18 kernel boots to a test `/init` that checks fork, memory and timers (needs `LINUX=<source tree>` and `OPENSBI=<checkout>`) |
| `test-boot` | OpenSBI v1.9 boots and starts a supervisor-mode program that checks SBI calls and the timer interrupt (run separately, needs `OPENSBI=<checkout>` and `gcc-riscv64-linux-gnu`) |
| `test-isa` | Official rv64ui, um, ua and uc tests, bare and under Sv39, plus rv64mi and rv64si |

## Not covered

Misaligned-access, debug-trigger and PMP tests (features not implemented), FIXED/WRAP bursts, failed write-backs, timing,
area and power.

## Writing your own program

Edit `sw/firmware/main.c`. Memory map: see `hw/rtl/soc/wattstone_soc.sv`.
Return 0 from `main` to pass.
