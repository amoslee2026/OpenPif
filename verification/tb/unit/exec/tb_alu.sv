// tb_alu.sv — 整数 ALU 单元 TB（定向边界 + 确定性随机扫描）
//
// 覆盖
//   - 全部 58 个微操作（编码 0..57，与 types_pkg 的 UOP_ALU_* 逐值相同）：
//       * RV64I：ADD/SUB/AND/OR/XOR/SLL/SRL/SRA/SLT/SLTU/LUI/AUIPC、
//         ADDW/SUBW/SLLW/SRLW/SRAW；
//       * Zba：SH1ADD/SH2ADD/SH3ADD/ADD_UW/SLLI_UW/SH*ADD_UW；
//       * Zbb：ANDN/ORN/XNOR/MIN/MAX/MINU/MAXU/ZEXT_H/SEXT_B/SEXT_H、
//         CPOP/CPOPW/CTZ/CTZW/CLZ/CLZW/REV8/ORC_B/ROL/ROLW/ROR/RORW；
//       * Zbs：BSET/BCLR/BINV/BEXT；
//       * Zicond：CZERO_EQZ/CZERO_NEZ；
//       * XTheadBs：REV8W（I-101，低 32 位字节逆序 + 符号扩展）、
//         FF0/EXT/EXTU/TSTNBZ（I-115，位段提取含空位段与 64 位全宽边界）；
//   - 边界值：0、1、-1、INT64_MIN/MAX、进位链 0x7FFF…+1、借位链 0x8000…-1；
//   - 移位量 0/1/31/32/63/64/65 与 *W 的 5 位回绕（sh=32 → sh=0）；
//   - 符号扩展：ADDW/SUBW/SLLW/SRLW/SRAW 一律符号扩展（SRLW 不是零扩展）；
//   - 位计数：cpop/ctz/clz 的 0（→64/32）、全 1、bit0/bit63、*W 高半屏蔽；
//   - 旋转：rol/ror/rolw/rorw 的 sh=0、sh=XLEN 回绕、符号扩展；
//   - LUI/AUIPC 的立即数来自 B 口、AUIPC 的 pc 零扩展到 64 位；
//   - 200 组确定性随机操作数 × 58 个微操作（xorshift，固定种子），逐拍比对。
//
// 判据：TB alu: PASS n, FAIL 0。
`timescale 1ns/1ps
module tb_alu;
  import openpif_params_pkg::*;
  import openpif_exec_pkg::*;

  int checks = 0;
  int errors = 0;

  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin
      errors++;
      $display("FAIL %s", nm);
    end
  endtask

  // ---- DUT ---------------------------------------------------------------
  alu_op_e         op_i;
  logic [63:0]     a_i, b_i, result_o;
  logic [VA_W-1:0] pc_i;

  openpif_alu dut (
      .op_i     (op_i),
      .a_i      (a_i),
      .b_i      (b_i),
      .pc_i     (pc_i),
      .result_o (result_o)
  );

  // ---- 参考模型（按 RISC-V 语义独立书写）---------------------------------
  // 位计数用显式逐位扫描，不依赖 DUT 的 popcount 网络写法。
  function automatic logic [63:0] f_pop(input logic [63:0] v, input bit word);
    logic [63:0] n;
    n = 64'd0;
    for (int i = 0; i < (word ? 32 : 64); i++) n += {63'd0, v[i]};
    return n;
  endfunction

  function automatic logic [63:0] f_ctz(input logic [63:0] v, input bit word);
    for (int i = 0; i < (word ? 32 : 64); i++)
      if (v[i]) return 64'(i);
    return word ? 64'd32 : 64'd64;
  endfunction

  function automatic logic [63:0] f_clz(input logic [63:0] v, input bit word);
    for (int i = (word ? 31 : 63); i >= 0; i--)
      if (v[i]) return 64'(word ? 31 - i : 63 - i);
    return word ? 64'd32 : 64'd64;
  endfunction

  function automatic logic [63:0] f_rol(input logic [63:0] v, input logic [5:0] s);
    return (s == 6'd0) ? v : ((v << s) | (v >> (64 - s)));
  endfunction

  function automatic logic [63:0] f_ror(input logic [63:0] v, input logic [5:0] s);
    return (s == 6'd0) ? v : ((v >> s) | (v << (64 - s)));
  endfunction

  function automatic logic [31:0] f_rolw(input logic [31:0] v, input logic [4:0] s);
    return (s == 5'd0) ? v : ((v << s) | (v >> (32 - s)));
  endfunction

  function automatic logic [31:0] f_rorw(input logic [31:0] v, input logic [4:0] s);
    return (s == 5'd0) ? v : ((v >> s) | (v << (32 - s)));
  endfunction

  // XTheadBs：从 bit63 起连续 1 的个数（全 1 → 64）
  function automatic logic [63:0] f_ff0(input logic [63:0] v);
    for (int i = 63; i >= 0; i--)
      if (!v[i]) return 64'(63 - i);
    return 64'd64;
  endfunction

  // XTheadBs 位段提取：rs1[hi:lo]，sgn=1 符号扩展、0 零扩展；hi<lo → 0
  function automatic logic [63:0] f_ext(input logic [63:0] v,
                                        input logic [5:0] hi, input logic [5:0] lo,
                                        input bit sgn);
    logic [63:0] f;
    logic [6:0]  up;
    if (hi < lo) return 64'd0;
    f  = v >> lo;
    up = 7'd64 - ({1'b0, hi} + 7'd1 - {1'b0, lo});
    f  = f << up;
    if (sgn) return $signed(f) >>> up;   // 注意：不能用 ?:（两分支类型不同会退化成无符号）
    return f >> up;
  endfunction

  function automatic logic [63:0] ref_alu(input alu_op_e op,
                                          input logic [63:0] a,
                                          input logic [63:0] b,
                                          input logic [VA_W-1:0] pc);
    logic [63:0] r;
    logic [31:0] w;
    logic [63:0] a32;
    logic [63:0] bm;
    logic [63:0] rev8;
    r   = 64'd0;
    w   = 32'd0;
    a32 = {32'd0, a[31:0]};
    bm  = 64'd1 << b[5:0];
    rev8 = {a[7:0], a[15:8], a[23:16], a[31:24],
            a[39:32], a[47:40], a[55:48], a[63:56]};
    case (op)
      ALU_ADD:   r = a + b;
      ALU_SUB:   r = a - b;
      ALU_SLL:   r = a << b[5:0];
      ALU_SRL:   r = a >> b[5:0];
      ALU_SRA:   r = $signed(a) >>> b[5:0];
      ALU_AND:   r = a & b;
      ALU_OR:    r = a | b;
      ALU_XOR:   r = a ^ b;
      ALU_SLT:   r = ($signed(a) < $signed(b)) ? 64'd1 : 64'd0;
      ALU_SLTU:  r = (a < b) ? 64'd1 : 64'd0;
      ALU_LUI:   r = b;
      ALU_AUIPC: r = {{(64 - VA_W) {1'b0}}, pc} + b;
      ALU_ADDW: begin
        w = a[31:0] + b[31:0];
        r = {{32{w[31]}}, w};
      end
      ALU_SUBW: begin
        w = a[31:0] - b[31:0];
        r = {{32{w[31]}}, w};
      end
      ALU_SLLW: begin
        w = a[31:0] << b[4:0];
        r = {{32{w[31]}}, w};
      end
      ALU_SRLW: begin
        w = a[31:0] >> b[4:0];
        r = {{32{w[31]}}, w};
      end
      ALU_SRAW: begin
        w = $signed(a[31:0]) >>> b[4:0];
        r = {{32{w[31]}}, w};
      end

      // ---- Zba ------------------------------------------------------------
      ALU_SH1ADD:    r = (a << 1) + b;
      ALU_SH2ADD:    r = (a << 2) + b;
      ALU_SH3ADD:    r = (a << 3) + b;
      ALU_ADD_UW:    r = a32 + b;
      ALU_SLLI_UW:   r = a32 << b[5:0];
      ALU_SH1ADD_UW: r = (a32 << 1) + b;
      ALU_SH2ADD_UW: r = (a32 << 2) + b;
      ALU_SH3ADD_UW: r = (a32 << 3) + b;

      // ---- Zbb 逻辑 / 最值 / 扩展 ------------------------------------------
      ALU_ANDN:   r = a & ~b;
      ALU_ORN:    r = a | ~b;
      ALU_XNOR:   r = ~(a ^ b);
      ALU_MIN:    r = ($signed(a) < $signed(b)) ? a : b;
      ALU_MAX:    r = ($signed(a) > $signed(b)) ? a : b;
      ALU_MINU:   r = (a < b) ? a : b;
      ALU_MAXU:   r = (a > b) ? a : b;
      ALU_ZEXT_H: r = {48'd0, a[15:0]};
      ALU_SEXT_B: r = {{56{a[7]}}, a[7:0]};
      ALU_SEXT_H: r = {{48{a[15]}}, a[15:0]};

      // ---- Zbb 位计数 -------------------------------------------------------
      ALU_CPOP:  r = f_pop(a, 1'b0);
      ALU_CPOPW: r = f_pop(a, 1'b1);
      ALU_CTZ:   r = f_ctz(a, 1'b0);
      ALU_CTZW:  r = f_ctz(a, 1'b1);
      ALU_CLZ:   r = f_clz(a, 1'b0);
      ALU_CLZW:  r = f_clz(a, 1'b1);

      // ---- Zbb 字节序 / 旋转 ------------------------------------------------
      ALU_REV8: r = rev8;
      // XTheadBs `revw`：低 32 位字节逆序 + sign-extend（isa.md §1.3 口径）
      ALU_REV8W: begin
        w = {a[7:0], a[15:8], a[23:16], a[31:24]};
        r = {{32{w[31]}}, w};
      end
      // XTheadBs 其余 4 条（I-115）
      ALU_FF0:    r = f_ff0(a);
      ALU_EXT:    r = f_ext(a, b[11:6], b[5:0], 1'b1);
      ALU_EXTU:   r = f_ext(a, b[11:6], b[5:0], 1'b0);
      ALU_TSTNBZ: begin
        for (int i = 0; i < 8; i++)
          r[i*8 +: 8] = (a[i*8 +: 8] == 8'd0) ? 8'hFF : 8'h00;
      end
      ALU_ORC_B: begin
        for (int i = 0; i < 8; i++)
          r[i*8 +: 8] = (a[i*8 +: 8] != 8'd0) ? 8'hFF : 8'h00;
      end
      ALU_ROL:  r = f_rol(a, b[5:0]);
      ALU_ROR:  r = f_ror(a, b[5:0]);
      ALU_ROLW: begin
        w = f_rolw(a[31:0], b[4:0]);
        r = {{32{w[31]}}, w};
      end
      ALU_RORW: begin
        w = f_rorw(a[31:0], b[4:0]);
        r = {{32{w[31]}}, w};
      end

      // ---- Zbs 单比特 -------------------------------------------------------
      ALU_BSET: r = a | bm;
      ALU_BCLR: r = a & ~bm;
      ALU_BINV: r = a ^ bm;
      ALU_BEXT: r = (a >> b[5:0]) & 64'd1;

      // ---- Zicond -----------------------------------------------------------
      ALU_CZERO_EQZ: r = (b == 64'd0) ? 64'd0 : a;
      ALU_CZERO_NEZ: r = (b == 64'd0) ? a : 64'd0;

      default:   r = 64'd0;
    endcase
    return r;
  endfunction

  // ---- 单次比对 ----------------------------------------------------------
  task automatic run_alu(input alu_op_e op, input logic [63:0] a,
                         input logic [63:0] b, input logic [VA_W-1:0] pc,
                         input string nm);
    logic [63:0] exp;
    op_i = op;
    a_i  = a;
    b_i  = b;
    pc_i = pc;
    #0.2;
    exp = ref_alu(op, a, b, pc);
    chk(result_o == exp,
        $sformatf("%s op=%0d a=%016h b=%016h pc=%h got=%016h exp=%016h",
                  nm, op, a, b, pc, result_o, exp));
  endtask

  // 带**显式架构期望值**的比对：参考模型与 DUT 若两边一起错（同一处误解规范），
  // 只有显式期望值能抓住，故 *W 语义点必须走本任务。
  task automatic run_alu_exp(input alu_op_e op, input logic [63:0] a,
                             input logic [63:0] b, input logic [VA_W-1:0] pc,
                             input logic [63:0] exp, input string nm);
    logic [63:0] rmod;
    op_i = op;
    a_i  = a;
    b_i  = b;
    pc_i = pc;
    #0.2;
    rmod = ref_alu(op, a, b, pc);
    chk(result_o == exp && rmod == exp,
        $sformatf("%s op=%0d a=%016h b=%016h got=%016h exp=%016h ref=%016h",
                  nm, op, a, b, result_o, exp, rmod));
  endtask

  // ---- 确定性随机源 ------------------------------------------------------
  logic [63:0] rng = 64'h243F_6A88_85A3_08D3;
  function automatic logic [63:0] rnd();
    rng = rng ^ (rng << 13);
    rng = rng ^ (rng >> 7);
    rng = rng ^ (rng << 17);
    return rng;
  endfunction

  localparam logic [63:0] ZERO  = 64'h0000_0000_0000_0000;
  localparam logic [63:0] ONE   = 64'h0000_0000_0000_0001;
  localparam logic [63:0] NEG1  = 64'hFFFF_FFFF_FFFF_FFFF;
  localparam logic [63:0] IMAX  = 64'h7FFF_FFFF_FFFF_FFFF;
  localparam logic [63:0] IMIN  = 64'h8000_0000_0000_0000;

  // alu_op_e 的编码 0..57 与 types_pkg 的 UOP_ALU_* 逐值相同，故可直接按序号
  // 遍历全部 58 个微操作做随机扫描（新增编码不需改本表）。
  localparam int N_ALL_OPS = 58;
  alu_op_e all_ops [0:N_ALL_OPS-1];
  logic [63:0]     ra, rb;
  logic [VA_W-1:0] rpc;

  initial begin
    op_i = ALU_ADD;
    a_i  = '0;
    b_i  = '0;
    pc_i = '0;

    for (int k = 0; k < N_ALL_OPS; k++) all_ops[k] = alu_op_e'(k);

    // ---- A1 加减：边界与进位/借位链 -------------------------------------
    run_alu(ALU_ADD, ZERO,  ZERO,  '0, "A1 add 0+0");
    run_alu(ALU_ADD, ONE,   NEG1,  '0, "A1 add 1+-1 wrap");
    run_alu(ALU_ADD, IMAX,  ONE,   '0, "A1 add overflow to IMIN");
    run_alu(ALU_ADD, IMIN,  NEG1,  '0, "A1 add IMIN-1 -> IMAX");
    run_alu(ALU_ADD, 64'h0000_0000_FFFF_FFFF, ONE, '0, "A1 add 32-bit carry");
    run_alu(ALU_SUB, ZERO,  ONE,   '0, "A1 sub 0-1 -> -1");
    run_alu(ALU_SUB, IMIN,  ONE,   '0, "A1 sub IMIN-1 -> IMAX");
    run_alu(ALU_SUB, IMAX,  NEG1,  '0, "A1 sub IMAX+1 wrap");
    run_alu(ALU_SUB, 64'h0000_0001_0000_0000, ONE, '0, "A1 sub borrow chain");

    // ---- A2 逻辑 ---------------------------------------------------------
    run_alu(ALU_AND, NEG1, 64'h00FF_00FF_00FF_00FF, '0, "A2 and");
    run_alu(ALU_OR,  IMIN, 64'h0000_0000_0000_00FF, '0, "A2 or");
    run_alu(ALU_XOR, NEG1, NEG1, '0, "A2 xor all ones");
    run_alu(ALU_XOR, IMIN, IMAX, '0, "A2 xor sign bits");

    // ---- A3 逻辑/算术移位：5/6 位回绕与边界 ------------------------------
    run_alu(ALU_SLL, ONE,  64'd0,  '0, "A3 sll 0");
    run_alu(ALU_SLL, ONE,  64'd63, '0, "A3 sll 63");
    run_alu(ALU_SLL, ONE,  64'd64, '0, "A3 sll 64 wraps to 0");
    run_alu(ALU_SLL, NEG1, 64'd1,  '0, "A3 sll all ones");
    run_alu(ALU_SRL, NEG1, 64'd1,  '0, "A3 srl logical");
    run_alu(ALU_SRL, NEG1, 64'd63, '0, "A3 srl 63");
    run_alu(ALU_SRL, NEG1, 64'd65, '0, "A3 srl 65 wraps to 1");
    run_alu(ALU_SRA, NEG1, 64'd1,  '0, "A3 sra arithmetic");
    run_alu(ALU_SRA, IMIN, 64'd63, '0, "A3 sra IMIN 63");
    run_alu(ALU_SRA, IMIN, 64'd0,  '0, "A3 sra 0");

    // ---- A4 比较：有符号/无符号分界 --------------------------------------
    run_alu(ALU_SLT,  NEG1, ONE,   '0, "A4 slt -1<1");
    run_alu(ALU_SLT,  IMAX, IMIN,  '0, "A4 slt IMAX<IMIN false");
    run_alu(ALU_SLT,  IMIN, IMAX,  '0, "A4 slt IMIN<IMAX");
    run_alu(ALU_SLTU, NEG1, ONE,   '0, "A4 sltu -1<1 false");
    run_alu(ALU_SLTU, ZERO, ONE,   '0, "A4 sltu 0<1");
    run_alu(ALU_SLT,  NEG1, NEG1,  '0, "A4 slt equal false");

    // ---- A5 LUI / AUIPC --------------------------------------------------
    run_alu(ALU_LUI,   ZERO, 64'h0000_0000_1234_5000, '0, "A5 lui zero-extended imm");
    run_alu(ALU_LUI,   ZERO, 64'hFFFF_FFFF_FFFF_F000, '0, "A5 lui sign-extended imm");
    run_alu(ALU_AUIPC, ZERO, 64'h0000_0000_0000_1000,
            39'h8000_0000, "A5 auipc pc+imm");
    run_alu(ALU_AUIPC, ZERO, 64'h0000_0000_0000_0200,
            39'h7F_FFFF_FF00, "A5 auipc carries above VA_W");
    run_alu(ALU_AUIPC, ZERO, 64'hFFFF_FFFF_FFFF_F000,
            39'h40, "A5 auipc negative imm");

    // ---- A6 字操作：符号/零扩展 ------------------------------------------
    run_alu(ALU_ADDW, 64'h0000_0000_7FFF_FFFF, ONE, '0, "A6 addw overflow sext");
    run_alu(ALU_ADDW, 64'h8000_0000_8000_0000, 64'h8000_0000_8000_0000,
            '0, "A6 addw ignores high halves");
    run_alu(ALU_SUBW, 64'h0000_0000_8000_0000, ONE, '0, "A6 subw -> 0x7FFF_FFFF");
    run_alu(ALU_SUBW, 64'h0000_0000_0000_0000, ONE, '0, "A6 subw -> -1 sext");
    run_alu(ALU_SLLW, 64'hFFFF_FFFF_FFFF_FFFF, 64'd31, '0, "A6 sllw 31 -> 0x8000_0000");
    run_alu(ALU_SLLW, 64'h0000_0000_0000_0001, 64'd32, '0, "A6 sllw 32 wraps to 0");
    run_alu_exp(ALU_SRLW, 64'hFFFF_FFFF_8000_0000, 64'd4, '0,
                64'h0000_0000_0800_0000, "A6 srlw sh=4");
    run_alu_exp(ALU_SRLW, 64'hFFFF_FFFF_8000_0000, 64'd0, '0,
                64'hFFFF_FFFF_8000_0000, "A6 srlw sh=0 sign-extends");
    run_alu_exp(ALU_SRLW, 64'h0000_0000_FFFF_FFFF, 64'd31, '0,
                64'h0000_0000_0000_0001, "A6 srlw sh=31");
    run_alu(ALU_SRAW, 64'hFFFF_FFFF_8000_0000, 64'd4, '0, "A6 sraw sign-extends");
    run_alu(ALU_SRAW, 64'h0000_0000_7FFF_FFFF, 64'd31, '0, "A6 sraw positive");

    // ---- B1 Zba：移位加 / 无符号字 ---------------------------------------
    run_alu(ALU_SH1ADD, 64'h8000_0000_0000_0001, ONE, '0, "B1 sh1add carry out");
    run_alu(ALU_SH2ADD, 64'h4000_0000_0000_0000, ONE, '0, "B1 sh2add bit62->64 wrap");
    run_alu(ALU_SH3ADD, 64'h2000_0000_0000_0001, NEG1, '0, "B1 sh3add -1");
    run_alu(ALU_SH1ADD, ZERO, NEG1, '0, "B1 sh1add 0+(-1)");
    run_alu(ALU_ADD_UW, NEG1, ONE, '0, "B1 add.uw ignores high half");
    run_alu(ALU_ADD_UW, 64'hFFFF_FFFF_8000_0000, ZERO, '0, "B1 add.uw zero-extends");
    run_alu(ALU_SLLI_UW, 64'hFFFF_FFFF_0000_0001, 64'd63, '0, "B1 slli.uw bit0->63");
    run_alu(ALU_SLLI_UW, NEG1, 64'd0, '0, "B1 slli.uw zext no shift");
    run_alu(ALU_SH1ADD_UW, 64'hFFFF_FFFF_8000_0000, ONE, '0, "B1 sh1add.uw");
    run_alu(ALU_SH2ADD_UW, 64'hFFFF_FFFF_4000_0000, ZERO, '0, "B1 sh2add.uw");
    run_alu(ALU_SH3ADD_UW, 64'hFFFF_FFFF_2000_0000, ZERO, '0, "B1 sh3add.uw");

    // ---- B2 Zbb 逻辑 ------------------------------------------------------
    run_alu(ALU_ANDN, NEG1, ONE, '0, "B2 andn -1 & ~1");
    run_alu(ALU_ANDN, IMAX, IMIN, '0, "B2 andn sign bits");
    run_alu(ALU_ORN,  ZERO, ZERO, '0, "B2 orn 0|~0");
    run_alu(ALU_XNOR, ZERO, NEG1, '0, "B2 xnor 0,~0");

    // ---- B3 Zbb 最值：有符号/无符号分界 ----------------------------------
    run_alu(ALU_MIN,  NEG1, ONE,  '0, "B3 min -1,1");
    run_alu(ALU_MAX,  NEG1, ONE,  '0, "B3 max -1,1");
    run_alu(ALU_MINU, NEG1, ONE,  '0, "B3 minu -1u,1");
    run_alu(ALU_MAXU, NEG1, ONE,  '0, "B3 maxu -1u,1");
    run_alu(ALU_MIN,  IMIN, IMAX, '0, "B3 min IMIN,IMAX");
    run_alu(ALU_MAX,  IMIN, IMAX, '0, "B3 max IMIN,IMAX");
    run_alu(ALU_MIN,  ONE,  ONE,  '0, "B3 min equal");
    run_alu(ALU_MAXU, ZERO, ZERO, '0, "B3 maxu equal");

    // ---- B4 Zbb 扩展 ------------------------------------------------------
    run_alu(ALU_SEXT_B, 64'h0000_0000_0000_0080, '0, '0, "B4 sext.b -128");
    run_alu(ALU_SEXT_B, 64'hFFFF_FFFF_FFFF_FF7F, '0, '0, "B4 sext.b +127");
    run_alu(ALU_SEXT_H, 64'h0000_0000_0000_8000, '0, '0, "B4 sext.h -32768");
    run_alu(ALU_SEXT_H, 64'hFFFF_FFFF_FFFF_7FFF, '0, '0, "B4 sext.h +32767");
    run_alu(ALU_ZEXT_H, 64'hFFFF_FFFF_FFFF_8000, '0, '0, "B4 zext.h");

    // ---- B5 Zbb 位计数：0 / 全 1 / 单比特边界 ----------------------------
    run_alu(ALU_CPOP,  ZERO, '0, '0, "B5 cpop 0");
    run_alu(ALU_CPOP,  NEG1, '0, '0, "B5 cpop all ones");
    run_alu(ALU_CPOP,  IMIN | ONE, '0, '0, "B5 cpop two bits");
    run_alu(ALU_CPOPW, NEG1, '0, '0, "B5 cpopw all ones -> 32");
    run_alu(ALU_CPOPW, 64'hFFFF_FFFF_0000_0000, '0, '0, "B5 cpopw high half ignored");
    run_alu(ALU_CPOPW, 64'h0000_0000_8000_0001, '0, '0, "B5 cpopw two bits");
    run_alu(ALU_CTZ,   ZERO, '0, '0, "B5 ctz 0 -> 64");
    run_alu(ALU_CTZ,   IMIN, '0, '0, "B5 ctz bit63 -> 63");
    run_alu(ALU_CTZ,   ONE,  '0, '0, "B5 ctz bit0 -> 0");
    run_alu(ALU_CTZW,  64'hFFFF_FFFF_0000_0000, '0, '0, "B5 ctzw 0 -> 32");
    run_alu(ALU_CTZW,  64'hFFFF_FFFF_FFFF_F000, '0, '0, "B5 ctzw 12");
    run_alu(ALU_CLZ,   ZERO, '0, '0, "B5 clz 0 -> 64");
    run_alu(ALU_CLZ,   ONE,  '0, '0, "B5 clz 1 -> 63");
    run_alu(ALU_CLZ,   IMIN, '0, '0, "B5 clz bit63 -> 0");
    run_alu(ALU_CLZW,  64'h0000_0000_0000_0000, '0, '0, "B5 clzw 0 -> 32");
    run_alu(ALU_CLZW,  64'h0000_0000_8000_0000, '0, '0, "B5 clzw bit31 -> 0");
    run_alu(ALU_CLZW,  64'hFFFF_FFFF_0000_0001, '0, '0, "B5 clzw 1 -> 31");

    // ---- B6 Zbb 字节序 / 旋转 --------------------------------------------
    run_alu(ALU_REV8, 64'h0123_4567_89AB_CDEF, '0, '0, "B6 rev8");
    run_alu(ALU_REV8, ZERO, '0, '0, "B6 rev8 0");
    run_alu(ALU_REV8, NEG1, '0, '0, "B6 rev8 all ones");
    // XTheadBs revw（I-101）：低 32 位字节逆序，高 32 位必须符号扩展
    run_alu_exp(ALU_REV8W, 64'h0123_4567_0123_4567, '0, '0,
                64'h0000_0000_6745_2301, "B6 revw 0x67452301 (sext 正)");
    run_alu_exp(ALU_REV8W, 64'hDEAD_BEEF_0000_0080, '0, '0,
                64'hFFFF_FFFF_8000_0000, "B6 revw 0x80 -> 0x80000000 sext 负");
    run_alu_exp(ALU_REV8W, ZERO, '0, '0, 64'h0, "B6 revw 0");
    run_alu_exp(ALU_REV8W, NEG1, '0, '0, NEG1, "B6 revw all ones");
    run_alu(ALU_ORC_B, 64'h0100_0002_FF00_0080, '0, '0, "B6 orc.b mixed bytes");
    run_alu(ALU_ORC_B, ZERO, '0, '0, "B6 orc.b 0");

    // ---- B7 XTheadBs 其余 4 条（I-115，显式架构期望值）-------------------
    // ff0：从 bit63 起连续 1 的个数（全 1 → 64、bit63=0 → 0）
    run_alu_exp(ALU_FF0, NEG1, '0, '0, 64'd64, "B7 ff0 all ones -> 64");
    run_alu_exp(ALU_FF0, ZERO, '0, '0, 64'd0, "B7 ff0 0 -> 0");
    run_alu_exp(ALU_FF0, 64'hFF00_0000_0000_0000, '0, '0, 64'd8, "B7 ff0 8 个 1");
    run_alu_exp(ALU_FF0, 64'h8000_0000_0000_0000, '0, '0, 64'd1, "B7 ff0 仅 bit63");
    run_alu_exp(ALU_FF0, 64'h7FFF_FFFF_FFFF_FFFF, '0, '0, 64'd0, "B7 ff0 bit63=0");
    // ext/extu：B 口 = {imm1[5:0], imm2[5:0]}
    //   hi=lo=0 → 1 bit；hi=5,lo=3 → 3 bit；hi=63,lo=0 → 全 64 bit；hi<lo → 0
    run_alu_exp(ALU_EXT, 64'h0000_0000_0000_0001, 64'h00, '0,
                NEG1, "B7 ext [0:0] 符号扩展");
    run_alu_exp(ALU_EXT, 64'h0000_0000_0000_0028, 64'h05 << 6 | 64'h03, '0,
                64'hFFFF_FFFF_FFFF_FFFD, "B7 ext [5:3]=101 -> -3");
    run_alu_exp(ALU_EXT, 64'hFFFF_0123_4567_89AB, 64'h3F << 6, '0,
                64'hFFFF_0123_4567_89AB, "B7 ext [63:0] 全宽");
    run_alu_exp(ALU_EXT, 64'hFFFF_FFFF_FFFF_FFFF, 64'h03 << 6 | 64'h05, '0,
                64'd0, "B7 ext 空位段 hi<lo -> 0");
    run_alu_exp(ALU_EXTU, 64'h0000_0000_0000_0028, 64'h05 << 6 | 64'h03, '0,
                64'd5, "B7 extu [5:3]=101 -> 5");
    run_alu_exp(ALU_EXTU, 64'hFFFF_FFFF_FFFF_8000, 64'h0F << 6 | 64'h0C, '0,
                64'd8, "B7 extu [15:12]");
    run_alu_exp(ALU_EXTU, 64'hFFFF_FFFF_FFFF_FFFF, 64'h03 << 6 | 64'h05, '0,
                64'd0, "B7 extu 空位段 hi<lo -> 0");
    run_alu_exp(ALU_EXTU, NEG1, 64'h3F << 6, '0, 64'hFFFF_FFFF_FFFF_FFFF,
                "B7 extu [63:0] 全宽");
    // tstnbz：逐字节「源字节为 0 → 0xff，否则 0x00」
    run_alu_exp(ALU_TSTNBZ, 64'h0000_0000_0000_0000, '0, '0,
                64'hFFFF_FFFF_FFFF_FFFF, "B7 tstnbz 全 0 字节");
    run_alu_exp(ALU_TSTNBZ, 64'h0100_0002_FF00_0080, '0, '0,
                64'h00FF_FF00_00FF_FF00, "B7 tstnbz 混合字节");
    run_alu_exp(ALU_TSTNBZ, NEG1, '0, '0, 64'd0, "B7 tstnbz 无 0 字节");
    // ---- B8 XTheadBa `addsl` 的组合口径（decode: A←rs2, B←rs1）-------------
    // addsl rd,rs1,rs2,imm2 = rs1 + (rs2 << imm2)。ALU 侧 SH*ADD = (A<<N)+B，
    // 所以 decode 把 A 口接 rs2、B 口接 rs1；imm2=0 退化为 ALU_ADD。
    // 这里按 rs2=5、rs1=7 的取法锁定四条口径（改 decode 的对调就会在这里炸）。
    run_alu_exp(ALU_ADD,    64'd5, 64'd7, '0, 64'd12, "B8 addsl imm2=0 → ADD (5+7)");
    run_alu_exp(ALU_SH1ADD, 64'd5, 64'd7, '0, 64'd17, "B8 addsl imm2=1 → (5<<1)+7");
    run_alu_exp(ALU_SH2ADD, 64'd5, 64'd7, '0, 64'd27, "B8 addsl imm2=2 → (5<<2)+7");
    run_alu_exp(ALU_SH3ADD, 64'd5, 64'd7, '0, 64'd47, "B8 addsl imm2=3 → (5<<3)+7");
    run_alu_exp(ALU_SH2ADD, NEG1, 64'd1, '0, 64'hFFFF_FFFF_FFFF_FFFD,
                "B8 addsl imm2=2 回绕 ((−1<<2)+1=−3)");
    run_alu(ALU_ROL, 64'h8000_0000_0000_0001, 64'd1, '0, "B6 rol 1");
    run_alu(ALU_ROL, 64'h0123_4567_89AB_CDEF, 64'd0, '0, "B6 rol 0");
    run_alu(ALU_ROL, 64'h0123_4567_89AB_CDEF, 64'd64, '0, "B6 rol 64 wraps to 0");
    run_alu(ALU_ROL, 64'h0123_4567_89AB_CDEF, 64'd63, '0, "B6 rol 63");
    run_alu(ALU_ROR, 64'h0000_0000_0000_0003, 64'd1, '0, "B6 ror 1");
    run_alu(ALU_ROR, 64'h0123_4567_89AB_CDEF, 64'd0, '0, "B6 ror 0");
    run_alu(ALU_ROR, 64'h0123_4567_89AB_CDEF, 64'd65, '0, "B6 ror 65 wraps to 1");
    run_alu(ALU_ROLW, 64'hFFFF_FFFF_8000_0001, 64'd1, '0, "B6 rolw 1 sext");
    run_alu(ALU_ROLW, 64'h0000_0000_7FFF_FFFF, 64'd32, '0, "B6 rolw 32 wraps to 0");
    run_alu(ALU_RORW, 64'hFFFF_FFFF_0000_0003, 64'd1, '0, "B6 rorw 1 sext");
    run_alu(ALU_RORW, 64'h0000_0000_1234_5678, 64'd0, '0, "B6 rorw 0");

    // ---- B7 Zbs 单比特 ----------------------------------------------------
    run_alu(ALU_BSET, ZERO, 64'd63, '0, "B7 bset bit63");
    run_alu(ALU_BSET, NEG1, 64'd0,  '0, "B7 bset already set");
    run_alu(ALU_BCLR, NEG1, 64'd63, '0, "B7 bclr bit63");
    run_alu(ALU_BCLR, IMIN, 64'd0,  '0, "B7 bclr bit0 untouched");
    run_alu(ALU_BINV, ZERO, 64'd0,  '0, "B7 binv bit0");
    run_alu(ALU_BINV, IMIN, 64'd63, '0, "B7 binv clear bit63");
    run_alu(ALU_BEXT, IMIN, 64'd63, '0, "B7 bext bit63 = 1");
    run_alu(ALU_BEXT, IMAX, 64'd63, '0, "B7 bext bit63 = 0");
    run_alu(ALU_BEXT, NEG1, 64'd64, '0, "B7 bext 64 wraps to bit0");

    // ---- B8 Zicond --------------------------------------------------------
    run_alu(ALU_CZERO_EQZ, NEG1, ZERO, '0, "B8 czero.eqz rs2==0 -> 0");
    run_alu(ALU_CZERO_EQZ, NEG1, ONE,  '0, "B8 czero.eqz rs2!=0 -> rs1");
    run_alu(ALU_CZERO_NEZ, NEG1, ZERO, '0, "B8 czero.nez rs2==0 -> rs1");
    run_alu(ALU_CZERO_NEZ, NEG1, ONE,  '0, "B8 czero.nez rs2!=0 -> 0");

    // ---- A7 全操作随机扫描（确定性）--------------------------------------
    for (int it = 0; it < 200; it++) begin
      ra = rnd();
      rb = rnd();
      rpc = rnd()[VA_W-1:0];
      for (int k = 0; k < N_ALL_OPS; k++) begin
        run_alu(all_ops[k], ra, rb, rpc, $sformatf("A7 op%0d", k));
      end
    end

    $display("TB alu: PASS %0d, FAIL %0d", checks - errors, errors);
    if (errors == 0) $display("PASS tb_alu");
    else             $display("FAILED tb_alu");
    $finish;
  end

endmodule
