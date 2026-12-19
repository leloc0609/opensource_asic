"""
rvasm - a small two-pass RV32I/RV32E assembler for the testbench.

Copyright (c) 2026 Le Loc
SPDX-License-Identifier: Apache-2.0

Supported:
  all RV32I base instructions (R, I, S, B, U, J types), FENCE, ECALL, EBREAK
  pseudo-instructions: nop, li, la, mv, not, neg, j, jr, ret, call (jal ra),
                       beqz, bnez, halt (= ecall)
  directives: .org ADDR (absolute, forward only), .word V[, V...], .align N
  labels "name:", comments starting with # or //
  registers x0-x31 and ABI names (zero ra sp gp tp t0-t6 s0-s11 fp a0-a7)

assemble(src, base=0) returns (image: dict[address] -> byte, labels: dict).
li always expands to two instructions (lui + addi) so pass 1 knows the size.
"""

import re

ABI = {"zero": 0, "ra": 1, "sp": 2, "gp": 3, "tp": 4, "t0": 5, "t1": 6, "t2": 7,
       "s0": 8, "fp": 8, "s1": 9, "a0": 10, "a1": 11, "a2": 12, "a3": 13, "a4": 14,
       "a5": 15, "a6": 16, "a7": 17, "s2": 18, "s3": 19, "s4": 20, "s5": 21,
       "s6": 22, "s7": 23, "s8": 24, "s9": 25, "s10": 26, "s11": 27, "t3": 28,
       "t4": 29, "t5": 30, "t6": 31}

R_OPS = {  # name: (funct7, funct3)
    "add": (0x00, 0), "sub": (0x20, 0), "sll": (0x00, 1), "slt": (0x00, 2),
    "sltu": (0x00, 3), "xor": (0x00, 4), "srl": (0x00, 5), "sra": (0x20, 5),
    "or": (0x00, 6), "and": (0x00, 7)}
I_OPS = {"addi": 0, "slti": 2, "sltiu": 3, "xori": 4, "ori": 6, "andi": 7}
SH_OPS = {"slli": (0x00, 1), "srli": (0x00, 5), "srai": (0x20, 5)}
LOADS = {"lb": 0, "lh": 1, "lw": 2, "lbu": 4, "lhu": 5}
STORES = {"sb": 0, "sh": 1, "sw": 2}
BRANCHES = {"beq": 0, "bne": 1, "blt": 4, "bge": 5, "bltu": 6, "bgeu": 7}


class AsmError(Exception):
    pass


def reg(tok):
    tok = tok.strip().lower()
    if tok in ABI:
        return ABI[tok]
    m = re.fullmatch(r"x(\d+)", tok)
    if m and int(m.group(1)) < 32:
        return int(m.group(1))
    raise AsmError(f"bad register '{tok}'")


def _num(tok, labels, pc):
    tok = tok.strip()
    m = re.fullmatch(r"%(hi|lo)\((.+)\)", tok)
    if m:
        v = _num(m.group(2), labels, pc) & 0xFFFFFFFF
        lo = ((v & 0xFFF) ^ 0x800) - 0x800
        return ((v - lo) >> 12) & 0xFFFFF if m.group(1) == "hi" else lo
    if tok in labels:
        return labels[tok]
    try:
        return int(tok, 0)
    except ValueError:
        pass
    # expressions: terms (labels or numbers) joined by + and -
    terms = re.findall(r"([+-]?)\s*([A-Za-z_.][\w.]*|0[xX][0-9a-fA-F]+|\d+)", tok)
    if terms and re.fullmatch(r"[+-]?\s*[\w.]+(\s*[+-]\s*[\w.]+)*", tok):
        total = 0
        for sign, t in terms:
            if t in labels:
                v = labels[t]
            else:
                try:
                    v = int(t, 0)
                except ValueError:
                    raise AsmError(f"unknown label '{t}'") from None
            total += -v if sign == "-" else v
        return total
    raise AsmError(f"bad number or unknown label '{tok}'")


def _check(v, bits, signed, what):
    lo, hi = (-(1 << (bits - 1)), (1 << (bits - 1)) - 1) if signed else (0, (1 << bits) - 1)
    if not lo <= v <= hi:
        raise AsmError(f"{what} {v} out of range [{lo}, {hi}]")
    return v & ((1 << bits) - 1)


def enc_r(f7, rs2, rs1, f3, rd, op=0x33):
    return (f7 << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op


def enc_i(imm, rs1, f3, rd, op):
    return (_check(imm, 12, True, "imm") << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op


def enc_s(imm, rs2, rs1, f3):
    i = _check(imm, 12, True, "store offset")
    return ((i >> 5) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | ((i & 31) << 7) | 0x23


def enc_b(off, rs2, rs1, f3):
    if off & 1:
        raise AsmError("odd branch offset")
    i = _check(off, 13, True, "branch offset")
    return (((i >> 12) & 1) << 31) | (((i >> 5) & 0x3F) << 25) | (rs2 << 20) | (rs1 << 15) | \
           (f3 << 12) | (((i >> 1) & 0xF) << 8) | (((i >> 11) & 1) << 7) | 0x63


def enc_u(imm20, rd, op):
    return ((imm20 & 0xFFFFF) << 12) | (rd << 7) | op


def enc_j(off, rd):
    if off & 1:
        raise AsmError("odd jump offset")
    i = _check(off, 21, True, "jump offset")
    return (((i >> 20) & 1) << 31) | (((i >> 1) & 0x3FF) << 21) | (((i >> 11) & 1) << 20) | \
           (((i >> 12) & 0xFF) << 12) | (rd << 7) | 0x6F


def _split_hi_lo(v):
    v &= 0xFFFFFFFF
    lo = ((v & 0xFFF) ^ 0x800) - 0x800
    hi = ((v - lo) >> 12) & 0xFFFFF
    return hi, lo


def _mem_operand(tok):
    m = re.fullmatch(r"(.*)\((\w+)\)", tok.strip())
    if not m:
        raise AsmError(f"expected offset(reg), got '{tok}'")
    return (m.group(1).strip() or "0"), reg(m.group(2))


def _size(mn, args):
    """Size in bytes of one source line (pass 1)."""
    if mn in ("li", "la", "call_far"):
        return 8
    if mn == ".word":
        return 4 * len(args)
    return 4


def _encode(mn, a, labels, pc):
    """Return a list of 32-bit words for one instruction."""
    N = lambda t: _num(t, labels, pc)
    if mn in R_OPS:
        f7, f3 = R_OPS[mn]
        return [enc_r(f7, reg(a[2]), reg(a[1]), f3, reg(a[0]))]
    if mn in I_OPS:
        return [enc_i(N(a[2]), reg(a[1]), I_OPS[mn], reg(a[0]), 0x13)]
    if mn in SH_OPS:
        f7, f3 = SH_OPS[mn]
        sh = _check(N(a[2]), 5, False, "shift amount")
        return [enc_r(f7, sh, reg(a[1]), f3, reg(a[0]), 0x13)]
    if mn in LOADS:
        off, rs1 = _mem_operand(a[1])
        return [enc_i(N(off), rs1, LOADS[mn], reg(a[0]), 0x03)]
    if mn in STORES:
        off, rs1 = _mem_operand(a[1])
        return [enc_s(N(off), reg(a[0]), rs1, STORES[mn])]
    if mn in BRANCHES:
        return [enc_b(N(a[2]) - pc, reg(a[1]), reg(a[0]), BRANCHES[mn])]
    if mn == "beqz":
        return [enc_b(N(a[1]) - pc, 0, reg(a[0]), 0)]
    if mn == "bnez":
        return [enc_b(N(a[1]) - pc, 0, reg(a[0]), 1)]
    if mn == "lui":
        return [enc_u(N(a[1]), reg(a[0]), 0x37)]
    if mn == "auipc":
        return [enc_u(N(a[1]), reg(a[0]), 0x17)]
    if mn == "jal":
        if len(a) == 1:
            return [enc_j(N(a[0]) - pc, 1)]
        return [enc_j(N(a[1]) - pc, reg(a[0]))]
    if mn == "call":
        return [enc_j(N(a[0]) - pc, 1)]
    if mn == "j":
        return [enc_j(N(a[0]) - pc, 0)]
    if mn == "jalr":
        if len(a) == 1:
            return [enc_i(0, reg(a[0]), 0, 1, 0x67)]
        if len(a) == 2:  # jalr rd, off(rs1)
            off, rs1 = _mem_operand(a[1])
            return [enc_i(N(off), rs1, 0, reg(a[0]), 0x67)]
        return [enc_i(N(a[2]), reg(a[1]), 0, reg(a[0]), 0x67)]
    if mn == "jr":
        return [enc_i(0, reg(a[0]), 0, 0, 0x67)]
    if mn == "ret":
        return [enc_i(0, 1, 0, 0, 0x67)]
    if mn in ("li", "la"):
        hi, lo = _split_hi_lo(N(a[1]))
        rd = reg(a[0])
        return [enc_u(hi, rd, 0x37), enc_i(lo, rd, 0, rd, 0x13)]
    if mn == "mv":
        return [enc_i(0, reg(a[1]), 0, reg(a[0]), 0x13)]
    if mn == "not":
        return [enc_i(-1, reg(a[1]), 4, reg(a[0]), 0x13)]
    if mn == "neg":
        return [enc_r(0x20, reg(a[1]), 0, 0, reg(a[0]))]
    if mn == "nop":
        return [0x00000013]
    if mn == "fence":
        return [0x0FF0000F]
    if mn in ("ecall", "halt"):
        return [0x00000073]
    if mn == "ebreak":
        return [0x00100073]
    if mn == ".word":
        return [N(t) & 0xFFFFFFFF for t in a]
    raise AsmError(f"unknown instruction '{mn}'")


def _parse(src):
    """Yield (lineno, labels_on_line, mnemonic, args)."""
    for n, line in enumerate(src.splitlines(), 1):
        line = re.split(r"#|//", line, maxsplit=1)[0].strip()
        labs = []
        while True:
            m = re.match(r"([A-Za-z_.][\w.]*)\s*:\s*(.*)", line)
            if not m:
                break
            labs.append(m.group(1))
            line = m.group(2)
        if not line:
            yield n, labs, None, []
            continue
        parts = line.split(None, 1)
        mn = parts[0].lower()
        args = [x.strip() for x in parts[1].split(",")] if len(parts) > 1 else []
        yield n, labs, mn, args


def assemble(src, base=0):
    labels = {}
    pc = base
    lines = list(_parse(src))
    # pass 1: addresses
    for n, labs, mn, args in lines:
        for lab in labs:
            if lab in labels:
                raise AsmError(f"line {n}: duplicate label '{lab}'")
            labels[lab] = pc
        if mn is None:
            continue
        if mn == ".org":
            new = int(args[0], 0)
            if new < pc:
                raise AsmError(f"line {n}: .org goes backwards")
            pc = new
        elif mn == ".align":
            al = 1 << int(args[0], 0)
            pc = (pc + al - 1) & ~(al - 1)
        else:
            pc += _size(mn, args)
    # pass 2: encode
    image = {}
    pc = base
    for n, labs, mn, args in lines:
        if mn is None:
            continue
        if mn == ".org":
            pc = int(args[0], 0)
            continue
        if mn == ".align":
            al = 1 << int(args[0], 0)
            pc = (pc + al - 1) & ~(al - 1)
            continue
        try:
            words = _encode(mn, args, labels, pc)
        except (AsmError, IndexError) as e:
            raise AsmError(f"line {n}: {e}") from None
        for w in words:
            for k in range(4):
                image[pc + k] = (w >> (8 * k)) & 0xFF
            pc += 4
    return image, labels
