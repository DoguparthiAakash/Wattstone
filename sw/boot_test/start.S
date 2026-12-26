/* Supervisor-mode entry. OpenSBI passes a0 = hart ID, a1 = device tree. */
    .section .text.start
    .globl _start
_start:
    la sp, stack_top
1:  la t0, __bss_start
    la t1, __bss_end
2:  bgeu t0, t1, 3f
    sd zero, 0(t0)
    addi t0, t0, 8
    j 2b
3:  call main
    li t0, 0x00100004      /* test exit register */
    sw a0, 0(t0)
4:  j 4b
