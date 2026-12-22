# Rewrite the netlists of scan.tcl's output from its database, in a fresh
# OpenROAD process (bug S4): netlists written in the same process as the port
# rewiring still list the deleted ports scan_enable_0, scan_in_0, scan_out_0.
#   docker run ... -v OUTDIR:/o ghcr.io/librelane/librelane:3.0.17 \
#     openroad -no_init -exit /s/write_netlists.tcl
read_db /o/tt_um_leloc0609_rv32.odb
write_verilog /o/tt_um_leloc0609_rv32.nl.v
write_verilog -include_pwr_gnd /o/tt_um_leloc0609_rv32.pnl.v
