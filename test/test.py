# SPDX-FileCopyrightText: © 2026 Le Loc
# SPDX-License-Identifier: Apache-2.0
"""
cocotb tests for tt_um_leloc0609_rv32 (RV32E core + SPI memory + peripherals).

Each test assembles a program (rvasm.py), puts it in the flash model, runs it
on the chip until the core halts (ECALL), and runs the same program on the
reference ISS (iss.py). Then it compares, through the pins and the memory
models only (so the tests also run on the gate-level netlist):

  * registers x1-x14, dumped by the program into PSRAM B (see dump())
  * every PSRAM byte the ISS wrote
  * the clock cycle at which every SPI transaction starts and which chip
    select it uses (this checks the cycle counts of the design doc's
    performance table, including the two boot commands)
  * GPIO outputs, UART bytes sent, and memory-model protocol errors.
"""

import os
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, FallingEdge, Timer
from cocotb.utils import get_sim_time

from iss import ISS
from rvasm import assemble

CLK_PS = 33334             # ~30 MHz (even number of ps)
SIG = 0x0200F000           # register dumps go to PSRAM B at this address
MEM_A = 0x01000000
MEM_B = 0x02000000
IO = 0x80000000
MODEL_BYTES = 1 << 16      # size of each memory model in tb.v


# ---------------------------------------------------------------------------
# program helpers
# ---------------------------------------------------------------------------
def dump(slot):
    """Store x1..x14 to SIG + 64*slot. Uses (and destroys) x15."""
    lines = [f"li x15, {SIG + 64 * slot:#x}"]
    lines += [f"sw x{r}, {4 * r}(x15)" for r in range(1, 15)]
    return "\n".join(lines) + "\n"


def prog(body, slot=0):
    """A test program: body, then a register dump, then ECALL."""
    return body + "\n" + dump(slot) + "ecall\n"


# ---------------------------------------------------------------------------
# chip harness
# ---------------------------------------------------------------------------
class Harness:
    def __init__(self, dut):
        self.dut = dut
        self.spi = []      # (time ps, cs index) for every chip-select fall
        self.uart = []     # bytes received from uo_out[4]
        self.uart_div = 260

    async def start(self, ui_in=0x08):
        dut = self.dut
        cocotb.start_soon(Clock(dut.clk, CLK_PS, unit="ps").start())
        dut.ena.value = 1
        self.ui_in = ui_in
        # bit 3 = UART RX, idle high. Bit 7 is the DFT test-mode strap, latched
        # while rst_n is low, so hold it low until run() releases reset.
        dut.ui_in.value = ui_in & 0x7F
        dut.rst_n.value = 0
        dut.clear_models.value = 1     # fresh memories for every test
        await ClockCycles(dut.clk, 2)
        dut.clear_models.value = 0
        await ClockCycles(dut.clk, 3)

    def load(self, mem, image, base=0):
        for addr, byte in image.items():
            mem[(addr - base) % MODEL_BYTES].value = byte

    async def _watch_cs(self, sig, idx):
        while True:
            await FallingEdge(sig)
            self.spi.append((get_sim_time(unit="ps"), idx))

    async def _uart_rx(self):
        """Receive 8N1 bytes from the chip's TX pin."""
        dut = self.dut
        while True:
            await FallingEdge(dut.uart_tx)
            bit = self.uart_div * CLK_PS
            await Timer(bit // 2, unit="ps")
            assert int(dut.uart_tx.value) == 0, "UART: bad start bit"
            v = 0
            for k in range(8):
                await Timer(bit, unit="ps")
                v |= int(dut.uart_tx.value) << k
            await Timer(bit, unit="ps")
            assert int(dut.uart_tx.value) == 1, "UART: bad stop bit"
            self.uart.append(v)

    async def run(self, idle_cycles=2000, max_cycles=3_000_000):
        """Release reset and wait until the bus stays idle (core halted)."""
        dut = self.dut
        for sig, idx in ((dut.cs0_n, 0), (dut.cs1_n, 1), (dut.cs2_n, 2)):
            cocotb.start_soon(self._watch_cs(sig, idx))
        cocotb.start_soon(self._uart_rx())
        await FallingEdge(dut.clk)
        dut.rst_n.value = 1
        dut.ui_in.value = self.ui_in
        waited = 0
        while True:
            n = len(self.spi)
            await Timer(idle_cycles * CLK_PS, unit="ps")
            waited += idle_cycles
            if len(self.spi) == n and n > 0:
                return
            assert waited < max_cycles, "program did not halt"

    def spi_cycles(self):
        """SPI starts as (cycle, cs), with the first fetch at cycle 1."""
        t0 = self.spi[0][0]
        return [(round((t - t0) / CLK_PS) + 1, cs) for t, cs in self.spi]

    def read(self, mem, addr, n=1):
        return [int(mem[(addr + k) % MODEL_BYTES].value) for k in range(n)]


async def run_program(dut, src, *, psram_a=None, psram_b=None, ui_in=0x08,
                      uart_div=260, check_timing=True, idle_cycles=2000, name=""):
    """Run `src` on the chip and on the ISS and compare everything."""
    # registers are undefined after reset (RISC-V spec): start from zero
    src = "".join(f"mv x{r}, x0\n" for r in range(1, 16)) + src
    image, labels = assemble(src)
    psram_a = psram_a or {}
    psram_b = psram_b or {}

    ref = ISS(flash=image, psram_a=psram_a, psram_b=psram_b, gpio_in=ui_in)
    ref.run()

    h = Harness(dut)
    h.uart_div = uart_div
    await h.start(ui_in)
    h.load(dut.flash.mem, image)
    h.load(dut.psram_a.mem, psram_a)
    h.load(dut.psram_b.mem, psram_b)
    await h.run(idle_cycles=idle_cycles)

    # 1. memory contents (includes the register dumps)
    errors = []
    for sel, mem in ((1, dut.psram_a.mem), (2, dut.psram_b.mem)):
        for addr, want in sorted(ref.mem[sel].items()):
            got = int(mem[addr % MODEL_BYTES].value)
            if got != want:
                errors.append(f"PSRAM {'AB'[sel - 1]}[{addr:#08x}] = {got:#04x}, ISS {want:#04x}")
    # 2. bus timing and chip selects
    if check_timing:
        want = [(c, cs) for c, cs, *_ in ref.spi_log]
        got = h.spi_cycles()
        if got != want:
            for k, (g, w) in enumerate(zip(got, want)):
                if g != w:
                    pc = _pc_of_transfer(ref, k)
                    errors.append(f"SPI transfer {k}: chip {g}, ISS {w} (instr at pc {pc:#x})")
                    break
            if len(got) != len(want):
                errors.append(f"{len(got)} SPI transfers, ISS {len(want)}")
    # 3. pins
    gpio = int(dut.uo_out.value) & 0xEF
    if gpio != ref.gpio_out & 0xEF:
        errors.append(f"GPIO_OUT pins {gpio:#04x}, ISS {ref.gpio_out & 0xEF:#04x}")
    if h.uart != ref.uart_tx:
        errors.append(f"UART sent {h.uart}, ISS {ref.uart_tx}")
    # 4. protocol errors seen by the memory models
    for m in ("flash", "psram_a", "psram_b"):
        e = int(getattr(dut, m).errors.value)
        if e:
            errors.append(f"{m}: {e} SPI protocol errors")
    if int(dut.flash.qe.value) != 1:
        errors.append("flash QE bit not set by the boot sequence")

    dut._log.info(f"{name}: {ref.instret} instructions, {ref.cycle} cycles, "
                  f"{len(h.spi)} SPI transfers, {len(errors)} mismatches")
    for e in errors[:20]:
        dut._log.error(e)
    assert not errors, f"{len(errors)} mismatches against the ISS"
    return h, ref


def _pc_of_transfer(ref, k):
    """pc of the instruction during which SPI transfer k started."""
    starts = [c for c, *_ in ref.spi_log]
    t = starts[k] - 1
    cyc = 0
    for pc, _, n in ref.trace:
        if cyc <= t < cyc + n:
            return pc
        cyc += n
    return -1


def rand_bytes(rng, base, n):
    return {(base + k) & 0xFFFFFF: rng.randrange(256) for k in range(n)}


# ---------------------------------------------------------------------------
# directed tests
# ---------------------------------------------------------------------------
@cocotb.test()
async def test_reset_releases_bus(dut):
    """uio pins are inputs during reset; boot sets QE; SD0-SD3 turn around; reset restarts at 0."""
    src = f"""
        li x1, {IO:#x}
        li x2, 0x5A
        sw x2, 0(x1)          # GPIO_OUT = 0x5A
    loop: j loop
    """
    image, _ = assemble(src)
    h = Harness(dut)
    await h.start()
    h.load(dut.flash.mem, image)
    await ClockCycles(dut.clk, 3)
    assert int(dut.uio_oe.value) == 0x00, "uio must be inputs during reset"
    dut.rst_n.value = 1
    # boot command to the flash (single-bit): the chip drives SD0-SD3,
    # SD2/SD3 (WP#/HOLD# until QE is set) high
    await FallingEdge(dut.cs0_n)
    await ClockCycles(dut.clk, 1)
    assert int(dut.uio_oe.value) == 0xFF, f"uio_oe = {int(dut.uio_oe.value):#04x}, want 0xFF"
    assert (int(dut.uio_out.value) >> 4) & 3 == 3, "SD2/SD3 (WP#/HOLD#) must be driven high"
    # first quad read: after the mode byte the chip releases SD0-SD3
    for _ in range(300):
        await ClockCycles(dut.clk, 1)
        if int(dut.flash.cmd.value) == 0xEB and int(dut.uio_oe.value) != 0xFF:
            break
    assert int(dut.uio_oe.value) == 0xC9, f"uio_oe = {int(dut.uio_oe.value):#04x}, want 0xC9"
    assert int(dut.flash.qe.value) == 1, "boot must set the flash's QE bit"
    await ClockCycles(dut.clk, 2000)
    assert int(dut.uo_out.value) & 0xEF == 0x4A, "program should have set GPIO_OUT"
    # reset in the middle of a transfer
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 3)
    assert int(dut.uio_oe.value) == 0x00
    assert int(dut.uo_out.value) & 0xEF == 0x00, "GPIO_OUT must reset to 0"
    dut.rst_n.value = 1
    await ClockCycles(dut.clk, 2000)
    assert int(dut.uo_out.value) & 0xEF == 0x4A, "program should run again after reset"


@cocotb.test()
async def test_alu(dut):
    """Register-register and register-immediate ALU instructions."""
    vals = [0, 1, 0x7FFFFFFF, 0x80000000, 0xFFFFFFFF, 0x12345678, 0x0F0F0F0F, 0xFFFFF800]
    body = ""
    slot = 0
    for a in vals:
        for b in vals[::3] + [0x55AA33CC]:
            body += f"li x1, {a:#x}\nli x2, {b:#x}\n"
            body += ("add x3, x1, x2\nsub x4, x1, x2\nxor x5, x1, x2\nor x6, x1, x2\n"
                     "and x7, x1, x2\nslt x8, x1, x2\nsltu x9, x1, x2\n"
                     "addi x10, x1, -1\nslti x11, x1, -1\nsltiu x12, x1, -1\n"
                     "xori x13, x1, -2048\nori x14, x1, 0x7FF\nandi x3, x3, 0x0F0\n")
        body += dump(slot)
        slot += 1
    await run_program(dut, prog(body, slot), name="alu")


@cocotb.test()
async def test_lui_auipc(dut):
    body = """
        lui x1, 0xFFFFF
        lui x2, 0x80000
        lui x3, 0
        auipc x4, 0
        auipc x5, 1
        auipc x6, 0xFFFFF
        auipc x7, 0x80000
        li x8, -1
        li x9, 0x7FFFFFFF
    """
    await run_program(dut, prog(body), name="lui_auipc")


@cocotb.test()
async def test_jumps(dut):
    body = """
        jal x1, fwd             # forward JAL, link in x1
        li x2, 0xBAD
    fwd:
        auipc x3, 0
        jalr x4, 13(x3)         # target pc+12, bit 0 cleared
        li x5, 0xBAD
        li x6, 0x600D
        la x7, sub1
        jalr x8, 0(x7)          # call
        li x9, 10
        li x10, 0
    back:                       # backward JAL loop, 10 times
        addi x10, x10, 3
        addi x9, x9, -1
        beqz x9, done
        jal x0, back
    sub1:
        li x11, 0x5B
        jalr x0, 0(x8)          # return
    done:
        la x12, self
    self:
        jalr x12, 8(x12)        # rd == rs1: link and target use the old value
        li x13, 0xBAD
        li x14, 0x600D
    """
    await run_program(dut, prog(body), name="jumps")


@cocotb.test()
async def test_branches(dut):
    """Every branch type, taken and not taken, signed and unsigned edges."""
    pairs = [(5, 5), (1, 2), (2, 1), (0xFFFFFFFF, 1), (1, 0xFFFFFFFF),
             (0x80000000, 0x7FFFFFFF), (0, 0x80000000)]
    body = "li x4, 0\nli x5, 0\n"
    k = 0
    slot = 0
    for op in ("beq", "bne", "blt", "bge", "bltu", "bgeu"):
        for a, b in pairs:
            body += (f"li x1, {a:#x}\nli x2, {b:#x}\nli x3, 1\n"
                     f"{op} x1, x2, L{k}\nli x3, 0\nL{k}:\n"
                     "slli x4, x4, 1\nor x4, x4, x3\n")
            k += 1
        body += f"mv x{6 + slot}, x4\nli x4, 0\n"
        slot += 1
    body += """
        li x12, 0
        li x13, 5
    loop: addi x12, x12, 7      # backward conditional branch
        addi x13, x13, -1
        bnez x13, loop
    """
    await run_program(dut, prog(body), name="branches")


@cocotb.test()
async def test_shifts(dut):
    body = ""
    slot = 0
    for v in (0x80000001, 0x12345678, 0xFFFFFFFF, 1):
        body += f"li x1, {v:#x}\n"
        body += ("slli x2, x1, 0\nslli x3, x1, 1\nslli x4, x1, 31\nsrli x5, x1, 1\n"
                 "srli x6, x1, 31\nsrai x7, x1, 1\nsrai x8, x1, 31\nsrai x9, x1, 0\n"
                 "li x10, 33\nsll x11, x1, x10\nsrl x12, x1, x10\nsra x13, x1, x10\n"
                 "li x10, 16\nsra x14, x1, x10\n")
        body += dump(slot)
        slot += 1
    await run_program(dut, prog(body, slot), name="shifts")


@cocotb.test()
async def test_loads_stores(dut):
    """All sizes, sign/zero extension, misaligned, both PSRAMs, flash, aliases."""
    rng = random.Random(1)
    pa = rand_bytes(rng, 0x100, 64)
    pb = rand_bytes(rng, 0x100, 64)
    body = f"""
        li x14, {MEM_A + 0x100:#x}
        li x13, {MEM_B + 0x100:#x}
        lw  x1, 0(x14)
        lw  x2, 1(x14)          # misaligned word
        lh  x3, 3(x14)          # misaligned half
        lhu x4, 6(x14)
        lb  x5, 9(x14)
        lbu x6, 9(x14)
        lw  x7, 4(x13)
        li x8, 0x80FF7F01
        sw x8, 16(x14)
        sh x8, 21(x14)          # misaligned half store
        sb x8, 23(x14)
        sw x8, 27(x13)          # misaligned word store, PSRAM B
        lw x9, 16(x14)
        lw x10, 20(x14)
        lb x11, 19(x14)
        lh x12, -2(x14)         # negative offset
        sw x8, 40(x13)
        lhu x8, 41(x13)
    """ + dump(0) + f"""
        lw x1, data(x0)         # flash read (absolute, < 2 KB)
        lb x2, data+3(x0)
        li x3, 0x11223344
        sw x3, data(x0)         # write to flash: ignored
        lw x4, data(x0)
        li x5, {0x03000000 + 0x100:#x}
        lw x6, 0(x5)            # sel 3 is PSRAM B too
        lw x0, 0(x14)           # load into x0 is discarded
        add x7, x0, x0
    """ + dump(1) + "ecall\n.align 2\ndata: .word 0xCAFEF00D\n"
    await run_program(dut, body, psram_a=pa, psram_b=pb, name="loads_stores")


@cocotb.test()
async def test_registers(dut):
    """All 15 registers hold their own value; x0 stays zero."""
    body = "".join(f"li x{r}, {0x01010101 * r ^ 0xA5000000:#x}\n" for r in range(1, 16))
    body += "addi x0, x0, 5\nadd x1, x0, x0\nadd x13, x15, x0\nadd x14, x14, x0\n"
    await run_program(dut, prog(body), name="registers")


@cocotb.test()
async def test_fence_unknown_halt(dut):
    """FENCE and unknown opcodes are NOPs; ECALL/EBREAK halt for good."""
    body = """
        li x1, 1
        fence
        .word 0x0000007F        # unknown opcode
        .word 0x0000500B        # custom-0
        li x2, 2
    """ + dump(0) + """
        ebreak
        li x1, 0xBAD
    """ + dump(1) + "ecall\n"
    h, ref = await run_program(dut, body, name="fence_unknown_halt")
    assert ref.instret == 15 + 2 + 1 + 2 + 2 + 2 + 14 + 1


@cocotb.test()
async def test_io(dut):
    """GPIO out/in, timer (cycle exact), UART divider and status registers."""
    body = f"""
        li x14, {IO:#x}
        li x1, 0xC3
        sw x1, 0(x14)           # GPIO_OUT
        lw x2, 0(x14)           # read back
        lw x3, 4(x14)           # GPIO_IN
        lw x4, 0x14(x14)        # TIMER
        lw x5, 0x14(x14)
        sub x5, x5, x4          # = 133 cycles
        li x6, 1000
        sw x6, 0x14(x14)        # TIMER = 1000
        lw x6, 0x14(x14)
        lw x7, 0x10(x14)        # UART_DIV reset value 260
        li x8, 16
        sw x8, 0x10(x14)
        lw x8, 0x10(x14)
        lw x9, 0x0C(x14)        # UART_STATUS: idle
        li x10, 0x41
        sw x10, 8(x14)          # send 'A'
        lw x11, 0x0C(x14)       # TX_BUSY = 1
        lw x12, 0x34(x14)       # alias of TIMER (bits [4:2] only)
        lb x13, 4(x14)          # byte read of GPIO_IN
    """
    await run_program(dut, prog(body), ui_in=0x6D, uart_div=16, name="io")


@cocotb.test()
async def test_uart_tx(dut):
    """Back-to-back UART writes stall the core; check the bytes and timing."""
    msg = b"Hi RV32E!\n"
    body = f"li x14, {IO:#x}\nli x1, 60\nsw x1, 0x10(x14)\n"
    for c in msg:
        body += f"li x2, {c}\nsw x2, 8(x14)\n"
    h, ref = await run_program(dut, prog(body), uart_div=60, name="uart_tx")
    assert bytes(h.uart) == msg


@cocotb.test()
async def test_uart_tx_default_baud(dut):
    """The reset divider (260 clocks per bit = 115200 baud at 30 MHz)."""
    body = f"li x14, {IO:#x}\nli x1, 0x55\nsw x1, 8(x14)\nsw x1, 8(x14)\n"
    h, ref = await run_program(dut, prog(body), uart_div=260, idle_cycles=6000,
                               name="uart_tx_default_baud")
    assert h.uart == [0x55, 0x55]


@cocotb.test()
async def test_uart_rx(dut):
    """Receive bytes on ui_in[3]; RX_VALID sets and clears. Not ISS-checked."""
    div = 16
    src = f"""
        li x14, {IO:#x}
        li x1, {div}
        sw x1, 0x10(x14)
        li x3, 0
    next:
    wait: lw x1, 0x0C(x14)      # UART_STATUS
        andi x1, x1, 2
        beqz x1, wait
        lw x2, 8(x14)           # UART_DATA, clears RX_VALID
        sw x2, 0(x14)           # echo to GPIO_OUT
        lw x1, 0x0C(x14)
        sw x1, 0(x14)           # RX_VALID must now be 0
        sw x2, 0(x14)
        addi x3, x3, 1
        li x4, 2
        bne x3, x4, next
        ecall
    """
    image, _ = assemble(src)
    h = Harness(dut)
    await h.start(ui_in=0x08)
    h.load(dut.flash.mem, image)
    dut.rst_n.value = 1
    await ClockCycles(dut.clk, 3000)

    async def send(byte):
        bits = [0] + [(byte >> k) & 1 for k in range(8)] + [1]
        for b in bits:
            dut.ui_in.value = 0x08 if b else 0x00
            await ClockCycles(dut.clk, div)

    for byte in (0xA7, 0x3C):
        await send(byte)
        await ClockCycles(dut.clk, 2500)
        got = int(dut.uo_out.value) & 0xEF
        assert got == byte & 0xEF, f"echoed {got:#04x}, sent {byte:#04x}"



# ---------------------------------------------------------------------------
# random instruction tests
# ---------------------------------------------------------------------------
def random_program(seed, n):
    """Random straight-line code with forward branches/jumps, memory and I/O.

    x1-x13 are random work registers; x14 points into PSRAM A and x15 into
    PSRAM B (only read). Branches and jumps only go forward, so the program
    always ends.
    """
    rng = random.Random(seed)
    work = lambda: f"x{rng.randint(1, 13)}"
    src_r = lambda: f"x{rng.randint(0, 15)}"
    lines = [f"li x{r}, {rng.getrandbits(32):#x}" for r in range(1, 14)]
    lines += [f"li x14, {MEM_A + 0x400:#x}", f"li x15, {MEM_B + 0x400:#x}"]
    body = []
    labels_at = {}
    for i in range(n):
        kind = rng.choices(
            ["r", "i", "sh", "u", "ld", "st", "br", "jal", "jalr", "io", "flash"],
            [20, 18, 10, 5, 12, 10, 10, 3, 3, 5, 4])[0]
        if kind == "r":
            op = rng.choice(["add", "sub", "xor", "or", "and", "slt", "sltu",
                             "sll", "srl", "sra"])
            body.append(f"{op} {work()}, {src_r()}, {src_r()}")
        elif kind == "i":
            op = rng.choice(["addi", "slti", "sltiu", "xori", "ori", "andi"])
            body.append(f"{op} {work()}, {src_r()}, {rng.randint(-2048, 2047)}")
        elif kind == "sh":
            op = rng.choice(["slli", "srli", "srai"])
            body.append(f"{op} {work()}, {src_r()}, {rng.randint(0, 31)}")
        elif kind == "u":
            body.append(f"{rng.choice(['lui', 'auipc'])} {work()}, {rng.getrandbits(20):#x}")
        elif kind == "ld":
            op = rng.choice(["lb", "lbu", "lh", "lhu", "lw"])
            body.append(f"{op} {work()}, {rng.randint(-256, 252)}(x{rng.choice([14, 15])})")
        elif kind == "st":
            op = rng.choice(["sb", "sh", "sw"])
            body.append(f"{op} {src_r()}, {rng.randint(-256, 252)}(x{rng.choice([14, 15])})")
        elif kind in ("br", "jal", "jalr"):
            skip = rng.randint(0, 3)
            target = i + 1 + skip
            lab = f"T{target}"
            labels_at.setdefault(target, lab)
            lab = labels_at[target]
            if kind == "br":
                op = rng.choice(["beq", "bne", "blt", "bge", "bltu", "bgeu"])
                body.append(f"{op} {src_r()}, {src_r()}, {lab}")
            elif kind == "jal":
                body.append(f"jal {work()}, {lab}")
            else:
                # auipc + jalr count as one slot: jump over `skip` slots
                body.append(("JALR", work(), lab))
        elif kind == "io":
            reg = rng.choice([("lw", 0), ("lw", 4), ("lw", 0x10), ("lw", 0x14), ("sw", 0)])
            op, off = reg
            r = work() if op == "lw" else src_r()
            body.append(f"{op} {r}, {-2048 + off}(x0)")
        else:  # flash: read program bytes, or a write that is ignored
            if rng.random() < 0.7:
                op = rng.choice(["lb", "lbu", "lh", "lhu", "lw"])
                body.append(f"{op} {work()}, {rng.randint(0, 1000)}(x0)")
            else:
                op = rng.choice(["sb", "sh", "sw"])
                body.append(f"{op} {src_r()}, {rng.randint(0, 1000)}(x0)")
    # emit with labels; auipc/jalr pairs use an absolute target computed by the
    # assembler: jalr offset = target - address of the auipc
    out = list(lines)
    for i, ins in enumerate(body):
        if i in labels_at:
            out.append(f"{labels_at[i]}:")
        if isinstance(ins, tuple):
            _, r, lab = ins
            out.append(f"A{i}: auipc {r}, 0")
            out.append(f"jalr x{rng.randint(1, 13)}, {lab}-A{i}+1({r})")
        else:
            out.append(ins)
    for t, lab in labels_at.items():
        if t >= len(body):
            out.append(f"{lab}:")
    return "\n".join(out) + "\n" + dump(0) + "ecall\n"


async def _random(dut, seed, n):
    rng = random.Random(seed * 7919)
    pa = rand_bytes(rng, 0x400 - 256, 512)
    pb = rand_bytes(rng, 0x400 - 256, 512)
    await run_program(dut, random_program(seed, n), psram_a=pa, psram_b=pb,
                      ui_in=rng.getrandbits(8) | 0x08, name=f"random seed {seed}")


@cocotb.test()
async def test_random_1(dut):
    await _random(dut, 1, 300)


@cocotb.test()
async def test_random_2(dut):
    await _random(dut, 2, 300)


@cocotb.test()
async def test_random_3(dut):
    await _random(dut, 3, 300)


@cocotb.test()
async def test_random_4(dut):
    await _random(dut, 4, 300)


@cocotb.test()
async def test_random_long(dut):
    await _random(dut, 42, 2000)


# --------------------------------------------------------------------------
# DFT: scan chain (netlist runs only: GATES=dft, synth or yes; the RTL has no chain)

# 808 internal flip-flops + 29 boundary-scan cells (12 in, 17 out). Override with
# SCAN_LEN for a netlist with another chain (run 9, OpenROAD scan: 829).
SCAN_LEN = int(os.environ.get("SCAN_LEN", "837"))


@cocotb.test(skip=os.environ.get("GATES") not in ("dft", "synth", "yes"))  # netlists only
async def test_scan_shift(dut):
    """Strap test mode, then shift a random stream through the whole chain.

    Pins: ui_in[7] = test-mode strap (latched while rst_n is low),
    ui_in[6] = shift enable, ui_in[5] = scan in, uo_out[7] = scan out.
    """
    cocotb.start_soon(Clock(dut.clk, CLK_PS, unit="ps").start())
    dut.ena.value = 1
    dut.clear_models.value = 0
    dut.rst_n.value = 0
    dut.ui_in.value = 0x80                  # strap test mode
    await ClockCycles(dut.clk, 3)
    await FallingEdge(dut.clk)
    dut.rst_n.value = 1                      # boundary cells have async reset
    dut.ui_in.value = 0x80
    await ClockCycles(dut.clk, 2)

    rng = random.Random(7)
    stream = [rng.getrandbits(1) for _ in range(3 * SCAN_LEN)]
    want = [str(b) for b in stream]
    seen = []
    for b in stream:
        await FallingEdge(dut.clk)
        seen.append(str(dut.uo_out.value)[0])   # uo_out[7]; X until flushed
        dut.ui_in.value = 0x80 | 0x40 | (b << 5)   # test, shift, sin

    # scan out must replay scan in, delayed by exactly one clock per scan cell
    n = 2 * SCAN_LEN
    delays = [d for d in range(1, 2 * SCAN_LEN) if seen[d:d + n] == want[:n]]
    if delays != [SCAN_LEN]:
        tail = "".join(seen[-60:])
        dut._log.error(f"scan out: {seen.count('0')} zeros, {seen.count('1')} ones, "
                       f"{len(seen) - seen.count('0') - seen.count('1')} X/Z; last 60: {tail}")
    assert delays == [SCAN_LEN], f"scan delay {delays}, want [{SCAN_LEN}]"
    dut._log.info(f"scan chain: {SCAN_LEN} cells, {n} bits replayed on scan out")
