#!/usr/bin/env python3
"""Summarise a synthesized SKY130 netlist and compare it with earlier runs.

    synth/report.py OUT_DIR TOP LABEL [NETLIST]

OUT_DIR holds stat.rpt and chk.rpt from synth/run.sh (NETLIST defaults to
OUT_DIR/netlist.v). The summary is appended to synth/history/LABEL.jsonl
(LABEL is e.g. "chip", "rv32_soc", "rv32_soc_scan"), and a table compares it
with the previous entry of the same label and with the reference entry
(synth/history/reference.json: the netlist of hardening run 3).

Logic delay is the slowest flip-flop-to-flip-flop (and port) path through the
combinational cells in the slow corner (ss_100C_1v60), as ABC's timer sees it:
flip-flops and tie cells become ports, nets with more than 50 loads (the scan
shift and test nets, which Fault leaves unbuffered and LibreLane buffers) are
treated as ideal inputs, and wires are ignored. It tracks the part of the path
that LibreLane cannot change once the netlist is frozen.
"""
import datetime
import json
import os
import re
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PDK = os.path.join(os.environ.get("PDK_ROOT", os.path.expanduser("~/.ciel")),
                   os.environ.get("PDK", "sky130A"), "libs.ref/sky130_fd_sc_hd/lib")
LIB_TT = f"{PDK}/sky130_fd_sc_hd__tt_025C_1v80.lib"
LIB_SS = f"{PDK}/sky130_fd_sc_hd__ss_100C_1v60.lib"
HIST = os.environ.get("SYNTH_HISTORY", os.path.join(ROOT, "synth/history"))


def stats(out):
    stat = open(f"{out}/stat.rpt").read()
    cells = re.findall(r"^\s+(\d+)\s+[\d.E+]+\s+cells$", stat, re.M) or \
        re.findall(r"^\s+(\d+)\s+cells$", stat, re.M)
    area = re.search(r"Chip area for (?:top )?module.*?:\s*([\d.]+)", stat)
    types = {c.replace("sky130_fd_sc_hd__", ""): int(n) for n, c in
             re.findall(r"^\s+(\d+)\s+[\d.E+]*\s*(sky130_fd_sc_hd__\w+)$", stat, re.M)}
    chk = open(f"{out}/chk.rpt").read() if os.path.exists(f"{out}/chk.rpt") else ""
    return {
        "cells": int(cells[-1]) if cells else None,
        "flip_flops": sum(n for c, n in types.items() if c.startswith(("df", "edf", "sdf", "sedf"))),
        "area_um2": round(float(area.group(1))) if area else None,
        "buffers": sum(n for c, n in types.items() if re.match(r"(buf|clkbuf)_", c)),
        "check_problems": len(re.findall(r"^Warning:", chk, re.M)),
        "top_cells": dict(sorted(types.items(), key=lambda t: -t[1])[:6]),
    }


def logic_delay_ns(netlist, top):
    """Slowest combinational path in the slow corner, flip-flops cut out."""
    with tempfile.TemporaryDirectory() as tmp:
        cut = f"{tmp}/cut.v"
        ff = "t:sky130_fd_sc_hd__*df*"
        tie = "t:sky130_fd_sc_hd__conb_1"
        ys = (f"read_liberty -lib {LIB_TT}; read_verilog {netlist}; hierarchy -top {top}; flatten; "
              f"select -set ff {ff}; select -set q @ff %x:+[Q] @ff %d; select -set d @ff %x:+[D] @ff %d; "
              f"select -set tie {tie} %x:+[HI,LO] {tie} %d; "
              f"expose -cut @q; expose @d; expose -input @tie; delete @ff {tie}; opt_clean; "
              f"splitnets -ports; opt_clean; insbuf -buf sky130_fd_sc_hd__buf_1 A X; "
              f"write_verilog -noattr {cut}")
        r = subprocess.run(["yosys", "-q", "-p", ys], capture_output=True, text=True)
        if r.returncode:
            return None
        ideal_heavy_nets(cut)
        r = subprocess.run(["yosys-abc", "-c", f"read_lib -w {LIB_SS}; read -m {cut}; topo; stime -p"],
                           capture_output=True, text=True)
        m = re.findall(r"Delay =\s*([\d.]+) ps", r.stdout)
        return round(float(m[-1]) / 1000, 1) if m else None


OUTPUT_PINS = {"X", "Y", "Q", "Q_N", "HI", "LO", "COUT", "SUM"}


def ideal_heavy_nets(path, limit=50):
    """Give every net with more than `limit` loads its own input port at the loads."""
    text = open(path).read()
    pin = re.compile(r"^(\s*\.(\w+)\()(.*?)(\s?\),?)$", re.M)
    loads = {}
    for m in pin.finditer(text):
        if m.group(2) not in OUTPUT_PINS:
            loads[m.group(3).strip()] = loads.get(m.group(3).strip(), 0) + 1
    heavy = {n: f"_ideal_{i}_" for i, (n, c) in enumerate(loads.items()) if c > limit}
    if not heavy:
        return
    text = pin.sub(lambda m: m.group(1) + heavy[m.group(3).strip()] + m.group(4)
                   if m.group(2) not in OUTPUT_PINS and m.group(3).strip() in heavy else m.group(0), text)
    head = text.index(");", text.index("module "))
    names = list(heavy.values())
    text = (text[:head] + ", " + ", ".join(names) + text[head:head + 2] + "\n"
            + "".join(f"  input {n};\n" for n in names) + text[head + 2:])
    open(path, "w").write(text)


def fmt(v, unit=""):
    if v is None:
        return "-"
    return f"{v:,}{unit}" if isinstance(v, int) else f"{v}{unit}"


def delta(new, old):
    if new is None or old is None:
        return ""
    d = new - old
    if d == 0:
        return "="
    pct = f" ({d / old * 100:+.0f}%)" if old >= 100 else ""
    return (f"{d:+,}" if isinstance(d, int) else f"{d:+.1f}") + pct


def main():
    out, top, label = sys.argv[1:4]
    netlist = sys.argv[4] if len(sys.argv) > 4 else f"{out}/netlist.v"
    git = lambda *a: subprocess.run(["git", "-C", ROOT, *a], capture_output=True, text=True).stdout.strip()
    entry = {
        "time": datetime.datetime.now().isoformat(timespec="seconds"),
        "commit": git("rev-parse", "--short", "HEAD") + ("+dirty" if git("status", "--porcelain", "--untracked-files=no") else ""),
        "label": label, "top": top,
        "abc_script": os.path.basename(os.environ.get("ABC_SCRIPT", "abc_area0.abc")),
        **stats(out),
        "logic_delay_ss_ns": logic_delay_ns(netlist, top),
    }
    os.makedirs(HIST, exist_ok=True)
    path = f"{HIST}/{label}.jsonl"
    prev = None
    if os.path.exists(path):
        lines = [l for l in open(path) if l.strip()]
        prev = json.loads(lines[-1]) if lines else None
    with open(path, "a") as f:
        f.write(json.dumps(entry) + "\n")
    ref_all = json.load(open(f"{HIST}/reference.json")) if os.path.exists(f"{HIST}/reference.json") else {}
    ref = ref_all.get(label)

    cols = [("Reference (run 3)", ref), ("Previous run", prev)]
    cols = [(n, e) for n, e in cols if e]
    rows = [("Cells", "cells", ""), ("Flip-flops", "flip_flops", ""), ("Area", "area_um2", " um2"),
            ("Buffers", "buffers", ""), ("Logic delay, ss corner", "logic_delay_ss_ns", " ns"),
            ("Check problems", "check_problems", "")]
    head = ["", "This run"] + [n for n, _ in cols] + [f"vs {n.split(' (')[0].lower()}" for n, _ in cols]
    table = [head]
    for name, key, unit in rows:
        table.append([name, fmt(entry[key], unit)] + [fmt(e.get(key), unit) for _, e in cols]
                     + [delta(entry[key], e.get(key)) for _, e in cols])
    w = [max(len(r[i]) for r in table) for i in range(len(head))]
    print(f"\nSynthesis report: {label}{'' if top == label else f' ({top})'}, ABC script {entry['abc_script']}, commit {entry['commit']}")
    for i, r in enumerate(table):
        print("  " + "  ".join(c.ljust(w[j]) if j == 0 else c.rjust(w[j]) for j, c in enumerate(r)))
        if i == 0:
            print("  " + "  ".join("-" * x for x in w))
    if label == "tt_um_leloc0609_rv32":
        print("  note: the ABC script only maps project.v here; the scan netlist passes through as it is")
    print("  top cells: " + ", ".join(f"{n} {c}" for c, n in entry["top_cells"].items()))
    if prev:
        print(f"  previous: {prev['time']}, commit {prev['commit']}, {prev.get('abc_script')}")
    print(f"  logic delay: slow corner, flip-flops cut, nets over 50 loads ideal, no wires. History: synth/history/{label}.jsonl")


if __name__ == "__main__":
    main()
