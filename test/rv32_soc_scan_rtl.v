// RTL stand-in for rv32_soc_scan (src/rv32_soc_scan.v, the scan-chained gate
// netlist) so the RTL tests run on the RTL. Simulation only: the scan ports are
// ignored and sout is 0, so test_scan_shift is skipped in RTL runs.
`default_nettype none

module rv32_soc_scan (
    input  wire       clk,
    input  wire       rst_n,
    input  wire [7:0] ui_in,
    input  wire [3:0] spi_sd_in,
    output wire [7:0] uo,
    output wire       spi_sck,
    output wire [3:0] spi_sd_out,
    output wire       spi_sd_oe,
    output wire [2:0] spi_cs_n,
    input  wire       test,
    input  wire       shift,
    input  wire       sin,
    output wire       sout,
    input  wire       tck
);
  rv32_soc soc (
      .clk(clk), .rst_n(rst_n), .ui_in(ui_in), .spi_sd_in(spi_sd_in), .uo(uo),
      .spi_sck(spi_sck), .spi_sd_out(spi_sd_out), .spi_sd_oe(spi_sd_oe),
      .spi_cs_n(spi_cs_n)
  );
  assign sout = 1'b0;
  wire _unused = &{test, shift, sin, tck, 1'b0};
endmodule
