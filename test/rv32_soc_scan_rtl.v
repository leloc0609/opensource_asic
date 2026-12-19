// RTL stand-in for rv32_soc_scan (src/rv32_soc_scan.v, the scan-chained gate
// netlist) so the RTL tests run on the RTL. Simulation only: the scan ports are
// ignored and sout is 0, so test_scan_shift is skipped in RTL runs.
`default_nettype none

module rv32_soc_scan (
    input  wire       clk,
    input  wire       rst_n,
    input  wire [7:0] ui_in,
    input  wire       spi_miso,
    output wire [7:0] uo,
    output wire       spi_sck,
    output wire       spi_mosi,
    output wire [2:0] spi_cs_n,
    output wire       bus_en,
    input  wire       test,
    input  wire       shift,
    input  wire       sin,
    output wire       sout,
    input  wire       tck
);
  rv32_soc soc (
      .clk(clk), .rst_n(rst_n), .ui_in(ui_in), .spi_miso(spi_miso), .uo(uo),
      .spi_sck(spi_sck), .spi_mosi(spi_mosi), .spi_cs_n(spi_cs_n), .bus_en(bus_en)
  );
  assign sout = 1'b0;
  wire _unused = &{test, shift, sin, tck, 1'b0};
endmodule
