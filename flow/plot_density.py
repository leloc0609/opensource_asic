"""Standard-cell density maps of placed layouts, same colour scale, one panel each.

usage: .venv-harden/bin/python runs/trial/plot_density.py OUT.png LABEL=DEF [LABEL=DEF ...]

Density = standard-cell area / bin area in 10x10 um bins (tap, endcap, fill and
decap cells excluded, so a full row reads about 0.9). Bins above 0.85 are outlined.
"""
import re, sys, os
import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
from matplotlib.patches import Rectangle
import numpy as np

out, specs = sys.argv[1], [a.split("=", 1) for a in sys.argv[2:]]
LEF = os.path.expanduser("~/.ciel/sky130A/libs.ref/sky130_fd_sc_hd/lef/sky130_fd_sc_hd.lef")
size, cur = {}, None
for l in open(LEF):
    m = re.match(r"MACRO (\S+)", l)
    if m: cur = m.group(1)
    m = re.match(r"\s*SIZE ([\d.]+) BY ([\d.]+)", l)
    if m and cur: size[cur] = (float(m.group(1)), float(m.group(2)))
B, HOT = 10.0, 0.85

def density(path):
    t = open(path).read()
    unit = float(re.search(r"UNITS DISTANCE MICRONS (\d+)", t).group(1))
    x0, y0, x1, y1 = [float(v) / unit for v in re.search(r"DIEAREA \( (-?\d+) (-?\d+) \) \( (-?\d+) (-?\d+) \)", t).groups()]
    nx, ny = int(np.ceil((x1 - x0) / B)), int(np.ceil((y1 - y0) / B))
    d = np.zeros((ny, nx)); area = 0.0; n = 0
    comp = t[t.index("\nCOMPONENTS"):t.index("END COMPONENTS")]
    for m in re.finditer(r"- (\S+) (\S+)[^;]*?\+ (?:PLACED|FIXED) \( (-?\d+) (-?\d+) \)", comp):
        master = m.group(2)
        if re.search(r"tap|fill|decap", master) or master not in size: continue
        x, y = int(m.group(3)) / unit, int(m.group(4)) / unit
        w, h = size[master]
        # spread the cell over the bins it overlaps (cells are narrow, rows are 2.72 um)
        xs = np.arange(x, x + w, 0.46)
        for xx in xs:
            d[min(int((y + h / 2 - y0) // B), ny - 1), min(int((xx - x0) // B), nx - 1)] += 0.46 * h * min(1, (x + w - xx) / 0.46)
        area += w * h; n += 1
    pins = []
    if "\nPINS" in t:
        for m in re.finditer(r"- (\S+) \+ NET[^;]*?\+ (?:PLACED|FIXED) \( (-?\d+) (-?\d+) \)", t[t.index("\nPINS"):t.index("END PINS")]):
            pins.append((int(m.group(2)) / unit, int(m.group(3)) / unit))
    return d / (B * B), (x0, y0, x1, y1), area, n, pins

fig, axes = plt.subplots(len(specs), 1, figsize=(12, 4.3 * len(specs)), squeeze=False)
for ax, (label, path) in zip(axes[:, 0], specs):
    d, (x0, y0, x1, y1), area, n, pins = density(path)
    ny, nx = d.shape
    core = d[1:-1, 1:-1]  # ignore the empty die margin bins for the statistics
    im = ax.imshow(d, origin="lower", extent=(x0, x0 + nx * B, y0, y0 + ny * B), cmap="YlOrRd",
                   vmin=0, vmax=1.0, interpolation="nearest")
    hot = 0
    for j in range(ny):
        for i in range(nx):
            if d[j, i] > HOT:
                hot += 1
                ax.add_patch(Rectangle((x0 + i * B, y0 + j * B), B, B, fill=False, ec="#222", lw=0.8))
    for x, y in pins:
        ax.plot([x], [y], marker="|", color="#333", ms=5, mew=0.8)
    ax.set_xlim(x0, x1); ax.set_ylim(y0, y1); ax.set_aspect("equal")
    ax.set_title(f"{label}:  {n:,} cells, {area:,.0f} µm²,  mean density {core.mean():.2f},  "
                 f"bins > {HOT}: {hot}", fontsize=11, loc="left")
    ax.set_ylabel("y (µm)")
axes[-1, 0].set_xlabel("x (µm)     pins: ticks on the top edge;  outlined bins: density > 0.85")
cb = fig.colorbar(im, ax=axes[:, 0].tolist(), orientation="horizontal", fraction=0.025, pad=0.04, aspect=50)
cb.set_label("standard-cell area / bin area (10 µm bins)")
fig.savefig(out, dpi=150, bbox_inches="tight")
print(out)
