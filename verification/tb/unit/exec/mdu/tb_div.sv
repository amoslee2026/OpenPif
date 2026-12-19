// tb_div.sv — 整数除法器单元 TB（8 条指令的边界 + 随机 + busy/flush）
//
// 覆盖
//   - DIV/DIVU/REM/REMU/DIVW/DIVUW/REMW/REMUW 的定向边界：
//     除零（商全 1 / 余数=被除数）、INT64_MIN / −1（溢出→INT_MIN）、
//     INT32_MIN / −1（÷字宽 → sext32(0x8000_0000)）、符号组合（±÷±）、
//     0/x、x/x、x/1、x/−1、2^63 / 3、全 1 被除数；
//   - 确定性随机 300 组（xorshift64，固定种子）覆盖 8 条指令，与 128 位有符号
//     参考模型（SV 内建 / 与 %，不共享 DUT 的绝对值/符号回填算法）逐组比对；
//   - 延迟与忙：发射后恒 `MDU_DIV_LAT` 拍写回（C=33 档为 35）；`busy_o` 覆盖迭代期，
//     完成拍即为 0；
//   - 单条在飞：busy 期间再给 DIV 不得被接受（不得多出写回）；MUL 组微操作
//     不得被除法器接受；
//   - flush：迭代中途 kill（younger）→ 无写回且 busy 保持到本次迭代结束；
//     完成拍 kill → 无写回；flush_tag 更新（不 younger）→ 正常写回。
//
// 判据：TB div: PASS n, FAIL 0。
`timescale 1ns/1ps
module tb_div;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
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
  logic [63:0]       issue_a, issue_b;
  logic [PREG_W-1:0] issue_dst;
  logic [ROB_W-1:0]  issue_rob;
  logic              busy;
  wb_pkt_t           wb;

  openpif_div dut (
      .clk_i         (clk),
      .rst_n_i       (rst_n),
      .flush_i       (flush),
      .flush_tag_i   (flush_tag),
      .issue_valid_i (issue_valid),
      .issue_op_i    (issue_op),
      .issue_a_i     (issue_a),
      .issue_b_i     (issue_b),
      .issue_dst_i   (issue_dst),
      .issue_rob_i   (issue_rob),
      .busy_o        (busy),
      .wb_o          (wb)
  );

  // ---- 参考模型（128 位有符号 / 与 %，与 DUT 的幅值算法无关）-------------
  function automatic logic [63:0] ref_div(input mdu_op_e op,
                                          input logic [63:0] a,
                                          input logic [63:0] b);
    logic signed [127:0] ea, eb, q, r;
    logic [63:0] a_eff, b_eff, res;
    logic        sgn, word, isrem;

    sgn   = mdu_op_signed(op);
    word  = mdu_op_word(op);
    isrem = mdu_op_is_rem(op);

    if (word) begin
      a_eff = sgn ? {{32{a[31]}}, a[31:0]} : {32'd0, a[31:0]};
      b_eff = sgn ? {{32{b[31]}}, b[31:0]} : {32'd0, b[31:0]};
    end else begin
      a_eff = a;
      b_eff = b;
    end

    if (b_eff == 64'd0) begin
      // RV64 §7.2：除零 → 商全 1、余数 = 被除数；不产生异常。
      res = isrem ? (word ? {{32{a[31]}}, a[31:0]} : a) : 64'hFFFF_FFFF_FFFF_FFFF;
    end else begin
      // 有符号按符号扩展、无符号按零扩展（否则无符号大数会被当成负数）
      ea = sgn ? $signed({{64{a_eff[63]}}, a_eff}) : $signed({64'd0, a_eff});
      eb = sgn ? $signed({{64{b_eff[63]}}, b_eff}) : $signed({64'd0, b_eff});
      q  = ea / eb;
      r  = ea % eb;
      res = isrem ? r[63:0] : q[63:0];
      if (word) res = {{32{res[31]}}, res[31:0]};
    end
    return res;
  endfunction

  // ---- 驱动 / 采样 -------------------------------------------------------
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

  // 跑一条除法：返回写回次数 nwb、首次写回延迟 lat（发射拍之后的第几拍可见）、
  // 写回包 got。
  // flush_at >= 0 时，在第 flush_at 次采样所在拍注入 flush（t=0 为发射拍的下一拍）。
  task automatic one_div(input  mdu_op_e           op,
                         input  logic [63:0]       a,
                         input  logic [63:0]       b,
                         input  logic [PREG_W-1:0] dst,
                         input  logic [ROB_W-1:0]  rob,
                         input  int                flush_at,
                         input  logic [ROB_W-1:0]  ftag,
                         output wb_pkt_t           got,
                         output int                nwb,
                         output int                lat);
    nwb = 0;
    lat = -1;
    got = '0;
    chk(!busy, "one_div: 起点必须空闲");
    drive(1'b1, op, a, b, dst, rob);
    end_cycle();
    drive(1'b0, MDU_DIV, '0, '0, '0, '0);
    // 观察窗随 MDU_DIV_LAT 走（C=33 时 LAT=35；旧的 21 是 C=17 时代的硬编码窗口）
    for (int t = 0; t < (MDU_DIV_LAT + 6); t++) begin
      if (flush_at >= 0 && t == flush_at) begin
        flush     = 1'b1;
        flush_tag = ftag;
      end
      end_cycle();
      flush = 1'b0;
      flush_tag = '0;
      if (wb.valid) begin
        nwb++;
        got = wb;
        if (lat < 0) lat = t + 2;   // 第 t 次采样在 cycle c+2+t
      end
    end
  endtask

  // 判定一条指令的结果
  task automatic check_one(input mdu_op_e op, input logic [63:0] a,
                           input logic [63:0] b, input string nm);
    wb_pkt_t got;
    int nwb, lat;
    logic [63:0] exp;
    one_div(op, a, b, PREG_W'(7), ROB_W'(21), -1, '0, got, nwb, lat);
    exp = ref_div(op, a, b);
    checks++;
    if (nwb != 1) begin
      errors++;
      $display("FAIL %s: wb count=%0d (exp 1) op=%0d a=%016x b=%016x",
               nm, nwb, op, a, b);
    end else if (got.data !== exp) begin
      errors++;
      $display("FAIL %s: op=%0d a=%016x b=%016x got=%016x exp=%016x",
               nm, op, a, b, got.data, exp);
    end else if (got.dst_preg !== PREG_W'(7) || got.rob_tag !== ROB_W'(21)) begin
      errors++;
      $display("FAIL %s: tag got dst=%0d rob=%0d exp dst=7 rob=21",
               nm, got.dst_preg, got.rob_tag);
    end else if (got.is_fp !== 1'b0 || got.exception !== 1'b0) begin
      errors++;
      $display("FAIL %s: sideband dirty", nm);
    end
    checks++;
    if (lat != MDU_DIV_LAT) begin
      errors++;
      $display("FAIL %s: latency=%0d (exp %0d)", nm, lat, MDU_DIV_LAT);
    end
  endtask

  // ---- 确定性 PRNG -------------------------------------------------------
  logic [63:0] rng = 64'hC0FF_EE12_3456_789A;
  function automatic logic [63:0] rnd();
    rng = rng ^ (rng << 13);
    rng = rng ^ (rng >> 7);
    rng = rng ^ (rng << 17);
    return rng;
  endfunction

  // ---- 主流程 ------------------------------------------------------------
  int      k, nwb, lat, busy_cnt;
  wb_pkt_t got;
  logic [63:0] i64min, i64max, ones, i32min_sext, i32max_sext;

  initial begin
    rst_n = 1'b0;
    flush = 1'b0;
    flush_tag = '0;
    issue_valid = 1'b0;
    issue_op = MDU_DIV;
    issue_a = '0;
    issue_b = '0;
    issue_dst = '0;
    issue_rob = '0;
    repeat (3) @(posedge clk);
    #1 rst_n = 1'b1;

    i64min      = 64'h8000_0000_0000_0000;
    i64max      = 64'h7FFF_FFFF_FFFF_FFFF;
    ones        = 64'hFFFF_FFFF_FFFF_FFFF;
    i32min_sext = 64'hFFFF_FFFF_8000_0000;
    i32max_sext = 64'h0000_0000_7FFF_FFFF;

    // ================= 定向边界 =================
    check_one(MDU_DIV,  64'd100, 64'd7,          "div 100/7");
    check_one(MDU_DIV,  -64'sd100, 64'd7,        "div -100/7");
    check_one(MDU_DIV,  64'd100, -64'sd7,        "div 100/-7");
    check_one(MDU_DIV,  -64'sd100, -64'sd7,      "div -100/-7");
    check_one(MDU_REM,  -64'sd100, 64'd7,        "rem -100%7");
    check_one(MDU_REM,  64'd100, -64'sd7,        "rem 100%-7");
    check_one(MDU_REMU, 64'd100, 64'd7,          "remu 100%7");
    check_one(MDU_DIVU, 64'd100, 64'd7,          "divu 100/7");

    // 除零：商全 1、余数=被除数（8 条全覆盖）
    check_one(MDU_DIV,   64'd1,  64'd0, "div by zero");
    check_one(MDU_DIVU,  64'd1,  64'd0, "divu by zero");
    check_one(MDU_DIV,   -64'sd1, 64'd0, "div -1/0");
    check_one(MDU_DIV,   i64min, 64'd0, "div INT_MIN/0");
    check_one(MDU_REM,   64'd12345, 64'd0, "rem by zero");
    check_one(MDU_REMU,  ones, 64'd0, "remu by zero");
    check_one(MDU_DIVW,  i32min_sext, 64'd0, "divw by zero");
    check_one(MDU_REMW,  64'hFFFF_FFFF_FFFF_ABCD, 64'd0, "remw by zero (sext32)");
    check_one(MDU_DIVUW, 64'hFFFF_FFFF_FFFF_FFFF, 64'd0, "divuw by zero");
    check_one(MDU_REMUW, 64'h0000_0000_DEAD_BEEF, 64'd0, "remuw by zero (sext32)");

    // 溢出：INT_MIN / −1 → INT_MIN；REM → 0
    check_one(MDU_DIV,  i64min, -64'sd1, "div INT_MIN/-1 overflow");
    check_one(MDU_REM,  i64min, -64'sd1, "rem INT_MIN/-1 overflow");
    check_one(MDU_DIVW, i32min_sext, -64'sd1, "divw INT32_MIN/-1 overflow");
    check_one(MDU_REMW, i32min_sext, -64'sd1, "remw INT32_MIN/-1 overflow");

    // 符号/边界组合
    check_one(MDU_DIV,  64'd0, 64'd5,   "div 0/5");
    check_one(MDU_REM,  64'd0, 64'd5,   "rem 0/5");
    check_one(MDU_DIV,  i64min, 64'd1,  "div INT_MIN/1");
    check_one(MDU_DIV,  i64min, 64'd2,  "div INT_MIN/2");
    check_one(MDU_DIV,  i64min, 64'd3,  "div INT_MIN/3");
    check_one(MDU_REM,  i64min, 64'd3,  "rem INT_MIN%3");
    check_one(MDU_DIVU, ones, 64'd2,    "divu allones/2");
    check_one(MDU_DIVU, ones, 64'd1,    "divu allones/1");
    check_one(MDU_REMU, ones, 64'd2,    "remu allones%2");
    check_one(MDU_DIV,  i64max, i64min, "div MAX/INT_MIN");
    check_one(MDU_REM,  i64max, i64min, "rem MAX%INT_MIN");
    check_one(MDU_DIV,  i64min, i64min, "div INT_MIN/INT_MIN");
    check_one(MDU_DIV,  64'd7, 64'd7,   "div 7/7");
    check_one(MDU_DIV,  -64'sd7, 64'd7, "div -7/7");
    check_one(MDU_REM,  -64'sd7, 64'd7, "rem -7%7");

    // 字宽指令：截断与 sext32
    check_one(MDU_DIVW,  64'h0000_0000_FFFF_FF9C, 64'd7, "divw -100/7");
    check_one(MDU_DIVW,  64'hDEAD_BEEF_0000_0064, 64'd7, "divw 100/7 (high junk)");
    check_one(MDU_REMW,  64'h0000_0000_FFFF_FF9C, 64'd7, "remw -100%7");
    check_one(MDU_DIVUW, 64'hFFFF_FFFF_FFFF_FFFF, 64'd2, "divuw 0xFFFFFFFF/2");
    check_one(MDU_REMUW, 64'hFFFF_FFFF_FFFF_FFFF, 64'd2, "remuw 0xFFFFFFFF%2");
    check_one(MDU_DIVU,  64'hFFFF_FFFF_FFFF_FFFF, 64'd3, "divu allones/3");
    // MUL 组微操作不得被除法器接受（拒绝路径在 busy 段单独断言）。

    // ================= 确定性随机 =================
    for (k = 0; k < 300; k++) begin
      mdu_op_e op;
      logic [63:0] a, b;
      case (k % 8)
        0: op = MDU_DIV;
        1: op = MDU_DIVU;
        2: op = MDU_REM;
        3: op = MDU_REMU;
        4: op = MDU_DIVW;
        5: op = MDU_DIVUW;
        6: op = MDU_REMW;
        default: op = MDU_REMUW;
      endcase
      a = rnd();
      b = rnd();
      // 每 11 组强制一个边界操作数，保证除零/溢出/极小除数被覆盖
      if (k % 11 == 0) b = 64'd0;
      if (k % 17 == 0) b = 64'hFFFF_FFFF_FFFF_FFFF;
      if (k % 23 == 0) a = 64'h8000_0000_0000_0000;
      if (k % 29 == 0) b = 64'd1;
      if (k % 31 == 0) b = 64'h8000_0000_0000_0000;
      one_div(op, a, b, PREG_W'(k % 512), ROB_W'(k % 256), -1, '0, got, nwb, lat);
      checks++;
      if (nwb != 1) begin
        errors++;
        if (errors < 25)
          $display("FAIL rnd k=%0d: wb count=%0d op=%0d a=%016x b=%016x",
                   k, nwb, op, a, b);
      end else if (got.data !== ref_div(op, a, b)) begin
        errors++;
        if (errors < 25)
          $display("FAIL rnd k=%0d: op=%0d a=%016x b=%016x got=%016x exp=%016x",
                   k, op, a, b, got.data, ref_div(op, a, b));
      end
    end

    // ================= busy / 单条在飞 =================
    // 发射一条长除法，逐拍数 busy；busy 期间反复给「有效」DIV、空闲时给 MUL，
    // 二者都不得被接受（不得出现第二条 DIV 的写回）。
    begin
      logic [ROB_W-1:0] rob0;
      int rejected_div, nwb_seen, stray;
      rob0 = ROB_W'(200);
      chk(!busy, "busy: idle before issue");
      drive(1'b1, MDU_DIV, 64'hDEAD_BEEF_1234_5678, 64'd3, PREG_W'(11), rob0);
      end_cycle();
      drive(1'b0, MDU_DIV, '0, '0, '0, '0);
      busy_cnt     = 0;
      rejected_div = 0;
      nwb_seen     = 0;
      stray        = 0;
      for (int t = 0; t < 40; t++) begin
        if (busy) begin
          drive(1'b1, MDU_DIV, 64'd9, 64'd2, PREG_W'(12), ROB_W'(201));
          rejected_div++;
        end else begin
          drive(1'b1, MDU_MUL, 64'd9, 64'd2, PREG_W'(13), ROB_W'(202));
        end
        end_cycle();
        if (busy) busy_cnt++;
        if (wb.valid) begin
          nwb_seen++;
          checks++;
          if (wb.rob_tag !== rob0 ||
              wb.data !== ref_div(MDU_DIV, 64'hDEAD_BEEF_1234_5678, 64'd3)) begin
            errors++;
            $display("FAIL busy: unexpected wb rob=%0d data=%016x", wb.rob_tag, wb.data);
          end
        end
        if (wb.valid && wb.rob_tag !== rob0) stray++;
      end
      // busy 在 c+1..c+(LAT-2) 为高（LAT-2 拍），采样从 c+2 起 → LAT-3 次
      chk(busy_cnt == MDU_DIV_LAT - 3, "busy: high for LAT-2 cycles");
      chk(rejected_div > 0, "busy: tried re-issue during busy");
      chk(nwb_seen == 1, "busy: exactly one writeback (no second div accepted)");
      chk(stray == 0, "busy: MUL op never accepted by divider");
      drive(1'b0, MDU_DIV, '0, '0, '0, '0);
      end_cycle();
      chk(!busy, "busy: free after completion");
    end

    // ================= 背靠背吞吐：完成拍即可接受下一条 =================
    // 采样时序同 one_div：第 t 次采样发生在 c+2+t（c = 发射拍起点），
    // 故发射→写回可见下标 = MDU_DIV_LAT-1，背靠背间隔同为 MDU_DIV_LAT。
    begin
      int  t, wb1, wb2;
      bit  prev_busy, issued2;
      chk(!busy, "b2b: idle");
      drive(1'b1, MDU_DIVU, 64'd1000, 64'd7, PREG_W'(1), ROB_W'(10));
      end_cycle();                                  // → c+1
      wb1       = -1;
      wb2       = -1;
      prev_busy = 1'b1;                             // c+1 起 busy=1
      issued2   = 1'b0;
      // 窗口覆盖两次除法（背靠背）：2×LAT + 余量（旧 60 是 C=17/LAT=19 时代的硬编码）
      for (t = 0; t < (2 * MDU_DIV_LAT + 10); t++) begin
        // 每拍先撤销发射，只在「busy 由 1 变 0」的完成拍打一拍 issue（验证
        // 完成拍即可接受新项），后续拍保持 0，避免灌入多条。
        drive(1'b0, MDU_DIVU, '0, '0, '0, '0);
        if (prev_busy && !busy && !issued2) begin
          drive(1'b1, MDU_DIVU, 64'd2000, 64'd7, PREG_W'(2), ROB_W'(11));
          issued2 = 1'b1;
        end
        prev_busy = busy;
        end_cycle();
        if (wb.valid) begin
          checks++;
          if (wb1 < 0) begin
            wb1 = t;
            if (wb.data !== 64'd1000 / 64'd7 || wb.rob_tag !== ROB_W'(10)) begin
              errors++;
              $display("FAIL b2b: first result rob=%0d data=%0d", wb.rob_tag, wb.data);
            end
          end else begin
            wb2 = t;
            if (wb.data !== 64'd2000 / 64'd7 || wb.rob_tag !== ROB_W'(11)) begin
              errors++;
              $display("FAIL b2b: second result rob=%0d data=%0d", wb.rob_tag, wb.data);
            end
          end
        end
      end
      chk(wb1 == MDU_DIV_LAT - 2, "b2b: first result at issue+LAT");
      chk(wb2 >= 0, "b2b: second div accepted in completion cycle");
      chk(wb2 - wb1 == MDU_DIV_LAT - 1, "b2b: back-to-back interval == LAT-1");
      chk(!busy, "b2b: idle after both");
    end

    // ================= flush 契约 =================
    // A) 迭代中途 kill（younger）：无写回，busy 保持到本次迭代结束
    one_div(MDU_DIV, 64'h1234_5678_9ABC_DEF0, 64'd7, PREG_W'(3), ROB_W'(100),
            5, ROB_W'(99), got, nwb, lat);
    chk(nwb == 0, "flush(A): mid-iteration kill -> no wb");
    chk(!busy, "flush(A): unit drains by iteration end");

    // B) 完成拍 kill：本拍 wb 被抑制
    one_div(MDU_DIV, 64'h0BAD_F00D_0000_0001, 64'd3, PREG_W'(4), ROB_W'(110),
            MDU_DIV_LAT - 2, ROB_W'(109), got, nwb, lat);
    chk(nwb == 0, "flush(B): completion-cycle kill -> no wb");

    // C) flush_tag 更新（本项不 younger）：正常写回
    one_div(MDU_DIV, 64'd999, 64'd7, PREG_W'(5), ROB_W'(120),
            5, ROB_W'(121), got, nwb, lat);
    chk(nwb == 1 && got.data === 64'd999 / 64'd7, "flush(C): older item unaffected");

    // D) 迭代中途 kill 后可以立即发起新一条（busy 已释放）
    one_div(MDU_DIV, 64'd500, 64'd9, PREG_W'(6), ROB_W'(130), 3, ROB_W'(129),
            got, nwb, lat);
    chk(nwb == 0, "flush(D): killed");
    one_div(MDU_DIV, 64'd500, 64'd9, PREG_W'(6), ROB_W'(131), -1, '0,
            got, nwb, lat);
    chk(nwb == 1 && got.data === 64'd55 && lat == MDU_DIV_LAT,
        "flush(D): next div after kill works");

    // E) 跨 255→0 回绕 kill：tag 2、flush_tag 250（模差 +8 ⇒ younger）→ 无写回
    one_div(MDU_DIV, 64'd777, 64'd7, PREG_W'(8), ROB_W'(2),
            5, ROB_W'(250), got, nwb, lat);
    chk(nwb == 0, "flush(E): wrapped-younger item killed");

    // F) 跨回绕的另一侧：tag 248、flush_tag 250（模差 -2 ⇒ 更老）→ 正常写回
    one_div(MDU_DIV, 64'd777, 64'd7, PREG_W'(9), ROB_W'(248),
            5, ROB_W'(250), got, nwb, lat);
    chk(nwb == 1 && got.data === 64'd111 && got.rob_tag === ROB_W'(248),
        "flush(F): wrapped-older item still writes back");

    $display("TB div: PASS %0d, FAIL %0d", checks - errors, errors);
    if (errors != 0) $fatal(1, "tb_div failed");
    $finish;
  end

endmodule
