#include <stdint.h>

#define REG(a)      (*(volatile uint32_t *)(a))
#define REG8(a)     (*(volatile uint8_t *)(a))
#define UART_DATA   REG8(0x10000000u)   /* receive / transmit; divisor low */
#define UART_IER    REG8(0x10000001u)   /* interrupt enable; divisor high */
#define UART_IIR    REG8(0x10000002u)   /* interrupt id (read), FIFO control */
#define UART_LCR    REG8(0x10000003u)
#define UART_LSR    REG8(0x10000005u)
#define TEST_INPUT  REG(0x00100008u)    /* asks the testbench to type */

#define PLIC_PRIO(n)  REG(0x0C000000u + 4 * (n))
#define PLIC_PENDING  REG(0x0C001000u)
#define PLIC_ENABLE(c)    REG(0x0C002000u + 0x80 * (c))
#define PLIC_THRESHOLD(c) REG(0x0C200000u + 0x1000 * (c))
#define PLIC_CLAIM(c)     REG(0x0C200004u + 0x1000 * (c))
#define IRQ_NPU   2
#define IRQ_UART  10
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

#define QPU(core, r)  REG(0x70000000u + 0x100u * (core) + (r))
#define QPU_CTRL    0x00
#define QPU_GATE    0x04
#define QPU_STATUS  0x08
#define QPU_MEASURE 0x0C
#define QPU_RESULT  0x14
#define QPU_AMP(i)  (0x40 + 4 * (i))
#define QGATE_X 0
#define QGATE_H 3
#define QGATE(op, target)  ((op) | (target) << 8)
#define QCONTROL(qubit)    (1u << 14 | (qubit) << 12)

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
    while (*s) {
        while (!(UART_LSR & 0x20)) { }      /* wait for the FIFO to drain */
        UART_DATA = (uint8_t)*s++;
    }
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

static int qpu_wait(unsigned core)
{
    unsigned tries = 10000;
    while (QPU(core, QPU_STATUS) & 1)
        if (--tries == 0) return 0;
    return 1;
}

/* On each of the four cores, entangle all four qubits: H, then a chain of
   controlled X. Only |0000> and |1111> may remain, and a measurement must
   give one of the two. */
static int qpu_test(void)
{
    for (unsigned core = 0; core < 4; core++) {
        QPU(core, QPU_CTRL) = 1;
        QPU(core, QPU_GATE) = QGATE(QGATE_H, 0);
        if (!qpu_wait(core)) return 24;
        for (unsigned q = 1; q < 4; q++) {
            QPU(core, QPU_GATE) = QGATE(QGATE_X, q) | QCONTROL(q - 1);
            if (!qpu_wait(core)) return 24;
        }
        for (unsigned i = 0; i < 16; i++)
            if (QPU(core, QPU_AMP(i)) != (i == 0 || i == 15 ? 11585u : 0u)) return 25;
        QPU(core, QPU_MEASURE) = 1;
        if (!qpu_wait(core)) return 24;
        uint32_t found = QPU(core, QPU_RESULT);
        if (found != 0 && found != 15) return 26;
        if (QPU(core, QPU_AMP(found)) != 16384u) return 27;
    }
    return 0;
}

#define CLINT_MSIP     REG(0x02000000u)
#define CLINT_MTIMECMP (*(volatile uint64_t *)0x02004000u)
#define CLINT_MTIME    (*(volatile uint64_t *)0x0200BFF8u)

#define csr_write(c, v) __asm__ volatile ("csrw " #c ", %0" :: "r"((uint64_t)(v)))
#define csr_read(c) __extension__ ({ uint64_t v; __asm__ volatile ("csrr %0, " #c : "=r"(v)); v; })

static volatile unsigned timer_irqs, soft_irqs, npu_irqs, tx_irqs, bad_traps;
static volatile unsigned received;
static volatile char input[8];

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
    } else if (cause == (1ull << 63 | 11)) {    /* from the PLIC */
        uint32_t id = PLIC_CLAIM(0);
        if (id == IRQ_NPU) {
            if (!(NPU_STATUS & 1)) bad_traps++;   /* must really be done */
            npu_irqs++;
            PLIC_ENABLE(0) &= ~(1u << IRQ_NPU);   /* stays high until restarted */
        } else if (id == IRQ_UART) {
            uint8_t why = UART_IIR & 0x0F;
            if (why == 4) {
                while (UART_LSR & 1) {
                    char c = (char)UART_DATA;
                    if (received < sizeof input) input[received++] = c;
                }
            } else if (why == 2) {
                tx_irqs++;
                UART_IER = 0;
            }
        } else {
            bad_traps++;
        }
        PLIC_CLAIM(0) = id;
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

    PLIC_PRIO(IRQ_NPU) = 1;
    PLIC_PRIO(IRQ_UART) = 2;
    PLIC_THRESHOLD(0) = 0;
    /* The PLIC still remembers the last job: restart the NPU and discard
       that stale request before letting interrupts in. */
    __asm__ volatile ("csrci mstatus, 8");
    NPU_CTRL = 1;               /* sleep until the NPU says it is done */
    PLIC_ENABLE(0) = 1u << IRQ_NPU;
    PLIC_CLAIM(0) = PLIC_CLAIM(0);
    __asm__ volatile ("csrsi mstatus, 8");
    tries = 100000;
    while (!npu_irqs) {
        __asm__ volatile ("wfi");
        if (--tries == 0) return 13;
    }

    PLIC_ENABLE(0) = 1u << IRQ_UART;
    UART_IER = 2;               /* transmitter empty */
    tries = 100000;
    while (!tx_irqs)
        if (--tries == 0) return 15;

    UART_IER = 1;               /* receive */
    TEST_INPUT = 1;
    tries = 100000;
    while (received < 3)
        if (--tries == 0) return 16;
    if (input[0] != 'o' || input[1] != 'k' || input[2] != '\n') return 17;
    UART_IER = 0;

    __asm__ volatile ("csrci mstatus, 8");

    /* Supervisor context: a finished NPU job must show up as mip.SEIP. */
    if (csr_read(mip) & (1u << 9)) return 18;
    PLIC_ENABLE(1) = 1u << IRQ_NPU;
    PLIC_THRESHOLD(1) = 1;      /* priority 1 is masked by threshold 1 */
    if (csr_read(mip) & (1u << 9)) return 19;
    PLIC_THRESHOLD(1) = 0;
    if (!(csr_read(mip) & (1u << 9))) return 20;
    if (PLIC_CLAIM(1) != IRQ_NPU) return 21;
    if (csr_read(mip) & (1u << 9)) return 22;
    PLIC_CLAIM(1) = IRQ_NPU;
    PLIC_ENABLE(1) = 0;

    return (bad_traps || timer_irqs != 3 || soft_irqs != 1 || npu_irqs != 1) ? 14 : 0;
}

int main(void)
{
    UART_LCR = 0x80;            /* divisor latch: 16 clocks per bit */
    UART_DATA = 1;
    UART_IER = 0;
    UART_LCR = 0x03;            /* 8N1 */
    UART_IIR = 0x07;            /* enable and clear the FIFOs */

    print("Wattstone: RISC-V core running\n");

    GPU_CTRL = 2; /* reset */
    for (unsigned i = 0; i < sizeof matadd / sizeof matadd[0]; i++)
        GPU_PROG[i] = matadd[i];
    for (unsigned i = 0, a = 1, b = 2; i < N; i++, a += 4, b += 7) {
        buf[i] = a;
        buf[N + i] = b;
        buf[2 * N + i] = 0;
    }
    for (unsigned i = 0; i < N; i++)          /* cache the result area */
        if (*(volatile __typeof__(buf[0]) *)&buf[2 * N + i] != 0) return 23;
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

    err = qpu_test();
    if (err) return err;
    print("Wattstone: quantum-like cores verified\n");

    err = irq_test();
    if (err) return err;
    print("Wattstone: interrupts and serial port verified\n");
    while (!(UART_LSR & 0x40)) { }      /* let the last character leave */
    return 0;
}
