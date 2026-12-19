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
CLOCK=20 ./synth/run.sh      # try another clock period (ns)
```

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
