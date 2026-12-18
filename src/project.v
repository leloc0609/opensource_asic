/*
 * Tiny Tapeout wrapper: RV32E core + SPI memory controller + peripherals.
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
 *   uio: QSPI Pmod in single-bit SPI mode
 *     uio[0] CS0 flash   uio[1] MOSI/SD0   uio[2] MISO/SD1 (in)   uio[3] SCK
 *     uio[4] SD2 (=1)    uio[5] SD3 (=1)   uio[6] CS1 RAM A       uio[7] CS2 RAM B
 *   While rst_n is low, all uio pins are inputs, so the demo board's
 *   microcontroller can program the flash / PSRAM in-circuit.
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

  // Register reset so the whole design sees a clean synchronous reset.
  reg rst_n_q;
  always @(posedge clk) rst_n_q <= rst_n;

  // ---------------------------------------------------------------------
  // CPU
  // ---------------------------------------------------------------------
  wire        mem_req, mem_we, mem_done, halted;
  wire [1:0]  mem_size;
  wire [31:0] mem_addr, mem_wdata, mem_rdata;

  rv_core #(.NUM_REGS(16)) cpu (
      .clk      (clk),
      .rst_n    (rst_n_q),
      .mem_req  (mem_req),
      .mem_we   (mem_we),
      .mem_size (mem_size),
      .mem_addr (mem_addr),
      .mem_wdata(mem_wdata),
      .mem_rdata(mem_rdata),
      .mem_done (mem_done),
      .halted   (halted)
  );

  // ---------------------------------------------------------------------
  // I/O register block (address bit 31 set)
  // ---------------------------------------------------------------------
  localparam IO_GPIO_OUT    = 3'd0;
  localparam IO_GPIO_IN     = 3'd1;
  localparam IO_UART_DATA   = 3'd2;
  localparam IO_UART_STATUS = 3'd3;
  localparam IO_UART_DIV    = 3'd4;
  localparam IO_TIMER       = 3'd5;

  wire       io_sel = mem_addr[31];
  wire [2:0] io_reg = mem_addr[4:2];
  wire       io_wr  = mem_req & io_sel & mem_we;
  wire       io_rd  = mem_req & io_sel & !mem_we;

  // GPIO
  reg [7:0] gpio_out;
  reg [7:0] gpio_in_meta, gpio_in;  // 2-flop synchroniser for ui_in

  // UART
  reg  [15:0] uart_div;
  wire        uart_tx, uart_tx_busy, uart_rx_valid;
  wire [7:0]  uart_rx_data;
  wire        uart_wr    = io_wr & (io_reg == IO_UART_DATA);
  wire        uart_stall = uart_wr & uart_tx_busy;  // hold the CPU until TX is free

  // Timer
  reg [31:0] timer;

  always @(posedge clk) begin
    gpio_in_meta <= ui_in;
    gpio_in      <= gpio_in_meta;

    if (!rst_n_q) begin
      gpio_out <= 8'b0;
      uart_div <= 16'd260;
      timer    <= 32'b0;
    end else begin
      if (io_wr && io_reg == IO_GPIO_OUT) gpio_out <= mem_wdata[7:0];
      if (io_wr && io_reg == IO_UART_DIV) uart_div <= mem_wdata[15:0];
      if (io_wr && io_reg == IO_TIMER)    timer    <= mem_wdata;
      else                                timer    <= timer + 32'd1;
    end
  end

  uart uart0 (
      .clk     (clk),
      .rst_n   (rst_n_q),
      .div     (uart_div),
      .tx_start(uart_wr & !uart_tx_busy),
      .tx_data (mem_wdata[7:0]),
      .tx_busy (uart_tx_busy),
      .tx      (uart_tx),
      .rx_in   (gpio_in[3]),
      .rx_clear(io_rd & (io_reg == IO_UART_DATA)),
      .rx_data (uart_rx_data),
      .rx_valid(uart_rx_valid)
  );

  reg [31:0] io_rdata;
  always @(*) begin
    case (io_reg)
      IO_GPIO_OUT:    io_rdata = {24'b0, gpio_out};
      IO_GPIO_IN:     io_rdata = {24'b0, gpio_in};
      IO_UART_DATA:   io_rdata = {24'b0, uart_rx_data};
      IO_UART_STATUS: io_rdata = {30'b0, uart_rx_valid, uart_tx_busy};
      IO_UART_DIV:    io_rdata = {16'b0, uart_div};
      IO_TIMER:       io_rdata = timer;
      default:        io_rdata = 32'b0;
    endcase
  end

  // ---------------------------------------------------------------------
  // SPI memory
  // ---------------------------------------------------------------------
  wire [31:0] spi_rdata;
  wire        spi_done;
  wire        spi_sck, spi_mosi;
  wire [2:0]  spi_cs_n;

  spi_mem spi (
      .clk     (clk),
      .rst_n   (rst_n_q),
      .req     (mem_req & !io_sel),
      .we      (mem_we),
      .size    (mem_size),
      .sel     (mem_addr[25:24]),
      .addr    (mem_addr[23:0]),
      .wdata   (mem_wdata),
      .rdata   (spi_rdata),
      .done    (spi_done),
      .spi_sck (spi_sck),
      .spi_mosi(spi_mosi),
      .spi_miso(uio_in[2]),
      .spi_cs_n(spi_cs_n)
  );

  assign mem_done  = io_sel ? (mem_req & !uart_stall) : spi_done;
  assign mem_rdata = io_sel ? io_rdata : spi_rdata;

  // ---------------------------------------------------------------------
  // Pins
  // ---------------------------------------------------------------------
  assign uo_out  = {gpio_out[7:5], uart_tx, gpio_out[3:0]};
  assign uio_out = {spi_cs_n[2], spi_cs_n[1], 1'b1, 1'b1, spi_sck, 1'b0, spi_mosi, spi_cs_n[0]};
  // Release the SPI bus during reset so the board can program the flash.
  assign uio_oe  = rst_n_q ? 8'b1111_1011 : 8'b0000_0000;

  wire _unused = &{ena, halted, gpio_out[4], mem_addr[30:26], mem_addr[1:0], uio_in[7:3], uio_in[1:0], 1'b0};

endmodule
