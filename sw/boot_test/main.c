/*
 * A stand-in for an operating system kernel: runs in supervisor mode on top of
 * OpenSBI and checks the services Linux needs early in boot.
 */
#include <stdint.h>

#define SBI_BASE  0x10
#define SBI_TIME  0x54494D45
#define SBI_DBCN  0x4442434E

struct sbiret { long error, value; };

static struct sbiret sbi_call(long ext, long fn, long arg0)
{
    register long a0 __asm__("a0") = arg0;
    register long a1 __asm__("a1") = 0;
    register long a6 __asm__("a6") = fn;
    register long a7 __asm__("a7") = ext;
    __asm__ volatile ("ecall" : "+r"(a0), "+r"(a1) : "r"(a6), "r"(a7) : "memory");
    return (struct sbiret){ a0, a1 };
}

static void print(const char *s)
{
    while (*s) sbi_call(SBI_DBCN, 2, *s++);     /* console write byte */
}

#define csr_read(c) __extension__ ({ uint64_t v; __asm__ volatile ("csrr %0, " #c : "=r"(v)); v; })
#define csr_write(c, v) __asm__ volatile ("csrw " #c ", %0" :: "r"((uint64_t)(v)))

static volatile unsigned timer_irqs, bad_traps;

__attribute__((interrupt("supervisor"), aligned(4)))
static void trap_handler(void)
{
    if (csr_read(scause) == (1ull << 63 | 5)) {
        timer_irqs++;
        sbi_call(SBI_TIME, 0, -1);              /* no further timer */
    } else {
        bad_traps++;
        csr_write(sie, 0);
    }
}

static uint32_t big_endian(uint32_t x)
{
    return x << 24 | (x & 0xFF00) << 8 | (x >> 8 & 0xFF00) | x >> 24;
}

int main(uint64_t hart, const uint32_t *fdt)
{
    print("payload: running in supervisor mode\n");

    if (hart != 0) return 1;
    if (big_endian(fdt[0]) != 0xD00DFEED) return 2;          /* device tree */
    struct sbiret version = sbi_call(SBI_BASE, 0, 0);
    if (version.error || version.value == 0) return 3;
    if (sbi_call(SBI_BASE, 3, SBI_TIME).value == 0) return 4;
    if (sbi_call(SBI_BASE, 3, SBI_DBCN).value == 0) return 5;

    csr_write(stvec, (uintptr_t)trap_handler);
    csr_write(sie, 1u << 5);                                 /* timer */
    uint64_t start = csr_read(time);
    if (sbi_call(SBI_TIME, 0, start + 5000).error) return 6;
    __asm__ volatile ("csrsi sstatus, 2");

    while (!timer_irqs)
        if (csr_read(time) - start > 2000000) return 7;
    if (csr_read(time) - start < 5000) return 8;             /* fired early */
    __asm__ volatile ("csrci sstatus, 2");
    if (bad_traps || timer_irqs != 1) return 9;

    print("payload: all checks passed\n");
    return 0;
}
