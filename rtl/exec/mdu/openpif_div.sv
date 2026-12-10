// openpif_div.sv — 64/64 串行整数除法器（Pif_div_seq 包装，36 拍，单条在飞）
//
// 职责
//   RV64M 八条除法指令（DIV/DIVU/REM/REMU/DIVW/DIVUW/REMW/REMUW）的数据通路：
//   生成核 `Pif_div_seq_64_64_33_0_1_1_0` 只做**无符号** 64/64 除法，本层
//   负责有符号/字宽的取绝对值—试商—符号回填，以及 RV64 的除零/溢出结果。
//
//   有符号处理（经典 sign-fixup，商负 ⟺ 两操作数异号，余数符号跟被除数）：
//     |a| / |b| = q, r（无符号核）→ 商 = (−1)^(a<0 ^ b<0) · q，余 = sign(a) · r。
//     INT64_MIN 的绝对值仍是 2^63（64 位无符号可表示），且 INT_MIN / −1 的
//     真商 2^63 回填后恰为 0x8000_0000_0000_0000 —— 与规格要求的溢出值一致，
//     不需要额外的溢出比较。
//
// 延迟 / 吞吐 / flush
//   生成核的 `IN_REG=1` 变体在 start 边沿把 `kqdvfzpx`（被除数的移位累加器）
//   预置成 `a_reg`（**上一拍**的操作数寄存器，不是当拍输入），因此必须连续两拍
//   `start`：第一拍装载 `a_reg`，第二拍才把当次被除数预置进累加器。本层因此
//   发射后连发两拍 `start`（`accept` 拍 + 下一拍），随后 32 次 radix-4 迭代
//   （C=33：每拍 2 位商，商选择锥只剩 2 级条件减，从 18 门/0.45 ns 降到 0.4 ns 内），
//   `q`/`r` 在发射后第 34 拍有效——本层用固定计数取结果（`div_cnt_q == 34`），
//   不依赖核 `ready` 电平——再寄存一拍 WB ⇒ 发射→写回可见恒为 36 拍（`MDU_DIV_LAT`）；
//   完成拍即可接受下一条，稳态吞吐 1 条/35 拍。
//   @spec-invariant 生成核不具备「单拍 start 即自洽」的能力（见上），本层不得
//   退化成单拍 start；该行为已用单元 TB 的 8 条指令边界覆盖。
//   单条在飞：`busy_o` 在完成拍即拉低，允许**同拍**接受下一条除法（背靠背
//   吞吐 35 拍/条）。flush：被 kill 的项在完成拍不产生 WB（不写 PRF），
//   但生成核无法中止，`busy_o` 保持到本次迭代自然结束——这是
//    `Pif_div_seq` 没有 abort 输入的结构限制，比 backend.md §5.4 的「≤1 拍
//   排空」差，登记在 budget/notes 中。
//
// 关键不变量
//   - I-1 除零：商 = 0xFFFF_FFFF_FFFF_FFFF、余数 = 被除数（RV64 §7.2），
//     不产生异常；判零用本层锁存的 |rs2|，不依赖生成核的 `divide_by_zero`
//     时序（该端口只作交叉检查，TB 逐组对比）。
//   - I-2 flush 比较口径与 exec_top 一致：`flush_i && rob_younger(rob_tag, flush_tag_i)`
//     （wrap-safe 模差比较，见 `openpif_exec_pkg`）
//     为 younger，取消 WB；flush 与 accept 同拍时新项直接标记为 killed。
//   - I-3 两拍 `start` 内操作数必须稳定：第一拍（accept 拍）由发射口直驱，
//     第二拍由本层锁存副本驱动；这与生成核「start 边沿采样 a/b、且累加器
//     预置上一拍 a_reg」的实现一一对应。
//
// @spec-ref spec/design/microarch/backend.md §5.4（单条在飞、除零/溢出、flush 契约）
// @spec-ref spec/design/microarch/backend.md §5.1（DIV 组结果来自 w4）
// @spec-ref rtl/gen/Pif_div_seq/README.md（64/64、CYCLES_PER_OP=33、IN_REG/OUT_REG=1）
// @spec-invariant 除法的可变延迟优化（iter 依赖被除数前导零）本 wave 不做：
//   生成核固定 32 次迭代，端到端延迟恒 36 拍；issue 侧不消费固定延迟提示
//   （`pred_lat` 只随 uop 携带），不需要 backend.md §6.1 的 VAR-DIV cancel/replay。
// @agent-caution 生成核 `enable` 必须常 1，否则迭代冻结；`start` 必须**恰好连续
//   两拍**（见上）：单拍 start 会把上一拍的 a_reg 当作被除数，前 60 位商全错；
//   超过两拍则重启迭代并丢结果。本层的 `accept || start_q` 已固定为两拍。
module openpif_div import openpif_params_pkg::*, openpif_types_pkg::*,
    openpif_exec_pkg::*, openpif_mdu_pkg::*; (
    input  logic              clk_i,
    input  logic              rst_n_i,

    // ---- flush：younger（rob_younger(rob_tag, flush_tag)）完成拍不写回 -----
    input  logic              flush_i,
    input  logic [ROB_W-1:0]  flush_tag_i,

    // ---- 发射（P4，单条在飞）---------------------------------------------
    input  logic              issue_valid_i,
    input  mdu_op_e           issue_op_i,
    input  logic [63:0]       issue_a_i,
    input  logic [63:0]       issue_b_i,
    input  logic [PREG_W-1:0] issue_dst_i,
    input  logic [ROB_W-1:0]  issue_rob_i,

    // ---- 忙：1 表示除法器在飞（完成拍即为 0，可同拍接受新项）--------------
    output logic              busy_o,

    // ---- 写回（wb_pkt_t，寄存输出）---------------------------------------
    output wb_pkt_t           wb_o
);

  // =======================================================================
  // 发射拍：按微操作做 32 位截取 / 符号扩展 / 取绝对值（组合）
  // =======================================================================
  logic        op_sgn;      // 该指令是有符号语义
  logic        op_word;     // *W 变体
  logic [63:0] a_eff, b_eff;
  logic [63:0] a_abs, b_abs;
  logic        a_neg, b_neg;
  logic        start;
  logic        div_by_zero;

  always_comb begin
    op_sgn  = mdu_op_signed(issue_op_i);
    op_word = mdu_op_word(issue_op_i);

    a_eff = op_word ? (op_sgn ? {{32{issue_a_i[31]}}, issue_a_i[31:0]}
                               : {32'd0, issue_a_i[31:0]})
                    : issue_a_i;
    b_eff = op_word ? (op_sgn ? {{32{issue_b_i[31]}}, issue_b_i[31:0]}
                               : {32'd0, issue_b_i[31:0]})
                    : issue_b_i;

    a_neg = op_sgn && a_eff[63];
    b_neg = op_sgn && b_eff[63];
    a_abs = a_neg ? (~a_eff + 64'd1) : a_eff;
    b_abs = b_neg ? (~b_eff + 64'd1) : b_eff;
    div_by_zero = (b_eff == 64'd0);
  end

  // =======================================================================
  // 生成核：无符号 64/64，radix-4，固定 32 次迭代
  // 操作数在 accept 拍直接由发射口驱动，第二拍由锁存副本驱动（start 需两拍）。
  // =======================================================================
  logic [63:0] core_q, core_r;
  // 生成核的 divide_by_zero 仅作交叉检查（TB 对拍其与本地 b==0 一致）；RTL 语义
  // 用本层自算的除零标志，避免依赖厂商内部的时序口径。
  /* verilator lint_off UNUSEDSIGNAL */
  logic        core_dbz;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0] core_a, core_b;

  Pif_div_seq_64_64_33_0_1_1_0 u_div_core (
      .clk           (clk_i),
      .rst_n         (rst_n_i),
      .enable        (1'b1),
      .start         (start),
      .a             (core_a),
      .b             (core_b),
      .quotient      (core_q),
      .remainder     (core_r),
      .divide_by_zero(core_dbz),
      // 核 `ready` 是内部计数器的溢出位拼出的电平（不是「q/r 同拍有效」的握手），
      // 完成判断用本层固定计数（见 `done`），故不接。
      .ready         ()
  );

  // =======================================================================
  // 在飞状态：单条在飞 + kill 标记 + 操作数/符号/目的地锁存
  // =======================================================================
  logic              busy_q;
  logic              killed_q;
  logic              word_q;       // *W 变体
  logic              rem_q;        // 取余数
  logic              qneg_q;       // 商需要取负（两操作数异号）
  logic              rneg_q;       // 余数需要取负（被除数为负）
  logic              dbz_q;        // 本次除零
  logic [63:0]       a_q;          // 原始被除数（除零余数 / 取负基准）
  logic [63:0]       a_lat, b_lat; // 幅值副本（第二拍 start 驱动）
  logic              start_q;      // 第二拍 start（第二拍用锁存操作数）
  logic [PREG_W-1:0] dst_q;
  logic [ROB_W-1:0]  rob_q;

  logic done;          // 本次除法在**本拍**完成（结果在核输出上有效）
  logic kill_inflight; // 本拍 flush 命中在飞项
  logic accept;
  logic kill_at_issue;

  // 固定延迟计数取结果：C=33 核的 `ready` 是由 txjt2skl 溢出位拼出来的电平
  // （仅在最后一拍之后回绕才抬高），与 q/r 有效拍的关系依赖生成器内部计数器
  // 位宽，**不作为完成判据**；本层按实测的端到端拍数取结果。
  logic [7:0] div_cnt_q;
  assign done          = busy_q && (div_cnt_q == 8'd34);
  assign kill_inflight = flush_i && busy_q && rob_younger(rob_q, flush_tag_i);
  // 完成拍不置忙：允许同拍接受下一条（生成核 ready 是电平）
  assign busy_o        = busy_q && !done;
  assign accept        = issue_valid_i && mdu_is_div(issue_op_i) && !busy_o;
  assign kill_at_issue = flush_i && rob_younger(issue_rob_i, flush_tag_i);

  // 两拍 start：accept 拍用当拍操作数，下一拍用锁存副本
  assign start  = accept || start_q;
  assign core_a = start_q ? a_lat : a_abs;
  assign core_b = start_q ? b_lat : b_abs;

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      busy_q   <= 1'b0;
      killed_q <= 1'b0;
      start_q  <= 1'b0;
      div_cnt_q <= 8'd0;
      word_q   <= 1'b0;
      rem_q    <= 1'b0;
      qneg_q   <= 1'b0;
      rneg_q   <= 1'b0;
      dbz_q    <= 1'b0;
      a_q      <= '0;
      a_lat    <= '0;
      b_lat    <= '0;
      dst_q    <= '0;
      rob_q    <= '0;
    end else if (accept) begin
      busy_q   <= 1'b1;
      start_q  <= 1'b1;
      div_cnt_q <= 8'd0;
      killed_q <= kill_at_issue;
      word_q   <= op_word;
      rem_q    <= mdu_op_is_rem(issue_op_i);
      qneg_q   <= a_neg ^ b_neg;
      rneg_q   <= a_neg;
      dbz_q    <= div_by_zero;
      a_q      <= issue_a_i;
      a_lat    <= a_abs;
      b_lat    <= b_abs;
      dst_q    <= issue_dst_i;
      rob_q    <= issue_rob_i;
    end else begin
      start_q  <= 1'b0;
      div_cnt_q <= div_cnt_q + 8'd1;
      if (done) begin
        busy_q   <= 1'b0;
        killed_q <= 1'b0;
      end else if (kill_inflight) begin
        killed_q <= 1'b1;   // 生成核不可中止：只撤销 WB，busy 保持到迭代结束
      end
    end
  end

  // =======================================================================
  // 完成拍：符号回填 + 除零/溢出 + 字宽收敛
  // =======================================================================
  logic [63:0] q_mag, r_mag;
  logic [63:0] quot, rem;
  logic [63:0] res;

  always_comb begin
    q_mag = core_q;
    r_mag = core_r;

    if (dbz_q) begin
      // RV64：除零 → 商全 1，余数 = 被除数；无异常。
      quot = 64'hFFFF_FFFF_FFFF_FFFF;
      rem  = a_q;
    end else begin
      quot = qneg_q ? (~q_mag + 64'd1) : q_mag;
      rem  = rneg_q ? (~r_mag + 64'd1) : r_mag;
    end

    res = rem_q ? rem : quot;
    // *W：结果取低 32 位的符号扩展（DIVUW/REMUW 也是 sext32）。
    if (word_q) res = {{32{res[31]}}, res[31:0]};
  end

  // ---- WB 寄存器（完成拍的后一拍写回）-----------------------------------
  wb_pkt_t wb_q;

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      wb_q <= '0;
    end else begin
      wb_q.valid     <= done && !killed_q && !kill_inflight;
      wb_q.rob_tag   <= rob_q;
      wb_q.dst_preg  <= dst_q;
      wb_q.data      <= res;
      wb_q.is_fp     <= 1'b0;
      wb_q.fflags    <= 5'd0;
      wb_q.exception <= 1'b0;
      wb_q.exc_cause <= EXC_NONE;
      wb_q.exc_tval  <= '0;
      wb_q.exc_tval_hi <= '0;
    end
  end

  // 输出组合再 gate 一次（flush 与 WB 同拍时 young 结果不得写 PRF）。
  always_comb begin
    wb_o       = wb_q;
    wb_o.valid = wb_q.valid && !(flush_i && rob_younger(wb_q.rob_tag, flush_tag_i));
  end

endmodule
