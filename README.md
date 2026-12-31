<div align="center">
  <img src="assets/wattstone-logo.svg" width="1000" alt="Wattstone" />
  <p><strong>An open-source RISC-V system on chip: CPU, GPU and neural engine sharing one memory</strong></p>
</div>

---

## The chip

Six sections around one shared memory. Each section is one folder under
[`hw/rtl/`](hw/rtl/), and the top level
([`soc/wattstone_soc.sv`](hw/rtl/soc/wattstone_soc.sv)) only connects them.

```mermaid
flowchart TB
    CPU["CPU cluster<br/>Wattcore RV64GC, FPU, caches"]
    GPU["GPU<br/>4-lane SIMT"]
    NE["Neural engine<br/>INT8 NPU + systolic TPU"]
    PER["Peripherals<br/>timer, interrupts, serial port"]
    QPU["Quantum-like unit<br/>4 cores x 4 qubits"]
    FAB["Fabric<br/>arbiter + shared cache"]
    DDR[("External memory<br/>(AXI port)")]
    CPU -- registers --> PER
    PER -- registers --> GPU
    PER -- registers --> NE
    PER -- registers --> QPU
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
| Quantum-like unit | `hw/rtl/quantum` | Four cores that each calculate a four-qubit circuit. See below |
| Fabric | `hw/rtl/fabric` | Arbiter and shared system level cache |
| Peripherals | `hw/rtl/peripherals` | Timer, interrupt controller, 16550-style serial port, address map |

## Quantum-like cores

Each of the four cores holds the 16 complex amplitudes of four qubits and
applies gates to them (X, Y, Z, H, S, T, controlled versions, or any 2x2
matrix), then measures with a pseudo-random draw. This is ordinary digital
logic doing the arithmetic of a quantum circuit. It is **not** a quantum
computer and gives no quantum speed-up: every extra qubit doubles the memory
and the work. The four cores are separate and are not entangled with each other.
Amplitudes are fixed point with 14 fraction bits, so long circuits lose accuracy.

Registers start at `0x70000000`, core n at `+0x100*n`
([`wattstone_qcore.sv`](hw/rtl/quantum/wattstone_qcore.sv) lists them). To make
two entangled qubits (a Bell pair) from C:

```c
#define Q(r) (*(volatile uint32_t *)(0x70000000u + (r)))
Q(0x00) = 1;                             /* state |0000> */
Q(0x04) = 3;                             /* H on qubit 0 */
while (Q(0x08) & 1) {}
Q(0x04) = 0 | 1 << 8 | 1 << 14;          /* X on qubit 1, controlled by qubit 0 */
while (Q(0x08) & 1) {}
Q(0x0C) = 1;                             /* measure */
while (Q(0x08) & 1) {}
uint32_t result = Q(0x14);               /* 0 or 3 */
```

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
  of the GPU, FPU, quantum-like unit and fabric, firmware driving the
  accelerators, an OpenSBI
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
