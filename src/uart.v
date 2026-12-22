/*
 * uart - minimal 8N1 UART (no FIFOs).
 *
 * Copyright (c) 2026 Le Loc
 * SPDX-License-Identifier: Apache-2.0
 *
 * div = clock cycles per bit (e.g. 30 MHz / 115200 baud = 260).
 * TX: pulse tx_start while !tx_busy to send tx_data (LSB first).
 * RX: rx_in must already be synchronised to clk. A received byte sets
 *     rx_valid; rx_clear clears it. A new byte overwrites an unread one.
 */

`default_nettype none

module uart (
    input  wire        clk,
    input  wire        rst_n,
    input  wire [15:0] div,

    input  wire        tx_start,
    input  wire [7:0]  tx_data,
    output wire        tx_busy,
    output reg         tx,

    input  wire        rx_in,
    input  wire        rx_clear,
    output reg  [7:0]  rx_data,
    output reg         rx_valid
);

  // ---------------------------------------------------------------------
  // Transmitter: start bit, 8 data bits, stop bit
  // ---------------------------------------------------------------------
  reg [8:0]  tx_sr;    // {stop, data[7:0]}, shifted out LSB first
  reg [3:0]  tx_bits;  // bit periods left, including the current one
  reg [15:0] tx_cnt;   // clocks left in the current bit period

  assign tx_busy = (tx_bits != 4'd0);

  always @(posedge clk) begin
    if (!rst_n) begin
      tx_bits <= 4'd0;
      tx      <= 1'b1;
    end else if (!tx_busy) begin
      tx <= 1'b1;
      if (tx_start) begin
        tx_sr   <= {1'b1, tx_data};
        tx      <= 1'b0;             // start bit
        tx_cnt  <= div - 16'd1;
        tx_bits <= 4'd10;
      end
    end else if (tx_cnt != 16'd0) begin
      tx_cnt <= tx_cnt - 16'd1;
    end else begin
      tx_cnt  <= div - 16'd1;
      tx_bits <= tx_bits - 4'd1;
      if (tx_bits == 4'd1) begin
        tx <= 1'b1;                  // stop bit finished: idle
      end else begin
        tx    <= tx_sr[0];
        tx_sr <= {1'b1, tx_sr[8:1]};
      end
    end
  end

  // ---------------------------------------------------------------------
  // Receiver: sample each bit in its middle
  // ---------------------------------------------------------------------
  reg [7:0]  rx_sr;
  reg [3:0]  rx_bits;  // 10: start, 9..2: data, 1: stop, 0: idle
  reg [15:0] rx_cnt;

  always @(posedge clk) begin
    if (!rst_n) begin
      rx_bits  <= 4'd0;
      rx_valid <= 1'b0;
      rx_cnt   <= 16'd0;   // not needed by the logic, but keeps X out of gate-level sims
    end else begin
      if (rx_clear) rx_valid <= 1'b0;

      if (rx_bits == 4'd0) begin
        if (!rx_in) begin            // falling edge: start bit begins
          rx_bits <= 4'd10;
          rx_cnt  <= {1'b0, div[15:1]};  // wait half a bit
        end
      end else if (rx_cnt != 16'd0) begin
        rx_cnt <= rx_cnt - 16'd1;
      end else begin
        rx_cnt  <= div - 16'd1;
        rx_bits <= rx_bits - 4'd1;
        if (rx_bits == 4'd10) begin
          if (rx_in) rx_bits <= 4'd0;    // glitch, not a start bit
        end else if (rx_bits == 4'd1) begin
          if (rx_in) begin               // valid stop bit
            rx_data  <= rx_sr;
            rx_valid <= 1'b1;
          end
        end else begin
          rx_sr <= {rx_in, rx_sr[7:1]};  // LSB first
        end
      end
    end
  end

endmodule
