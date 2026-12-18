/*
 * spi_mem - single-bit SPI (mode 0) controller for the TT QSPI Pmod.
 *
 * Copyright (c) 2026 Le Loc
 * SPDX-License-Identifier: Apache-2.0
 *
 * Each bus access becomes one SPI transaction:
 *   read : 0x03, addr[23:0], then 1/2/4 data bytes in   (lowest address first)
 *   write: 0x02, addr[23:0], then 1/2/4 data bytes out  (lowest address first)
 * Both commands are supported by common SPI NOR flash (read only) and by
 * SPI PSRAM such as the APS6404L. Writes to the flash (sel = 0) are ignored.
 *
 * SCK = clk / 2. MOSI changes while SCK is low; MISO is sampled at the end of
 * the SCK high phase, just before the falling edge.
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
    output wire        spi_mosi,
    input  wire        spi_miso,
    output reg  [2:0]  spi_cs_n
);

  localparam ST_IDLE = 2'd0;
  localparam ST_XFER = 2'd1;
  localparam ST_END  = 2'd2;

  reg [1:0]  state;
  reg [5:0]  bitcnt;
  reg [31:0] sr;

  wire ignore = we & (sel == 2'd0);  // flash is read only

  wire [5:0] last_bit = size[1] ? 6'd63 : (size[0] ? 6'd47 : 6'd39);

  assign spi_mosi = sr[31];
  assign done     = (state == ST_END) | ((state == ST_IDLE) & req & ignore);

  // Reassemble bytes (first received byte is the lowest address).
  assign rdata = size[1] ? {sr[7:0], sr[15:8], sr[23:16], sr[31:24]} :
                 size[0] ? {16'b0, sr[7:0], sr[15:8]} :
                           {24'b0, sr[7:0]};

  always @(posedge clk) begin
    if (!rst_n) begin
      state    <= ST_IDLE;
      spi_sck  <= 1'b0;
      spi_cs_n <= 3'b111;
    end else begin
      case (state)
        ST_IDLE: if (req && !ignore) begin
          sr       <= {(we ? 8'h02 : 8'h03), addr};
          bitcnt   <= 6'd0;
          spi_cs_n <= ~{sel[1], sel == 2'd1, sel == 2'd0};
          state    <= ST_XFER;
        end

        ST_XFER: begin
          spi_sck <= !spi_sck;
          if (spi_sck) begin
            // End of the SCK high phase: sample MISO, shift out next bit.
            sr     <= {sr[30:0], spi_miso};
            bitcnt <= bitcnt + 6'd1;
            if (bitcnt == 6'd31 && we) begin
              // Command and address sent: load the data, lowest byte first.
              sr <= {wdata[7:0], wdata[15:8], wdata[23:16], wdata[31:24]};
            end
            if (bitcnt == last_bit) begin
              spi_cs_n <= 3'b111;
              state    <= ST_END;
            end
          end
        end

        default: state <= ST_IDLE;  // ST_END: one cycle with done high
      endcase
    end
  end

endmodule
