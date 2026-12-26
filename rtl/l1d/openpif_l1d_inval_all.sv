// openpif_l1d_inval_all.sv — CustCmo 整表维护序列器（L1D 侧）
//
// 职责
//   把 CustCmo 的**整表**维护拆成 L1D 能执行的原语，并保证顺序：
//     kind=01 th.dcache.call  : clean 段（全部脏行写回下一级，行保持有效）
//     kind=10 th.dcache.ciall : clean 段 → GAP → invalidate 段（严格串行）
//     kind=11 th.dcache.iall  : invalidate 段（全部行置 INVALID，不写回）
//     kind=00                 : 无操作（兜底，立即 done）
//   语义来源：spec/isa.md §2.10 表（`call` = clean 全表、保留行有效；
//   `ciall` = clean + invalidate 全表；`iall` = invalidate 全表）。
//
// 与所在 L1D 的分工
//   * clean 段**不**自己写回：`clean_req_o` 拉起所在模块既有的 clean-all 引擎
//     （位图挑脏行 → 4×16 B 读 → 4×16 B 写回 L2），完成判据由调用方以
//     `clean_done_i` 送回（无脏行 + 引擎空闲 + 写回排空 + L2 消费余量）。这样
//     clean 与 fence.i 的 clean-all 共用**同一条**写回通路，不另造 MSHR。
//   * invalidate 段逐 set 发 `inval_en_o`（一拍一个 set，调用方把该 set 的 8 个
//     way 同时写 INVALID）。`wr_free_i` = 该拍 tag 写口没有被 fill/store/scrub/
//     poison 占用；只有它有效时 `inval_en_o` 才为 1，set 指针也只在那时推进。
//
// 握手（电平协议，与 clean-all 同口径）
//   * `req_i` 一旦拉起必须**保持到** `done_o`；`done_o` 仅在 req 期间为 1（电平）。
//   * `kind_i` 只在 IDLE 拍（req 首次为 1 时）采样。调用方若要执行第二段
//     （ciall 的 call→iall 拆成两次请求），必须先撤销 req 至少 1 拍再拉起新 req。
//   * 维护期间（req 有效）调用方必须保证不再有新的 load/store/fill 进入阵列；
//     本模块另以 `array_quiet_i`/`wr_free_i` 兜底（阵列自己没静止就不开始）。
//
// FSM
//   IDLE → (阵列未静止) WAIT → CLEAN（kind 需要 clean）→ [GAP → INVAL] → QUIET
//        → DONE → (req 撤销) IDLE
//   等待/执行顺序：先等阵列流水（load 响应/store 合并/scrub/poison/probe）全空，
//   再 clean（若需要），clean 完成后空 1 拍再扫表 invalidate，最后 4 拍静默。
//
// 不变量
//   I-1 同一时刻只做一段：clean 段期间 `inval_en_o` 恒 0（clean 与扫表不重叠）。
//   I-2 `inval_en_o` 连续 SETS 拍恰好各覆盖一个 set（0..SETS-1 各一次），
//       期间 set 指针绝不跳过尚未写成功的 set。
//   I-3 `done_o` 只在 QUIET 计数满后出现；req 保持期间一直是 1（电平）。
//
// @spec-ref spec/isa.md §2.10（Cache 指令：call/ciall/iall 的作用域与语义）
// @spec-ref spec/ip/cmo.md §2（编码表）、§3（特权）
module openpif_l1d_inval_all #(
    parameter int SET_W = 7,     // = $clog2(SETS)
    parameter int SETS  = 128
) (
    input  logic              clk_i,
    input  logic              rst_n_i,
    // 请求（电平，保持到 done）
    input  logic              req_i,
    input  logic [1:0]        kind_i,          // 01=call 10=ciall 11=iall 00=nop
    // 环境
    input  logic              array_quiet_i,   // L1D 流水/写回/MSHR 全空
    input  logic              wr_free_i,       // 本拍 tag 写口可用（无 fill/store/scrub/poison）
    input  logic              clean_done_i,    // clean 段完成（clean-all 引擎判据）
    input  logic              fence_clean_i,   // fence 通道正在占用 clean 引擎（互斥）
    // 动作
    output logic              clean_req_o,     // 拉起 clean-all 引擎
    output logic              inval_en_o,      // 本拍写一个 set 的整组 INVALID
    output logic [SET_W-1:0]  inval_set_o,     // 本拍要写的 set
    output logic              done_o           // 维护完成（req 期间的电平）
);

  localparam int LAST_SET = SETS - 1;

  typedef enum logic [2:0] {
    ICM_IDLE  = 3'd0,
    ICM_WAIT  = 3'd1,
    ICM_CLEAN = 3'd2,
    ICM_GAP   = 3'd3,
    ICM_INVAL = 3'd4,
    ICM_QUIET = 3'd5,
    ICM_DONE  = 3'd6
  } icm_state_e;

  icm_state_e       st_q;
  logic [1:0]       kind_q;
  logic [SET_W-1:0] set_q;
  logic [1:0]       qcnt_q;

  logic need_clean, need_inval;

  assign need_clean = (kind_q == 2'b01) || (kind_q == 2'b10);
  assign need_inval = (kind_q == 2'b10) || (kind_q == 2'b11);

  assign clean_req_o = (st_q == ICM_CLEAN);
  assign inval_en_o  = (st_q == ICM_INVAL) && wr_free_i;
  assign inval_set_o = set_q;
  assign done_o      = req_i && (st_q == ICM_DONE);

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      st_q    <= ICM_IDLE;
      kind_q  <= 2'b00;
      set_q   <= '0;
      qcnt_q  <= 2'd0;
    end else begin
      case (st_q)
        ICM_IDLE: begin
          qcnt_q <= 2'd0;
          set_q  <= '0;
          if (req_i) begin
            kind_q <= kind_i;
            if (kind_i == 2'b00) begin
              st_q <= ICM_DONE;                     // 兜底：无操作
            end else if (kind_i == 2'b11) begin
              st_q <= array_quiet_i ? ICM_INVAL : ICM_WAIT;
            end else begin
              st_q <= array_quiet_i ? ICM_CLEAN : ICM_WAIT;
            end
          end
        end
        ICM_WAIT: begin
          // 等阵列自己的流水排空（fill/wb/store 合并/scrub/poison/probe）
          if (!req_i) begin
            st_q <= ICM_IDLE;
          end else if (array_quiet_i && !fence_clean_i) begin
            set_q <= '0;
            st_q  <= need_clean ? ICM_CLEAN : ICM_INVAL;
          end
        end
        ICM_CLEAN: begin
          if (!req_i) begin
            st_q <= ICM_IDLE;
          end else if (clean_done_i) begin
            qcnt_q <= 2'd0;
            st_q   <= need_inval ? ICM_GAP : ICM_QUIET;
          end
        end
        ICM_GAP: begin
          // clean → invalidate 之间空 1 拍：clean 引擎的 settle 计数本拍归零，
          //   避免同一拍里"写回余量"与"扫表写"共用判据。
          set_q <= '0;
          st_q  <= ICM_INVAL;
        end
        ICM_INVAL: begin
          if (!req_i) begin
            st_q <= ICM_IDLE;
          end else if (inval_en_o) begin
            // 本拍这个 set 的 8 个 way 已同拍写 INVALID（见调用方的整组写使能）
            if (set_q == SET_W'(LAST_SET)) begin
              set_q  <= '0;
              qcnt_q <= 2'd0;
              st_q   <= ICM_QUIET;
            end else begin
              set_q <= set_q + SET_W'(1);
            end
          end
        end
        ICM_QUIET: begin
          // 4 拍静默：最后一个 set 的 tag 写与写回可见性完全落定
          if (!req_i) begin
            st_q <= ICM_IDLE;
          end else if (qcnt_q == 2'd3) begin
            st_q <= ICM_DONE;
          end else begin
            qcnt_q <= qcnt_q + 2'd1;
          end
        end
        ICM_DONE: begin
          // done 保持到调用方撤销 req（req 低至少 1 拍后回 IDLE）
          if (!req_i) st_q <= ICM_IDLE;
        end
        default: st_q <= ICM_IDLE;
      endcase
    end
  end

`ifndef SYNTHESIS
  // I-1：clean 段与扫表段不得重叠
  always_ff @(posedge clk_i) begin
    if (rst_n_i && clean_req_o && inval_en_o)
      $error("l1d_inval_all: clean and invalidate phases overlap");
  end
  // I-2：inval_en 连续 SETS 拍必须走满 0..SETS-1（不回卷、不跳号）
  logic        inval_prev_q;
  logic [SET_W-1:0] inval_set_prev_q;
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      inval_prev_q     <= 1'b0;
      inval_set_prev_q <= '0;
    end else begin
      inval_prev_q <= inval_en_o;
      if (inval_en_o) inval_set_prev_q <= inval_set_o;
      if (inval_prev_q && inval_en_o && inval_set_o != SET_W'(LAST_SET) &&
          inval_set_o != inval_set_prev_q + SET_W'(1))
        $error("l1d_inval_all: invalidate set sequence jumped %0d -> %0d",
               inval_set_prev_q, inval_set_o);
    end
  end
`endif

endmodule
