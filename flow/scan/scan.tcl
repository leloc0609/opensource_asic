# Run 9 custom step: OpenROAD scan chain with port rewiring, plus run 8's
# restructure and full placement. Runs in the LibreLane image between
# detailed placement (step 34) and CTS, like flow/restructure/restructure.tcl.
#   /r  input step folder (odb + sdc)     /w  work dir (filtered Liberty)
#   /o  output: tt_um_leloc0609_rv32.{odb,nl.v,pnl.v,def}, restr.nl.v, chain.txt
# env: MARGIN (setup margin for repair_timing), DENSITY (global placement),
#      SLEW_MARGIN, CAP_MARGIN (repair_design margins in %, default 20),
#      STAGE 1 = restructure, writes /o/restr.odb; STAGE 2 = scan, rewiring and
#      placement on /o/restr.odb. Two processes: execute_dft_plan segfaults in
#      STA constant propagation when run in the same process after restructure.
set P /pdk/sky130A/libs.ref/sky130_fd_sc_hd
set T /pdk/sky130A/libs.tech/openlane/sky130_fd_sc_hd
set top tt_um_leloc0609_rv32
define_corners ss tt ff
read_liberty -corner ss $P/lib/sky130_fd_sc_hd__ss_100C_1v60.lib
read_liberty -corner tt $P/lib/sky130_fd_sc_hd__tt_025C_1v80.lib
read_liberty -corner ff $P/lib/sky130_fd_sc_hd__ff_n40C_1v95.lib
if {$::env(STAGE) == 1} { read_db [glob /r/*.odb] } else { read_db /o/restr.odb }
read_sdc [glob /r/*.sdc]
set block [ord::get_db_block]
proc rep {tag} { puts "== $tag"; report_design_area; report_worst_slack -max; report_worst_slack -min; report_tns }
proc die {msg} { puts "SCAN-ERROR: $msg"; exit 1 }
# timing setup; in stage 2 only after scan insertion: execute_dft_plan reads
# clocks from STA, and an STA graph built before scan_replace is stale (bug S2)
proc timing_setup {} {
  global T ex
  unset_propagated_clock [all_clocks]
  set_wire_rc -signal -layer met2
  set_wire_rc -clock -layer met3
  set ex {}
  foreach l [split [read [open $T/drc_exclude.cells]] "\n"] { set l [string trim $l]; if {$l ne "" && ![string match "#*" $l]} { lappend ex $l } }
  set_dont_use $ex
  estimate_parasitics -placement
}

if {$::env(STAGE) == 1} {
# ---------------- 1. restructure (as run 8) ----------------
timing_setup
rep before
set ndel 0
foreach inst [$block getInsts] {
  if {[regexp {tapvpwrvgnd|decap} [[$inst getMaster] getName]]} { odb::dbInst_destroy $inst; incr ndel }
}
puts "removed $ndel tap/endcap cells"
file mkdir /o/abc
restructure -target area -slack_threshold 0 -liberty_file /w/tt_filtered.lib \
  -tielo_port sky130_fd_sc_hd__conb_1/LO -tiehi_port sky130_fd_sc_hd__conb_1/HI -work_dir /o/abc/
rep restructured
write_verilog /o/restr.nl.v
write_db /o/restr.odb
exit 0

}

# ---------------- 2. scan insertion ----------------
proc driver_inst {netname} {
  set n [[ord::get_db_block] findNet $netname]
  if {$n eq "NULL"} { die "no net $netname" }
  foreach it [$n getITerms] { if {[$it isOutputSignal]} { return [$it getInst] } }
  die "net $netname has no driver"
}
# test_mode and rst_n_q stay out of the chain (dont_touch makes scan_replace skip them)
set tm [driver_inst test_mode]; set rq [driver_inst rst_n_q]
set_dont_touch [list [$tm getName] [$rq getName]]
set_dft_config -max_chains 1 -clock_mixing clock_mix
scan_replace
execute_dft_plan
unset_dont_touch [list [$tm getName] [$rq getName]]
foreach i [list $tm $rq] { if {[string match *sdf* [[$i getMaster] getName]]} { die "[$i getName] was scan-replaced" } }
report_dft_plan -verbose
timing_setup
rep "scan inserted"

# ---------------- 3. port rewiring ----------------
# OpenROAD adds ports scan_enable_0, scan_in_0, scan_out_0; the TT pinout is
# fixed, so the chain is moved onto the existing pins and the ports deleted.
set db [ord::get_db]
proc bterm {name} {
  set bt [[ord::get_db_block] findBTerm $name]
  if {$bt eq "NULL"} { die "no port $name" }
  return $bt
}
proc qnet {inst} { return [[$inst findITerm Q] getNet] }
proc is_buf {inst} { return [regexp {__(buf|clkbuf)_} [[$inst getMaster] getName]] }
# sinks of a net, looking through buffers (input-port buffers from repair_design)
proc sinks {net} {
  set out {}
  foreach it [$net getITerms] {
    if {![$it isInputSignal]} continue
    set i [$it getInst]
    if {[is_buf $i]} {
      set o [[$i findITerm X] getNet]
      if {$o ne "NULL"} { set out [concat $out [sinks $o]] }
    } else { lappend out $it }
  }
  return $out
}

# 3a. scan enable = test_mode AND ui_in[6], on the 829 SCE pins
set bt [bterm scan_enable_0]; set se [$bt getNet]
odb::dbBTerm_destroy $bt
set and [odb::dbInst_create $block [$db findMaster sky130_fd_sc_hd__and2_1] scan_shift_and]
[$and findITerm A] connect [qnet $tm]
[$and findITerm B] connect [[bterm ui_in\[6\]] getNet]
[$and findITerm X] connect $se
$se rename scan_shift
puts "scan enable: and2 -> [llength [$se getITerms]] pins"

# 3b. scan in = ui_in[5]
set bt [bterm scan_in_0]; set si [$bt getNet]
set first [lindex [$si getITerms] 0]
$first disconnect
odb::dbBTerm_destroy $bt; odb::dbNet_destroy $si
$first connect [[bterm ui_in\[5\]] getNet]
puts "scan in: ui_in\[5\] -> [[$first getInst] getName]/SCD"

# write_verilog in this process still lists the deleted ports (stale STA
# network): use the netlists LibreLane writes from the odb, not this one.
# 3c. scan out: the uo_out[7] multiplexer's placeholder input (uio_in[0])
#     moves onto the last chain flip-flop's Q
set bt [bterm scan_out_0]; set so [$bt getNet]
odb::dbBTerm_destroy $bt
set ph [sinks [[bterm uio_in\[0\]] getNet]]
if {[llength $ph] != 1} { die "uio_in\[0\] has [llength $ph] sinks, expected 1" }
set ph [lindex $ph 0]
puts "scan out: [[$ph getInst] getName]/[[$ph getMTerm] getName] ([[[$ph getInst] getMaster] getName]) moves from [[$ph getNet] getName] to [$so getName]"
$ph disconnect
$ph connect $so
# remove buffers left without loads on the old uio_in[0] path
set again 1
while {$again} {
  set again 0
  foreach i [$block getInsts] {
    if {![is_buf $i]} continue
    set o [[$i findITerm X] getNet]
    if {$o eq "NULL" || ([llength [$o getITerms]] == 1 && [llength [$o getBTerms]] == 0)} {
      puts "  removed dangling [$i getName]"; odb::dbInst_destroy $i
      if {$o ne "NULL"} { odb::dbNet_destroy $o }
      set again 1
    }
  }
}
foreach p {scan_enable_0 scan_in_0 scan_out_0} { if {[$block findBTerm $p] ne "NULL"} { die "port $p still there" } }
foreach n {scan_enable_0 scan_in_0 scan_out_0} {
  set net [$block findNet $n]
  if {$net ne "NULL" && [llength [$net getITerms]] == 0} { odb::dbNet_destroy $net }
}
puts "ports: [llength [$block getBTerms]]"
# The scan chain record that execute_dft_plan stores in the odb still points
# at the deleted ports; the DEF writer (SCANCHAINS) then crashes. Point it at
# the pins the chain now uses.
proc fix_scan_chain_record {} {
  set b [ord::get_db_block]
  foreach c [[$b getDft] getScanChains] {
    $c setScanIn  [$b findBTerm ui_in\[5\]]
    $c setScanOut [$b findBTerm uo_out\[7\]]
    $c setScanEnable [[$b findInst scan_shift_and] findITerm X]
    puts "scan chain record [$c getName]: in ui_in\[5\], out uo_out\[7\], enable scan_shift_and/X"
  }
}
fix_scan_chain_record


# ---------------- 4. place again (as run 8) ----------------
tapcell -halo_width_x 10.0 -halo_width_y 10.0 -distance 13.0 -tapcell_master sky130_fd_sc_hd__tapvpwrvgnd_1 -endcap_master sky130_fd_sc_hd__decap_3
set_routing_layers -signal met1-met4 -clock met1-met4
set_global_routing_layer_adjustment * 0.3
set_global_routing_layer_adjustment li1 0.99
global_placement -density $::env(DENSITY) -routability_driven -pad_right 0 -pad_left 0 -init_wirelength_coef 0.25
estimate_parasitics -placement
# no delay cells as fanout buffers (bug S6): repair_design picked 619
# clkdlybuf4s25_1, 1.1-2.3 ns each in the slow corner, and run 9 failed setup
# by 2.09 ns. They stay available to LibreLane's hold repair after CTS.
# No size-1 buffers either (run 9c): with the delay cells banned it picked 606
# buf_1 (0.08 pF limit in the slow corner); on run 9b's worst path 17 of them
# took 19.7 of 29.6 ns, with edges up to 2.0 ns against the 0.75 ns limit.
set_dont_use [concat $ex {sky130_fd_sc_hd__clkdlybuf4s* sky130_fd_sc_hd__dlygate* sky130_fd_sc_hd__dlymetal* sky130_fd_sc_hd__dlyb* sky130_fd_sc_hd__buf_1 sky130_fd_sc_hd__clkbuf_1}]
# slew and capacitance margins as LibreLane's own repair_design
# (DESIGN_REPAIR_MAX_SLEW_PCT / _CAP_PCT, default 20 %); without them (runs 9b,
# 9c) the repair met the limits only for the placement estimate, and routed
# wires left 521 slew violations in run 9c
set slew_m [expr {[info exists ::env(SLEW_MARGIN)] ? $::env(SLEW_MARGIN) : 20}]
set cap_m [expr {[info exists ::env(CAP_MARGIN)] ? $::env(CAP_MARGIN) : 20}]
repair_design -slew_margin $slew_m -cap_margin $cap_m
repair_timing -setup -setup_margin $::env(MARGIN)
detailed_placement
check_placement
estimate_parasitics -placement
rep after
set n 0
foreach inst [$block getInsts] { if {[lsearch -glob $ex [[$inst getMaster] getName]] >= 0} { incr n } }
puts "cells from drc_exclude: $n"
# power pins of the cells created here (restructure, scan_shift_and, buffers),
# as LibreLane's SetPowerConnections step does; without them the powered
# netlist (pnl.v) simulates as X
add_global_connection -net VPWR -pin_pattern {^VPWR$} -power
add_global_connection -net VPWR -pin_pattern {^VPB$}
add_global_connection -net VGND -pin_pattern {^VGND$} -ground
add_global_connection -net VGND -pin_pattern {^VNB$}
global_connect
write_db /o/$top.odb
write_verilog /o/$top.nl.v
write_verilog -include_pwr_gnd /o/$top.pnl.v
write_def /o/$top.def
