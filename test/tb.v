`default_nettype none
`timescale 1ns / 1ps

/*
 * Testbench top for tt_um_leloc0609_rv32.
 *
 * The chip is connected, through its pins only, to models of the QSPI Pmod
 * memories (quad SPI, mode 0):
 *   CS0 uio[0] -> spi_mem_model flash   (50h, 31h 02h, quad read EBh)
 *   CS1 uio[6] -> spi_mem_model psram_a (quad read EBh / quad write 38h)
 *   CS2 uio[7] -> spi_mem_model psram_b
 * SCK = uio[3], SD0..SD3 = uio[1], uio[2], uio[4], uio[5] (bidirectional).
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
  wire sck   = uio_oe[3] ? uio_out[3] : 1'b0;
  wire       host_oe = uio_oe[1];
  wire [3:0] host_dq = {uio_out[5], uio_out[4], uio_out[2], uio_out[1]};
  wire [3:0] dq0, dq1, dq2;
  wire       oe0, oe1, oe2;
  // SD3..SD0 on the wires: the chip, else the selected memory, else pull-ups
  wire [3:0] sd = host_oe ? host_dq : oe0 ? dq0 : oe1 ? dq1 : oe2 ? dq2 : 4'b1111;

  assign uio_in = {2'b0, sd[3], sd[2], 1'b0, sd[1], sd[0], 1'b0};

  // UART pins, named for the waveform viewer
  wire uart_tx = uo_out[4];

  // cocotb pulses this at the start of every test: clears memories and counters
  reg clear_models = 1'b0;

  spi_mem_model #(.FLASH(1)) flash   (.clear(clear_models), .cs_n(cs0_n), .sck(sck), .host_oe(host_oe), .host_dq(host_dq), .dq(dq0), .dq_oe(oe0));
  spi_mem_model #(.FLASH(0)) psram_a (.clear(clear_models), .cs_n(cs1_n), .sck(sck), .host_oe(host_oe), .host_dq(host_dq), .dq(dq1), .dq_oe(oe1));
  spi_mem_model #(.FLASH(0)) psram_b (.clear(clear_models), .cs_n(cs2_n), .sck(sck), .host_oe(host_oe), .host_dq(host_dq), .dq(dq2), .dq_oe(oe2));

endmodule


/*
 * Behavioural quad SPI memory, mode 0: inputs sampled on SCK rising, outputs
 * change on SCK falling. The command is one bit per SCK on SD0; address and
 * data are four bits per SCK on SD3..SD0, high nibble first, sequential bytes.
 *   EBh  quad read: addr (6 SCK), mode (2), dummy (4), data. Flash: needs QE.
 *   38h  quad write: addr (6 SCK), data                     (PSRAM only)
 *   50h  write enable for the volatile status register      (flash only)
 *   31h  write status register 2; bit 1 is QE               (flash only)
 * The flash powers up with QE = 0 and ignores EBh until the chip sets it.
 * Counts protocol errors in `errors`: unknown command, wrong length, a read
 * without QE, the continuous-read mode byte (Ax), the chip not driving while
 * it should, and contention (chip and memory driving SD at the same time).
 */
module spi_mem_model #(
    parameter AW    = 16,
    parameter FLASH = 0
) (
    input  wire       clear,
    input  wire       cs_n,
    input  wire       sck,
    input  wire       host_oe,
    input  wire [3:0] host_dq,
    output reg  [3:0] dq,
    output reg        dq_oe
);

  reg [7:0]    mem [0:(1<<AW)-1];
  reg [7:0]    cmd, sr2, mode, wbyte;
  reg [23:0]   addr;
  reg          qe, vwe;
  reg          active;     // a transfer is in progress
  integer      n;          // SCK rising edges in this transfer
  integer      errors;
  integer      transfers;
  integer      i;

  wire [AW-1:0] base = addr[AW-1:0];

  task reset_model;
    begin
      for (i = 0; i < (1<<AW); i = i + 1) mem[i] = 8'h00;
      errors = 0;
      transfers = 0;
      n = 0;
      active = 1'b0;
      qe = 1'b0;
      vwe = 1'b0;
      dq = 4'b0;
      dq_oe = 1'b0;
    end
  endtask

  initial reset_model;
  always @(posedge clear) reset_model;

  always @(negedge cs_n) if (cs_n === 1'b0) begin
    n = 0;
    cmd = 8'h00;
    active = 1'b1;
    transfers = transfers + 1;
  end

  // End of a transfer: check the length, apply status-register writes.
  always @(posedge cs_n) if (active) begin
    active = 1'b0;
    dq_oe = 1'b0;
    case (cmd)
      8'h50: if (n == 8) vwe = 1'b1; else errors = errors + 1;
      8'h31: begin
        if (n != 16) errors = errors + 1;
        else if (vwe) qe = sr2[1];
        vwe = 1'b0;
      end
      8'hEB: if (n < 22 || (n - 20) % 2 != 0) errors = errors + 1;
      8'h38: if (n < 16 || (n - 14) % 2 != 0) errors = errors + 1;
      default: ;  // already counted when the command arrived
    endcase
  end

  always @(posedge sck) if (active && !cs_n) begin
    if (dq_oe && host_oe) errors = errors + 1;  // contention
    // inputs the memory reads now must be driven by the chip
    if (host_oe !== 1'b1 && !(cmd == 8'hEB && n >= 14)) errors = errors + 1;
    if (n < 8) begin
      cmd = {cmd[6:0], host_dq[0]};
      if (n == 7 && !(FLASH ? (cmd == 8'h50 || cmd == 8'h31 || cmd == 8'hEB)
                            : (cmd == 8'hEB || cmd == 8'h38)))
        errors = errors + 1;
      if (n == 7 && FLASH && cmd == 8'hEB && !qe) errors = errors + 1;
    end else if (cmd == 8'h31) begin
      sr2 = {sr2[6:0], host_dq[0]};
    end else if ((cmd == 8'hEB || cmd == 8'h38) && n < 14) begin
      addr = {addr[19:0], host_dq};
    end else if (cmd == 8'hEB && n < 16) begin
      mode = {mode[3:0], host_dq};
      if (n == 15 && FLASH && mode[5:4] == 2'b10) errors = errors + 1;
    end else if (cmd == 8'h38) begin
      wbyte = {wbyte[3:0], host_dq};
      if ((n - 14) % 2 == 1) mem[(base + (n - 14) / 2) % (1<<AW)] = wbyte;
    end
    n = n + 1;
  end

  // Read data: first nibble on the falling edge that ends the last dummy SCK.
  always @(negedge sck) if (active && !cs_n) begin
    if (dq_oe && host_oe) errors = errors + 1;  // contention
    if (cmd == 8'hEB && n >= 20 && !(FLASH && !qe)) begin
      dq = (n % 2 == 0) ? mem[(base + (n - 20) / 2) % (1<<AW)][7:4]
                        : mem[(base + (n - 20) / 2) % (1<<AW)][3:0];
      dq_oe = 1'b1;
    end
  end

endmodule
