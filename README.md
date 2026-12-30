<div align="center">
  <img src="assets/wattstone-logo.svg" width="1000" alt="Wattstone" />
  <p><strong>An open-source RISC-V system on chip: CPU, GPU and neural engine sharing one memory</strong></p>
</div>

---

## The chip

Five sections around one shared memory. Each section is one folder under
[`hw/rtl/`](hw/rtl/), and the top level
([`soc/wattstone_soc.sv`](hw/rtl/soc/wattstone_soc.sv)) only connects them.

```mermaid
flowchart TB
    CPU["CPU cluster<br/>Wattcore RV64GC, FPU, caches"]
    GPU["GPU<br/>4-lane SIMT"]
    NE["Neural engine<br/>INT8 NPU + systolic TPU"]
    PER["Peripherals<br/>timer, interrupts, serial port"]
    FAB["Fabric<br/>arbiter + shared cache"]
    DDR[("External memory<br/>(AXI port)")]
    CPU -- registers --> PER
    PER -- registers --> GPU
    PER -- registers --> NE
    CPU --> FAB
    GPU --> FAB
    NE --> FAB
    FAB --> DDR
```

| Section | Folder | What it is |
|---|---|---|
| CPU cluster | `hw/rtl/cpu` | One Wattcore: 64-bit RISC-V (RV64GC), machine, supervisor and user modes, Sv39 virtual memory, 4 KB instruction cache, 4 KB data cache. Multi-cycle, not pipelined |
| GPU | `hw/rtl/gpu` | Four lanes running the same program on different data |
| Neural engine | `hw/rtl/neural` | An 8x8 INT8 matrix unit and an 8x8 systolic array |
| Fabric | `hw/rtl/fabric` | Arbiter and shared system level cache |
| Peripherals | `hw/rtl/peripherals` | Timer, interrupt controller, 16550-style serial port, address map |

## On the die

The layout flow ([`hw/pd/`](hw/pd/)) finishes the CPU cluster, GPU and neural
engine as blocks, then places them on one die and wires them through the fabric:

```
+------------------+-----------+------------------+
|                  |    GPU    |                  |
|   CPU cluster    +-----------+  Neural engine   |
|                  |                              |
+------------------+------------------------------+
|        Fabric: shared cache and arbiter         |
+-------------------------------------------------+
|              Peripherals and pins               |
+-------------------------------------------------+
```

It is a trial layout on the open SkyWater 130 nm process, not something a
factory could make: see [release/MANUFACTURING.md](release/MANUFACTURING.md).

## What works today

- **Simulation** with Verilator: official RISC-V instruction tests, random tests
  of the GPU, FPU and fabric, firmware driving the GPU, NPU and TPU, an OpenSBI
  boot and a minimal Linux 6.18 boot.
- **In a browser:** [`web/`](web/README.md) is a JavaScript model of the chip
  that boots RISC-V Linux.
- **Synthesis** with sv2v and Yosys.

The GPU has no graphics hardware and no Linux driver. The neural engine is used
from programs through [`sw/ai`](sw/ai/README.md). Wattstone has not run on an
FPGA or in silicon, and it is far slower than commercial processors.

## Repository

```
hw/rtl/     the chip, one folder per section (files.f lists every source file)
hw/sim/     testbenches and `make test`
hw/synth/   generic synthesis
hw/pd/      block-by-block layout (GDSII)
sw/         firmware, boot tests, Linux build scripts, AI library, benchmarks
web/        the browser model
release/    packaging and manufacturing notes
docs/       testing guide
```

## Run the tests

```sh
make -C hw/sim test RISCV_TESTS=/path/to/riscv-tests
```

See [docs/TESTING.md](docs/TESTING.md) for the tools needed.

## Licence

[Apache 2.0](LICENSE). Every file of the chip is Wattstone's own work.
[XiangShan](https://github.com/OpenXiangShan/XiangShan) served as a reference;
none of its code is included.

## Contributing

Put new logic in the folder of its section, add it to `hw/rtl/files.f`, and run
the tests.
