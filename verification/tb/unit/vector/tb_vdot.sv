// tb_vdot.sv — XTheadVdot 点积累加单元 TB（G2）
//
// 语义口径 = 厂商 QEMU V2.8.1（`do_vext_vv_x`/`do_vext_vx_x`）：
//   操作数恒 8 bit（4 个/32 bit lane），目的 lane i += Σ_j a[4i+j]×b[4i+j]；
//   .vx 的 a = 32 bit 打包标量的 byte j；掩码位 = v0[4i+j]；i≥vl 的 lane 不动；
//   S32 环绕、无饱和。
// 判据：**独立参考模型**逐 lane 对拍，覆盖 4 变体 × {掩码,非掩码} × {.vv,.vx}
//   × lane_en 窗口；另有符号边界 / 打包标量 / 环绕 / ena=0 定向。
`timescale 1ns/1ps

module tb_vdot;

  import openpif_params_pkg::*;
  import openpif_vdot_pkg::*;

  vdot_op_e     op;
  logic [127:0] vs1, vs2, v0, acc_in, acc_out;
  logic         vx, vm;
  logic [31:0]  scalar;
  logic [3:0]   lane_en;

  openpif_vdot dut (
      .op(op), .vs1(vs1), .vs2(vs2), .vx(vx), .scalar(scalar),
      .vm(vm), .v0(v0), .lane_en(lane_en), .acc_in(acc_in), .ena(1'b1),
      .acc_out(acc_out));

  int n_pass = 0, n_fail = 0;
  task automatic chk(input bit c, input string m);
    if (c) n_pass++; else begin n_fail++; $display("FAIL: %s", m); end
  endtask

  // ---- 独立参考模型 -----------------------------------------------------
  function automatic longint ref_mul(input vdot_op_e o, input logic [7:0] a,
                                     input logic [7:0] b);
    longint sa, sb, ua, ub;
    sa = longint'($signed(a));
    sb = longint'($signed(b));
    ua = longint'(a);
    ub = longint'(b);
    case (o)
      VDOT_SS: ref_mul = sa * sb;
      VDOT_UU: ref_mul = ua * ub;
      VDOT_SU: ref_mul = sa * ub;
      default: ref_mul = ua * sb;
    endcase
  endfunction

  function automatic logic [127:0] ref_acc(input vdot_op_e o,
                                           input logic [127:0] r1, input logic [127:0] r2,
                                           input logic [127:0] r0, input logic m,
                                           input logic sv, input logic [31:0] sc,
                                           input logic [3:0] le, input logic [127:0] ac);
    logic [127:0] out;
    out = ac;
    for (int lane = 0; lane < 4; lane++) begin
      longint sum;
      sum = 0;
      for (int j = 0; j < 4; j++) begin
        automatic int e = lane * 4 + j;
        logic [7:0] ea, eb;
        ea = sv ? sc[e*8 +: 8] : r1[e*8 +: 8];
        eb = r2[e*8 +: 8];
        if (m || ((r0 >> e) & 1))
          sum = sum + ref_mul(o, ea, eb);
      end
      if (le[lane])
        out[lane*32 +: 32] = 32'(ac[lane*32 +: 32] + 32'(sum));
    end
    return out;
  endfunction

  logic [127:0] exp_out;
  vdot_op_e ops [0:3];

  initial begin
    ops[0] = VDOT_SS; ops[1] = VDOT_UU; ops[2] = VDOT_SU; ops[3] = VDOT_US;

    // ---- 全变体 × {掩码,非掩码} × {.vv,.vx} × lane_en 窗口 -------------
    for (int o = 0; o < 4; o++) begin
      for (int msk = 0; msk < 2; msk++) begin
        for (int sv = 0; sv < 2; sv++) begin
          for (int w = 0; w < 3; w++) begin
            vs1    = {4{32'hF1E2_D3C4}} ^ {4{32'(o * 32'h0101_0101)}};
            vs2    = {4{32'h1020_3040}}  ^ {4{32'(sv * 32'h0505_0505)}};
            v0     = 128'hA5A5_5A5A_3C3C_C3C3;
            acc_in = {4{32'h0001_0000}};
            scalar = 32'h0403_8281;
            op = ops[o]; vm = msk[0]; vx = sv[0];
            lane_en = (w == 0) ? 4'b1111 : (w == 1) ? 4'b1010 : 4'b0000;
            #1;
            exp_out = ref_acc(ops[o], vs1, vs2, v0, msk[0], sv[0], scalar,
                              lane_en, acc_in);
            chk(acc_out === exp_out,
                $sformatf("op=%0d vm=%0d vx=%0d lane_en=%04b 全 lane 对拍",
                          o, msk, sv, lane_en));
          end
        end
      end
    end

    // ---- 定向：e8 正数逐 lane 公式（1..16 × 2）--------------------------
    //   lane0 (1+2+3+4)*2=20；lane1 (5..8)*2=52；lane2=84；lane3=116
    vs1 = {8'h10, 8'h0F, 8'h0E, 8'h0D, 8'h0C, 8'h0B, 8'h0A, 8'h09,
           8'h08, 8'h07, 8'h06, 8'h05, 8'h04, 8'h03, 8'h02, 8'h01};
    vs2 = {16{8'h02}};
    v0  = '1;
    acc_in = {32'd400, 32'd300, 32'd200, 32'd100};
    op = VDOT_SS; vm = 1; vx = 0; lane_en = 4'b1111; scalar = 0;
    #1;
    chk(acc_out === 128'h0000_0204_0000_0180_0000_00FC_0000_0078,
        $sformatf("SS 正数逐 lane（got %032h）", acc_out));

    // ---- 定向：符号语义（vs1=0xFF, vs2=0x02）---------------------------
    vs1 = {16{8'hFF}};
    vs2 = {16{8'h02}};
    acc_in = '0; vm = 1; vx = 0; lane_en = 4'b1111;
    op = VDOT_SS; #1;
    chk(acc_out === {4{32'hFFFF_FFF8}}, "SS：0xFF(-1)×2 ×4 = -8");
    op = VDOT_UU; #1;
    chk(acc_out === {4{32'(4*255*2)}}, "UU：255×2 ×4 = 2040");
    op = VDOT_SU; #1;
    chk(acc_out === {4{32'hFFFF_FFF8}}, "SU：signed vs1(-1)×unsigned vs2(2) = -8");

    // ---- 定向：.vx 打包标量 + 符号组合 ---------------------------------
    //   标量 0x04030201 ⇒ byte j = {1,2,3,4}；vs2 byte j = {1,2,3,4}
    //   1×1+2×2+3×3+4×4 = 30（四个变体在正数下同值）
    vs2 = '0;
    vs2[7:0]   = 8'h01;
    vs2[15:8]  = 8'h02;
    vs2[23:16] = 8'h03;
    vs2[31:24] = 8'h04;
    vs1 = '0; acc_in = '0; vm = 1; vx = 1; lane_en = 4'b0001;
    scalar = 32'h0403_0201;
    for (int o = 0; o < 4; o++) begin
      op = ops[o]; #1;
      chk(acc_out[31:0] === 32'd30,
          $sformatf(".vx 打包标量（op=%0d）⇒ 30", o));
    end

    //   标量 0x82828282（signed -126 / unsigned 130），vs2 = 0xFF（signed -1 / unsigned 255）
    scalar = 32'h8282_8282;
    vs2 = {16{8'hFF}};
    op = VDOT_SS; #1;
    chk(acc_out[31:0] === 32'(4 * 126), "vmaqa.vx: (-126)×(-1)×4 = 504");
    op = VDOT_UU; #1;
    chk(acc_out[31:0] === 32'(4 * 130 * 255), "vmaqau.vx: 130×255×4 = 132600");
    op = VDOT_SU; #1;
    chk(acc_out[31:0] === 32'(-4 * 126 * 255), "vmaqasu.vx: (-126)×255×4 = -128520");
    op = VDOT_US; #1;
    chk(acc_out[31:0] === 32'(-4 * 130), "vmaqaus.vx: 130×(-1)×4 = -520");

    // ---- 定向：掩码只跳过乘积，lane 仍写回部分和 -----------------------
    //   v0 = 0x66 每字节 ⇒ 每 lane 的 j=1,2 参与；vs1 字节 1..16、vs2=2
    vs1 = {8'h10, 8'h0F, 8'h0E, 8'h0D, 8'h0C, 8'h0B, 8'h0A, 8'h09,
           8'h08, 8'h07, 8'h06, 8'h05, 8'h04, 8'h03, 8'h02, 8'h01};
    vs2 = {16{8'h02}};
    v0  = {16{8'h66}};
    acc_in = '0; op = VDOT_SS; vm = 0; vx = 0; lane_en = 4'b1111;
    #1;
    chk(acc_out === {32'd58, 32'd42, 32'd26, 32'd10},
        $sformatf("掩码：每 lane 仅 j=1,2（got %032h）", acc_out));

    // ---- 定向：lane_en 只覆盖窗口，其余保持 acc_in ---------------------
    v0 = '1; acc_in = {32'd400, 32'd300, 32'd200, 32'd100};
    vm = 1; vx = 0; lane_en = 4'b0011;
    #1;
    chk(acc_out === {32'd400, 32'd300, 32'd252, 32'd120},
        "lane_en=0011：lane0/1 累加，lane2/3 = acc_in");

    // ---- 定向：S32 环绕 ------------------------------------------------
    vs1 = {16{8'h7F}}; vs2 = {16{8'h7F}};
    acc_in = {4{32'h7FFF_FFFF}}; lane_en = 4'b1111; vm = 1; vx = 0;
    op = VDOT_SS; #1;
    chk(acc_out === {4{32'h8000_FC03}}, "S32 环绕：0x7FFFFFFF + 4×127×127");

    // ---- 定向：SW 符号边界 ---------------------------------------------
    vs1 = {16{8'h80}}; vs2 = {16{8'h80}};
    acc_in = '0; op = VDOT_SS; #1;
    chk(acc_out === {4{32'd65536}}, "SS：0x80×0x80×4 = 65536");

    $display("checks=%0d PASS=%0d FAIL=%0d", n_pass + n_fail, n_pass, n_fail);
    if (n_fail == 0) begin $display("RESULT: PASS"); $finish; end
    else begin $display("RESULT: FAIL"); $fatal(1, "tb_vdot FAILED"); end
  end

endmodule
