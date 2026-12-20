# How to run every tool

All commands start from the repository root unless a `cd` is shown. Three Python
environments are used:

| Env | Python | Holds | Used by |
|---|---|---|---|
| `.venv` | 3.12 | cocotb, `fault-dft` (fault, nl2bench, pyverilog), ciel | tests, DFT, PDK |
| `.venv-harden` | 3.12 | `librelane==3.0.17`, `tt/requirements.txt` | `flow/harden.sh` |
| `.venv-precheck` | 3.12 | `tt/precheck/requirements.txt` (gdstk, klayout module) | `flow/check.sh precheck` |

Native tools from Homebrew: `verilator`, `icarus-verilog` (iverilog 13.0),
`yosys`, `tectonic`, `surfer`, `gh`. Apps: Docker Desktop, KLayout
(`/Applications/klayout.app`). `magic`, `openroad` and the Linux `klayout` exist
only inside the LibreLane Docker image `ghcr.io/librelane/librelane:3.0.17`.

## PDK (ciel)

| PDK | Version | Use |
|---|---|---|
| sky130A | `8afc8346a57fe1ab7934ba5a6056ea8b43078e71` (enabled, `~/.ciel/sky130A`) | synthesis, hardening, GL test |
| sky130A | `0536d02d875c8f67dd7cca3902ac457e62f20005` (fetched, not enabled) | TT precheck |

```sh
.venv/bin/ciel enable --pdk-family sky130 -l sky130_fd_sc_hd 8afc8346a57fe1ab7934ba5a6056ea8b43078e71
.venv/bin/ciel fetch  --pdk-family sky130 -l sky130_fd_sc_hd 0536d02d875c8f67dd7cca3902ac457e62f20005
.venv/bin/ciel ls --pdk-family sky130      # which versions are present / enabled
```

Never `enable` the precheck version: it would switch the hardening PDK.

## Verilator: lint

```sh
cd src && verilator --lint-only -Wall -Wno-DECLFILENAME project.v rv32_soc.v \
  ../test/rv32_soc_scan_rtl.v rv_core.v spi_mem.v uart.v --top-module tt_um_leloc0609_rv32
```

Pass = no output besides the report. For the generated scan netlist, the 4 missing
power pins per cell (PINMISSING) are expected; LibreLane adds power at the PDN step.

## Icarus Verilog + cocotb: simulation

```sh
cd test
PATH=../.venv/bin:$PATH make -B                               # RTL, 18 tests, ~11 s
PATH=../.venv/bin:$PATH make -B COCOTB_TEST_FILTER=test_alu   # one test
PATH=../.venv/bin:$PATH make -B GATES=synth   # synth/out/netlist.v + cell models, ~1 min
PATH=../.venv/bin:$PATH make -B GATES=dft     # src/rv32_soc_scan.v + test_scan_shift, ~9 min
PATH=../.venv/bin:$PATH make -B COCOTB_TEST_MODULES=demo      # the demo program
PATH=../.venv/bin:$PATH make demo-wave        # demo + open Surfer
```

- Results: `test/results.xml`; waveform: `test/tb.fst`.
- `GATES=yes` (gate-level on the hardened powered netlist) needs
  `test/gate_level_netlist.v` and `PDK_ROOT` set; use `flow/check.sh NAME gl`
  instead of running it by hand.
- Tests compare against `test/iss.py` (cycle-accurate reference model);
  programs are assembled with `test/rvasm.py` (no GCC needed).

## Yosys: synthesis

```sh
./synth/run.sh                                  # CI settings: abc_area0, clock from config.json
ABC_SCRIPT=synth/abc_delay1.abc ./synth/run.sh  # delay-oriented mapping (what DFT uses)
TOP_MODULE=rv32_soc ./synth/run.sh              # synthesize the SoC without the wrapper
# run.sh ends with synth/report.py: summary vs the last run and run 3 (synth/history/)
```

Output in `synth/out/`: `netlist.v`, cell/area stats, slow-corner logic depth.
`CLOCK=` does not change the netlist (see `synth/README.md`).

## Fault: scan chain and ATPG

```sh
./dft/run.sh                 # synth -> fault cut -> fault atpg -> fault chain, ~5 min
ATPG=0 ./dft/run.sh          # skip ATPG, ~30 s
```

Writes `dft/out/` (netlist, cut, test vectors, chained) and
`src/rv32_soc_scan.v`, which must be committed. The Fault binary is
`.venv/bin/fault`. Check with `make -B GATES=dft` in `test/`.

## LibreLane (Docker): hardening

```sh
flow/harden.sh NAME                              # full flow, ~1 h, same as CI
flow/harden.sh NAME --to OpenROAD.CTS            # stop after a step
flow/harden.sh NAME --from OpenROAD.GlobalRouting  # resume runs/wokwi
flow/harden.sh NAME -c KEY=VALUE                 # one-off config override
NO_CHECKS=1 flow/harden.sh NAME                  # skip precheck + GL test
.venv-harden/bin/python -m librelane --flow classic --help-steps   # step ids
```

- Needs Docker Desktop running, VirtioFS file sharing, 12 GB memory; `tt/` at
  the tools commit pinned in `.github/workflows/gds.yaml`.
- Log in the terminal; run folder `runs/wokwi/NN-step/`, copied to `runs/NAME/`.
- `flow/shim/yowasp-yosys` replaces YoWASP with the native Yosys (YoWASP hangs
  on macOS).

## QoR report

```sh
python3 flow/qor.py runs/NAME --compare runs/ci-run3 --md runs/NAME/qor.md
python3 flow/qor.py runs/wokwi            # progress of a run still going
python3 flow/qor.py runs/NAME --all       # every step, not only those that changed
```

## Timing (OpenSTA reports)

Sign-off STA is step 55, `runs/NAME/55-openroad-stapostpnr/<corner>/`:
`max.rpt` (setup paths), `min.rpt` (hold), `violator_list.rpt`, `checks.rpt`
(slew/cap/fanout), `skew.*.rpt`, `power.rpt`. The worst corner for setup is
`max_ss_100C_1v60`. Summary of all corners: `runs/NAME/final/metrics.csv`.

## Magic + KLayout (Docker): TT precheck

```sh
flow/check.sh NAME              # precheck + GL test
flow/check.sh NAME precheck     # only the precheck
flow/check.sh NAME gl           # only the gate-level test
```

`magic` and `klayout` resolve to `flow/shim-docker/run`, which runs them in the
LibreLane image with `$HOME` and the macOS temp folders mounted. Results:
`runs/NAME/precheck/results.md`, `runs/NAME/gl_test.log`, summary
`runs/NAME/checks.txt`.

## KLayout (macOS app): view the GDS

```sh
/Applications/klayout.app/Contents/MacOS/klayout \
  -l ~/.ciel/sky130A/libs.tech/klayout/tech/sky130A.lyp \
  runs/NAME/final/gds/tt_um_leloc0609_rv32.gds &
```

`-l` loads the SKY130 layer colours and names.

## Surfer: waveforms

```sh
cd test && surfer tb.fst -c demo.sucl &        # with a command file
surfer -s view.surf.ron tb.fst &               # with a saved state (zoom, markers)
```

Command-file commands that work: `variable_add tb.user_project.soc.soc.cpu.pc`,
`divider_add One_word`, `zoom_fit`, `marker_set NAME TIME_PS`, `cursor_set TIME_PS`,
`save_state_as PATH`. There is no `zoom_to`; edit the viewport fractions
(`curr_left`/`curr_right`) in a saved `.surf.ron` instead. Time unit is ps.

## Tectonic: design document

```sh
cd design_doc && make           # tectonic --keep-logs rv32e_chip.tex
qlmanage -t -s 1600 -o /tmp/out design_doc/rv32e_chip.pdf   # page-1 thumbnail only
```

To check a figure, compile it alone with tectonic and render the PDF to PNG, then
look at the image before reporting done.

## Docker checks

```sh
docker info >/dev/null && echo running
docker run --rm --privileged --pid=host alpine nsenter -t 1 -m -- grep -E 'virtiofs|grpcfuse' /proc/mounts
```

The second shows the real file-sharing mode (Docker's own log says "grpcfuse"
even under VirtioFS).

## GitHub (gh)

```sh
gh run list --workflow gds.yaml -L 5
gh run view RUN_ID
gh run cancel RUN_ID
gh run download RUN_ID -n <gds artifact> -D runs/ci-runN
```

A push starts `gds`, `test`, `docs` and `fpga` workflows.
