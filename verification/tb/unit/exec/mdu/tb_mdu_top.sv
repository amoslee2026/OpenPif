// tb_mdu_top.sv — MUL/DIV 执行块集成 TB（P4 单发射口 + 单一 w4 写回）
//
// 覆盖
//   - 13 条 RV64M 指令的混合发射：确定性随机 900 拍，MUL 流水与 DIV 串行在
//     同一条发射口上交错，写回族按发射序比对（单一 scoreboard 队列）；
//   - 写口归属：MUL 与 DIV 都只经 `wb_o`（w4）写回；同拍最多 1 条，且顺序与
//     发射序一致（DUT 内部 DIV 优先仲裁的前提由 P4 独占占用保证）；
//   - 发射握手：`issue_ready_o = !div_busy_o` —— DIV 在飞期间 MUL 与 DIV 一律
//     ready=0（`pipe_busy` 期间 P4 不接受新 uop，backend.md §3.2 第 2 条）；
//   - 延迟：MUL 恒 3 拍；DIV 恒 `MDU_DIV_LAT` 拍（与单元 TB 一致）；
//   - flush：MUL 在飞（E1/E2）、DIV 在迭代中途被 kill → 对应写回不出现，
//     flush 之后新发射恢复正常；flush 门控为 wrap-safe（跨 255→0 用例）；
//   - 写回包字段：`is_fp=0`、`fflags=0`、`exception=0`、`exc_cause=EXC_NONE`。
//
// 判据：TB mdu_top: PASS n, FAIL 0。
`timescale 1ns/1ps
module tb_mdu_top;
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
  logic [63:0]       issue_a, issue_b;
  logic [63:0]       issue_c;      // 整数第三源（MAC/CMOV 用；本 TB 恒 0）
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
      .issue_c_preg_i('0),   // 无第三源（I-584 晚旁路不命中）
      .issue_dst_i   (issue_dst),
      .issue_rob_i   (issue_rob),
      .issue_ready_o (issue_ready),
      .div_busy_o    (div_busy),
      .wb_o          (wb)
  );

  // ---- 参考模型 ----------------------------------------------------------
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
    p_ss = ea_s * eb_s;
    p_su = ea_s * $signed({64'd0, b});
    p_uu = {64'd0, a} * {64'd0, b};
    p_cl = ref_clmul_full(a, b);
    unique case (op)
      MDU_MULH:   p = p_ss;
      MDU_MULHSU: p = p_su;
      MDU_MULHU:  p = p_uu;
      MDU_CLMUL:  return p_cl[63:0];
      MDU_CLMULH: return p_cl[127:64];
      MDU_CLMULR: return p_cl[126:63];
      default:    p = p_ss;
    endcase
    if (op == MDU_MULW) return {{32{p[31]}}, p[31:0]};
    if (op == MDU_MUL)  return p[63:0];
    return p[127:64];
  endfunction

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
      res = isrem ? (word ? {{32{a[31]}}, a[31:0]} : a) : 64'hFFFF_FFFF_FFFF_FFFF;
    end else begin
      ea  = sgn ? $signed({{64{a_eff[63]}}, a_eff}) : $signed({64'd0, a_eff});
      eb  = sgn ? $signed({{64{b_eff[63]}}, b_eff}) : $signed({64'd0, b_eff});
      q   = ea / eb;
      r   = ea % eb;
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

  // ---- scoreboard：单一队列，按发射序比对（w4 一个口，结果保序）-----------
  localparam int QN = 160;
  logic [63:0]       oq_data [QN];
  logic [PREG_W-1:0] oq_dst  [QN];
  logic [ROB_W-1:0]  oq_rob  [QN];
  int                oq_head, oq_tail;

  task automatic push_wb(input logic [63:0] d, input logic [PREG_W-1:0] dst,
                         input logic [ROB_W-1:0] rob);
    oq_data[oq_tail % QN] = d;
    oq_dst[oq_tail % QN]  = dst;
    oq_rob[oq_tail % QN]  = rob;
    oq_tail++;
  endtask

  // 每拍检查 w4：最多一条，且必须与队列头一致
  task automatic check_wb(input string where);
    if (wb.valid) begin
      checks++;
      if (oq_head >= oq_tail) begin
        errors++;
        $display("FAIL %s: unexpected w4 wb rob=%0d", where, wb.rob_tag);
      end else begin
        if (wb.data !== oq_data[oq_head % QN] ||
            wb.dst_preg !== oq_dst[oq_head % QN] ||
            wb.rob_tag !== oq_rob[oq_head % QN]) begin
          errors++;
          $display("FAIL %s: w4 got data=%016x dst=%0d rob=%0d exp data=%016x dst=%0d rob=%0d",
                   where, wb.data, wb.dst_preg, wb.rob_tag,
                   oq_data[oq_head % QN], oq_dst[oq_head % QN],
                   oq_rob[oq_head % QN]);
        end
        if (wb.is_fp !== 1'b0 || wb.fflags !== 5'd0 ||
            wb.exception !== 1'b0 || wb.exc_cause !== EXC_NONE) begin
          errors++;
          $display("FAIL %s: wb sideband dirty", where);
        end
        oq_head++;
      end
    end
  endtask

  // ---- 确定性 PRNG -------------------------------------------------------
  logic [63:0] rng = 64'h5EED_1234_ABCD_0001;
  function automatic logic [63:0] rnd();
    rng = rng ^ (rng << 13);
    rng = rng ^ (rng >> 7);
    rng = rng ^ (rng << 17);
    return rng;
  endfunction

  function automatic mdu_op_e rand_mul_op(input int k);
    case (k % 8)
      0: return MDU_MUL;
      1: return MDU_MULH;
      2: return MDU_MULHSU;
      3: return MDU_MULHU;
      4: return MDU_MULW;
      5: return MDU_CLMUL;
      6: return MDU_CLMULH;
      default: return MDU_CLMULR;
    endcase
  endfunction

  function automatic mdu_op_e rand_div_op(input int k);
    case (k % 8)
      0: return MDU_DIV;
      1: return MDU_DIVU;
      2: return MDU_REM;
      3: return MDU_REMU;
      4: return MDU_DIVW;
      5: return MDU_DIVUW;
      6: return MDU_REMW;
      default: return MDU_REMUW;
    endcase
  endfunction

  // ---- 主流程 ------------------------------------------------------------
  int  k, rob_seq, n_mul, n_div;
  logic [63:0]       q_a, q_b;
  logic [PREG_W-1:0] q_dst;
  logic [ROB_W-1:0]  q_rob;
  mdu_op_e           q_op;
  bit                do_div;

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
    oq_head = 0; oq_tail = 0;
    rob_seq = 1;
    n_mul = 0; n_div = 0;
    repeat (3) @(posedge clk);
    #1 rst_n = 1'b1;

    // ================= 定向：延迟与握手 =================
    // MUL：恒 3 拍，且空闲时 ready 恒 1
    drive(1'b1, MDU_MUL, 64'h1234_5678_9ABC_DEF0, 64'h0FED_CBA9_8765_4321,
          PREG_W'(3), ROB_W'(1));
    #0.1;
    chk(issue_ready, "handshake: MUL ready high when idle");
    push_wb(ref_mul(MDU_MUL, 64'h1234_5678_9ABC_DEF0, 64'h0FED_CBA9_8765_4321),
            PREG_W'(3), ROB_W'(1));
    end_cycle();
    drive(1'b0, MDU_MUL, '0, '0, '0, '0);
    // 采样点 = 本拍末尾（下个 posedge 之后 1 ns），故「+n」= 发射拍之后的第 n 拍
    end_cycle();
    chk(!wb.valid, "latency: MUL wb low at issue+2");
    end_cycle();
    chk(wb.valid, "latency: MUL wb high at issue+3");
    check_wb("mul latency");
    chk(oq_head == oq_tail, "latency: MUL scoreboard drained");

    // DIV：ready 依赖 busy；延迟 = MDU_DIV_LAT
    drive(1'b1, MDU_DIV, 64'd1000, 64'd7, PREG_W'(4), ROB_W'(2));
    #0.1;
    chk(issue_ready, "handshake: DIV ready high when idle");
    push_wb(ref_div(MDU_DIV, 64'd1000, 64'd7), PREG_W'(4), ROB_W'(2));
    end_cycle();
    drive(1'b0, MDU_DIV, '0, '0, '0, '0);
    chk(div_busy, "div: busy after accept");
    for (k = 0; k < MDU_DIV_LAT - 2; k++) begin
      // 忙期 P4 独占：DIV 与 MUL 的 ready 都必须为 0（backend.md §3.2 第 2 条）
      drive(1'b1, MDU_DIV, 64'd9, 64'd2, PREG_W'(5), ROB_W'(9));
      #0.1;
      chk(!issue_ready, "handshake: DIV ready low while busy");
      drive(1'b1, MDU_MUL, 64'd9, 64'd2, PREG_W'(5), ROB_W'(9));
      #0.1;
      chk(!issue_ready, "handshake: MUL ready low while DIV busy (P4 exclusive)");
      drive(1'b0, MDU_MUL, '0, '0, '0, '0);
      end_cycle();
      check_wb("div wait");
    end
    chk(!div_busy, "div: busy low at completion cycle");
    end_cycle();
    check_wb("div latency");
    chk(oq_head == oq_tail, "latency: DIV scoreboard drained");
    chk(oq_tail == 2, "directed: exactly two results (1 MUL + 1 DIV) issued");

    // ================= flush：MUL（E1/E2）+ DIV（迭代中途）=================
    // 先后发射 1 条 MUL 与 1 条 DIV；随后 flush（tag 更老）→ 两者都不得写回
    drive(1'b1, MDU_MUL, 64'd77, 64'd99, PREG_W'(6), ROB_W'(50));
    end_cycle();
    drive(1'b1, MDU_DIV, 64'd12345, 64'd7, PREG_W'(7), ROB_W'(51));
    #0.1;
    chk(issue_ready, "flush: DIV accepted after MUL");
    end_cycle();
    flush = 1'b1;
    flush_tag = ROB_W'(49);
    drive(1'b0, MDU_DIV, '0, '0, '0, '0);
    end_cycle();
    flush = 1'b0;
    flush_tag = '0;
    // 20 拍内不得出现任何写回（两条都被 kill）
    for (k = 0; k < 20; k++) begin
      drive(1'b0, MDU_MUL, '0, '0, '0, '0);
      end_cycle();
      if (wb.valid) begin
        errors++;
        $display("FAIL flush: stale wb after kill (rob=%0d)", wb.rob_tag);
      end
    end
    chk(oq_head == oq_tail, "flush: kill suppressed wb");

    // flush 之后**先等 DIV 排空**再发 MUL：生成核不可中止（C=33 档端到端 36 拍），
    // 旧 TB 依赖 19 拍<20 拍窗口的巧合；`issue_ready_o = !div_busy_o` 会在排空之前
    // 拒绝 MUL，若照旧立即 push 期望写回就会假失败。
    for (k = 0; k < (MDU_DIV_LAT + 8); k++) begin
      drive(1'b0, MDU_MUL, '0, '0, '0, '0);
      end_cycle();
      if (issue_ready) k = 9999;
    end
    chk(issue_ready, "post-flush: unit idle after killed DIV drains");
    // 一条 MUL 正常写回
    drive(1'b1, MDU_MUL, 64'd6, 64'd7, PREG_W'(8), ROB_W'(60));
    push_wb(ref_mul(MDU_MUL, 64'd6, 64'd7), PREG_W'(8), ROB_W'(60));
    end_cycle();
    drive(1'b0, MDU_MUL, '0, '0, '0, '0);
    for (k = 0; k < 4; k++) begin
      end_cycle();
      check_wb("post-flush");
    end
    chk(oq_head == oq_tail, "post-flush: MUL wrote back");

    // ================= flush：跨 255→0 回绕（wrap-safe）=================
    // A) tag 2、flush_tag 250：2 在环上位于 250 之后（模差 +8）→ younger → kill。
    //    裸无符号比较 `2 > 250` 为假，会把已取消的项写回（本用例是回归点）。
    drive(1'b1, MDU_MUL, 64'd11, 64'd13, PREG_W'(11), ROB_W'(2));
    end_cycle();                              // 本项已在 E1 寄存器
    drive(1'b0, MDU_MUL, '0, '0, '0, '0);
    flush = 1'b1; flush_tag = ROB_W'(250);
    end_cycle();
    flush = 1'b0; flush_tag = '0;
    for (k = 0; k < 4; k++) begin
      if (wb.valid) begin
        errors++;
        $display("FAIL wrap(A): wrapped-younger item wrote back (rob=%0d)", wb.rob_tag);
      end
      drive(1'b0, MDU_MUL, '0, '0, '0, '0);
      end_cycle();
    end
    // B) tag 252、flush_tag 250：模差 +2 → younger → kill。
    drive(1'b1, MDU_MUL, 64'd3, 64'd5, PREG_W'(12), ROB_W'(252));
    end_cycle();
    drive(1'b0, MDU_MUL, '0, '0, '0, '0);
    flush = 1'b1; flush_tag = ROB_W'(250);
    end_cycle();
    flush = 1'b0; flush_tag = '0;
    for (k = 0; k < 4; k++) begin
      if (wb.valid) begin
        errors++;
        $display("FAIL wrap(B): wrapped-younger item wrote back (rob=%0d)", wb.rob_tag);
      end
      drive(1'b0, MDU_MUL, '0, '0, '0, '0);
      end_cycle();
    end
    // C) tag 248、flush_tag 250：模差 -2 → 更老 → 正常写回。
    drive(1'b1, MDU_MUL, 64'd7, 64'd9, PREG_W'(13), ROB_W'(248));
    end_cycle();                              // E1
    drive(1'b0, MDU_MUL, '0, '0, '0, '0);
    flush = 1'b1; flush_tag = ROB_W'(250);
    end_cycle();                              // E2（flush 作用于更老者 → 不 kill）
    flush = 1'b0; flush_tag = '0;
    end_cycle();                              // WB
    chk(wb.valid && wb.rob_tag === ROB_W'(248),
        "wrap(C): wrapped-older item still writes back");
    chk(wb.data === 64'd63, "wrap(C): data correct");
    drive(1'b0, MDU_MUL, '0, '0, '0, '0);
    end_cycle();

    // ================= 混合随机发射（900 拍）=================
    // 每拍按 PRNG 选 MUL/DIV；只在 ready 时发；一切结果进单一 scoreboard 队列。
    for (k = 0; k < 900; k++) begin
      q_op  = (rnd() % 100) < 55 ? rand_mul_op(k) : rand_div_op(k);
      do_div = mdu_is_div(q_op);
      // 周期性地注入边界操作数
      q_a = rnd();
      q_b = rnd();
      if (k % 37 == 0) q_b = 64'd0;
      if (k % 41 == 0) q_a = 64'h8000_0000_0000_0000;
      if (k % 43 == 0) q_b = 64'hFFFF_FFFF_FFFF_FFFF;
      if (k % 47 == 0) q_b = 64'd1;
      q_dst = PREG_W'(k % 512);
      q_rob = ROB_W'(rob_seq);
      rob_seq++;

      if (do_div && !div_busy) begin
        drive(1'b1, q_op, q_a, q_b, q_dst, q_rob);
        push_wb(ref_div(q_op, q_a, q_b), q_dst, q_rob);
        n_div++;
      end else if (div_busy) begin
        // P4 独占占用：忙期任何 op 的 ready 都必须为 0（含 MUL），不得接受
        drive(1'b1, MDU_MUL, q_a, q_b, q_dst, q_rob);
        #0.1;
        chk(!issue_ready, "handshake: ready low while DIV busy (random)");
        drive(1'b1, MDU_DIV, q_a, q_b, q_dst, q_rob);
        #0.1;
        chk(!issue_ready, "handshake: DIV ready low while busy (random)");
        drive(1'b0, MDU_MUL, '0, '0, '0, '0);
      end else begin
        drive(1'b1, q_op, q_a, q_b, q_dst, q_rob);
        push_wb(ref_mul(q_op, q_a, q_b), q_dst, q_rob);
        n_mul++;
      end
      end_cycle();
      check_wb("random");
    end

    // 排空：继续空转直到队列空
    for (k = 0; k < 40; k++) begin
      drive(1'b0, MDU_MUL, '0, '0, '0, '0);
      end_cycle();
      check_wb("drain");
    end
    chk(oq_head == oq_tail, "random: all results received (single w4 port)");
    $display("  mdu_top: issued mul=%0d div=%0d", n_mul, n_div);
    // 吞吐门槛随 DIV 延迟缩放：随机相位长度固定，DIV 占 36 拍（C=33）时能塞进的
    // 条数约为 19 拍时代的 19/36 ⇒ 旧的「>30」不再成立。改为与 LAT 成反比的门槛。
    chk(n_mul > ((30 * 19) / MDU_DIV_LAT), "random: exercised many MULs (P4 shared with DIV)");
    chk(n_div > ((30 * 19) / MDU_DIV_LAT), "random: exercised many DIVs");

    $display("TB mdu_top: PASS %0d, FAIL %0d", checks - errors, errors);
    if (errors != 0) $fatal(1, "tb_mdu_top failed");
    $finish;
  end

endmodule
