"""Checks wsai.py's tiling against plain Python, with a stand-in for the TPU."""
import os
import random
import struct

import wsai


class Stand(wsai.Device):
    def __init__(self):
        self.fd = os.open(os.devnull, os.O_RDWR)
        self.buffer = bytearray(wsai.NEEDED)

    def _run(self, tiles):
        signed = lambda at: struct.unpack_from("64b", self.buffer, at)
        out = [0] * 64
        for t in range(tiles):
            a, b = signed(wsai.A_AT + 64 * t), signed(wsai.B_AT + 64 * t)
            for r in range(8):
                for k in range(8):
                    out[8 * r + k] += sum(a[8 * r + j] * b[8 * j + k] for j in range(8))
        return out


rng = random.Random(1)
for rows, inner, cols in ((1, 2, 1), (8, 8, 8), (11, 2100, 3)):
    a = [[rng.randint(-128, 127) for _ in range(inner)] for _ in range(rows)]
    b = [[rng.randint(-128, 127) for _ in range(cols)] for _ in range(inner)]
    want = [[sum(a[r][j] * b[j][k] for j in range(inner)) for k in range(cols)] for r in range(rows)]
    assert Stand().matmul(a, b) == want, (rows, inner, cols)
print("wsai.py: ok")
