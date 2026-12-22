"""Remove Fault's test clock multiplexer from the chained netlist (stdin -> stdout).

Fault drives every internal flip-flop from a mux2 that picks clk (test = 0) or
tck (test = 1). This chip ties tck to clk in src/project.v, so both inputs are
the same signal. The mux does nothing logically, but the clock-tree tool
treats its output as a second clock net: the 808 internal flip-flops and the
flip-flops on clk itself (project.v, boundary cells) end up on two trees with
0.74 ns of skew, which caused 378 hold-violating endpoints in an OpenROAD trial
(46 without the mux). Here the mux is deleted and its flip-flops get clk.
"""
import re
import sys

text = sys.stdin.read()
mux = re.search(
    r"  sky130_fd_sc_hd__mux2_\d+ \S+ \(\s*\.A0\(clk\),\s*\.A1\(tck\),\s*\.S\(test\),"
    r"\s*\.X\((\\__uuf__\.__clk_source__ )\)\s*\);\n",
    text,
)
if not mux:
    sys.exit("drop_clock_mux.py: Fault's clock mux (clk/tck -> __clk_source__) not found")
net = mux.group(1)
text = text.replace(mux.group(0), "")
text = text.replace(f".CLK({net})", ".CLK(clk)")
if text.count(net) != 1:  # only the wire declaration may remain
    sys.exit(f"drop_clock_mux.py: {net!r} still used after the rewrite")
text = text.replace(f"  wire {net};\n", "")
sys.stdout.write(text)
