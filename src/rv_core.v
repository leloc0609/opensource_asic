/*
 * rv_core - a small multi-cycle RV32I / RV32E integer core.
 *
 * Copyright (c) 2026 Le Loc
 * SPDX-License-Identifier: Apache-2.0
 *
 * Design goals: smallest reasonable area for Tiny Tapeout, easy to verify.
 *   - One shared 32-bit adder (ALU, branch compare, address and target calc).
 *   - Single-port register file. rs1 is read in the last FETCH cycle, using
 *     the rs1 field of the incoming instruction (mem_rdata), so only rs2
 *     needs a cycle of its own.
 *   - Shifts are done 1 bit per cycle.
 *   - Byte-addressed memory bus with a size field (1/2/4 bytes). The memory
 *     side handles any alignment, so misaligned accesses simply work.
 *
 * Implemented: LUI AUIPC JAL JALR BEQ BNE BLT BGE BLTU BGEU LB LH LW LBU LHU
 *              SB SH SW ADDI SLTI SLTIU XORI ORI ANDI SLLI SRLI SRAI
 *              ADD SUB SLL SLT SLTU XOR SRL SRA OR AND
 *   FENCE      : executes as a NOP.
 *   ECALL/EBREAK (any SYSTEM opcode): the core halts until reset.
 *   Unknown opcodes execute as NOPs. There are no CSRs, interrupts or traps.
 *
 * NUM_REGS = 16 gives an RV32E register file (x0-x15); register numbers
 * x16-x31 then alias x0-x15. NUM_REGS = 32 gives the full RV32I file.
 */

`default_nettype none

module rv_core #(
    parameter NUM_REGS = 16
) (
    input  wire        clk,
    input  wire        rst_n,

    // Memory bus. mem_req stays high, with all other outputs stable, until
    // mem_done is seen high for one cycle.
    output wire        mem_req,
    output wire        mem_we,
    output wire [1:0]  mem_size,   // 0: byte, 1: halfword, 2: word
    output wire [31:0] mem_addr,
    output wire [31:0] mem_wdata,
    input  wire [31:0] mem_rdata,  // right-aligned read data
    input  wire        mem_done,

    output wire        halted
);

  localparam RB = (NUM_REGS == 32) ? 5 : 4;  // register index width

  // ---------------------------------------------------------------------
  // State machine
  // ---------------------------------------------------------------------
  localparam S_FETCH  = 3'd0;  // also reads rs1 when the instruction arrives
  localparam S_RS2    = 3'd1;
  localparam S_EXEC   = 3'd2;
  localparam S_SHIFT  = 3'd3;
  localparam S_BRANCH = 3'd4;
  localparam S_MEM    = 3'd5;
  localparam S_HALT   = 3'd6;

  reg [2:0]  state;
  reg [31:0] pc;
  reg [31:0] ir;
  reg [31:0] a;      // rs1 value; then memory address or shift register
  reg [31:0] b;      // rs2 value; store data
  reg [4:0]  cnt;    // remaining shift steps

  // ---------------------------------------------------------------------
  // Decode
  // ---------------------------------------------------------------------
  wire [4:0] opcode = ir[6:2];
  wire [2:0] funct3 = ir[14:12];

  localparam OP_LOAD   = 5'b00000;
  localparam OP_OPIMM  = 5'b00100;
  localparam OP_AUIPC  = 5'b00101;
  localparam OP_STORE  = 5'b01000;
  localparam OP_OP     = 5'b01100;
  localparam OP_LUI    = 5'b01101;
  localparam OP_BRANCH = 5'b11000;
  localparam OP_JALR   = 5'b11001;
  localparam OP_JAL    = 5'b11011;
  localparam OP_SYSTEM = 5'b11100;

  wire is_load   = (opcode == OP_LOAD);
  wire is_opimm  = (opcode == OP_OPIMM);
  wire is_auipc  = (opcode == OP_AUIPC);
  wire is_store  = (opcode == OP_STORE);
  wire is_op     = (opcode == OP_OP);
  wire is_lui    = (opcode == OP_LUI);
  wire is_branch = (opcode == OP_BRANCH);
  wire is_jalr   = (opcode == OP_JALR);
  wire is_jal    = (opcode == OP_JAL);
  wire is_system = (opcode == OP_SYSTEM);
  wire is_alu    = is_op | is_opimm;
  wire is_shift  = is_alu & (funct3[1:0] == 2'b01);  // SLL(I), SRL(I), SRA(I)

  wire [31:0] imm_i = {{20{ir[31]}}, ir[31:20]};
  wire [31:0] imm_s = {{20{ir[31]}}, ir[31:25], ir[11:7]};
  wire [31:0] imm_b = {{20{ir[31]}}, ir[7], ir[30:25], ir[11:8], 1'b0};
  wire [31:0] imm_u = {ir[31:12], 12'b0};
  wire [31:0] imm_j = {{12{ir[31]}}, ir[19:12], ir[20], ir[30:21], 1'b0};

  reg [31:0] imm;
  always @(*) begin
    if (is_store)              imm = imm_s;
    else if (is_branch)        imm = imm_b;
    else if (is_lui | is_auipc) imm = imm_u;
    else if (is_jal)           imm = imm_j;
    else                       imm = imm_i;
  end

  // ---------------------------------------------------------------------
  // Register file (single read port, single write port)
  //   FETCH: read address = rs1 field of the instruction arriving on
  //          mem_rdata, so A is loaded in the same cycle as IR.
  //   other: read address = rs2 field of IR.
  // ---------------------------------------------------------------------
  reg  [31:0] regs [1:NUM_REGS-1];
  wire [RB-1:0] rf_raddr = (state == S_FETCH) ? mem_rdata[15+RB-1:15] : ir[20+RB-1:20];
  wire [31:0] rf_rdata = (rf_raddr == 0) ? 32'b0 : regs[rf_raddr];
  wire [RB-1:0] rf_waddr = ir[7+RB-1:7];
  reg         rf_we;
  reg  [31:0] rf_wdata;

  always @(posedge clk) begin
    if (rf_we && rf_waddr != 0) regs[rf_waddr] <= rf_wdata;
  end

  // ---------------------------------------------------------------------
  // ALU: one shared adder
  // ---------------------------------------------------------------------
  wire alu_pc  = (state == S_BRANCH) | is_auipc | is_jal;   // operand A = pc
  wire alu_imm = (state == S_BRANCH) | !(is_op | is_branch); // operand B = imm
  wire alu_sub = (state == S_EXEC) &
                 (is_branch |
                  (is_alu & (funct3 == 3'b010 || funct3 == 3'b011)) |
                  (is_op & funct3 == 3'b000 & ir[30]));

  wire [31:0] op_a = alu_pc ? pc : a;
  wire [31:0] op_b = alu_imm ? imm : b;
  wire [32:0] sum  = {1'b0, op_a} + {1'b0, op_b ^ {32{alu_sub}}} + {32'b0, alu_sub};

  wire        ltu  = !sum[32];
  wire        lt   = (op_a[31] != op_b[31]) ? op_a[31] : sum[31];
  wire        eq   = (sum[31:0] == 32'b0);

  reg [31:0] alu_res;
  always @(*) begin
    case (funct3)
      3'b010:  alu_res = {31'b0, lt};
      3'b011:  alu_res = {31'b0, ltu};
      3'b100:  alu_res = op_a ^ op_b;
      3'b110:  alu_res = op_a | op_b;
      3'b111:  alu_res = op_a & op_b;
      default: alu_res = sum[31:0];
    endcase
  end

  reg take;  // branch condition
  always @(*) begin
    case (funct3)
      3'b000:  take = eq;     // BEQ
      3'b001:  take = !eq;    // BNE
      3'b100:  take = lt;     // BLT
      3'b101:  take = !lt;    // BGE
      3'b110:  take = ltu;    // BLTU
      3'b111:  take = !ltu;   // BGEU
      default: take = 1'b0;
    endcase
  end

  wire [31:0] pc_plus4 = pc + 32'd4;

  // ---------------------------------------------------------------------
  // Load data extension
  // ---------------------------------------------------------------------
  wire        load_signed = !funct3[2];
  reg  [31:0] load_data;
  always @(*) begin
    case (funct3[1:0])
      2'b00:   load_data = {{24{load_signed & mem_rdata[7]}}, mem_rdata[7:0]};
      2'b01:   load_data = {{16{load_signed & mem_rdata[15]}}, mem_rdata[15:0]};
      default: load_data = mem_rdata;
    endcase
  end

  // ---------------------------------------------------------------------
  // Memory bus
  // ---------------------------------------------------------------------
  assign mem_req   = (state == S_FETCH) | (state == S_MEM);
  assign mem_we    = (state == S_MEM) & is_store;
  assign mem_size  = (state == S_FETCH) ? 2'd2 : funct3[1:0];
  assign mem_addr  = (state == S_FETCH) ? pc : a;
  assign mem_wdata = b;
  assign halted    = (state == S_HALT);

  // ---------------------------------------------------------------------
  // Register write-back (combinational select)
  // ---------------------------------------------------------------------
  always @(*) begin
    rf_we    = 1'b0;
    rf_wdata = alu_res;
    case (state)
      S_EXEC: begin
        if (is_lui) begin
          rf_we = 1'b1; rf_wdata = imm;
        end else if (is_auipc) begin
          rf_we = 1'b1; rf_wdata = sum[31:0];
        end else if (is_jal | is_jalr) begin
          rf_we = 1'b1; rf_wdata = pc_plus4;
        end else if (is_alu & !is_shift) begin
          rf_we = 1'b1; rf_wdata = alu_res;
        end
      end
      S_SHIFT: begin
        rf_we = (cnt == 5'd0); rf_wdata = a;
      end
      S_MEM: begin
        rf_we = mem_done & is_load; rf_wdata = load_data;
      end
      default: ;
    endcase
  end

  // ---------------------------------------------------------------------
  // Sequencer
  // ---------------------------------------------------------------------
  always @(posedge clk) begin
    if (!rst_n) begin
      state <= S_FETCH;
      pc    <= 32'b0;
    end else begin
      case (state)
        S_FETCH: if (mem_done) begin
          ir    <= mem_rdata;
          a     <= rf_rdata;   // rs1, addressed by mem_rdata[19:15]
          state <= S_RS2;
        end

        S_RS2: begin
          b     <= rf_rdata;
          state <= S_EXEC;
        end

        S_EXEC: begin
          state <= S_FETCH;
          pc    <= pc_plus4;
          if (is_jal) begin
            pc <= sum[31:0];
          end else if (is_jalr) begin
            pc <= {sum[31:1], 1'b0};
          end else if (is_branch) begin
            if (take) begin
              pc    <= pc;
              state <= S_BRANCH;
            end
          end else if (is_load | is_store) begin
            a     <= sum[31:0];
            pc    <= pc;
            state <= S_MEM;
          end else if (is_shift) begin
            cnt   <= op_b[4:0];
            pc    <= pc;
            state <= S_SHIFT;
          end else if (is_system) begin
            pc    <= pc;
            state <= S_HALT;
          end
        end

        S_SHIFT: begin
          if (cnt == 5'd0) begin
            pc    <= pc_plus4;
            state <= S_FETCH;
          end else begin
            cnt <= cnt - 5'd1;
            if (funct3[2]) a <= {ir[30] & a[31], a[31:1]};  // SRL / SRA
            else           a <= {a[30:0], 1'b0};             // SLL
          end
        end

        S_BRANCH: begin
          pc    <= sum[31:0];
          state <= S_FETCH;
        end

        S_MEM: if (mem_done) begin
          pc    <= pc_plus4;
          state <= S_FETCH;
        end

        default: ;  // S_HALT (and unused code 7): stay here until reset
      endcase
    end
  end

  wire _unused = &{ir[1:0], 1'b0};  // compressed-instruction bits are not checked

endmodule
