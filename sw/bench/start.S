# SPDX-License-Identifier: Apache-2.0
# Runs main and reports its result to the testbench: 1 passes.
    .section .text.start
    .globl _start
_start:
    li sp, 0x800F0000
    call main
    la t0, tohost
    sd a0, 0(t0)
1:  j 1b

    .section .bss
    .align 3
    .globl tohost
tohost:
    .dword 0
