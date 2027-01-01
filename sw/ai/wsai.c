/* See wsai.h. Copyright the Wattstone authors. Apache License 2.0. */
#define _DEFAULT_SOURCE
#include "wsai.h"

#include <fcntl.h>
#include <glob.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/file.h>
#include <sys/mman.h>
#include <unistd.h>

#define TPU_BASE   0x60000000ull
#define TPU_CTRL   0
#define TPU_STATUS 1
#define TPU_A      2
#define TPU_B      3
#define TPU_C      4
#define TPU_TILES  5
#define MAX_TILES  255                    /* per job */

/* One job's buffers: the A tiles, the B tiles, then the 8x8 result. */
#define A_AT 0
#define B_AT (64 * MAX_TILES)
#define C_AT (128 * MAX_TILES)
#define NEEDED (C_AT + 256)

struct wsai {
    int fd;
    volatile uint32_t *regs;
    volatile uint8_t *buffer;
    uint32_t physical;                    /* address of buffer */
};

/* The region's address and size are two big-endian 64-bit numbers. */
static int find_memory(uint64_t *base, uint64_t *size)
{
    glob_t found;
    uint8_t reg[16];
    int ok = 0;
    if (glob("/proc/device-tree/soc/ai-memory@*/reg", 0, NULL, &found) != 0)
        return 0;
    FILE *file = fopen(found.gl_pathv[0], "rb");
    if (file) {
        ok = fread(reg, 1, sizeof reg, file) == sizeof reg;
        fclose(file);
    }
    globfree(&found);
    *base = *size = 0;
    for (int i = 0; i < 8; i++) {
        *base = *base << 8 | reg[i];
        *size = *size << 8 | reg[8 + i];
    }
    return ok;
}

wsai *wsai_open(void)
{
    uint64_t base, size;
    if (!find_memory(&base, &size) || size < NEEDED)
        return NULL;
    wsai *device = malloc(sizeof *device);
    if (!device)
        return NULL;
    device->physical = (uint32_t)base;
    device->fd = open("/dev/mem", O_RDWR | O_SYNC);
    if (device->fd < 0) {
        free(device);
        return NULL;
    }
    void *regs = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, device->fd, TPU_BASE);
    void *buffer = mmap(NULL, NEEDED, PROT_READ | PROT_WRITE, MAP_SHARED, device->fd, (off_t)base);
    if (regs == MAP_FAILED || buffer == MAP_FAILED) {
        close(device->fd);
        free(device);
        return NULL;
    }
    device->regs = regs;
    device->buffer = buffer;
    return device;
}

void wsai_close(wsai *device)
{
    if (!device)
        return;
    munmap((void *)device->regs, 4096);
    munmap((void *)device->buffer, NEEDED);
    close(device->fd);
    free(device);
}

/* Copy the 8x8 block of a matrix at (row, col), with zeros past its edges. */
static void load_tile(volatile uint8_t *to, const int8_t *from, size_t rows,
                      size_t cols, size_t row, size_t col)
{
    for (size_t r = 0; r < 8; r++)
        for (size_t k = 0; k < 8; k++)
            to[8 * r + k] = (row + r < rows && col + k < cols)
                          ? (uint8_t)from[(row + r) * cols + col + k] : 0;
}

int wsai_matmul_s8(wsai *device, size_t rows, size_t inner, size_t cols,
                   const int8_t *a, const int8_t *b, int32_t *c)
{
    volatile uint32_t *regs = device->regs;
    volatile const uint32_t *result = (volatile const uint32_t *)(device->buffer + C_AT);
    int status = 0;

    flock(device->fd, LOCK_EX);           /* one program on the TPU at a time */
    for (size_t row = 0; row < rows && status == 0; row += 8) {
        for (size_t col = 0; col < cols && status == 0; col += 8) {
            uint32_t sum[64] = {0};
            for (size_t done = 0; done < inner && status == 0; done += 8 * MAX_TILES) {
                size_t tiles = (inner - done + 7) / 8;
                if (tiles > MAX_TILES)
                    tiles = MAX_TILES;
                for (size_t t = 0; t < tiles; t++) {
                    load_tile(device->buffer + A_AT + 64 * t, a, rows, inner, row, done + 8 * t);
                    load_tile(device->buffer + B_AT + 64 * t, b, inner, cols, done + 8 * t, col);
                }
                __sync_synchronize();
                regs[TPU_A] = device->physical + A_AT;
                regs[TPU_B] = device->physical + B_AT;
                regs[TPU_C] = device->physical + C_AT;
                regs[TPU_TILES] = (uint32_t)tiles;
                regs[TPU_CTRL] = 1;
                uint32_t state;
                do state = regs[TPU_STATUS]; while (!(state & 1));
                __sync_synchronize();
                if (state & 2)
                    status = -1;
                for (int i = 0; i < 64; i++)
                    sum[i] += result[i];
            }
            for (size_t r = 0; r < 8 && row + r < rows; r++)
                for (size_t k = 0; k < 8 && col + k < cols; k++)
                    c[(row + r) * cols + col + k] = (int32_t)sum[8 * r + k];
        }
    }
    flock(device->fd, LOCK_UN);
    return status;
}
