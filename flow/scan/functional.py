"""Scan netlist -> functional view for LEC and the scan-test check (stdin -> stdout).

Every scan flip-flop sdfxtp_N (D, SCD, SCE, CLK, Q) becomes dfxtp_N (D, CLK, Q):
the netlist as it behaves with scan enable = 0. The scan-enable AND gate is
left without loads. Optional args: INST PIN NET, to move one pin of one
instance (used on the gold to put the scan-out multiplexer input where the
scan step put it).
"""
import re, sys
s = sys.stdin.read()
def ff(m):
    body = re.sub(r'\s*\.(SCD|SCE)\([^)]*\),?', '', m.group(3))
    body = re.sub(r',\s*\)$', ')', body.strip())
    return f"sky130_fd_sc_hd__dfxtp_{m.group(1)} {m.group(2)} {body}"
s, n = re.subn(r'sky130_fd_sc_hd__sdfxtp_(\d+)\s+(\S+)\s+(\(.*?\);)', ff, s, flags=re.S)
if len(sys.argv) == 4:
    inst, pin, net = sys.argv[1:]
    pat = re.compile(r'(\S+\s+' + re.escape(inst) + r'\s*\(.*?\.' + pin + r'\()([^)]*)(\))', re.S)
    s, k = pat.subn(lambda m: m.group(1) + net + m.group(3), s, count=1)
    assert k == 1, f"{inst}/{pin} not found"
sys.stderr.write(f"{n} scan flip-flops -> dfxtp\n")
sys.stdout.write(s)
