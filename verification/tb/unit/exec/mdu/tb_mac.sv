// tb_mac.sv — XTheadMac（6 条乘累加）+ XTheadCondMov（2 条条件搬移）单元 TB
//
// 覆盖（I-129/I-132，isa.md §2.7）
//   - MULA/MULS（64 位全宽）：0/±1 累加、INT64_MIN 操作数、模 2^64 回绕
//     （`0xFFFF…FFFF × 0xFFFF…FFFF = 1`，累加 -1 → 0）、`rd == rs1`
//     （累加源与乘数同值）、连乘累加；
//   - MULAW/MULSW：操作数**先 sext.w** 再相乘（高 32 位是垃圾也不影响）、
//     结果 `sext.w(rd ± M)`；定向覆盖 `0xFFFF_FFFF × 2`、`0x8000_0000 × 2`、
//     以及 `rd ± M` 越过 32 位边界后的符号扩展（0x7FFF_FFFF + 1 → 0xFFFF_FFFF_8000_0000）；
//   - MULAH/MULSH：操作数**先 sext.h** 再相乘（规范点名的 `0xFFFF × 2` 必须是
//     -1×2 = -2，按无符号 65535×2 会得到不同的低 32 位）、结果 sext.w；
//   - CMOVEQZ/CMOVNEZ：条件成立/不成立 × 4 种形态（含 `rd == rs1`、`rd == rs2`、
//     条件源为 0/非 0、rd 旧值为负/全 1）；条件不成立时**保留 rd 旧值**（不是写 0）；
//   - 8 种 op 的确定性随机 2000 组（xorshift64 固定种子），与独立参考模型逐位比对；
//   - 延迟恒 `MDU_MUL_LAT`（= 3）拍，发射后第 1/2 拍不得有写回；1/拍吞吐；
//   - flush：younger 项在 E1/E2 各级被 kill，不产生写回；
//   - 写回包字段：`is_fp=0`、`fflags=0`、`exception=0`、`exc_cause=EXC_NONE`。
//
// DUT 是 `openpif_mdu_top`（不是单个乘法器）：这样同时证明 MAC/CMOV 被
// `mdu_is_div()` 判成「非 DIV」而走乘法流水（若误分类成 DIV，延迟会变 19 拍、
// 数据也会走除法器）。
//
// 判据：TB mac: PASS n, FAIL 0。
`timescale 1ns/1ps
module tb_mac;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_exec_pkg::*;
  import openpif_mdu_pkg::*;

  int checks = 0;
  int errors = 0;

  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin
      errors++;
      if (errors < 25) $display("FAIL %s", nm);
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
  logic [63:0]       issue_a, issue_b, issue_c;
  // 累加数物理号（I-584 晚旁路 tag）：本 TB 每项都用「链头」语义（issue_c 就是
  // 真值，无在飞生产者），故恒 0 ⇒ 旁路不命中。
  logic [PREG_W-1:0] issue_c_preg;
  logic [PREG_W-1:0] issue_dst;
  logic [ROB_W-1:0]  issue_rob;
  logic              issue_ready;
  logic              div_busy;
  wb_pkt_t           wb;

  openpif_mdu_top dut (
      .clk_i         (clk),
      .rst_n_i       (rst_n),
      .flush_i       (flush),
      .flush_tag_i   (flush_tag),
      .issue_valid_i (issue_valid),
      .issue_op_i    (issue_op),
      .issue_a_i     (issue_a),
      .issue_b_i     (issue_b),
      .issue_c_i     (issue_c),
      .issue_c_preg_i(issue_c_preg),
      .issue_dst_i   (issue_dst),
      .issue_rob_i   (issue_rob),
      .issue_ready_o (issue_ready),
      .div_busy_o    (div_busy),
      .wb_o          (wb)
  );

  // ---- 参考模型（与 DUT 的 Booth 树/64 位加法器无共享写法）---------------
  // 口径与 ISS `xtMac`/`xtCondMov` 逐位一致：d 全宽取低 64 位；w/h 先 sext 操作数，
  // 再把 `rd ± M` 的低 32 位 sext.w；CMOV 条件不成立时保留 rd 旧值。
  function automatic logic [63:0] ref_mac(input mdu_op_e op,
                                          input logic [63:0] a,
                                          input logic [63:0] b,
                                          input logic [63:0] c);
    logic signed [63:0] p, acc, sum;
    logic               sub;
    acc = $signed(c);
    sub = (op == MDU_MULS) || (op == MDU_MULSW) || (op == MDU_MULSH);
    unique case (op)
      MDU_MULA, MDU_MULS: begin
        p   = $signed(a) * $signed(b);          // 64 位回绕 = 真积的低 64 位
        sum = sub ? acc - p : acc + p;
        return sum;
      end
      MDU_MULAW, MDU_MULSW: begin
        p   = $signed({{32{a[31]}}, a[31:0]}) * $signed({{32{b[31]}}, b[31:0]});
        sum = sub ? acc - p : acc + p;
        return {{32{sum[31]}}, sum[31:0]};       // sext.w(rd ± M)
      end
      MDU_MULAH, MDU_MULSH: begin
        p   = $signed({{48{a[15]}}, a[15:0]}) * $signed({{48{b[15]}}, b[15:0]});
        sum = sub ? acc - p : acc + p;
        return {{32{sum[31]}}, sum[31:0]};
      end
      MDU_CMOVEQZ: return (b == 64'd0) ? a : c;
      MDU_CMOVNEZ: return (b != 64'd0) ? a : c;
      default:     return 64'd0;
    endcase
  endfunction

  // ---- 驱动 / 采样 -------------------------------------------------------
  // 约定与 tb_mul 一致：本拍输入在 posedge 之后设置，本拍末尾采样输出。
  task automatic end_cycle();
    @(posedge clk);
    #1;
  endtask

  task automatic drive(input logic v, input mdu_op_e op, input logic [63:0] a,
                       input logic [63:0] b, input logic [63:0] c,
                       input logic [PREG_W-1:0] dst, input logic [ROB_W-1:0] rob);
    issue_valid = v;
    issue_op    = op;
    issue_a     = a;
    issue_b     = b;
    issue_c     = c;
    issue_c_preg = '0;
    issue_dst   = dst;
    issue_rob   = rob;
  endtask

  // ---- 向量表 ------------------------------------------------------------
  localparam int MAXV = 2400;
  mdu_op_e            v_op  [MAXV];
  logic [63:0]        v_a   [MAXV];
  logic [63:0]        v_b   [MAXV];
  logic [63:0]        v_c   [MAXV];
  logic [PREG_W-1:0]  v_dst [MAXV];
  logic [ROB_W-1:0]   v_rob [MAXV];
  int                 nv = 0;

  task automatic add_vec(input mdu_op_e op, input logic [63:0] a,
                         input logic [63:0] b, input logic [63:0] c);
    v_op[nv]  = op;
    v_a[nv]   = a;
    v_b[nv]   = b;
    v_c[nv]   = c;
    v_dst[nv] = PREG_W'(nv % (1 << PREG_W));
    v_rob[nv] = ROB_W'(nv % (1 << ROB_W));
    nv++;
  endtask

  // ---- 确定性 PRNG -------------------------------------------------------
  logic [63:0] rng = 64'h0F1E_2D3C_4B5A_6978;
  function automatic logic [63:0] rnd();
    rng = rng ^ (rng << 13);
    rng = rng ^ (rng >> 7);
    rng = rng ^ (rng << 17);
    return rng;
  endfunction

  int k, idx;
  logic [63:0] e_data;

  initial begin
    rst_n = 1'b0;
    flush = 1'b0;
    flush_tag = '0;
    issue_valid = 1'b0;
    issue_op = MDU_MULA;
    issue_a = '0;
    issue_b = '0;
    issue_c = '0;
    issue_c_preg = '0;
    issue_dst = '0;
    issue_rob = '0;
    repeat (3) @(posedge clk);
    #1 rst_n = 1'b1;

    // ================= 定向：MULA / MULS（64 位全宽）=================
    begin : directed_d
      logic [63:0] m1, imin;
      m1   = 64'hFFFF_FFFF_FFFF_FFFF;
      imin = 64'h8000_0000_0000_0000;
      // 加：0 累加、±1、INT64_MIN、回绕（-1 * -1 = 1，累加 -1 → 0）
      add_vec(MDU_MULA, 64'd0, 64'd0, 64'd0);
      add_vec(MDU_MULA, 64'd3, 64'd5, 64'd7);
      add_vec(MDU_MULA, m1, m1, m1);            // 1 + (-1) = 0
      add_vec(MDU_MULA, m1, 64'd2, 64'd0);      // -2
      add_vec(MDU_MULA, imin, m1, 64'd0);       // INT64_MIN（-1 倍的 INT64_MIN 回绕）
      add_vec(MDU_MULA, imin, imin, imin);      // 2^126 的低 64 位 = 0，累加 -1 → -1
      add_vec(MDU_MULA, 64'h7FFF_FFFF_FFFF_FFFF, 64'd2, 64'h7FFF_FFFF_FFFF_FFFF);
      // 减：同组边界
      add_vec(MDU_MULS, 64'd3, 64'd5, 64'd7);
      add_vec(MDU_MULS, m1, m1, 64'd0);         // 0 - 1 = -1
      add_vec(MDU_MULS, m1, 64'd2, 64'd0);      // 0 - (-2) = 2
      add_vec(MDU_MULS, imin, m1, 64'd5);       // 5 - INT64_MIN（回绕）
      add_vec(MDU_MULS, 64'd0, 64'd0, m1);      // x - 0 = x
      // rd == rs1（累加源与乘数同值）：5 + 5*2 = 15
      add_vec(MDU_MULA, 64'd5, 64'd2, 64'd5);
      // 连乘累加：1*1 + 2*2 + 3*3 = 14（由三组向量串行构成）
      add_vec(MDU_MULA, 64'd1, 64'd1, 64'd0);
      add_vec(MDU_MULA, 64'd2, 64'd2, 64'd1);
      add_vec(MDU_MULA, 64'd3, 64'd3, 64'd5);
    end

    // ================= 定向：MULAW / MULSW（字口径）=================
    begin : directed_w
      // 高 32 位是垃圾：sext.w(0xFFFF_FFFF_0000_0002) = 2
      add_vec(MDU_MULAW, 64'hFFFF_FFFF_0000_0002, 64'h1111_1111_0000_0003, 64'd0);
      add_vec(MDU_MULAW, 64'hFFFF_FFFF_FFFF_FFFF, 64'd2, 64'd0);   // -1 * 2 = -2
      add_vec(MDU_MULAW, 64'h0000_0000_8000_0000, 64'd2, 64'd0);   // INT32_MIN * 2 → 低 32 = 0
      // `rd ± M` 越过 32 位边界 → sext.w：0x7FFF_FFFF + 1*1 = 0x8000_0000
      add_vec(MDU_MULAW, 64'd1, 64'd1, 64'h0000_0000_7FFF_FFFF);
      // 累加源只取低 32 位（高 32 位不影响结果）：0xDEAD_0000_0000_0001 + 1 = 2
      add_vec(MDU_MULAW, 64'd1, 64'd1, 64'hDEAD_BEEF_0000_0000);
      add_vec(MDU_MULSW, 64'd7, 64'd3, 64'd100);                   // 100 - 21 = 79
      add_vec(MDU_MULSW, 64'hFFFF_FFFF_FFFF_FFFF, 64'd2, 64'd0);   // 0 - (-2) = 2
      add_vec(MDU_MULSW, 64'd1, 64'd1, 64'hFFFF_FFFF_8000_0000);   // INT32_MIN - 1 → 0x7FFF_FFFF
    end

    // ================= 定向：MULAH / MULSH（半字口径）=================
    begin : directed_h
      // 规范点名的 `0xFFFF × 2`：sext.h(0xFFFF) = -1 ⇒ -2（按无符号是 131070，
      // 低 32 位不同）；高 48 位是垃圾也必须被 sext.h 覆盖。
      add_vec(MDU_MULAH, 64'hAAAA_AAAA_AAAA_FFFF, 64'h5555_5555_5555_0002, 64'd0);
      add_vec(MDU_MULAH, 64'h0000_0000_0000_FFFF, 64'd2, 64'd5);   // 5 - 2 = 3
      add_vec(MDU_MULAH, 64'hFFFF_FFFF_FFFF_8000, 64'hFFFF_FFFF_FFFF_8000, 64'd0);
      add_vec(MDU_MULAH, 64'h0000_0000_0000_7FFF, 64'd2, 64'h0000_0000_7FFF_FFFF);
      add_vec(MDU_MULSH, 64'h0000_0000_0000_0003, 64'd5, 64'd0);   // 0 - 15 = -15
      add_vec(MDU_MULSH, 64'h0000_0000_0000_FFFF, 64'd2, 64'd5);   // 5 - (-2) = 7
      add_vec(MDU_MULSH, 64'hDEAD_BEEF_DEAD_0001, 64'hDEAD_BEEF_DEAD_0001, 64'd1);
    end

    // ================= 定向：CMOVEQZ / CMOVNEZ =================
    begin : directed_cmov
      // 4 种「成立/不成立」× 2 条 × 两个方向的操作数
      add_vec(MDU_CMOVEQZ, 64'h1111_2222_3333_4444, 64'd0, 64'hAAAA_BBBB_CCCC_DDDD);
      add_vec(MDU_CMOVEQZ, 64'h1111_2222_3333_4444, 64'd1, 64'hAAAA_BBBB_CCCC_DDDD);
      add_vec(MDU_CMOVNEZ, 64'h1111_2222_3333_4444, 64'd0, 64'hAAAA_BBBB_CCCC_DDDD);
      add_vec(MDU_CMOVNEZ, 64'h1111_2222_3333_4444, 64'd1, 64'hAAAA_BBBB_CCCC_DDDD);
      // 条件源非零的边界：最高位为 1 仍算「非零」（不是比较符号）
      add_vec(MDU_CMOVEQZ, 64'd7, 64'h8000_0000_0000_0000, 64'd9);
      add_vec(MDU_CMOVNEZ, 64'd7, 64'h8000_0000_0000_0000, 64'd9);
      // rd == rs1（rd 旧值与搬移值相同，结果无歧义）
      add_vec(MDU_CMOVEQZ, 64'h5555_5555_5555_5555, 64'd0, 64'h5555_5555_5555_5555);
      // rd == rs2（条件源就是 rd 旧值）：mveqz 在 rd==0 时应取 rs1
      add_vec(MDU_CMOVEQZ, 64'h1234_5678_9ABC_DEF0, 64'd0, 64'd0);
      add_vec(MDU_CMOVNEZ, 64'h1234_5678_9ABC_DEF0, 64'd0, 64'd0);
      // rd == rs2 且非零：mveqz 不成立 → 保留旧值；mvnez 成立 → 取 rs1
      add_vec(MDU_CMOVEQZ, 64'h1234_5678_9ABC_DEF0, 64'hFEDC_BA98_7654_3210,
              64'hFEDC_BA98_7654_3210);
      add_vec(MDU_CMOVNEZ, 64'h1234_5678_9ABC_DEF0, 64'hFEDC_BA98_7654_3210,
              64'hFEDC_BA98_7654_3210);
      // rd 旧值为全 1 / 负数 / 0 三种兜底值
      add_vec(MDU_CMOVEQZ, 64'd0, 64'd1, 64'hFFFF_FFFF_FFFF_FFFF);
      add_vec(MDU_CMOVNEZ, 64'd0, 64'd0, 64'hFFFF_FFFF_FFFF_FFFF);
      add_vec(MDU_CMOVEQZ, 64'hFFFF_FFFF_FFFF_FFFF, 64'd1, 64'd0);
    end

    // ================= 确定性随机（8 种 op 轮转）=================
    for (k = 0; k < 2000; k++) begin
      mdu_op_e op;
      case (k % 8)
        0: op = MDU_MULA;
        1: op = MDU_MULS;
        2: op = MDU_MULAW;
        3: op = MDU_MULSW;
        4: op = MDU_MULAH;
        5: op = MDU_MULSH;
        6: op = MDU_CMOVEQZ;
        default: op = MDU_CMOVNEZ;
      endcase
      add_vec(op, rnd(), rnd(), rnd());
    end
    // 随机流里补一批「条件源为 0/±1」的 CMOV（随机 64 位几乎不会命中 0）
    for (k = 0; k < 64; k++) begin
      add_vec(k[0] ? MDU_CMOVNEZ : MDU_CMOVEQZ, rnd(),
              (k % 3 == 0) ? 64'd0 : ((k % 3 == 1) ? 64'd1 : 64'hFFFF_FFFF_FFFF_FFFF),
              rnd());
    end

    // ================= 背靠背发射 + 逐拍比对 =================
    // 时序约定：第 k 次迭代在 cycle k 起步处驱动、在本拍末尾采样。WB 在
    // 「发射拍 + 3」可见，故第 k 次采样对应第 k-2 条。
    for (k = 0; k < nv + MDU_MUL_LAT - 1; k++) begin
      if (k < nv) drive(1'b1, v_op[k], v_a[k], v_b[k], v_c[k], v_dst[k], v_rob[k]);
      else        drive(1'b0, MDU_MULA, '0, '0, '0, '0, '0);
      end_cycle();
      if (k < MDU_MUL_LAT - 1) begin
        checks++;
        if (wb.valid) begin
          errors++;
          $display("FAIL wb too early at sample %0d (latency < %0d)", k, MDU_MUL_LAT);
        end
      end else begin
        idx    = k - (MDU_MUL_LAT - 1);
        e_data = ref_mac(v_op[idx], v_a[idx], v_b[idx], v_c[idx]);
        checks++;
        if (!wb.valid) begin
          errors++;
          if (errors < 25)
            $display("FAIL no wb for vec %0d (op=%0d a=%016x b=%016x c=%016x)",
                     idx, v_op[idx], v_a[idx], v_b[idx], v_c[idx]);
        end else begin
          if (wb.data !== e_data) begin
            errors++;
            if (errors < 25)
              $display("FAIL data vec=%0d op=%0d a=%016x b=%016x c=%016x got=%016x exp=%016x",
                       idx, v_op[idx], v_a[idx], v_b[idx], v_c[idx], wb.data, e_data);
          end
          if (wb.dst_preg !== v_dst[idx] || wb.rob_tag !== v_rob[idx]) begin
            errors++;
            if (errors < 25)
              $display("FAIL tag vec=%0d op=%0d got dst=%0d rob=%0d exp dst=%0d rob=%0d",
                       idx, v_op[idx], wb.dst_preg, wb.rob_tag, v_dst[idx], v_rob[idx]);
          end
          if (wb.is_fp !== 1'b0 || wb.fflags !== 5'd0 || wb.exception !== 1'b0 ||
              wb.exc_cause !== EXC_NONE) begin
            errors++;
            if (errors < 25) $display("FAIL sideband fields dirty (vec=%0d)", idx);
          end
        end
      end
    end

    // ================= flush：E1 / E2 逐级 kill =================
    // A) E1 拍被 kill（本项 younger than flush_tag）→ 永不写回
    drive(1'b1, MDU_MULA, 64'd7, 64'd9, 64'd11, PREG_W'(5), ROB_W'(20));
    end_cycle();
    flush = 1'b1; flush_tag = ROB_W'(19);
    end_cycle();
    flush = 1'b0; flush_tag = '0;
    for (k = 0; k < 4; k++) begin
      chk(!wb.valid, "flush(A): MAC E1 kill -> never writes back");
      drive(1'b0, MDU_MULA, '0, '0, '0, '0, '0);
      end_cycle();
    end

    // B) E2 拍被 kill（M1/WB 级的 m1_kill 路径）
    drive(1'b1, MDU_CMOVEQZ, 64'h1111, 64'd0, 64'h2222, PREG_W'(6), ROB_W'(30));
    end_cycle();
    drive(1'b0, MDU_MULA, '0, '0, '0, '0, '0);
    end_cycle();
    chk(!wb.valid, "flush(B): no wb while CMOV in E2");
    flush = 1'b1; flush_tag = ROB_W'(29);
    end_cycle();
    flush = 1'b0; flush_tag = '0;
    for (k = 0; k < 3; k++) begin
      chk(!wb.valid, "flush(B): CMOV E2 kill -> no wb");
      drive(1'b0, MDU_MULA, '0, '0, '0, '0, '0);
      end_cycle();
    end

    // C) 不 younger（flush_tag 更新）→ 照常写回，数据正确
    drive(1'b1, MDU_MULSH, 64'd3, 64'd5, 64'd100, PREG_W'(9), ROB_W'(60));
    end_cycle();
    drive(1'b0, MDU_MULA, '0, '0, '0, '0, '0);
    flush = 1'b1; flush_tag = ROB_W'(61);
    end_cycle();
    flush = 1'b0; flush_tag = '0;
    end_cycle();
    chk(wb.valid && wb.rob_tag === ROB_W'(60), "flush(C): older MULSH still writes back");
    chk(wb.data === ref_mac(MDU_MULSH, 64'd3, 64'd5, 64'd100),
        "flush(C): MULSH data correct");
    drive(1'b0, MDU_MULA, '0, '0, '0, '0, '0);
    end_cycle();

    // ================= P9：mdu_top 上的累加数晚旁路（I-584）=================
    // 目的：证明 `openpif_mdu_top` 把 `issue_c_preg_i` 正确透传到乘法器（块级旁路
    // 在 tb_mac_acc 已逐窗口验证，这里只验接线与端到端数据）。
    begin : acc_bypass
      logic [63:0] e0, e1;
      // 第 0 条：acc 来自 preg 0x30（无在飞生产者）→ 写 preg 0x40
      drive(1'b1, MDU_MULA, 64'd3, 64'd5, 64'd100, PREG_W'(8'h40), ROB_W'(100));
      issue_c_preg = PREG_W'(8'h30);
      end_cycle();
      e0 = ref_mac(MDU_MULA, 64'd3, 64'd5, 64'd100);           // 115
      // 第 1 条：间隔 1 拍，acc = 上一条结果（preg 0x40），issue_c 故意灌陈旧值
      drive(1'b1, MDU_MULA, 64'd3, 64'd5, 64'hDEAD_BEEF_0000_0000,
            PREG_W'(8'h41), ROB_W'(101));
      issue_c_preg = PREG_W'(8'h40);
      end_cycle();
      e1 = ref_mac(MDU_MULA, 64'd3, 64'd5, e0);                // 130
      drive(1'b0, MDU_MULA, '0, '0, '0, '0, '0);
      issue_c_preg = '0;
      end_cycle();
      chk(wb.valid && wb.data === e0 && wb.dst_preg === PREG_W'(8'h40),
          "P9: mdu_top 透传 issue_c_preg_i —— 第 1 条累加结果正确");
      end_cycle();
      chk(wb.valid && wb.data === e1 && wb.dst_preg === PREG_W'(8'h41),
          "P9: 间隔 1 拍累加相关（陈旧 issue_c 被晚旁路替换）");
      drive(1'b0, MDU_MULA, '0, '0, '0, '0, '0);
      end_cycle();
      chk(!div_busy, "P9: 全程无 div_busy");
    end

    // ================= 结构性检查 =================
    // MAC/CMOV 不是 DIV：流水里不应出现 div_busy（若被误分类成 DIV，延迟变 19 拍，
    // 上面的逐拍比对会整体错位，这里再显式守一次）。
    chk(!div_busy, "MAC/CMOV never raises div_busy");
    chk(issue_ready === 1'b1, "issue_ready stays high for MAC/CMOV (no DIV in flight)");

    $display("TB mac: PASS %0d, FAIL %0d", checks, errors);
    if (errors != 0) $fatal(1, "tb_mac failed");
    $finish;
  end

endmodule
