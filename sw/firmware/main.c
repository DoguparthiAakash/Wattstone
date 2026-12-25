#include <stdint.h>

#define REG(a)      (*(volatile uint32_t *)(a))
#define CONSOLE     REG(0x10000000u)
#define GPU_CTRL    REG(0x30000000u)
#define GPU_STATUS  REG(0x30000004u)
#define GPU_THREADS REG(0x30000008u)
#define GPU_PROG    ((volatile uint32_t *)0x30001000u)
#define GPU_BASE    REG(0x3000000Cu)

#define N 8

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
static volatile uint8_t buf[3 * N];

static void print(const char *s)
{
    while (*s) CONSOLE = (uint32_t)*s++;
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
    return 0;
}
