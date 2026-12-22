# Restructure step for a LibreLane run (experiment, run 7). Input: a placed
# step folder at /r (odb + sdc); output: /o/tt_um_leloc0609_rv32.{odb,nl.v,pnl.v,def}.
# MARGIN (ns): setup margin repair_timing restores after restructure.
set P /pdk/sky130A/libs.ref/sky130_fd_sc_hd
set T /pdk/sky130A/libs.tech/openlane/sky130_fd_sc_hd
set top tt_um_leloc0609_rv32
define_corners ss tt ff
read_liberty -corner ss $P/lib/sky130_fd_sc_hd__ss_100C_1v60.lib
read_liberty -corner tt $P/lib/sky130_fd_sc_hd__tt_025C_1v80.lib
read_liberty -corner ff $P/lib/sky130_fd_sc_hd__ff_n40C_1v95.lib
read_db [glob /r/*.odb]
read_sdc [glob /r/*.sdc]
unset_propagated_clock [all_clocks]   ;# ideal clock before CTS, as LibreLane
set_wire_rc -signal -layer met2
set_wire_rc -clock -layer met3
# same don't-use list as LibreLane's place-and-route (PNR_EXCLUDED_CELL_FILE)
set ex {}
foreach l [split [read [open $T/drc_exclude.cells]] "\n"] { set l [string trim $l]; if {$l ne "" && ![string match "#*" $l]} { lappend ex $l } }
set_dont_use $ex
estimate_parasitics -placement
proc rep {tag} {
  puts "== $tag"
  report_design_area
  report_worst_slack -max
  report_worst_slack -min
  report_tns
}
rep before
# OpenROAD bug R1: restructure segfaults on cells without Liberty (taps, endcaps).
set ndel 0
foreach inst [[ord::get_db_block] getInsts] {
  if {[regexp {tapvpwrvgnd|decap} [[$inst getMaster] getName]]} { odb::dbInst_destroy $inst; incr ndel }
}
puts "removed $ndel tap/endcap cells"
file mkdir /o/abc
# Bug R3: ABC ignores set_dont_use; give it a Liberty without no_synth + drc_exclude cells
restructure -target area -slack_threshold 0 -liberty_file /w/tt_filtered.lib \
  -tielo_port sky130_fd_sc_hd__conb_1/LO -tiehi_port sky130_fd_sc_hd__conb_1/HI -work_dir /o/abc/
# put the taps and endcaps back exactly as LibreLane's TapEndcapInsertion does
tapcell -halo_width_x 10.0 -halo_width_y 10.0 -distance 13.0 -tapcell_master sky130_fd_sc_hd__tapvpwrvgnd_1 -endcap_master sky130_fd_sc_hd__decap_3
# full (not incremental) placement, same settings as LibreLane's OpenROAD.GlobalPlacement
set_routing_layers -signal met1-met4 -clock met1-met4
set_global_routing_layer_adjustment * 0.3
set_global_routing_layer_adjustment li1 0.99
global_placement -density $::env(DENSITY) -routability_driven -pad_right 0 -pad_left 0 -init_wirelength_coef 0.25
estimate_parasitics -placement
repair_design
repair_timing -setup -setup_margin $::env(MARGIN)
detailed_placement
check_placement
estimate_parasitics -placement
rep after
set n 0
foreach inst [[ord::get_db_block] getInsts] { if {[lsearch -glob $ex [[$inst getMaster] getName]] >= 0} { incr n } }
puts "cells from drc_exclude: $n"
write_db /o/$top.odb
write_verilog /o/$top.nl.v
write_verilog -include_pwr_gnd /o/$top.pnl.v
write_def /o/$top.def
