// openpif_ubtb_arr.svh — openpif_ubtb.sv 的逻辑切片（`include 进同一模块体）。
//   功能：表写口（决策寄存器驱动）、阵列例化、读口、同拍旁路、命中与槽选择、SIM 断言
//   时钟 / 复位：与父模块相同（clk_i / rst_n 由模块头给出，段内不自建时钟）。
//   延迟：写口只做「决策寄存器 → 2:1 mux（INV 优先）」，读路径不含任何写侧组合锥。
//   @spec-ref spec/design/microarch/bpu.md §5.1（几何、写策略、别名）、§10（L0BTB_INV）
//   @agent-caution 读路径（`rd_addr → 阵列 → 旁路 mux → tag 比较 → 槽选择 → o_*`）是
//     单拍零气泡 F1 预测的全部预算。禁止在这里加任何「当拍计算」的写侧/训练侧逻辑：
//     旁路 mux 的选择必须只来自决策寄存器 + `rd_addr`（W1 已把决策整体寄存）。
  // ---------------------------------------------------------------------------
  // 读口
  // ---------------------------------------------------------------------------
  logic [NB-1:0][NS-1:0]              rd_en;
  logic [NB-1:0][BPU_UBTB_IDX_W-1:0]  rd_addr;
  logic [NB-1:0][NS-1:0][EW-1:0]      rd_data;

  // I-178：bank k 负责块 `blk_of_bank[k] = (k - i_rd_base) & 3`。
  //   （读侧原先固定"端口 b 读 bank b"，与写侧 bank=pc[5:4] 只在 64 B 对齐组一致。）
  logic [NB-1:0][1:0] blk_of_bank;
  always_comb begin
    rd_en   = '0;
    rd_addr = '0;
    for (int k = 0; k < NB; k++) begin
      blk_of_bank[k] = 2'(k) - i_rd_base;
      rd_addr[k]     = i_rd_idx[blk_of_bank[k]];
      for (int s = 0; s < NS; s++) begin
        rd_en[k][s]  = i_f1_valid[blk_of_bank[k]];
      end
    end
  end

  // ---------------------------------------------------------------------------
  // 表写口：INV 扫掠 > 训练写/硬失效（lane0 > lane1 > 硬失效，W1 已归并 + 去重）
  //   **零延迟**：请求当拍决策、当沿落表；读侧同拍可见性走输出级旁路（见下）。
  // ---------------------------------------------------------------------------
  logic [NB-1:0][NS-1:0]              wr_en;
  logic [NB-1:0][NS-1:0][UBTB_IW-1:0] wr_addr;
  logic [NB-1:0][NS-1:0][EW-1:0]      wr_data;

  always_comb begin
    for (int b = 0; b < NB; b++) begin
      for (int s = 0; s < NS; s++) begin
        if (inv_busy_q) begin
          // L0BTB_INV 扫掠：两槽各清一项（valid=0 ⇒ 整字清零）
          wr_en[b][s]   = 1'b1;
          wr_addr[b][s] = inv_cnt_q[UBTB_IW-1:0];
          wr_data[b][s] = '0;
        end else begin
          wr_en[b][s]   = tw_en[b][s];
          wr_addr[b][s] = tw_set[b][s];
          wr_data[b][s] = (tw_src[b][s] == 2'd2) ? '0 :
                          (tw_src[b][s] == 2'd0) ? word[0] :
                          (tw_src[b][s] == 2'd1) ? word[1] :
                          // 2'd3 = 兄弟槽预填（I-P2A）：lane l 的预填只在 `b == l`
                          //   的 bank 槽生效（wr.svh 匹配条件），lane 取反即可消费。
                          BPU_V2_UBTB_PREFILL ? ((tw_src[b][s] == 2'd3) ? word_pf[0] : word_pf[1])
                                              : '0;
        end
      end
    end
  end

  // ---------------------------------------------------------------------------
  // 表体（每 bank 两槽，各一个独立 1R1W flop 阵列）
  // ---------------------------------------------------------------------------
  openpif_sram_bpu_ubtb u_ubtb (
      .clk_i      (clk_i),
      .rd_en_i    (rd_en),
      .rd_addr_i  (rd_addr),
      .rd_data_o  (rd_data),
      .bit_flip_i ('0),
      .wr_en_i    (wr_en),
      .wr_addr_i  (wr_addr),
      .wr_data_i  (wr_data)
  );

  // 槽归属表：与表体同一个写口/同一份数据（valid/off 自动一致）
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      for (int b = 0; b < NB; b++)
        for (int s = 0; s < NS; s++) begin
          d_vld_q[b][s] <= '0;
          d_off_q[b][s] <= '0;
        end
    end else begin
      for (int b = 0; b < NB; b++) begin
        for (int s = 0; s < NS; s++) begin
          if (wr_en[b][s]) begin
            d_vld_q[b][s][wr_addr[b][s]] <= wr_data[b][s][VLD_LSB];
            d_off_q[b][s][wr_addr[b][s]] <= wr_data[b][s][OFF_LSB+:3];
          end
        end
      end
    end
  end

  // ---------------------------------------------------------------------------
  // 软状态写口（W2）：conf / dir / pend 各 bank×槽 一个写口，直接由决策寄存器驱动
  //   （冲突/优先级已在 W1 按 (bank, 槽) 归并，这里没有任何组合判决）
  // ---------------------------------------------------------------------------
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      for (int i = 0; i < 2; i++)
        for (int s = 0; s < NS; s++)
          for (int b = 0; b < NB; b++) begin
            conf_q[i][s][b] <= '0;
            dir_q[i][s][b]  <= '0;
          end
      for (int s = 0; s < NS; s++)
        for (int b = 0; b < NB; b++) pend_q[s][b] <= '0;
    end else begin
      for (int b = 0; b < NB; b++) begin
        for (int s = 0; s < NS; s++) begin
          if (cw_en_q[b][s]) begin
            conf_q[0][s][b][cw_set_q[b][s]] <= cw_data_q[b][s][0];
            conf_q[1][s][b][cw_set_q[b][s]] <= cw_data_q[b][s][1];
          end
          if (dw_en_q[b][s]) begin
            dir_q[0][s][b][dw_set_q[b][s]] <= dw_data_q[b][s][0];
            dir_q[1][s][b][dw_set_q[b][s]] <= dw_data_q[b][s][1];
          end
          if (pw_en_q[b][s]) begin
            pend_q[s][b][pw_set_q[b][s]] <= pw_data_q[b][s];
          end
        end
      end
    end
  end

  // ---------------------------------------------------------------------------
  // 表体读值（I-5 同拍旁路改在**输出级**做，见下方「同拍训练写旁路」）：
  //   读比较不再需要 wr_en/wr_addr/wr_data 的组合锥（0.4 ns 档最差族的 12 级来自
  //   `请求 → 镜像读 → fn_pick → 写仲裁 → 旁路 mux`），阵列值直接进 tag 比较。
  // ---------------------------------------------------------------------------
  logic [NB-1:0][NS-1:0][EW-1:0] rd_data_eff;

  always_comb begin
    for (int b = 0; b < NB; b++) begin
      for (int s = 0; s < NS; s++) begin
        rd_data_eff[b][s] = rd_data[b][s];
      end
    end
  end

  // 软状态读出（含同拍写旁路，选择来自决策寄存器）
  logic [NB-1:0][NS-1:0][1:0] conf_rd, dir_rd;

  always_comb begin
    for (int b = 0; b < NB; b++) begin
      for (int s = 0; s < NS; s++) begin
        automatic logic [1:0] cc = {conf_q[1][s][b][rd_addr[b]], conf_q[0][s][b][rd_addr[b]]};
        automatic logic [1:0] dc = {dir_q[1][s][b][rd_addr[b]],  dir_q[0][s][b][rd_addr[b]]};
        if (!inv_busy_q && cw_en_q[b][s] && (cw_set_q[b][s] == rd_addr[b])) cc = cw_data_q[b][s];
        if (!inv_busy_q && dw_en_q[b][s] && (dw_set_q[b][s] == rd_addr[b])) dc = dw_data_q[b][s];
        conf_rd[b][s] = SOFT_DEL ? cc : 2'b11;
        dir_rd[b][s]  = dc;
      end
    end
  end

  // ---------------------------------------------------------------------------
  // 命中与槽选择
  //   候选 = valid && tag 相等 && conf != 0 &&（DIR_SEL 时）dir >= 2
  //   两个候选都成立 ⇒ 取 off 较小的（程序序更早）；否则取唯一候选。
  // ---------------------------------------------------------------------------
  logic [NB-1:0]                       b_hit;
  logic [NB-1:0][VA_W-2:0]             b_tgt;
  logic [NB-1:0][1:0]                  b_btype, b_ctr;
  logic [NB-1:0][2:0]                  b_off;
  logic [NB-1:0]                       b_rvc;
  logic [NB-1:0][NS-1:0]               b_slot_hit, b_slot_taken;
  logic [NB-1:0][NS-1:0][2:0]          b_slot_off;
  logic [NB-1:0][NS-1:0][1:0]          b_slot_dir;
  // BPU_V2_DELIVER_TAKEN2：另一槽侧带（相对选中槽）
  logic [NB-1:0]                       b_slot2_hit;
  logic [NB-1:0][2:0]                  b_slot2_off;
  logic [NB-1:0][VA_W-2:0]             b_slot2_tgt;

  always_comb begin
    o_hit    = '0;
    o_target = '0;
    o_btype  = '0;
    o_ctr    = '0;
    o_off    = '0;
    o_rvc    = '0;
    o_slot_hit   = '0;
    o_slot_taken = '0;
    o_slot_off   = '0;
    o_slot_dir   = '0;
    o_slot2_hit   = '0;
    o_slot2_off   = '0;
    o_slot2_target = '0;
    // 先按 **bank** 算（bank k 对应块 blk_of_bank[k]），再回送端口。
    for (int k = 0; k < NB; k++) begin
      automatic logic [NS-1:0] v, m, c, dec;
      automatic logic [NS-1:0][2:0] of;
      automatic logic [NS-1:0] b_sl1;   // 选中槽 one-hot（off 较小的合格槽）
      automatic logic [1:0] bk = blk_of_bank[k];
      v = '0; m = '0; c = '0;
      for (int s = 0; s < NS; s++) begin
        v[s]  = rd_data_eff[k][s][VLD_LSB] &&
                (rd_data_eff[k][s][TAG_LSB+:BPU_UBTB_TAG_W] == i_rd_tag[bk]);
        of[s] = rd_data_eff[k][s][OFF_LSB+:3];
        // ---------------------------------------------------------------------
        // A-233（2026-12-04）：**同拍 dir 递减**（I-5b）
        //   基线把 dir 写与 F1 判定放在同一拍（判定用写后值：`dir_rd` 带同拍写旁路）；
        //   本结构把 conf/dir/pend 写口寄存一拍，故本拍判定看不到本拍这次递减。
        //   代价实测：main asm9 1,390,198 vs 基线结构 1,366,056 = **+24,142 拍**
        //   （w1 训练写整体打拍 1,390,198 与 eb7ad53fb 零延迟版同数 ⇒ 代价全在
        //   软状态晚一拍，不在表写/旁路）。精英做法是让"写口锥"回到读路径，但那是
        //   0.4 ns 档 0.38 ns / 38 级的主段。这里只用**读侧已可见的信号**重建递减：
        //     触发 = 本拍有 not-taken 方向更新、与该 bank 的读口同 (bank, 组)、
        //            且该槽 off 等于该请求 off（= 写侧 fn_match 的结论，阵列一致）；
        //     效应 = dir(3)→2 仍判 taken；dir(2)→1 本拍就不再判 taken。
        //   与写侧的差别仅剩"另一 tag 同 off"与"同拍训练写抢占该槽"两个极窄情形。
        // ---------------------------------------------------------------------
        dec[s] = 1'b0;
        for (int l = 0; l < 2; l++) begin
          if (i_dir_valid[l] && !i_dir_taken[l] &&
              (wr_bank[l] == 2'(k)) && (wr_set[l] == rd_addr[k]) &&
              v[s] && (of[s] == i_wr_off[l])) dec[s] = 1'b1;
        end
        m[s]  = v[s] && (!DIR_SEL || ((dir_rd[k][s] >= 2'd2) &&
                                      !(dec[s] && (dir_rd[k][s] == 2'd2))));
        c[s]  = m[s] && (conf_rd[k][s] != 2'd0) && i_l0btb_en;
      end
      // 观察口（S3′）：每槽的命中/方向/off，不受 conf/使能门控
      b_slot_hit[k]   = v;
      b_slot_taken[k] = m;
      b_slot_off[k]   = of;
      b_slot_dir[k]   = dir_rd[k];
      // F1 槽选择（NS 槽泛化）：合格槽集合 = c；在合格槽内按 off 取最小者
      //   （程序序最早 = 地址最低）；dir 低于 2 的槽不参与（m 已门控）。
      //   NS=2 时与旧 pick0/pick1 逐位同义：c=01⇒slot0、c=10⇒slot1、c=11⇒of 小者。
      begin
        automatic logic [2:0] b_mn = '1;
        for (int s = 0; s < NS; s++)
          if (c[s] && (of[s] < b_mn)) b_mn = of[s];
        b_sl1 = '0;
        for (int s = 0; s < NS; s++)
          if (c[s] && (of[s] == b_mn)) b_sl1[s] = 1'b1;
      end
      b_hit[k]   = (|b_sl1);
      b_tgt[k]   = '0;
      b_btype[k] = '0;
      b_off[k]   = '0;
      b_rvc[k]   = 1'b0;
      b_ctr[k]   = '0;
      if (b_hit[k]) begin
        automatic int sl = 0;
        for (int s = 0; s < NS; s++)
          if (b_sl1[s]) sl = s;
        b_tgt[k]   = rd_data_eff[k][sl][TGT_LSB+:VA_W-1];
        b_btype[k] = rd_data_eff[k][sl][BTYPE_LSB+:2];
        b_off[k]   = rd_data_eff[k][sl][OFF_LSB+:3];
        b_rvc[k]   = rd_data_eff[k][sl][CTR_LSB];
        b_ctr[k]   = dir_rd[k][sl];
      end
      // BPU_V2_DELIVER_TAKEN2：选中槽之外，另一 valid+tag 命中槽的侧带。
      //   侧带 = valid+tag 命中槽中 **off 最小** 者（含选中槽；无则不取）。
      //   NS=2 时与旧版逐位同义（v[0]&&v[1] ⇒ 两槽取 off 较小者，即选中槽本身）。
      b_slot2_hit[k] = 1'b0;
      b_slot2_off[k] = '0;
      b_slot2_tgt[k] = '0;
      begin
        automatic logic [2:0] b_mnq = '1;
        automatic int         b_sl2 = -1;
        automatic int         b_vcnt = 0;
        for (int s = 0; s < NS; s++) begin
          if (v[s]) b_vcnt++;
          if (v[s] && (of[s] < b_mnq)) b_mnq = of[s];
        end
        for (int s = 0; s < NS; s++)
          if (b_mnq != '1 && v[s] && (of[s] == b_mnq)) b_sl2 = s;
        if (b_hit[k] && b_sl2 >= 0 && b_vcnt >= 2) begin
          b_slot2_hit[k] = 1'b1;
          b_slot2_off[k] = of[b_sl2];
          b_slot2_tgt[k] = rd_data_eff[k][b_sl2][TGT_LSB+:VA_W-1];
        end
      end
    end
    // 端口 b ↔ bank (i_rd_base + b) & 3（I-178：与写侧 bank=pc[5:4] 同口径）
    for (int b = 0; b < NB; b++) begin
      automatic logic [1:0] k = i_rd_base + 2'(b);
      // -----------------------------------------------------------------------
      // 同拍训练写旁路（I-5）：**输出级覆盖**，不引入任何写侧锥
      //   基线把旁路插在 tag 比较之前（选择 = [请求 → 镜像读 6 级 → fn_pick → 写仲裁]
      //   ≈ 12 级），是 0.4 ns 档最差族的主段。这里改成：
      //     * 选择只来自请求寄存器（`wr_bank/wr_set` 位选）+ 读侧 tag 比较 ⇒ 4 级；
      //     * 触发条件 = 同 (bank, 组) + tag 命中（该分支就是要训练的那条）；
      //     * 谁赢 = 程序序更早者（off 更小），与 fn_pick 的"取 off 较小者"同结论；
      //     * 载荷（target/btype/off/rvc）来自请求寄存器（纯位选，零锥）。
      //   语义差别只在"同拍正好覆盖掉另一条 off 更大的**唯一**候选"这一极窄情形：
      //   那一拍仍会预测被覆盖的旧项（一次错预测），下一拍起与基线逐位一致。
      //   A-233（2026-12-04）实测：**不要**给这个旁路补 `dir>=2` 门控。补回后
      //   asm9 1,390,198 → 1,398,691（更差）：被抑制的那些 taken 大多是**正确**
      //   预测（刚训练成 taken 的冷项），抑制它等于让 taken 分支走非零气泡。
      //   基线在该拍也会判 taken（基线 decide 与写同拍），差别只在"哪一拍"。
      // -----------------------------------------------------------------------
      automatic logic       p_any  = 1'b0;
      automatic logic [0:0] p_lane = 1'b0;
      for (int l = 0; l < 2; l++) begin
        if (!inv_busy_q && i_wr_valid[l] && (wr_bank[l] == k) &&
            (wr_set[l] == rd_addr[k]) &&
            (i_wr_pc[l][VA_W-1:BPU_UBTB_TAG_LSB] == i_rd_tag[blk_of_bank[k]])) begin
          p_any  = 1'b1;
          p_lane = 1'(l);
        end
      end
      o_hit[b]    = b_hit[k];
      o_target[b] = b_tgt[k];
      o_btype[b]  = b_btype[k];
      o_off[b]    = b_off[k];
      o_rvc[b]    = b_rvc[k];
      o_ctr[b]    = b_ctr[k];
      if (p_any && i_l0btb_en && (!b_hit[k] || (i_wr_off[p_lane] <= b_off[k]))) begin
        o_hit[b]    = 1'b1;
        o_target[b] = i_wr_target[p_lane];
        o_btype[b]  = i_wr_btype[p_lane];
        o_off[b]    = i_wr_off[p_lane];
        o_rvc[b]    = i_wr_rvc[p_lane];
        o_ctr[b]    = 2'd2;
      end
      for (int s = 0; s < NS; s++) begin
        o_slot_hit[b][s]   = b_slot_hit[k][s];
        o_slot_taken[b][s] = b_slot_taken[k][s];
        o_slot_off[b][s]   = b_slot_off[k][s];
        o_slot_dir[b][s]   = b_slot_dir[k][s];
      end
      o_slot2_hit[b]    = b_slot2_hit[k];
      o_slot2_off[b]    = b_slot2_off[k];
      o_slot2_target[b] = b_slot2_tgt[k];
    end
  end

`ifdef SIM
  // ---------------------------------------------------------------------------
  // I-8 不变量：同组两槽在**同一 tag 命中**下 off 必须互不相同。
  //
  // **在时钟沿采样稳定态**（2026-12-01，VCS 19/0 修复）：
  //   `rd_data_eff` 是组合量（含 I-5 同拍写旁路），若在 `always_comb` 里逐 delta
  //   判定，会把"同拍写 mux 尚未收敛"的中间值当成两槽同 off —— VCS 实测
  //   （ISA_AMO / ISA_FP / ISA_IMAC / ISA_EXT）comb 每拍报、**posedge 采样一次都不报**，
  //   即 delta 瞬态而非表状态违例（同一 RTL 在 Verilator 的最优化求值顺序下也不出现）。
  //   改在 posedge 采样：判定的是本拍沿上的稳定值（写旁路此时已收敛，故"本拍写入
  //   造成的真重复"仍会在本沿被抓到；已有的重复在下一沿被抓到）。
  //   真重复检测能力由 `verification/tb/unit/bpu/run_mutation.sh i8dup` 守护（变异 fn_pick 让同
  //   off 写到另一槽 ⇒ 断言必须报）。
  // ---------------------------------------------------------------------------
  always_ff @(posedge clk_i) begin
    if (rst_n) begin
      for (int k = 0; k < NB; k++) begin
        automatic logic [NS-1:0] v;
        automatic logic [1:0] bk = blk_of_bank[k];
        v = '0;
        for (int s = 0; s < NS; s++) begin
          v[s] = rd_data_eff[k][s][VLD_LSB] &&
                 (rd_data_eff[k][s][TAG_LSB+:BPU_UBTB_TAG_W] == i_rd_tag[bk]);
        end
        for (int s = 0; s < NS; s++) begin
          for (int t = s + 1; t < NS; t++) begin
            if (v[s] && v[t]) begin
              assert (rd_data_eff[k][s][OFF_LSB+:3] != rd_data_eff[k][t][OFF_LSB+:3])
                else $error("uBTB: two slots of block %0d carry the same off", bk);
            end
          end
        end
      end
    end
  end
`endif
