// openpif_dbg_pb.sv — 调试 PB（program buffer）/ITR 取指注入口
//
// 职责
//   在 D1 交付边界上插入"调试指令注入"通道，实现 RISC-V External Debug 0.13.2
//   §4.1 的 **progbuf / ITR 执行窗口**（core 侧取指面）：
//     - 调试器把 progbuf[idx] 的指令（或 ITR 单条）交给本模块，本模块把它作为
//       **PC = PB_BASE + 4*idx**（ITR：PB_BASE + 4*15）的取指结果交付给 decode，
//       与正常取指流走同一条 `dec_*` 契约（`uop_cnt`/`pred` 由 `inst/len` 重算）；
//     - Debug Mode 期间正常取指流的交付被冻结（`dec_valid_o=0`）：注入指令优先，
//       这就是"halt 打断取指"在 D1 边界的落点；
//     - 注入指令**不访存、不进 L1I/ITLB/MSHR、不更新 BPU、不写 ibuf** ——
//       除了本模块的 `dec_*` 口，它没有任何副作用；
//     - `i_dbg_halt_req`（异步 halt）/退出调试（`i_dbg_halted` 撤销）会丢弃
//       **已接收但尚未交付**的注入指令并给出 1 拍 `o_pb_abort`（可被 halt/step
//       打断）；`i_pb_end`（退役侧观察到 ebreak/异常）结束窗口并透传 1 拍
//       `o_pb_done`。
//
//   握手（与 mas_debug.md §6 的 DM hook 对齐）：
//     DM 侧看到 `o_pb_idx`（4 bit）选 progbuf[idx]（4'hF = ITR），把指令放在
//     `i_pb_vld/i_pb_insn`；本模块用 `o_pb_ready`/`o_pb_ack` 单条接收（1 条在飞），
//     接收后 `o_pb_idx` 自增（饱和在 4'hE，永不与 4'hF 的 ITR 编码冲突）。
//     PC 由集成方给（`i_pb_addr` = PB_BASE + 4*idx），本模块不引入对 csr 包的依赖。
//
//   为什么是独立模块（phase 1）
//     `openpif_fetch_top` 由 `openpif_core_top` 例化；在 core_top 接线（phase 2）
//     之前给 fetch_top 加端口会让输入悬空（PINMISSING，约束 C-1）。本单把注入做成
//     **D1 边界的独立一级**：phase 2 在 core_top 里把它插在 `u_fetch_top.dec_*` 与
//     decode 之间（把 fetch_top 的 dec_* 改名为 fe_* 接本模块的 `fe_*_i`），
//     `dec_*` 消费者不变。清单见 spec/design/mas_debug.md §7.4。
//
// 时钟 / 复位
//   单时钟 `clk_i`，异步置位、同步释放的低有效复位 `rst_n_i`；复位后透传正常流。
//
// 关键不变量
//   - 至多**一条**注入指令在飞（`pend_q`），因此 idx 推进与 DM 的读口不会错位。
//   - 注入优先于正常流：`dbg_halted_i=1` 时正常流一律不交付（不是"混合"）——
//     halt 的前提是流水已排空（phase 2 的排空条件），故不丢真实指令。
//     重定向/flush 仍由上游 `fetch_top` 消费（本模块不产生也不消费 redirect）：
//     调试期上游即使送来重定向后的新组，也只会在 `dbg_halted_i` 撤销后才交付。
//   - 交付握手（phase 2 修正）：注入条目的 `dec_valid_o[0]` = **在飞状态本身**
//     （`pend_q`，被 halt/窗口结束打断时除外），而不是"已确认接收"的组合函数。
//     原因：`dec_valid_o` 经 decode → rename 的 `dec_valid_i` → `acc_num_o` 回到
//     本模块的 `i_dec_acc_num`，若 valid 由 acc_num 派生就构成跨 decode/rename
//     的**组合环**（单测里 ready/acc 由 TB 直接驱动，看不到这个问题；接进
//     core_top 后 Verilator 报 UNOPTFLAT）。改为"valid 保持到被接收"后，环路
//     只剩 `acc_num → pend_q`（进触发器）——标准 valid/ready 协议。
//     **接收判据**仍是 `i_dec_ready && i_dec_acc_num != 0`（I-19：被 rename 真正
//     接收才算交付），只是它只用来清 `pend_q`，不再驱动 valid。
//   - 反压语义（与 backpressure 无关的 valid 保持）：`dec_ready=0` 或 `acc_num=0`
//     时注入条目在 lane0 上**一直可见**（valid 保持），恢复后按同一拍被接收。
//   - 注入条目的 `pred_taken/pred_target` 恒 0、`exc_valid` 恒 0：PB 指令不允许
//     分支/跳转（Debug 0.13.2 §4.1 建议 progbuf 只放 load/store/CSR/ebreak），
//     注入面不制造预测副作用。
//
// @spec-ref RISC-V External Debug Support 0.13.2 §4.1（Program Buffer / ITR 执行）
// @spec-ref spec/design/mas_debug.md §6（DM hook）、§7.4（P7-7 的 core 侧取指面）
// @spec-invariant `PB_BASE` / `PB_IDX_ITR` / `PB_IDX_LAST` 定义在 openpif_csr_pkg
//   （集成方用 `PB_BASE + 4*idx` 生成 `i_pb_addr`），本模块不自己选基址。
module openpif_dbg_pb
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_fe_types_pkg::*;
(
    input  logic                            clk_i,
    input  logic                            rst_n_i,

    // ---- 来自 openpif_fetch_top 的 D1 交付流（未注入时原样透传）------------
    input  logic [CORE_WIDTH-1:0]           fe_valid_i,
    input  logic [CORE_WIDTH-1:0][VA_W-1:0] fe_pc_i,
    input  logic [CORE_WIDTH-1:0][31:0]     fe_inst_i,
    input  logic [CORE_WIDTH-1:0][1:0]      fe_len_i,
    input  logic [CORE_WIDTH-1:0][1:0]      fe_uop_cnt_i,
    input  logic [CORE_WIDTH-1:0][FTQ_ID_W-1:0]      fe_ftq_id_i,
    input  logic [CORE_WIDTH-1:0][5:0]      fe_pred_i,
    input  logic [CORE_WIDTH-1:0]           fe_pred_taken_i,
    input  logic [CORE_WIDTH-1:0][VA_W-1:0] fe_pred_target_i,
    input  logic [CORE_WIDTH-1:0]           fe_exc_valid_i,
    input  logic [CORE_WIDTH-1:0][4:0]      fe_exc_cause_i,
    // I-230：取指异常的 `mtval = pc + 2` 标志（原样透传；注入条目不使用）
    input  logic [CORE_WIDTH-1:0]           fe_exc_p2_i,
    input  logic                            fe_loop_hit_i,
    // rename 侧握手（与 fetch_top 的 dec_* 同口径）
    input  logic                            i_dec_ready,
    input  logic [2:0]                      i_dec_acc_num,

    // ---- 给 decode 的 D1 交付流（phase 2 直接替换原 dec_* 消费者接线）------
    output logic [CORE_WIDTH-1:0]           dec_valid_o,
    output logic [CORE_WIDTH-1:0][VA_W-1:0] dec_pc_o,
    output logic [CORE_WIDTH-1:0][31:0]     dec_inst_o,
    output logic [CORE_WIDTH-1:0][1:0]      dec_len_o,
    output logic [CORE_WIDTH-1:0][1:0]      dec_uop_cnt_o,
    output logic [CORE_WIDTH-1:0][FTQ_ID_W-1:0]      dec_ftq_id_o,
    output logic [CORE_WIDTH-1:0][5:0]      dec_pred_o,
    output logic [CORE_WIDTH-1:0]           dec_pred_taken_o,
    output logic [CORE_WIDTH-1:0][VA_W-1:0] dec_pred_target_o,
    output logic [CORE_WIDTH-1:0]           dec_exc_valid_o,
    output logic [CORE_WIDTH-1:0][4:0]      dec_exc_cause_o,
    output logic [CORE_WIDTH-1:0]           dec_exc_p2_o,
    output logic                            loop_hit_o,

    // ---- 调试侧（phase 2：core_top 接 halt FSM + DM hook）-----------------
    input  logic             dbg_halted_i,   // 处于 Debug Mode（取指已排空/冻结）
    input  logic             dbg_halt_req_i, // 异步 halt 请求：丢弃未交付的注入
    input  logic             pb_start_i,     // 1 拍：打开 PB/ITR 窗口（idx 归零）
    input  logic             pb_itr_i,       // 与 pb_start 同拍：单条 ITR 窗口
    input  logic             pb_end_i,       // 1 拍：退役侧结束窗口（ebreak/异常）
    input  logic             pb_vld_i,       // DM：当前 idx 的指令有效
    input  logic [31:0]      pb_insn_i,      // DM：progbuf[idx] / ITR 指令码
    input  logic [VA_W-1:0]  pb_addr_i,      // 集成方：PB_BASE + 4*idx（ITR：+4*15）
    input  logic [FTQ_ID_W-1:0]       pb_ftq_id_i,    // 注入条目的 ftq_id（调试期 FTQ 冻结）
    output logic [3:0]       pb_idx_o,       // 请求 DM 提供 progbuf[idx]（4'hF=ITR）
    output logic             pb_ready_o,     // 本拍可接收一条注入指令
    output logic             pb_ack_o,       // 1 拍：已接收（DM 可推进）
    output logic             pb_done_o,      // 1 拍：窗口结束（透传 pb_end）
    output logic             pb_abort_o,     // 1 拍：未交付的注入被 halt 丢弃
    output logic             pb_busy_o       // 窗口打开中
);

  // ---- 窗口状态 ---------------------------------------------------------
  logic        active_q;    // PB/ITR 窗口打开
  logic        itr_q;       // 本窗口是 ITR 单条
  logic        itr_sent_q;  // ITR 那条已交付（不再接收）
  logic [3:0]  idx_q;       // 当前请求的 progbuf 索引（4'hF = ITR）
  // ---- 在飞注入条目 -----------------------------------------------------
  logic        pend_q;
  logic [31:0] pend_insn_q;
  logic [VA_W-1:0] pend_addr_q;
  logic [FTQ_ID_W-1:0]  pend_ftq_q;
  logic [1:0]  pend_len_q;
  logic        pend_itr_q;

  logic        pb_fire;         // 接收一条
  logic        inj_present;     // pending 在 lane0 上可见（valid 保持到被接收）
  logic        inj_deliver;     // 被 rename 真正接收（只用来清 pending）
  logic        abort_drop;      // 丢弃 pending
  logic [5:0]  inj_pred;
  logic [1:0]  inj_uop;
  // 接收拍用**输入**指令做同一预译码（断言用，避免看到上一拍的 pend 值）
  // 函数结果先落中间名：DC 不接受对函数调用结果直接位选（VER-294）；
  // 只消费 bit5，其余位按设计不接线。
  /* verilator lint_off UNUSEDSIGNAL */
  logic [5:0]  fire_pred;
  /* verilator lint_on UNUSEDSIGNAL */
  logic        fire_is_branch;

  // ======================================================================
  // 握手 / 交付
  // ======================================================================
  assign pb_ready_o  = dbg_halted_i && active_q && !pend_q && !itr_sent_q;
  assign pb_fire     = pb_ready_o && pb_vld_i;
  assign abort_drop  = pend_q && (dbg_halt_req_i || !dbg_halted_i);
  assign pb_abort_o  = abort_drop;
  assign pb_ack_o    = pb_fire;
  // done 只在窗口打开时上报（窗口外的 pb_end 不产生假 done）
  assign pb_done_o   = active_q && pb_end_i;
  assign pb_busy_o   = active_q;
  assign pb_idx_o    = idx_q;

  // lane0 的 valid = 在飞状态（**不**依赖 i_dec_ready/i_dec_acc_num，否则与
  // decode/rename 构成组合环，见文件头"交付握手"）。与 abort/窗口结束同拍时
  // 立刻撤 valid：halt/退出调试/窗口结束优先，不会出现"已交付给 rename 却同时
  // 告诉 DM 被丢弃"的矛盾。
  assign inj_present = pend_q && !abort_drop && !pb_end_i;
  // 被 rename 真正接收才算交付（I-19）：lane0 有效 ⇒ 需要 acc_num >= 1。
  // 这条判据只清 `pend_q`（进触发器），不参与 valid 的生成。
  assign inj_deliver = inj_present && i_dec_ready && (i_dec_acc_num != 3'd0);

  // 注入条目的预译码/uop 信用从 inst/len 重算（与 fetch_pipe 的 f4_align 同源）
  assign inj_pred = fe_predecode_bits(pend_insn_q, pend_len_q);
  assign inj_uop  = fe_uop_count(pend_insn_q, pend_len_q);
  // 只取"本组预测 taken"位（bit5）：其余预译码位不使用（避免 UNUSEDSIGNAL）
  assign fire_pred = fe_predecode_bits(pb_insn_i,
                                       (pb_insn_i[1:0] == 2'b11) ? 2'd0 : 2'd2);
  assign fire_is_branch = fire_pred[5];

  // ======================================================================
  // D1 交付：注入 > 正常流；Debug Mode 期间正常流冻结
  // ======================================================================
  always_comb begin
    if (inj_present) begin
      dec_valid_o      = {{(CORE_WIDTH-1){1'b0}}, 1'b1};
      dec_pc_o         = '0;
      dec_inst_o       = '0;
      dec_len_o        = '0;
      dec_uop_cnt_o    = '0;
      dec_ftq_id_o     = '0;
      dec_pred_o       = '0;
      dec_pred_taken_o = '0;
      dec_pred_target_o= '0;
      dec_exc_valid_o  = '0;
      dec_exc_cause_o  = '0;
      dec_exc_p2_o     = '0;
      dec_pc_o[0]      = pend_addr_q;
      dec_inst_o[0]    = pend_insn_q;
      dec_len_o[0]     = pend_len_q;
      dec_uop_cnt_o[0] = inj_uop;
      dec_ftq_id_o[0]  = pend_ftq_q;
      dec_pred_o[0]    = inj_pred;
      loop_hit_o       = 1'b0;
    end else if (dbg_halted_i) begin
      // 调试模式：正常取指流一律不交付（halt 的前提是流水已排空）
      dec_valid_o      = '0;
      dec_pc_o         = '0;
      dec_inst_o       = '0;
      dec_len_o        = '0;
      dec_uop_cnt_o    = '0;
      dec_ftq_id_o     = '0;
      dec_pred_o       = '0;
      dec_pred_taken_o = '0;
      dec_pred_target_o= '0;
      dec_exc_valid_o  = '0;
      dec_exc_cause_o  = '0;
      dec_exc_p2_o     = '0;
      loop_hit_o       = 1'b0;
    end else begin
      // 正常流：原样透传（不含任何注入状态）
      dec_valid_o       = fe_valid_i;
      dec_pc_o          = fe_pc_i;
      dec_inst_o        = fe_inst_i;
      dec_len_o         = fe_len_i;
      dec_uop_cnt_o     = fe_uop_cnt_i;
      dec_ftq_id_o      = fe_ftq_id_i;
      dec_pred_o        = fe_pred_i;
      dec_pred_taken_o  = fe_pred_taken_i;
      dec_pred_target_o = fe_pred_target_i;
      dec_exc_valid_o   = fe_exc_valid_i;
      dec_exc_cause_o   = fe_exc_cause_i;
      dec_exc_p2_o      = fe_exc_p2_i;
      loop_hit_o        = fe_loop_hit_i;
    end
  end

  // ======================================================================
  // 时序
  // ======================================================================
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      active_q    <= 1'b0;
      itr_q       <= 1'b0;
      itr_sent_q  <= 1'b0;
      idx_q       <= 4'd0;
      pend_q      <= 1'b0;
      pend_insn_q <= 32'd0;
      pend_addr_q <= '0;
      pend_ftq_q  <= '0;
      pend_len_q  <= 2'd0;
      pend_itr_q  <= 1'b0;
    end else if (pb_start_i && dbg_halted_i) begin
      // 打开窗口（调试器 postexec）：idx 归零；ITR 用 4'hF 编码
      active_q    <= 1'b1;
      itr_q       <= pb_itr_i;
      itr_sent_q  <= 1'b0;
      idx_q       <= pb_itr_i ? 4'hF : 4'd0;
      pend_q      <= 1'b0;
      pend_insn_q <= 32'd0;
      pend_addr_q <= '0;
      pend_ftq_q  <= '0;
      pend_len_q  <= 2'd0;
      pend_itr_q  <= 1'b0;
    end else if (!dbg_halted_i || pb_end_i || abort_drop) begin
      // 退出调试 / 窗口结束 / halt 打断：关闭窗口并丢弃未交付项
      active_q    <= 1'b0;
      itr_q       <= 1'b0;
      itr_sent_q  <= 1'b0;
      idx_q       <= 4'd0;
      pend_q      <= 1'b0;
      pend_itr_q  <= 1'b0;
    end else begin
      // 接收一条（保持 pending 直到被 rename 接收）
      if (pb_fire) begin
        pend_q      <= 1'b1;
        pend_insn_q <= pb_insn_i;
        pend_addr_q <= pb_addr_i;
        pend_ftq_q  <= pb_ftq_id_i;
        // 长度编码：0 = 4 字节、2 = 2 字节（与 fetch_pipe 的 al_ilen 一致）
        pend_len_q  <= (pb_insn_i[1:0] == 2'b11) ? 2'd0 : 2'd2;
        pend_itr_q  <= itr_q;
        // idx 自增：饱和在 4'hE，避免与 ITR 的 4'hF 编码冲突
        if (!itr_q)
          idx_q <= (idx_q >= 4'hE) ? 4'hE : (idx_q + 4'd1);
      end
      // 交付一条
      if (inj_deliver) begin
        pend_q <= 1'b0;
        if (pend_itr_q) itr_sent_q <= 1'b1;
      end
    end
  end

`ifndef SYNTHESIS
  // 注入指令不得是分支/跳转（PB 窗口内跳转会破坏"顺序取指"的语义）：
  // 这里只对**已接收**的条目做仿真期检查，RTL 不拦截（debugger 责任）。
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (rst_n_i && pb_fire)
      assert (!fire_is_branch)
        else $error("openpif_dbg_pb: injected branch/jump is not allowed in progbuf");
  end
`endif

endmodule
