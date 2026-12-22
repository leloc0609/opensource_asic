<!---

This file is used to generate your project datasheet. Please fill in the information below and delete any unused
sections.

You can also include images in this folder and reference them in the markdown. Each image must be less than
512 kb in size, and the combined size of all images must be less than 1 MB.
-->

## How it works

A small 32-bit RISC-V microcontroller (RV32E base integer instruction set) that runs
programs straight from an external SPI flash and keeps its data in external SPI PSRAM.
This is an experimental, learning project: an RTL-to-GDS exercise with open-source tools.

**CPU.** A multi-cycle core with one shared 32-bit adder, a 16-entry register file
(x0 = 0) with one read port, and a 1-bit-per-cycle shifter. Every instruction goes
through FETCH, RS2 and EXEC; rs1 is read in the last FETCH cycle, straight from the
instruction word arriving from the flash. Helper states handle taken branches, shifts and
memory accesses. ECALL and EBREAK halt the core until reset.

**Memory.** All memory is external, on a QSPI Pmod used in quad SPI mode
(mode 0, SCK = clk/2): reads use command `EBh` (4-bit address and data), PSRAM writes
use `38h`. After every reset the chip first sets the flash's Quad Enable bit (volatile
status register write, `50h` then `31h 02h`, 52 clocks), then boots from address 0.

| Address | Device |
|---|---|
| `0x0000_0000`–`0x00FF_FFFF` | SPI flash (CS0, read only; code) |
| `0x0100_0000`–`0x01FF_FFFF` | SPI PSRAM A (CS1; stack and data) |
| `0x0200_0000`–`0x02FF_FFFF` | SPI PSRAM B (CS2) |
| `0x8000_0000` and up | I/O registers (any address with bit 31 set) |

**I/O registers.**

| Address | Name | Access | Function |
|---|---|---|---|
| `0x8000_0000` | GPIO_OUT | RW | `uo_out[7:5,3:0]` (`uo_out[4]` is UART TX) |
| `0x8000_0004` | GPIO_IN | R | `ui_in[7:0]` |
| `0x8000_0008` | UART_DATA | RW | write: send a byte (waits while busy); read: last received byte, clears RX_VALID |
| `0x8000_000C` | UART_STATUS | R | bit 0 TX_BUSY, bit 1 RX_VALID |
| `0x8000_0010` | UART_DIV | RW | clocks per bit; reset value 260 = 115200 baud at 30 MHz |
| `0x8000_0014` | TIMER | RW | 32-bit counter, +1 every clock |

**Speed.** Most instructions take 60 clocks (2 µs at 30 MHz), almost all of it
the 4-byte instruction fetch over quad SPI (58 clocks). A load from memory takes 106/110/118
clocks and a store to PSRAM 94/98/106 clocks for a byte/half/word.

**Reset.** While `rst_n` is low, all `uio` pins are inputs, so the demo board's
microcontroller can write the program into the flash in-circuit.

**Scan test.** Every flip-flop is on one 837-bit scan chain (808 internal flip-flops and
29 boundary-scan cells, inserted with the open-source tool Fault). Holding `ui_in[7]` high
while `rst_n` is low puts the chip in test mode until the next reset. In test mode
`ui_in[6]` enables shifting, `ui_in[5]` is scan in and `uo_out[7]` is scan out, all
clocked by `clk`. **For normal operation keep `ui_in[7]` low while reset is held.**

## How to test

1. Plug the QSPI Pmod into the BIDIR Pmod header of the demo board.
2. Build a program for RV32E (`-march=rv32e -mabi=ilp32e`), linked at address 0, and
   convert it to a raw binary. A minimal start-up sets `sp = 0x0180_0000` (top of
   PSRAM A) and calls `main`.
3. Hold the design in reset and write the binary to the flash through the Pmod pins.
4. Select this project, set the clock to 30 MHz and release reset.
5. Connect to the demo board's USB serial port at 115200 baud, 8N1 (UART RX on
   `ui_in[3]`, TX on `uo_out[4]`). GPIO_OUT shows on the 7-segment display; GPIO_IN
   reads the DIP switches.

In simulation: `cd test && make` runs 18 cocotb tests that compare the chip with a Python
reference model (registers, memory, cycle-exact SPI timing, GPIO and UART). On a gate-level
netlist a 19th test shifts a random bit stream through the scan chain.

## External hardware

- Tiny Tapeout QSPI Pmod (SPI flash on CS0, two 8 MB PSRAMs on CS1 and CS2), used in
  quad SPI mode; SD0–SD3 are bidirectional.
- Optional: USB serial terminal through the demo board for the UART.
