// tb_mul.sv — 整数乘法器单元 TB（定向边界 + 确定性随机 + flush/延迟）
//
// 覆盖
//   - 5 条 RV64M 指令（MUL/MULH/MULHSU/MULHU/MULW）的定向边界：0/1/-1、
//     INT64_MIN/MAX、有符号进位（MULH 的 0x8000…×0x8000…）、MULHSU 的混号、
//     MULW 的截断与符号扩展；
//   - 3 条 Zbc 指令（CLMUL/CLMULH/CLMULR）：走同一 3 拍流水与 w4 写回口；
//     定向覆盖 0、1、全 1、bit63、高位单比特、稀疏位型；参考模型用逐位 XOR
//     移位重建完整无进位积，取 P[63:0]/P[127:64]/P[126:63] 三个窗口；
//   - 1/拍吞吐的背靠背发射（连续 5 条不同 op，逐拍核对 wb_pkt_t 的 data/dst/rob）；
//   - 2000 组确定性随机向量（xorshift64，固定种子，8 种 op 轮转），与 128 位
//     参考模型逐拍比对；
//   - 延迟：发射后第 3 拍才出现 wb_o.valid，前两拍必须为 0；
//   - flush：younger 项（rob_younger(rob_tag, flush_tag)，wrap-safe）在 E1/E2/M1
//     各级被清，不产生写回；含跨 255→0 回绕用例；
//     更老或同 tag 的项不受影响。
//
// 判据：TB mul: PASS n, FAIL 0。
`timescale 1ns/1ps
module tb_mul;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_mdu_pkg::*;

  int checks = 0;
  int errors = 0;

  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin
      errors++;
      if (errors < 20) $display("FAIL %s", nm);
    end
  endtask

  // ---- 时钟 / DUT --------------------------------------------------------
  logic clk = 1'b0;
  always #1 clk = ~clk;

  logic              rst_n;
  logic              flush;
  logic [ROB_W-1:0]  flush_tag;
  logic              issue_valid;
  mdu_op_e           issue_op;
  logic [63:0]       issue_a, issue_b;
  logic [63:0]       issue_c;      // 整数第三源（MAC/CMOV 用；本 TB 恒 0）
  logic [PREG_W-1:0] issue_dst;
  logic [ROB_W-1:0]  issue_rob;
  wb_pkt_t           wb;

  openpif_mul dut (
      .clk_i         (clk),
      .rst_n_i       (rst_n),
      .flush_i       (flush),
      .flush_tag_i   (flush_tag),
      .issue_valid_i (issue_valid),
      .issue_op_i    (issue_op),
      .issue_a_i     (issue_a),
      .issue_b_i     (issue_b),
      .issue_c_i     (issue_c),
      .issue_c_preg_i('0),   // 无第三源（I-584 晚旁路不命中）
      .issue_dst_i   (issue_dst),
      .issue_rob_i   (issue_rob),
      .wb_o          (wb)
  );

  // ---- 参考模型（128 位 SV 算术，独立于 DUT 的 Booth/压缩树）------------
  // clmul 族用逐位 XOR 移位重建完整无进位积，与 DUT 的 XOR 树无共享写法。
  function automatic logic [127:0] ref_clmul_full(input logic [63:0] a,
                                                  input logic [63:0] b);
    logic [127:0] r;
    r = 128'd0;
    for (int i = 0; i < 64; i++)
      if (a[i]) r = r ^ ({64'd0, b} << i);
    return r;
  endfunction

  function automatic logic [63:0] ref_mul(input mdu_op_e op,
                                          input logic [63:0] a,
                                          input logic [63:0] b);
    logic signed [127:0] ea_s, eb_s, p_ss, p_su;
    logic        [127:0] p_uu, p;
    logic        [127:0] p_cl;
    ea_s = $signed({{64{a[63]}}, a});
    eb_s = $signed({{64{b[63]}}, b});
    p_ss = ea_s * eb_s;                        // signed × signed
    p_su = ea_s * $signed({64'd0, b});         // signed × unsigned
    p_uu = {64'd0, a} * {64'd0, b};            // unsigned × unsigned
    p_cl = ref_clmul_full(a, b);               // Zbc 无进位积
    unique case (op)
      MDU_MULH:   p = p_ss;
      MDU_MULHSU: p = p_su;
      MDU_MULHU:  p = p_uu;
      MDU_CLMUL:  return p_cl[63:0];
      MDU_CLMULH: return p_cl[127:64];
      MDU_CLMULR: return p_cl[126:63];
      default:    p = p_ss;                    // MUL/MULW 只用低 64 位，三者相同
    endcase
    if (op == MDU_MULW) return {{32{p[31]}}, p[31:0]};
    if (op == MDU_MUL)  return p[63:0];
    return p[127:64];
  endfunction

  // ---- 驱动 / 采样 -------------------------------------------------------
  // 约定：cycle 的输入在 posedge 之后设置，本拍末尾（下个 posedge + 1ns）采样输出。
  task automatic end_cycle();
    @(posedge clk);
    #1;
  endtask

  task automatic drive(input logic v, input mdu_op_e op, input logic [63:0] a,
                       input logic [63:0] b, input logic [PREG_W-1:0] dst,
                       input logic [ROB_W-1:0] rob);
    issue_valid = v;
    issue_op    = op;
    issue_a     = a;
    issue_b     = b;
    issue_dst   = dst;
    issue_rob   = rob;
  endtask

  // ---- 向量表 ------------------------------------------------------------
  localparam int MAXV = 2400;
  mdu_op_e          v_op [MAXV];
  logic [63:0]      v_a  [MAXV];
  logic [63:0]      v_b  [MAXV];
  logic [PREG_W-1:0] v_dst [MAXV];
  logic [ROB_W-1:0] v_rob [MAXV];
  int               nv = 0;

  task automatic add_vec(input mdu_op_e op, input logic [63:0] a,
                         input logic [63:0] b);
    v_op[nv]  = op;
    v_a[nv]   = a;
    v_b[nv]   = b;
    v_dst[nv] = PREG_W'(nv % (1 << PREG_W));
    v_rob[nv] = ROB_W'(nv % (1 << ROB_W));
    nv++;
  endtask

  // ---- 确定性 PRNG -------------------------------------------------------
  logic [63:0] rng = 64'h0123_4567_89AB_CDEF;
  function automatic logic [63:0] rnd();
    rng = rng ^ (rng << 13);
    rng = rng ^ (rng >> 7);
    rng = rng ^ (rng << 17);
    return rng;
  endfunction

  // ---- 主流程 ------------------------------------------------------------
  int  k, idx, errors0;
  logic [63:0] e_data;

  initial begin
    rst_n = 1'b0;
    flush = 1'b0;
    flush_tag = '0;
    issue_valid = 1'b0;
    issue_op = MDU_MUL;
    issue_a = '0;
    issue_b = '0;
    issue_c = '0;
    issue_dst = '0;
    issue_rob = '0;
    repeat (3) @(posedge clk);
    #1 rst_n = 1'b1;

    // ================= 定向边界 =================
    begin : directed
      logic [63:0] m1;
      m1 = 64'hFFFF_FFFF_FFFF_FFFF;
      // MUL：0/x、1/x、-1/x、INT_MIN*INT_MIN、INT_MIN*-1
      add_vec(MDU_MUL, 64'd0, 64'd0);
      add_vec(MDU_MUL, 64'd1, m1);
      add_vec(MDU_MUL, m1, m1);
      add_vec(MDU_MUL, 64'h8000_0000_0000_0000, 64'h8000_0000_0000_0000);
      add_vec(MDU_MUL, 64'h8000_0000_0000_0000, m1);
      add_vec(MDU_MUL, 64'h7FFF_FFFF_FFFF_FFFF, 64'h7FFF_FFFF_FFFF_FFFF);
      add_vec(MDU_MUL, 64'h0000_0000_FFFF_FFFF, 64'h0000_0000_FFFF_FFFF);
      // MULH：0x7FFF…² 进位、INT_MIN²、INT_MIN*-1
      add_vec(MDU_MULH, 64'h7FFF_FFFF_FFFF_FFFF, 64'h7FFF_FFFF_FFFF_FFFF);
      add_vec(MDU_MULH, 64'h8000_0000_0000_0000, 64'h8000_0000_0000_0000);
      add_vec(MDU_MULH, 64'h8000_0000_0000_0000, m1);
      add_vec(MDU_MULH, m1, m1);
      add_vec(MDU_MULH, 64'd1, m1);
      // MULHSU：signed × unsigned 的混号（负×大无符号）
      add_vec(MDU_MULHSU, m1, m1);
      add_vec(MDU_MULHSU, 64'h8000_0000_0000_0000, m1);
      add_vec(MDU_MULHSU, 64'h7FFF_FFFF_FFFF_FFFF, m1);
      add_vec(MDU_MULHSU, 64'hFFFF_FFFF_0000_0000, 64'h0000_0000_FFFF_FFFF);
      // MULHU：无符号满宽
      add_vec(MDU_MULHU, m1, m1);
      add_vec(MDU_MULHU, 64'h8000_0000_0000_0000, 64'd2);
      add_vec(MDU_MULHU, 64'hFFFF_FFFF_FFFF_FFFF, 64'd1);
      // MULW：截断 + 符号扩展
      add_vec(MDU_MULW, 64'h0000_0000_8000_0000, 64'd2);
      add_vec(MDU_MULW, 64'hFFFF_FFFF_8000_0000, 64'hFFFF_FFFF_8000_0000);
      add_vec(MDU_MULW, 64'h0000_0000_7FFF_FFFF, 64'h0000_0000_0000_0002);
      add_vec(MDU_MULW, 64'd3, 64'd5);
      // clmul 族：0 / 1 / 全 1 / bit63 / 高位单比特
      add_vec(MDU_CLMUL,  64'd0, 64'd0);
      add_vec(MDU_CLMUL,  m1, 64'd0);
      add_vec(MDU_CLMUL,  64'd1, m1);
      add_vec(MDU_CLMUL,  m1, m1);
      add_vec(MDU_CLMUL,  64'h8000_0000_0000_0000, 64'h8000_0000_0000_0000);
      add_vec(MDU_CLMULH, m1, m1);
      add_vec(MDU_CLMULH, 64'h8000_0000_0000_0000, 64'h8000_0000_0000_0000);
      add_vec(MDU_CLMULH, 64'h8000_0000_0000_0000, 64'h8000_0000_0000_0001);
      add_vec(MDU_CLMULH, 64'h7FFF_FFFF_FFFF_FFFF, 64'h7FFF_FFFF_FFFF_FFFF);
      add_vec(MDU_CLMULR, 64'h8000_0000_0000_0000, 64'h8000_0000_0000_0000);
      add_vec(MDU_CLMULR, m1, m1);
      add_vec(MDU_CLMULR, 64'h0123_4567_89AB_CDEF, 64'hFEDC_BA98_7654_3210);
      add_vec(MDU_CLMULR, 64'd1, 64'h8000_0000_0000_0000);
    end

    // ================= 确定性随机 =================
    for (k = 0; k < 2000; k++) begin
      mdu_op_e op;
      case (k % 8)
        0: op = MDU_MUL;
        1: op = MDU_MULH;
        2: op = MDU_MULHSU;
        3: op = MDU_MULHU;
        4: op = MDU_MULW;
        5: op = MDU_CLMUL;
        6: op = MDU_CLMULH;
        default: op = MDU_CLMULR;
      endcase
      add_vec(op, rnd(), rnd());
    end

    // ================= 背靠背发射 + 逐拍比对 =================
    // 时序约定：第 k 次迭代在 cycle k 起步处驱动、在本拍末尾采样（= cycle k+1
    // 起点）。WB 在「发射拍 + 3」的 cycle 可见，故第 k 次采样对应第 k-2 条。
    for (k = 0; k < nv + MDU_MUL_LAT - 1; k++) begin
      if (k < nv) drive(1'b1, v_op[k], v_a[k], v_b[k], v_dst[k], v_rob[k]);
      else        drive(1'b0, MDU_MUL, '0, '0, '0, '0);
      end_cycle();
      if (k < MDU_MUL_LAT - 1) begin
        checks++;
        if (wb.valid) begin
          errors++;
          $display("FAIL wb too early at sample %0d (latency < %0d)", k, MDU_MUL_LAT);
        end
      end else begin
        idx    = k - (MDU_MUL_LAT - 1);
        e_data = ref_mul(v_op[idx], v_a[idx], v_b[idx]);
        checks++;
        if (!wb.valid) begin
          errors++;
          if (errors < 20)
            $display("FAIL no wb for vec %0d (op=%0d a=%016x b=%016x)",
                     idx, v_op[idx], v_a[idx], v_b[idx]);
        end else begin
          if (wb.data !== e_data) begin
            errors++;
            if (errors < 20)
              $display("FAIL data vec=%0d op=%0d a=%016x b=%016x got=%016x exp=%016x",
                       idx, v_op[idx], v_a[idx], v_b[idx], wb.data, e_data);
          end
          if (wb.dst_preg !== v_dst[idx] || wb.rob_tag !== v_rob[idx]) begin
            errors++;
            if (errors < 20)
              $display("FAIL tag vec=%0d op=%0d got dst=%0d rob=%0d exp dst=%0d rob=%0d",
                       idx, v_op[idx], wb.dst_preg, wb.rob_tag, v_dst[idx], v_rob[idx]);
          end
          if (wb.is_fp !== 1'b0 || wb.fflags !== 5'd0 || wb.exception !== 1'b0 ||
              wb.exc_cause !== EXC_NONE) begin
            errors++;
            if (errors < 20) $display("FAIL sideband fields dirty (vec=%0d)", idx);
          end
        end
      end
    end

    // ================= flush：逐级 kill =================
    // A) E1 寄存器拍被 kill（flush_tag 更老 → 本项 younger）：永不写回
    drive(1'b1, MDU_MUL, 64'd7, 64'd9, PREG_W'(5), ROB_W'(20));
    end_cycle();                              // 本项已在 E1 寄存器
    flush = 1'b1; flush_tag = ROB_W'(19);     // 20 > 19 → younger
    end_cycle();
    flush = 1'b0; flush_tag = '0;
    for (k = 0; k < 4; k++) begin
      chk(!wb.valid, "flush(A): E1 kill -> never writes back");
      drive(1'b0, MDU_MUL, '0, '0, '0, '0);
      end_cycle();
    end

    // B) E2 寄存器拍被 kill（M1/WB 级的 m1_kill 路径）
    drive(1'b1, MDU_MUL, 64'd7, 64'd9, PREG_W'(6), ROB_W'(30));
    end_cycle();                              // E1
    drive(1'b0, MDU_MUL, '0, '0, '0, '0);
    end_cycle();                              // E2
    chk(!wb.valid, "flush(B): no wb while in E2");
    flush = 1'b1; flush_tag = ROB_W'(29);
    end_cycle();                              // WB 级被 m1_kill 清
    flush = 1'b0; flush_tag = '0;
    for (k = 0; k < 3; k++) begin
      chk(!wb.valid, "flush(B): E2 kill -> no wb");
      drive(1'b0, MDU_MUL, '0, '0, '0, '0);
      end_cycle();
    end

    // C) WB 可见拍同拍 flush：输出组合 gate 生效
    drive(1'b1, MDU_MUL, 64'd7, 64'd9, PREG_W'(7), ROB_W'(50));
    end_cycle();
    drive(1'b0, MDU_MUL, '0, '0, '0, '0);
    end_cycle();                              // E1
    end_cycle();                              // E2 → 下拍 wb
    chk(wb.valid && wb.rob_tag === ROB_W'(50), "flush(C): wb visible at issue+3");
    flush = 1'b1; flush_tag = ROB_W'(49);     // 本项 younger
    #1;
    chk(!wb.valid, "flush(C): same-cycle wb suppressed by comb gate");
    end_cycle();
    flush = 1'b0; flush_tag = '0;
    drive(1'b0, MDU_MUL, '0, '0, '0, '0);
    end_cycle();
    chk(!wb.valid, "flush(C): no late wb");

    // D) 不 younger（flush_tag 更新）→ 不 kill
    drive(1'b1, MDU_MUL, 64'hDEAD_BEEF_0000_0003, 64'h0000_0000_0000_0009,
          PREG_W'(9), ROB_W'(60));
    end_cycle();
    drive(1'b0, MDU_MUL, '0, '0, '0, '0);
    flush = 1'b1; flush_tag = ROB_W'(61);     // 60 < 61 → 不 younger
    end_cycle();                              // E1 拍
    flush = 1'b0; flush_tag = '0;
    end_cycle();                              // E2 拍
    chk(wb.valid && wb.rob_tag === ROB_W'(60), "flush(D): older item still writes back");
    chk(wb.data === ref_mul(MDU_MUL, 64'hDEAD_BEEF_0000_0003, 64'h0000_0000_0000_0009),
        "flush(D): data correct");
    drive(1'b0, MDU_MUL, '0, '0, '0, '0);
    end_cycle();

    // E) 跨 255→0 回绕：tag 2、flush_tag 250（模差 +8 ⇒ younger）→ 必须 kill
    drive(1'b1, MDU_MUL, 64'd11, 64'd13, PREG_W'(10), ROB_W'(2));
    end_cycle();                              // 本项已在 E1 寄存器
    flush = 1'b1; flush_tag = ROB_W'(250);
    end_cycle();
    flush = 1'b0; flush_tag = '0;
    for (k = 0; k < 4; k++) begin
      chk(!wb.valid, "flush(E): wrapped-younger item never writes back");
      drive(1'b0, MDU_MUL, '0, '0, '0, '0);
      end_cycle();
    end

    // F) 跨回绕的另一侧：tag 248、flush_tag 250（模差 -2 ⇒ 更老）→ 正常写回
    drive(1'b1, MDU_MUL, 64'd7, 64'd9, PREG_W'(11), ROB_W'(248));
    end_cycle();                              // E1
    drive(1'b0, MDU_MUL, '0, '0, '0, '0);
    flush = 1'b1; flush_tag = ROB_W'(250);
    end_cycle();                              // E2（不 younger → 不 kill）
    flush = 1'b0; flush_tag = '0;
    end_cycle();                              // WB
    chk(wb.valid && wb.rob_tag === ROB_W'(248), "flush(F): wrapped-older still writes back");
    chk(wb.data === 64'd63, "flush(F): data correct");
    drive(1'b0, MDU_MUL, '0, '0, '0, '0);
    end_cycle();

    $display("TB mul: PASS %0d, FAIL %0d", checks - errors, errors);
    if (errors != 0) $fatal(1, "tb_mul failed");
    $finish;
  end

endmodule
