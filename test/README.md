# Testbench for tt_um_leloc0609_rv32

Each test is a small RISC-V program. It runs on the chip RTL (Icarus Verilog,
with SPI flash/PSRAM models on the pins) and on a Python reference model, and
the two must agree on registers, memory, the exact cycle of every SPI
transfer, GPIO outputs and UART bytes. See section 9 of
`design_doc/rv32e_chip.pdf` for the full plan and results.

| File        | Contents                                                     |
|-------------|--------------------------------------------------------------|
| `tb.v`      | Top level: the chip and three SPI memory models              |
| `test.py`   | cocotb tests (directed and random)                           |
| `rvasm.py`  | Small RV32I assembler (no GCC toolchain needed)              |
| `iss.py`    | Reference instruction-set simulator with the cycle model     |

## How to run

From the repository root, once:

```sh
python3.12 -m venv .venv && .venv/bin/pip install -r test/requirements.txt
```

Then:

```sh
cd test
PATH=../.venv/bin:$PATH make -B                              # all tests, ~11 s
PATH=../.venv/bin:$PATH make -B COCOTB_TEST_FILTER=test_alu  # one test
```

Gate-level simulation:

- After local synthesis (`../synth/run.sh`, see `synth/README.md`):
  `make -B GATES=synth` runs the tests on `synth/out/netlist.v` with the SKY130
  cell models (about 1 minute).
- Scan netlist (see `dft/README.md`): `make -B GATES=dft` runs the 18 tests on
  `src/rv32_soc_scan.v` under the RTL top with test mode off, plus `test_scan_shift`
  (about 9 minutes). `test_scan_shift` runs in every netlist mode (`dft`, `synth`,
  `yes`) and is skipped on RTL, which uses the stand-in `rv32_soc_scan_rtl.v`.
- After hardening: copy the netlist to `gate_level_netlist.v` and run
  `make -B GATES=yes` (this is what the CI `gl_test` job does).

Waveforms go to `tb.fst` (open with GTKWave or Surfer).

Demo: `make demo-wave` runs a small example program (`demo.py`: sum 1..5,
store and reload it through PSRAM, GPIO = 15, UART "OK") and opens the
waveform in Surfer (`brew install surfer`) with the CPU, SPI and pin signals
already added (`demo.sucl`).
