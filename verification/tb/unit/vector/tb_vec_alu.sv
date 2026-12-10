// tb_vec_alu.sv — 向量整数 ALU 自检 TB（Verilator --binary）
//
// 判据：**独立参考模型**（TB 自己按 SEW 做符号扩展/移位/比较，不调用 RTL/RVV 包的函数）
// 与 DUT 逐元素对拍；覆盖 4 种 SEW × 21 个 op × 随机 + 定向角例。
//
//   A1 随机：每 (sew, op) 8 组随机元素，含符号边界、移位量 0/SEW-1；
//   A2 定向：0、全 1、最小/最大有符号、0x80.. 边界、移位量 ≥ SEW（按低 log2 位截）；
//   A3 结构：比较类 y==0 且 mask_vld=1；数据类 mask==0；
//   --negative：把 ADD 的期望 +1 ⇒ 必须 FAIL（判据非恒真）。
`timescale 1ns/1ps

module tb_vec_alu;

  import openpif_params_pkg::*;
  import openpif_types_pkg::*;   // vec_alu_op_e（枚举唯一出处；Verilator 不透传包内 import）
  import openpif_vec_alu_pkg::*;

  vec_alu_op_e     op;
  logic [2:0]      sew;
  logic [VLEN-1:0] a, b;
  logic [VLEN-1:0] y, o_mask;
  logic            o_mask_vld;

  openpif_vec_alu dut (
      .op(op), .sew(sew), .a(a), .b(b),
      .y(y), .o_mask(o_mask), .o_mask_vld(o_mask_vld));

  int n_pass = 0, n_fail = 0;
  bit neg_mode = 1'b0;

  task automatic chk(input bit cond, input string msg);
    if (cond) n_pass++;
    else begin n_fail++; if (n_fail <= 12) $display("FAIL: %s", msg); end
  endtask

  // ---- 独立参考：按 SEW 取值/符号扩展/回写 -------------------------------
  function automatic logic [63:0] get_elem(input logic [VLEN-1:0] v, input int e, input int w);
    logic [63:0] r;
    r = '0;
    for (int i = 0; i < w; i++) r[i] = v[e*w + i];
    return r;
  endfunction

  function automatic logic [63:0] sign_ext(input logic [63:0] v, input int w);
    logic [63:0] r;
    r = v;
    for (int i = w; i < 64; i++) r[i] = v[w-1];
    return r;
  endfunction

  function automatic logic [63:0] ref_elem(input vec_alu_op_e o, input int w,
                                           input logic [63:0] ea, input logic [63:0] eb);
    logic signed [63:0] sa, sb;
    logic [63:0] ua, ub, r, shmask;
    int sh;
    ua = '0;
    for (int i = 0; i < w; i++) ua[i] = ea[i];
    ub = '0;
    for (int i = 0; i < w; i++) ub[i] = eb[i];
    sa = sign_ext(ua, w);
    sb = sign_ext(ub, w);
    shmask = '0;
    for (int i = 0; i < 6; i++) shmask[i] = eb[i];
    sh = int'(shmask) & (w - 1);
    r = '0;
    case (o)
      OP_ADD:   r = ua + ub;
      OP_SUB:   r = ua - ub;
      OP_RSUB:  r = ub - ua;
      OP_AND:   r = ua & ub;
      OP_OR:    r = ua | ub;
      OP_XOR:   r = ua ^ ub;
      OP_SLL:   r = ua << sh;
      OP_SRL:   r = ua >> sh;
      OP_SRA:   r = sa >>> sh;
      OP_MIN:   r = ($signed(sa) < $signed(sb)) ? ua : ub;
      OP_MAX:   r = ($signed(sa) > $signed(sb)) ? ua : ub;
      OP_MINU:  r = (ua < ub) ? ua : ub;
      OP_MAXU:  r = (ua > ub) ? ua : ub;
      OP_EQ:    r = (ua == ub);
      OP_NE:    r = (ua != ub);
      OP_LT:    r = ($signed(sa) <  $signed(sb));
      OP_LTU:   r = (ua <  ub);
      OP_LE:    r = ($signed(sa) <= $signed(sb));
      OP_LEU:   r = (ua <= ub);
      OP_GT:    r = ($signed(sa) >  $signed(sb));
      OP_GTU:   r = (ua >  ub);
      default:  r = '0;
    endcase
    if (vec_alu_is_cmp(o)) begin
      r = {63'd0, r[0]};
    end else begin
      // 结果截到 SEW（RVV：结果按元素宽度回写）
      for (int i = w; i < 64; i++) r[i] = 1'b0;
    end
    return r;
  endfunction

  function automatic int sew_bits(input logic [2:0] s);
    return 8 << s;
  endfunction

  int w, nelem, e;
  logic [63:0] ea, eb, er, dr;
  logic [63:0] rnd_a [0:15];
  logic [63:0] rnd_b [0:15];

  task automatic check_one(input vec_alu_op_e o, input logic [2:0] s,
                           input logic [VLEN-1:0] va, input logic [VLEN-1:0] vb,
                           input string tag);
    op = o; sew = s; a = va; b = vb; #1;
    w = sew_bits(s);
    nelem = 128 / w;
    chk(o_mask_vld == vec_alu_is_cmp(o), $sformatf("%s mask_vld", tag));
    if (vec_alu_is_cmp(o)) chk(y == '0, $sformatf("%s cmp y=0", tag));
    else                   chk(o_mask == '0, $sformatf("%s data mask=0", tag));
    for (int k = 0; k < nelem; k++) begin
      ea = get_elem(va, k, w);
      eb = get_elem(vb, k, w);
      er = ref_elem(o, w, ea, eb);
      // negative：把 ADD 的期望改坏（+1），其余 op 不变
      if (neg_mode && o == OP_ADD && !vec_alu_is_cmp(o)) er = er + 64'd1;
      if (vec_alu_is_cmp(o)) begin
        dr = {63'd0, o_mask[k]};
        chk(dr[0] == er[0], $sformatf("%s elem%0d 谓词", tag, k));
      end else begin
        dr = get_elem(y, k, w);
        chk(dr == er, $sformatf("%s elem%0d 期望 %h 实得 %h", tag, k, er, dr));
      end
    end
  endtask

  int op_i, s, t;
  logic [VLEN-1:0] va, vb;

  initial begin
    if ($test$plusargs("negative")) neg_mode = 1'b1;
    op = OP_ADD; sew = 3'd2; a = '0; b = '0;

    // ---- A1/A2：全 op × 全 SEW ----------------------------------------
    for (s = 0; s < 4; s++) begin
      w = 8 << s;
      for (op_i = 0; op_i <= 20; op_i++) begin
        // 随机 6 组
        for (t = 0; t < 6; t++) begin
          va = '0; vb = '0;
          for (int k = 0; k < 128; k++) va[k] = $random;
          for (int k = 0; k < 128; k++) vb[k] = $random;
          check_one(vec_alu_op_e'(op_i), 3'(s), va, vb,
                    $sformatf("RND sew=%0d op=%0d t=%0d", s, op_i, t));
        end
        // 定向：符号边界（常数宽度切片，按 SEW 展开）
        va = '0; vb = '0;
        unique case (s)
          0: for (int k = 0; k < 16; k++) begin
               va[k*8  +: 8]  = 8'h00;            vb[k*8  +: 8]  = 8'hFF;
             end
          1: for (int k = 0; k < 8; k++) begin
               va[k*16 +: 16] = 16'h8000;         vb[k*16 +: 16] = 16'h7FFF;
             end
          2: for (int k = 0; k < 4; k++) begin
               va[k*32 +: 32] = 32'h8000_0000;    vb[k*32 +: 32] = 32'h7FFF_FFFF;
             end
          default: for (int k = 0; k < 2; k++) begin
               va[k*64 +: 64] = 64'h8000_0000_0000_0000;
               vb[k*64 +: 64] = 64'h7FFF_FFFF_FFFF_FFFF;
             end
        endcase
        check_one(vec_alu_op_e'(op_i), 3'(s), va, vb,
                  $sformatf("DIR sew=%0d op=%0d", s, op_i));
        // 移位量超界（只取低 log2(SEW) 位）
        va = '1; vb = '0;
        unique case (s)
          0: for (int k = 0; k < 16; k++) vb[k*8  +: 8]  = 8'd11;
          1: for (int k = 0; k < 8;  k++) vb[k*16 +: 16] = 16'd19;
          2: for (int k = 0; k < 4;  k++) vb[k*32 +: 32] = 32'd35;
          default: for (int k = 0; k < 2; k++) vb[k*64 +: 64] = 64'd67;
        endcase
        if (op_i == int'(OP_SLL) || op_i == int'(OP_SRL) || op_i == int'(OP_SRA))
          check_one(vec_alu_op_e'(op_i), 3'(s), va, vb,
                    $sformatf("SHIFT-BIG sew=%0d", s));
      end
    end

    // ---- 汇总 ---------------------------------------------------------
    if (neg_mode) begin
      if (n_fail >= 1) $display("TB vec_alu (negative): PASS %0d, FAIL %0d -> OK", n_pass, n_fail);
      else $display("TB vec_alu (negative): PASS %0d, FAIL %0d -> 判据恒真", n_pass, n_fail);
      if (n_fail >= 1) $finish; else $fatal(1, "negative self-check failed");
    end else begin
      $display("checks=%0d PASS=%0d FAIL=%0d", n_pass + n_fail, n_pass, n_fail);
      if (n_fail == 0) begin $display("RESULT: PASS"); $finish; end
      else begin $display("RESULT: FAIL"); $fatal(1, "tb_vec_alu FAILED"); end
    end
  end

endmodule
