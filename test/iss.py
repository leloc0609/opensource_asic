"""
iss - reference instruction-set simulator for tt_um_leloc0609_rv32.

Copyright (c) 2026 Le Loc
SPDX-License-Identifier: Apache-2.0

Written from the RISC-V spec, independently of the RTL, so the testbench can
compare the two. It models what a program can observe on the pins:

  * registers x0-x15 (RV32E; register fields use the low 4 bits, as the RTL does)
  * the memory map: flash (CS0, writes ignored), PSRAM A (CS1), PSRAM B (CS2),
    I/O registers (bit 31 set): GPIO_OUT, GPIO_IN, UART_DATA/STATUS/DIV, TIMER
  * the cycle cost of every instruction (design doc, Table 9) and the clock
    cycle at which each SPI transaction starts (chip select falls), measured
    from the first instruction fetch.

Cycle model (cycle 0 = first cycle the core is in FETCH; quad SPI, see
src/spi_mem.v):
  boot: the flash gets 50h (CS0 falls at cycle 1) and 31h 02h (cycle 19);
        the first fetch starts at cycle 53, so the first FETCH is 52 longer
  FETCH 58, RS2 1, EXEC 1                          -> 60 for most instructions
  taken branch +1, shift by k +(k+1), I/O access +1,
  SPI read of n bytes +(2 + 2*(20 + 2n)), SPI write +(2 + 2*(14 + 2n)),
  ignored flash write +1.
The UART write stall is modelled from the transmitter's busy time (10*div).
"""

MASK = 0xFFFFFFFF
FETCH = 58                 # 2 + 2 * (20 + 2*4): quad read of 4 bytes
BOOT = 52                  # (2 + 2*8) for 50h + (2 + 2*16) for 31h 02h

IO_GPIO_OUT, IO_GPIO_IN, IO_UART_DATA, IO_UART_STATUS, IO_UART_DIV, IO_TIMER = range(6)


def sx(v, bits):
    v &= (1 << bits) - 1
    return v - (1 << bits) if v >> (bits - 1) else v


class Halted(Exception):
    pass


class ISS:
    def __init__(self, flash=None, psram_a=None, psram_b=None, nregs=16, gpio_in=0):
        self.nregs = nregs
        self.x = [0] * nregs
        self.pc = 0
        # memories: dict addr24 -> byte; missing bytes read as 0 (the models
        # in tb.v are cleared to 0)
        self.mem = [dict(flash or {}), dict(psram_a or {}), dict(psram_b or {})]
        self.gpio_out = 0
        self.gpio_in = gpio_in
        self.uart_div = 260
        self.uart_tx = []          # bytes written to UART_DATA
        self.uart_busy_until = -1  # last cycle with tx_busy = 1
        self.timer_base = (0, 0)   # timer = value + (cycle - at)
        self.cycle = 0             # cycle at which the current instruction's FETCH starts
        # (cycle CS falls, cs index, is_write, addr24, nbytes); the two boot
        # commands to the flash come first
        self.spi_log = [(1, 0, True, 0, 1), (19, 0, True, 0, 2)]
        self.boot_left = BOOT      # extra cycles of the first FETCH
        self.instret = 0
        self.halted = False
        self.trace = []            # (pc, insn, cycles)

    # -- registers --------------------------------------------------------
    def rd(self, r):
        r %= self.nregs
        return 0 if r == 0 else self.x[r]

    def wr(self, r, v):
        r %= self.nregs
        if r:
            self.x[r] = v & MASK

    # -- memory -----------------------------------------------------------
    @staticmethod
    def _sel(addr):
        s = (addr >> 24) & 3
        return 2 if s == 3 else s

    def _spi(self, addr, n, write, data, at):
        sel = self._sel(addr)
        a24 = addr & 0xFFFFFF
        self.spi_log.append((at + 1, sel, write, a24, n))
        if write:
            for k in range(n):
                self.mem[sel][(a24 + k) & 0xFFFFFF] = (data >> (8 * k)) & 0xFF
            return 0
        v = 0
        for k in range(n):
            v |= self.mem[sel].get((a24 + k) & 0xFFFFFF, 0) << (8 * k)
        return v

    def timer_at(self, c):
        v, at = self.timer_base
        return (v + c - at) & MASK

    def load(self, addr, n, at):
        """Read n bytes at cycle `at` (start of MEM). Returns (value, mem cycles)."""
        if addr >> 31:
            reg = (addr >> 2) & 7
            if reg == IO_GPIO_OUT:
                v = self.gpio_out
            elif reg == IO_GPIO_IN:
                v = self.gpio_in
            elif reg == IO_UART_DATA:
                v = 0  # RX is checked by directed tests, not by the ISS
            elif reg == IO_UART_STATUS:
                v = 1 if at <= self.uart_busy_until else 0
            elif reg == IO_UART_DIV:
                v = self.uart_div
            elif reg == IO_TIMER:
                v = self.timer_at(at)
            else:
                v = 0
            return v & MASK, 1
        return self._spi(addr, n, False, 0, at), 2 + 2 * (20 + 2 * n)

    def store(self, addr, n, v, at):
        """Write at cycle `at` (start of MEM). Returns mem cycles."""
        if addr >> 31:
            reg = (addr >> 2) & 7
            if reg == IO_GPIO_OUT:
                self.gpio_out = v & 0xFF
            elif reg == IO_UART_DIV:
                self.uart_div = v & 0xFFFF
            elif reg == IO_TIMER:
                self.timer_base = (v & MASK, at + 1)
            elif reg == IO_UART_DATA:
                # wait while the transmitter is busy, then start it
                start = max(at, self.uart_busy_until + 1)
                self.uart_tx.append(v & 0xFF)
                self.uart_busy_until = start + 10 * self.uart_div
                return start - at + 1
            return 1
        if self._sel(addr) == 0:
            return 1  # flash is read only: write ignored, done at once
        self._spi(addr, n, True, v, at)
        return 2 + 2 * (14 + 2 * n)

    # -- execution ----------------------------------------------------------
    def fetch(self):
        self.spi_log.append((self.cycle + self.boot_left + 1, self._sel(self.pc), False,
                             self.pc & 0xFFFFFF, 4))
        a24 = self.pc & 0xFFFFFF
        m = self.mem[self._sel(self.pc)]
        return sum(m.get((a24 + k) & 0xFFFFFF, 0) << (8 * k) for k in range(4))

    def step(self):
        if self.halted:
            raise Halted()
        start = self.cycle
        pc = self.pc
        i = self.fetch()
        op = (i >> 2) & 0x1F
        rd = (i >> 7) & 0x1F
        f3 = (i >> 12) & 7
        rs1 = (i >> 15) & 0x1F
        rs2 = (i >> 20) & 0x1F
        f7 = i >> 25
        a, b = self.rd(rs1), self.rd(rs2)
        imm_i = sx(i >> 20, 12)
        imm_s = sx(((i >> 25) << 5) | ((i >> 7) & 31), 12)
        imm_b = sx((((i >> 31) & 1) << 12) | (((i >> 7) & 1) << 11) |
                   (((i >> 25) & 0x3F) << 5) | (((i >> 8) & 0xF) << 1), 13)
        imm_u = i & 0xFFFFF000
        imm_j = sx((((i >> 31) & 1) << 20) | (((i >> 12) & 0xFF) << 12) |
                   (((i >> 20) & 1) << 11) | (((i >> 21) & 0x3FF) << 1), 21)
        cyc = FETCH + self.boot_left + 2
        self.boot_left = 0
        mem_at = start + cyc  # first cycle of MEM / SHIFT / BRANCH
        npc = (pc + 4) & MASK

        def alu(x, y, f3, sub_or_sra):
            if f3 == 0:
                return (x - y) if sub_or_sra else (x + y)
            if f3 == 1:
                return x << (y & 31)
            if f3 == 2:
                return int(sx(x, 32) < sx(y, 32))
            if f3 == 3:
                return int((x & MASK) < (y & MASK))
            if f3 == 4:
                return x ^ y
            if f3 == 5:
                return (sx(x, 32) >> (y & 31)) if sub_or_sra else ((x & MASK) >> (y & 31))
            if f3 == 6:
                return x | y
            return x & y

        if op == 0x0D:                       # LUI
            self.wr(rd, imm_u)
        elif op == 0x05:                     # AUIPC
            self.wr(rd, pc + imm_u)
        elif op == 0x1B:                     # JAL
            self.wr(rd, pc + 4)
            npc = (pc + imm_j) & MASK
        elif op == 0x19:                     # JALR
            t = (a + imm_i) & ~1 & MASK
            self.wr(rd, pc + 4)
            npc = t
        elif op == 0x18:                     # branches
            sa, sb = sx(a, 32), sx(b, 32)
            take = {0: a == b, 1: a != b, 4: sa < sb, 5: sa >= sb,
                    6: a < b, 7: a >= b}.get(f3, False)
            if take:
                npc = (pc + imm_b) & MASK
                cyc += 1
        elif op == 0x00:                     # loads
            addr = (a + imm_i) & MASK
            n = {0: 1, 1: 2}.get(f3 & 3, 4)
            v, mc = self.load(addr, n, mem_at)
            if f3 == 0:
                v = sx(v, 8)
            elif f3 == 1:
                v = sx(v, 16)
            elif f3 == 4:
                v &= 0xFF
            elif f3 == 5:
                v &= 0xFFFF
            self.wr(rd, v)
            cyc += mc
        elif op == 0x08:                     # stores
            addr = (a + imm_s) & MASK
            n = {0: 1, 1: 2}.get(f3 & 3, 4)
            cyc += self.store(addr, n, b, mem_at)
        elif op == 0x04:                     # OP-IMM
            if f3 in (1, 5):
                sh = rs2  # shamt = imm[4:0]
                self.wr(rd, alu(a, sh, f3, (i >> 30) & 1))
                cyc += sh + 1
            else:
                self.wr(rd, alu(a, imm_i, f3, 0))
        elif op == 0x0C:                     # OP
            if f3 in (1, 5):
                sh = b & 31
                self.wr(rd, alu(a, sh, f3, (i >> 30) & 1))
                cyc += sh + 1
            else:
                self.wr(rd, alu(a, b, f3, (i >> 30) & 1 if f3 == 0 else 0))
        elif op == 0x1C:                     # SYSTEM: ECALL / EBREAK -> halt
            self.halted = True
            npc = pc
        # anything else (FENCE, unknown) is a NOP

        self.trace.append((pc, i, cyc))
        self.pc = npc
        self.cycle = start + cyc
        self.instret += 1
        return i

    def run(self, max_steps=100000):
        while not self.halted:
            if self.instret >= max_steps:
                raise RuntimeError("ISS: program did not halt")
            self.step()
        return self
