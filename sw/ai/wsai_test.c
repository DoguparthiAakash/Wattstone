/*
 * Checks the TPU against the processor on a matrix with ragged edges and more
 * tiles than one job takes. Copyright the Wattstone authors. Apache License 2.0.
 */
#include "wsai.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>

int main(void)
{
    const size_t rows = 11, inner = 2100, cols = 13;
    mount("proc", "/proc", "proc", 0, "");            /* both already mounted on a real system, */
    mount("sysfs", "/sys", "sysfs", 0, "");           /* which keeps the device tree in the second */
    wsai *device = wsai_open();
    if (!device) {
        perror("wsai: FAIL cannot open the device");
        return 1;
    }
    int8_t *a = malloc(rows * inner), *b = malloc(inner * cols);
    int32_t *c = malloc(rows * cols * sizeof *c);
    for (size_t i = 0; i < rows * inner; i++) a[i] = (int8_t)(i * 37 + 11);
    for (size_t i = 0; i < inner * cols; i++) b[i] = (int8_t)(i * 91 + 5);
    int ok = wsai_matmul_s8(device, rows, inner, cols, a, b, c) == 0;
    for (size_t r = 0; r < rows; r++)
        for (size_t k = 0; k < cols; k++) {
            int32_t want = 0;
            for (size_t t = 0; t < inner; t++) want += a[r * inner + t] * b[t * cols + k];
            ok &= c[r * cols + k] == want;
        }
    wsai_close(device);
    puts(ok ? "wsai: TPU matrix multiply ok" : "wsai: FAIL wrong result");
    return !ok;
}
