// openpif_fe_stream_check.sv — 取指流不变量检查器（core 级永久回归）
//
// 职责
//   在 **ibuf 写口**（fetch_pipe 侧）和 **F1 组边界**（pc_gen → fetch_pipe）上逐拍
//   断言取指流"单调、无重叠、无空洞、无重复交付"：
//     1. `uop-stream`：ibuf 写入的每条指令的 pc 必须等于 `prev_pc + prev_len`
//        （组内顺序、跨组连续）。唯一例外是**可解释的跳转**：重定向目标
//        （trap / E1 误预测 / F3 精预测改道）、`ptaken` 指令自带的 ptarget、
//        fence.i 重取、loop buffer 旁路。解释不了的不连续 ⇒ 重复或空洞。
//     2. `chunk-trunc`：一拍的交付块在组内预测 taken（`al_bt`）时必须在分支处
//        收尾：任何 lane 的 pc 都不得越过 `al_branch_pc`。这一条直接锁住 I-54
//        （F3 锁存把截断点覆盖成 0 → 整行含错误路径一起交付）。
//     3. `stitch`：行尾跨 64 B 的 32 bit 指令前半（`w_stitch_*`）一旦产生，必须
//        由后继组以该 pc 交付；被静默跳过 ⇒ 跨行指令永不退休。
//     4. `f1-group`：相邻 F1 组的起点必须是 `prev_pc + prev_bytes`（顺序推进 /
//        行末的下一组），或前一组预测 taken 的目标，或重定向目标。
//
//   两处输入口径（不是放宽，是把 RTL 的真实语义说清楚）：
//     * 取指 fault 组只产生**一条占位条目**（`wr_exc_i[0]`：pc = 组起始 PC、
//       len 固定 2 B、inst = 0，见 fe_align 的 fault 分支与 frontend.md §11）。
//       它的 pc 仍是真实取指 PC（照旧比对），但 len 不是指令长度 ⇒ 游标推进到
//       "未知"，由下一个真实交付块/jq 重定向重新对齐。旧实现按 pc+2 推进，
//       于是 Sv39 异常用例里"fault 条目之后再取指"必然被误判成空洞。
//     * 白名单（fence.i 重取 / loop 旁路）的 credit 带**来源与发放拍**台账，
//       I-175 反例守卫按台账判定（见文件末与 T4/T5/T6 定向用例）。
//
//   违规时 `$error` 打印周期、前/后 pc、len、F3 决策（sel 的 branch_pc 与
//   br_mask/br_slots/dir/need_redir/latch）以及最近 N 个事件的环形缓冲。
//
// 用法（verification/tb/core/openpif_core_dut_rtl.sv 内已实例化，随真核构建自动生效）：
//   无需 plusarg；违规即 `$error`。`+fe_chk_verbose` 额外打印被白名单的跳转。
//   事件环转储与 `+fe_chk_dbg` / `+fe_chk_wr_from` 的打印在 `fe_stream_probe.sv`。
//
// @spec-invariant（I-567）**判定里不得出现拍号比较**：本检查器的每条判据都必须只由
//   事件顺序（组序号 / credit 台账 / flush 与重定向事件）决定。历史上 GUARD(b) 用
//   「credit 发放拍 < 上一个被采信组的拍号」判过期，于是**任何无关的时序改动**都会
//   改变 m3_csr_cov / m3_xt_pair 的结论（改一改 freelist 就能把两例刷绿）——那既是
//   假绿也是假红。现行口径：credit 的事件窗口 = 发放 → 之后**第一个**被采信的 F1 组；
//   组自洽 ⇒ credit 当场作废，组不连续 ⇒ 消费它。
//
// @spec-ref spec/design/microarch/frontend.md §5（对齐/拼接/ibuf 记账）
// @spec-ref spec/design/microarch/frontend.md §8（重定向时序）
// @agent-caution 本检查器只读 DUT 内部信号（层次引用在 wrapper 里完成），不参与
//   功能路径；fetch_pipe 改信号名时只需同步 wrapper 的连线。
module openpif_fe_stream_check
  import openpif_params_pkg::*;
  import openpif_fe_types_pkg::*;
#(
    // 违规处理：1 = `$error`（整核回归，默认行为不变）；0 = 只计数 + 打印，
    // 供定向 TB（verification/tb/unit/frontend/tb_fe_stream_check.sv）构造"必须报违规"的
    // 场景——`$error` 在 Verilator 里等价于断言失败并 `$stop`，无法在同一进程
    // 内继续驱动下一场景。
    parameter bit FATAL = 1'b1
) (
    input  logic                    clk_i,
    input  logic                    rst_n_i,

    // ---- F1 组（进入 fetch_pipe 的取指组）-------------------------------
    input  logic                    f1_acc_i,      // 本拍被 F2 / flush 采走
    input  logic [VA_W-1:0]         f1_pc_i,
    input  logic [6:0]              f1_bytes_i,    // 本组起始 PC → 64 B 行末
    input  logic                    f1_bt_i,       // 随组携带的预测 taken
    input  logic [VA_W-1:0]         f1_btgt_i,
    input  logic                    f1_loop_hit_i,

    // ---- 对齐扫描产物（F4 装载拍）--------------------------------------
    input  logic                    al_ld_i,
    input  logic [3:0]              al_cnt_i,
    input  logic [FETCH_INST-1:0][VA_W-1:0] al_lane_pc_i,
    input  logic [FETCH_INST-1:0][1:0]      al_lane_len_i,
    input  logic                    al_bt_i,
    input  logic [VA_W-1:0]         al_bpc_i,
    input  logic                    al_more_i,     // 12 条上限：本块不是组尾
    // 取指 fault 组：对齐扫描**不扫描**，只产出一条占位条目（pc = 组起始 PC、
    // 不是一条指令的起点语义）。占位条目不得参与 chunk-trunc/chunk-tail 检查，
    // 与 ibuf 写流侧 `wr_exc_i[0]` 的处理一致。
    input  logic                    al_fault_i,
    input  logic                    w_stitch_valid_i,
    input  logic [VA_W-1:0]         w_stitch_pc_i,

    // ---- ibuf 写口（pipe 侧）--------------------------------------------
    input  logic                    wr_valid_i,
    input  logic                    wr_ready_i,
    input  logic [3:0]              wr_cnt_i,
    input  logic [FETCH_INST-1:0][VA_W-1:0] wr_pc_i,
    input  logic [FETCH_INST-1:0][1:0]      wr_len_i,
    input  logic [FETCH_INST-1:0]           wr_ptaken_i,
    input  logic [FETCH_INST-1:0][VA_W-1:0] wr_ptgt_i,
    input  logic [FETCH_INST-1:0][2:0]      wr_ftq_i,
    // 取指 fault 组的占位条目（每组只可能 lane0 有效）：pc = 组起始 PC，
    // len = 2 B 占位值，inst = 0 —— 不是一条指令的交付，游标不可推进。
    input  logic [FETCH_INST-1:0]           wr_exc_i,
    input  logic                    loop_wr_i,     // loop buffer 旁路写（白名单）

    // ---- 重定向来源 -----------------------------------------------------
    input  logic                    e1_valid_i,
    input  logic [VA_W-1:0]         e1_pc_i,
    input  logic                    trap_valid_i,
    input  logic [VA_W-1:0]         trap_pc_i,
    input  logic                    fence_i,
    input  logic                    f3_redir_i,
    input  logic [VA_W-1:0]         f3_redir_pc_i,
    input  logic                    flush_i,

    // ---- F3 精预测决策（观测 / 报错用）----------------------------------
    input  logic                    f3_align_i,
    input  logic                    f3_sel_i,
    input  logic                    f3_need_redir_i,
    input  logic                    f3_lat_i,
    input  logic [VA_W-1:0]         f3_pc_i,
    input  logic [VA_W-1:0]         f3_sel_pc_i,
    input  logic [VA_W-1:0]         f3_sel_tgt_i,
    input  logic [1:0][15:0]        f3_bm_i,
    input  logic [3:0]              f3_dir_i,
    input  logic [3:0][1:0]         f3_slots_i,
    input  logic                    stitch_valid_i,
    input  logic [VA_W-1:0]         stitch_pc_i,

    // 转储请求（寄存一拍）：违规/守卫触发时置位，交给 `fe_stream_probe` 打印事件环
    output logic                    o_dump_req
);

  localparam int EVN = 48;      // 事件环形缓冲深度
  localparam int JQN = 6;       // 重定向目标队列深度

  bit              fe_chk_verbose;
  initial fe_chk_verbose = $test$plusargs("fe_chk_verbose");

  logic [63:0]     cyc;
  bit              dump_req_c;   // 本拍发生了需要转储的事件（viol / guard）
  int              viol_n;
  logic [63:0]     first_viol_cyc;
  string           last_viol_tag;   // 最近一次违规的 tag（定向 TB 读）

  // ---- 指令流游标 -------------------------------------------------------
  bit              have_exp;
  logic [VA_W-1:0] exp_pc;

  // ---- 重定向目标队列（环形，解释下一次不连续）--------------------------
  logic [VA_W-1:0] jq [JQN];
  int              jq_w;        // 写指针
  int              jq_r;        // 读（未消费）指针
  int              allow_any;   // fence.i 重取 / loop 旁路：允许一次任意不连续

  // ---- 白名单 credit 台账（I-175 反例守卫的正确口径）--------------------
  // `allow_any` 是唯一的"允许一次任意不连续"计数（上限 2）。每条 credit 同时登记
  // **发放来源**与**发放拍**，用与上限同深度的 FIFO 与计数一一对应：
  //   * 来源 `AC_FENCE`：fence.i 重取。fence.i 把取指拉回 fence 之后的 PC，而
  //     检查器只有 `fence_i` 脉冲、拿不到那个 PC ⇒ 只能白名单一次。
  //   * 来源 `AC_LOOP`：loop buffer 的旁路写 / 命中。命中拍 pipe 的 F1 组被抑制，
  //     流的位置由循环体决定，检查器同样无法建模。
  //   两者都是**合法**的取指流断点；旧守卫只认 loop，于是把 fence 造成的断点
  //   一律判成"白名单被滥用"（ACT 全量里 115 例正是这样误报的）。
  //
  // 但 credit 仍然不能无限期有效：它解释的是"**发放之后**的第一处断点"。F1 组
  // 一旦被采信过，之后出现的断点只能由那之后发生的 fence/loop 解释；用过期的
  // credit 去吞断点，等于把 f1-group 检查放成真空 —— 这正是 I-175 要防的。
  // 因此反例守卫改成两条可判定的判据（见下方 GUARD）：
  //   (a) 计数与台账必须同步（`allow_any == ac_n`）。任何"只加计数、不登记来源"
  //       的新白名单入口都会当场报红：白名单不得凭空产生。
  //   (b) f1-group 消费的 credit 必须在 `f1_acc_cyc_q`（上一个被采信的 F1 组所在
  //       拍）之后发放，否则判为过期 credit ⇒ 报红。
  // 定向用例见 verification/tb/unit/frontend/tb_fe_stream_check.sv T4/T5/T6。
  localparam int ACN = 2;       // credit 上限（与 allow_any 的饱和值一致）
  localparam logic [1:0] AC_FENCE = 2'd0;
  localparam logic [1:0] AC_LOOP  = 2'd1;
  logic [1:0]      ac_src [ACN];
  logic [63:0]     ac_cyc [ACN];
  int              ac_w;        // 发放指针
  int              ac_r;        // 消费指针
  int              ac_n;        // 未消费条数（应恒等于 allow_any）
  int              guard_n;     // 反例守卫触发次数（定向 TB 读）
  logic [63:0]     f1_acc_cyc_q;// 上一个被采信的 F1 组的拍号
  logic [63:0]     wl_cyc;      // 最近一次被消费的 credit 的发放拍（报错/审计用）
  logic [1:0]      wl_src;      // 被消费的那条 credit 的来源
  int              wl_f1_n, wl_f1_fence_n, wl_f1_loop_n;   // 统计（final 打印）
  int              wl_wr_n, wl_wr_fence_n, wl_wr_loop_n;
  int              fault_n;     // 取指 fault 占位条目数（游标重置次数，审计用）
  int              ac_acc [ACN];// 发放时已采信的 F1 组数（排障：credit 跨了几组）
  int              wl_exp_n;    // 到期作废（未能解释任何断点）的 credit 数
  bit              cr_granted_now;  // 本拍刚发放过 credit（当拍不作废）
  bit              post_flush_q;    // 上一拍发生过 flush（本拍的首个组 = 重锚点）
  int              f1_acc_n;    // 已采信的 F1 组累计数
  bit              bd_ok;       // 排障：本拍 F1 组边界是否自洽

  task automatic cr_grant(input logic [1:0] src);
    if (allow_any < 2) begin       // 饱和：超额事件不再增记账（与旧口径一致）
      allow_any     = allow_any + 1;
      cr_granted_now = 1'b1;
      ac_src[ac_w] = src;
      ac_cyc[ac_w] = cyc;
      ac_acc[ac_w] = f1_acc_n;
      ac_w = (ac_w + 1) % ACN;
      ac_n = ac_n + 1;
    end
  endtask

  // 消费一条 credit。`have=0` 表示计数与台账不同步（台账里没有对应条目）。
  task automatic cr_take(output logic [1:0] src, output logic [63:0] at,
                         output bit have);
    src  = AC_FENCE;
    at   = '0;
    have = (ac_n != 0);
    if (allow_any != 0) allow_any = allow_any - 1;
    if (have) begin
      src = ac_src[ac_r];
      at  = ac_cyc[ac_r];
      ac_r = (ac_r + 1) % ACN;
      ac_n = ac_n - 1;
    end
  endtask

  // ---- stitch 挂起 ------------------------------------------------------
  bit              st_pend;
  logic [VA_W-1:0] st_pc;

  // ---- F1 组边界 --------------------------------------------------------
  bit              f1_have;
  logic [VA_W-1:0] f1_pc_q;
  logic [6:0]      f1_bytes_q;
  bit              f1_bt_q;
  logic [VA_W-1:0] f1_btgt_q;

  // 违规上报：前 4 次带完整上下文 + 事件转储，之后只计数
  task automatic viol(input string tag,
                      input logic [VA_W-1:0] prev_pc, input logic [VA_W-1:0] cur_pc,
                      input logic [3:0] len_b);
    viol_n = viol_n + 1;
    last_viol_tag = tag;
    if (viol_n == 1) first_viol_cyc = cyc;
    if (viol_n <= 4) begin
      $display("[fe_chk] VIOLATION #%0d %s @cyc=%0d prev_pc=%h cur_pc=%h len=%0d exp=%h",
               viol_n, tag, cyc, prev_pc, cur_pc, len_b, exp_pc);
      $display("[fe_chk]   f3: align=%b sel=%b selpc=%h seltgt=%h need=%b lat=%b pc=%h bm=%h/%h dir=%h slots=%0d,%0d,%0d,%0d",
               f3_align_i, f3_sel_i, f3_sel_pc_i, f3_sel_tgt_i, f3_need_redir_i,
               f3_lat_i, f3_pc_i, f3_bm_i[0], f3_bm_i[1], f3_dir_i,
               f3_slots_i[0], f3_slots_i[1], f3_slots_i[2], f3_slots_i[3]);
      $display("[fe_chk]   redirects: e1=%b/%h trap=%b/%h f3=%b/%h flush=%b stitch=%b/%h",
               e1_valid_i, e1_pc_i, trap_valid_i, trap_pc_i, f3_redir_i,
               f3_redir_pc_i, flush_i, stitch_valid_i, stitch_pc_i);
      // 违规当拍的整束写入（lane 逐个打印）：区分"重复交付 / 空洞 / 错路径尾部"。
      $display("[fe_chk]   wr: v=%b r=%b cnt=%0d exp=%h",
               wr_valid_i, wr_ready_i, wr_cnt_i, exp_pc);
      for (int i = 0; i < FETCH_INST; i++)
        if (4'(i) < wr_cnt_i)
          $display("[fe_chk]     lane%0d pc=%h len=%0d ptaken=%b ptgt=%h ftq=%0d",
                   i, wr_pc_i[i], fe_len_bytes(wr_len_i[i]), wr_ptaken_i[i],
                   wr_ptgt_i[i], wr_ftq_i[i]);
      dump_req_c = 1'b1;
      if (FATAL)
        $error("fe_chk: fetch-stream invariant violated (%s) at cycle %0d", tag, cyc);
    end
  endtask

  // ---- I-175 反例守卫 ---------------------------------------------------
  // `why` 区分两条判据：台账不同步（白名单凭空产生）/ credit 已过期（吞掉真断点）。
  task automatic guard_viol(input string why, input logic [VA_W-1:0] pc);
    guard_n = guard_n + 1;
    if (guard_n <= 4) begin
      $display("[fe_chk] WHITELIST-MISUSE #%0d %s @cyc=%0d f1_pc=%h prev_f1_cyc=%0d credit_cyc=%0d src=%0d ac_n=%0d allow_any=%0d",
               guard_n, why, cyc, pc, f1_acc_cyc_q, wl_cyc, wl_src, ac_n, allow_any);
      dump_req_c = 1'b1;
    end
    if (FATAL)
      $error("fe_chk: whitelist misuse (%s) at cycle %0d — f1-group check would be vacuous",
             why, cyc);
  endtask

  task automatic jq_push(input logic [VA_W-1:0] pc);
    jq[jq_w] = pc;
    jq_w = (jq_w + 1) % JQN;
    if (jq_r == jq_w) jq_r = (jq_r + 1) % JQN;   // 覆盖最老项
  endtask

  // 找一个匹配的跳转解释；命中则丢弃它以及更老的解释项
  task automatic just_take(input logic [VA_W-1:0] pc, output bit hit);
    int i;
    hit = 1'b0;
    i   = jq_r;
    while (i != jq_w) begin
      if (jq[i] == pc) begin
        jq_r = (i + 1) % JQN;
        hit  = 1'b1;
        /* verilator lint_off SIDEEFFECT */
        i    = jq_w;
        /* verilator lint_on SIDEEFFECT */
      end else begin
        i = (i + 1) % JQN;
      end
    end
  endtask

  // 只查不消费：F1 组边界检查用（同一目标后面还要解释 ibuf 写流里的重取）
  function automatic bit just_peek(input logic [VA_W-1:0] pc);
    int i;
    just_peek = 1'b0;
    i = jq_r;
    while (i != jq_w) begin
      if (jq[i] == pc) just_peek = 1'b1;
      i = (i + 1) % JQN;
    end
  endfunction

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      cyc            <= '0;
      o_dump_req     <= 1'b0;
      viol_n         <= 0;
      first_viol_cyc <= '0;
      have_exp       <= 1'b0;
      exp_pc         <= '0;
      jq_w           <= 0;
      jq_r           <= 0;
      allow_any      <= 0;
      ac_w           <= 0;
      ac_r           <= 0;
      ac_n           <= 0;
      f1_acc_n       <= 0;
      f1_acc_cyc_q   <= '0;
      st_pend        <= 1'b0;
      st_pc          <= '0;
      f1_have        <= 1'b0;
      f1_pc_q        <= '0;
      f1_bytes_q     <= '0;
      f1_bt_q        <= 1'b0;
      f1_btgt_q      <= '0;
      post_flush_q   <= 1'b0;
    end else begin
      cyc <= cyc + 1;
      cr_granted_now = 1'b0;   // 本拍是否刚发放 credit（当拍不作废，见 GUARD (b')）
      o_dump_req    <= dump_req_c;
      dump_req_c     = 1'b0;

      // ---------------- stitch 产生 ----------------
      if (w_stitch_valid_i) begin
        st_pend <= 1'b1;
        st_pc   <= w_stitch_pc_i;
      end

      // ---------------- stitch 被 F1 taken 预测放弃 ----------------
      // 挂起的跨 64 B 前半只能由"stitch 所在行的下一个 64 B 组"合并交付（该组以
      // `st_pc+2` 为起点、lane0 合并出整条指令）。F1 的 uBTB 预测在组内 taken 时，
      // 下一组的 PC 是分支目标而不是顺序后继 ⇒ 这个消费组不会再来，前半随顺序流
      // 一起作废（fetch_pipe 侧 `stitch_valid_q` 也只是保持到下一个组装载，随即被
      // 覆盖）。此前只在 e1/trap/f3/flush 上清 `st_pend`，于是"F1 预测 taken 跨行"
      // 之后的第一个写块会被误判成 stitch-lost。
      //   判定保守：①本拍没有新产生的 stitch（新前半属于本拍装载的组，留给下拍
      //   自己的判定）；②本组不是消费行（`st_pc` 所在行的下一个 64 B 组）——若本
      //   组就是消费行，它仍必须交付该前半，真丢交付必须继续报错；③预测目标也不是
      //   消费行。
      //   定向用例见 verification/tb/unit/frontend/tb_fe_stream_check.sv（T1 合法放弃不报；
      //   T2 顺序跳过前半仍报 stitch-lost）。
      if (!w_stitch_valid_i && st_pend && f1_acc_i && f1_bt_i && !f1_loop_hit_i &&
          (f1_pc_i[VA_W-1:6] != (st_pc[VA_W-1:6] + 1'b1)) &&
          (f1_btgt_i[VA_W-1:6] != (st_pc[VA_W-1:6] + 1'b1))) begin
        st_pend <= 1'b0;
      end

      // ---------------- 重定向：入队解释 / 放弃 stitch ----------------
      if (e1_valid_i) begin
        jq_push(e1_pc_i);
        st_pend <= 1'b0;
      end
      if (trap_valid_i) begin
        jq_push(trap_pc_i);
        st_pend <= 1'b0;
      end
      if (f3_redir_i) begin
        // 白名单仍是"目标制"：F3 改道有两种合法形状——(a) 组内截断：被采信的
        // taken 分支随交付块带 ptaken/ptarget；(b) 晚到决策：F3 快照在本组已
        // 进 F4 之后才对齐，截断来不及生效，整行（含错误路径尾部）交付完再用
        // 改道纠正（CoreMark 启动自环 0x20↔0x2a 每次迭代都是这一形状，目标
        // 0x20 并不是任何一条已交付 ptaken）。两种情况从"目标"上不可区分，
        // 而 I-55 的整组丢失恰恰是"目标命中但组未交付"，也无法用目标区分 ⇒
        // 组归属不变量在 fetch_pipe 内部断言（f3_lat_own / f3_done_match /
        // 改道不得作废自身组），本 checker 只负责"目标不被任何白名单解释"的
        // 空洞（不含能对上 F3 目标的那一种）。
        jq_push(f3_redir_pc_i);
        st_pend <= 1'b0;      // 顺序流被合法放弃（跨行指令在错误路径上）
      end
      // @spec-why I-567（取代 I-242 的做法）：`f1_have` 现在**在 flush 时清零**。
      //   旧实现"故意不清"的原因是它与拍号版 GUARD(b) 不可同时满足；两条根因都已
      //   修掉：
      //     ① 旧 `f1_acc_i` 把 `flush_all` 吞掉的组也当成"被采信过的流进度"，于是
      //        被杀的组把游标推到它的 pc 上 —— 那不是进度（wrapper 已改成只认
      //        `f1_valid && f1_ready`）；
      //     ② GUARD(b) 用「credit 发放拍 < 上一个被采信组的拍号」判过期，拍号敏感
      //        ⇒ 任何无关时序改动都能改变结论（m3_csr_cov / m3_xt_pair 在扰动树上
      //        变绿）。现在改成**事件窗口**：credit 在它之后第一个被采信的 F1 组上
      //        要么被消费（该组需要解释），要么当场作废（该组自洽 ⇒ credit 不是它
      //        的原因）；判据里不再有任何拍号比较。
      //   代价：flush 之后必须由重定向（jq）或 credit 重新锚定 —— 这正是"被杀掉的
      //   组不算进度"的正确后果。m3_xt* 从此不再需要白名单（credits=0）即可全绿。
      if (fence_i) begin
        cr_grant(AC_FENCE);            // fence.i 重取：目标 PC 不可见 ⇒ 白名单一次
        st_pend   <= 1'b0;
      end
      // （旧的 `else if (flush_i && !e1/trap)` 分支只 `ev_push` 一条事件，事件环已迁到
      //  probe ⇒ 这里没有判据动作，整个分支删除。）
      // flush 杀掉在途组 ⇒ F1 流位置必须由重定向（或白名单）重新锚定；
      // 旧实现只在重定向时（且**故意不清**，见 I-242）改 f1_have，于是"被杀的组"
      // 仍被当成流进度（I-567 的拍号敏感来源之一）。
      if (flush_i) begin
        f1_have     <= 1'b0;
        post_flush_q <= 1'b1;      // 下一个被采信的组 = 重锚点（credit 到此作废）
      end


      // ---------------- F3 决策观测 ----------------
      if (f3_align_i) begin
        if (fe_chk_verbose)
          $display("[fe_chk] c=%0d F3 align pc=%h sel=%b selpc=%h seltgt=%h need=%b bm=%h/%h",
                   cyc, f3_pc_i, f3_sel_i, f3_sel_pc_i, f3_sel_tgt_i,
                   f3_need_redir_i, f3_bm_i[0], f3_bm_i[1]);
      end

      // ---------------- 检查 2：交付块不得越过截断点 ----------------
      // 取指 fault 组只产出一条占位条目（见 al_fault_i 注释）：不参与截断检查。
      if (al_ld_i && !al_fault_i && al_bt_i && (al_cnt_i != 4'd0)) begin
        for (int i = 0; i < FETCH_INST; i++) begin
          if ((4'(i) < al_cnt_i) && (al_lane_pc_i[i] > al_bpc_i))
            viol("chunk-trunc", al_bpc_i, al_lane_pc_i[i],
                 {1'b0, fe_len_bytes(al_lane_len_i[i])});
        end
        // 组尾（非 12 条上限切分）必须收在分支上：分支指令本身是最后一条
        if (!al_more_i) begin
          if (al_lane_pc_i[al_cnt_i - 4'd1] + 32'd4 < al_bpc_i)
            viol("chunk-tail", al_lane_pc_i[al_cnt_i - 4'd1], al_bpc_i, 4'd0);
        end
      end

      // ---------------- 检查 1 + 3：ibuf 写流 ----------------
      if (loop_wr_i) begin
        cr_grant(AC_LOOP);             // loop 旁路写：流位置由循环体决定
        have_exp  <= 1'b0;            // loop 旁路自带顺序，下一拍重新对齐
        st_pend   <= 1'b0;
      end else if (wr_valid_i && wr_ready_i && (wr_cnt_i != 4'd0)) begin
        // 同一束内的 lane 用**过程变量**推进游标（非阻塞赋值要到下一拍才生效，
        // 否则束内第 2 条起会被误判成空洞）。
        automatic logic [VA_W-1:0] exp_c = exp_pc;
        automatic bit              hev_c = have_exp;
        automatic bit              stp_c = st_pend;
        for (int i = 0; i < FETCH_INST; i++) begin
          if (4'(i) < wr_cnt_i) begin
            automatic logic [3:0] lb = {1'b0, fe_len_bytes(wr_len_i[i])};
            automatic bit         hit;
            // 取指 fault 组的占位条目（`wr_exc_i[0]`）**先于**流游标比较放行：
            // 它的 pc 是"这次取指的组起始 PC"，可能是跨页 32 bit 指令的**高半所在
            // 页**（低半在前一组行尾、高半被 PMP/翻译拒绝时的真实 fault 地址，
            // Sail `fetch_bytes` 的 `exception_context(..., granule_start)` 同口径），
            // 与游标不必相等 ⇒ 只作废游标、不比对 pc（由 jq/重定向账本解释）。
            if (wr_exc_i[0]) begin
              fault_n = fault_n + 1;
              hev_c   = 1'b0;
              stp_c   = 1'b0;
            end else if (hev_c && (wr_pc_i[i] != exp_c)) begin
              just_take(wr_pc_i[i], hit);
              if (!hit) begin
                if (allow_any != 0) begin
                  automatic logic [1:0] cs;
                  automatic logic [63:0] ct;
                  automatic bit         ch;
                  cr_take(cs, ct, ch);
                  wl_wr_n = wl_wr_n + 1;
                  if (cs == AC_FENCE) wl_wr_fence_n = wl_wr_fence_n + 1;
                  else                wl_wr_loop_n  = wl_wr_loop_n  + 1;
                  if (!ch)
                    $display("[fe_chk] WARN: credit ledger desync at ibuf consume @cyc=%0d (ac_n=%0d allow_any=%0d)",
                             cyc, ac_n, allow_any);
                  if (fe_chk_verbose)
                    $display("[fe_chk] c=%0d jump-> %h (whitelist src=%0d issued=%0d) exp=%h",
                             cyc, wr_pc_i[i], cs, ct, exp_c);
                end else begin
                  viol("uop-stream", exp_c, wr_pc_i[i], lb);
                end
              end else if (fe_chk_verbose) begin
                $display("[fe_chk] c=%0d jump-> %h (redirect) exp=%h",
                         cyc, wr_pc_i[i], exp_c);
              end
            end
            // 非 fault 条目：推进流游标（fault 条目的游标已在上面作废）。
            if (!wr_exc_i[0]) begin
              // stitch 完整性：挂起的跨行指令必须在这个 pc 上被交付
              if (stp_c) begin
                if (wr_pc_i[i] == st_pc) stp_c = 1'b0;
                else if (wr_pc_i[i] > (st_pc + 32'd3))
                  viol("stitch-lost", st_pc, wr_pc_i[i], lb);
              end
              exp_c  = wr_pc_i[i] + {{(VA_W-4){1'b0}}, lb};
              hev_c  = 1'b1;
              if (wr_ptaken_i[i]) exp_c = wr_ptgt_i[i];
            end
          end
        end
        exp_pc   <= exp_c;
        have_exp <= hev_c;
        st_pend  <= stp_c;
        // 只有 1 条也记录首 lane（ev_info 低位是 cnt）
      end

      // ---------------- 检查 4：F1 组边界 ----------------
      if (f1_acc_i) begin
        // loop 命中组的后继 PC 是 loop 缓冲的"推进/体尾回边"目标（可能向后跳到
        // 体首），检查器无法建模 ⇒ 命中拍发放一次任意不连续的 credit（与
        // `loop_wr_i` 同等对待）。非命中组仍按 prev_pc+bytes / taken 目标严格比对。
        if (f1_loop_hit_i)
          cr_grant(AC_LOOP);
        bd_ok = 1'b1;
        if (!f1_loop_hit_i && f1_have) begin
          automatic logic [VA_W-1:0] nx = f1_pc_q + {{(VA_W-7){1'b0}}, f1_bytes_q};
          automatic bit              ok = (f1_pc_i == nx) ||
                                          (f1_bt_q && (f1_pc_i == f1_btgt_q));
          if (!ok) ok = just_peek(f1_pc_i);
          bd_ok = ok;               // 本组边界是否自洽（自洽 ⇒ 未用到的 credit 作废）
          if (!ok && (allow_any != 0)) begin
            automatic logic [1:0] cs;
            automatic logic [63:0] ct;
            automatic bit         ch;
            cr_take(cs, ct, ch);
            wl_src  = cs;
            wl_cyc  = ct;
            ok      = 1'b1;
            wl_f1_n = wl_f1_n + 1;
            if (cs == AC_FENCE) wl_f1_fence_n = wl_f1_fence_n + 1;
            else                wl_f1_loop_n  = wl_f1_loop_n  + 1;
            // GUARD (a)：计数与台账必须同步 —— 否则白名单是凭空产生的。
            if (!ch)
              guard_viol("credit ledger desync (whitelist without provenance)", f1_pc_i);
            // GUARD (b)（I-567 重做）：**不看拍号**，只看"这条 credit 是不是
            // 发放之后第一个需要解释的 F1 组边界"。每条 credit 在它之后第一个
            // 被采信的 F1 组上要么被消费（该组需要解释），要么作废（该组本就
            // 自洽 ⇒ credit 不是它出现的原因）。见下方 `cred_expire` 与
            // `GUARD (b')` 的逐拍实现。
            if (fe_chk_verbose)
              $display("[fe_chk] c=%0d F1grp jump-> %h (whitelist src=%0d issued=%0d) exp=%h",
                       cyc, f1_pc_i, cs, ct, nx);
          end
          if (!ok)
            viol("f1-group", nx, f1_pc_i, {1'b0, f1_bytes_q[3:0]});
        end
        // GUARD (b')：本拍是"自洽"的 F1 组（做过比较且不需要 credit 解释）⇒ 把
        // 最早一条未消费 credit 作废（它没能在自己的窗口里解释任何东西，不允许
        // 留到后面去吞真断点）。窗口 = 发放 → 它之后第一个被采信的 F1 组，
        // **判据与拍号无关**（只看事件顺序）。
        if (((f1_have && bd_ok) || post_flush_q) && (ac_n != 0) && !cr_granted_now) begin
          automatic logic [1:0] xs;
          automatic logic [63:0] xt;
          automatic bit         xh;
          cr_take(xs, xt, xh);
          wl_exp_n = wl_exp_n + 1;
        end
        post_flush_q <= 1'b0;      // 重锚点只用一次
        f1_have      <= 1'b1;
        f1_pc_q      <= f1_pc_i;
        f1_bytes_q   <= f1_bytes_i;
        f1_bt_q      <= f1_bt_i;
        f1_btgt_q    <= f1_btgt_i;
        f1_acc_cyc_q <= cyc;
        f1_acc_n     <= f1_acc_n + 1;
      end

      // ---------------- GUARD (c)：逐拍台账恒等 ----------------
      // `allow_any` 是唯一的白名单计数，`ac_n` 是台账里的条目数：两者必须恒等。
      // 任何"只加计数、不登记来源"的新白名单入口（或漏登记的消费路径）都会在
      // 当拍报红 —— 这是 I-175「白名单不得凭空产生」的逐拍形态。
      if (allow_any != ac_n)
        guard_viol("credit ledger desync (allow_any != ledger entries)", f1_pc_q);
    end
  end

  final begin
    if (viol_n != 0)
      $display("[fe_chk] FAIL violations=%0d first_cycle=%0d", viol_n, first_viol_cyc);
    else
      $display("[fe_chk] PASS (no fetch-stream violations)");
    // 白名单用量审计：f1-group / ibuf 两处各被白名单救了多少次、来源各是哪些。
    // 这些数字是"主检查确实在工作"的可审计证据（0 次 = 主检查全程严格比对过）。
    $display("[fe_chk] whitelist used: f1-group=%0d (fence=%0d loop=%0d), ibuf=%0d (fence=%0d loop=%0d), expired=%0d, guard_fired=%0d, fetch_fault_entries=%0d",
             wl_f1_n, wl_f1_fence_n, wl_f1_loop_n,
             wl_wr_n, wl_wr_fence_n, wl_wr_loop_n, wl_exp_n, guard_n, fault_n);
  end


  // ---- I-175 反例守卫：白名单不得被滥用 ------------------------------------
  // 旧实现是"消费白名单的那一拍，前 2 拍内必须出现过 loop 事件"。这个前提不成立：
  //   ① fence.i 同样会合法地打断取指流（它把 fetch 拉回 fence 之后的 PC，检查器
  //      拿不到那个 PC），只认 loop 就把 fence 造成的断点全判成滥用；
  //   ② credit 在流上是有作用域的 —— 它解释的是"发放之后的第一处断点"，而发放
  //      与消费之间隔着多少拍完全取决于流水/停顿（实测 ACT PMP_S_mprv_check-01
  //      在 c=2088 发 credit、c=3128 才消费，中间 1040 拍没有任何 F1 组被采信）。
  // 现行实现（I-567）：消费点当场判定 GUARD (a)（台账同步）+ GUARD (b')（事件窗口，
  // 不看拍号），加逐拍台账恒等 GUARD (c)。不成立时打 WHITELIST-MISUSE 并
  // （FATAL=1 时）$error。T4/T5/T6 定向用例钉住这三条。
endmodule

// I-567 拆分：事件转储/调试探针在单独文件（`include` 进来让既有构建路径一并编译，
// 不改 utils 文件清单；路径相对仓库根，见 run_core_rtl.sh 的 cd）。只读、不判定。
`include "verification/tb/core/fe_stream_probe.sv"
