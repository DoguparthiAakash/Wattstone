# Says where a chip trial is congested: python3 report.py <output directory>
import collections
import pathlib
import re
import sys

out = pathlib.Path(sys.argv[1])
boxes = {}
for tcl in [out / 'macros.tcl']:
    for name, x, y in re.findall(r'-macro_name (\S+) -location \{([\d.]+) ([\d.]+)\}', tcl.read_text()):
        boxes[name] = [float(x), float(y)]
for name, module in (('u_cpu', 'wattstone_cpu_cluster'), ('u_gpu', 'wattstone_gpu_cluster'),
                     ('u_neural', 'wattstone_neural_engine')):
    lef = (out / 'lefs' / f'{module}.lef').read_text()
    w, h = map(float, re.search(r'^\s*SIZE\s+([\d.]+)\s+BY\s+([\d.]+)', lef, re.M).groups())
    x, y = boxes[name]
    boxes[name] = (x, y, x + w, y + h)
    obs = lef[lef.index('\n  OBS'):] if '\n  OBS' in lef else ''
    layers, layer = collections.Counter(), None
    for line in obs.splitlines():
        t = line.split()
        if t[:1] == ['LAYER']:
            layer = t[1]
        elif t[:1] in (['RECT'], ['POLYGON']):
            layers[layer] += 1
    pins = collections.Counter(re.findall(r'PORT\s+LAYER (\S+)', lef))
    print(f'{name}: {w:.0f} x {h:.0f} um at ({x:.0f}, {y:.0f}); pins {dict(pins)}; obstructions {dict(layers)}')

rpts = list(out.glob('**/congestion*.rpt'))
if not rpts:
    sys.exit('no congestion report')
text = rpts[-1].read_text()
where = collections.Counter()
tiles = collections.Counter()
for x1, y1, x2, y2, layer in re.findall(
        r'bbox\s*=\s*\(([\d.]+),\s*([\d.]+)\)\s*-\s*\(([\d.]+),\s*([\d.]+)\) on Layer (\S+)', text):
    x, y = (float(x1) + float(x2)) / 2, (float(y1) + float(y2)) / 2
    region = 'open area'
    for name, (a, b, c, d) in boxes.items():
        if a <= x <= c and b <= y <= d:
            region = f'over {name}'
        elif a - 40 <= x <= c + 40 and b - 40 <= y <= d + 40:
            region = f'edge of {name}'
    where[region, layer] += 1
    tiles[int(x // 200) * 200, int(y // 200) * 200] += 1
print(f'{sum(where.values())} congested places')
for (region, layer), n in where.most_common(25):
    print(f'  {n:6d}  {region}  layer {layer}')
print('worst 200 um squares:', tiles.most_common(10))
print(text[:1500])
