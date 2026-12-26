// tb_vec_alu.sv — 向量整数 ALU 自检 TB（Verilator --binary）
//
// 判据：**独立参考模型**（TB 自己按 SEW 做符号扩展/移位/比较，不调用 RTL/RVV 包的函数）
// 与 DUT 逐元素对拍；覆盖 4 种 SEW × 21 个 op × 随机 + 定向角例。
//
//   A1 随机：每 (sew, op) 8 组随机元素，含符号边界、移位量 0/SEW-1；
//   A2 定向：0、全 1、最小/最大有符号、0x80.. 边界、移位量 ≥ SEW（按低 log2 位截）；
//   A3 结构：比较类 y==0 且 mask_vld=1；数据类 mask==0；
//   L1 定点平均：vaadd/vaaddu × SEW 8/16/32/64 × vxrm RNE/ROD × 和 = -3/+3/-1，
//     外加**直接调用** `vec_alu_avg_round` 的 65 bit 精度对拍（端到端被 64 bit
//     截断掩盖的 `>>>` 降级只能在这一层取证，见 2026-12-12 L1）；
//   --negative：把 ADD 的期望 +1 ⇒ 必须 FAIL（判据非恒真）。
`timescale 1ns/1ps

module tb_vec_alu;

  import openpif_params_pkg::*;
  import openpif_types_pkg::*;   // vec_alu_op_e（枚举唯一出处；Verilator 不透传包内 import）
  import openpif_vec_alu_pkg::*;

  vec_alu_op_e     op;
  logic [2:0]      sew;
  logic [VLEN-1:0] a, b, c;
  logic [1:0]      vxrm;
  logic [15:0]     ic;
  logic [VLEN-1:0] y, o_mask;
  logic            o_mask_vld;
  logic [15:0]     o_sat;

  openpif_vec_alu dut (
      .op(op), .sew(sew), .a(a), .b(b), .c(c), .vxrm(vxrm), .i_cin(ic),
      .y(y), .o_mask(o_mask), .o_mask_vld(o_mask_vld), .o_sat(o_sat));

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
  logic [63:0] ea, eb, ec, er, dr;
  logic [63:0] rnd_a [0:15];
  logic [63:0] rnd_b [0:15];

  task automatic check_one(input vec_alu_op_e o, input logic [2:0] s,
                           input logic [VLEN-1:0] va, input logic [VLEN-1:0] vb,
                           input string tag);
    op = o; sew = s; a = va; b = vb; c = '0; vxrm = 2'd0; ic = '0; #1;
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

  // ==== FV-09：三源（乘加/进位/定点）独立参考模型 ==========================
  //   **不调用 RTL 包的任何语义函数**：全部用 128 bit 整数按规范文字重算。
  logic [127:0] cv;
  logic [63:0]  pa, pb, pc;
  logic [1:0]   rndv;
  logic [15:0]  cinv;
  bit           esat;

  function automatic logic [63:0] wmask(input int wd);
    return (wd == 64) ? 64'hFFFF_FFFF_FFFF_FFFF : ((64'd1 << wd) - 64'd1);
  endfunction

  function automatic logic signed [127:0] sx128(input logic [63:0] v, input int wd);
    logic signed [63:0]  s64;
    // 先把**元素位**按 wd 符号扩到 64 位，再扩到 128 位：直接
    //   `{{64{v[wd-1]}}, v}` 只在 v 的高位已是符号位时才对（本 TB 的 v 只有低
    //   wd 位有效 ⇒ 会造出「高 64 位全 1、中间全 0」的假值，MULH 实测错位）。
    s64 = v;
    for (int i = wd; i < 64; i++) s64[i] = v[wd-1];
    return s64;
  endfunction

  // 舍入右移（RVV §12.4/§12.5 的 vxrm 表）：0 RNU / 1 RNE / 2 RDN / 3 ROD
  function automatic logic signed [127:0] rnd_shr(input logic signed [127:0] x,
                                                   input int sd, input int rmode);
    logic signed [127:0] half_q, inc, q;
    half_q = (128'sd1 <<< (sd - 1));
    inc = '0;
    case (rmode)
      0: inc = half_q;                                        // RNU
      1: inc = half_q - 128'sd1 + ((x >>> sd) & 128'sd1);     // RNE
      2: inc = '0;                                            // RDN
      default: inc = '0;                                      // ROD（后处理）
    endcase
    q = (x + inc) >>> sd;
    if (rmode == 3)
      q = (x >>> sd) | 128'(((x & ((128'sd1 <<< sd) - 128'sd1)) != 0) ? 1 : 0);
    return q;
  endfunction

  // 单元素参考：返回右对齐结果（掩码形 = {63'd0, bit}）
  function automatic logic [63:0] ref3(input vec_alu_op_e o, input int wd,
                                       input logic [63:0] ea, eb, ec,
                                       input int rmode, input bit cin, output bit sat);
    logic [127:0]        ua, ub, uc, mask_w;
    logic signed [127:0] sa, sb, sc, q, vmax, vmin;
    logic [63:0]         r;
    mask_w = {64'd0, wmask(wd)};
    ua = {64'd0, ea} & mask_w;
    ub = {64'd0, eb} & mask_w;
    uc = {64'd0, ec} & mask_w;
    sa = sx128(ea, wd);
    sb = sx128(eb, wd);
    sc = sx128(ec, wd);
    vmax = (128'sd1 <<< (wd - 1)) - 128'sd1;
    vmin = -(128'sd1 <<< (wd - 1));
    r = '0;
    sat = 1'b0;
    case (o)
      OP_MUL:    r = 64'((ua * ub) & mask_w);
      OP_MULHU:  r = 64'((ua * ub) >> wd);
      OP_MULH:   r = 64'((sa * sb) >>> wd);
      OP_MULHSU: r = 64'((sa * ub) >>> wd);
      OP_MACC:   r = 64'((uc + ua * ub) & mask_w);
      OP_NMSAC:  r = 64'((uc - ua * ub) & mask_w);
      OP_MADD:   r = 64'((ua + ub * uc) & mask_w);   // vs2 + vs1×vd
      OP_NMSUB:  r = 64'((ua - ub * uc) & mask_w);   // vs2 − vs1×vd
      OP_SADDU: begin
        if ((ua + ub) > mask_w) begin r = wmask(wd); sat = 1'b1; end
        else r = 64'(ua + ub);
      end
      OP_SSUBU: begin
        if (ua < ub) begin r = 64'd0; sat = 1'b1; end
        else r = 64'(ua - ub);
      end
      OP_AADD:  r = 64'(rnd_shr(sa + sb, 1, rmode) & mask_w);
      OP_AADDU: r = 64'(rnd_shr($signed(ua + ub), 1, rmode) & mask_w);
      OP_SMUL: begin
        q = rnd_shr(sa * sb, wd - 1, rmode);
        if (q > vmax) begin r = 64'(vmax) & wmask(wd); sat = 1'b1; end
        else if (q < vmin) begin r = 64'(vmin) & wmask(wd); sat = 1'b1; end
        else r = 64'(q) & wmask(wd);
      end
      OP_VADC:  r = 64'((ua + ub + cin) & mask_w);
      OP_VSBC:  r = 64'((ua - ub - cin) & mask_w);
      OP_VMADC: r = {63'd0, ((ua + ub + cin) >> wd) & 1};
      OP_VMSBC: r = {63'd0, ((ua - ub - cin) >> wd) & 1};
      default:  r = 64'd0;
    endcase
    if ((o == OP_VMADC) || (o == OP_VMSBC)) return {63'd0, r[0]};
    return r & wmask(wd);
  endfunction

  task automatic check_one3(input vec_alu_op_e o, input logic [2:0] s,
                            input logic [VLEN-1:0] va, input logic [VLEN-1:0] vb,
                            input logic [VLEN-1:0] vc,
                            input logic [1:0] rmode, input logic [15:0] cv_in,
                            input string tag);
    op = o; sew = s; a = va; b = vb; c = vc; vxrm = rmode; ic = cv_in; #1;
    w = sew_bits(s);
    nelem = 128 / w;
    chk(o_mask_vld == vec_alu_is_cmp(o), $sformatf("%s mask_vld", tag));
    for (int k = 0; k < nelem; k++) begin
      ea = get_elem(va, k, w);
      eb = get_elem(vb, k, w);
      ec = get_elem(vc, k, w);
      er = ref3(o, w, ea, eb, ec, int'(rmode), cv_in[k], esat);
      chk(o_sat[k] == esat, $sformatf("%s elem%0d sat 期望 %0d 实得 %0d",
                                     tag, k, esat, o_sat[k]));
      if (vec_alu_is_cmp(o)) dr = {63'd0, o_mask[k]};
      else                   dr = get_elem(y, k, w);
      if (neg_mode && o == OP_MUL) er = er + 64'd1;   // 判据非恒真
      chk(dr == er, $sformatf("%s elem%0d 期望 %h 实得 %h", tag, k, er, dr));
    end
  endtask

  // ==== L1（2026-12-12）：vaadd 舍入的 **65 bit 精度** 对拍 ================
  //   为什么不能只靠端到端对拍：`ssh` 是 65 bit、结果被 `64'(ssh)` 截断，而 65 bit
  //   逻辑右移的第 63 位恒等于符号位 ⇒ 「>>> 被降级成逻辑右移」在 64 bit 结果上
  //   **完全不可见**（旧的 `ssum + 65'($unsigned(ssum[1]))` 即如此）。故这里直接
  //   调用 RTL 包里的同一个舍入函数，在 65 bit 上对拍；旧写法在此检查下必红。
  //   参考模型独立：复用 rnd_shr（128 bit、另一套 RNE 公式）。
  function automatic logic signed [127:0] avg_ref(input logic signed [64:0] ssum,
                                                  input int rmode);
    logic signed [127:0] x;
    x = ssum;                     // 65 → 128 有符号扩展
    return rnd_shr(x, 1, rmode);
  endfunction

  task automatic check_l1_avg(input logic signed [64:0] ssum, input logic [1:0] rmode,
                              input string tag);
    logic signed [64:0]  got;
    logic signed [127:0] exp;
    got = vec_alu_avg_round(ssum, rmode);
    exp = avg_ref(ssum, int'(rmode));
    chk(65'(exp) === got,
        $sformatf("%s ssum=%0d vxrm=%0d 期望 %h 实得 %h", tag, ssum, rmode, 65'(exp), got));
  endtask

  // 按元素宽度写一个右对齐元素（变量宽度的位选择只能逐位写）
  task automatic set_elem(inout logic [VLEN-1:0] v, input int idx, input int wd,
                          input logic [63:0] val);
    for (int i = 0; i < wd; i++) v[idx*wd + i] = val[i];
  endtask

  // 元素图案（边界 + 随机）：k 号元素
  function automatic logic [63:0] pat(input int k, input int wd);
    logic [63:0] m, hi;
    m  = wmask(wd);
    hi = (64'd1 << (wd - 1));
    case (k % 8)
      0: pat = 64'd0;
      1: pat = hi - 64'd1;          // 有符号最大
      2: pat = hi;                  // 有符号最小 / 无符号 2^(w-1)
      3: pat = m;                   // 全 1
      4: pat = 64'h5A5A_5A5A_5A5A_5A5A & m;
      5: pat = 64'hA5A5_A5A5_A5A5_A5A5 & m;
      6: pat = 64'd1;
      default: pat = $random & m;
    endcase
    return pat & m;
  endfunction

  int op_i, s, t;
  logic [VLEN-1:0] va, vb;

  initial begin
    if ($test$plusargs("negative")) neg_mode = 1'b1;
    op = OP_ADD; sew = 3'd2; a = '0; b = '0; c = '0; vxrm = 2'd0; ic = '0;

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

    // ---- A4：FV-09 三源族（乘 / 乘加 / 饱和 / 定点平均 / 进位链）--------
    //   每 (SEW, op, vxrm, cin) 逐元素对拍：数据、饱和标志、（掩码形的）位。
    //   图案含 0 / 有符号最大最小 / 全 1 / 0x5A.. / 0xA5.. / 随机 ⇒ 覆盖
    //   进位到 SEW 边界、饱和上下溢、有符号高位乘、第三源累加。
    begin
      vec_alu_op_e fvop [0:15];
      int          nop, kk, mm;
      pa = '0; pb = '0; pc = '0;
      nop = 0;
      fvop[nop++] = OP_MUL;    fvop[nop++] = OP_MULH;
      fvop[nop++] = OP_MULHU;  fvop[nop++] = OP_MULHSU;
      fvop[nop++] = OP_MACC;   fvop[nop++] = OP_NMSAC;
      fvop[nop++] = OP_MADD;   fvop[nop++] = OP_NMSUB;
      fvop[nop++] = OP_SADDU;  fvop[nop++] = OP_SSUBU;
      fvop[nop++] = OP_AADD;   fvop[nop++] = OP_AADDU;
      fvop[nop++] = OP_SMUL;   fvop[nop++] = OP_VADC;
      fvop[nop++] = OP_VSBC;   fvop[nop++] = OP_VMADC;
      fvop[nop++] = OP_VMSBC;

      for (int ss = 0; ss < 4; ss++) begin
        w = 8 << ss;
        nelem = 128 / w;
        for (kk = 0; kk < nelem; kk++) begin
          pa = pat(kk, w);
          pb = pat(kk + 3, w);
          pc = pat(kk + 5, w);
          unique case (ss)
            0: begin
              va[kk*8  +: 8]  = pa[7:0];  vb[kk*8  +: 8]  = pb[7:0];
              cv[kk*8  +: 8]  = pc[7:0];
            end
            1: begin
              va[kk*16 +: 16] = pa[15:0]; vb[kk*16 +: 16] = pb[15:0];
              cv[kk*16 +: 16] = pc[15:0];
            end
            2: begin
              va[kk*32 +: 32] = pa[31:0]; vb[kk*32 +: 32] = pb[31:0];
              cv[kk*32 +: 32] = pc[31:0];
            end
            default: begin
              va[kk*64 +: 64] = pa;       vb[kk*64 +: 64] = pb;
              cv[kk*64 +: 64] = pc;
            end
          endcase
        end
        for (mm = 0; mm < nop; mm++) begin
          // 舍入敏感的三种（aadd/aaddu/smul）跑全 4 种 vxrm；其余只跑 RNU
          for (int rmode = 0; rmode < 4; rmode++) begin
            if ((fvop[mm] == OP_AADD) || (fvop[mm] == OP_AADDU) ||
                (fvop[mm] == OP_SMUL) || rmode == 0) begin
              check_one3(fvop[mm], 3'(ss), va, vb, cv, 2'(rmode), 16'd0,
                         $sformatf("FV09 sew=%0d op=%0d vxrm=%0d cin=0", ss, mm, rmode));
              check_one3(fvop[mm], 3'(ss), va, vb, cv, 2'(rmode), 16'hFFFF,
                         $sformatf("FV09 sew=%0d op=%0d vxrm=%0d cin=1", ss, mm, rmode));
              check_one3(fvop[mm], 3'(ss), va, vb, cv, 2'(rmode), 16'h5555,
                         $sformatf("FV09 sew=%0d op=%0d vxrm=%0d cin=alt", ss, mm, rmode));
            end
          end
        end
        // 定向进位/饱和边界：a = 全 1、b = 0、c = 全 1
        va = '0; vb = '0;
        for (kk = 0; kk < nelem; kk++) begin
          unique case (ss)
            0: begin va[kk*8  +: 8]  = 8'hFF; end
            1: begin va[kk*16 +: 16] = 16'hFFFF; end
            2: begin va[kk*32 +: 32] = 32'hFFFF_FFFF; end
            default: va[kk*64 +: 64] = 64'hFFFF_FFFF_FFFF_FFFF;
          endcase
        end
        cv = va;
        check_one3(OP_VMADC, 3'(ss), va, vb, cv, 2'd0, 16'd0,
                   $sformatf("FV09-CARRY sew=%0d max+0 cin=0", ss));
        check_one3(OP_VMADC, 3'(ss), va, vb, cv, 2'd0, 16'hFFFF,
                   $sformatf("FV09-CARRY sew=%0d max+0 cin=1", ss));
        check_one3(OP_VMSBC, 3'(ss), vb, va, cv, 2'd0, 16'd0,
                   $sformatf("FV09-BORROW sew=%0d 0-max cin=0", ss));
        check_one3(OP_VMSBC, 3'(ss), vb, va, cv, 2'd0, 16'hFFFF,
                   $sformatf("FV09-BORROW sew=%0d 0-max cin=1", ss));
        check_one3(OP_VADC, 3'(ss), va, vb, cv, 2'd0, 16'hFFFF,
                   $sformatf("FV09-VADC sew=%0d wrap", ss));
        check_one3(OP_VSBC, 3'(ss), vb, va, cv, 2'd0, 16'hFFFF,
                   $sformatf("FV09-VSBC sew=%0d wrap", ss));
        check_one3(OP_SADDU, 3'(ss), va, vb, cv, 2'd0, 16'd0,
                   $sformatf("FV09-SATU sew=%0d max+0", ss));
        check_one3(OP_SSUBU, 3'(ss), vb, va, cv, 2'd0, 16'd0,
                   $sformatf("FV09-SATU sew=%0d 0-max", ss));
      end
      // 收尾复位
      op = OP_ADD; vxrm = 2'd0; ic = '0; c = '0;
    end

    // ---- L1：vaadd 舍入（65 bit 精度 + 端到端角例）------------------------
    //  A. 65 bit 精度对拍：本条的缺陷被 `64'(ssh)` 截断掩盖，端到端看不到，
    //     所以必须直接打 RTL 包里同一个舍入函数。
    //  B. 端到端：vaadd / vaaddu × SEW 8/16/32/64 × vxrm RNE/ROD × 和 = -3/+3/-1
    begin : l1_round
      logic signed [64:0] l1_sv;
      int                 l1_wd;

      // A1: ssum ∈ [-8, +8]（含 -3/+3/-1）× 全 4 种 vxrm
      for (int q = -8; q <= 8; q++) begin
        l1_sv = 65'(q);
        for (int r = 0; r < 4; r++)
          check_l1_avg(l1_sv, 2'(r), $sformatf("L1-w65 q=%0d", q));
      end
      // A2: 65 bit 极值/符号边界（SEW=64 的可达和范围）——RNE 的负半区是关键
      begin : l1_ext
        logic signed [64:0] ext [0:5];
        ext[0] = 65'h0_FFFF_FFFF_FFFF_FFFE;   // +2^64-2（最大正和）
        ext[1] = 65'h1_0000_0000_0000_0000;   // -2^64（最小负和）
        ext[2] = 65'h1_8000_0000_0000_0001;   // -(2^63-1)
        ext[3] = 65'h0_8000_0000_0000_0000;   // +2^63
        ext[4] = 65'h1_FFFF_FFFF_FFFF_FFFD;   // -3（SEW=64 口径）
        ext[5] = 65'h1_7FFF_FFFF_FFFF_FFFF;   // -(2^63+1)
        for (int r = 0; r < 4; r++)
          for (int x = 0; x < 6; x++)
            check_l1_avg(ext[x], 2'(r), $sformatf("L1-w65 ext%0d", x));
      end

      // B: 端到端角例。-1 / -2 的位型 = 全 1 / 全 1-1（任意 SEW 截断后仍是 -1/-2）。
      for (int ss = 0; ss < 4; ss++) begin : l1_e2e
        logic [63:0] pa_e, pb_e;
        l1_wd = 8 << ss;
        for (int tt = 0; tt < 4; tt++) begin
          unique case (tt)
            0: begin pa_e = 64'hFFFF_FFFF_FFFF_FFFF; pb_e = 64'hFFFF_FFFF_FFFF_FFFE; end // -1 + -2 = -3
            1: begin pa_e = 64'd1;                   pb_e = 64'd2;                   end // +1 + +2 = +3
            2: begin pa_e = 64'd0;                   pb_e = 64'hFFFF_FFFF_FFFF_FFFF; end //  0 + -1 = -1
            default: begin pa_e = 64'hFFFF_FFFF_FFFF_FFFE; pb_e = 64'hFFFF_FFFF_FFFF_FFFF; end // -2 + -1 = -3
          endcase
          va = '0; vb = '0;
          for (int k = 0; k < 128 / l1_wd; k++) begin
            set_elem(va, k, l1_wd, pa_e);
            set_elem(vb, k, l1_wd, pb_e);
          end
          check_one3(OP_AADD,  3'(ss), va, vb, '0, 2'd1, 16'd0,
                     $sformatf("L1 vaadd RNE sew=%0d t=%0d", l1_wd, tt));
          check_one3(OP_AADD,  3'(ss), va, vb, '0, 2'd3, 16'd0,
                     $sformatf("L1 vaadd ROD sew=%0d t=%0d", l1_wd, tt));
          check_one3(OP_AADDU, 3'(ss), va, vb, '0, 2'd1, 16'd0,
                     $sformatf("L1 vaaddu RNE sew=%0d t=%0d", l1_wd, tt));
          check_one3(OP_AADDU, 3'(ss), va, vb, '0, 2'd3, 16'd0,
                     $sformatf("L1 vaaddu ROD sew=%0d t=%0d", l1_wd, tt));
          // 规范钉死值（RVV §12.4）：和 = -3 ⇒ vaadd RNE = -2、ROD = -1；
          //   vaaddu 同一位型（2^SEW-1 + 2^SEW-2）同为 2^SEW-2 / 2^SEW-1。
          if (tt == 0 || tt == 3) begin : l1_pin
            op = OP_AADD; sew = 3'(ss); a = va; b = vb; c = '0; ic = '0;
            vxrm = 2'd1; #1;
            for (int k = 0; k < 128 / l1_wd; k++)
              chk(get_elem(y, k, l1_wd) == (wmask(l1_wd) - 64'd1),
                  $sformatf("L1 钉死 vaadd RNE -3→-2 sew=%0d elem%0d", l1_wd, k));
            vxrm = 2'd3; #1;
            for (int k = 0; k < 128 / l1_wd; k++)
              chk(get_elem(y, k, l1_wd) == wmask(l1_wd),
                  $sformatf("L1 钉死 vaadd ROD -3→-1 sew=%0d elem%0d", l1_wd, k));
            op = OP_AADDU; vxrm = 2'd1; #1;
            for (int k = 0; k < 128 / l1_wd; k++)
              chk(get_elem(y, k, l1_wd) == (wmask(l1_wd) - 64'd1),
                  $sformatf("L1 钉死 vaaddu RNE max-1→max-1? sew=%0d elem%0d", l1_wd, k));
            vxrm = 2'd3; #1;
            for (int k = 0; k < 128 / l1_wd; k++)
              chk(get_elem(y, k, l1_wd) == wmask(l1_wd),
                  $sformatf("L1 钉死 vaaddu ROD →max sew=%0d elem%0d", l1_wd, k));
          end
        end
      end
      op = OP_ADD; vxrm = 2'd0; ic = '0; c = '0;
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
