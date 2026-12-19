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
- After hardening: copy the netlist to `gate_level_netlist.v` and run
  `make -B GATES=yes` (this is what the CI `gl_test` job does).

Waveforms go to `tb.fst` (open with GTKWave or Surfer).
