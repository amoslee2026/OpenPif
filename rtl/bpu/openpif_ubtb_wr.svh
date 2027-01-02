// openpif_ubtb_wr.svh — openpif_ubtb.sv 的逻辑切片（`include 进同一模块体）。
//   功能：写侧状态（槽归属镜像 / conf / dir / pend）、写口一级流水（决策 + 决策寄存器）、
//         INV 扫掠
//   时钟 / 复位：与父模块相同（clk_i / rst_n 由模块头给出，段内不自建时钟）。
//   延迟：训练写 / 方向更新 / 逐项失效在**请求后第 1 拍**落地（新增一级结构流水，
//         见父模块模块头 ③′）。读侧同拍旁路由决策寄存器驱动，与表内容仍逐拍一致。
//   @spec-ref spec/design/microarch/bpu.md §5.1（几何、写策略、别名）、§10（L0BTB_INV）
//   @agent-caution 写侧一切状态只允许由本段的决策寄存器驱动（`tw_*_q / cw_*_q /
//     dw_*_q / pw_*_q`）。把 `i_wr_*` / `i_del_*` 重新组合进任何写端口（表体 / 镜像 /
//     软状态）会立刻把「SUQ 出队寄存器 → F2 输出」的整条锥拉回来（0.4 ns 实测 0.38 ns /
//     38 级，其中端到端 82% 在 uBTB 内）。
  // ---------------------------------------------------------------------------
  // 写侧状态
  // ---------------------------------------------------------------------------
  // 槽归属表（I-7）：写侧唯一的"另一槽是什么"来源（读口被 F1 占用）。
  // 与表体同拍、同地址、同数据更新（同一组写口信号）⇒ 永远与表体的 (valid, off) 一致。
  logic [NB-1:0][NS-1:0][DW-1:0]      d_vld_q;
  logic [NB-1:0][NS-1:0][DW-1:0][2:0] d_off_q;

  // 软状态（flop，按 [槽][bank][组] 位平面组织）：conf / dir / pend
  //   conf 2 位（软失效信任度）、dir 2 位（方向计数）、pend 1 位（H1 滞回）
  logic [NS-1:0][NB-1:0][DW-1:0] conf_q [2];
  logic [NS-1:0][NB-1:0][DW-1:0] dir_q  [2];
  logic [NS-1:0][NB-1:0][DW-1:0] pend_q;   // H1 滞回

  // ---------------------------------------------------------------------------
  // L0BTB_INV 扫掠状态（64 拍，每拍 4 bank × NS 槽各清一项）
  // ---------------------------------------------------------------------------
  logic       inv_busy_q;
  logic [6:0] inv_cnt_q;
  logic       inv_last;
  assign inv_last = (inv_cnt_q == 7'(DW - 1));

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      inv_busy_q <= 1'b0;
      inv_cnt_q  <= '0;
    end else if (i_inval) begin
      inv_busy_q <= 1'b1;
      inv_cnt_q  <= '0;
    end else if (inv_busy_q) begin
      inv_cnt_q <= inv_cnt_q + 7'd1;
      if (inv_last) begin
        inv_busy_q <= 1'b0;
      end
    end
  end

  assign o_busy = inv_busy_q;

  // ---------------------------------------------------------------------------
  // 写口一级流水（W1，2026-12-03 2.5 GHz 结构改造）
  //
  //   0.4 ns 块级 DC 实测最差链 `u_suq/out{0,1}_q → ubtb → f2_off_q`（0.38 ns / 38 级）：
  //   82% 在 uBTB 内 = [写地址译码 → 槽归属镜像读 → fn_pick 优先 → 写仲裁 → 同拍旁路 mux
  //   → tag 比较 → 槽选择]。根因是**写侧的整条决策锥与读侧的 tag 比较串在同一条组合路径上**
  //   （I-5 同拍旁路把写数据 mux 插在 tag 比较之前）。
  //
  //   本刀把写侧决策整体寄存一拍（新增一级流水，语义 = 训练/失效学习晚 1 拍）：
  //     W0（本拍）：i_wr_* / i_dir_* / i_del_* 直接来自 SUQ 呈现寄存器与 F3 删除寄存器；
  //     W1（组合）：bank/set 译码 → 镜像读 → fn_pick/fn_match → lane 仲裁 → 决策；
  //     W1 寄存器：tw_*_q（表写，每 bank×槽 使能/组号/源 lane）、word_q（两 lane 整项）、
  //                cw/dw/pw_*_q（conf/dir/pend 写，每 bank×槽 使能/组号/数据）；
  //     W2（组合）：写口只是「寄存器 → 2:1 mux（INV 优先）」；读侧 tag 比较与槽选择
  //                一次都不再看到写侧锥（旁路 mux 的选择只来自寄存器）。
  //
  //   等价性论证（相对打拍前逐拍行为）：
  //     * 表体/镜像/软状态三者由同一组决策寄存器、同一时钟沿写入 ⇒ 三者恒一致；
  //     * 读侧 I-5 旁路用本拍要落的决策（`wr_en/wr_addr/wr_data`），因此「本拍读到刚
  //       决策的项」与打拍前「同拍读到刚请求的项」只差 1 拍；
  //     * 连续两拍对同一 (bank, 组) 的槽决策用 `fn_mirror` 的**待落写前递**补偿
  //       （否则第二拍看不到第一拍还没落地的写，可能把两条不同 off 的分支写进同一槽，
  //       破坏 I-8）；
  //     * 语义代价：训练学习延迟 +1 拍（纯预测计时，不影响架构结果）；失效判决同样 +1 拍。
  //   依据：`tool notes (not published)` §6（bpu 0.33 结论）。
  // ---------------------------------------------------------------------------
  localparam int UBTB_PCW = VA_W - 4;   // pc[VA_W-1:4]：bit[1:0]=bank, bit[7:2]=set, 其余=tag
  localparam int UBTB_IW  = BPU_UBTB_IDX_W;

  localparam logic [NS-1:0] SLOT0_OH = 'b01;
  localparam logic [NS-1:0] SLOT1_OH = 'b10;
  // NS=2 时 same 分支退化为单级选择（省 `~same + 1` 加法链）；NS>2 时 lowest-set。
  localparam bit SLOT_OH_DIRECT = (NS == 2);

  // 表写（零延迟）：请求当拍决策、当沿落表/镜像
  logic [NB-1:0][NS-1:0]                tw_en;
  logic [NB-1:0][NS-1:0][UBTB_IW-1:0]   tw_set;
  logic [NB-1:0][NS-1:0][1:0]           tw_src;   // 0=lane0, 1=lane1, 2=硬失效
  //                                                        3=兄弟槽预填(I-P2A, 需 PREFILL_EN)
  logic [1:0][EW-1:0]                   word;     // 每 lane 整项写数据

  // 软状态写决策寄存器（conf / dir / pend）：唯一的一级流水（见文件末寄存器块）
  logic [NB-1:0][NS-1:0]                cw_en_q;
  logic [NB-1:0][NS-1:0]                dw_en_q;
  logic [NB-1:0][NS-1:0]                pw_en_q;
  logic [NB-1:0][NS-1:0][UBTB_IW-1:0]   cw_set_q;
  logic [NB-1:0][NS-1:0][UBTB_IW-1:0]   dw_set_q;
  logic [NB-1:0][NS-1:0][UBTB_IW-1:0]   pw_set_q;
  logic [NB-1:0][NS-1:0][1:0]           cw_data_q;
  logic [NB-1:0][NS-1:0][1:0]           dw_data_q;
  logic [NB-1:0][NS-1:0]                pw_data_q;

  // ---------------------------------------------------------------------------
  // 写侧公共函数
  // ---------------------------------------------------------------------------
  // 训练写数据（整项）
  function automatic logic [EW-1:0] fn_word(
      input logic [VA_W-1:0]   pc,
      input logic [VA_W-2:0]   tgt,
      input logic [1:0]        btype,
      input logic [2:0]        off,
      input logic              rvc
  );
    logic [EW-1:0] w;
    w = '0;
    w[VLD_LSB]                  = 1'b1;
    w[OFF_LSB+:3]               = off;
    // ctr[1] 固定 1，ctr[0] 存 RVC（见 o_rvc 端口说明）
    w[CTR_LSB+:2]               = {1'b1, rvc};
    w[BTYPE_LSB+:2]             = btype;
    w[TGT_LSB+:VA_W-1]          = tgt;
    w[TAG_LSB+:BPU_UBTB_TAG_W]  = pc[VA_W-1:BPU_UBTB_TAG_LSB];
    return w;
  endfunction

  // I-P2A：兄弟槽预填的整项写数据（与 `fn_word` 同格式）。btype 用 uBTB 2 位码
  //   （消费方已从 `bpu_meta_t.btb_slot[].btype` 转好），RVC 位 = 0（链接长度只由
  //   本 lane 的真实训练写维护；预填项只作 F1 零气泡候选，无 push 消费）。
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [EW-1:0] fn_word_pf(
      input logic [VA_W-1:0]   pc,
      input logic [VA_W-2:0]   tgt,
      input logic [1:0]        btype,
      input logic [2:0]        off
  );
    logic [EW-1:0] w;
    w = '0;
    w[VLD_LSB]                  = 1'b1;
    w[OFF_LSB+:3]               = off;
    w[CTR_LSB+:2]               = {1'b1, 1'b0};
    w[BTYPE_LSB+:2]             = btype;
    w[TGT_LSB+:VA_W-1]          = tgt;
    w[TAG_LSB+:BPU_UBTB_TAG_W]  = pc[VA_W-1:BPU_UBTB_TAG_LSB];
    return w;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // 槽挑选：同 off 优先 → 空槽优先（低槽先） → 替换 off 较大的槽（保留程序序更早的）
  function automatic logic [NS-1:0] fn_pick(
      input logic [NS-1:0]      v,
      input logic [NS-1:0][2:0] of,
      input logic [2:0]         o
  );
    logic [NS-1:0] same;
    same = '0;
    for (int s = 0; s < NS; s++) begin
      if (v[s] && (of[s] == o)) same[s] = 1'b1;
    end
    if (|same) begin
      // 最低的匹配槽。NS=2 ⇒ 单级选择（省掉 `~same + 1` 的 2 bit 加法链）；
      // NS>2 ⇒ lowest-set 位选。
      if (SLOT_OH_DIRECT) begin
        return same[0] ? SLOT0_OH : SLOT1_OH;
      end
      return same;
    end
    // 空槽优先：第一个空槽；无空槽 ⇒ 替换 off 较大的槽（与 2 槽版同一结论）
    for (int s = 0; s < NS; s++) begin
      if (!v[s]) begin
        logic [NS-1:0] oh;
        oh = '0;
        oh[s] = 1'b1;
        return oh;
      end
    end
    begin
      automatic logic [2:0] mx = of[0];
      for (int s = 1; s < NS; s++)
        if (of[s] > mx) mx = of[s];
      for (int s = 0; s < NS; s++) begin
        logic [NS-1:0] oh;
        oh = '0;
        if (of[s] == mx) begin
          oh[s] = 1'b1;
          return oh;
        end
      end
    end
  endfunction

  // 精确匹配（删除用）：返回 off 相等的槽，无匹配返回 0
  function automatic logic [NS-1:0] fn_match(
      input logic [NS-1:0]      v,
      input logic [NS-1:0][2:0] of,
      input logic [2:0]         o
  );
    logic [NS-1:0] same;
    same = '0;
    for (int s = 0; s < NS; s++) begin
      if (v[s] && (of[s] == o)) same[s] = 1'b1;
    end
    return same;
  endfunction

  // 槽归属镜像读：返回 {v[NS-1:0], of[NS-1:0]}（该 (bank, 组) 全部 NS 槽的
  //   valid / off，槽号降序拼在 MSB 侧）。写口保持**零延迟**（请求当拍决策、当沿落表），
  //   因此这里读到的是上一沿的表值，与表体逐位一致（I-7）；同拍训练写对 F1 的可见性
  //   由读侧输出级旁路负责。
  function automatic logic [(NS+3*NS)-1:0] fn_mirror(
      input logic [1:0]         b,
      input logic [UBTB_IW-1:0] st
  );
    logic [(NS+3*NS)-1:0] r;
    for (int s = 0; s < NS; s++) begin
      r[3*s+:3]   = d_off_q[b][s][st];
      r[3*NS+s]   = d_vld_q[b][s][st];
    end
    return r;
  endfunction

  // 软状态读（写侧决策用，**含待落写前递**）：conf/dir/pend 的写口寄存了一拍
  //   （见文件末寄存器块），同一 (bank, 槽, 组) 若上一拍决策、本拍沿才落地，读它
  //   寄存的值就是"落地后"的值 —— 否则连续两拍对同一项的训练写会把 dir 读成 0
  //   （实测 R4：dir 只推到 1 ⇒ 该项永不参与 F1 预测）。
  function automatic logic [1:0] fn_dir_rd(
      input logic [1:0]         b,
      input logic               s,
      input logic [UBTB_IW-1:0] st
  );
    logic [1:0] dc;
    dc = {dir_q[1][s][b][st], dir_q[0][s][b][st]};
    if (dw_en_q[b][s] && (dw_set_q[b][s] == st)) dc = dw_data_q[b][s];
    return dc;
  endfunction

  function automatic logic [1:0] fn_conf_rd(
      input logic [1:0]         b,
      input logic               s,
      input logic [UBTB_IW-1:0] st
  );
    logic [1:0] cc;
    cc = {conf_q[1][s][b][st], conf_q[0][s][b][st]};
    if (cw_en_q[b][s] && (cw_set_q[b][s] == st)) cc = cw_data_q[b][s];
    return cc;
  endfunction

  function automatic logic fn_pend_rd(
      input logic [1:0]         b,
      input logic               s,
      input logic [UBTB_IW-1:0] st
  );
    logic pd;
    pd = pend_q[s][b][st];
    if (pw_en_q[b][s] && (pw_set_q[b][s] == st)) pd = pw_data_q[b][s];
    return pd;
  endfunction

  // ---------------------------------------------------------------------------
  // W0：请求解码（纯位选，零逻辑）
  // ---------------------------------------------------------------------------
  logic [1:0][1:0]                  wr_bank;      // = i_wr_pc[l][5:4]
  logic [1:0][UBTB_IW-1:0]          wr_set;       // = i_wr_pc[l][11:6]
  logic [NB-1:0][UBTB_IW-1:0]       del_set;      // = i_del_pc[b][11:6]
  logic [NB-1:0]                    del_bank_ok;  // i_del_pc[b][5:4] == b

  always_comb begin
    for (int l = 0; l < 2; l++) begin
      wr_bank[l] = i_wr_pc[l][5:4];
      wr_set[l]  = i_wr_pc[l][BPU_UBTB_TAG_LSB-1:BPU_UBTB_IDX_LSB];
    end
    for (int b = 0; b < NB; b++) begin
      del_set[b]     = i_del_pc[b][BPU_UBTB_TAG_LSB-1:BPU_UBTB_IDX_LSB];
      del_bank_ok[b] = (i_del_pc[b][5:4] == 2'(b));
    end
  end

  // ---------------------------------------------------------------------------
  // W1：写侧镜像读（含前递）
  //   mrd[0..1]      = 两条训练 lane 的 (bank, set)
  //   mrd[2+b]       = 第 b 块的删除请求 (bank=b, set=del_set[b])
  // ---------------------------------------------------------------------------
  logic [NB+1:0][NS-1:0]      mrd_v;    // 各地址 NS 槽 valid（含待落写前递）
  logic [NB+1:0][NS-1:0][2:0] mrd_of;   // 各地址 NS 槽 off

  always_comb begin
    for (int l = 0; l < 2; l++) begin
      {mrd_v[l], mrd_of[l]} = fn_mirror(wr_bank[l], wr_set[l]);
    end
    for (int b = 0; b < NB; b++) begin
      {mrd_v[2+b], mrd_of[2+b]} = fn_mirror(2'(b), del_set[b]);
    end
  end

  // ---------------------------------------------------------------------------
  // W1：每 lane 的槽决策（训练写）
  // ---------------------------------------------------------------------------
  logic [1:0]                       l_do;     // 本拍决策真正执行的训练写
  logic [1:0][1:0]                  l_bank;
  logic [1:0][NS-1:0]               l_slot;
  logic [1:0][UBTB_IW-1:0]          l_set;
  logic [1:0]                       l_same;   // 同 off 重写（不换槽内容）
  logic [1:0][NS-1:0]               l_match;  // 该 lane 精确匹配到的槽（dir 降级用）

  always_comb begin
    l_do    = '0;
    l_bank  = '0;
    l_slot  = '0;
    l_set   = '0;
    l_same  = '0;
    l_match = '0;
    for (int l = 0; l < 2; l++) begin
      automatic logic [1:0]         b  = wr_bank[l];
      automatic logic [UBTB_IW-1:0] st = wr_set[l];
      automatic logic [NS-1:0]      v  = mrd_v[l];
      automatic logic [NS-1:0][2:0] of = mrd_of[l];
      automatic logic [NS-1:0]      pk = fn_pick(v, of, i_wr_off[l]);
      // I-3：同 bank/组/槽 已被 lane0 占用 ⇒ 本拍丢弃 lane1 的写
      automatic logic dup = (l == 1) && l_do[0] && (l_bank[0] == b) &&
                            (l_set[0] == st) && (|(l_slot[0] & pk));
      // 选中槽下标（one-hot pk 的第一位）：l_same 用它定位镜像槽
      automatic int                 sl = 0;
      for (int s_ = 0; s_ < NS; s_++)
        if (pk[s_]) sl = s_;
      l_match[l] = fn_match(v, of, i_wr_off[l]);
      if (i_wr_valid[l] && !dup) begin
        l_do[l]   = 1'b1;
        l_bank[l] = b;
        l_set[l]  = st;
        l_slot[l] = pk;
        l_same[l] = v[sl] && (of[sl] == i_wr_off[l]);
      end
    end
  end

  // ---------------------------------------------------------------------------
  // W1：决策（表写 / conf / dir / pend / 硬失效）—— 优先级与打拍前逐条一致
  // ---------------------------------------------------------------------------
  logic [NB-1:0][NS-1:0] cw_en_d;
  logic [NB-1:0][NS-1:0] dw_en_d;
  logic [NB-1:0][NS-1:0] pw_en_d;
  logic [NB-1:0][NS-1:0][UBTB_IW-1:0] cw_set_d;
  logic [NB-1:0][NS-1:0][UBTB_IW-1:0] dw_set_d;
  logic [NB-1:0][NS-1:0][UBTB_IW-1:0] pw_set_d;
  logic [NB-1:0][NS-1:0][1:0] cw_data_d;
  logic [NB-1:0][NS-1:0][1:0] dw_data_d;
  logic [NB-1:0][NS-1:0]                pw_data_d;

  always_comb begin
    for (int l = 0; l < 2; l++) begin
      word[l] = fn_word(i_wr_pc[l], i_wr_target[l], i_wr_btype[l],
                          i_wr_off[l], i_wr_rvc[l]);
    end
  end

  // I-P2A：兄弟槽预填的整项写数据（每 lane 一份；tw_src==2'd3 消费）。
  logic [1:0][EW-1:0] word_pf;
  always_comb begin
    for (int l = 0; l < 2; l++) begin
      word_pf[l] = fn_word_pf(i_wr_pf_pc[l], i_wr_pf_target[l],
                              i_wr_pf_btype[l], i_wr_pf_off[l]);
    end
  end

  always_comb begin
    tw_en   = '0;  tw_set  = '0;  tw_src  = '0;
    cw_en_d   = '0;  cw_set_d  = '0;  cw_data_d = '0;
    dw_en_d   = '0;  dw_set_d  = '0;  dw_data_d = '0;
    pw_en_d   = '0;  pw_set_d  = '0;  pw_data_d = '0;
    for (int b = 0; b < NB; b++) begin
      for (int s = 0; s < NS; s++) begin
        // ---- 1) 训练写（优先级最高）：conf=3、pend=0、dir 推进 ----
        for (int l = 0; l < 2; l++) begin
          if (l_do[l] && (l_bank[l] == 2'(b)) && l_slot[l][s]) begin
            automatic logic [1:0] dc = fn_dir_rd(2'(b), 1'(s), l_set[l]);
            automatic logic [1:0] dn = l_same[l] ? ((dc == 2'd3) ? 2'd3 : (dc + 2'd1))
                                                 : 2'd2;
            tw_en[b][s]   = 1'b1;
            tw_set[b][s]  = l_set[l];
            tw_src[b][s]  = 2'(l);
            cw_en_d[b][s]   = SOFT_DEL;
            cw_set_d[b][s]  = l_set[l];
            cw_data_d[b][s] = 2'b11;
            pw_en_d[b][s]   = SOFT_DEL;
            pw_set_d[b][s]  = l_set[l];
            pw_data_d[b][s] = 1'b0;
            dw_en_d[b][s]   = 1'b1;
            dw_set_d[b][s]  = l_set[l];
            dw_data_d[b][s] = dn;
          end
        end
        // ---- 1b) I-P2A 兄弟槽预填（`BPU_V2_UBTB_PREFILL`=1 且 NS==2）：本 lane
        //   训练写命中的是**新项**
        //   （!l_same ⇒ 空槽或替换槽）且携带有效兄弟槽（与己 off 不同）时，把兄弟槽
        //   写进同组相对槽，前提是该相对槽此刻未被本 lane 的训练写占用
        //   （l_slot 每位恰是一个槽 ⇒ `tw_en[b][!s]` 已置位即同组已被占）。
        //   只动表体/镜像（与训练写同一对写口，当拍落表），不碰 conf/dir/pend：
        //   预填项按 dir 初值 0 自然"不可预测"（m 门控），直到它自己的训练写到来。
        //   优先级最低：lane0 先占相对槽，lane1 只剩空位时再写。
        if (BPU_V2_UBTB_PREFILL && (NS == 2)) begin
          for (int l2 = 0; l2 < 2; l2++) begin
            automatic logic [1:0] b2  = wr_bank[l2];
            automatic logic [UBTB_IW-1:0] st2 = wr_set[l2];
            automatic int sl2;
            sl2 = 1;   // NS==2：默认相对槽 1（lane 无命中项时不消费，见下）
            for (int s2 = 0; s2 < NS; s2++)
              if (l_slot[l2][s2]) sl2 = 1 - s2;   // 相反槽
            if (l_do[l2] && (b2 == 2'(b)) && !l_same[l2] &&
                i_wr_pf_valid[l2] && (i_wr_pf_off[l2] != i_wr_off[l2]) &&
                (sl2 != 2) && !tw_en[b][sl2]) begin
              tw_en[b][sl2]    = 1'b1;
              tw_set[b][sl2]   = st2;
              tw_src[b][sl2]   = 2'd3;
            end
          end
        end
        // ---- 2) 未 taken 条件分支：dir 饱和减 1（不改 conf/pend）----
        if (!dw_en_d[b][s]) begin
          for (int l = 0; l < 2; l++) begin
            if (!dw_en_d[b][s] && i_dir_valid[l] && !i_dir_taken[l] &&
                (wr_bank[l] == 2'(b)) && l_match[l][1'(s)]) begin
              automatic logic [1:0] dc = fn_dir_rd(2'(b), 1'(s), wr_set[l]);
              dw_en_d[b][s]   = 1'b1;
              dw_set_d[b][s]  = wr_set[l];
              dw_data_d[b][s] = (dc == 2'd0) ? 2'd0 : (dc - 2'd1);
            end
          end
        end
        // ---- 3) 软失效（I-65B + H1 滞回）：conf 饱和减 1 ----
        if (SOFT_DEL && !cw_en_d[b][s] &&
            i_del_valid[b] && i_del_soft[b] && del_bank_ok[b]) begin
          automatic logic [NS-1:0]      pk = fn_match(mrd_v[2+b], mrd_of[2+b],
                                                       i_del_off[b]);
          if (pk[1'(s)]) begin
            automatic logic [1:0] cc = fn_conf_rd(2'(b), 1'(s), del_set[b]);
            automatic logic       pd = fn_pend_rd(2'(b), 1'(s), del_set[b]);
            cw_en_d[b][s]   = 1'b1;
            cw_set_d[b][s]  = del_set[b];
            // 第一次 override（pend=0）不动 conf；第二次才扣一档并把 pend 清回 0
            cw_data_d[b][s] = (!pd || (cc == 2'd0)) ? cc : (cc - 2'd1);
            pw_en_d[b][s]   = 1'b1;
            pw_set_d[b][s]  = del_set[b];
            pw_data_d[b][s] = !pd;
          end
        end
        // ---- 4) 硬失效（DEL_MODE=1 或无条件/间接分支）：整槽写 valid=0 ----
        //         INV 扫掠期间整表本来就被清，丢弃（与打拍前一致）。
        if (!inv_busy_q) begin
          for (int bi = 0; bi < NB; bi++) begin
            if (i_del_valid[bi] && !i_del_soft[bi] &&
                !(|tw_en[bi])) begin
              automatic logic [NS-1:0] pk = fn_match(mrd_v[2+bi], mrd_of[2+bi],
                                                      i_del_off[bi]);
              for (int si = 0; si < NS; si++) begin
                if (pk[si]) begin
                  tw_en[bi][si]  = 1'b1;
                  tw_set[bi][si] = del_set[bi];
                  tw_src[bi][si] = 2'd2;
                end
              end
            end
          end
        end
      end
    end
  end

  // ---------------------------------------------------------------------------
  // 软状态决策寄存器（conf / dir / pend）：**唯一**的一级流水
  //   表体/镜像写保持零延迟（训练写当沿落表，F1 同拍可见性由读侧输出级旁路负责）；
  //   软状态写晚 1 拍：conf/dir/pend 只影响"该项是否还可预测"，对活项（conf=3、
  //   dir>=2）的值本来就不变 ⇒ 预测侧无可观察差异（见 bpu.md §5.1 的 I-65B/H1）。
  //   这样把 `pc_hi_q → 镜像读 → fn_pick → 软状态写译码` 的 0.33 族从块级 top 上摘掉。
  // ---------------------------------------------------------------------------
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      cw_en_q   <= '0;
      cw_set_q  <= '0;
      cw_data_q <= '0;
      dw_en_q   <= '0;
      dw_set_q  <= '0;
      dw_data_q <= '0;
      pw_en_q   <= '0;
      pw_set_q  <= '0;
      pw_data_q <= '0;
    end else begin
      cw_en_q   <= cw_en_d;
      cw_set_q  <= cw_set_d;
      cw_data_q <= cw_data_d;
      dw_en_q   <= dw_en_d;
      dw_set_q  <= dw_set_d;
      dw_data_q <= dw_data_d;
      pw_en_q   <= pw_en_d;
      pw_set_q  <= pw_set_d;
      pw_data_q <= pw_data_d;
    end
  end
