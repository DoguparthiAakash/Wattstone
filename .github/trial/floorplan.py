# SPDX-License-Identifier: Apache-2.0
# Places the finished blocks on the die and draws the plan:
#   python3 floorplan.py <blocks directory> <output directory>
# The CPU cluster is on the left, the GPU and the neural engine are stacked on
# the right, and the fabric (shared cache and arbiter) is in the channel between
# them, where every block can reach it. Peripherals go along the bottom.
import os
import pathlib
import re
import sys

blocks, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])

MARGIN = 60        # core edge to die edge, micrometres
GAP = 100          # between a block and its neighbour
CHANNEL = 800000   # area kept for the fabric's standard cells, um^2
BOTTOM = 250       # height of the peripheral strip


def size(module):
    lef = (blocks / f'{module}.lef').read_text()
    w, h = re.search(r'^\s*SIZE\s+([\d.]+)\s+BY\s+([\d.]+)', lef, re.M).groups()
    return float(w), float(h)


cpu = size('wattstone_cpu_cluster')
gpu = size('wattstone_gpu_cluster')
neural = size('wattstone_neural_engine')

BAND = int(os.environ.get('BAND', 700))     # height of the fabric band, row layout
x0, y0 = MARGIN + GAP, MARGIN + BOTTOM
if os.environ.get('ROW'):
    # The blocks side by side along the top, the fabric in one band below them.
    tallest = max(cpu[1], gpu[1], neural[1])
    top = y0 + BAND + tallest
    gx = x0 + cpu[0] + GAP
    nx = gx + gpu[0] + GAP
    core_w, core_h = nx + neural[0] + GAP, top + GAP
    place = {
        'u_cpu': (x0, top - cpu[1], cpu, 'CPU cluster', '#2f6fde'),
        'u_gpu': (gx, top - gpu[1], gpu, 'GPU', '#2e9e5b'),
        'u_neural': (nx, top - neural[1], neural, 'Neural engine', '#8a4fd1'),
    }
    channel, height = 500, BAND
else:
    right = max(gpu[0], neural[0])
    height = max(cpu[1], gpu[1] + GAP + neural[1])
    channel = max(500, CHANNEL / height)
    x_right = x0 + cpu[0] + channel
    core_w, core_h = x_right + right + GAP, y0 + height + GAP
    top = y0 + height
    place = {
        'u_cpu': (x0, top - cpu[1], cpu, 'CPU cluster', '#2f6fde'),
        'u_gpu': (x_right, top - gpu[1], gpu, 'GPU', '#2e9e5b'),
        'u_neural': (x_right, y0, neural, 'Neural engine', '#8a4fd1'),
    }

(out / 'macros.tcl').write_text(''.join(
    f'place_macro -macro_name {name} -location {{{x:.2f} {y:.2f}}} -orientation R0\n'
    for name, (x, y, *_) in place.items()))

die_w, die_h = core_w + MARGIN, core_h + MARGIN
(out / 'area.mk').write_text(
    f'export DIE_AREA = 0 0 {die_w:.2f} {die_h:.2f}\n'
    f'export CORE_AREA = {MARGIN} {MARGIN} {core_w:.2f} {core_h:.2f}\n')


def box(x, y, w, h, label, colour, opacity=0.85):
    size_px = max(18, min(w, h) / 9)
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
svg.append(box(x0 + cpu[0] + GAP / 2, y0, channel - GAP, height, 'Fabric', '#c97a1c'))
svg.append(box(x0, MARGIN, core_w - x0 - GAP, BOTTOM - GAP / 2, 'Peripherals', '#5d6673'))
svg.append('</svg>\n')
(out / 'wattstone-floorplan.svg').write_text(''.join(svg))
print(f'die {die_w / 1000:.2f} x {die_h / 1000:.2f} mm')
(out / 'io.tcl').write_text('set_io_pin_constraint -region bottom:* -direction input\n'
                         'set_io_pin_constraint -region bottom:* -direction output\n')
