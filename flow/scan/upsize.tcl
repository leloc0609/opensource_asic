# Upsize given cells in a placed design (run 9e): the drivers of the nets that
# still broke the 0.75 ns slew limit after routing in run 9d. Runs on step 34's
# database (after scan.tcl), so LibreLane can resume from the clock tree.
#   /r  input step folder (odb + sdc)   /w  upsize.txt: "<instance> <new master>" per line
#   /o  output: tt_um_leloc0609_rv32.{odb,def}; write_netlists.tcl writes the netlists
set P /pdk/sky130A/libs.ref/sky130_fd_sc_hd
set top tt_um_leloc0609_rv32
define_corners ss tt ff
read_liberty -corner ss $P/lib/sky130_fd_sc_hd__ss_100C_1v60.lib
read_liberty -corner tt $P/lib/sky130_fd_sc_hd__tt_025C_1v80.lib
read_liberty -corner ff $P/lib/sky130_fd_sc_hd__ff_n40C_1v95.lib
read_db [glob /r/*.odb]
read_sdc [glob /r/*.sdc]
set_wire_rc -signal -layer met2
set_wire_rc -clock -layer met3
estimate_parasitics -placement
puts "== before"; report_design_area; report_worst_slack -max; report_check_types -max_slew -max_capacitance

set n 0
foreach line [split [read [open /w/upsize.txt]] "\n"] {
  if {[string trim $line] eq ""} continue
  lassign $line inst master
  set i [get_cells $inst]
  if {$i eq ""} { puts "UPSIZE-ERROR: no instance $inst"; exit 1 }
  replace_cell $i $master
  incr n
}
puts "upsized $n cells"
# the bigger cells overlap their neighbours until legalised
detailed_placement
check_placement
estimate_parasitics -placement
puts "== after"; report_design_area; report_worst_slack -max; report_check_types -max_slew -max_capacitance

write_db /o/$top.odb
write_def /o/$top.def
