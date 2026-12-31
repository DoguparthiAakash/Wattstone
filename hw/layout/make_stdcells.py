#!/usr/bin/env python3
"""Wattstone standard-cell library: transistors -> cells -> routed blocks -> GDS2.

One level below make_floorplan.py: the geometry here is built from
transistors, not macro blocks.

  - A simplified but real layer stack (nwell, active, poly, n/p implants,
    contacts, metal1..metal3, vias) with a design-rule set that the script
    checks on its own output (DRC).
  - Complementary static-CMOS cells described as transistor chains.  Every
    network here folds onto ONE diffusion strip per side (series-parallel
    folding with repeated terminals), which is what real standard cells do.
    A generator turns each schematic into layout: diffusion, gate poly
    columns, source/drain contacts, power drops, and an automatic metal1
    router (one track per net, L-stubs, conflict-checked).
  - An extractor reads the geometry back (splits diffusion at gate
    crossings, unions shapes through contacts/vias) and LVS matches the
    extracted transistor graph against the schematic.
  - Blocks are placed and routed the same way: a row of abutting cells
    (shared rails) plus a routing channel above it (metal2 vertical,
    metal3 horizontal), verified by the same DRC/LVS:
      DFF (C2MOS master-slave), full adder, 8-bit ripple adder.
  - SPICE netlists (LEVEL1 models) for every cell and block.

Simplifications, on purpose: no well taps (nwell assumed tied to VDD),
educational rule set, no process corners -- a transistor-level design kit,
not a foundry PDK.  1 database unit = 1 nm.

Outputs, in this directory:
  wattstone_stdcells.gds                library + blocks + overview cell
  wattstone_stdcells_overview.png/svg   the whole hierarchy, one picture
  fa_closeup.png                        the full adder, readable scale
  spice/                                models, cells, blocks, testbenches
"""

import itertools
import os

# ------------------------------------------------------------------ GDS out
HEADER, BGNLIB, LIBNAME, UNITS, ENDLIB = 0, 1, 2, 3, 4
BGNSTR, STRNAME, ENDSTR = 5, 6, 7
BOUNDARY, SREF, TEXT = 8, 10, 12
LAYER_R, DATATYPE, XY, ENDEL = 13, 14, 16, 17
SNAME = 18
TEXTTYPE, PRESENTATION, STRING, STRANS, MAG = 22, 23, 25, 26, 27
D_NODATA, D_BITARRAY, D_INT2, D_INT4, D_REAL8, D_ASCII = 0, 1, 2, 3, 5, 6
STAMP = (2026, 12, 30, 0, 0, 0)
DBU_PER_UM = 1000              # 1 dbu = 1 nm


def real8(v):
    e, f = 0, float(v)
    assert f > 0
    while f >= 1.0:
        f /= 16.0
        e += 1
    while f < 1.0 / 16.0:
        f *= 16.0
        e -= 1
    m = int(round(f * (1 << 56)))
    if m >= (1 << 56):
        m >>= 4
        e += 1
    return bytes([e + 64]) + m.to_bytes(7, "big")


def rec(rt, dt, payload=b""):
    n = 4 + len(payload)
    assert n < 0x8000
    return n.to_bytes(2, "big") + bytes([rt, dt]) + payload


def i2(*v):
    return b"".join(x.to_bytes(2, "big") for x in v)


def i4(*v):
    return b"".join(x.to_bytes(4, "big", signed=True) for x in v)


def a_(s):
    b = s.encode("ascii")
    assert all(0x20 <= x < 0x7F for x in b)
    return b

# ------------------------------------------------------------------ layers
NWELL, ACTIVE, POLY, NIMP, PIMP = 1, 2, 3, 4, 5
CONT, M1, VIA1, M2, VIA2, M3 = 6, 7, 8, 9, 10, 11
TEXTL = 20

RULES = {                       # layer: (min_width, min_spacing)
    ACTIVE: (220, 140), POLY: (200, 200), NIMP: (300, 140), PIMP: (300, 140),
    CONT: (120, 140), M1: (200, 160), VIA1: (120, 140),
    M2: (200, 160), VIA2: (120, 140), M3: (200, 160), NWELL: (600, 300),
}
ENC = 40                        # min enclosure of a cut by its conductors
TEXTEND = 200                   # gate poly overhang beyond active

# ------------------------------------------------------------------ template
# Fixed cell height, shared metal1 power rails, one NMOS and one PMOS
# diffusion strip, a free metal1 routing gap between them.  All in nm.
H = 8080
NSLOT = (480, 1440)             # NMOS strip, channel width 960
PSLOT = (6160, 7600)            # PMOS strip, channel width 1440
GAPN, GAPP = 1520, 6000         # gate-contact y for n-side / p-side gates
TRACKS = [960, 2240, 2960, 3360, 3760, 4160, 5120, 6000, 6880]
GPITCH = 800                    # gate column pitch
WPAD = 220                      # metal1 pad / wire width
CONT_S = 120                    # cut size


def R(x0, y0, x1, y1):
    x0, y0, x1, y1 = int(x0), int(y0), int(x1), int(y1)
    assert x0 < x1 and y0 < y1, (x0, y0, x1, y1)
    return (x0, y0, x1, y1)


def inter(a, b):
    """Rectangles overlap or touch."""
    return a[0] <= b[2] and b[0] <= a[2] and a[1] <= b[3] and b[1] <= a[3]


def overlap(a, b):
    """Rectangles properly overlap (positive area)."""
    return a[0] < b[2] and b[0] < a[2] and a[1] < b[3] and b[1] < a[3]


def rgap(a, b):
    dx = max(b[0] - a[2], a[0] - b[2], 0)
    dy = max(b[1] - a[3], a[1] - b[3], 0)
    return max(dx, dy)

# ------------------------------------------------------------ schematic view
class CellDef:
    """name, pin order, one transistor chain per side.

    A chain is (terms, gates): transistor i sits between terms[i] and
    terms[i+1], gated by gates[i] -- a path, so series and parallel
    structures are both just repeated terminals.  'VDD'/'GND' are the
    rails; the chain reads in gate-column order (or reversed, for flips).
    """

    def __init__(self, name, pins, nmos, pmos, gates_order):
        self.name, self.pins = name, pins
        self.nmos, self.pmos = nmos, pmos
        self.gates_order = gates_order

    def chains(self, flip_n, flip_p):
        def rev(c):
            return (c[0][::-1], c[1][::-1])
        n = [rev(c) for c in self.nmos] if flip_n else list(self.nmos)
        p = [rev(c) for c in self.pmos] if flip_p else list(self.pmos)
        return n, p

    def transistors(self):
        out = []
        for side, chains in (("n", self.nmos), ("p", self.pmos)):
            for terms, gates in chains:
                for i, g in enumerate(gates):
                    out.append((side, g, terms[i], terms[i + 1]))
        return out


CELLS = {
    "INV": CellDef("INV", ["A", "OUT"],
                   [( ["GND", "OUT"], ["A"])],
                   [( ["VDD", "OUT"], ["A"])], ["A"]),
    "NAND2": CellDef("NAND2", ["A", "B", "OUT"],
                     [( ["GND", "X", "OUT"], ["A", "B"])],
                     [( ["VDD", "OUT", "VDD"], ["A", "B"])], ["A", "B"]),
    "NAND3": CellDef("NAND3", ["A", "B", "C", "OUT"],
                     [( ["GND", "X", "Y", "OUT"], ["A", "B", "C"])],
                     [( ["VDD", "OUT", "VDD", "OUT"], ["A", "B", "C"])],
                     ["A", "B", "C"]),
    "NOR2": CellDef("NOR2", ["A", "B", "OUT"],
                    [( ["GND", "OUT", "GND"], ["A", "B"])],
                    [( ["VDD", "X", "OUT"], ["A", "B"])], ["A", "B"]),
    # AOI21: OUT = ~(A & (B|C)); OAI21: OUT = ~(A | (B&C)).  Both fold to
    # one strip per side -- the parallel devices share the middle terminal.
    "AOI21": CellDef("AOI21", ["A", "B", "C", "OUT"],
                     [( ["GND", "X", "OUT", "X"], ["A", "B", "C"])],
                     [( ["VDD", "OUT", "Y", "VDD"], ["A", "B", "C"])],
                     ["A", "B", "C"]),
    "OAI21": CellDef("OAI21", ["A", "B", "C", "OUT"],
                     [( ["GND", "OUT", "Y", "GND"], ["A", "B", "C"])],
                     [( ["VDD", "X", "OUT", "X"], ["A", "B", "C"])],
                     ["A", "B", "C"]),
    # C2MOS latch stage, transparent when CLK is low: PMOS gated by CLK,
    # NMOS by CLKb.  Two of these back to back make an edge-triggered DFF.
    "LATCHC": CellDef("LATCHC", ["D", "CLK", "CLKb", "OUT"],
                      [( ["GND", "Y", "OUT"], ["D", "CLKb"])],
                      [( ["VDD", "X", "OUT"], ["D", "CLK"])],
                      ["D", "CLK", "CLKb"]),
}

# ------------------------------------------------------------------ layout
class LC:
    def __init__(self, name, w, h):
        self.name, self.w, self.h = name, w, h
        self.shapes = []             # (layer, rect)
        self.labels = []             # (x, y, text, mag)
        self.srefs = []              # (cellname, x, y)
        self.pins = {}               # net -> (x, y) of the m2 pin stub

    def add(self, layer, rect):
        self.shapes.append((layer, rect))

    def label(self, x, y, text, mag=0.4):
        self.labels.append((int(x), int(y), text, mag))


class RouteError(Exception):
    pass


def _try_cell(d, flip_n, flip_p):
    """One cell layout attempt; RouteError when a connection is blocked."""
    colof = {g: j for j, g in enumerate(d.gates_order)}
    G = len(d.gates_order)
    gc = [480 + GPITCH * (j + 1) for j in range(G)]
    W = 480 + GPITCH * (G + 1)
    c = LC(d.name, W, H)

    c.add(M1, R(0, 0, W, 320))
    c.add(M1, R(0, 7760, W, 8080))
    c.label(100, 160, "GND", 0.3)
    c.label(100, 7920, "VDD", 0.3)
    c.add(NWELL, R(-300, 4100, W + 300, H))

    m1 = [(R(0, 0, W, 320), "GND"), (R(0, 7760, W, 8080), "VDD")]
    terms = []                      # (net, x, y) pad centers

    def conflict(rect, net):
        for r, n in m1:
            if n != net and overlap(rect, r):
                return True
        return False

    def pad(x, y, net):
        r = R(x - WPAD // 2, y - WPAD // 2, x + WPAD // 2, y + WPAD // 2)
        if conflict(r, net):
            raise RouteError("pad %s @%d,%d" % (net, x, y))
        m1.append((r, net))
        terms.append((net, x, y))
        return r

    nchain, pchain = d.chains(flip_n, flip_p)

    # ---- diffusion strips, implants, source/drain contacts
    for (ylo, yhi), imp, (terms_c, gates_c) in (
            (NSLOT, NIMP, nchain[0]), (PSLOT, PIMP, pchain[0])):
        c.add(ACTIVE, R(160, ylo, W - 160, yhi))
        c.add(imp, R(100, ylo - 60, W - 100, yhi + 60))
        ch_cols = [colof[g] for g in gates_c]
        if ch_cols == sorted(ch_cols):
            geo = terms_c
        elif ch_cols == sorted(ch_cols, reverse=True):
            geo = terms_c[::-1]
        else:
            raise RouteError("chain not drawable in gate-column order")
        edges = [160]
        for j in sorted(ch_cols):
            edges += [gc[j] - 100, gc[j] + 100]
        edges.append(W - 160)
        for k in range(0, len(edges), 2):
            rx0, rx1 = edges[k], edges[k + 1]
            net = geo[k // 2]
            if k == 0:
                cx = rx0 + 130          # end contacts sit at the outer edge
            elif k == len(edges) - 2:
                cx = rx1 - 130
            else:
                cx = (rx0 + rx1) // 2   # gap contacts in the middle
            assert rx1 - rx0 >= 260
            pad(cx, (ylo + yhi) // 2, net)
            c.add(CONT, R(cx - CONT_S // 2, (ylo + yhi) // 2 - CONT_S // 2,
                          cx + CONT_S // 2, (ylo + yhi) // 2 + CONT_S // 2))

    # ---- gate poly columns + gate contacts (m2 pin stubs, never m1-routed)
    for g, j in colof.items():
        spans = []
        if g in nchain[0][1]:
            spans.append(NSLOT)
        if g in pchain[0][1]:
            spans.append(PSLOT)
        py0 = min(s[0] for s in spans) - 300
        py1 = max(s[1] for s in spans) + 300
        c.add(POLY, R(gc[j] - 100, py0, gc[j] + 100, py1))
        cy = GAPN if NSLOT in spans else GAPP
        pad(gc[j], cy, g)
        c.add(CONT, R(gc[j] - 60, cy - 60, gc[j] + 60, cy + 60))

    # ---- power drops (single strip per side: nothing to cross)
    for net, yedge in (("GND", 320), ("VDD", 7760)):
        for (n, x, y) in terms:
            if n != net:
                continue
            if net == "GND":
                r = R(x - WPAD // 2, 210, x + WPAD // 2, y + WPAD // 2)
            else:
                r = R(x - WPAD // 2, y - WPAD // 2, x + WPAD // 2, 7870)
            if conflict(r, net):
                raise RouteError("drop %s @%d" % (net, x))
            m1.append((r, net))

    # ---- signal nets: metal1 tracks first; nets that cannot be planarly
    # connected (AOI/OAI outputs bracketed by an internal net) escape on
    # metal2 -- the classic standard-cell trick.
    nets = {}
    for (n, x, y) in terms:
        if n not in ("GND", "VDD"):
            nets.setdefault(n, []).append((x, y))
    wire_y, layer_of, failed = {}, {}, []
    for net, pts in nets.items():
        xs = sorted(set(p[0] for p in pts))
        ys = [p[1] for p in pts]
        if len(xs) == 1:
            r = R(xs[0] - 110, min(ys) - 110, xs[0] + 110, max(ys) + 110)
            if not conflict(r, net):
                m1.append((r, net))
                wire_y[net] = (min(ys) + max(ys)) // 2
                layer_of[net] = "m1"
            else:
                failed.append(net)
            continue
        my = sum(ys) / len(ys)
        for ty in sorted(TRACKS, key=lambda t: abs(t - my)):
            cand = [R(xs[0] - 150, ty - 110, xs[-1] + 150, ty + 110)]
            for (x, y) in pts:
                cand.append(R(x - 110, min(y, ty) - 110,
                              x + 110, max(y, ty) + 110))
            if any(conflict(r, net) for r in cand):
                continue
            m1 += [(r, net) for r in cand]
            wire_y[net] = ty
            layer_of[net] = "m1"
            break
        else:
            failed.append(net)

    # ---- pins for the metal1 nets (they become m2 obstacles)
    m2shapes = []

    def m2clash(rect, net):
        for r, n in m2shapes:
            if n != net and rgap(r, rect) < RULES[M2][1]:
                return True
        return False

    for p in d.pins:
        if layer_of.get(p) == "m1":
            xs = sorted(set(x for x, _ in nets[p]))
            px, py = xs[len(xs) // 2], wire_y[p]
            r = R(px - 110, py - 110, px + 110, py + 110)
            m2shapes.append((r, p))
            c.add(M2, r)
            c.add(VIA1, R(px - 60, py - 60, px + 60, py + 60))
            c.label(px, py, p, 0.35)
            c.pins[p] = (px, py)

    # ---- metal2 escape for the nets metal1 could not route
    for net in failed:
        pts = nets[net]
        xs = sorted(set(p[0] for p in pts))
        ys = [p[1] for p in pts]
        my = sum(ys) / len(ys)
        for ty in sorted(TRACKS, key=lambda t: abs(t - my)):
            if len(xs) == 1:
                cand = [R(xs[0] - 110, min(ys) - 110,
                          xs[0] + 110, max(ys) + 110)]
            else:
                cand = [R(xs[0] - 150, ty - 110, xs[-1] + 150, ty + 110)]
                for (x, y) in pts:
                    cand.append(R(x - 110, min(y, ty) - 110,
                                  x + 110, max(y, ty) + 110))
            if any(m2clash(r, net) for r in cand):
                continue
            for r in cand:
                m2shapes.append((r, net))
                c.add(M2, r)
            for (x, y) in pts:
                c.add(VIA1, R(x - 60, y - 60, x + 60, y + 60))
            wire_y[net] = ty
            layer_of[net] = "m2"
            break
        else:
            raise RouteError("no m1/m2 route for %s" % net)

    # ---- pins for the metal2 nets: straight on the wire
    for p in d.pins:
        if layer_of.get(p) == "m2":
            xs = sorted(set(x for x, _ in nets[p]))
            px, py = xs[len(xs) // 2], wire_y[p]
            r = R(px - 110, py - 110, px + 110, py + 110)
            c.add(M2, r)
            c.label(px, py, p, 0.35)
            c.pins[p] = (px, py)
    for p in d.pins:
        if p not in layer_of:
            raise RouteError("pin %s dangling" % p)

    for r, _ in m1:
        c.add(M1, r)
    return c


def gen_cell(d):
    for flip_n, flip_p in itertools.product([0, 1], repeat=2):
        try:
            return _try_cell(d, flip_n, flip_p)
        except RouteError:
            continue
    raise RouteError("cell %s failed" % d.name)


def gen_tie_fill():
    out = {}
    W = 480 + GPITCH * 2
    for name, y0, y1 in (("TIEH", 3400, 7870), ("TIEL", 210, 4600)):
        c = LC(name, W, H)
        c.add(M1, R(0, 0, W, 320))
        c.add(M1, R(0, 7760, W, 8080))
        c.add(NWELL, R(-300, 4100, W + 300, H))
        c.label(100, 160, "GND", 0.3)
        c.label(100, 7920, "VDD", 0.3)
        px, py = W // 2, (y0 + y1) // 2
        c.add(M1, R(px - 110, y0, px + 110, y1))       # stub up/down to rail
        c.add(M1, R(px - 110, py - 110, px + 110, py + 110))
        c.add(M2, R(px - 110, py - 110, px + 110, py + 110))
        c.add(VIA1, R(px - 60, py - 60, px + 60, py + 60))
        c.label(px, py, "OUT", 0.35)
        c.pins["OUT"] = (px, py)
        out[name] = c
    c = LC("FILL", 480 + GPITCH, H)
    c.add(M1, R(0, 0, c.w, 320))
    c.add(M1, R(0, 7760, c.w, 8080))
    c.add(NWELL, R(-300, 4100, c.w + 300, H))
    out["FILL"] = c
    return out

# ------------------------------------------------------- hand-drawn cells
# The 6T SRAM bitcell: two cross-coupled inverters (pull-up PMOS +
# pull-down NMOS each) and two wordline pass gates.  The cross-coupling
# cannot fold onto one diffusion strip, so this cell is drawn by hand -
# like real memory bitcells - and checked by the same DRC/LVS flow.
HAND = {
    "SRAM6T": {
        "pins": ["BL", "BLB", "WL"],
        "trs": [("n", "WL", "BL", "Q"), ("n", "QB", "Q", "GND"),
                ("n", "Q", "GND", "QB"), ("n", "WL", "QB", "BLB"),
                ("p", "QB", "VDD", "Q"), ("p", "Q", "QB", "VDD")],
    },
}


def gen_sram6t():
    """6T bitcell, W = 4480.  Gate columns WL(1280) QB(2080) Q(2880) WL(3680);
    the QB and Q poly columns run continuously from the NMOS strip up to
    their PMOS gates, so the cross-coupled gates are one node.  The storage
    nodes Q/QB strap between the NMOS and PMOS strips in metal2, over the
    cell - metal1 stays with the rails and the wordline tie."""
    W, H = 4480, 8080
    c = LC("SRAM6T", W, H)
    c.add(M1, R(0, 0, W, 320))
    c.add(M1, R(0, 7760, W, 8080))
    c.add(NWELL, R(-300, 4100, W + 300, H))
    c.label(100, 160, "GND", 0.3)
    c.label(100, 7920, "VDD", 0.3)

    def pad(x, y, net):
        c.add(M1, R(x - 110, y - 110, x + 110, y + 110))

    def cont(x, y):
        c.add(CONT, R(x - 60, y - 60, x + 60, y + 60))

    # NMOS strip: pass gate, pulldown(QB), pulldown(Q), pass gate
    c.add(ACTIVE, R(160, 480, 4320, 1440))
    c.add(NIMP, R(100, 420, 4380, 1500))
    for x, net in ((670, "BL"), (1680, "Q"), (2480, "GND"),
                   (3280, "QB"), (4050, "BLB")):
        pad(x, 960, net)
        cont(x, 960)
    c.add(M1, R(2370, 210, 2590, 1070))          # GND drop to the rail

    # poly columns; QB and Q continue up to the PMOS gates
    c.add(POLY, R(1180, 180, 1380, 2100))        # WL, up to the tie
    c.add(POLY, R(3580, 180, 3780, 2100))        # WL, up to the tie
    c.add(POLY, R(1980, 180, 2180, 7060))        # QB, up to P_lo
    c.add(POLY, R(2780, 180, 2980, 7960))        # Q, up to P_hi

    # PMOS pull-ups: two half-height strips (PU weaker than PD, as a
    # bitcell wants); cross-coupled by the metal2 straps below.
    c.add(ACTIVE, R(1580, 6160, 2480, 6760))     # PU2, gate QB
    c.add(PIMP, R(1520, 6100, 2540, 6820))
    pad(1780, 6460, "VDD")
    cont(1780, 6460)
    pad(2330, 6460, "Q")
    cont(2330, 6460)
    c.add(M1, R(1670, 6460, 1890, 7870))         # VDD drop up to the rail
    c.add(ACTIVE, R(2420, 7060, 3320, 7660))     # PU1, gate Q
    c.add(PIMP, R(2360, 7000, 3380, 7720))
    pad(2600, 7360, "QB")
    cont(2600, 7360)
    pad(3150, 7360, "VDD")
    cont(3150, 7360)
    c.add(M1, R(3040, 7360, 3260, 7870))

    # gate contacts + wordline tie (metal1, above the NMOS strip)
    pad(2880, 1500, "Q")                          # Q gate
    cont(2880, 1500)
    pad(2080, 2400, "QB")                         # QB gate
    cont(2080, 2400)
    c.add(M1, R(1170, 1850, 3790, 2070))          # WL tie across both polys
    cont(1280, 1960)
    cont(3680, 1960)

    # cross-couple + gate ties in metal2, over the cell
    for (x, y) in ((1680, 960), (2880, 1500), (2330, 6460)):
        c.add(VIA1, R(x - 60, y - 60, x + 60, y + 60))
    c.add(M2, R(1570, 850, 1790, 6570))           # Q spine
    c.add(M2, R(1570, 1390, 2990, 1610))          # Q gate tie
    c.add(M2, R(1570, 6350, 2440, 6570))          # Q to PU2 drain
    for (x, y) in ((3280, 960), (2080, 2400), (2600, 7360)):
        c.add(VIA1, R(x - 60, y - 60, x + 60, y + 60))
    c.add(M2, R(3170, 850, 3390, 7470))           # QB spine
    c.add(M2, R(1970, 2290, 3390, 2510))          # QB gate tie
    c.add(M2, R(2490, 7250, 3390, 7470))          # QB to PU1 drain

    # pins: bitline, bitline-bar, wordline
    for x, y, nm in ((670, 960, "BL"), (4050, 960, "BLB"), (1280, 1960, "WL")):
        c.add(VIA1, R(x - 60, y - 60, x + 60, y + 60))
        c.add(M2, R(x - 110, y - 110, x + 110, y + 110))
        c.label(x, y, nm, 0.35)
        c.pins[nm] = (x, y)
    return c


# ------------------------------------------------------------------ blocks
class BlockDef:
    """A placed-and-routed block: a row of instances + a routing channel.

    instances: (cellname, instname, {cell pin: block net})
    pins: [(pinname, net)] -- placed along the top edge.
    """

    def __init__(self, name, pins, instances):
        self.name, self.pins, self.instances = name, pins, instances

    def netlist(self, blocks=None):
        """Transistor-level netlist with block net names (recursive)."""
        blocks = blocks or {}
        out = []
        for cell, inst, pm in self.instances:
            if cell in CELLS or cell in HAND:
                trs = (CELLS[cell].transistors() if cell in CELLS
                       else HAND[cell]["trs"])
                for (side, g, t0, t1) in trs:
                    def mp(n):
                        if n in ("VDD", "GND"):
                            return n
                        return pm.get(n, "%s.%s" % (inst, n))
                    out.append((side, mp(g), mp(t0), mp(t1)))
            else:
                sub = blocks[cell]
                pinmap = {p: n for (p, n) in sub.pins}
                for (side, g, t0, t1) in sub.netlist(blocks):
                    def mp(n):
                        if n in ("VDD", "GND"):
                            return n
                        if n in pinmap:
                            return pm.get(pinmap[n], pinmap[n])
                        return "%s.%s" % (inst, n)
                    out.append((side, mp(g), mp(t0), mp(t1)))
        return out


def blockdefs():
    dff = BlockDef("DFF",
                   [("CLK", "CLK"), ("D", "D"), ("Q", "Q")],
                   [("INV", "i1", {"A": "CLK", "OUT": "CLKb"}),
                    ("LATCHC", "m", {"D": "D", "CLK": "CLK",
                                     "CLKb": "CLKb", "OUT": "n1"}),
                    ("INV", "i2", {"A": "n1", "OUT": "n2"}),
                    ("LATCHC", "s", {"D": "n2", "CLK": "CLKb",
                                     "CLKb": "CLK", "OUT": "n3"}),
                    ("INV", "i3", {"A": "n3", "OUT": "Q"})])
    fa = BlockDef("FA",
                  [("CIN", "CIN"), ("A", "A"), ("B", "B"),
                   ("S", "S"), ("COUT", "COUT")],
                  [("NAND2", "a1", {"A": "A", "B": "B", "OUT": "w1"}),
                   ("NAND2", "a2", {"A": "A", "B": "w1", "OUT": "w2"}),
                   ("NAND2", "a3", {"A": "B", "B": "w1", "OUT": "w3"}),
                   ("NAND2", "a4", {"A": "w2", "B": "w3", "OUT": "AXB"}),
                   ("NAND2", "b1", {"A": "AXB", "B": "CIN", "OUT": "v1"}),
                   ("NAND2", "b2", {"A": "AXB", "B": "v1", "OUT": "v2"}),
                   ("NAND2", "b3", {"A": "CIN", "B": "v1", "OUT": "v3"}),
                   ("NAND2", "b4", {"A": "v2", "B": "v3", "OUT": "S"}),
                   ("NAND2", "f1", {"A": "A", "B": "B", "OUT": "u1"}),
                   ("NAND2", "f2", {"A": "AXB", "B": "CIN", "OUT": "u2"}),
                   ("NAND2", "f3", {"A": "u1", "B": "u2", "OUT": "COUT"})])
    pins = ([("CIN", "CIN")] +
            [("A%d" % i, "A%d" % i) for i in range(8)] +
            [("B%d" % i, "B%d" % i) for i in range(8)] +
            [("S%d" % i, "S%d" % i) for i in range(8)] +
            [("COUT", "COUT")])
    insts = []
    for i in range(8):
        insts.append(("FA", "fa%d" % i,
                      {"CIN": "CIN" if i == 0 else "c%d" % i,
                       "A": "A%d" % i, "B": "B%d" % i, "S": "S%d" % i,
                       "COUT": "COUT" if i == 7 else "c%d" % (i + 1)}))
    xor2 = BlockDef("XOR2", [("A", "A"), ("B", "B"), ("S", "S")],
                    [("NAND2", "n", {"A": "A", "B": "B", "OUT": "w1"}),
                     ("AOI21", "x", {"A": "w1", "B": "A", "C": "B",
                                     "OUT": "xn"}),
                     ("INV", "i", {"A": "xn", "OUT": "S"})])
    xnor2 = BlockDef("XNOR2", [("A", "A"), ("B", "B"), ("S", "S")],
                     [("NAND2", "n", {"A": "A", "B": "B", "OUT": "w1"}),
                      ("AOI21", "x", {"A": "w1", "B": "A", "C": "B",
                                      "OUT": "S"})])
    mux2 = BlockDef("MUX2", [("Y0", "Y0"), ("Y1", "Y1"), ("S", "SEL"),
                             ("OUT", "OUT")],
                    [("INV", "i", {"A": "SEL", "OUT": "sB"}),
                     ("NAND2", "a", {"A": "Y0", "B": "sB", "OUT": "n0"}),
                     ("NAND2", "b", {"A": "Y1", "B": "SEL", "OUT": "n1"}),
                     ("NAND2", "o", {"A": "n0", "B": "n1", "OUT": "OUT"})])
    rfpins = ([("WL", "WL")] +
              [("BL%d" % i, "BL%d" % i) for i in range(8)] +
              [("BLB%d" % i, "BLB%d" % i) for i in range(8)])
    rfinst = [("SRAM6T", "b%d" % i,
               {"WL": "WL", "BL": "BL%d" % i, "BLB": "BLB%d" % i})
              for i in range(8)]
    return [dff, fa, BlockDef("ADD8", pins, insts), xor2, xnor2, mux2,
            BlockDef("RFWORD8", rfpins, rfinst)]


def gen_block(bd, lib):
    """Row placement + over-the-row channel: m2 verticals, m3 horizontals."""
    placements, x = [], 0
    for (cell, inst, pm) in bd.instances:
        lc = lib[cell]
        placements.append((cell, inst, pm, x))
        x += lc.w
    W = x
    ch = max(lib[c].h for c, _, _, _ in placements) + 400
    nets = {}
    for (cell, inst, pm, xo) in placements:
        lc = lib[cell]
        for p, n in pm.items():
            px, py = lc.pins[p]
            nets.setdefault(n, []).append((xo + px, py))
    order = sorted(nets)
    ty = {n: ch + 240 + 480 * i for i, n in enumerate(order)}
    H = ch + 480 * len(order) + 600
    b = LC(bd.name, W, H)
    for (cell, inst, pm, xo) in placements:
        b.srefs.append((cell, xo, 0))
    b.label(200, 160, "GND", 0.4)
    b.label(200, 7920, "VDD", 0.4)

    # All instance metal2 as net-tagged obstacles: extraction recovers
    # which block net each shape belongs to (pin stubs and, for routed
    # sub-blocks, the channel labels); untagged shapes are internal and
    # block everything.  This is what lets verticals cross cells that use
    # internal metal2 escape routes.
    obstacles = []
    for (cell, inst, pm, xo) in placements:
        lc = lib[cell]
        ext = extract(lc.shapes, lc.labels)
        for i, (lay, r) in enumerate(lc.shapes):
            if lay != M2:
                continue
            nm = ext["names"].get(ext["uf"].find(i))
            obstacles.append(((r[0] + xo, r[1], r[2] + xo, r[3]),
                              pm.get(nm) if nm else None))
    placed = []                          # routed block metal2

    def clash(r, net):
        for (o, on) in obstacles + placed:
            if on != net and rgap(o, r) < RULES[M2][1]:
                return True
        return False

    def route_up(px, py, t, net, lo, hi):
        """Metal2 from pin (px, py) up to track height t; Z-jogs around
        blocking instance metal2.  Returns the column it ends on."""
        straight = R(px - 110, py - 110, px + 110, t + 110)
        if not clash(straight, net):
            placed.append((straight, net))
            return px
        y_max = 7250                       # above every cell's metal2
        ycands = {py + 380 * k for k in range(1, 20)}
        for (o, on) in obstacles + placed:
            if on == net:
                continue
            if o[0] < px + 110 and px - 110 < o[2] and o[1] > py + 110:
                y_max = min(y_max, o[1] - 190)
                ycands.add(o[1] - 190)     # jog just below this blocker
        for y1 in sorted(ycands, reverse=True):
            if y1 < py + 190 or y1 > y_max:
                continue
            if clash(R(px - 110, py - 110, px + 110, y1 + 110), net):
                continue
            for dx in (160, -160, 320, -320, 480, -480, 640, -640,
                       800, -800, 960, -960, 1120, -1120, 1280, -1280,
                       1440, -1440, 1600, -1600, 1760, -1760, 1920, -1920,
                       2080, -2080, 2240, -2240):
                xp = px + dx
                if not (lo + 220 <= xp <= hi - 220):
                    continue
                seg2 = R(min(px, xp) - 110, y1 - 110,
                         max(px, xp) + 110, y1 + 110)
                seg3 = R(xp - 110, y1 - 110, xp + 110, t + 110)
                if clash(seg2, net) or clash(seg3, net):
                    continue
                placed.append((R(px - 110, py - 110, px + 110,
                                 y1 + 110), net))
                placed.append((seg2, net))
                placed.append((seg3, net))
                return xp
        raise RouteError("%s: no m2 route from (%d,%d)" % (bd.name, px, py))

    # pass 1: route every instance connection up to its track.  The
    # straight ones go first (they constrain nobody), then the boxed-in
    # ones right to left, so the most obstructed pin picks its corridor
    # before its neighbours take it away.
    columns = {}
    hard = []
    for (cell, inst, pm, xo) in placements:
        lc = lib[cell]
        for p, n in pm.items():
            px, py = lc.pins[p]
            r = R(xo + px - 110, py - 110, xo + px + 110, ty[n] + 110)
            if clash(r, n):
                hard.append((xo + px, py, n, xo, xo + lc.w))
            else:
                placed.append((r, n))
                columns.setdefault(n, []).append(xo + px)
    for (px, py, n, lo, hi) in sorted(hard, reverse=True):
        columns.setdefault(n, []).append(
            route_up(px, py, ty[n], n, lo, hi))

    # pass 2: block pins, from the track up to the top edge
    bpin_col = {}
    for i, (pn, n) in enumerate(bd.pins):
        bx = int(W * (i + 0.5) / len(bd.pins))
        near = [c for c in columns.get(n, []) if abs(c - bx) < 380]
        if near:
            bx = near[0]                   # reuse this net's column
        else:
            while clash(R(bx - 110, ty[n] - 110, bx + 110, H - 190), n):
                bx += 320
                if bx > W - 220:
                    raise RouteError("%s: no pin column for %s"
                                     % (bd.name, pn))
            columns.setdefault(n, []).append(bx)
        # the riser from the track up to the pin is always needed: on a
        # reused column it bridges the pin stub down to the track (the
        # instance vertical stops at the track), the via already exists
        placed.append((R(bx - 110, ty[n] - 110, bx + 110, H - 190), n))
        bpin_col[n] = bx

    # pass 3: metal3 tracks, vias, labels
    for n in order:
        xs = columns[n]
        t = ty[n]
        b.add(M3, R(min(xs) - 150, t - 110, max(xs) + 150, t + 110))
        b.label((min(xs) + max(xs)) // 2, t, n, 0.4)
        for px in xs:
            b.add(VIA2, R(px - 60, t - 60, px + 60, t + 60))
    for (r, _n) in placed:
        b.add(M2, r)
    for (pn, n) in bd.pins:
        bx = bpin_col[n]
        b.add(M2, R(bx - 110, H - 410, bx + 110, H - 190))
        b.label(bx, H - 300, pn, 0.5)
        b.pins[pn] = (bx, H - 300)
    return b

# ------------------------------------------------------------- verification
def flatten(lc, lib, ox=0, oy=0, out=None):
    if out is None:
        out = []
    for (lay, r) in lc.shapes:
        out.append((lay, (r[0] + ox, r[1] + oy, r[2] + ox, r[3] + oy)))
    for (nm, sx, sy) in lc.srefs:
        flatten(lib[nm], lib, ox + sx, oy + sy, out)
    return out


def flatten_labels(lc, lib, ox=0, oy=0, out=None, top=True):
    """Labels for extraction: only the top cell's labels survive -- a
    child's net names belong to its own hierarchy level and would collide
    with the parent's (rail labels are exempt, they are global)."""
    if out is None:
        out = []
    if top:
        out.extend((x + ox, y + oy, s, m) for (x, y, s, m) in lc.labels)
    else:
        out.extend((x + ox, y + oy, s, m) for (x, y, s, m) in lc.labels
                   if s in ("VDD", "GND"))
    for (nm, sx, sy) in lc.srefs:
        flatten_labels(lib[nm], lib, ox + sx, oy + sy, out, False)
    return out


class UF:
    def __init__(self):
        self.p = {}

    def find(self, x):
        self.p.setdefault(x, x)
        while self.p[x] != x:
            self.p[x] = self.p[self.p[x]]
            x = self.p[x]
        return x

    def union(self, a, b):
        self.p[self.find(a)] = self.find(b)


def _containing(rects, pt):
    x, y = pt
    for i, r in enumerate(rects):
        if r[0] <= x <= r[2] and r[1] <= y <= r[3]:
            return i
    return None


def extract(shapes, labels):
    """Geometry -> transistor netlist + node names + shape->node map."""
    by = {}
    for i, (lay, r) in enumerate(shapes):
        by.setdefault(lay, []).append((i, r))
    uf = UF()
    polys = by.get(POLY, [])
    m1s, m2s, m3s = by.get(M1, []), by.get(M2, []), by.get(M3, [])

    # union touching same-layer conductor shapes
    for lst in (m1s, m2s, m3s, polys):
        for a in range(len(lst)):
            for c in range(a + 1, len(lst)):
                if inter(lst[a][1], lst[c][1]):
                    uf.union(lst[a][0], lst[c][0])

    # split active strips at gate crossings -> source/drain pieces
    transistors = []
    apiece = {}                     # (active idx, k) -> shape idx
    for ai, (aidx, A) in enumerate(by.get(ACTIVE, [])):
        cross = [(pidx, P) for (pidx, P) in polys if overlap(P, A)]
        cross.sort(key=lambda t: t[1][0])
        edges = [A[0]]
        for pidx, P in cross:
            edges += [P[0], P[2]]
        edges.append(A[2])
        for k in range(0, len(edges), 2):
            piece = (edges[k], A[1], edges[k + 1], A[3])
            sid = len(shapes) + (ai * 1000 + k)      # virtual node
            apiece[sid] = piece
            uf.find(sid)
        for ci, (pidx, P) in enumerate(cross):
            left = len(shapes) + (ai * 1000 + 2 * ci)
            right = len(shapes) + (ai * 1000 + 2 * ci + 2)
            t = "n" if (A[1] + A[3]) / 2 < 4000 else "p"
            transistors.append((t, pidx, left, right, A))

    # contacts and vias join layers (and the union themselves, so the
    # DRC spacing check can tell same-node cuts apart)
    for lay, lo, hi in ((CONT, None, None), (VIA1, M1, M2), (VIA2, M2, M3)):
        for (cidx, C) in by.get(lay, []):
            cx, cy = (C[0] + C[2]) // 2, (C[1] + C[3]) // 2
            if lay == CONT:
                hit = None
                for sid, piece in apiece.items():
                    if piece[0] <= cx <= piece[2] and piece[1] <= cy <= piece[3]:
                        hit = sid
                        break
                if hit is None:
                    hit = _containing([P for _, P in polys], (cx, cy))
                    if hit is not None:
                        hit = polys[hit][0]
            else:
                hit = _containing([r for _, r in
                                   (m1s if lo == M1 else m2s)], (cx, cy))
                if hit is not None:
                    hit = (m1s if lo == M1 else m2s)[hit][0]
                hit2 = _containing([r for _, r in
                                    (m2s if hi == M2 else m3s)], (cx, cy))
                if hit2 is not None:
                    hit2 = (m2s if hi == M2 else m3s)[hit2][0]
                    if hit is not None:
                        uf.union(hit, hit2)
                    uf.union(cidx, hit2)
                if hit is not None:
                    uf.union(cidx, hit)
                continue
            if hit is not None:
                uf.union(cidx, hit)
                m1hit = _containing([r for _, r in m1s], (cx, cy))
                if m1hit is not None:
                    uf.union(cidx, m1s[m1hit][0])

    # labels name nodes; priority rails > m3 (block nets) > m2 > m1
    names = {}
    for (x, y, s, _m) in labels:
        for pri, lst in ((3, m3s), (2, m2s), (2, m1s)):
            hit = _containing([r for _, r in lst], (x, y))
            if hit is not None:
                node = uf.find(lst[hit][0])
                if s in ("VDD", "GND"):
                    pri = 4
                cur = names.get(node)
                if cur is None or pri > cur[0]:
                    names[node] = (pri, s)
                elif cur[1] != s and cur[0] == pri:
                    raise AssertionError("node named twice: %s/%s" %
                                         (cur[1], s))
                break

    def netname(node):
        n = names.get(uf.find(node))
        return n[1] if n else "\x00%d" % uf.find(node)

    out_tr = []
    for (t, pidx, left, right, A) in transistors:
        out_tr.append((t, netname(pidx), netname(left), netname(right)))
    node_of = {}
    for lay in (M1, M2, M3, POLY, CONT, VIA1, VIA2):
        for (i, r) in by.get(lay, []):
            node_of[i] = uf.find(i)
    well = [r for _, r in by.get(NWELL, [])]
    return dict(transistors=out_tr, names={uf.find(k): v[1]
                                           for k, v in names.items()},
                node_of=node_of, uf=uf, apiece=apiece, nwell=well,
                shapes=shapes)


def lvs_compare(expected, extracted, named):
    """Layout-vs-schematic.  `named` = nets that carry labels (pins and
    rails); every other net on both sides is anonymous and matched by
    colour refinement (WL).  Transistors compare as unordered pairs."""
    exp = [(t, g, a, b) for (t, g, a, b) in expected]
    ext = [(t, g, a, b) for (t, g, a, b) in extracted]
    exp_named = {n for tr in exp for n in tr[1:] if n in named}
    ext_named = {n for tr in ext for n in tr[1:]
                 if n is not None and not n.startswith("\x00")}
    if exp_named != ext_named:
        return False, "named nets: missing=%s extra=%s" % (
            sorted(exp_named - ext_named), sorted(ext_names - exp_named)
            if False else sorted(ext_named - exp_named))

    def classify(trs, namedset):
        lab = {n: ("n:%s" % n if n in namedset else "a")
               for n in {x for tr in trs for x in tr[1:]}}
        for _ in range(len(lab) + 2):
            def sig(n):
                s = []
                for (t, g, a, b) in trs:
                    if g == n:
                        s.append(("g", t, lab[a], lab[b]))
                    if a == n:
                        s.append(("t", t, lab[g], lab[b]))
                    if b == n:
                        s.append(("t", t, lab[g], lab[a]))
                return (lab[n], tuple(sorted(map(str, s))))
            new = {n: sig(n) for n in lab}
            vals = {v: i for i, v in
                    enumerate(sorted(set(new.values()), key=str))}
            nxt = {n: ("n:%s" % n if n in namedset else "c%d" % vals[new[n]])
                   for n in lab}
            if nxt == lab:
                break
            lab = nxt
        return lab

    elab = classify(exp, exp_named)
    xlab = classify(ext, ext_named)

    def norm(trs, lab):
        return sorted((t, lab.get(g, "?"),
                       tuple(sorted((lab.get(a, "?"), lab.get(b, "?"))))
                      for (t, g, a, b) in trs)

    e, x = norm(exp, elab), norm(ext, xlab)
    if e != x:
        for i in range(min(len(e), len(x))):
            if e[i] != x[i]:
                return False, "mismatch: exp %s ext %s" % (e[i], x[i])
        return False, "transistor count %d vs %d" % (len(e), len(x))
    n_anon = len({n for tr in ext for n in tr[1:]
                  if n.startswith("\x00")})
    return True, "%d transistors, %d named nets, %d anon" % (
        len(ext), len(ext_named), n_anon)


def drc(extr):
    """Design rules on the extracted flat geometry."""
    shapes, node_of = extr["shapes"], extr["node_of"]
    errs = []
    by = {}
    for i, (lay, r) in enumerate(shapes):
        by.setdefault(lay, []).append((i, r))
    for lay, lst in by.items():
        if lay in RULES:
            w = RULES[lay][0]
            for _, r in lst:
                if min(r[2] - r[0], r[3] - r[1]) < w:
                    errs.append("width L%d %s" % (lay, r))
    for lay, lst in by.items():
        if lay not in RULES or lay == NWELL:
            continue
        s = RULES[lay][1]
        lst = sorted(lst, key=lambda t: t[1][0])
        for a in range(len(lst)):
            ia, ra = lst[a]
            for c in range(a + 1, len(lst)):
                ic, rb = lst[c]
                if rb[0] - ra[2] >= s:
                    break
                na, nc = node_of.get(ia), node_of.get(ic)
                if na is not None and na == nc:
                    continue
                if rgap(ra, rb) < s:
                    errs.append("spacing L%d %s/%s" % (lay, ra, rb))

    def enclosed(cut, rects, m):
        return any(r[0] <= cut[0] - m and r[1] <= cut[1] - m and
                   r[2] >= cut[2] + m and r[3] >= cut[3] + m for r in rects)

    act = [r for _, r in by.get(ACTIVE, [])]
    for lay in (CONT, VIA1, VIA2):
        m1r = [r for _, r in by.get(M1, [])]
        m2r = [r for _, r in by.get(M2, [])]
        m3r = [r for _, r in by.get(M3, [])]
        pol = [r for _, r in by.get(POLY, [])]
        for _, cut in by.get(lay, []):
            if lay == CONT:
                ok = enclosed(cut, m1r, ENC) and (
                    enclosed(cut, act, ENC) or enclosed(cut, pol, ENC))
            elif lay == VIA1:
                ok = enclosed(cut, m1r, ENC) and enclosed(cut, m2r, ENC)
            else:
                ok = enclosed(cut, m2r, ENC) and enclosed(cut, m3r, ENC)
            if not ok:
                errs.append("enclosure L%d %s" % (lay, cut))
    for _, P in by.get(POLY, []):
        for A in act:
            if overlap(P, A) and not (P[1] <= A[1] - TEXTEND and
                                      P[3] >= A[3] + TEXTEND):
                errs.append("poly overhang %s/%s" % (P, A))
    for A in act:
        if (A[1] + A[3]) / 2 > 4000 and \
           not enclosed(A, [r for _, r in by.get(NWELL, [])], 300):
            errs.append("nwell cover %s" % (A,))
        if not (enclosed(A, [r for _, r in by.get(NIMP, [])], 60) or
                enclosed(A, [r for _, r in by.get(PIMP, [])], 60)):
            errs.append("implant cover %s" % (A,))
    return errs

# ------------------------------------------------------------------ writers
def write_gds(ordered, path):
    out = rec(HEADER, D_INT2, i2(600))
    out += rec(BGNLIB, D_INT2, i2(*(STAMP * 2)))
    out += rec(LIBNAME, D_ASCII, a_("WATTSTONE.STDCELLS"))
    out += rec(UNITS, D_REAL8, real8(1.0 / DBU_PER_UM) +
               real8(1e-6 / DBU_PER_UM))
    for c in ordered:
        out += rec(BGNSTR, D_INT2, i2(*(STAMP * 2)))
        out += rec(STRNAME, D_ASCII, a_(c.name))
        for (nm, sx, sy) in c.srefs:
            out += (rec(SREF, D_NODATA) + rec(SNAME, D_ASCII, a_(nm)) +
                    rec(XY, D_INT4, i4(sx, sy)) + rec(ENDEL, D_NODATA))
        for (lay, (x0, y0, x1, y1)) in c.shapes:
            pts = [(x0, y0), (x1, y0), (x1, y1), (x0, y1), (x0, y0)]
            out += (rec(BOUNDARY, D_NODATA) +
                    rec(LAYER_R, D_INT2, i2(lay)) +
                    rec(DATATYPE, D_INT2, i2(0)) +
                    rec(XY, D_INT4, b"".join(i4(x, y) for x, y in pts)) +
                    rec(ENDEL, D_NODATA))
        for (x, y, s, m) in c.labels:
            out += (rec(TEXT, D_NODATA) +
                    rec(LAYER_R, D_INT2, i2(TEXTL)) +
                    rec(TEXTTYPE, D_INT2, i2(0)) +
                    rec(PRESENTATION, D_BITARRAY, b"\x00\x05") +
                    rec(STRANS, D_BITARRAY, b"\x00\x00") +
                    rec(MAG, D_REAL8, real8(m)) +
                    rec(XY, D_INT4, i4(x, y)) +
                    rec(STRING, D_ASCII, a_(s)) + rec(ENDEL, D_NODATA))
        out += rec(ENDSTR, D_NODATA)
    out += rec(ENDLIB, D_NODATA)
    with open(path, "wb") as f:
        f.write(out)
    return len(out)


COLORS = {
    NWELL: "#f0e6c8", ACTIVE: "#67b06a", POLY: "#d84b4b",
    NIMP: "#5b8dd6", PIMP: "#e0b84f", CONT: "#30343a",
    M1: "#3b6fd4", VIA1: "#111318", M2: "#9a5bd4",
    VIA2: "#111318", M3: "#1f8f8f",
}
ALPHA = {NIMP: 0.30, PIMP: 0.30}
DRAW = [NWELL, NIMP, PIMP, ACTIVE, POLY, CONT, M1, VIA1, M2, VIA2, M3]


def _bbox(shapes):
    x0 = min(r[0] for _, r in shapes)
    y0 = min(r[1] for _, r in shapes)
    x1 = max(r[2] for _, r in shapes)
    y1 = max(r[3] for _, r in shapes)
    return x0, y0, x1, y1


def render_png(shapes, labels, path, target_w=1600):
    try:
        from PIL import Image, ImageDraw, ImageFont
    except ImportError:
        return False
    x0, y0, x1, y1 = _bbox(shapes)
    sc = min(target_w / (x1 - x0), 2200 / (y1 - y0))
    W, Hh = int((x1 - x0) * sc) + 40, int((y1 - y0) * sc) + 40
    img = Image.new("RGB", (W, Hh), "#fbfbf8")
    d = ImageDraw.Draw(img, "RGBA")

    def fp(bold):
        b = "/usr/share/fonts/truetype/dejavu/DejaVuSans%s.ttf" % \
            ("-Bold" if bold else "")
        return b if os.path.exists(b) else None
    fonts = {}

    def font(px, bold=False):
        px = max(6, int(px))
        k = (px, bold)
        if k not in fonts:
            p = fp(bold)
            fonts[k] = ImageFont.truetype(p, px) if p else \
                ImageFont.load_default()
        return fonts[k]

    def to_px(r):
        return [int((r[0] - x0) * sc) + 20, Hh - 20 - int((r[3] - y0) * sc),
                int((r[2] - x0) * sc) + 20, Hh - 20 - int((r[1] - y0) * sc)]

    for lay in DRAW:
        rgb = tuple(int(COLORS[lay][i:i + 2], 16) for i in (1, 3, 5))
        a = int(255 * ALPHA.get(lay, 1.0))
        for (l, r) in shapes:
            if l != lay:
                continue
            d.rectangle(to_px(r), fill=rgb + (a,),
                        outline=(40, 44, 50, 160), width=1)
    for (x, y, s, m) in labels:
        px = m * 1000 * sc
        if px < 5:
            continue
        d.text((int((x - x0) * sc) + 20, Hh - 20 - int((y - y0) * sc)), s,
               font=font(px, m >= 1.0), fill="#16181c", anchor="mm",
               stroke_width=2, stroke_fill="#ffffff")
    img.save(path)
    return True


def render_svg(shapes, labels, path):
    x0, y0, x1, y1 = _bbox(shapes)
    W, Hh = x1 - x0, y1 - y0
    parts = ['<?xml version="1.0" encoding="UTF-8"?>',
             '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 %d %d" '
             'font-family="DejaVu Sans, sans-serif">' % (W, Hh),
             '<rect width="%d" height="%d" fill="#fbfbf8"/>' % (W, Hh)]
    for lay in DRAW:
        rgb = COLORS[lay]
        op = ' opacity="%s"' % ALPHA[lay] if lay in ALPHA else ""
        for (l, r) in shapes:
            if l != lay:
                continue
            parts.append('<rect x="%d" y="%d" width="%d" height="%d" '
                         'fill="%s"%s stroke="#00000040" stroke-width="20"/>'
                         % (r[0] - x0, y1 - r[3], r[2] - r[0], r[3] - r[1],
                            rgb, op))
    for (x, y, s, m) in labels:
        if m * 1000 < 40:
            continue
        parts.append('<text x="%d" y="%d" font-size="%d" fill="#16181c" '
                     'stroke="#ffffff" stroke-width="%d" paint-order="stroke" '
                     'text-anchor="middle" dominant-baseline="middle">%s'
                     '</text>' % (x - x0, y1 - y, m * 1000, m * 100,
                                  s.replace("&", "&amp;")))
    parts.append("</svg>")
    open(path, "w").write("\n".join(parts))
    return len("\n".join(parts))

# -------------------------------------------------------------------- spice
def write_spice(here, blocks):
    sp = os.path.join(here, "spice")
    os.makedirs(sp, exist_ok=True)
    open(os.path.join(sp, "models.sp"), "w").write(
        "* Wattstone stdcell SPICE models (LEVEL1, ~180 nm flavour)\n"
        ".model nmos nmos level=1 vto=0.42 kp=175u lambda=0.08 gamma=0.55"
        " phi=0.6 tox=4n cgso=120p cgdo=120p cj=900u mj=0.4\n"
        ".model pmos pmos level=1 vto=-0.42 kp=58u lambda=0.12 gamma=0.42"
        " phi=0.6 tox=4n cgso=120p cgdo=120p cj=1200u mj=0.45\n")
    txt = ["* Wattstone standard cells: transistor netlists",
           ".lib models.sp", ""]
    for name, d in CELLS.items():
        txt.append(".subckt %s %s VDD GND" % (name, " ".join(d.pins)))
        for k, (side, g, t0, t1) in enumerate(d.transistors()):
            txt.append("M%s%d %s %s %s %s %s W=%s L=0.20u" %
                       (side, k, t1, g, t0, "0" if side == "n" else "VDD",
                        side + "mos", "0.96u" if side == "n" else "1.44u"))
        txt.append(".ends %s\n" % name)
    for name, h in HAND.items():
        txt.append(".subckt %s %s VDD GND" % (name, " ".join(h["pins"])))
        for k, (side, g, t0, t1) in enumerate(h["trs"]):
            txt.append("M%s%d %s %s %s %s %s W=%s L=0.20u" %
                       (side, k, t1, g, t0,
                        "0" if side == "n" else "VDD",
                        side + "mos", "0.96u" if side == "n" else "0.60u"))
        txt.append(".ends %s\n" % name)
    open(os.path.join(sp, "stdcells.sp"), "w").write("\n".join(txt))
    bd = {b.name: b for b in blocks}
    txt = ["* Wattstone blocks (built from the standard cells)", ""]
    for b in blocks:
        txt.append(".subckt %s %s VDD GND" %
                   (b.name, " ".join(p for p, _ in b.pins)))
        for (cell, inst, pm) in b.instances:
            pins = (CELLS[cell].pins if cell in CELLS else
                    HAND[cell]["pins"] if cell in HAND else
                    [p for p, _ in bd[cell].pins])
            nets = [pm[p] for p in pins]
            txt.append("X%s %s VDD GND %s" % (inst, " ".join(nets), cell))
        txt.append(".ends %s\n" % b.name)
    open(os.path.join(sp, "blocks.sp"), "w").write("\n".join(txt))
    open(os.path.join(sp, "tb_inv.sp"), "w").write(
        "* FO4 inverter chain: propagation delay of the library\n"
        ".* supplied for ngspice: ngspice -b tb_inv.sp\n"
        ".include models.sp\n"
        ".include stdcells.sp\n"
        "VDD vdd 0 1.8\n"
        "VIN in 0 PULSE(0 1.8 1n 50p 50p 2n 4n)\n"
        "X1 in n1 vdd 0 INV\n"
        "X2 n1 n2 vdd 0 INV\n"
        "X3 n2 n3 vdd 0 INV\n"
        "X4 n3 out vdd 0 INV\n"
        "C1 out 0 20f\n"
        ".tran 10p 10n\n"
        ".measure tran tphl when v(out)=0.9 fall=1\n"
        ".measure tran tplh when v(out)=0.9 rise=1\n"
        ".end\n")
    open(os.path.join(sp, "tb_fa.sp"), "w").write(
        "* Full-adder truth table (ngspice)\n"
        ".include models.sp\n"
        ".include stdcells.sp\n"
        ".include blocks.sp\n"
        "VDD vdd 0 1.8\n"
        "VA a 0 DC 0\n"
        "VB b 0 DC 0\n"
        "VC c 0 DC 0\n"
        "X1 c a b s cout vdd 0 FA\n"
        ".control\n"
        "foreach ain 0 1.8\n"
        "  foreach bin 0 1.8\n"
        "    foreach cin 0 1.8\n"
        "      alter VA dc = $ain\n"
        "      alter VB dc = $bin\n"
        "      alter VC dc = $cin\n"
        "      op\n"
        "      echo A=$&ain B=$&bin CIN=$&cin S=$&v(s) COUT=$&v(cout)\n"
        "    end\n"
        "  end\n"
        "end\n"
        ".endc\n"
        ".end\n")
    open(os.path.join(sp, "tb_dff.sp"), "w").write(
        "* C2MOS D flip-flop: clock in a D pattern, watch Q\n"
        ".include models.sp\n"
        ".include stdcells.sp\n"
        ".include blocks.sp\n"
        "VDD vdd 0 1.8\n"
        "VCLK clk 0 PULSE(0 1.8 2n 100p 100p 2n 4n)\n"
        "VD d 0 PWL(0 0 3n 0 3.1n 1.8 7n 1.8 7.1n 0 12n 0 12.1n 1.8)\n"
        "X1 clk d q vdd 0 DFF\n"
        "C1 q 0 10f\n"
        ".tran 50p 16n\n"
        ".end\n")
    return sp

# --------------------------------------------------------------------- main
def build_overview(lib):
    add8, fa, dff = lib["ADD8"], lib["FA"], lib["DFF"]
    rf = lib["RFWORD8"]
    o = LC("WATTSTONE_STDCELLS", add8.w, 0)
    o.srefs.append(("ADD8", 0, 0))
    o.label(add8.w // 2, add8.h + 1500,
            "ADD8 - 8-BIT RIPPLE ADDER = 8 X FULL ADDER", 2.2)
    y2 = add8.h + 4000
    x = 0
    for nm, txt in (("FA", "FA = 11 NAND2"), ("DFF", "DFF C2MOS"),
                    ("XOR2", "XOR2"), ("XNOR2", "XNOR2"), ("MUX2", "MUX2")):
        o.srefs.append((nm, x, y2))
        o.label(x + lib[nm].w // 2, y2 + lib[nm].h + 1500, txt, 1.8)
        x += lib[nm].w + 5000
    y3 = y2 + lib["FA"].h + 5000
    o.srefs.append(("RFWORD8", 0, y3))
    o.label(rf.w // 2, y3 + rf.h + 1500,
            "RFWORD8 - 8 X 6T SRAM BITCELLS, SHARED WORDLINE, PLACED AND ROUTED", 1.8)
    y4 = y3 + rf.h + 5000
    x = 0
    for nm in ("INV", "NAND2", "NAND3", "NOR2", "AOI21", "OAI21",
               "LATCHC", "SRAM6T", "TIEH", "TIEL", "FILL"):
        o.srefs.append((nm, x, y4))
        o.label(x + lib[nm].w // 2, y4 + H + 1200, nm, 1.4)
        x += lib[nm].w
    o.label(x // 2, y4 + H + 3200,
            "STANDARD-CELL LIBRARY - TRANSISTOR LEVEL, DRC + LVS CLEAN", 2.2)
    o.h = y4 + H + 4400
    o.w = max(add8.w, rf.w, x)
    return o


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    lib = {}
    print("== generating standard cells ==")
    for name, d in CELLS.items():
        lib[name] = gen_cell(d)
    lib.update(gen_tie_fill())
    lib["SRAM6T"] = gen_sram6t()
    report = []
    for name, d in CELLS.items():
        shapes = flatten(lib[name], lib)
        labels = flatten_labels(lib[name], lib)
        ext = extract(shapes, labels)
        named = set(d.pins) | {"VDD", "GND"}
        ok, msg = lvs_compare(d.transistors(), ext["transistors"], named)
        errs = drc(ext)
        report.append((name, ok, msg, errs))
        assert ok and not errs, (name, msg, errs[:3])
    for name in ("TIEH", "TIEL", "FILL"):
        ext = extract(flatten(lib[name], lib),
                      flatten_labels(lib[name], lib))
        errs = drc(ext)
        assert not errs, (name, errs[:3])
        report.append((name, True, "passive cell", []))
    h = HAND["SRAM6T"]
    ext = extract(flatten(lib["SRAM6T"], lib),
                  flatten_labels(lib["SRAM6T"], lib))
    ok, msg = lvs_compare(h["trs"], ext["transistors"],
                          set(h["pins"]) | {"VDD", "GND"})
    errs = drc(ext)
    report.append(("SRAM6T", ok, msg, errs))
    assert ok and not errs, ("SRAM6T", msg, errs[:5])
    print("== generating and verifying blocks ==")
    blocks = blockdefs()
    bmap = {b.name: b for b in blocks}
    for bd in blocks:
        b = gen_block(bd, lib)
        lib[bd.name] = b
        ext = extract(flatten(b, lib), flatten_labels(b, lib))
        named = {n for _, n in bd.pins} | {"VDD", "GND"}
        for (cell, inst, pm) in bd.instances:
            named |= set(pm.values())
        ok, msg = lvs_compare(bd.netlist(bmap), ext["transistors"], named)
        errs = drc(ext)
        report.append((bd.name, ok, msg, errs))
        assert ok and not errs, (bd.name, msg, errs[:3])
    for name, ok, msg, errs in report:
        print("  %-7s LVS %s  %s%s" %
              (name, "PASS" if ok else "FAIL", msg,
               "" if not errs else "  DRC %d errors!" % len(errs)))

    ov = build_overview(lib)
    order = ([lib[n] for n in ("INV", "NAND2", "NAND3", "NOR2", "AOI21",
                               "OAI21", "LATCHC", "SRAM6T", "TIEH", "TIEL",
                               "FILL")] +
             [lib["DFF"], lib["FA"], lib["ADD8"], lib["XOR2"],
              lib["XNOR2"], lib["MUX2"], lib["RFWORD8"], ov])
    gds = os.path.join(here, "wattstone_stdcells.gds")
    n = write_gds(order, gds)
    shapes = flatten(ov, lib)
    labels = flatten_labels(ov, lib)
    render_png(shapes, labels,
               os.path.join(here, "wattstone_stdcells_overview.png"), 1900)
    render_svg(shapes, labels,
               os.path.join(here, "wattstone_stdcells_overview.svg"))
    fashapes = flatten(lib["FA"], lib)
    falabels = flatten_labels(lib["FA"], lib)
    render_png(fashapes, falabels,
               os.path.join(here, "fa_closeup.png"), 1750)
    render_png(flatten(lib["SRAM6T"], lib),
               flatten_labels(lib["SRAM6T"], lib),
               os.path.join(here, "sram6t_closeup.png"), 1500)
    print("GDS: %s (%d bytes, %d structures)" % (gds, n, len(order)))
    print("     %d shapes in the flattened overview" % len(shapes))
    write_spice(here, blocks)
    try:
        import gdstk
        g = gdstk.read_gds(gds)
        polys = sum(len(c.polygons) for c in g.cells)
        labs = sum(len(c.labels) for c in g.cells)
        top = [c.name for c in g.cells if c.name == "WATTSTONE_STDCELLS"]
        assert top, "top cell missing"
        print("gdstk read-back OK: %d cells, %d polygons, %d labels" %
              (len(g.cells), polys, labs))
    except ImportError:
        print("gdstk not installed: skipped third-party read-back")
    print("ALL CHECKS PASSED")


if __name__ == "__main__":
    main()
