# Design for test (scan chain)

Scan-chain insertion and test-pattern generation (ATPG) for `rv32_soc` with
[Fault](https://github.com/AUCOHL/Fault) 0.10.0. The chip is hardened from the result:
`info.yaml` lists `src/project.v` and `src/rv32_soc_scan.v`, the scan-chained netlist
that `dft/run.sh` writes. **After any change to the RTL (`src/rv32_soc.v`, `rv_core.v`,
`spi_mem.v`, `uart.v`), rerun `./dft/run.sh` and commit the new `src/rv32_soc_scan.v`**,
otherwise CI builds the old logic. The RTL tests use `test/rv32_soc_scan_rtl.v`, an RTL
stand-in without the chain.

## Setup

```sh
.venv/bin/pip install fault-dft      # Fault, pyverilog, nl2bench
brew install icarus-verilog yosys     # already used by the tests and synth/run.sh
```

The SKY130 PDK comes from ciel, as for `synth/run.sh`.

## Run

```sh
./dft/run.sh            # synth -> cut -> atpg -> chain   (about 5 minutes)
ATPG=0 ./dft/run.sh     # without ATPG (about 30 s)
cd test && make GATES=dft   # 18 functional tests (test mode off) + scan shift test
                            # on src/rv32_soc_scan.v under the RTL top
ABC_SCRIPT=synth/abc_area0.abc ./dft/run.sh   # area mapping instead (as in run 3)
```

Outputs go to `dft/out/` (not in git): `netlist.v` (rv32_soc before scan),
`cut.v`, `tv.json` (test vectors), `chained.v` (with scan); and
`src/rv32_soc_scan.v` (in git): `chained.v` with the module renamed to `rv32_soc_scan`
and the boundary flip-flops changed from `dfrtp_1` to `dfrtp_2`.

## What it does

| Step | Tool | Result |
|---|---|---|
| Synthesis of `rv32_soc` | `synth/run.sh` (`TOP_MODULE=rv32_soc`, `ABC_SCRIPT=synth/abc_delay1.abc`) | 4,927 cells, 801 flip-flops (all `dfxtp_2`), 52,614 µm²; slowest logic path 10.5 ns in the slow corner |
| Cut | `fault cut` | each flip-flop becomes a pseudo input + pseudo output |
| ATPG | `fault atpg`, internal random generator | scan test vectors |
| Scan chain | `fault chain` | 801 scan muxes + 23 boundary-scan cells = 824-bit chain; 5,784 cells, 62,581 µm² (+19 %) |
| Check | `make GATES=dft` | 18/18 functional tests with test mode off; 824-bit shift test passes |

## Reports

`dft/run.sh` prints two comparison tables, one after synthesis (`rv32_soc`) and
one for the chained netlist (`rv32_soc_scan`), each against the previous run and
run 3's netlist (see `synth/README.md`). Logic delay, slow corner, no wires:
24.4 ns for run 3's `rv32_soc`, 10.0 ns now; 10.6 ns with the scan chain.

## Why the synthesis maps for delay

The scan netlist reaches LibreLane frozen: LibreLane can buffer and resize its
cells but not rebuild the logic. So the logic depth is decided here. With
LibreLane's default ABC script (`AREA 0`, `synth/abc_area0.abc`) the slowest
logic path is 26.7 ns in the slow corner, and hardening run 3 missed setup by
5.5 ns. `synth/abc_delay1.abc` is LibreLane's `DELAY 1` script with ABC buffering
and gate sizing: 10.5 ns for 16 % more area. The clock period makes no
difference with either script (neither reads Yosys's `-D` target), so
`CLOCK=20` alone does nothing.

## Pins (`src/project.v`)

| Pin | Normal | Test mode |
|---|---|---|
| `ui_in[7]` | GPIO in 7 | strap: latched into `test_mode` while `rst_n` is low |
| `ui_in[6]` | GPIO in 6 | `shift` (scan enable) |
| `ui_in[5]` | GPIO in 5 | `sin` (scan in) |
| `uo_out[7]` | GPIO out 7 | `sout` (scan out) |

`ui_in[7]` must be low while reset is held for normal operation. The scan clock
(`tck`) is the system clock. The 23 boundary cells have an asynchronous reset on
`rst_n`, so release reset after strapping, then shift.

## Files

- `sky130_fd_sc_hd.yml`: Fault cell config (flip-flop and mux pin names). Fault's
  `a` is the mux input chosen when `S` = 1, so `a: A1`, `b: A0`.
- `fault_dummy_bb.v`: empty blackbox model. `fault chain` without `-B` writes
  `read_verilog -lib` with no file and Yosys stops.
- `run.sh`: the whole flow. It also sets `PYTHONPATH`, because Fault's embedded
  Python cannot see the venv's packages, and avoids `atpg -m 0`, which runs no vectors.

## Limits

- The source of the chip is now a gate netlist, so LibreLane cannot re-optimise the
  logic inside it (it can still resize and buffer cells during placement).
- The test vectors are not yet applied through the pins; the scan test only checks shifting.
