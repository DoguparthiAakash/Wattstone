    .section .text.start
    .globl _start
_start:
    li sp, 0x80010000
    call main
    li t0, 0x10000004      /* exit register */
    sw a0, 0(t0)
1:  j 1b
