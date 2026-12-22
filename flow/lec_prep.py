"""Prepare two gate-level netlists for a combinational equivalence check (flow/lec.sh).

Each netlist becomes one module, gold or gate, in which every flip-flop that
exists in both is cut: its Q becomes an input ffq_<name>, its D an output
ffd_<name> (and an asynchronous reset an output ffr_<name>). The check is then
combinational: the same named cut points must be driven by equivalent logic.
Flip-flops that exist in only one netlist (Fault's boundary cells, project.v
registers written as RTL) stay flip-flops and are matched by their net names.

  python3 flow/lec_prep.py scan  GOLD GATE OUTDIR   # LEC 2: rv32_soc vs rv32_soc_scan
  python3 flow/lec_prep.py chip  GOLD GATE OUTDIR   # LEC 3-5: two flat chip netlists
"""
import re
import sys

FF = re.compile(r"\n(\s*)(sky130_fd_sc_hd__df[rx]tp_\d+)\s+(\S+)\s*\(((?:(?!\);).)*?)\);", re.S)
PHYS = r"sky130_(?:fd|ef)_sc_hd__(?:tapvpwrvgnd|decap|fill|diode)\w*"


def esc(net):
    """Escaped Verilog names need their trailing space."""
    net = net.strip()
    return net + " " if net.startswith("\\") else net


def norm(inst):
    """Instance name shared by all netlists: no escape, no Fault/top prefixes."""
    name = inst.lstrip("\\").replace("__uuf__.", "")
    return re.sub(r"[^A-Za-z0-9_]", "_", name)


def strip_physical(text):
    text = re.sub(r"\n\s*" + PHYS + r"\s+\S+\s*\([^;]*?\);", "", text, flags=re.S)
    return re.sub(r"\n\s*" + PHYS + r"\s+\S+\s*;", "", text)


def ff_names(text):
    return {norm(m.group(3)) for m in FF.finditer(text)}


def cut(text, module, only):
    ports, body, done = [], [], set()

    def one(m):
        n = norm(m.group(3))
        if n not in only:
            return m.group(0)
        done.add(n)
        pins = {a: b for a, b in re.findall(r"\.(\w+)\(([^()]*)\)", m.group(4))}
        ports.extend([f"input ffq_{n}", f"output ffd_{n}"])
        body.append(f"  assign {esc(pins['Q'])} = ffq_{n};\n  assign ffd_{n} = {esc(pins['D'])};\n")
        if "RESET_B" in pins:
            ports.append(f"output ffr_{n}")
            body.append(f"  assign ffr_{n} = {esc(pins['RESET_B'])};\n")
        return "\n"

    text = FF.sub(one, text)
    hdr = re.search(r"module " + re.escape(module) + r"\s*\(", text)
    i = hdr.end()
    text = text[:i] + "".join(p.split()[1] + ", " for p in ports) + text[i:]
    j = text.index(";", i) + 1
    text = text[:j] + "\n" + "".join(f"  {p};\n" for p in ports) + text[j:]
    k = text.rindex("endmodule")
    return text[:k] + "".join(body) + text[k:], done


def rename_top(text, new):
    return re.sub(r"\bmodule\s+\S+\s*\(", f"module {new}(", text, count=1)


def main():
    mode, gold_in, gate_in, out = sys.argv[1:5]
    gold = strip_physical(open(gold_in).read())
    gate = strip_physical(open(gate_in).read())
    if mode == "scan":
        gold = gold.replace("module rv32_soc(", "module gold(", 1)
        gate = re.sub(r"module rv32_soc_scan\(([^)]*)\);", lambda m: "module gate(" + ", ".join(
            p for p in m.group(1).replace(" ", "").split(",")
            if p not in ("sin", "shift", "sout", "tck", "test")) + ");", gate, count=1)
        for decl, repl in (("input sin;", "wire sin = 1'b0;"), ("input shift;", "wire shift = 1'b0;"),
                           ("input test;", "wire test = 1'b0;"), ("input tck;", "wire tck = clk;"),
                           ("output sout;", "wire sout;")):
            assert gate.count("  " + decl + "\n") == 1, decl
            gate = gate.replace("  " + decl + "\n", "  " + repl + "\n")
    elif mode == "chip":
        gold, gate = rename_top(gold, "gold"), rename_top(gate, "gate")
    else:
        sys.exit(f"unknown mode {mode}")
    common = ff_names(gold) & ff_names(gate)
    gold, a = cut(gold, "gold", common)
    gate, b = cut(gate, "gate", common)
    assert a == b == common
    only_gold, only_gate = ff_names(gold), ff_names(gate)
    open(f"{out}/gold.v", "w").write(gold)
    open(f"{out}/gate.v", "w").write(gate)
    print(f"cut flip-flops: {len(common)} in both; left as flip-flops: "
          f"{len(only_gold)} gold-only, {len(only_gate)} gate-only")


if __name__ == "__main__":
    main()
