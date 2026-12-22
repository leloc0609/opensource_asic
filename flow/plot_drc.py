"""Plot detailed-routing violations (TritonRoute .drc) over the placement.

usage: .venv-harden/bin/python runs/trial/plot_drc.py DEF DRC OUT.png [TITLE]

Background: standard-cell area per 10x10 um bin (taps/fill excluded).
Dots: named flip-flops by block (cpu register file, rest of cpu, spi, uart,
timer, gpio). Marks: violations by type. Ticks on the border: I/O pins.
"""
import re, sys, os, glob, collections
import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np

deff, drcf, out = sys.argv[1:4]
title = sys.argv[4] if len(sys.argv) > 4 else os.path.basename(drcf)

LEF = os.path.expanduser("~/.ciel/sky130A/libs.ref/sky130_fd_sc_hd/lef/sky130_fd_sc_hd.lef")
size, cur = {}, None
for l in open(LEF):
    m = re.match(r"MACRO (\S+)", l)
    if m: cur = m.group(1)
    m = re.match(r"\s*SIZE ([\d.]+) BY ([\d.]+)", l)
    if m and cur: size[cur] = (float(m.group(1)), float(m.group(2)))

t = open(deff).read()
unit = float(re.search(r"UNITS DISTANCE MICRONS (\d+)", t).group(1))
x0, y0, x1, y1 = [float(v) / unit for v in re.search(r"DIEAREA \( (-?\d+) (-?\d+) \) \( (-?\d+) (-?\d+) \)", t).groups()]

B = 10.0
nx, ny = int(np.ceil((x1 - x0) / B)), int(np.ceil((y1 - y0) / B))
dens = np.zeros((ny, nx))
groups = collections.defaultdict(list)
def block(name):
    n = name.replace("\\", "")
    if ".cpu.regs" in n: return "cpu register file"
    for key, lab in ((r"\.cpu\b", "cpu (other)"), (r"\.spi\b", "spi_mem"), (r"\.uart0\b", "uart"),
                     (r"\.timer", "timer"), (r"\.gpio", "gpio")):
        if re.search(key, n): return lab
    return None
# Fault renamed the flip-flops (_8777_); the block shows in the net on their Q pin
qblock = {}
nets = t[t.index("\nNETS"):t.index("END NETS")]
for m in re.finditer(r"- (\S+)((?:\s*\( \S+ \S+ \))+)", nets):
    b = block(m.group(1))
    if b:
        for inst, pin in re.findall(r"\( (\S+) (\S+) \)", m.group(2)):
            if pin == "Q": qblock[inst] = b
comp = t[t.index("\nCOMPONENTS"):t.index("END COMPONENTS")]
for m in re.finditer(r"- (\S+) (\S+)[^;]*?\+ (?:PLACED|FIXED) \( (-?\d+) (-?\d+) \)", comp):
    name, master = m.group(1), m.group(2)
    if re.search(r"tap|fill|decap", master) or master not in size: continue
    x, y = int(m.group(3)) / unit, int(m.group(4)) / unit
    w, h = size[master]
    dens[min(int((y - y0) // B), ny - 1), min(int((x - x0) // B), nx - 1)] += w * h
    if re.search(r"df[a-z]*tp|dfrtp", master):
        b = qblock.get(name) or block(name)
        if b: groups[b].append((x + w / 2, y + h / 2))
dens /= B * B

pins = []
if "\nPINS" in t:
    for m in re.finditer(r"- (\S+) \+ NET[^;]*?\+ (?:PLACED|FIXED) \( (-?\d+) (-?\d+) \)", t[t.index("\nPINS"):t.index("END PINS")]):
        pins.append((m.group(1), int(m.group(2)) / unit, int(m.group(3)) / unit))

viol = collections.defaultdict(list)
vtype = None
for l in open(drcf):
    m = re.match(r"\s*violation type:\s*(.+)", l)
    if m: vtype = m.group(1).strip(); continue
    m = re.search(r"bbox = \(\s*([-\d.]+),\s*([-\d.]+)\s*\) - \(\s*([-\d.]+),\s*([-\d.]+)\s*\) on Layer (\S+)", l)
    if m and vtype:
        a, b, c, d = map(float, m.groups()[:4])
        viol[vtype].append(((a + c) / 2, (b + d) / 2, m.group(5)))
total = sum(len(v) for v in viol.values())

fig, ax = plt.subplots(figsize=(15, 7.6))
im = ax.imshow(dens, origin="lower", extent=(x0, x0 + nx * B, y0, y0 + ny * B),
               cmap="Greys", vmin=0, vmax=1.0, alpha=0.55, interpolation="nearest")
cb = fig.colorbar(im, ax=ax, fraction=0.025, pad=0.01); cb.set_label("cell area / bin area (10 µm bins)")
colors = {"cpu register file": "#4C72B0", "cpu (other)": "#8DA0CB", "spi_mem": "#DD8452",
          "uart": "#55A868", "timer": "#8172B3", "gpio": "#937860"}
for b, pts in groups.items():
    p = np.array(pts)
    ax.scatter(p[:, 0], p[:, 1], s=6, c=colors[b], alpha=0.7, label=f"{b} FFs ({len(pts)})", linewidths=0)
vmark = {"Short": ("x", "#C44E52"), "Metal Spacing": ("+", "#E377C2"), "Cut Spacing": ("^", "#FF7F0E")}
for k, pts in sorted(viol.items(), key=lambda kv: -len(kv[1])):
    mk, col = vmark.get(k, ("o", "#17BECF"))
    p = np.array([(a, b) for a, b, _ in pts])
    ax.scatter(p[:, 0], p[:, 1], marker=mk, s=40, c=col, linewidths=1.4, label=f"{k} ({len(pts)})", zorder=5)
for n, x, y in pins:
    ax.plot([x], [y], marker="|" if y in (y0, y1) or abs(y - y1) < 2 or abs(y - y0) < 2 else "_",
            color="black", ms=8, mew=1.2)
    short = re.sub(r"\[(\d+)\]", r"\1", n)
    if re.match(r"(uio|uo|ui)", short):
        ax.annotate(short, (x, y), fontsize=5, rotation=90, ha="center",
                    va="bottom" if abs(y - y1) < 5 else "top", xytext=(0, 3 if abs(y - y1) < 5 else -3),
                    textcoords="offset points")
ax.set_xlim(x0, x1); ax.set_ylim(y0, y1); ax.set_aspect("equal")
ax.set_xlabel("x (µm)"); ax.set_ylabel("y (µm)")
layers = collections.Counter(l for v in viol.values() for _, _, l in v)
ax.set_title(f"{title}: {total} routing violations  ({', '.join(f'{k} {v}' for k, v in layers.most_common())})")
ax.legend(loc="upper left", bbox_to_anchor=(1.07, 1.0), fontsize=8, frameon=False)
fig.tight_layout(); fig.savefig(out, dpi=170)
print(f"{total} violations -> {out}")
for k, v in viol.items(): print(f"  {k}: {len(v)}")
