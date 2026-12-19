// =============================================================================
// 文件: rtl/pic/openpif_pic_plic.sv
// 模块: openpif_pic_plic — PLIC 平台级中断控制器（R3S1 §10.2，PDF p119–p126）
//
// 功能（spec/ip/interrupt_bus.md §1.3–§1.5）:
//   * 每源 5 bit 优先级（32 级，0 = 无效）；每 (hart, M/S) 目标独立使能/阈值/
//     CLAIM；使能块 = 32 个 32 bit 字（N_SRC ≤ 1024）。
//   * 网关：`i_src` 先经 2FF 同步到 PIC 时钟域；`i_src_cfg=1` 为脉冲源（同步后
//     取上升沿锁存），`i_src_cfg=0` 为电平源（挂起跟随同步后的电平）。
//   * 仲裁：`pend & IE & (PRIO > TH)` 三者同时满足才参与；优先级数值大者胜，
//     同优先级取 ID 最小。
//   * claim/complete：读 CLAIM 返回仲裁赢家并**清该源挂起 + 屏蔽采样**；写
//     CLAIM（complete）只解除屏蔽，**不更新** CLAIM 寄存器；claim→complete 间重复读返回**同一 ID**（幂等窗口，容忍核心 MMIO 推测/重放），complete 后清窗口。
//
// 寄存器映射（窗口内字节偏移；spec/ip/interrupt_bus.md §1.4）:
//   0x000000 + 4*id      PLIC_PRIO[id]   R/W  低 5 bit；id=0 保留（读 0）
//   0x001000 + 4*w       PLIC_IP[w]      R/W  w < ceil(N_SRC/32)；claim 清位
//   0x002000 + 0x80*c    使能块（c = 2*hart + half，half=0 M / 1 S）
//   0x01FFFC             PLIC_CTRL.S_PER R/W  （仅 M 可访问；复位 0）
//   0x200000 + 0x2000*h  第 h 个 hart 的 M 目标：+0 TH，+4 CLAIM
//   0x201000 + 0x2000*h  第 h 个 hart 的 S 目标：+0 STH，+4 SCLAIM
//
// PLIC_IP 写语义（手册 §10.2.6 / p124，A-175 + 本波约束）:
//   每 bit 同时提供两条路径：
//     - 写 1 置**软件 pending**（`sw_pend_q`）；写 0 清软件 pending；
//     - 写 1 同时 W1C 清**硬件脉冲锁存**（`pulse_q`）。
//   硬件电平挂起由同步后的电平直接给出，软件写不能清掉它。claim 清两路。
//   因此「write-1-set」与「W1C」都存在：对脉冲源先写 1（清锁存、置软件位）再
//   写 0（清软件位）即得到 pending=0。
//
// TEE 安全中断分组（`TEE_EXT=1`；用户手册 §9.3.2、集成手册 §7.3 表 7.3）
//   每个中断源增加 **secure 属性** 与 **目标 hart 过滤**：
//     * `SRC_SECURE[i]=1` 的源只允许在 M 目标（secure target）使能；S 目标的
//       使能位对该源**强制为 0**（写 1 被吞掉并在 TEE_STATUS.CFG_VIOL 记一次），
//       因此 secure 中断永远不会下到 S 态/某个 Zone（手册 §9.3.2「中断分组」）。
//     * `SRC_HMASK[i][h]=0` 把源 i 从 hart h 的两个目标上过滤掉（中断亲和性/
//       Zone 归属），适用于 M 与 S 两类目标。
//     * 安全关键寄存器（每目标使能字、secure 位图、hart 掩码）各带 1 bit 奇偶；
//       `PAR_EN=1` 时校验失败按**失效关闭**处理（该使能字整字屏蔽）并把
//       `o_par_violation` 粘滞拉高（集成手册表 7.3：PIC 关键寄存器被篡改）。
//   `TEE_EXT=0`（默认）时新寄存器不认领、读 0、写忽略，`o_par_violation` 恒 0，
//   仲裁与既有行为逐位等价。
//
// 时钟/复位: clk（PIC 域）/ rst_n（异步置位低有效）。
// 时序: 寄存器读为组合读；写与 claim/complete 副作用在时钟沿提交（1 拍）。
//
// @spec-ref spec/ip/interrupt_bus.md §1.3 §1.4 §1.5 §4.2（I-06…I-11）
// @spec-ref inputs_docs/user_manual_r3s1/user_manual_r3s1.md §9.3.2（中断分组）
// @spec-ref spec/design/assumptions.md#A-19（窗口按寄存器偏移建模）、#A-175
// @agent-caution:
//   1) PRIO 取 5 bit（§1.5 / U-9）。
//   2) `claimed_q` 为**全局**每源屏蔽位：同源多 hart 只有第一个 claim 者拿到
//      真实 ID（§3.1 分发规则 4）。「M 态无条件高于 S 态」由 hart 的 CSR 仲裁
//      实现，PLIC 侧各 context 独立仲裁（见 assumptions A-PIC-2）。
//   3) 电平源在 claim→complete 之间即使电平保持也不会重新挂起；complete 后
//      若电平仍高会立刻重新挂起（ISR MUST 先清外部源）。
// =============================================================================

module openpif_pic_plic #(
  parameter int unsigned N_SRC    = 1024,
  parameter int unsigned N_CORES  = 1,
  // 1 = 实现 TEE 扩展寄存器块（secure 属性 / hart 过滤 / 奇偶）；0 = 不认领。
  parameter bit          TEE_EXT  = 1'b0
) (
  input  logic              clk,
  input  logic              rst_n,

  // ---- 内部寄存器总线（由 openpif_pic_top 的 AXI 从口驱动）----
  input  logic              i_wr,        // 写选通（单拍）
  input  logic              i_rd,        // 读选通（单拍）；claim 副作用
  input  logic [26:0]       i_off,       // 窗口内字节偏移
  input  logic [1:0]        i_priv,      // 2'b11=M, 2'b01=S, 其余=U（拒绝）
  input  logic [31:0]       i_wdata,
  input  logic [3:0]        i_wstrb,
  output logic [31:0]       o_rdata,
  output logic              o_err,       // 权限/对齐违规

  // ---- 中断源（异步输入，内部 2FF 同步；bit0 保留恒 0）----
  input  logic [N_SRC-1:0]  i_src,
  input  logic [N_SRC-1:0]  i_src_cfg,   // 1=脉冲，0=电平

  // ---- 每 hart 的 M / S 外部中断（PIC 域电平）----
  output logic [N_CORES-1:0] o_irq_me,
  output logic [N_CORES-1:0] o_irq_se,

  // ---- TEE 篡改指示（`TEE_EXT=0` 恒 0；集成手册 表 7.3 p70）----
  output logic               o_par_violation
);

  localparam int unsigned N_CTX  = 2 * N_CORES;
  localparam int unsigned N_WORD = (N_SRC + 31) / 32;
  localparam int unsigned IDW    = (N_SRC < 2) ? 1 : $clog2(N_SRC + 1);
  localparam int unsigned PIDXW  = (N_SRC < 2) ? 1 : $clog2(N_SRC);
  localparam int unsigned CIDXW  = (N_CTX < 2) ? 1 : $clog2(N_CTX);

  localparam logic [26:0] OFF_IP      = 27'h000_1000;
  localparam logic [26:0] OFF_IP_TOP  = 27'h000_1080;
  localparam logic [26:0] OFF_EN      = 27'h000_2000;
  localparam logic [26:0] OFF_EN_TOP  = OFF_EN + 27'(27'h80 * N_CTX);
  localparam logic [26:0] OFF_CTRL    = 27'h01F_FFFC;
  localparam logic [26:0] OFF_CTX     = 27'h020_0000;
  localparam logic [26:0] OFF_CTX_TOP = OFF_CTX + 27'(27'h2000 * N_CORES);
  // ---- TEE 扩展块（`TEE_EXT=1`）---------------------------------------
  // 位于 0x12000…0x1FFFFC 的空白段（使能块结束…PLIC_CTRL 之前）。
  localparam logic [26:0] OFF_TEE      = 27'h0018_0000;              // +0x0000 起 secure 位图
  localparam logic [26:0] OFF_TEE_HM   = OFF_TEE + 27'h0000_1000;    // 每源 hart 掩码
  localparam logic [26:0] OFF_TEE_CTRL = OFF_TEE + 27'h0000_2000;    // 控制
  localparam logic [26:0] OFF_TEE_STAT = OFF_TEE + 27'h0000_2004;    // 状态（W1C）

  // ===========================================================================
  // 状态
  // ===========================================================================
  logic [4:0]            prio_q [N_SRC];
  logic [N_SRC-1:0]      en_q   [N_CTX];
  logic [4:0]            th_q   [N_CTX];
  logic [N_SRC-1:0]      claimed_q;      // claim 后、complete 前的采样屏蔽
  logic [N_CTX-1:0]      claim_live_q;   // 本 context 有「已 claim、未 complete」事务
  logic [PIDXW-1:0]      claim_last_q [N_CTX]; // 最近一次 claim 的 ID（幂等回读）
  logic [N_SRC-1:0]      pulse_q;        // 脉冲源的边沿锁存
  logic [N_SRC-1:0]      sw_pend_q;      // 软件 pending（PLIC_IP 写）
  logic                  s_per_q;        // PLIC_CTRL.S_PER（复位 0）

  // ---- TEE 扩展状态 --------------------------------------------------
  logic [N_SRC-1:0]      src_secure_q;   // 每源 secure 属性（1 = 安全中断）
  logic [31:0]           src_hmask_q [N_SRC];  // 每源目标 hart 掩码（复位全 1 = 不过滤）
  logic [2:0]            tee_ctrl_q;     // [0]TEE_EN [1]PAR_EN [2]PAR_INJ（验证注入）
  logic                  tee_par_viol_q; // 奇偶/篡改粘滞标志（W1C）
  logic                  tee_cfg_viol_q; // secure 配置违规粘滞标志（W1C）
  logic [31:0]           en_par_q  [N_CTX];   // 每目标每 32 bit 使能字 1 bit 奇偶
  logic [31:0]           sec_par_q;           // secure 位图每字奇偶
  logic [N_SRC-1:0]      hm_par_q;            // hart 掩码每源奇偶

  logic [N_SRC-1:0]      sync1_q;
  logic [N_SRC-1:0]      sync2_q;
  logic [N_SRC-1:0]      sync3_q;

  // ===========================================================================
  // 地址译码（字对齐）
  // ===========================================================================
  logic [26:0] off_al;
  assign off_al = {i_off[26:2], 2'b00};

  logic        sel_prio, sel_ip, sel_en, sel_ctrl, sel_th, sel_claim;
  logic [9:0]  prio_id;
  logic [4:0]  ip_w, en_w;
  logic [19:0] en_ctx;
  logic [7:0]  hart_sel;
  logic        ctx_half;
  logic [26:0] off_en_rel;
  logic [26:0] off_ctx;

  assign off_en_rel = off_al - OFF_EN;
  assign off_ctx    = off_al - OFF_CTX;

  logic unused_off_en;
  assign unused_off_en = &{1'b0, off_en_rel[1:0]};

  assign sel_prio  = (off_al < OFF_IP);          // PRIO 基址 = 0x000000
  assign prio_id   = off_al[11:2];
  assign sel_ip    = (off_al >= OFF_IP) && (off_al < OFF_IP_TOP);
  assign ip_w      = off_al[6:2];
  assign sel_en    = (off_al >= OFF_EN) && (off_al < OFF_EN_TOP);
  assign en_ctx    = off_en_rel[26:7];
  assign en_w      = off_en_rel[6:2];
  assign sel_ctrl  = (off_al == OFF_CTRL);

  assign hart_sel  = off_ctx[20:13];
  assign ctx_half  = off_ctx[12];
  assign sel_th    = (off_al >= OFF_CTX) && (off_al < OFF_CTX_TOP) &&
                     ((off_ctx[12:0] == 13'h0000) || (off_ctx[12:0] == 13'h1000));
  assign sel_claim = (off_al >= OFF_CTX) && (off_al < OFF_CTX_TOP) &&
                     ((off_ctx[12:0] == 13'h0004) || (off_ctx[12:0] == 13'h1004));

  // 合法索引（非法时钳到 0，读 0 / 写忽略）
  logic prio_vld, ip_vld, en_vld, ctx_vld;
  logic [PIDXW-1:0] prio_i;
  logic [CIDXW-1:0] en_c_i, ctx_i;

  assign prio_vld = sel_prio && (prio_id != 10'd0) && (int'(prio_id) < N_SRC);
  assign ip_vld   = sel_ip && (int'(ip_w) < N_WORD);
  assign en_vld   = sel_en && (int'(en_ctx) < N_CTX);
  assign ctx_vld  = (off_al >= OFF_CTX) && (off_al < OFF_CTX_TOP) &&
                    (off_ctx[26:21] == 6'd0) && (int'(hart_sel) < N_CORES);

  assign prio_i = PIDXW'(prio_id);
  assign en_c_i = CIDXW'(en_ctx);
  assign ctx_i  = CIDXW'({hart_sel, off_ctx[12]});

  // ---- TEE 扩展块译码（`TEE_EXT=0` 时不认领，读 0/写忽略）----------------
  logic        sel_tee_sec, sel_tee_hm, sel_tee_ctrl, sel_tee_stat, sel_tee_any;
  logic [4:0]  tee_w;
  logic [9:0]  tee_hm_id;
  logic [PIDXW-1:0] tee_hm_i;
  logic        tee_sec_vld, tee_hm_vld;

  assign sel_tee_sec  = TEE_EXT && (off_al >= OFF_TEE)      && (off_al < OFF_TEE_HM);
  assign sel_tee_hm   = TEE_EXT && (off_al >= OFF_TEE_HM)   && (off_al < OFF_TEE_CTRL);
  assign sel_tee_ctrl = TEE_EXT && (off_al == OFF_TEE_CTRL);
  assign sel_tee_stat = TEE_EXT && (off_al == OFF_TEE_STAT);
  assign sel_tee_any  = sel_tee_sec || sel_tee_hm || sel_tee_ctrl || sel_tee_stat;
  assign tee_w        = 5'(off_al[6:2]);
  assign tee_hm_id    = 10'(off_al[11:2]);
  assign tee_sec_vld  = sel_tee_sec && (int'(tee_w) < N_WORD);
  assign tee_hm_vld   = sel_tee_hm  && (int'(tee_hm_id) < N_SRC);
  // 合法化索引（越界时钳到 0；只有 vld=1 时才使用）
  assign tee_hm_i     = (int'(tee_hm_id) < int'(N_SRC)) ? PIDXW'(tee_hm_id) : '0;

  // ===========================================================================
  // 网关：2FF 同步 + 脉冲边沿锁存 + 挂起
  // ===========================================================================
  logic [N_SRC-1:0] gw_lvl, hw_pend, pend;
  assign gw_lvl  = (sync2_q & ~i_src_cfg) | (pulse_q & i_src_cfg);
  assign hw_pend = gw_lvl | sw_pend_q;
  assign pend    = hw_pend & ~claimed_q & ~(N_SRC'(1));   // source 0 保留恒 0

  // ===========================================================================
  // TEE 安全分组：secure 属性 / hart 过滤 / 使能字奇偶
  //   失效方向：任何校验失败都只会**减少**中断（屏蔽整字），不会凭空上报。
  // ===========================================================================
  logic              tee_on, tee_par_on, par_inj;
  logic [N_WORD-1:0] en_par_bad [N_CTX];
  logic [N_WORD-1:0] sec_par_bad;
  logic [N_SRC-1:0]  hm_par_bad;
  logic [N_SRC-1:0]  en_eff [N_CTX];
  logic              any_par_bad;

  assign tee_on     = TEE_EXT && tee_ctrl_q[0];
  assign tee_par_on = tee_on && tee_ctrl_q[1];
  // 验证用奇偶注错（TEE_CTRL[2]）：故意把校验判成失败，走**失效关闭**路径。
  assign par_inj    = tee_par_on && tee_ctrl_q[2];

  // 安全读取（N_SRC 非 32 整倍时高位补 0，避免越界 part-select）
  function automatic logic [31:0] f_sec_word(input logic [4:0] w);
    logic [31:0] v;
    v = '0;
    for (int b = 0; b < 32; b++)
      if ((int'(w) * 32 + b) < int'(N_SRC))
        v[b] = src_secure_q[int'(w) * 32 + b];
    return v;
  endfunction

  function automatic logic [31:0] f_en_word(input logic [CIDXW-1:0] c,
                                            input logic [4:0]        w);
    logic [31:0] v;
    v = '0;
    for (int b = 0; b < 32; b++)
      if ((int'(w) * 32 + b) < int'(N_SRC))
        v[b] = en_q[c][int'(w) * 32 + b];
    return v;
  endfunction

  function automatic logic f_m_ctx(input logic [CIDXW-1:0] c);
    return (int'(c) % 2) == 0;   // 偶数 context = M 目标
  endfunction

  always_comb begin
    for (int c = 0; c < int'(N_CTX); c++)
      for (int w = 0; w < int'(N_WORD); w++)
        en_par_bad[c][w] = tee_par_on &&
                           (((^f_en_word(CIDXW'(c), 5'(w))) != en_par_q[c][w]) ||
                            par_inj);
    for (int w = 0; w < int'(N_WORD); w++)
      sec_par_bad[w] = tee_par_on &&
                       (((^f_sec_word(5'(w))) != sec_par_q[w]) || par_inj);
    for (int i = 0; i < int'(N_SRC); i++)
      hm_par_bad[i] = tee_par_on && (((^src_hmask_q[i]) != hm_par_q[i]) || par_inj);

    any_par_bad = (|sec_par_bad) | (|hm_par_bad);
    for (int c = 0; c < int'(N_CTX); c++) any_par_bad |= (|en_par_bad[c]);
  end

  // secure 源在 S 目标上被写 1 的配置违规事件（写被吞掉，仅记录）
  logic cfg_viol_evt;
  always_comb begin
    cfg_viol_evt = 1'b0;
    if (tee_on && i_wr && !o_err && en_vld && !f_m_ctx(en_c_i))
      for (int b = 0; b < 32; b++)
        if (((int'(en_w) * 32 + b) < int'(N_SRC)) && i_wstrb[b >> 3] &&
            i_wdata[b] && src_secure_q[int'(en_w) * 32 + b])
          cfg_viol_evt = 1'b1;
  end

  assign o_par_violation = TEE_EXT && tee_par_viol_q;

  always_comb begin
    for (int c = 0; c < int'(N_CTX); c++) begin
      for (int i = 0; i < int'(N_SRC); i++) begin
        automatic int   h    = c / 2;
        automatic logic hmok = (h < 32) ? src_hmask_q[i][h] : 1'b0;
        en_eff[c][i] = en_q[c][i]
                     & (!tee_on || hmok)
                     & (!tee_on || f_m_ctx(CIDXW'(c)) || !src_secure_q[i])
                     & !en_par_bad[c][i / 32]
                     & (!tee_on || !hm_par_bad[i]);
      end
    end
  end

  // ===========================================================================
  // 仲裁：每目标一个赢家（优先级数值优先，同优先级 ID 升序）
  // ===========================================================================
  logic [IDW-1:0] best [N_CTX];
  logic [4:0]     best_prio [N_CTX];

  always_comb begin
    for (int c = 0; c < int'(N_CTX); c++) begin
      best[c]      = '0;
      best_prio[c] = 5'd0;
      for (int i = 1; i < int'(N_SRC); i++) begin
        if (pend[i] && en_eff[c][i] &&
            (prio_q[i] > th_q[c]) &&
            (prio_q[i] > best_prio[c])) begin
          best_prio[c] = prio_q[i];
          best[c]      = IDW'(i);
        end
      end
    end
  end

  always_comb begin
    for (int g = 0; g < int'(N_CORES); g++) begin
      o_irq_me[g] = (best[2*g]     != '0);
      o_irq_se[g] = (best[2*g + 1] != '0);
    end
  end

  // ===========================================================================
  // 组合读（CLAIM 返回当前仲裁赢家；IP 返回挂起）
  // ===========================================================================
  logic [PIDXW-1:0] ip_base;
  assign ip_base = PIDXW'(int'(ip_w) * 32);

  always_comb begin
    o_rdata = 32'd0;
    if (prio_vld) begin
      o_rdata = {27'd0, prio_q[prio_i]};
    end else if (ip_vld) begin
      for (int b = 0; b < 32; b++) begin
        automatic int unsigned idx = int'(ip_base) + unsigned'(b);
        if (idx < N_SRC) o_rdata[b] = pend[idx];
      end
    end else if (en_vld) begin
      for (int b = 0; b < 32; b++) begin
        automatic int unsigned idx = int'(en_w) * 32 + unsigned'(b);
        if (idx < N_SRC) o_rdata[b] = en_q[en_c_i][idx];
      end
    end else if (sel_ctrl) begin
      o_rdata = {31'd0, s_per_q};
    end else if (sel_tee_sec) begin
      for (int b = 0; b < 32; b++) begin
        automatic int unsigned idx = int'(tee_w) * 32 + unsigned'(b);
        if (idx < int'(N_SRC)) o_rdata[b] = src_secure_q[idx];
      end
    end else if (sel_tee_hm) begin
      o_rdata = tee_hm_vld ? src_hmask_q[tee_hm_i] : 32'd0;
    end else if (sel_tee_ctrl) begin
      o_rdata = {29'd0, tee_ctrl_q};
    end else if (sel_tee_stat) begin
      o_rdata = {30'd0, tee_cfg_viol_q, tee_par_viol_q};
    end else if (ctx_vld && sel_th) begin
      o_rdata = {27'd0, th_q[ctx_i]};
    end else if (ctx_vld && sel_claim) begin
      // 抗推测/重放：同一次 claim→complete 窗口内重复读返回同一 ID，而不是 0。
      o_rdata = claim_live_q[ctx_i] ? 32'(claim_last_q[ctx_i]) : 32'(best[ctx_i]);
    end
  end

  // ===========================================================================
  // claim / complete / PLIC_IP 写
  // ===========================================================================
  logic [N_SRC-1:0] claim_onehot;
  logic [N_SRC-1:0] complete_onehot;
  logic [N_SRC-1:0] sw_wr_mask;         // 本次 IP 写覆盖到的源
  logic [N_SRC-1:0] sw_wr_val;          // 本次 IP 写对上述源写入的值
  logic [N_SRC-1:0] pulse_clr_mask;     // 写 1 的 W1C 清脉冲锁存范围

  // @spec-why claim/complete 必须同时满足：地址精确命中 CLAIM/SCLAIM、未被权限/
  //   对齐判据拒绝、且索引合法。AXI 从口每笔读只给一拍 `i_rd`，不会像 8 B 通道
  //   那样把 TH 的高字误当 CLAIM（A-19 的 +0x0020_0004 精确要求）。
  always_comb begin
    claim_onehot = '0;
    if (i_rd && sel_claim && ctx_vld && !o_err && (best[ctx_i] != '0))
      claim_onehot = N_SRC'(1) << best[ctx_i];
  end

  always_comb begin
    complete_onehot = '0;
    if (i_wr && sel_claim && ctx_vld && !o_err && (|i_wstrb) &&
        (i_wdata[IDW-1:0] != '0) && (int'(i_wdata[IDW-1:0]) < N_SRC))
      complete_onehot = N_SRC'(1) << i_wdata[IDW-1:0];
  end

  // PLIC_IP 写：写 1 置软件 pending + W1C 清脉冲锁存；写 0 只清软件 pending。
  always_comb begin
    sw_wr_mask    = '0;
    sw_wr_val     = '0;
    pulse_clr_mask = '0;
    if (i_wr && ip_vld && !o_err) begin
      for (int b = 0; b < 32; b++) begin
        automatic int unsigned idx = int'(ip_base) + unsigned'(b);
        if ((idx < N_SRC) && i_wstrb[b >> 3]) begin
          sw_wr_mask[idx]    = 1'b1;
          sw_wr_val[idx]     = i_wdata[b];
          pulse_clr_mask[idx] = i_wdata[b];
        end
      end
    end
  end

  // ===========================================================================
  // 权限 / 对齐错误（窗口外由 top 判）
  //   U 态无任何权限；S 态：S_PER=1 除 CTRL 外全部；S_PER=0 只能访问 S 目标
  //   的 STH/SCLAIM。
  // ===========================================================================
  logic u_mode, s_deny;
  assign u_mode = (i_priv != 2'b11) && (i_priv != 2'b01);
  // TEE 扩展块只允许 M 态访问（secure 配置不可由被隔离的 S/Zone 改写）。
  assign s_deny = (i_priv == 2'b01) &&
                  (sel_ctrl || sel_tee_any ||
                   (!s_per_q &&
                    ((sel_prio && prio_vld) || ip_vld || en_vld ||
                     (ctx_vld && sel_th    && !ctx_half) ||
                     (ctx_vld && sel_claim && !ctx_half))));
  assign o_err  = u_mode || (i_off[1:0] != 2'b00) || s_deny;

  // ===========================================================================
  // 时序
  // ===========================================================================
  logic [N_SRC-1:0] rise;
  assign rise = sync2_q & ~sync3_q;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int i = 0; i < int'(N_SRC); i++) prio_q[i] <= 5'd0;
      for (int c = 0; c < int'(N_CTX); c++) begin
        en_q[c] <= '0;
        th_q[c] <= 5'd0;
      end
      claimed_q <= '0;
      claim_live_q <= '0;
      for (int c = 0; c < int'(N_CTX); c++) claim_last_q[c] <= '0;
      pulse_q   <= '0;
      sw_pend_q <= '0;
      s_per_q   <= 1'b0;
      sync1_q   <= '0;
      sync2_q   <= '0;
      sync3_q   <= '0;
      // TEE：secure 位图/奇偶清 0；hart 掩码复位全 1（= 不过滤，保持既有行为）
      src_secure_q  <= '0;
      sec_par_q     <= '0;
      hm_par_q      <= '0;
      tee_ctrl_q    <= 3'd0;
      tee_par_viol_q <= 1'b0;
      tee_cfg_viol_q <= 1'b0;
      for (int i = 0; i < int'(N_SRC); i++) src_hmask_q[i] <= 32'hFFFF_FFFF;
      for (int c = 0; c < int'(N_CTX); c++) en_par_q[c] <= '0;
    end else begin
      // ---- 源同步（2FF + 1 拍滞后用于边沿检测）----
      sync1_q <= i_src;
      sync2_q <= sync1_q;
      sync3_q <= sync2_q;

      // ---- 寄存器写 ----
      if (i_wr && !o_err) begin
        if (prio_vld && i_wstrb[0]) prio_q[prio_i] <= i_wdata[4:0];

        if (en_vld) begin : g_en_wr
          logic [31:0]   wold, wnew;
          logic [CIDXW-1:0] cc;
          cc   = en_c_i;
          wold = f_en_word(cc, en_w);
          wnew = wold;
          for (int b = 0; b < 32; b++)
            if (((int'(en_w) * 32 + b) < int'(N_SRC)) && i_wstrb[b >> 3])
              wnew[b] = (tee_on && !f_m_ctx(cc) &&
                         src_secure_q[int'(en_w) * 32 + b]) ? 1'b0 : i_wdata[b];
          for (int b = 0; b < 32; b++)
            if (((int'(en_w) * 32 + b) < int'(N_SRC)) && i_wstrb[b >> 3])
              en_q[cc][int'(en_w) * 32 + b] <= wnew[b];
          en_par_q[cc][en_w] <= ^wnew;
        end

        if (sel_ctrl && i_wstrb[0]) s_per_q <= i_wdata[0];
        if (ctx_vld && sel_th && i_wstrb[0]) th_q[ctx_i] <= i_wdata[4:0];

        // ---- TEE 扩展寄存器（`TEE_EXT=1` 才认领；S/U 已被 o_err 拒）----
        if (tee_sec_vld) begin : g_sec_wr
          logic [31:0] wnew;
          wnew = f_sec_word(tee_w);
          for (int b = 0; b < 32; b++)
            if (((int'(tee_w) * 32 + b) < int'(N_SRC)) && i_wstrb[b >> 3])
              wnew[b] = i_wdata[b];
          for (int b = 0; b < 32; b++)
            if (((int'(tee_w) * 32 + b) < int'(N_SRC)) && i_wstrb[b >> 3])
              src_secure_q[int'(tee_w) * 32 + b] <= wnew[b];
          sec_par_q[tee_w] <= ^wnew;
        end

        if (tee_hm_vld) begin : g_hm_wr
          logic [31:0] wnew;
          wnew = src_hmask_q[tee_hm_i];
          for (int b = 0; b < 32; b++)
            if (i_wstrb[b >> 3]) wnew[b] = i_wdata[b];
          for (int b = 0; b < 32; b++)
            if (i_wstrb[b >> 3]) src_hmask_q[tee_hm_i][b] <= i_wdata[b];
          hm_par_q[tee_hm_i] <= ^wnew;
        end

        if (sel_tee_ctrl && i_wstrb[0]) tee_ctrl_q <= i_wdata[2:0];
      end

      // ---- TEE 违规粘滞（level | event；TEE_STATUS 写 1 清）----
      tee_par_viol_q <= (tee_par_viol_q | any_par_bad | tee_ctrl_q[2]) &
                        ~(i_wr && !o_err && sel_tee_stat && i_wstrb[0] &&
                          i_wdata[0]);
      tee_cfg_viol_q <= (tee_cfg_viol_q | cfg_viol_evt) &
                        ~(i_wr && !o_err && sel_tee_stat && i_wstrb[0] &&
                          i_wdata[1]);

      // ---- 网关锁存 / claim 屏蔽 / complete 解除 ----
      pulse_q   <= ((pulse_q & ~claim_onehot & ~pulse_clr_mask) |
                    (rise & i_src_cfg));
      claimed_q <= (claimed_q | claim_onehot) & ~complete_onehot;
      if (claim_onehot != '0) begin
        claim_live_q[ctx_i] <= 1'b1;
        claim_last_q[ctx_i] <= best[ctx_i];
      end
      if (i_wr && sel_claim && ctx_vld && !o_err && (|i_wstrb))
        claim_live_q[ctx_i] <= 1'b0;

      // ---- 软件 pending：写入字逐 bit 直写（1=置位/0=清位），claim 清位 ----
      sw_pend_q <= ((sw_pend_q & ~sw_wr_mask) |
                    (sw_wr_val & sw_wr_mask)) & ~claim_onehot;
    end
  end

`ifndef SYNTHESIS
  // TEE 不变量：secure 源在任何 S 目标上都不会处于有效使能状态（含过滤后的
  // 结果）——这是「安全中断不下到 S 态」这条安全属性的直接形式化表述。
  for (genvar g_c = 0; g_c < N_CORES; g_c++) begin : g_sva_tee
    assert property (@(posedge clk) disable iff (!rst_n)
        (tee_on |-> ((en_eff[2*g_c + 1] & src_secure_q) == '0)))
      else $error("plic: secure source enabled on S target of hart %0d", g_c);
  end
`endif

endmodule
