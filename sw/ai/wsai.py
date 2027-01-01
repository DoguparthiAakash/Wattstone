"""Matrix multiplication on Wattstone's TPU from Python, with no kernel driver.

    import wsai
    with wsai.Device() as tpu:
        c = tpu.matmul([[1, 2]], [[3], [4]])      # [[11]]

Inputs are signed 8-bit values (lists of rows, or NumPy int8 arrays); the
result holds 32-bit sums, as a list of rows, or a NumPy array if the inputs
were. It needs root, because it maps /dev/mem. It is the same method as
wsai.c. Copyright the Wattstone authors. Apache License 2.0.
"""
import fcntl
import glob
import mmap
import os
import struct

TPU_BASE = 0x60000000
CTRL, STATUS, A, B, C, TILES = 0, 4, 8, 12, 16, 20
MAX_TILES = 255
A_AT, B_AT, C_AT = 0, 64 * MAX_TILES, 128 * MAX_TILES
NEEDED = C_AT + 256


class Device:
    def __init__(self):
        nodes = glob.glob("/proc/device-tree/soc/ai-memory@*/reg")
        if not nodes:
            raise OSError("this machine has no Wattstone AI memory")
        with open(nodes[0], "rb") as node:
            base, size = struct.unpack(">QQ", node.read(16))
        if size < NEEDED:
            raise OSError("the AI memory region is too small")
        self.physical = base
        self.fd = os.open("/dev/mem", os.O_RDWR | os.O_SYNC)
        self.registers = mmap.mmap(self.fd, 4096, offset=TPU_BASE)
        self.words = memoryview(self.registers).cast("I")     # one access per register
        self.buffer = mmap.mmap(self.fd, (NEEDED + 4095) & ~4095, offset=base)

    def __enter__(self):
        return self

    def __exit__(self, *error):
        self.close()

    def close(self):
        self.words.release()
        self.registers.close()
        self.buffer.close()
        os.close(self.fd)

    def _run(self, tiles):
        """Start the job in the buffer and return its 64 results."""
        for register, value in ((A, A_AT), (B, B_AT), (C, C_AT)):
            self.words[register // 4] = self.physical + value
        self.words[TILES // 4] = tiles
        self.words[CTRL // 4] = 1
        while True:
            status = self.words[STATUS // 4]
            if status & 1:
                break
        if status & 2:
            raise OSError("the TPU reported a memory error")
        return struct.unpack("<64i", self.buffer[C_AT:C_AT + 256])

    def matmul(self, a, b):
        numpy = None
        if hasattr(a, "dtype"):
            import numpy
        rows, inner, cols = len(a), len(b), len(b[0])
        if any(len(row) != inner for row in a) or any(len(row) != cols for row in b):
            raise ValueError("the matrices do not fit together")

        def tile(matrix, height, width, row, col):
            out = bytearray(64)
            for r in range(min(8, height - row)):
                for k in range(min(8, width - col)):
                    value = int(matrix[row + r][col + k])
                    if not -128 <= value <= 127:
                        raise ValueError("values must fit in a signed 8-bit integer")
                    out[8 * r + k] = value & 255
            return bytes(out)

        c = [[0] * cols for _ in range(rows)]
        fcntl.flock(self.fd, fcntl.LOCK_EX)                   # one program at a time
        try:
            for row in range(0, rows, 8):
                for col in range(0, cols, 8):
                    total = [0] * 64
                    for done in range(0, inner, 8 * MAX_TILES):
                        tiles = min(MAX_TILES, (inner - done + 7) // 8)
                        for t in range(tiles):
                            at = done + 8 * t
                            self.buffer[A_AT + 64 * t:A_AT + 64 * t + 64] = tile(a, rows, inner, row, at)
                            self.buffer[B_AT + 64 * t:B_AT + 64 * t + 64] = tile(b, inner, cols, at, col)
                        total = [x + y for x, y in zip(total, self._run(tiles))]
                    for r in range(min(8, rows - row)):
                        for k in range(min(8, cols - col)):
                            c[row + r][col + k] = (total[8 * r + k] + 2**31) % 2**32 - 2**31
        finally:
            fcntl.flock(self.fd, fcntl.LOCK_UN)
        return numpy.array(c, dtype=numpy.int32) if numpy else c
