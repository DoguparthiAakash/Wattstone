/*
 * Matrix multiplication on Wattstone's TPU, from a Linux program.
 * Copyright the Wattstone authors. Apache License 2.0.
 *
 * No kernel driver is needed: the library maps the TPU's registers and a
 * buffer region that the device tree keeps out of Linux's own memory, both
 * through /dev/mem. So programs using it must run as root.
 */
#ifndef WSAI_H
#define WSAI_H

#include <stddef.h>
#include <stdint.h>

typedef struct wsai wsai;

/* NULL if this machine has no Wattstone AI memory or /dev/mem is closed. */
wsai *wsai_open(void);
void wsai_close(wsai *device);

/*
 * c = a x b, where a is rows x inner and b is inner x cols, both signed
 * 8-bit, and c is rows x cols signed 32-bit, all row-major. Sums wrap as
 * 32-bit integers. Returns 0, or -1 if the hardware reports an error.
 */
int wsai_matmul_s8(wsai *device, size_t rows, size_t inner, size_t cols,
                   const int8_t *a, const int8_t *b, int32_t *c);

#endif
