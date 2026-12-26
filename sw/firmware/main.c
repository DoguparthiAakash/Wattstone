#include <stdint.h>

#define REG(a)      (*(volatile uint32_t *)(a))
#define CONSOLE     REG(0x10000000u)
#define GPU_CTRL    REG(0x30000000u)
#define GPU_STATUS  REG(0x30000004u)
#define GPU_THREADS REG(0x30000008u)
#define GPU_PROG    ((volatile uint32_t *)0x30001000u)
#define GPU_BASE    REG(0x3000000Cu)

#define NPU_CTRL    REG(0x50000000u)
#define NPU_STATUS  REG(0x50000004u)
#define NPU_A       REG(0x50000008u)
#define NPU_B       REG(0x5000000Cu)
#define NPU_C       REG(0x50000010u)

#define N 8

#define TPU_CTRL    REG(0x60000000u)
#define TPU_STATUS  REG(0x60000004u)
#define TPU_A       REG(0x60000008u)
#define TPU_B       REG(0x6000000Cu)
#define TPU_C       REG(0x60000010u)
#define TPU_TILES   REG(0x60000014u)
#define TILES       4

static volatile int8_t  ta[64 * TILES] __attribute__((aligned(32)));
static volatile int8_t  tb[64 * TILES] __attribute__((aligned(32)));
static volatile int32_t tc[64] __attribute__((aligned(32)));

static volatile int8_t  ma[64] __attribute__((aligned(32)));
static volatile int8_t  mb[64] __attribute__((aligned(32)));
static volatile int32_t mc[64] __attribute__((aligned(32)));

/* Reference multiply in software, independent of any hardware multiplier. */
static int32_t mul(int32_t a, int32_t b)
{
    uint32_t x = (uint32_t)a, y = (uint32_t)b, r = 0;
    while (y) {
        if (y & 1) r += x;
        x <<= 1;
        y >>= 1;
    }
    return (int32_t)r;
}

/* Multiply two matrices on the NPU and check every element on the CPU. */
static int npu_test(int8_t seed)
{
    int8_t v = seed;
    for (unsigned i = 0; i < 64; i++) {
        ma[i] = v;          v = (int8_t)(v + 37);
        mb[i] = v;          v = (int8_t)(v + 91);
    }
    ma[0] = -128;
    mb[0] = -128;           /* extreme values */

    NPU_A = (uint32_t)ma;
    NPU_B = (uint32_t)mb;
    NPU_C = (uint32_t)mc;
    NPU_CTRL = 1;

    unsigned tries = 100000;
    while (!(NPU_STATUS & 1))
        if (--tries == 0) return 4;
    if (NPU_STATUS & 2) return 5;

    for (unsigned r = 0; r < 8; r++)
        for (unsigned c = 0; c < 8; c++) {
            int32_t want = 0;
            for (unsigned k = 0; k < 8; k++)
                want += mul(ma[8 * r + k], mb[8 * k + c]);
            if (mc[8 * r + c] != want) return 6;
        }
    return 0;
}

/* GPU kernel: c[i] = a[i] + b[i], with a at 0, b at 8, c at 16 */
static const uint16_t matadd[] = {
    0x50DE, /* MUL R0, R13, R14 */
    0x300F, /* ADD R0, R0, R15  */
    0x9100, /* CONST R1, #0     */
    0x9208, /* CONST R2, #8     */
    0x9310, /* CONST R3, #16    */
    0x3410, /* ADD R4, R1, R0   */
    0x7440, /* LDR R4, R4       */
    0x3520, /* ADD R5, R2, R0   */
    0x7550, /* LDR R5, R5       */
    0x3645, /* ADD R6, R4, R5   */
    0x3730, /* ADD R7, R3, R0   */
    0x8076, /* STR R7, R6       */
    0xF000, /* RET              */
};

/* a, b and c in shared memory; CPU and GPU both use this buffer */
static volatile uint8_t buf[3 * N] __attribute__((aligned(64)));

static void print(const char *s)
{
    while (*s) CONSOLE = (uint32_t)*s++;
}

/* 8x32 by 32x8 product on the TPU while the NPU runs, both checked on the CPU. */
static int tpu_test(void)
{
    int8_t v = 5;
    for (unsigned i = 0; i < 64 * TILES; i++) {
        ta[i] = v;          v = (int8_t)(v + 53);
        tb[i] = v;          v = (int8_t)(v + 29);
    }
    ta[0] = -128;
    tb[0] = -128;

    TPU_A = (uint32_t)(uintptr_t)ta;
    TPU_B = (uint32_t)(uintptr_t)tb;
    TPU_C = (uint32_t)(uintptr_t)tc;
    TPU_TILES = TILES;
    TPU_CTRL = 1;
    NPU_CTRL = 1;           /* reruns the last NPU job at the same time */

    unsigned tries = 100000;
    while (!(TPU_STATUS & 1) || !(NPU_STATUS & 1))
        if (--tries == 0) return 7;
    if ((TPU_STATUS | NPU_STATUS) & 2) return 8;

    for (unsigned r = 0; r < 8; r++)
        for (unsigned c = 0; c < 8; c++) {
            int32_t want = 0, npu = 0;
            for (unsigned t = 0; t < TILES; t++)
                for (unsigned k = 0; k < 8; k++)
                    want += mul(ta[64 * t + 8 * r + k], tb[64 * t + 8 * k + c]);
            for (unsigned k = 0; k < 8; k++)
                npu += mul(ma[8 * r + k], mb[8 * k + c]);
            if (tc[8 * r + c] != want) return 9;
            if (mc[8 * r + c] != npu) return 10;
        }
    return 0;
}

#define CLINT_MSIP     REG(0x02000000u)
#define CLINT_MTIMECMP (*(volatile uint64_t *)0x02004000u)
#define CLINT_MTIME    (*(volatile uint64_t *)0x0200BFF8u)
#define IRQ_ENABLE     REG(0x0200C000u)

#define csr_write(c, v) __asm__ volatile ("csrw " #c ", %0" :: "r"((uint64_t)(v)))
#define csr_read(c) __extension__ ({ uint64_t v; __asm__ volatile ("csrr %0, " #c : "=r"(v)); v; })

static volatile unsigned timer_irqs, soft_irqs, npu_irqs, bad_traps;

__attribute__((interrupt("machine"), aligned(4)))
static void trap_handler(void)
{
    uint64_t cause = csr_read(mcause);
    if (cause == (1ull << 63 | 7)) {            /* timer */
        timer_irqs++;
        CLINT_MTIMECMP = timer_irqs < 3 ? CLINT_MTIME + 500 : ~0ull;
    } else if (cause == (1ull << 63 | 3)) {     /* software */
        soft_irqs++;
        CLINT_MSIP = 0;
    } else if (cause == (1ull << 63 | 11)) {    /* accelerator finished */
        npu_irqs++;
        IRQ_ENABLE = 0;
    } else {
        bad_traps++;
        csr_write(mie, 0);
    }
}

static int irq_test(void)
{
    csr_write(mtvec, (uintptr_t)trap_handler);
    csr_write(mie, 1u << 3 | 1u << 7 | 1u << 11);
    CLINT_MTIMECMP = CLINT_MTIME + 500;
    __asm__ volatile ("csrsi mstatus, 8");

    unsigned tries = 100000;
    while (timer_irqs < 3)
        if (--tries == 0) return 11;

    CLINT_MSIP = 1;
    tries = 1000;
    while (!soft_irqs)
        if (--tries == 0) return 12;

    NPU_CTRL = 1;               /* sleep until the NPU says it is done */
    IRQ_ENABLE = 2;
    tries = 100000;
    while (!npu_irqs) {
        __asm__ volatile ("wfi");
        if (--tries == 0) return 13;
    }

    __asm__ volatile ("csrci mstatus, 8");
    return (bad_traps || timer_irqs != 3 || soft_irqs != 1 || npu_irqs != 1) ? 14 : 0;
}

int main(void)
{
    print("Wattstone: RISC-V core running\n");

    GPU_CTRL = 2; /* reset */
    for (unsigned i = 0; i < sizeof matadd / sizeof matadd[0]; i++)
        GPU_PROG[i] = matadd[i];
    for (unsigned i = 0, a = 1, b = 2; i < N; i++, a += 4, b += 7) {
        buf[i] = a;
        buf[N + i] = b;
        buf[2 * N + i] = 0;
    }
    GPU_BASE = (uint32_t)buf;
    GPU_CTRL = 0;
    GPU_THREADS = N;
    GPU_CTRL = 1; /* start */

    unsigned tries = 100000;
    while (!(GPU_STATUS & 1))
        if (--tries == 0) return 1;
    print("Wattstone: GPU job done\n");

    if (GPU_STATUS & 2) return 3;
    for (unsigned i = 0, want = 3; i < N; i++, want += 11)
        if (buf[2 * N + i] != want) return 2;

    print("Wattstone: results verified\n");

    for (int8_t seed = 1; seed < 4; seed++) {   /* back-to-back NPU jobs */
        int err = npu_test(seed);
        if (err) return err;
    }
    print("Wattstone: NPU results verified\n");

    int err = tpu_test();
    if (err) return err;
    print("Wattstone: TPU results verified\n");

    err = irq_test();
    if (err) return err;
    print("Wattstone: interrupts verified\n");
    return 0;
}
