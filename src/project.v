/*
 * Tiny Tapeout wrapper: RV32E core + quad SPI memory controller + peripherals.
 *
 * Copyright (c) 2026 Le Loc
 * SPDX-License-Identifier: Apache-2.0
 *
 * Memory map
 *   0x0000_0000 - 0x00FF_FFFF  SPI flash   (CS0, read only, boot from 0x0)
 *   0x0100_0000 - 0x01FF_FFFF  SPI PSRAM A (CS1)
 *   0x0200_0000 - 0x02FF_FFFF  SPI PSRAM B (CS2)
 *   I/O (any address with bit 31 set; bits [4:2] select the register):
 *   0x8000_0000  GPIO_OUT    RW  uo_out[7:5,3:0] (bit 4 of uo_out is UART TX)
 *   0x8000_0004  GPIO_IN     R   ui_in[7:0]
 *   0x8000_0008  UART_DATA   W: send byte (waits while the transmitter is busy)
 *                            R: last received byte, clears RX_VALID
 *   0x8000_000C  UART_STATUS R   bit 0 TX_BUSY, bit 1 RX_VALID
 *   0x8000_0010  UART_DIV    RW  clocks per bit, reset 260 (115200 baud at 30 MHz)
 *   0x8000_0014  TIMER       RW  32-bit counter, +1 every clock
 *
 * Pins
 *   ui_in[3]  UART RX (TT demo board convention)   uo_out[4]  UART TX
 *   uio: QSPI Pmod in quad SPI mode (commands EBh read, 38h write; see spi_mem.v)
 *     uio[0] CS0 flash   uio[1] SD0   uio[2] SD1   uio[3] SCK
 *     uio[4] SD2         uio[5] SD3   uio[6] CS1 RAM A   uio[7] CS2 RAM B
 *   SD0-SD3 are bidirectional: outputs while the chip sends command, address,
 *   mode byte or write data; inputs during dummy cycles, read data and idle.
 *   While rst_n is low, all uio pins are inputs, so the demo board's
 *   microcontroller can program the flash / PSRAM in-circuit. After reset the
 *   chip sets the flash's Quad Enable bit (volatile) before the first fetch.
 *
 * Scan test (DFT)
 *   The logic is rv32_soc (src/rv32_soc.v); the chip is built from
 *   rv32_soc_scan (src/rv32_soc_scan.v), the same design with a scan chain
 *   inserted by Fault (dft/run.sh). The reset register rst_n_q sits here,
 *   outside the chain, so the reset stays inactive while the chain shifts. ui_in[7] high while rst_n is low
 *   enters test mode until the next reset: then ui_in[6] = shift enable,
 *   ui_in[5] = scan in, uo_out[7] = scan out, clocked by clk.
 *   Keep ui_in[7] low during reset for normal operation.
 */

`default_nettype none

module tt_um_leloc0609_rv32 (
    input  wire [7:0] ui_in,    // Dedicated inputs
    output wire [7:0] uo_out,   // Dedicated outputs
    input  wire [7:0] uio_in,   // IOs: Input path
    output wire [7:0] uio_out,  // IOs: Output path
    output wire [7:0] uio_oe,   // IOs: Enable path (active high: 0=input, 1=output)
    input  wire       ena,      // always 1 when the design is powered, so you can ignore it
    input  wire       clk,      // clock
    input  wire       rst_n     // reset_n - low to reset
);

  wire [7:0] uo;
  wire       spi_sck, spi_sd_oe;
  wire [3:0] spi_sd_out;
  wire [2:0] spi_cs_n;

  // Test mode: sampled from ui_in[7] while reset is held, kept until next reset.
  reg  test_mode;
  wire sout;
  always @(posedge clk) if (!rst_n) test_mode <= ui_in[7];

  // Synchronous reset for the logic, registered once. Kept out of the scan
  // chain: the tester holds rst_n high, so rst_n_q stays 1 during scan test
  // and neither resets the logic nor toggles the SPI output enables.
  reg rst_n_q;
  always @(posedge clk) rst_n_q <= rst_n;

  rv32_soc_scan soc (
      .clk     (clk),
      .rst_n   (rst_n_q),
      .ui_in   (ui_in),
      .spi_sd_in ({uio_in[5], uio_in[4], uio_in[2], uio_in[1]}),
      .uo        (uo),
      .spi_sck   (spi_sck),
      .spi_sd_out(spi_sd_out),
      .spi_sd_oe (spi_sd_oe),
      .spi_cs_n  (spi_cs_n),
      .test    (test_mode),
      .shift   (test_mode & ui_in[6]),
      .sin     (ui_in[5]),
      .sout    (sout),
      .tck     (clk)
  );

  assign uo_out  = {test_mode ? sout : uo[7], uo[6:0]};
  assign uio_out = {spi_cs_n[2], spi_cs_n[1], spi_sd_out[3], spi_sd_out[2],
                    spi_sck, spi_sd_out[1], spi_sd_out[0], spi_cs_n[0]};
  // Release the SPI bus during reset so the board can program the flash;
  // SD0-SD3 follow the controller's drive enable.
  wire oe = spi_sd_oe;
  assign uio_oe  = rst_n_q ? {2'b11, oe, oe, 1'b1, oe, oe, 1'b1} : 8'b0000_0000;

  wire _unused = &{ena, uio_in[7:6], uio_in[3], uio_in[0], 1'b0};

endmodule
