#!/usr/bin/env python3
"""Wattstone SoC die floorplan -> GDS2 + SVG (+ PNG with Pillow).

The geometry mirrors hw/rtl: every module instantiated in
hw/rtl/soc/wattstone_soc.sv gets a block sized by its memory content, the
accelerators show their real compute structure (2x4 GPU threads, the 8x8
TPU systolic PE array, the NPU MAC row), and the whole core sits in a pad
ring with a power grid.  This is a floorplan-level view (macro blocks),
not a synthesized standard-cell layout.

The GDS stream is written by hand, with no dependencies: 1 database unit
= 1 nm, coordinates sit on a 16 um lattice, and the timestamp is fixed,
so rebuilding the script reproduces the exact same bytes.

View the .gds with KLayout (https://www.klayout.de/build.html); the .svg
and .png are rendered previews of the same geometry.
"""

import os

# ----------------------------------------------------------------- units
DBU_PER_UM = 1000            # database units per micron (1 dbu = 1 nm)
STAMP = (2026, 12, 30, 0, 0, 0)   # fixed -> byte-identical rebuilds

# GDS record types
HEADER, BGNLIB, LIBNAME, UNITS, ENDLIB = 0, 1, 2, 3, 4
BGNSTR, STRNAME, ENDSTR = 5, 6, 7
BOUNDARY, SREF, TEXT = 8, 10, 12
LAYER_R, DATATYPE, XY, ENDEL = 13, 14, 16, 17
SNAME = 18
# (record 24 / 0x18 is the legacy SPACING record - not STRING!)
TEXTTYPE, PRESENTATION = 22, 23
STRING, STRANS, MAG = 25, 26, 27
# GDS data types
D_NODATA, D_BITARRAY, D_INT2, D_INT4, D_REAL8, D_ASCII = 0, 1, 2, 3, 5, 6

# layers (see README.md)
L_DIE, L_CPU, L_SRAM, L_AXI = 0, 1, 2, 3
L_GPU, L_TPU, L_NPU, L_PERIPH, L_DDR = 4, 5, 6, 7, 8
L_PAD, L_VDD, L_VSS, L_CELL, L_TEXT = 9, 10, 11, 12, 20

DIE_W, DIE_H = 2000, 2000    # um

# ----------------------------------------------------------------- helpers
def um(v):
    """Micron coordinate -> database units."""
    q = int(round(v * DBU_PER_UM))
    assert 0 <= q < 1 << 31
    return q

def real8(v):
    """Positive float -> 8-byte GDS REAL8 (excess-64, base 16)."""
    e, f = 0, float(v)
    assert f > 0
    while f >= 1.0:
        f /= 16.0
        e += 1
    while f < 1.0 / 16.0:
        f *= 16.0
        e -= 1
    m = int(round(f * (1 << 56)))
    if m >= (1 << 56):            # rounded up to 1.0: renormalize
        m >>= 4
        e += 1
    return bytes([e + 64]) + m.to_bytes(7, "big")

def rec(rtype, dtype, payload=b""):
    n = 4 + len(payload)
    assert n < 0x8000
    return n.to_bytes(2, "big") + bytes([rtype, dtype]) + payload

def i2(*vals):
    return b"".join(v.to_bytes(2, "big") for v in vals)

def i4(*vals):
    return b"".join(v.to_bytes(4, "big") for v in vals)

def a_(s):
    b = s.encode("ascii")
    assert all(0x20 <= x < 0x7F for x in b)
    return b

class Cell:
    def __init__(self, name):
        self.name = name
        self.bounds = []           # (layer, x0, y0, x1, y1)
        self.texts = []            # (size, x, y, string)
        self.srefs = []            # structure name
    def b(self, layer, x0, y0, x1, y1):
        assert x0 % 16 == 0 and y0 % 16 == 0 and x1 % 16 == 0 and y1 % 16 == 0
        assert x0 < x1 and y0 < y1
        self.bounds.append((layer, x0, y0, x1, y1))
    def t(self, size, x, y, s):
        assert x % 16 == 0 and y % 16 == 0
        self.texts.append((size, x, y, s))

# ----------------------------------------------------------------- blocks
def build_cells():
    cells = []

    # ---- Wattcore: RV64IMAC core with its two 4 KB caches
    c = Cell("WATTCORE")
    c.b(L_SRAM, 176, 1616, 720, 1840)          # instruction cache
    c.t(48, 448, 1744, "ICACHE 4KB")
    c.t(24, 448, 1664, "512 LINES X 8B")
    c.b(L_SRAM, 176, 1360, 720, 1600)          # data cache (new in this tree)
    c.t(48, 448, 1504, "DCACHE 4KB")
    c.t(24, 448, 1424, "WRITE-THROUGH")
    c.b(L_CPU, 176, 1088, 720, 1344)           # fetch/decode/exec, TLB, CSR
    c.t(48, 448, 1248, "WATTCORE")
    c.t(24, 448, 1168, "RV64IMAC - SV39 - M/S/U")
    cells.append(c)

    # ---- peripherals (all reached over one-cycle MMIO accesses)
    c = Cell("PERIPHERALS")
    c.b(L_PERIPH, 176, 688, 720, 1056)         # interrupt controller
    c.t(48, 448, 944, "PLIC")
    c.t(24, 448, 864, "10 SOURCES / 2 CONTEXTS")
    c.b(L_PERIPH, 176, 576, 720, 672)          # data-cache invalidate port
    c.t(32, 448, 624, "SYSCTL")
    c.b(L_PERIPH, 176, 448, 720, 560)          # timer + software interrupt
    c.t(32, 448, 528, "CLINT")
    c.t(20, 448, 480, "TIMER + IPI")
    c.b(L_PERIPH, 176, 304, 720, 432)          # serial port
    c.t(32, 448, 384, "UART 16550A")
    c.t(20, 448, 336, "115200 8N1 + FIFO")
    c.b(L_PERIPH, 176, 160, 720, 288)          # test registers (io_*)
    c.t(32, 448, 240, "TEST / IO REGS")
    c.t(20, 448, 192, "0x0010_0000")
    cells.append(c)

    # ---- AXI arbiter: 4 masters (CPU, GPU, NPU, TPU) into the SLC
    c = Cell("AXI_FABRIC")
    c.b(L_AXI, 736, 160, 960, 1840)
    c.t(64, 848, 1008, "AXI")
    c.t(24, 848, 928, "4:1 ARBITER")
    c.t(20, 848, 864, "256-BIT")
    cells.append(c)

    # ---- system level cache: 256 sets x 4 ways x 32 B = 32 KB, write-back
    c = Cell("SLC_BANK")
    for i in range(4):
        c.b(L_SRAM, 976 + 96 * i, 160, 976 + 96 * i + 80, 1840)
        c.t(20, 1008 + 80 * i, 1648, "WAY%d" % i)
    c.t(48, 1168, 1792, "SLC 32KB")
    c.t(24, 1168, 1712, "256 SETS X 4 WAYS X 32B")
    cells.append(c)

    # ---- GPU: tiny-gpu, 2 cores x 4 threads, 256 x 16b program memory
    c = Cell("GPU_ENGINE")
    c.b(L_SRAM, 1376, 1712, 1840, 1840)       # program memory
    c.t(24, 1600, 1776, "PROG 256X16B")
    c.b(L_GPU, 1376, 1392, 1840, 1696)
    c.t(40, 1600, 1648, "GPU ENGINE")
    c.t(20, 1600, 1600, "2 CORES X 4 THREADS")
    tid = 0
    for cx in (1392, 1616):                   # the two tiny-gpu cores
        c.b(L_CELL, cx, 1408, cx + 208, 1520)
        for i in range(4):
            x = cx + 16 + 48 * i
            c.b(L_CELL, x, 1424, x + 32, 1456)
            c.t(16, x + 16, 1488, "T%d" % tid)
            tid += 1
    cells.append(c)

    # ---- TPU: 8x8 output-stationary systolic array of INT8 MAC cells
    c = Cell("TPU_ENGINE")
    c.b(L_TPU, 1376, 880, 1840, 1392)
    c.t(48, 1600, 1344, "TPU")
    c.t(24, 1600, 1280, "8X8 SYSTOLIC INT8")
    for i in range(8):
        for j in range(8):
            c.b(L_CELL, 1424 + 48 * i, 896 + 48 * j,
                1424 + 48 * i + 32, 896 + 48 * j + 32)
    cells.append(c)

    # ---- NPU: one INT8 dot product (8 multipliers) per cycle
    c = Cell("NPU_ENGINE")
    c.b(L_NPU, 1376, 432, 1840, 880)
    c.t(48, 1600, 832, "NPU")
    c.t(24, 1600, 768, "INT8 8X8 MATMUL")
    c.t(20, 1600, 560, "A/B 64B + C 256B")
    for i in range(8):
        x = 1424 + 48 * i
        c.b(L_CELL, x, 688, x + 32, 720)
        c.t(20, x + 16, 656, "M%d" % i)
    cells.append(c)

    # ---- DDR controllers on the SLC's downstream port
    c = Cell("DDR_CTRL")
    c.b(L_DDR, 1376, 160, 1840, 416)
    c.t(40, 1600, 352, "LPDDR5 CTRL")
    c.t(24, 1600, 288, "2X 256-BIT + PHY")
    c.t(20, 1600, 224, "TO OFF-DIE DRAM")
    cells.append(c)

    # ---- pad ring
    c = Cell("PADRING")
    top = ["VDD", "VDD", "CLK", "RST_N", "VDD", "VSS", "VSS"]
    bot = ["VSS", "VSS", "UART_TX", "UART_RX", "VSS", "VSS", "VSS"]
    left = ["DDR_CK", "DDR_CS", "DDR_CA0", "DDR_CA1",
            "DDR_CA2", "DDR_CA3", "DDR_CA4"]
    right = ["DDR_DQS0", "DDR_DQ[0]", "DDR_DQ[1]", "DDR_DQ[2]",
             "DDR_DQ[3]", "DDR_DQ[4]", "DDR_DQS1"]
    for i in range(7):
        x0 = 272 + 224 * i                       # column for top/bottom rows
        c.b(L_PAD, x0, 1856, x0 + 96, 1952)      # top
        c.t(20, x0 + 48, 1904, top[i])
        c.b(L_PAD, x0, 48, x0 + 96, 144)         # bottom
        c.t(20, x0 + 48, 96, bot[i])
        y0 = 272 + 224 * i                       # row for left/right columns
        c.b(L_PAD, 144, y0, 240, y0 + 96)        # left
        c.t(16, 192, y0 + 48, left[i])
        c.b(L_PAD, 1760, y0, 1856, y0 + 96)      # right
        c.t(16, 1808, y0 + 48, right[i])
    cells.append(c)

    # ---- power grid over the core area
    c = Cell("PWR_GRID")
    for i in range(10):
        x = 160 + 176 * i
        c.b(L_VDD if i % 2 == 0 else L_VSS, x, 160, x + 16, 1840)
    cells.append(c)

    # ---- top: die, titles, and one placement of every block
    top = Cell("WATTSTONE_SOC")
    top.b(L_DIE, 0, 0, DIE_W, DIE_H)
    top.t(80, 1008, 2032, "WATTSTONE SOC")
    top.t(32, 1008, 32, "RV64IMAC + GPU + NPU + TPU - UNIFIED SLC - GDS2")
    for c in cells:
        top.srefs.append(c.name)
    return [top] + cells

# ----------------------------------------------------------------- writers
def write_gds(cells, path):
    out = rec(HEADER, D_INT2, i2(600))
    out += rec(BGNLIB, D_INT2, i2(*(STAMP * 2)))
    out += rec(LIBNAME, D_ASCII, a_("WATTSTONE"))
    out += rec(UNITS, D_REAL8, real8(1.0 / DBU_PER_UM) +
               real8(1e-6 / DBU_PER_UM))
    for c in cells:
        out += rec(BGNSTR, D_INT2, i2(*(STAMP * 2)))
        out += rec(STRNAME, D_ASCII, a_(c.name))
        for name in c.srefs:
            out += rec(SREF, D_NODATA) + rec(SNAME, D_ASCII, a_(name)) + \
                   rec(XY, D_INT4, i4(um(0), um(0))) + rec(ENDEL, D_NODATA)
        for (layer, x0, y0, x1, y1) in c.bounds:
            pts = [(x0, y0), (x1, y0), (x1, y1), (x0, y1), (x0, y0)]
            out += rec(BOUNDARY, D_NODATA) + rec(LAYER_R, D_INT2, i2(layer)) + \
                   rec(DATATYPE, D_INT2, i2(0)) + \
                   rec(XY, D_INT4, b"".join(i4(um(x), um(y)) for x, y in pts)) + \
                   rec(ENDEL, D_NODATA)
        for (size, x, y, s) in c.texts:
            out += rec(TEXT, D_NODATA) + rec(LAYER_R, D_INT2, i2(L_TEXT)) + \
                   rec(TEXTTYPE, D_INT2, i2(0)) + \
                   rec(PRESENTATION, D_BITARRAY, b"\x00\x05") + \
                   rec(STRANS, D_BITARRAY, b"\x00\x00") + \
                   rec(MAG, D_REAL8, real8(size)) + \
                   rec(XY, D_INT4, i4(um(x), um(y))) + \
                   rec(STRING, D_ASCII, a_(s)) + rec(ENDEL, D_NODATA)
        out += rec(ENDSTR, D_NODATA)
    out += rec(ENDLIB, D_NODATA)
    with open(path, "wb") as f:
        f.write(out)
    return len(out)

def verify_gds(path):
    """Walk the record stream and check the framing end to end."""
    data = open(path, "rb").read()
    pos, nstr, nbound, ntext, nsref = 0, 0, 0, 0, 0
    expect_end = False
    while pos < len(data):
        assert pos + 4 <= len(data)
        ln = int.from_bytes(data[pos:pos + 2], "big")
        rt, dt = data[pos + 2], data[pos + 3]
        assert 4 <= ln and pos + ln <= len(data)
        payload = data[pos + 4:pos + ln]
        if rt == BOUNDARY:
            nbound += 1
        elif rt == TEXT:
            ntext += 1
        elif rt == SREF:
            nsref += 1
        elif rt == ENDSTR:
            nstr += 1
        pos += ln
    assert pos == len(data)
    assert data[-4:] == bytes([0, 4, ENDLIB, D_NODATA])
    return dict(structures=nstr, boundaries=nbound, texts=ntext, srefs=nsref)

COLORS = {
    L_DIE:   "#f4f1ea", L_CPU: "#e2604f", L_SRAM: "#4f7fd0",
    L_AXI:   "#d9a441", L_GPU: "#8c62d6", L_TPU: "#d65f9e",
    L_NPU:   "#4fae72", L_PERIPH: "#9aa0a8", L_DDR: "#c9853f",
    L_PAD:   "#6d7278", L_VDD: "#d84040", L_VSS: "#4060d8",
    L_CELL:  "#ffffff", L_TEXT: "#16181c",
}
ALPHA = {L_VDD: 0.45, L_VSS: 0.45}
ORDER = [L_DIE, L_CPU, L_SRAM, L_AXI, L_GPU, L_TPU, L_NPU, L_PERIPH,
         L_DDR, L_PAD, L_CELL, L_VDD, L_VSS, L_TEXT]
CANVAS_W, CANVAS_H = 2048, 2128

def _flatten(cells):
    """All SREF children already carry absolute coordinates."""
    bounds, texts = [], []
    for c in cells:
        if c.name == "WATTSTONE_SOC":
            continue
        bounds += c.bounds
        texts += c.texts
    top = cells[0]
    bounds += [b for b in top.bounds]
    texts += top.texts
    return bounds, texts

def write_svg(cells, path):
    bounds, texts = _flatten(cells)
    H = CANVAS_H
    parts = ['<?xml version="1.0" encoding="UTF-8"?>',
             '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 %d %d" '
             'font-family="DejaVu Sans, sans-serif">' % (CANVAS_W, H),
             '<rect width="%d" height="%d" fill="#fafbfc"/>' % (CANVAS_W, H)]
    for layer in ORDER:
        if layer == L_TEXT:
            continue
        for (lay, x0, y0, x1, y1) in bounds:
            if lay != layer:
                continue
            fill = COLORS[lay]
            op = ALPHA.get(lay)
            stroke = "#30343a" if lay == L_DIE else "#00000030"
            parts.append('<rect x="%d" y="%d" width="%d" height="%d" '
                         'fill="%s"%s stroke="%s" stroke-width="2"/>' %
                         (x0, H - y1, x1 - x0, y1 - y0, fill,
                          (' opacity="%s"' % op) if op else "", stroke))
    for (size, x, y, s) in texts:
        parts.append('<text x="%d" y="%d" font-size="%d" fill="%s" '
                     'stroke="#ffffff" stroke-width="%d" paint-order="stroke" '
                     'text-anchor="middle" dominant-baseline="middle">%s</text>'
                     % (x, H - y, size, COLORS[L_TEXT], max(2, size // 8), s))
    parts.append("</svg>")
    with open(path, "w") as f:
        f.write("\n".join(parts))
    return len("\n".join(parts))

def write_png(cells, path):
    try:
        from PIL import Image, ImageDraw, ImageFont
    except ImportError:
        print("Pillow not available: skipping PNG")
        return False
    bounds, texts = _flatten(cells)
    scale = 0.72
    W, H = int(CANVAS_W * scale), int(CANVAS_H * scale)
    img = Image.new("RGB", (W, H), "#fafbfc")
    d = ImageDraw.Draw(img, "RGBA")
    def fpath(bold):
        base = "/usr/share/fonts/truetype/dejavu/DejaVuSans%s.ttf" % \
               ("-Bold" if bold else "")
        return base if os.path.exists(base) else None
    fonts = {}
    def font(size, bold=False):
        key = (size, bold)
        if key not in fonts:
            p = fpath(bold)
            if p:
                fonts[key] = ImageFont.truetype(p, max(7, int(size * scale)))
            else:
                fonts[key] = ImageFont.load_default()
        return fonts[key]
    for layer in ORDER:
        if layer == L_TEXT:
            continue
        rgb = tuple(int(COLORS[layer][i:i + 2], 16) for i in (1, 3, 5))
        a = int(255 * ALPHA.get(layer, 1.0))
        for (lay, x0, y0, x1, y1) in bounds:
            if lay != layer:
                continue
            d.rectangle([x0 * scale, H - y1 * scale, x1 * scale, H - y0 * scale],
                        fill=rgb + (a,), outline=(48, 52, 58, 200), width=1)
    for (size, x, y, s) in texts:
        bold = size >= 40
        d.text((x * scale, H - y * scale), s, font=font(size, bold),
               fill="#16181c", anchor="mm", stroke_width=2,
               stroke_fill="#ffffff")
    img.save(path)
    return True

# ----------------------------------------------------------------- main
if __name__ == "__main__":
    here = os.path.dirname(os.path.abspath(__file__))
    cells = build_cells()
    gds = os.path.join(here, "wattstone_soc_floorplan.gds")
    svg = os.path.join(here, "wattstone_soc_floorplan.svg")
    png = os.path.join(here, "wattstone_soc_floorplan.png")
    n = write_gds(cells, gds)
    stats = verify_gds(gds)
    print("GDS: %s (%d bytes, 1 dbu = 1 nm)" % (gds, n))
    print("     %s" % stats)
    print("SVG: %s (%d bytes)" % (svg, write_svg(cells, svg)))
    if write_png(cells, png):
        print("PNG: %s" % png)
    # independent third-party read-back when gdstk is installed
    try:
        import gdstk
        lib = gdstk.read_gds(gds)
        polys = sum(len(c.polygons) for c in lib.cells)
        labels = sum(len(c.labels) for c in lib.cells)
        names = [c.name for c in lib.cells]
        assert "WATTSTONE_SOC" in names and len(names) == len(cells)
        print("gdstk read-back OK: %d cells, %d polygons, %d labels"
              % (len(names), polys, labels))
    except ImportError:
        print("gdstk not installed: skipped third-party read-back")
