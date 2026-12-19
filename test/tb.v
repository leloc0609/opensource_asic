`default_nettype none
`timescale 1ns / 1ps

/*
 * Testbench top for tt_um_leloc0609_rv32.
 *
 * The chip is connected, through its pins only, to models of the QSPI Pmod
 * memories (single-bit SPI, mode 0):
 *   CS0 uio[0] -> spi_mem_model flash   (read 0x03 only)
 *   CS1 uio[6] -> spi_mem_model psram_a (read 0x03 / write 0x02)
 *   CS2 uio[7] -> spi_mem_model psram_b
 * MOSI = uio[1], SCK = uio[3], MISO -> uio_in[2].
 * The models keep 64 KB each (address bits above 15 are ignored) and are
 * cleared to 0. cocotb fills them through tb.flash.mem[...] etc.
 * Because only pins are used, the same testbench works for the gate-level
 * netlist (GATES=yes).
 */
module tb ();

  initial begin
    $dumpfile("tb.fst");
    $dumpvars(0, tb);
    #1;
  end

  reg clk;
  reg rst_n;
  reg ena;
  reg [7:0] ui_in;
  wire [7:0] uio_in;
  wire [7:0] uo_out;
  wire [7:0] uio_out;
  wire [7:0] uio_oe;
`ifdef GL_TEST
  wire VPWR = 1'b1;
  wire VGND = 1'b0;
`endif

  tt_um_leloc0609_rv32 user_project (
`ifdef GL_TEST
      .VPWR(VPWR),
      .VGND(VGND),
`endif
      .ui_in  (ui_in),
      .uo_out (uo_out),
      .uio_in (uio_in),
      .uio_out(uio_out),
      .uio_oe (uio_oe),
      .ena    (ena),
      .clk    (clk),
      .rst_n  (rst_n)
  );

  // ---- SPI bus as seen on the Pmod (an undriven pin reads as 1: pull-up) ----
  wire cs0_n = uio_oe[0] ? uio_out[0] : 1'b1;
  wire cs1_n = uio_oe[6] ? uio_out[6] : 1'b1;
  wire cs2_n = uio_oe[7] ? uio_out[7] : 1'b1;
  wire mosi  = uio_oe[1] ? uio_out[1] : 1'b0;
  wire sck   = uio_oe[3] ? uio_out[3] : 1'b0;
  wire miso0, miso1, miso2;
  wire miso  = (!cs0_n & miso0) | (!cs1_n & miso1) | (!cs2_n & miso2);

  assign uio_in = {5'b0, miso, 2'b0};

  // UART pins, named for the waveform viewer
  wire uart_tx = uo_out[4];

  // cocotb pulses this at the start of every test: clears memories and counters
  reg clear_models = 1'b0;

  spi_mem_model #(.WRITABLE(0)) flash   (.clear(clear_models), .cs_n(cs0_n), .sck(sck), .mosi(mosi), .miso(miso0));
  spi_mem_model #(.WRITABLE(1)) psram_a (.clear(clear_models), .cs_n(cs1_n), .sck(sck), .mosi(mosi), .miso(miso1));
  spi_mem_model #(.WRITABLE(1)) psram_b (.clear(clear_models), .cs_n(cs2_n), .sck(sck), .mosi(mosi), .miso(miso2));

endmodule


/*
 * Behavioural SPI memory, mode 0: MOSI sampled on SCK rising, MISO changes on
 * SCK falling. Commands: 0x03 read, 0x02 write (if WRITABLE), 24-bit address,
 * sequential bytes. Counts protocol errors in `errors` (unknown command,
 * transfer not a whole number of bytes, write to a read-only device).
 */
module spi_mem_model #(
    parameter AW       = 16,
    parameter WRITABLE = 1
) (
    input  wire clear,
    input  wire cs_n,
    input  wire sck,
    input  wire mosi,
    output reg  miso
);

  reg [7:0]    mem [0:(1<<AW)-1];
  reg [31:0]   cmdaddr;
  reg [7:0]    shin;
  integer      bitn;
  integer      errors;
  integer      transfers;
  integer      i;
  reg          active;     // a transfer is in progress

  wire [7:0]    cmd  = cmdaddr[31:24];
  wire [AW-1:0] base = cmdaddr[AW-1:0];

  task reset_model;
    begin
      for (i = 0; i < (1<<AW); i = i + 1) mem[i] = 8'h00;
      errors = 0;
      transfers = 0;
      bitn = 0;
      active = 1'b0;
      miso = 1'b0;
    end
  endtask

  initial reset_model;
  always @(posedge clear) reset_model;

  always @(negedge cs_n) if (cs_n === 1'b0) begin
    bitn = 0;
    active = 1'b1;
    transfers = transfers + 1;
  end

  // A transfer must end after the command, the address and whole bytes.
  always @(posedge cs_n) if (active) begin
    active = 1'b0;
    if (bitn < 32 || ((bitn - 32) % 8) != 0) errors = errors + 1;
  end

  always @(posedge sck) if (active && !cs_n) begin
    if (bitn < 32) begin
      cmdaddr = {cmdaddr[30:0], mosi};
      if (bitn == 31 && !(cmdaddr[31:24] == 8'h03 ||
                          (cmdaddr[31:24] == 8'h02 && WRITABLE)))
        errors = errors + 1;
    end else if (cmd == 8'h02 && WRITABLE) begin
      shin = {shin[6:0], mosi};
      if ((bitn - 32) % 8 == 7) mem[(base + (bitn - 32) / 8) % (1<<AW)] = shin;
    end
    bitn = bitn + 1;
  end

  always @(negedge sck) if (active && !cs_n && bitn >= 32 && cmd == 8'h03) begin
    miso = mem[(base + (bitn - 32) / 8) % (1<<AW)][7 - (bitn - 32) % 8];
  end

endmodule
