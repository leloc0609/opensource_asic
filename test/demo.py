# SPDX-FileCopyrightText: © 2026 Le Loc
# SPDX-License-Identifier: Apache-2.0
"""
A small demo program to look at in a waveform viewer.

    cd test
    PATH=../.venv/bin:$PATH make -B COCOTB_TEST_MODULES=demo
    gtkwave tb.fst demo.gtkw

It adds 5 + 4 + 3 + 2 + 1 in a loop, stores the sum (15) in PSRAM A, reads it
back, shows it on the GPIO pins and sends "OK" on the UART. The run is checked
against the reference ISS like every other test.
"""

import cocotb

from test import IO, MEM_A, run_program

PROGRAM = f"""
        li   x14, {IO:#x}        # I/O base
        li   x1, 0               # sum = 0
        li   x2, 5               # i = 5
loop:   add  x1, x1, x2          # sum += i
        addi x2, x2, -1          # i -= 1
        bnez x2, loop            # until i == 0

        li   x3, {MEM_A:#x}      # PSRAM A
        sw   x1, 0(x3)           # store the sum (SPI write, CS1)
        lw   x4, 0(x3)           # read it back  (SPI read, CS1)
        sw   x4, 0(x14)          # GPIO_OUT = 15 -> uo_out

        li   x5, 16
        sw   x5, 0x10(x14)       # UART_DIV = 16 clocks per bit (fast, for the demo)
        li   x6, 0x4F            # 'O'
        sw   x6, 8(x14)          # UART_DATA: send (the core waits while TX is busy)
        li   x6, 0x4B            # 'K'
        sw   x6, 8(x14)
        ecall                    # halt
"""


@cocotb.test()
async def demo(dut):
    """Sum 1..5, store and reload through PSRAM, GPIO = 15, UART "OK"."""
    h, ref = await run_program(dut, PROGRAM, uart_div=16, name="demo")
    assert int(dut.uo_out.value) & 0xEF == 15
    assert bytes(h.uart) == b"OK"
    dut._log.info(f"GPIO = {int(dut.uo_out.value) & 0xEF}, UART = {bytes(h.uart)!r}")
