# Third-party code

The hardware in `hw/rtl/` is Wattstone's own, under the root LICENSE. Copies of
other projects that earlier versions carried (XiangShan, CoralNPU, OpenGPU,
tiny-gpu) have been removed; none was part of any build.

The browser model ships with OpenSBI (BSD-2-Clause) and, for UEFI, can use
U-Boot (GPL-2.0), built by `sw/firmware/uboot`. Those keep their own terms.
