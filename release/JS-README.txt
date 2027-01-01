Wattstone: JavaScript model of the chip
=======================================

In this folder, run

    python3 -m http.server

and open http://localhost:8000 in a current browser.

To check the model without a browser (needs Node.js):

    node test/boot.js selftest
    node test/boot.js sbi

This is a behavioural model written in JavaScript. It has the chip's memory map
and device registers, plus a CD, hard disk, screen, keyboard and pointer that
the hardware design does not have. It does not reproduce timing and is not a
netlist: nothing can be manufactured from it.

UEFI needs U-Boot, which is GPL-2.0 and not included. Build it from the
Wattstone repository with sw/firmware/uboot/build.sh and choose the resulting
u-boot.bin in the page. OpenSBI (dist/) is BSD-2-Clause, see
dist/OPENSBI-LICENSE.txt. Everything else is Apache-2.0, see LICENSE.
