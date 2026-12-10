// alu64.sv -- OPENPIF integer ALU micro-benchmark (single cycle).
//
// Pre-RTL feasibility model: everything between the two flop banks is
// combinational (64-bit add/sub -> logic -> 6-stage barrel shifter ->
// compare -> 6:1 result mux).  No SRAM macros, no clock gating, no
// retiming-friendly register boundaries inside the block: this is the
// worst-case one-cycle ALU path we intend to run at 2 GHz.
`timescale 1ps/1ps

module alu64 (
    input  wire        clk,
    input  wire [63:0] a_i,
    input  wire [63:0] b_i,
    input  wire [3:0]  op_i,
    output reg  [63:0] y_o
);

    localparam [3:0] OP_ADD  = 4'd0,
                     OP_SUB  = 4'd1,
                     OP_AND  = 4'd2,
                     OP_OR   = 4'd3,
                     OP_XOR  = 4'd4,
                     OP_SLL  = 4'd5,
                     OP_SRL  = 4'd6,
                     OP_SRA  = 4'd7,
                     OP_SLT  = 4'd8,
                     OP_SLTU = 4'd9;

    // ---- adder / subtractor -------------------------------------------
    wire [63:0] b_add = (op_i == OP_SUB) ? ~b_i : b_i;
    wire        cin   = (op_i == OP_SUB);
    wire [63:0] sum   = a_i + b_add + {63'b0, cin};

    // ---- bitwise -------------------------------------------------------
    wire [63:0] and_r = a_i & b_i;
    wire [63:0] or_r  = a_i | b_i;
    wire [63:0] xor_r = a_i ^ b_i;

    // ---- variable shifter (6 stages of 64-bit 2:1 mux) ------------------
    wire [5:0]  shamt = b_i[5:0];
    wire [63:0] shl   = a_i << shamt;
    wire [63:0] shr   = a_i >> shamt;
    wire signed [63:0] asr = $signed(a_i) >>> shamt;
    wire [63:0] shift_r = (op_i == OP_SRA) ? asr :
                          (op_i == OP_SLL) ? shl : shr;

    // ---- compare -------------------------------------------------------
    wire cmp_lt = (op_i == OP_SLT) ? ($signed(a_i) < $signed(b_i))
                                   : (a_i < b_i);

    // ---- 6:1 result mux ------------------------------------------------
    // group 0: add/sub, 1: and, 2: or, 3: xor, 4: shift, 5: compare
    reg [2:0] grp;
    always @* begin
        case (op_i)
            OP_ADD, OP_SUB: grp = 3'd0;
            OP_AND:         grp = 3'd1;
            OP_OR:          grp = 3'd2;
            OP_XOR:         grp = 3'd3;
            OP_SLL, OP_SRL, OP_SRA: grp = 3'd4;
            default:        grp = 3'd5;   // SLT / SLTU
        endcase
    end

    reg [63:0] res;
    always @* begin
        case (grp)
            3'd0:    res = sum;
            3'd1:    res = and_r;
            3'd2:    res = or_r;
            3'd3:    res = xor_r;
            3'd4:    res = shift_r;
            default: res = {63'b0, cmp_lt};
        endcase
    end

    always @(posedge clk) begin
        y_o <= res;
    end

endmodule
