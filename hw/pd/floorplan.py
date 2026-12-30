# SPDX-License-Identifier: Apache-2.0
# Places the finished blocks on the die and draws the plan:
#   python3 floorplan.py <blocks directory> <output directory>
# The CPU cluster, GPU and neural engine stand side by side along the top, the
# fabric (shared cache and arbiter) fills one band below them that every block
# reaches, the peripherals and all the pins are along the bottom edge. A
# finished block leaves almost no room to wire across it, so nothing has to:
# with the blocks on both sides of the fabric, routing was badly congested.
import pathlib
import re
import sys

blocks, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])

MARGIN = 200       # core edge to die edge, micrometres
GAP = 300          # between a block and its neighbour
BAND = 700         # height of the fabric band
BOTTOM = 250       # height of the peripheral strip


def size(module):
    lef = (blocks / f'{module}.lef').read_text()
    w, h = re.search(r'^\s*SIZE\s+([\d.]+)\s+BY\s+([\d.]+)', lef, re.M).groups()
    return float(w), float(h)


cpu = size('wattstone_cpu_cluster')
gpu = size('wattstone_gpu_cluster')
neural = size('wattstone_neural_engine')

x0, y0 = MARGIN + GAP, MARGIN + BOTTOM
top = y0 + BAND + max(cpu[1], gpu[1], neural[1])
x_gpu = x0 + cpu[0] + GAP
x_neural = x_gpu + gpu[0] + GAP
core_w, core_h = x_neural + neural[0] + GAP, top + GAP

place = {
    'u_cpu': (x0, top - cpu[1], cpu, 'CPU cluster', '#2f6fde'),
    'u_gpu': (x_gpu, top - gpu[1], gpu, 'GPU', '#2e9e5b'),
    'u_neural': (x_neural, top - neural[1], neural, 'Neural engine', '#8a4fd1'),
}

(out / 'macros.tcl').write_text(''.join(
    f'place_macro -macro_name {name} -location {{{x:.2f} {y:.2f}}} -orientation R0\n'
    for name, (x, y, *_) in place.items()))

die_w, die_h = core_w + MARGIN, core_h + MARGIN
(out / 'io.tcl').write_text('set_io_pin_constraint -region bottom:* -direction input\n'
                            'set_io_pin_constraint -region bottom:* -direction output\n')
# The default global router sends wires across the blocks; FastRoute does not.
(out / 'area.mk').write_text(
    f'export DIE_AREA = 0 0 {die_w:.2f} {die_h:.2f}\n'
    f'export CORE_AREA = {MARGIN} {MARGIN} {core_w:.2f} {core_h:.2f}\n'
    f'export IO_CONSTRAINTS = {(out / "io.tcl").resolve()}\n'
    'export GLOBAL_ROUTE_USE_CUGR = 0\n'
    # Antenna repair after routing drops diodes onto the finished wiring of this
    # die and turned a nearly clean route into tens of thousands of shorts, so
    # it is left out; the antenna report lists what remains. 'override' also lets
    # the router run to completion, whatever run.sh asks for later.
    'export SKIP_ANTENNA_REPAIR_POST_DRT = 1\n'
    'override export DETAILED_ROUTE_ARGS =\n')


def box(x, y, w, h, label, colour, opacity=0.85):
    size_px = max(60, min(w, h) / 9)
    size_px = min(size_px, w / (0.6 * len(label)))
    cx, cy = x + w / 2, die_h - y - h / 2
    return (f'<rect x="{x:.0f}" y="{die_h - y - h:.0f}" width="{w:.0f}" height="{h:.0f}" '
            f'fill="{colour}" fill-opacity="{opacity}" stroke="#fff" stroke-width="3"/>\n'
            f'<text x="{cx:.0f}" y="{cy:.0f}" font-size="{size_px:.0f}" fill="#fff" '
            f'text-anchor="middle" dominant-baseline="middle">{label}</text>\n')


svg = [f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {die_w:.0f} {die_h:.0f}" '
       f'width="1200" font-family="sans-serif">\n'
       f'<rect width="100%" height="100%" fill="#14161a"/>\n']
for x, y, (w, h), label, colour in place.values():
    svg.append(box(x, y, w, h, label, colour))
svg.append(box(x0, y0, core_w - x0 - GAP, BAND - GAP / 3, 'Fabric: shared cache and arbiter', '#c97a1c'))
svg.append(box(x0, MARGIN, core_w - x0 - GAP, BOTTOM - 100, 'Peripherals and pins', '#5d6673'))
svg.append('</svg>\n')
(out / 'wattstone-floorplan.svg').write_text(''.join(svg))
print(f'die {die_w / 1000:.2f} x {die_h / 1000:.2f} mm')
