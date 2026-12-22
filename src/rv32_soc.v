/*
 * rv32_soc: everything inside the Tiny Tapeout wrapper (RV32E core, SPI memory
 * controller, GPIO, UART, timer). Split out of project.v so the DFT flow
 * (Fault) can insert a scan chain into this block while the Tiny Tapeout top
 * module keeps its fixed ports. Memory map and pins: see project.v.
 *
 * Copyright (c) 2026 Le Loc
 * SPDX-License-Identifier: Apache-2.0
 */

`default_nettype none

module rv32_soc (
    input  wire       clk,
    input  wire       rst_n,      // active-low synchronous reset, already registered in project.v
    input  wire [7:0] ui_in,      // GPIO_IN, ui_in[3] = UART RX
    input  wire [3:0] spi_sd_in,  // quad SPI data SD3..SD0 from the pins
    output wire [7:0] uo,         // {GPIO_OUT[7:5], UART TX, GPIO_OUT[3:0]}
    output wire       spi_sck,
    output wire [3:0] spi_sd_out, // quad SPI data SD3..SD0 to the pins
    output wire       spi_sd_oe,  // 1: drive SD0-SD3
    output wire [2:0] spi_cs_n
);

  // rst_n is registered in project.v, outside the scan chain, so it stays
  // inactive during scan test (rst_n pin held high).

  // ---------------------------------------------------------------------
  // CPU
  // ---------------------------------------------------------------------
  wire        mem_req, mem_we, mem_done, halted;
  wire [1:0]  mem_size;
  wire [31:0] mem_addr, mem_wdata, mem_rdata;

  rv_core #(.NUM_REGS(16)) cpu (
      .clk      (clk),
      .rst_n    (rst_n),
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

    if (!rst_n) begin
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
      .rst_n   (rst_n),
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
  // SPI memory (quad SPI)
  // ---------------------------------------------------------------------
  wire [31:0] spi_rdata;
  wire        spi_done;

  spi_mem spi (
      .clk     (clk),
      .rst_n   (rst_n),
      .req     (mem_req & !io_sel),
      .we      (mem_we),
      .size    (mem_size),
      .sel     (mem_addr[25:24]),
      .addr    (mem_addr[23:0]),
      .wdata   (mem_wdata),
      .rdata   (spi_rdata),
      .done    (spi_done),
      .spi_sck   (spi_sck),
      .spi_sd_out(spi_sd_out),
      .spi_sd_oe (spi_sd_oe),
      .spi_sd_in (spi_sd_in),
      .spi_cs_n  (spi_cs_n)
  );

  assign mem_done  = io_sel ? (mem_req & !uart_stall) : spi_done;
  assign mem_rdata = io_sel ? io_rdata : spi_rdata;

  assign uo = {gpio_out[7:5], uart_tx, gpio_out[3:0]};

  wire _unused = &{halted, gpio_out[4], mem_addr[30:26], mem_addr[1:0], 1'b0};

endmodule
