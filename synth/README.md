# Local SKY130 synthesis

`run.sh` synthesizes the design for the SKY130 `sky130_fd_sc_hd` cells on your own
machine in a few seconds, with the same settings the Tiny Tapeout GDS workflow
(LibreLane 3.0.17) uses: same PDK version, excluded cells, ABC script
(`abc_area0.abc`, copied from the CI run), timing target, driving cell and load.
Use it to check area and cell mix before pushing a change that starts a
hardening run.

## One-time setup

```bash
python3.12 -m venv .venv                      # if not done yet
.venv/bin/pip install ciel
.venv/bin/ciel enable --pdk-family sky130 -l sky130_fd_sc_hd \
    8afc8346a57fe1ab7934ba5a6056ea8b43078e71  # ~760 MB into ~/.ciel
brew install yosys                            # if not installed
```

## Run

```bash
./synth/run.sh               # clock from src/config.json, sources from info.yaml
CLOCK=20 ./synth/run.sh      # another clock period (ns): note below
ABC_SCRIPT=synth/abc_delay1.abc ./synth/run.sh   # delay-oriented mapping (used by dft/run.sh)
```

The clock period does not change the netlist: Yosys passes it to ABC only where
the ABC script asks for it (`{D}`), and neither `abc_area0.abc` (LibreLane's
default `AREA 0`) nor `abc_delay1.abc` (LibreLane's `DELAY 1` with ABC buffering
and sizing) does. The strategy is what changes the logic: on `rv32_soc` the
slowest logic path in the slow corner is 26.7 ns with `AREA 0` and 10.5 ns with
`DELAY 1`, for 16 % more area.

Every run ends with a report that compares the netlist with the previous run
and with the netlist of hardening run 3 (`synth/history/reference.json`): cells,
flip-flops, area, buffers, logic delay and check problems. Each run is appended to
`synth/history/<top>.jsonl` (not committed). The logic delay is the slowest path
between flip-flops in the slow corner (ss, 100 °C, 1.60 V) as ABC's timer sees
it, without wires; nets with more than 50 loads (the scan shift and test nets,
which LibreLane buffers) count as ideal. `synth/report.py` does this, and
`dft/run.sh` also runs it on the chained netlist.

Output in `synth/out/` (not committed): `netlist.v`, `stat.rpt` (cells and area),
`chk.rpt`, `yosys.log`, and the generated `synth.ys`.

Simulate the netlist with the normal tests (about 1 minute):

```bash
cd test && PATH=../.venv/bin:$PATH make -B GATES=synth
```

## How close is it to CI?

First CI run (20 ns), compared with `CLOCK=20 ./synth/run.sh`:

| | CI (Yosys 0.62) | Local (Yosys 0.72) |
|---|---|---|
| Cells | 3,752 | 3,675 |
| Flip-flops | 801 | 801 |
| Cell area | 45,887 µm² | 45,278 µm² |

The small difference comes from the Yosys version and from running the FSM pass
before flattening (Yosys 0.72 crashes in `fsm_extract` on the flattened design).
This is synthesis only: placement, routing, timing (STA), DRC and LVS still need
the full LibreLane run.
