# Wattstone in the browser

A JavaScript model of the chip in `hw/rtl`, with a web page to boot software on it.

It follows the RTL's memory map and device registers, but it is an
instruction-level model: it does not reproduce timing, and passing here is not
proof that the hardware passes. It adds one thing the chip does not have, a
read-only virtio disk for ISO images. It also has an FPU, which the chip does not yet have.

## Run it

    web/build.sh <OpenSBI v1.9 checkout>     # needs clang and lld, or set CROSS_COMPILE
    python3 -m http.server -d web            # then open http://localhost:8000

## Test it

    node web/test/boot.js selftest
    node web/test/boot.js sbi
    node web/test/boot.js linux <Image>
    node web/test/boot.js iso <file.iso>
    node web/test/isa.js <riscv-tests ELF files>

## Screen, keyboard and mouse

Booting a kernel or ISO also gives it a 1024×768 screen (`simple-framebuffer`,
so Linux needs `CONFIG_DRM_SIMPLEDRM`) and a virtio keyboard and pointer
(`CONFIG_VIRTIO_INPUT`, `CONFIG_VIRTIO_MMIO`). The model also has F and D
floating point (`fpu.js`). None of these are in the SystemVerilog yet.
There is no 3D acceleration, and no writable disk.
