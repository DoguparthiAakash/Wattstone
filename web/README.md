# Wattstone in the browser

A JavaScript model of the chip in `hw/rtl`, with a web page to boot software on it.

It follows the RTL's memory map and device registers, but it is an
instruction-level model: it does not reproduce timing, and passing here is not
proof that the hardware passes. It adds things the chip does not have: a CD
and a hard disk (virtio), a screen, a keyboard and a mouse.

## The page

Set up the machine (CD image, hard disk, memory, firmware), then start the
CD's kernel or the UEFI firmware. While it runs you can pause, reset, go full
screen, take a screenshot, **save the whole machine** and resume it later, and
download the hard disk. Saved states and disks are `.zip` files that this page
reads back. The CD is not inside them, so choose the same one when restoring.
The hard disk lives in memory until you download it. There is no network.

## Run it

    web/build.sh <OpenSBI v1.9 checkout>     # needs clang and lld, or set CROSS_COMPILE
    python3 -m http.server -d web            # then open http://localhost:8000

## Test it

    node web/test/boot.js selftest
    node web/test/boot.js sbi
    node web/test/boot.js state              # save, restore, carry on
    node web/test/boot.js linux <Image>
    node web/test/boot.js iso <file.iso>
    node web/test/isa.js <riscv-tests ELF files>
    node web/test/jit.js                     # translated code against interpreted

## Speed

Code that runs often is translated into JavaScript (`jit.js`); the rest, and
anything unusual such as system or floating-point instructions, is interpreted.
On the small kernels in `sw/bench` under Node this runs 3 to 6 times faster
than interpreting alone. A whole operating system gains less, because much of
what it does is not a tight loop. If the page forbids turning text into code,
everything is interpreted and the status line says so.

## Screen, keyboard and mouse

Booting a kernel or ISO also gives it a 1024×768 screen (`simple-framebuffer`,
so Linux needs `CONFIG_DRM_SIMPLEDRM`) and a virtio keyboard and pointer
(`CONFIG_VIRTIO_INPUT`, `CONFIG_VIRTIO_MMIO`). The model also has F and D
floating point (`fpu.js`) and the four quantum-like cores. Floating point is also in the chip (`wattcore_fpu.sv`, checked against
`fpu.js`). The screen, keyboard and pointer are not in the SystemVerilog yet.
There is no 3D acceleration.

## UEFI firmware

`sw/firmware/uboot/build.sh <U-Boot v2026.10 tree> <out>` builds U-Boot
(GPL-2.0, built from its own sources) to run under OpenSBI. Choose the
resulting `u-boot.bin` in the page to boot an ISO through UEFI, or to open the
`eficonfig` setup menu. There is no legacy BIOS; that exists only on x86.
Rocky Linux's installer needs this route: started from the CD's kernel instead,
it fails with "Could not determine system architecture" because there is no UEFI.

    node web/test/boot.js setup <u-boot.bin>
    node web/test/boot.js uefi  <u-boot.bin> <file.iso>
