// openpif_mdu_top.sv — MUL/DIV 执行块（P4 发射口 + 单一 w4 写回）
//
// 职责
//   RV64M 整数乘除的 block 级叶子 IP：把 3 拍乘法流水（`openpif_mul`）与 19 拍
//   串行除法器（`openpif_div`）接到 P4 单发射口上，并给出**唯一**的写回通道：
//     - `wb_o` → `w4`（backend.md §4/§5.1：w4 = MUL/DIV；w5 归 LSU load/AMO）。
//   写口归属在 block 内部收敛，`exec_top`/`core_top` 只看到一条 w4 通道，不会
//   把 DIV 误接到 w5 与 load/AMO 冲突（review B10）。
//
// 写回仲裁（w4 = MUL/DIV 共享）
//   MAC（CustMac）/ CMOV（CustCondMov）与 MUL 同属非 DIV 组，走同一条乘法
//   流水（3 拍、1/拍吞吐），因此这里的仲裁对它们完全不变；它们只在
//   `openpif_mul` 内多消费一个 `issue_c_i`（rd 旧值，第三读口）。
//
//   `wb_o` 的优先级：DIV > MUL（DIV 更老 —— 见下面的互斥证明）。仲裁不是概率性
//   假设，而是结构保证：`issue_ready_o` 在 `div_busy_o` 期间对 **MUL 和 DIV 一样
//   为 0**（backend.md §3.2 第 2 条「pipe_busy 期间 P4 不再接受新的 MUL/DIV」），
//   故 DIV 在飞时乘法流水里不可能有在飞项：
//     设为 X 拍 DIV 写回 ⇒ DIV 在 X-1 拍 done ⇒ div_busy 覆盖 [a+1, X-2]。
//     若同拍还有 MUL 写回，该 MUL 必须在 X-3 拍被接受，而 X-3 ∈ div_busy 区间
//     （DIV 延迟 19 ≫ 4），矛盾。故 `mul_wb.valid & div_wb.valid` 永不同时为 1；
//     `mdu_top` 仍以 DIV 优先做静态仲裁，SIM 下用断言守住该前提。
//   `pending` 语义：DIV 占住发射口期间被拒绝的 uop **留在 IQ**（ready=0、不 grant、
//   不计 replay，backend.md §3.2/§5.4），本层不做结果侧缓冲。
//
// 时钟 / 复位
//   单时钟 `clk_i`，异步低有效复位 `rst_n_i`（除法的生成核需要真复位；
//   乘法流水复用同一复位，控制 flop 显式复位）。
//
// 关键不变量
//   - I-1 发射口：`issue_ready_o = !div_busy_o`，与 `issue_op_i` **无关**（P4 独占
//     占用，MUL/DIV 同规则），valid 不依赖 ready，无组合环。上游在 ready=0 时
//     不得 `grant`（项留 IQ，不计 replay，backend.md §5.4）。
//   - I-2 op 路由互斥：`mdu_is_div(op)` 单点判定，MUL 组只进乘法流水，DIV 组
//     只进除法器；两半单元各自持有 flush 门控，`mdu_top` 不重复比较 rob_tag。
//   - I-3 写回包字段：`is_fp=0`、`fflags=0`、`exception=0`、`exc_cause=EXC_NONE`
//     ——乘除不产生异常（backend.md §9）。
//   - I-4 单条在飞只针对 DIV；MUL 无结构性冒险（1/拍吞吐）。MUL 与 DIV 的 w4
//     写回同拍互斥（上面的证明），DIV 优先。
//
// @spec-ref spec/design/microarch/backend.md §2（exec block 端口契约）
// @spec-ref spec/design/microarch/backend.md §4（写口分配：w4 = MUL/DIV、w5 = LSU）
// @spec-ref spec/design/microarch/backend.md §5.3/§5.4（MUL 3 拍流水、DIV 单条在飞）
// @spec-ref spec/design/timing_budget.d/exec.json（openpif_mdu_top / _mul / _div 条目）
// @spec-invariant 本层不产生 `ex_sys`/`ex_fpu` 信号，也不参与 `e1_res` 直通。
// @agent-caution `exec_top` 集成时：`wb_o` MUST 接到 `w4`（int PRF 写口 4）且保持
//   `rob_tag`/`dst_preg` 原样，否则 ROB 对齐与 flush 门控错位；不要接 `w5`（那是
//   LSU load/AMO 的写口，会与 load 数据冲突）。

module openpif_mdu_top import openpif_params_pkg::*, openpif_types_pkg::*,
    openpif_exec_pkg::*, openpif_mdu_pkg::*; (
    input  logic              clk_i,
    input  logic              rst_n_i,

    // ---- flush：younger（rob_younger(rob_tag, flush_tag)）的项不写回 --------
    input  logic              flush_i,
    input  logic [ROB_W-1:0]  flush_tag_i,

    // ---- P4 发射（1 uop/拍；DIV 单条在飞）---------------------------------
    input  logic              issue_valid_i,
    input  mdu_op_e           issue_op_i,
    input  logic [63:0]       issue_a_i,
    input  logic [63:0]       issue_b_i,
    // 整数第三源（I-129/I-132）：MAC 的累加数 / CMOV 的兜底值（= rd 旧值）。
    // 只有 MAC/CMOV 消费它，其余微操作在 `openpif_mul` 里不被选中。
    input  logic [63:0]       issue_c_i,
    // 第三源（累加数）的物理号：MAC 的累加数晚旁路（I-584）靠它做 tag 匹配。
    // 由 `uop_t.src_preg[2]` 送来；不带第三源的微操该号为 0（旁路恒不命中）。
    input  logic [PREG_W-1:0] issue_c_preg_i,
    input  logic [PREG_W-1:0] issue_dst_i,
    input  logic [ROB_W-1:0]  issue_rob_i,
    output logic              issue_ready_o,

    // ---- P4 占用：DIV 在飞（该拍 MUL/DIV 都不得 grant）--------------------
    output logic              div_busy_o,

    // ---- w4：MUL/DIV 共用写回（DIV 优先，同拍互斥见模块头）----------------
    output wb_pkt_t           wb_o
);

  wb_pkt_t mul_wb;
  wb_pkt_t div_wb;

  logic mul_issue;
  logic div_issue;

  // P4 独占占用：DIV 在飞期间 MUL 与 DIV 都不接受（backend.md §3.2 第 2 条）。
  assign mul_issue     = issue_valid_i && !mdu_is_div(issue_op_i) && !div_busy_o;
  assign div_issue     = issue_valid_i &&  mdu_is_div(issue_op_i) && !div_busy_o;
  assign issue_ready_o = !div_busy_o;

  // =======================================================================
  // 乘法：3 拍流水
  // =======================================================================
  openpif_mul u_mul (
      .clk_i         (clk_i),
      .rst_n_i       (rst_n_i),
      .flush_i       (flush_i),
      .flush_tag_i   (flush_tag_i),
      .issue_valid_i (mul_issue),
      .issue_op_i    (issue_op_i),
      .issue_a_i     (issue_a_i),
      .issue_b_i     (issue_b_i),
      .issue_c_i     (issue_c_i),
      .issue_c_preg_i(issue_c_preg_i),
      .issue_dst_i   (issue_dst_i),
      .issue_rob_i   (issue_rob_i),
      .wb_o          (mul_wb)
  );

  // =======================================================================
  // 除法：单条在飞，19 拍
  // =======================================================================
  openpif_div u_div (
      .clk_i         (clk_i),
      .rst_n_i       (rst_n_i),
      .flush_i       (flush_i),
      .flush_tag_i   (flush_tag_i),
      .issue_valid_i (div_issue),
      .issue_op_i    (issue_op_i),
      .issue_a_i     (issue_a_i),
      .issue_b_i     (issue_b_i),
      .issue_dst_i   (issue_dst_i),
      .issue_rob_i   (issue_rob_i),
      .busy_o        (div_busy_o),
      .wb_o          (div_wb)
  );

  // =======================================================================
  // w4 写回仲裁：DIV 优先（更老）。同拍有效在结构上不可能（模块头证明），
  // 这里用断言守住前提，防止日后改 DIV 延迟/发射规则时静默丢一条写回。
  // =======================================================================
  always_comb begin
    wb_o = mul_wb;
    if (div_wb.valid) wb_o = div_wb;
  end

`ifndef SYNTHESIS
  always_comb begin
    if (mul_wb.valid && div_wb.valid)
      $error("openpif_mdu_top: w4 writeback collision (P4 exclusivity violated)");
    // 未定义/未知微操作码不得静默落到某条写回路径：5 bit 编码的 0..23 已全部
    // 有定义（0..15 乘除/clmul，16..21 MAC，22..23 CMOV），因此这里只会捕获 X
    // （仿真期最常见的接线/复位问题）。
    if (issue_valid_i && $isunknown(issue_op_i))
      $error("openpif_mdu_top: undefined mdu_op issued");
  end
`endif

endmodule
