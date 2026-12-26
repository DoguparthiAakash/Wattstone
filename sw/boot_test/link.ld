ENTRY(_start)
SECTIONS {
    . = 0x80200000;             /* where OpenSBI expects the next stage */
    .text : { *(.text.start) *(.text*) }
    .rodata : { *(.rodata*) *(.srodata*) }
    .data : { *(.data*) *(.sdata*) }
    .bss : ALIGN(8) {
        __bss_start = .;
        *(.bss*) *(.sbss*) *(COMMON)
        . = ALIGN(8);
        __bss_end = .;
    }
    . = ALIGN(16) + 0x4000;
    stack_top = .;
}
