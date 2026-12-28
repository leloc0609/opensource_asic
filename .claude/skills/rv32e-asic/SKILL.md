---
name: rv32e-asic
description: Workflows for the tt_um_leloc0609_rv32 RV32E chip (Tiny Tapeout ttsky27a, SKY130A, LibreLane 3.0.17). Use for any change to the RTL in src/, the scan netlist (dft/), synthesis (synth/), local hardening (flow/harden.sh, flow/check.sh), the cocotb tests and demo waveform (test/), or the design document (design_doc/rv32e_chip.tex), and before any commit or push.
---

# RV32E chip: project workflows

Experimental RV32E core taken from RTL to a clean GDS with open-source tools.
**There is no fabrication**: the goal is a GDS that passes DRC, LVS, timing, the
Tiny Tapeout precheck and the gate-level test. Default branch: `design-doc` (no
`main`). Top module `tt_um_leloc0609_rv32`, clock 30 MHz (`CLOCK_PERIOD` 33.3 ns
in `src/config.json`).

How to run each tool (Verilator, Icarus/cocotb, Yosys, Fault, LibreLane,
OpenSTA reports, Magic/KLayout precheck, KLayout viewer, Surfer, Tectonic,
ciel, Docker, gh): see [tools.md](tools.md).

## Ground rules

- **Plan first** for big setup or build work (new tools, hardening, flow changes):
  show the plan with an architecture drawing and wait for a go-ahead.
- **Commit and push only when the user asks.** Stage files by name; never
  `git add -A` (the working tree often holds local-only edits, such as Surfer
  markers in `test/demo.sucl` and extra logging in `test/demo.py`).
- **Every push starts the CI `gds` workflow** (a 3-hour run) unless the head commit
  message contains `[skip ci]`. Say so before pushing. Hardening is done locally; don't change the workflows unless asked.
- **After a design change**, keep the docs in sync (see "Design document").

## Source map

| Path | What |
|---|---|
| `src/project.v` | TT wrapper, pins, scan/test-mode muxing, and the reset register `rst_n_q`: kept here, outside Fault's netlist, so the reset stays out of the scan chain. Anything that must stay stable in test mode belongs here |
| `src/rv32_soc.v` | SoC: core + `spi_mem` + I/O block (GPIO, UART, timer) |
| `src/rv_core.v`, `spi_mem.v`, `uart.v` | Core, QSPI flash/PSRAM controller, UART |
| `src/rv32_soc_scan.v` | **Generated** scan netlist from Fault: the one that is hardened (listed in `info.yaml`) |
| `test/rv32_soc_scan_rtl.v` | RTL stand-in for the scan netlist, used by the RTL tests |
| `synth/run.sh` | Local Yosys synthesis with the CI's settings |
| `dft/run.sh` | Synthesis, Fault cut, ATPG, scan chain → `src/rv32_soc_scan.v` |
| `flow/harden.sh`, `check.sh`, `qor.py` | Local hardening, precheck + GL test, per-step QoR |
| `design_doc/rv32e_chip.tex` | Design document (LaTeX, built with tectonic) |

Memory map: `mem_addr[31]` = 1 selects I/O; otherwise `spi_mem` with
`sel = mem_addr[25:24]` (0 flash/CS0, 1 PSRAM A/CS1, 2 PSRAM B/CS2) and a 24-bit
address. The program lives in the external SPI flash; each fetch is a quad SPI `EBh`
frame (28 SCK, 58 clocks). After reset `spi_mem` first sets the flash QE bit
(`50h`, `31h 02h`, 52 clocks). `test/iss.py` must match these cycle counts exactly.

## Change the RTL

1. Edit `src/*.v`.
2. Lint (must be warning-free):
   ```sh
   cd src && verilator --lint-only -Wall -Wno-DECLFILENAME project.v rv32_soc.v \
     ../test/rv32_soc_scan_rtl.v rv_core.v spi_mem.v uart.v --top-module tt_um_leloc0609_rv32
   ```
3. RTL tests: `cd test && PATH=../.venv/bin:$PATH make -B` (all pass, about 11 s).
   One test: `COCOTB_TEST_FILTER=test_alu`.
4. **Regenerate the scan netlist**: `./dft/run.sh` (about 5 min; `ATPG=0` for
   about 30 s), then `cd test && PATH=../.venv/bin:$PATH make -B GATES=dft`
   (about 1 min). Commit the new `src/rv32_soc_scan.v`, or the chip is built from
   the old logic.
5. Synthesis check: `./synth/run.sh` (cells, area, slow-corner logic depth). See
   `synth/README.md`.

## Before a push that starts a GDS run

Run lint, synthesis and the tests on the **exact commit** being pushed and report
the results to the user before pushing.

## Harden locally

```sh
flow/harden.sh NAME                        # full run, same as CI; about 1 h
flow/harden.sh NAME --to OpenROAD.CTS      # stop after a step
flow/harden.sh NAME --from OpenROAD.GlobalRouting
flow/check.sh NAME [precheck|gl]           # rerun the follow-up checks
```

It runs LibreLane in Docker, copies `runs/wokwi` to `runs/NAME`, writes
`runs/NAME/qor.md` (compared with `runs/local-1`, run 4), then runs the TT precheck and
the gate-level test (`runs/NAME/checks.txt`). Check before starting:

- Docker Desktop is running with **VirtioFS** and 12 GB of memory. Docker's log
  says "grpcfuse" even under VirtioFS: check `/proc/mounts` in the VM, not the log.
- `tt/` is at the tools commit pinned in `.github/workflows/gds.yaml` (the
  script checks this).

Progress: the latest folder in `runs/wokwi/` and `python3 flow/qor.py runs/wokwi`.
Detailed routing is most of the run time. Report results as: setup slack (slow
and typical corners), hold slack, DRC/LVS/antenna counts, precheck, GL test
count, cells, utilisation, wire length, and slew/cap/fanout warnings.

Run only one detailed routing at a time: it uses every core.

The plain flow no longer routes the quad SPI design (run 6 stopped near 7,200
violations). Both working flows stop LibreLane after step 34, rewrite the placed design
in the LibreLane image, and resume from the clock tree with `--from OpenROAD.CTS
--with-initial-state <step 34>/state_out.json` (then check that `35-*/state_in.json`
names the right step 34):

| Flow | Custom step | Best run |
|---|---|---|
| A: Fault chain (`src/`, CI) | `flow/restructure/` | run 8: 6,418 cells, 64 %, setup ss +3.27 ns |
| B: OpenROAD scan (trial) | `flow/scan/scan.tcl` STAGE 1 and 2, `upsize.tcl`, `write_netlists.tcl` | run 9e: 5,813 cells, 58 %, setup ss +4.38 ns |

Both: hold +0.06 ns, DRC/LVS/antenna 0, precheck pass, GL 19/19. Between steps, prove
the netlists equivalent with `flow/lec.sh scan|synth|place|pair|route`. Design document:
"Run 9" and "Checks between steps".

Older reference, run `local-1` (run 4, single-bit SPI): setup ss +13.44 ns, 7,327 cells, 70 %.

## Demo and waveforms

- `cd test && PATH=../.venv/bin:$PATH make demo-wave` runs `demo.py` and opens
  `tb.fst` in the Surfer app with `demo.sucl` (signals, dividers, markers).
- Surfer commands that work in `.sucl`: `variable_add tb.x.y`,
  `divider_add One_word`, `zoom_fit`, `marker_set NAME TIME_PS`. There is no
  `zoom_to`; to zoom, save a state file and edit its viewport fractions.
  FST time unit is ps.
- Hierarchy: `tb.user_project.soc.soc.cpu`, `tb.user_project.soc.soc.spi`.
- Exact edge times: rebuild with a VCD dump and read the VCD with Python.

## Design document

- On every design change: update `design_doc/rv32e_chip.tex`, bump
  `\date{Revision X.YY --- <date>}`, and run `make` in `design_doc/`. No revision
  table. Render the changed pages to PNG and look at them before reporting done.
- Also update the Notion plan
  (https://app.notion.com/p/43ac80b3bb4081cc84f2f15c5c1af762) for design or
  results changes. Explanatory sections don't need it.
- Commit the `.tex` and the rebuilt `.pdf` together.
