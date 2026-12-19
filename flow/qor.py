#!/usr/bin/env python3
"""Per-step quality-of-results (QoR) report for a finished LibreLane run.

    flow/qor.py RUN_DIR [--compare OTHER_RUN_DIR ...] [--all] [--md FILE]

RUN_DIR is a LibreLane run folder (runs/ci-run3, or the "runs/wokwi" folder
inside a downloaded tt-gds-action artifact): one sub-folder per step, each with
state_in.json, state_out.json and runtime.txt.

LibreLane copies every metric forward from step to step, so a value seen after
step 50 may have been measured at step 12. This report only shows a value in
the row of the step that changed it (state_out differs from state_in), and
timing is shown per corner group, because the timing checks during placement
and routing (STA mid-PnR) only measure the typical corner (nom_tt); the slow
corner is measured before layout (step 12) and at sign-off.

Columns:
  cells     standard cells without fill, tap and decap cells
  util      utilisation of the core area
  +buf      repair buffers added by this step; (hold) of which hold-fix buffers
  wire      wire length, um (global route estimate, then detailed route)
  setup tt / ss   worst setup slack, ns, typical / slow corners (worst of nom/min/max)
  hold      worst hold slack, ns, all measured corners
  vio       setup violations (paths), when measured
  drc       routing DRC errors, then Magic DRC errors
"""
import argparse
import glob
import json
import os
import re

FILLERS = ("fill_cell", "tap_cell")


def load(path):
    try:
        return json.load(open(path))
    except (OSError, ValueError):
        return None


def runtime_s(step_dir):
    try:
        h, m, s = open(f"{step_dir}/runtime.txt").read().strip().split(":")
        return int(h) * 3600 + int(m) * 60 + float(s)
    except (OSError, ValueError):
        return None


def cells(m):
    n = m.get("design__instance__count")
    if n is None:
        return None
    return n - sum(m.get(f"design__instance__count__class:{c}", 0) or 0 for c in FILLERS)


def buffers(m):
    """Buffers added by the flow's repair steps (includes the hold buffers)."""
    return m.get("design__instance__count__class:timing_repair_buffer") or 0


def hold_buffers(m):
    return m.get("design__instance__count__hold_buffer") or 0


def corner_values(metrics, keys, name):
    """{corner: value} for metric `name` among the keys this step measured."""
    out = {}
    for k in keys:
        if k.startswith(f"{name}__corner:"):
            out[k.split("__corner:")[1]] = metrics[k]
    return out


def steps(run):
    dirs = [d for d in glob.glob(f"{run}/[0-9]*-*") if os.path.isdir(d)]
    return sorted(dirs, key=lambda d: int(os.path.basename(d).split("-")[0]))


def analyse(run):
    rows, prev_out = [], {}
    for d in steps(run):
        so = load(f"{d}/state_out.json")
        si = load(f"{d}/state_in.json")
        if not so:
            continue
        mo = so.get("metrics", {})
        mi = (si or {}).get("metrics", prev_out)
        changed = {k for k, v in mo.items() if mi.get(k) != v}
        setup = corner_values(mo, changed, "timing__setup__ws")
        hold = corner_values(mo, changed, "timing__hold__ws")
        r = {
            "step": os.path.basename(d),
            "time": runtime_s(d),
            "cells": cells(mo) if cells(mo) != cells(mi) else None,
            "util": mo.get("design__instance__utilization") if "design__instance__utilization" in changed else None,
            "buf": buffers(mo) - buffers(mi) if buffers(mo) != buffers(mi) else None,
            "hold_buf": hold_buffers(mo) - hold_buffers(mi) if hold_buffers(mo) != hold_buffers(mi) else None,
            "wire": None,
            "setup_tt": min((v for c, v in setup.items() if "_tt_" in c), default=None),
            "setup_ss": min((v for c, v in setup.items() if "_ss_" in c), default=None),
            "setup_corners": sorted(setup),
            "hold": min(hold.values(), default=None),
            "vio": None,
            "drc": None,
        }
        for k in ("global_route__wirelength", "route__wirelength"):
            if k in changed:
                r["wire"] = mo[k]
        if setup:
            vio = corner_values(mo, changed, "timing__setup_vio__count")
            r["vio"] = sum(vio.values()) if vio else mo.get("timing__setup_vio__count")
        for k in ("route__drc_errors", "magic__drc_error__count"):
            if k in changed:
                r["drc"] = mo[k]
        r["interesting"] = any(r[k] is not None for k in ("cells", "util", "buf", "wire", "setup_tt",
                                                          "setup_ss", "hold", "drc"))
        rows.append(r)
        prev_out = mo
    final = prev_out  # metrics after the last finished step (a run still going has no final state)
    return rows, final


def hold_buffer_loads(run):
    """Count what the hold-fix buffers (instances named hold*) drive in final/nl."""
    nl = glob.glob(f"{run}/final/nl/*.nl.v")
    if not nl:
        return None
    t = open(nl[0]).read()
    conn = {}
    for typ, name, body in re.findall(r"^\s*(sky130_fd_sc_hd__\w+)\s+(\S+)\s*\((.*?)\);", t, re.M | re.S):
        conn[name] = (typ, dict((p, n.strip()) for p, n in re.findall(r"\.(\w+)\(([^()]*)\)", body)))
    loads = {}
    for name, (typ, pins) in conn.items():
        for pin, net in pins.items():
            if pin not in ("X", "Y", "Q", "Q_N"):
                loads.setdefault(net, []).append((name, typ, pin))
    holds = [n for n in conn if n.startswith("hold")]
    kinds = {}
    for h in holds:
        for name, typ, pin in loads.get(conn[h][1].get("X"), []):
            if "scanchain_mux" in name:
                k = "scan-mux shift inputs (A1)" if pin == "A1" else "scan-mux logic inputs (A0)"
            elif "df" in typ.split("__")[1] and pin == "D":
                k = "flip-flop D inputs"
            else:
                k = "other cells"
            kinds[k] = kinds.get(k, 0) + 1
    return len(holds), sorted(kinds.items(), key=lambda x: -x[1])


def f(v, kind=""):
    if v is None:
        return ""
    if kind == "pct":
        return f"{v * 100:.0f}%"
    if kind == "ns":
        return f"{v:+.2f}"
    if kind == "s":
        return f"{v:.0f}s" if v < 60 else f"{v / 60:.1f}m"
    if isinstance(v, float):
        return f"{v:,.0f}"
    return f"{v:,}"


def table(head, body, align):
    w = [max(len(str(r[i])) for r in [head] + body) for i in range(len(head))]
    out = ["  " + "  ".join(h.ljust(w[i]) if align[i] == "l" else h.rjust(w[i]) for i, h in enumerate(head)),
           "  " + "  ".join("-" * x for x in w)]
    for r in body:
        out.append("  " + "  ".join(str(c).ljust(w[i]) if align[i] == "l" else str(c).rjust(w[i])
                                    for i, c in enumerate(r)))
    return "\n".join(out)


def worst(final, name, sel):
    v = [val for k, val in final.items() if k.startswith(f"{name}__corner:") and sel(k)]
    return min(v) if v else None


def summary(final, rows):
    tot = sum(r["time"] or 0 for r in rows)
    return {
        "Standard cells (no fill/tap)": f(cells(final)),
        "Utilisation": f(final.get("design__instance__utilization"), "pct"),
        "Repair buffers (of which hold)": f"{f(buffers(final))} ({f(hold_buffers(final))})",
        "Wire length (um)": f(final.get("route__wirelength")),
        "Setup slack, slow corners (ns)": f(worst(final, "timing__setup__ws", lambda k: "_ss_" in k), "ns"),
        "Setup slack, typical corners (ns)": f(worst(final, "timing__setup__ws", lambda k: "_tt_" in k), "ns"),
        "Hold slack, all corners (ns)": f(final.get("timing__hold__ws"), "ns"),
        "Setup / hold violations": f"{f(final.get('timing__setup_vio__count'))} / {f(final.get('timing__hold_vio__count'))}",
        "Max slew / cap / fanout violations": " / ".join(f(final.get(f"design__max_{k}_violation__count"))
                                                       for k in ("slew", "cap", "fanout")),
        "Routing DRC / Magic DRC / LVS errors": " / ".join(f(final.get(k)) for k in
                                                         ("route__drc_errors", "magic__drc_error__count",
                                                          "design__lvs_error__count")),
        "Antenna violations (nets)": f(final.get("antenna__violating__nets")),
        "Run time (LibreLane steps)": f(tot, "s"),
    }


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("run")
    ap.add_argument("--compare", nargs="*", default=[], help="other run folders for the summary")
    ap.add_argument("--all", action="store_true", help="show every step, not only those that change QoR")
    ap.add_argument("--md", help="also write the report to this file")
    a = ap.parse_args()

    rows, final = analyse(a.run)
    if not rows:
        raise SystemExit(f"no LibreLane steps found in {a.run}")
    out = [f"QoR per step: {a.run} ({len(rows)} steps)\n"]
    head = ["step", "time", "cells", "util", "+buf", "(hold)", "wire", "setup tt", "setup ss", "hold", "vio", "drc"]
    body = []
    for r in rows:
        if not (a.all or r["interesting"]):
            continue
        body.append([r["step"][:34], f(r["time"], "s"), f(r["cells"]), f(r["util"], "pct"),
                     f(r["buf"]) if r["buf"] is None else f"{r['buf']:+,}",
                     f(r["hold_buf"]) if r["hold_buf"] is None else f"{r['hold_buf']:+,}", f(r["wire"]),
                     f(r["setup_tt"], "ns"), f(r["setup_ss"], "ns"), f(r["hold"], "ns"), f(r["vio"]), f(r["drc"])])
    out.append(table(head, body, "lrrrrrrrrrrr"))
    mid = [r for r in rows if r["setup_corners"] and "stamidpnr" in r["step"]]
    if mid and all(not any("_ss_" in c for c in r["setup_corners"]) for r in mid):
        out.append("\n  note: the timing checks during placement and routing (stamidpnr) measured only "
                   + ", ".join(sorted({c for r in mid for c in r["setup_corners"]}))
                   + "; the slow corner is only measured before layout and at sign-off. Hold before clock-tree synthesis (step 31) uses ideal clocks and is not meaningful.")

    slow = sorted((r for r in rows if r["time"]), key=lambda r: -r["time"])[:5]
    out.append("\nSlowest steps: " + ", ".join(f"{r['step']} {f(r['time'], 's')}" for r in slow))

    hb = hold_buffer_loads(a.run)
    if hb:
        n, kinds = hb
        out.append(f"\nHold buffers in the final netlist: {n:,}; what they drive:")
        out.append("  " + ", ".join(f"{v:,} {k}" for k, v in kinds))

    runs = [(a.run, final)] + [(c, analyse(c)[1]) for c in a.compare]
    allrows = {a.run: rows, **{c: analyse(c)[0] for c in a.compare}}
    sums = {name: summary(fin, allrows[name]) for name, fin in runs}
    head = ["Final QoR"] + [os.path.basename(os.path.normpath(n)) for n, _ in runs]
    body = [[k] + [sums[n][k] for n, _ in runs] for k in sums[a.run]]
    out.append("\n" + table(head, body, "l" + "r" * len(runs)))

    text = "\n".join(out)
    print(text)
    if a.md:
        open(a.md, "w").write("```\n" + text + "\n```\n")


if __name__ == "__main__":
    main()
