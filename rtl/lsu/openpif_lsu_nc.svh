// =============================================================================
// openpif_lsu_nc.svh — nc 请求与非对齐串行
//
// 本文件是 openpif_lsu.sv 的 **include 切片**（同模块内 `include，不新增模块/层次）：
//   parent 保留模块头、端口与参数；本段按语义内聚组织，逐字节搬移自原文件。
//
// 职责：nc 请求保持项、M1 load 优先于 SQ drain 的 nc store、nc 串行门
// 时钟/复位：clk_i 单时钟；rst_n_i 异步置位/同步释放（本段时序块与 parent 一致）。
// 延迟：不改变任何流水拍位/组合路径；仅文件边界变化。
// @spec-ref spec/design/microarch/memory.md §13
// @agent-caution 同一时刻只允许 1 笔 nc 在途（I-4）；`so=1` 逐条串行
// =============================================================================
  // =====================================================================
  // nc 请求：保持项 > M1 load > SQ drain 的 nc store
  //   M1 是"每拍前进"级，不能就地停住；nc 通路忙时到达 M1 的 nc load 必须落进
  //   保持寄存器，等通路空了再发（否则请求脉冲消失、LQ 项永不完成，B-15）。
  // =====================================================================
  logic nc_ld_slot;    // 本拍 M1 的 nc load 能否直接进 nc_path
  logic nc_ld_cap;     // 需要落进保持寄存器

  // 通路空闲且没有保持项 -> M1 的 load 直接发；否则落盘等待
  assign nc_ld_slot = nc_req_r && !ncld_pend_q;
  assign nc_ld_cap  = !ncld_pend_q && !nc_req_r && (|m1_nc_want);

  // I-210：本拍**真正被吸收**的 nc load lane（直发请求，或落进唯一的保持
  //   寄存器）。`m1_nc_load` 在 m1.svh 里由它与本拍的"意图"相与；没被吸收的项
  //   改为 LQ 重发，所以每条 lane 的去向必须在这里说清楚。
  //   优先级：保持项（`ncld_pend_q`）> lane0 > lane1 —— 与下面的请求合并口径一致。
  always_comb begin
    nc_ld_absorb = 2'b00;
    if (nc_ld_slot) begin
      if (m1_nc_want[0])      nc_ld_absorb[0] = 1'b1;
      else if (m1_nc_want[1]) nc_ld_absorb[1] = 1'b1;
    end else if (nc_ld_cap) begin
      // 保持寄存器只有一个：按 lane0 优先收一条（pipe.svh 的捕获口同口径）
      if (m1_nc_want[0])      nc_ld_absorb[0] = 1'b1;
      else if (m1_nc_want[1]) nc_ld_absorb[1] = 1'b1;
    end
  end

  always_comb begin
    nc_req_v     = 1'b0;
    nc_req_store = 1'b0;
    nc_req_pa    = '0;
    nc_req_va    = '0;
    nc_req_off   = '0;
    nc_req_nbytes= '0;
    nc_req_uns   = 1'b0;
    nc_req_fp    = 1'b0;
    nc_req_wdata = '0;
    nc_req_tag   = '0;
    nc_req_preg  = '0;
    nc_req_idx   = '0;
    nc_req_pair  = 1'b0;
    nc_req_is_atomic = 1'b0;
    nc_req_is_sc = 1'b0;
    nc_req_amo_op= AMO_NONE;
    nc_req_size  = 2'd0;
    nc_req_excl  = 1'b0;
    nc_req_is_lr = 1'b0;
    nc_req_lr_seq= '0;

    if (ncld_pend_q && nc_req_r) begin
      nc_req_v      = 1'b1;
      nc_req_pa     = ncld_pa_q;
      nc_req_va     = ncld_va_q;
      nc_req_off    = ncld_off_q;
      nc_req_nbytes = ncld_nbytes_q;
      nc_req_uns    = ncld_uns_q;
      nc_req_fp     = ncld_fp_q;
      nc_req_tag    = ncld_tag_q;
      nc_req_preg   = ncld_dst_preg_q;
      nc_req_idx    = 7'(ncld_idx_q);
      nc_req_pair   = ncld_pair_q;
      nc_req_is_lr  = ncld_lr_q;
      nc_req_excl   = ncld_lr_q;      // LR 读要 ARLOCK（slave 监视器）
      nc_req_size   = ncld_size_q;
      nc_req_lr_seq = ncld_seq_q;
    end else if (m1_nc_want[0] && nc_ld_slot) begin
      nc_req_v      = 1'b1;
      nc_req_pa     = op_m1[0].pa;
      nc_req_va     = op_m1[0].va;
      nc_req_off    = {1'b0, op_m1[0].pa[2:0]};   // 8 B 块内偏移（见 nc_path I-3）
      nc_req_nbytes = op_m1[0].nbytes;
      nc_req_uns    = op_m1[0].uns;
      nc_req_fp     = op_m1[0].is_fp;
      nc_req_tag    = op_m1[0].rob_tag;
      nc_req_preg   = op_m1[0].dst_preg;
      nc_req_idx    = 7'(op_m1[0].lq_idx);
      nc_req_pair   = pair_lo_m1[0];   // I-110：低半（高半那一遍不置）
      nc_req_is_lr  = op_m1[0].is_lr;
      nc_req_excl   = op_m1[0].is_lr;
      nc_req_size   = op_m1[0].size;
      nc_req_lr_seq = op_m1[0].seq;
    end else if (m1_nc_want[1] && nc_ld_slot) begin
      nc_req_v      = 1'b1;
      nc_req_pa     = op_m1[1].pa;
      nc_req_va     = op_m1[1].va;
      nc_req_off    = {1'b0, op_m1[1].pa[2:0]};
      nc_req_nbytes = op_m1[1].nbytes;
      nc_req_uns    = op_m1[1].uns;
      nc_req_fp     = op_m1[1].is_fp;
      nc_req_tag    = op_m1[1].rob_tag;
      nc_req_preg   = op_m1[1].dst_preg;
      nc_req_idx    = 7'(op_m1[1].lq_idx);
      nc_req_pair   = pair_lo_m1[1];
      nc_req_is_lr  = op_m1[1].is_lr;
      nc_req_excl   = op_m1[1].is_lr;
      nc_req_size   = op_m1[1].size;
      nc_req_lr_seq = op_m1[1].seq;
    end else if (m1_amo_disp) begin
      // 非缓存 AMO（I-170）：一次总线独占读-算-写，RMW 在 L2/从端完成
      nc_req_v         = 1'b1;
      nc_req_is_atomic = 1'b1;
      nc_req_amo_op    = op_m1[0].amo_op;
      nc_req_size      = op_m1[0].size;
      nc_req_pa        = op_m1[0].pa;
      nc_req_va        = op_m1[0].va;
      nc_req_off       = {1'b0, op_m1[0].pa[2:0]};
      nc_req_nbytes    = 4'(4'd1 << op_m1[0].size);
      nc_req_wdata     = op_m1[0].sdata;      // 操作数
      nc_req_tag       = op_m1[0].rob_tag;
      nc_req_idx       = 7'(op_m1[0].sq_idx);
    end else if (m1_sc_disp) begin
      // 非缓存 SC（I-171）：本地保留命中后发条件写；`resv_global` 表示该保留由
      //   slave 的 exclusive monitor 裁决，写段用 AWLOCK=1
      nc_req_v         = 1'b1;
      nc_req_is_atomic = 1'b1;
      nc_req_is_sc     = 1'b1;
      nc_req_size      = op_m1[0].size;
      nc_req_excl      = resv_global;
      nc_req_pa        = op_m1[0].pa;
      nc_req_va        = op_m1[0].va;
      nc_req_off       = {1'b0, op_m1[0].pa[2:0]};
      nc_req_nbytes    = 4'(4'd1 << op_m1[0].size);
      nc_req_wdata     = op_m1[0].sdata;
      nc_req_tag       = op_m1[0].rob_tag;
      nc_req_idx       = 7'(op_m1[0].sq_idx);
    end else if (m1_sc_probe_disp) begin
      // SC 本地保留未命中：不做条件写，但**先读一次地址**以发现总线/可达性错误
      //   （参考模型对未映射 PA 的 SC 同样报 access fault）。纯读，不带独占属性、
      //   不写内存；结果在 pipe 的 `sc_probe_q` 分支消费（失败 or cause 7）。
      nc_req_v      = 1'b1;
      nc_req_pa     = op_m1[0].pa;
      nc_req_va     = op_m1[0].va;
      nc_req_off    = {1'b0, op_m1[0].pa[2:0]};
      nc_req_nbytes = 4'(4'd1 << op_m1[0].size);
      nc_req_tag    = op_m1[0].rob_tag;
      nc_req_idx    = 7'(op_m1[0].sq_idx);
      nc_req_size   = op_m1[0].size;
    end else if (dr_nc && nc_req_r) begin
      nc_req_v      = 1'b1;
      nc_req_store  = 1'b1;
      nc_req_pa     = dr_pa;                 // I-110：成对 store 第二拍 = pa + 元素
      nc_req_va     = sq_va_q[sq_dr_i];
      nc_req_off    = {1'b0, dr_pa[2:0]};
      nc_req_nbytes = lsu_size_bytes(sq_dr_entry.size);
      nc_req_wdata  = dr_data;               // I-110：第二拍取 data2
      nc_req_tag    = sq_dr_entry.rob_tag;
      nc_req_idx    = 7'(sq_dr_i);
    end
  end

  // =====================================================================
  // I-131：IA/IB 的基址回写 —— 1 项保持寄存器 + 用**空闲 wb 槽**播出
  //   一条 IA/IB 要发**两个**完成项：主目的（load 的数据 / store 的完成）与
  //   基址（`dst_preg2`）。一条 M1 lane 一拍只能发一个 ⇒ 基址值在完成拍锁进
  //   这个 1 项保持寄存器，随后在**任一空闲 wb 槽**播出（与 ncwb 同一手法），
  //   由 LSU→w5 的既有 FIFO 串行化，ROB 的 `wb_pend` 记两笔。
  //   结构上限：`upd_busy` 让**同拍至多一条 IA/IB 在 LSU 流水里**（新增 op 与
  //   重放都算），所以 1 项就够；饱和时反压发射（`room`）而不是丢项。
  //   作废：与 ncwb 同源 —— `wb_dead_tag_i` 或 flush 命中即丢弃（下游 w5 还有
  //   一道 `wb_dead_tag_q` 门控，两者同口径）。
  // =====================================================================
  logic m1_upd_latch;   // 本条 M1 的完成拍要锁基址
  always_comb begin
    m1_upd_latch = 1'b0;
    for (int l = 0; l < LANES; l++) begin
      // 完成触发点：可缓存 load 拿到数据 / store 的完成拍 / nc load 的请求拍。
      // 异常（fault）一律不锁 ⇒ 基址回写随异常作废（ISA：访存异常不回写基址）。
      // I-586（2026-12-02）：**被 flush 的 op 不得锁基址**。旧实现只在播出时看
      //   `wb_dead_tag_i`，而 dead 位在 rob_tag 被新一代复用时清零 ⇒ 在 flush 拍
      //   （槽仍 valid、dead 尚未置位）锁下的基址项会等 tag 复用后逃逸，用旧代
      //   preg 写 PRF。闸门三条，全部按"本拍已知的死代"：flush 同拍年轻项、
      //   dead tag、load 的 LQ 槽死亡（含属主代检查 `slot_dead_m1`）。
      if (m1_vld[l] && !op_m1[l].fault && op_m1[l].upd_en &&
          (m1_wb[l] || m1_st[l] || m1_nc_load[l]) &&
          !(flush_valid_i && lsu_tag_younger(op_m1[l].rob_tag, flush_tag_i)) &&
          !wb_dead_tag_i[op_m1[l].rob_tag] &&
          (!op_m1[l].is_load || !slot_dead_m1[l]))
        m1_upd_latch = 1'b1;
    end
    // 保持寄存器满（且本拍没在播）时不允许再锁：`upd_busy` 已保证不会发生，
    // 这里显式兜底（否则会把上一个项覆盖掉）。
    if (upd_v_q && !(|upd_use)) m1_upd_latch = 1'b0;
  end

  // 槽选择：优先 lane0、再 lane1；只选本拍没有 M1 完成项的槽。
  always_comb begin
    upd_use     = 2'b00;
    if (upd_v_q && !wb_dead_tag_i[upd_tag_q]) begin
      if (!m1_wb[0] && !m1_exc[0] && !m1_st[0] && !m1_nc_load[0]) upd_use[0] = 1'b1;
      else if (!m1_wb[1] && !m1_exc[1] && !m1_st[1] && !m1_nc_load[1]) upd_use[1] = 1'b1;
    end
  end

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      upd_v_q    <= 1'b0;
      upd_tag_q  <= '0;
      upd_preg_q <= '0;
      upd_val_q  <= '0;
    end else begin
      if (upd_use != 2'b00) upd_v_q <= 1'b0;
      if (m1_upd_latch) begin
        upd_v_q <= 1'b1;
        for (int l = 0; l < LANES; l++) begin
          if (m1_vld[l] && !op_m1[l].fault && op_m1[l].upd_en &&
              (m1_wb[l] || m1_st[l] || m1_nc_load[l])) begin
            upd_tag_q  <= op_m1[l].rob_tag;
            upd_preg_q <= op_m1[l].dst_preg2;
            upd_val_q  <= op_m1[l].upd_val;
          end
        end
      end
      // I-586：已锁定的基址项若属于本拍被 flush 的年轻代，直接丢弃 —— 否则它
      //   会等到 tag 复用、dead 清零后播出（旧代 preg 写 PRF）。放在最后以覆盖
      //   同拍 m1_upd_latch。
      if (flush_valid_i && upd_v_q && lsu_tag_younger(upd_tag_q, flush_tag_i))
        upd_v_q <= 1'b0;
    end
  end

  // 同拍至多一条 IA/IB 在飞：E1/M1 里有一条，或保持寄存器里有一条。
  always_comb begin
    upd_busy = upd_v_q;
    for (int l = 0; l < LANES; l++) begin
      if (e1_vld[l] && op_e1[l].upd_en) upd_busy = 1'b1;
      if (m1_vld[l] && op_m1[l].upd_en) upd_busy = 1'b1;
    end
  end

