// Empty blackbox for Fault 0.10.0: `fault chain` emits "read_verilog -sv -lib"
// with no file when no -B models are given, which makes Yosys fail.
module fault_dummy_bb (input a, output y);
endmodule
