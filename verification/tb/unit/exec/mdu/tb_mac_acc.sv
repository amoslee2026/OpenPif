// tb_mac_acc.sv — XTheadMac「累加数相关性 1 周期」定向 TB（I-584 / gate G-ISA-XA-2）
//
// 被测承诺（`spec/ip/isa.md §2.7` / R3S1 §3.2.1）：
//   MULA/MULS/MULAW/MULSW/MULAH/MULSH 的延迟按「累加数相关性」分档 ——
//   rd（累加数）由**前一条**指令（发射后 1 拍）产生时，消费者仍可发射，
//   累加数在 E2 捕获 / M1 输入由 w4 寄存器 `wb_q` 晚旁路换掉（此时发射口读到的
//   `issue_c_i` 是陈旧值）。非累加相关时延迟不变（`MDU_MUL_LAT` = 3 个寄存器级）。
//
// 换名模型（关键）：`mula rd,rs1,rs2,rd` 链上每条都写**新**物理号 P_k，而它的
// 累加数是 P_{k-1} ⇒ 旁路必须按 `issue_c_preg_i`（= src_preg[2]）匹配，不能拿
// 消费者自己的 `issue_dst_i`。本 TB 显式给每条不同的 dst / acc preg，与真实
// rename 一致。
//
// 覆盖
//   P1 非累加相关：背靠背独立 MUL，逐拍核对延迟（3 拍可见）与数据 —— 证明
//      晚旁路**不改变**外部可见延迟（i10 逐位的前提）；
//   P2 累加相关、间隔 1 拍（本承诺）：链式累加、`issue_c_i` **故意灌陈旧垃圾值**
//      （真实核里就是 IQ 早唤醒后读到的旧 PRF 值）；结果必须等于链值；
//   P3 间隔 2 拍、`issue_c_i` 也灌垃圾（晚旁路的 E2 捕获窗口）；
//   P3b 间隔 2 拍、`issue_c_i` 给正确值（经典路径）：不得被旁路污染；
//   P4 随机混合：6 条 MAC × 随机操作数 × 随机间隔（1/2 拍），与参考链逐位比对；
//   P5 flush：被 kill 的生产者不得通过晚旁路喂给消费者（两者都不写回）；
//   P6 门控：CMOV 的兜底值来自 `issue_c_i`（E1 组合选择），**不得**被晚旁路改写；
//   P7 同拍但累加数来自别的物理号（无相关性）：`issue_c_i` 正常使用。
//
// 时序约定（与 tb_mul/tb_mac 一致）：本拍输入在 posedge 之后驱动，本拍末尾
// 采样；第 k 拍驱动的项在「第 k+2 拍末尾」可见（`MDU_MUL_LAT` = 3 个寄存器级）。
//
// 判据：TB mac_acc: PASS n, FAIL 0。
`timescale 1ns/1ps
module tb_mac_acc;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_mdu_pkg::*;

  int checks = 0;
  int errors = 0;

  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin
      errors++;
      if (errors < 30) $display("FAIL %s", nm);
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
  logic [PREG_W-1:0] issue_c_preg;
  logic [PREG_W-1:0] issue_dst;
  logic [ROB_W-1:0]  issue_rob;
  wb_pkt_t           wb;

  openpif_mul dut (
      .clk_i          (clk),
      .rst_n_i        (rst_n),
      .flush_i        (flush),
      .flush_tag_i    (flush_tag),
      .issue_valid_i  (issue_valid),
      .issue_op_i     (issue_op),
      .issue_a_i      (issue_a),
      .issue_b_i      (issue_b),
      .issue_c_i      (issue_c),
      .issue_c_preg_i (issue_c_preg),
      .issue_dst_i    (issue_dst),
      .issue_rob_i    (issue_rob),
      .wb_o           (wb)
  );

  // ---- 参考模型（与 tb_mac 同一口径：宽度截断点 = 「先加再 sext.w」）------
  function automatic logic [63:0] ref_mac(input mdu_op_e op,
                                          input logic [63:0] a,
                                          input logic [63:0] b,
                                          input logic [63:0] c);
    logic signed [63:0] p, acc, sum;
    logic               sub;
    acc = $signed(c);
    sub = mdu_mac_sub(op);
    unique case (op)
      MDU_MULA, MDU_MULS: begin
        p   = $signed(a) * $signed(b);
        sum = sub ? acc - p : acc + p;
        return sum;
      end
      MDU_MULAW, MDU_MULSW: begin
        p   = $signed({{32{a[31]}}, a[31:0]}) * $signed({{32{b[31]}}, b[31:0]});
        sum = sub ? acc - p : acc + p;
        return {{32{sum[31]}}, sum[31:0]};
      end
      MDU_MULAH, MDU_MULSH: begin
        p   = $signed({{48{a[15]}}, a[15:0]}) * $signed({{48{b[15]}}, b[15:0]});
        sum = sub ? acc - p : acc + p;
        return {{32{sum[31]}}, sum[31:0]};
      end
      default: return 64'd0;
    endcase
  endfunction

  // ---- 驱动 / 采样 -------------------------------------------------------
  task automatic end_cycle();
    @(posedge clk);
    #1;
  endtask

  task automatic idle();
    issue_valid  = 1'b0;
    issue_op     = MDU_MULA;
    issue_a      = '0;
    issue_b      = '0;
    issue_c      = '0;
    issue_c_preg = '0;
    issue_dst    = '0;
    issue_rob    = '0;
  endtask

  task automatic drive(input logic v, input mdu_op_e op, input logic [63:0] a,
                       input logic [63:0] b, input logic [63:0] c,
                       input logic [PREG_W-1:0] c_preg,
                       input logic [PREG_W-1:0] dst, input logic [ROB_W-1:0] rob);
    issue_valid  = v;
    issue_op     = op;
    issue_a      = a;
    issue_b      = b;
    issue_c      = c;
    issue_c_preg = c_preg;
    issue_dst    = dst;
    issue_rob    = rob;
  endtask

  // ---- 逐拍流水登记：第 k 拍发射的项在第 k+2 拍末尾比对 -------------------
  localparam int MAXI = 4096;
  logic              d_valid [MAXI];
  logic [63:0]       d_data  [MAXI];   // 期望写回数据（DUT 无关的参考链）
  logic [PREG_W-1:0] d_dst   [MAXI];
  logic [ROB_W-1:0]  d_rob   [MAXI];
  int                nstep = 0;
  // 吞吐/延迟计数（P8）：wb 出现的采样序号与个数
  int                wb_n = 0, wb_first = -1, wb_last = -1;

  // 采样：本拍驱动（或空闲）后，比对 2 拍前那一项。
  task automatic run_cycle(input logic v, input mdu_op_e op, input logic [63:0] a,
                           input logic [63:0] b, input logic [63:0] c,
                           input logic [PREG_W-1:0] c_preg,
                           input logic [PREG_W-1:0] dst, input logic [ROB_W-1:0] rob,
                           input logic [63:0] exp_data);
    d_valid[nstep] = v;
    d_data [nstep] = exp_data;
    d_dst  [nstep] = dst;
    d_rob  [nstep] = rob;
    if (v) drive(v, op, a, b, c, c_preg, dst, rob);
    else   idle();
    end_cycle();
    if (wb.valid) begin
      wb_n++;
      if (wb_first < 0) wb_first = nstep;
      wb_last = nstep;
    end
    if (nstep >= MDU_MUL_LAT - 1) begin
      int t;
      t = nstep - (MDU_MUL_LAT - 1);
      if (d_valid[t]) begin
        chk(wb.valid, $sformatf("step %0d: wb.valid expected (data %016x)",
                                t, d_data[t]));
        if (wb.valid) begin
          chk(wb.data === d_data[t],
              $sformatf("step %0d: data got %016x exp %016x",
                        t, wb.data, d_data[t]));
          chk(wb.dst_preg === d_dst[t] && wb.rob_tag === d_rob[t],
              $sformatf("step %0d: tag got dst=%0d rob=%0d exp dst=%0d rob=%0d",
                        t, wb.dst_preg, wb.rob_tag, d_dst[t], d_rob[t]));
          chk(wb.is_fp === 1'b0 && wb.fflags === 5'd0 && wb.exception === 1'b0 &&
              wb.exc_cause === EXC_NONE, $sformatf("step %0d: sideband dirty", t));
        end
      end else begin
        chk(!wb.valid, $sformatf("step %0d: unexpected wb while idle (rob=%0d data=%016x dvalid=%0d drob=%0d)",
                                 t, wb.rob_tag, wb.data, d_valid[t-1], d_rob[t-1]));
      end
    end
    nstep++;
  endtask

  task automatic nop_cycle();
    run_cycle(1'b0, MDU_MULA, '0, '0, '0, PREG_W'(0), PREG_W'(0), ROB_W'(0), 64'd0);
  endtask

  // 尾巴：把流水排空（最后 2 项也要比对）
  task automatic drain(input int n);
    for (int i = 0; i < n; i++) nop_cycle();
  endtask

  // ---- 确定性 PRNG -------------------------------------------------------
  logic [63:0] rng = 64'h1234_5678_9ABC_DEF1;
  function automatic logic [63:0] rnd();
    rng = rng ^ (rng << 13);
    rng = rng ^ (rng >> 7);
    rng = rng ^ (rng << 17);
    return rng;
  endfunction

  function automatic mdu_op_e mac_op_at(input int i);
    unique case (i % 6)
      0: return MDU_MULA;
      1: return MDU_MULS;
      2: return MDU_MULAW;
      3: return MDU_MULSW;
      4: return MDU_MULAH;
      default: return MDU_MULSH;
    endcase
  endfunction

  // 链式累加的换名模型：第 k 条读 P_{k-1}、写 P_k。
  function automatic logic [PREG_W-1:0] chain_preg(input int base, input int k);
    return PREG_W'(base + k);
  endfunction

  // 陈旧累加数的哨兵：真实核里早唤醒后 `issue_c_i` 就是这个（任意旧值）。
  localparam logic [63:0] STALE0 = 64'hDEAD_BEEF_5A5A_0001;
  localparam logic [63:0] STALE1 = 64'h0BAD_F00D_C3C3_0002;

  int k, opi, cyc, prev_cyc, step_gap;
  logic [63:0] chain;

  initial begin
    rst_n = 1'b0;
    flush = 1'b0;
    flush_tag = '0;
    idle();
    repeat (3) @(posedge clk);
    #1 rst_n = 1'b1;
    drain(2);

    // =====================================================================
    // P1 非累加相关：背靠背独立 MUL —— 延迟/数据都不变
    // =====================================================================
    begin : p1
      logic [63:0] ea [8];
      logic [63:0] av [8];
      logic [63:0] bv [8];
      for (k = 0; k < 8; k++) begin
        av[k] = rnd();
        bv[k] = rnd();
        ea[k] = $signed(av[k]) * $signed(bv[k]);   // MUL = 低 64 位
      end
      for (k = 0; k < 8; k++)
        run_cycle(1'b1, MDU_MUL, av[k], bv[k], 64'd0, PREG_W'(0),
                  PREG_W'(40 + k), ROB_W'(k), ea[k]);
      drain(3);
    end

    // =====================================================================
    // P2 累加相关、间隔 1 拍（本承诺）：issue_c 灌陈旧垃圾
    // =====================================================================
    for (opi = 0; opi < 6; opi++) begin : p2
      mdu_op_e     op;
      logic [63:0] init, av, bv;
      op   = mac_op_at(opi);
      init = rnd();
      av   = rnd();
      bv   = rnd();
      chain = ref_mac(op, av, bv, init);
      // 第 0 条：累加数还没人写（PREG 60，链头）→ issue_c 就是真值
      run_cycle(1'b1, op, av, bv, init, PREG_W'(60),
                chain_preg(70 + 16 * opi, 0), ROB_W'(0), chain);
      for (k = 1; k < 16; k++) begin
        av    = rnd();
        bv    = rnd();
        chain = ref_mac(op, av, bv, chain);
        // 间隔 1 拍：此刻 rd 的新值还在生产者的 M1 里，issue_c 只能是陈旧值
        run_cycle(1'b1, op, av, bv, (k[0] ? STALE0 : STALE1),
                  chain_preg(70 + 16 * opi, k - 1),
                  chain_preg(70 + 16 * opi, k), ROB_W'(k), chain);
      end
      drain(3);
    end

    // =====================================================================
    // P3 间隔 2 拍、issue_c 也灌垃圾（E2 捕获窗口）
    // =====================================================================
    for (opi = 0; opi < 6; opi++) begin : p3
      mdu_op_e     op;
      logic [63:0] init, av, bv;
      op   = mac_op_at(opi);
      init = rnd();
      av   = rnd();
      bv   = rnd();
      chain = ref_mac(op, av, bv, init);
      run_cycle(1'b1, op, av, bv, init, PREG_W'(61),
                chain_preg(80 + 16 * opi, 0), ROB_W'(40), chain);
      nop_cycle();
      for (k = 1; k < 10; k++) begin
        av    = rnd();
        bv    = rnd();
        chain = ref_mac(op, av, bv, chain);
        run_cycle(1'b1, op, av, bv, (k[0] ? STALE0 : STALE1),
                  chain_preg(80 + 16 * opi, k - 1),
                  chain_preg(80 + 16 * opi, k), ROB_W'(40 + k), chain);
        nop_cycle();
      end
      drain(3);
    end

    // =====================================================================
    // P3b 间隔 2 拍、issue_c 给正确值（经典路径）—— 不被旁路污染
    // =====================================================================
    for (opi = 0; opi < 6; opi++) begin : p3b
      mdu_op_e     op;
      logic [63:0] init, av, bv;
      op   = mac_op_at(opi);
      init = rnd();
      av   = rnd();
      bv   = rnd();
      chain = ref_mac(op, av, bv, init);
      run_cycle(1'b1, op, av, bv, init, PREG_W'(62),
                chain_preg(120 + 16 * opi, 0), ROB_W'(90), chain);
      nop_cycle();
      for (k = 1; k < 10; k++) begin
        av    = rnd();
        bv    = rnd();
        chain = ref_mac(op, av, bv, chain);
        run_cycle(1'b1, op, av, bv, chain, chain_preg(120 + 16 * opi, k - 1),
                  chain_preg(120 + 16 * opi, k), ROB_W'(90 + k), chain);
        nop_cycle();
      end
      drain(3);
    end

    // =====================================================================
    // P4 随机混合：6 条 MAC × 随机操作数 × 随机间隔（1/2 拍）
    // =====================================================================
    begin : p4
      logic [63:0] av, bv, ex, c_in;
      bit          insert_idle;
      chain    = rnd();
      prev_cyc = -8;
      cyc      = 0;
      for (k = 0; k < 300; k++) begin
        av  = rnd();
        bv  = rnd();
        opi = k % 6;
        if (k == 0) chain = rnd();
        step_gap = cyc - prev_cyc;
        // 只有「与上一条相距 1 拍」才必须靠晚旁路（issue_c 必为陈旧值）；
        // 其余距离由外部给正确值（真实核里此时 PRF/前递已可读）。
        c_in = (step_gap == 1) ? (k[0] ? STALE0 : STALE1) : chain;
        ex   = ref_mac(mac_op_at(opi), av, bv, chain);  // 期望值用链值（与 issue_c 无关）
        run_cycle(1'b1, mac_op_at(opi), av, bv, c_in,
                  chain_preg(160, k - 1), chain_preg(160, k), ROB_W'(k), ex);
        cyc++;
        prev_cyc = cyc - 1;
        chain    = ex;
        insert_idle = (rnd()[0] == 1'b1);
        if (insert_idle) begin
          nop_cycle();
          cyc++;
        end
      end
      drain(3);
    end

    // =====================================================================
    // P5 flush：生产者被 kill 时不得通过晚旁路喂消费者
    // =====================================================================
    begin : p5
      // 生产者 rob=20、消费者 rob=21（累加数 preg=30，间隔 1 拍）。
      // flush_tag=19 一直保持到两条都排空（覆盖 E2 / M1 / WB 三处门控）。
      drive(1'b1, MDU_MULA, 64'd7, 64'd9, 64'd11, PREG_W'(30),
            PREG_W'(5), ROB_W'(20));
      end_cycle();
      drive(1'b1, MDU_MULA, 64'd3, 64'd5, STALE0, PREG_W'(5),
            PREG_W'(6), ROB_W'(21));
      end_cycle();
      chk(!wb.valid, "P5: no wb in E1");
      flush = 1'b1; flush_tag = ROB_W'(19);
      idle();
      for (int i = 0; i < 4; i++) begin
        chk(!wb.valid, $sformatf("P5: killed item must not write back (cycle %0d)", i));
        end_cycle();
      end
      flush = 1'b0; flush_tag = '0;
      chk(!wb.valid, "P5: killed consumer must not write back (no bypass leak)");
      end_cycle();
      chk(!wb.valid, "P5: pipe empty after flush");
    end

    // =====================================================================
    // P6 门控：CMOV 的兜底值走 issue_c（E1 选择），不得被晚旁路改写
    // =====================================================================
    begin : p6
      logic [63:0] rr, cc, aa;
      rr = $signed(64'h0000_0000_0000_0100) * $signed(64'h0000_0000_0000_0100);
      cc = 64'h7777_6666_5555_4444;
      aa = 64'h0123_4567_89AB_CDEF;
      // MUL 写 dst=7；下一拍 CMOV 的兜底值是 issue_c（acc preg=7 恰好指向它）。
      run_cycle(1'b1, MDU_MUL, 64'h100, 64'h100, 64'd0, PREG_W'(0),
                PREG_W'(7), ROB_W'(70), rr);
      run_cycle(1'b1, MDU_CMOVEQZ, aa, 64'd0, cc, PREG_W'(7), PREG_W'(8),
                ROB_W'(71), aa);      // b==0 → rd = rs1
      run_cycle(1'b1, MDU_CMOVNEZ, aa, 64'd0, cc, PREG_W'(7), PREG_W'(8),
                ROB_W'(72), cc);      // b==0 → rd 不变 = issue_c = cc
      drain(3);
    end

    // =====================================================================
    // P7 间隔 1 拍但累加数来自别的物理号（无相关性）：issue_c 正常使用
    // =====================================================================
    begin : p7
      logic [63:0] av, bv, c0, e0, e1;
      av = 64'd6;  bv = 64'd7;  c0 = 64'd100;
      e0 = ref_mac(MDU_MULA, av, bv, c0);              // 142
      run_cycle(1'b1, MDU_MULA, av, bv, c0, PREG_W'(50),
                PREG_W'(11), ROB_W'(80), e0);
      bv = 64'd9;
      e1 = ref_mac(MDU_MULA, av, bv, 64'd5);           // acc preg 50 ≠ 11 → 59
      run_cycle(1'b1, MDU_MULA, av, bv, 64'd5, PREG_W'(50),
                PREG_W'(12), ROB_W'(81), e1);
      drain(3);
    end

    // =====================================================================
    // P8 周期计数：10 条累加相关链（间隔 1 拍）必须 1 条/拍出结果
    // =====================================================================
    begin : p8
      int s0;
      logic [63:0] init64;
      init64 = rnd();
      chain  = ref_mac(MDU_MULA, 64'd3, 64'd5, init64);
      wb_n = 0; wb_first = -1; wb_last = -1;
      s0 = nstep;
      run_cycle(1'b1, MDU_MULA, 64'd3, 64'd5, init64, PREG_W'(63),
                chain_preg(200, 0), ROB_W'(200), chain);
      for (k = 1; k < 10; k++) begin
        chain = ref_mac(MDU_MULA, 64'd3, 64'd5, chain);
        run_cycle(1'b1, MDU_MULA, 64'd3, 64'd5, STALE0,
                  chain_preg(200, k - 1), chain_preg(200, k), ROB_W'(200 + k), chain);
      end
      drain(3);
      chk(wb_n == 10, $sformatf("P8: 10 条链应恰有 10 次写回（got %0d）", wb_n));
      chk(wb_first == s0 + MDU_MUL_LAT - 1,
          $sformatf("P8: 首个写回应在发射 +%0d 拍（got %0d, s0=%0d）",
                    MDU_MUL_LAT - 1, wb_first, s0));
      chk(wb_last - wb_first == 9,
          $sformatf("P8: 累加相关链必须 1 条/拍（10 次写回跨 %0d 拍）",
                    wb_last - wb_first));
    end

    // =====================================================================
    // 结构性检查
    // =====================================================================
    chk(1'b1, "done");

    $display("TB mac_acc: PASS %0d, FAIL %0d", checks, errors);
    if (errors != 0) $fatal(1, "tb_mac_acc failed");
    $finish;
  end

endmodule
