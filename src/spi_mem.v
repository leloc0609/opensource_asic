/*
 * spi_mem - quad SPI (mode 0) controller for the TT QSPI Pmod.
 *
 * Copyright (c) 2026 Le Loc
 * SPDX-License-Identifier: Apache-2.0
 *
 * Each bus access becomes one SPI transaction. The command goes out on SD0
 * one bit per SCK; address and data use SD0-SD3, four bits per SCK (SD3 is
 * the most significant bit of each nibble, the high nibble goes first):
 *   read : EBh (8 SCK), addr[23:0] (6), mode FFh (2), dummy (4), data (2/byte)
 *   write: 38h (8 SCK), addr[23:0] (6), data (2/byte)        (PSRAM only)
 * Bytes go lowest address first. EBh is the quad I/O read of W25Q flash and
 * of APS6404L PSRAM (where mode + dummy are its 6 wait cycles); the mode byte
 * FFh keeps the flash out of continuous-read mode. 38h is the PSRAM's quad
 * write. Writes to the flash (sel = 0) are ignored.
 *
 * Boot: after reset, before the first access, the flash gets 50h (write
 * enable for the volatile status register) and then 31h 02h, which sets the
 * Quad Enable bit (QE, status register 2 bit 1). Both go out on SD0 only.
 *
 * SCK = clk / 2. Outputs change while SCK is low; inputs are sampled at the
 * end of the SCK high phase, just before the falling edge. spi_sd_oe drives
 * SD0-SD3 from the start of a transaction until the end of the mode byte
 * (reads) or the end of the transaction (writes); SD2/SD3 are held high
 * during the single-bit command, as WP#/HOLD# before QE is set.
 *
 * A transfer of N SCK cycles takes 2 + 2N clocks from req to done:
 *   read  of n bytes: N = 20 + 2n  (word: 58 clocks)
 *   write of n bytes: N = 14 + 2n  (word: 46 clocks)
 *
 * The requester must hold req, we, size, sel, addr and wdata stable until done.
 */

`default_nettype none

module spi_mem (
    input  wire        clk,
    input  wire        rst_n,

    input  wire        req,
    input  wire        we,
    input  wire [1:0]  size,     // 0: 1 byte, 1: 2 bytes, 2/3: 4 bytes
    input  wire [1:0]  sel,      // 0: flash (CS0), 1: RAM A (CS1), 2/3: RAM B (CS2)
    input  wire [23:0] addr,
    input  wire [31:0] wdata,
    output wire [31:0] rdata,    // right-aligned, lowest address in bits [7:0]
    output wire        done,

    output reg         spi_sck,
    output wire [3:0]  spi_sd_out,  // SD3..SD0
    output reg         spi_sd_oe,   // 1: drive SD0-SD3
    input  wire [3:0]  spi_sd_in,
    output reg  [2:0]  spi_cs_n
);

  localparam ST_IDLE = 2'd0;
  localparam ST_XFER = 2'd1;
  localparam ST_END  = 2'd2;

  reg [1:0]  state;
  reg [1:0]  boot;     // 0: send 50h, 1: send 31h 02h, 2: ready
  reg        xboot;    // the current transfer is a boot command
  reg        xwe;      // the current transfer is a write
  reg [4:0]  cnt;      // SCK cycles completed
  reg [4:0]  last;     // index of the last SCK cycle
  reg [31:0] sr;

  wire ready  = boot[1];
  wire ignore = we & (sel == 2'd0);  // flash is read only
  wire quad   = !xboot & (cnt >= 5'd8);

  // data SCK cycles: 2 per byte
  wire [4:0] data_sck = size[1] ? 5'd8 : (size[0] ? 5'd4 : 5'd2);

  assign spi_sd_out = quad ? sr[31:28] : {2'b11, 1'b1, sr[31]};
  assign done = ((state == ST_END) & !xboot) |
                ((state == ST_IDLE) & ready & req & ignore);

  // Reassemble bytes (first received byte is the lowest address).
  assign rdata = size[1] ? {sr[7:0], sr[15:8], sr[23:16], sr[31:24]} :
                 size[0] ? {16'b0, sr[7:0], sr[15:8]} :
                           {24'b0, sr[7:0]};

  always @(posedge clk) begin
    if (!rst_n) begin
      state     <= ST_IDLE;
      boot      <= 2'd0;
      spi_sck   <= 1'b0;
      spi_sd_oe <= 1'b0;
      spi_cs_n  <= 3'b111;
    end else begin
      case (state)
        ST_IDLE: if (!ready) begin
          // boot command to the flash, single-bit
          xboot     <= 1'b1;
          xwe       <= 1'b1;
          sr        <= boot[0] ? {8'h31, 8'h02, 16'hFFFF} : {8'h50, 24'hFF_FFFF};
          last      <= boot[0] ? 5'd15 : 5'd7;
          boot      <= boot + 2'd1;
          cnt       <= 5'd0;
          spi_cs_n  <= 3'b110;
          spi_sd_oe <= 1'b1;
          state     <= ST_XFER;
        end else if (req && !ignore) begin
          xboot     <= 1'b0;
          xwe       <= we;
          sr        <= {(we ? 8'h38 : 8'hEB), addr};
          last      <= (we ? 5'd13 : 5'd19) + data_sck;
          cnt       <= 5'd0;
          spi_cs_n  <= ~{sel[1], sel == 2'd1, sel == 2'd0};
          spi_sd_oe <= 1'b1;
          state     <= ST_XFER;
        end

        ST_XFER: begin
          spi_sck <= !spi_sck;
          if (spi_sck) begin
            // End of the SCK high phase: sample, shift out the next bits.
            sr  <= quad ? {sr[27:0], spi_sd_in} : {sr[30:0], 1'b1};
            cnt <= cnt + 5'd1;
            if (!xboot && xwe && cnt == 5'd13)
              // Command and address sent: load the data, lowest byte first.
              sr <= {wdata[7:0], wdata[15:8], wdata[23:16], wdata[31:24]};
            if (!xboot && !xwe && cnt == 5'd15)
              spi_sd_oe <= 1'b0;  // mode byte sent: the memory drives next
            if (cnt == last) begin
              spi_cs_n <= 3'b111;
              state    <= ST_END;
            end
          end
        end

        default: begin  // ST_END: one cycle, done high for bus accesses
          spi_sd_oe <= 1'b0;
          state     <= ST_IDLE;
        end
      endcase
    end
  end

endmodule
