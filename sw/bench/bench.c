// SPDX-License-Identifier: Apache-2.0
// Small kernels for comparing CPU designs in simulation. Build one with
// -DKERNEL=n. EXPECT is the answer the same source gives on the build machine;
// with -DPRINT it is a host program that prints it.
#include <stdint.h>

#define N 1024
static uint64_t a[N], b[N];
static volatile uint64_t seed = 0x9E3779B97F4A7C15ull;

static uint64_t mix(uint64_t x) { x ^= x << 13; x ^= x >> 7; return x ^ (x << 17); }

__attribute__((noinline)) static uint64_t kernel(void)
{
    uint64_t x = seed, sum = 0;
    for (int i = 0; i < N; i++) a[i] = x = mix(x);
#if KERNEL == 0             /* arithmetic in registers */
    for (int i = 0; i < 20000; i++) sum += x = mix(x + i);
#elif KERNEL == 1           /* copying and reading memory */
    for (int r = 0; r < 8; r++) {
        for (int i = 0; i < N; i++) b[i] = a[i] + r;
        for (int i = 0; i < N; i++) sum += b[i] ^ a[(i + 1) % N];
    }
#elif KERNEL == 2           /* 32 x 32 integer matrix product */
    for (int i = 0; i < 32; i++)
        for (int j = 0; j < 32; j++) {
            int64_t t = 0;
            for (int k = 0; k < 32; k++)
                t += (int64_t)(int8_t)a[i * 32 + k] * (int8_t)(a[k * 32 + j] >> 8);
            sum += (uint64_t)t * (i + 31 * j + 1);
        }
#else                       /* branches and pointer following */
    for (int i = 0; i < N; i++) b[i] = (i * 421u + 7u) % N;
    uint64_t p = 0;
    for (int i = 0; i < 30000; i++) {
        p = b[p];
        if (a[p] & 1) sum += p;
        else if (a[p] & 2) sum ^= a[p];
        else sum -= 3;
    }
#endif
    return sum;
}

#ifdef PRINT
#include <stdio.h>
int main(void) { printf("0x%llxull\n", (unsigned long long)kernel()); return 0; }
#else
int main(void) { return kernel() == EXPECT ? 1 : 3; }
#endif
