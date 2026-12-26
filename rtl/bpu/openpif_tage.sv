// openpif_tage.sv — TAGE 方向预测器（T0 基表 + T1..T4 tagged 表，四块并行）
//
// 职责
//   每拍对一个 64 B 取指组的四个 16 B 块（A..D）各做一次方向预测：
//   F1 由 pc 与 GHR 折叠算索引/标签并寄存，F2 读 16 个 tagged bank 与 4 个 T0 bank，
//   F3 比标签、选 provider/alt、按 `ctr ≥ 4`（T0 为 `ctr ≥ 2`）定方向。
//   训练在 E1+1 进行：blinded 计数器写（旧值由调用方随 SUQ 元数据带回），
//   因此不需要第二个读口，也不与下一拍的 F2 读冲突。
//
// 时钟 / 复位
//   单时钟 `clk_i`，异步置位 `rst_n`（同步释放由顶层负责）。表体无复位：
//   `i_bht_inv` 用扫掠方式把每项写成复位值（见下）。
//
// 参数
//   几何全部来自 `openpif_bpu_pkg`：4 张 tagged 表 × 4 bank × 512 项 × 14 bit
//   （tag 10 + ctr 3 + u 1）+ T0 4 bank × 1024 项 × 2 bit（bpu.md §2.2）。
//
// 关键不变量
//   I-1 provider = 标签匹配的最长历史表（T4→T1）；无匹配则 T0。
//       alt = 次长匹配表，仍无则 T0。
//   I-2 `ctr ≥ 4` 判 taken；T0 用 2 位弱计数器 `ctr ≥ 2`。无 SC/LP（bpu.md §5.3）。
//       T0W 例外（本次新增）：provider 计数器处于弱态（3/4）且 u=0 而 T0 判 taken 时，方向取 T0
//       （单向"not-taken → taken"修正；只改方向输出，训练/分配规则不变）。
//   I-3 表项格式 {tag[13:4], ctr[3:1], u[0]}；写只由 E1+1 训练与 BHT_INV 驱动。
//   I-4 训练同拍两槽落同一 bank+表时 slot0 优先（bpu.md §4：正常情况 A/B bank 各一）。
//   I-5 `o_f3_dir` 在 `i_bpe=0` 时恒 0（bpu.md §12 断言⑤）。
//
// @spec-ref spec/design/microarch/bpu.md §2.2、§4、§5.3、§6（S_TRAIN/S_HIST）、§10（BHT_INV）
// @spec-ref spec/design/microarch/interface.md §6（F3 组合预算）
// @spec-invariant 训练用**盲写**（旧 ctr/u 由端口带回）：16 个 1R1W 阵列没有空闲读口，
//   这是与 bpu.md §5.3「同址读写由写旁路覆盖」等价的实现选择。
// @spec-invariant BHT_INV 以 1024 拍扫掠复位（T0 每 bank 1024 项为下限）；tagged 表
//   写为 tag=0/ctr=3/u=0——1R1W 阵列无法读改写保留旧 tag，弱 not-taken 复位值保证
//   首条命中项按 not-taken 预测并自愈（bpu.md §10 只要求清计数器与 u 位）。
// @agent-caution 若改 RDLAT 或 bank 划分，必须同步 bpu.md §4 的 F2/F3 时序表与
//   `spec/design/timing_budget.d/bpu.json` 的 arrival/required。

module openpif_tage
  import openpif_params_pkg::*;
  import openpif_bpu_pkg::*;
#(
    // v2 candidate-B 保真度（缺省 0 = 已交付行为；openpif_bpu_top 传 BPU_V2_*
    // 常量，故系统默认 = candidate B）。语义见 openpif_bpu_pkg 的开关表。
    parameter bit PER_PC    = 1'b0,   // PredTagePC：索引/标签混入分支半字号
    parameter bit T0_ALWAYS = 1'b0,   // PredT0Always：每条 cond 都训练 T0
    parameter bit TAGE_FULL = 1'b0,   // PredTageFull：弱 provider 时训练 alt 表
    // PredTageAlt2：弱 provider 回落先咨询 alt（次长历史表）再回落 T0。
    parameter bit TAGE_ALT2 = 1'b0,
    // PredTageT1Fb：弱历史表 provider（T2/T4）回落时改读 T1 双模计数器。
    parameter bit TAGE_T1FB = 1'b0
) (
    input  logic                                    clk_i,
    input  logic                                    rst_n,

    // ---- 方向使能（mhcr.BPE，电平）---------------------------------------
    input  logic                                    i_bpe,

    // ---- F1：组内四块 pc + 四张表的历史折叠（GHR 共享）--------------------
    input  logic                                    i_f1_valid,
    input  logic [BPU_FETCH_BLOCKS-1:0][VA_W-1:0]   i_f1_pc,
    // 每块预测分支的块内半字号（uBTB/快跳对的 off；miss 时 0）。
    // PER_PC=1 时进索引/标签：同一 16 B 块内不同分支各自成项。
    input  logic [BPU_FETCH_BLOCKS-1:0][2:0]        i_f1_off,
    input  logic [BPU_TAGE_TABLES-1:0][9:0]         i_fold,

    // ---- F3：方向判定 -----------------------------------------------------
    output logic                                    o_f3_valid,
    output logic [BPU_FETCH_BLOCKS-1:0]             o_f3_dir,
    output logic [BPU_FETCH_BLOCKS-1:0][2:0]        o_f3_provider,
    output logic [BPU_FETCH_BLOCKS-1:0][2:0]        o_f3_alt,
    output logic [BPU_FETCH_BLOCKS-1:0][1:0]        o_f3_conf,
    // 训练元数据（随分支进 SUQ，E1+1 盲写回，bpu.md §2.3 SUQ 字段）
    output logic [BPU_FETCH_BLOCKS-1:0][2:0]        o_f3_prov_ctr,
    output logic [BPU_FETCH_BLOCKS-1:0]             o_f3_prov_u,
    output logic [BPU_FETCH_BLOCKS-1:0][2:0]        o_f3_alt_ctr,
    output logic [BPU_FETCH_BLOCKS-1:0][1:0]        o_f3_t0_ctr,

    // ---- E1+1：训练（每拍 2 项，按解析序）--------------------------------
    input  logic [1:0]                              i_upd_valid,
    input  logic [1:0][VA_W-1:0]                    i_upd_pc,
    // I-69：训练写回用的**预测时**块内半字号（= `bpu_meta_t.off`，随 F3 快照带回）。
    // PER_PC=1 时必须用它而不是实测 `pc[3:1]`：读侧键里的 off 就是 F1 那一次的
    // 预测值，两者不同 ⇒ 读一项、写另一项（I-65）。PER_PC=0 时本端口无影响。
    input  logic [1:0][2:0]                         i_upd_off,
    input  logic [1:0][BPU_TAGE_TABLES-1:0][9:0]    i_upd_fold,
    input  logic [1:0]                              i_upd_taken,
    input  logic [1:0][2:0]                         i_upd_provider,
    input  logic [1:0][2:0]                         i_upd_alt,
    input  logic [1:0][2:0]                         i_upd_prov_ctr,
    input  logic [1:0]                              i_upd_prov_u,
    input  logic [1:0][2:0]                         i_upd_alt_ctr,
    input  logic [1:0][1:0]                         i_upd_t0_ctr,
    input  logic [1:0][2:0]                         i_upd_alloc_tbl,  // 0=不分配，1..4=T1..T4

    // ---- BHT_INV（mcor.BHT_INV，单拍脉冲）--------------------------------
    input  logic                                    i_bht_inv,
    output logic                                    o_busy
);

  localparam int NB = BPU_FETCH_BLOCKS;
  localparam int NT = BPU_TAGE_TABLES;
  localparam int IW = BPU_TAGE_IDX_W;
  localparam int TW = BPU_TAGE_TAG_W;
  localparam int EW = BPU_TAGE_W;

  // ---------------------------------------------------------------------------
  // 饱和计数：TAGE 3 位（0..7）、T0 2 位（0..3）。
  // ---------------------------------------------------------------------------
  function automatic logic [2:0] sat_inc3(input logic [2:0] v);
    return (v == 3'd7) ? 3'd7 : v + 3'd1;
  endfunction

  function automatic logic [2:0] sat_dec3(input logic [2:0] v);
    return (v == 3'd0) ? 3'd0 : v - 3'd1;
  endfunction

  function automatic logic [1:0] sat_inc2(input logic [1:0] v);
    return (v == 2'd3) ? 2'd3 : v + 2'd1;
  endfunction

  function automatic logic [1:0] sat_dec2(input logic [1:0] v);
    return (v == 2'd0) ? 2'd0 : v - 2'd1;
  endfunction

  // ---------------------------------------------------------------------------
  // F1 组合：索引/标签散列 + T0 组合读（RDLAT=0）
  // 前置条件：`i_f1_pc[b]` 已按 16 B 对齐（顶层保证）。边界：不检查块序。
  // ---------------------------------------------------------------------------
  logic [NB-1:0][NT-1:0][IW-1:0] idx_c;
  logic [NB-1:0][NT-1:0][TW-1:0] tag_c;
  logic [NB-1:0][BPU_T0_IDX_W-1:0] t0_idx_c;
  logic [NB-1:0][1:0] t0_rd_c;
  logic [NB-1:0]       t0_rd_en_c;

  always_comb begin
    t0_rd_en_c = '0;
    for (int b = 0; b < NB; b++) begin
      t0_idx_c[b]   = bpu_t0_idx_pc(i_f1_pc[b], i_f1_off[b], PER_PC);
      t0_rd_en_c[b] = i_f1_valid;
      for (int t = 0; t < NT; t++) begin
        idx_c[b][t] = bpu_tage_idx_pc(i_f1_pc[b][14:6], i_fold[t],
                                      i_f1_off[b], PER_PC);
        tag_c[b][t] = bpu_tage_tag_pc(i_f1_pc[b][VA_W-1:12], i_fold[t],
                                      i_f1_off[b], PER_PC);
      end
    end
  end

  // ---------------------------------------------------------------------------
  // 流水寄存器
  //   F1→F2：索引（SRAM 地址）、标签、valid；T0 组合读值
  //   F2→F3：标签、valid（SRAM 的 RDLAT=1 已在 F2 末寄存数据）
  // ---------------------------------------------------------------------------
  logic                                         f2_valid_q, f3_valid_q;
  logic [NB-1:0][NT-1:0][IW-1:0]                idx_f2_q;
  logic [NB-1:0][NT-1:0][TW-1:0]                tag_f2_q, tag_f3_q;
  logic [NB-1:0][1:0]                           t0_f1_q, t0_f2_q;

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      f2_valid_q <= 1'b0;
      f3_valid_q <= 1'b0;
      idx_f2_q   <= '0;
      tag_f2_q   <= '0;
      tag_f3_q   <= '0;
      t0_f1_q    <= '0;
      t0_f2_q    <= '0;
    end else begin
      f2_valid_q <= i_f1_valid;
      idx_f2_q   <= idx_c;
      tag_f2_q   <= tag_c;
      tag_f3_q   <= tag_f2_q;
      f3_valid_q <= f2_valid_q;
      t0_f1_q    <= t0_rd_c;
      t0_f2_q    <= t0_f1_q;
    end
  end

  // ---------------------------------------------------------------------------
  // 表体：16 个 tagged 阵列 + 4 个 T0 阵列（rtl/mem 双视图 wrapper）
  // 读：F2 有效时按 `idx_f2_q` 读；写：训练/BHT_INV 生成。
  // ---------------------------------------------------------------------------
  logic [NT-1:0][NB-1:0]     tage_rd_en;
  logic [NT-1:0][NB-1:0][IW-1:0] tage_rd_addr;
  logic [NT-1:0][NB-1:0][EW-1:0] tage_rd_data;
  logic [NT-1:0][NB-1:0]     tage_wr_en;
  logic [NT-1:0][NB-1:0][IW-1:0] tage_wr_addr;
  logic [NT-1:0][NB-1:0][EW-1:0] tage_wr_data;
  logic [NB-1:0]             t0_wr_en;
  logic [NB-1:0][BPU_T0_IDX_W-1:0] t0_wr_addr;
  logic [NB-1:0][1:0]        t0_wr_data;

  // ---- BHT_INV 扫掠 ---------------------------------------------------------
  logic        inv_busy_q;
  logic [9:0]  inv_cnt_q;
  logic        inv_last;
  assign inv_last = (inv_cnt_q == 10'd1023);

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      inv_busy_q <= 1'b0;
      inv_cnt_q  <= '0;
    end else if (i_bht_inv) begin
      inv_busy_q <= 1'b1;
      inv_cnt_q  <= '0;
    end else if (inv_busy_q) begin
      inv_cnt_q <= inv_cnt_q + 10'd1;
      if (inv_last) begin
        inv_busy_q <= 1'b0;
      end
    end
  end

  assign o_busy = inv_busy_q;

  // ---- 训练槽的地址/标签/数据（组合）---------------------------------------
  logic [1:0][IW-1:0]              s_bank_idx;
  logic [1:0][1:0]                 s_bank;
  logic [1:0][BPU_T0_IDX_W-1:0]    s_t0_idx;
  logic [1:0][NT-1:0][IW-1:0]      s_idx;
  logic [1:0][NT-1:0][TW-1:0]      s_tag;
  logic [1:0][NT-1:0]              s_wr_en;
  logic [1:0][NT-1:0][EW-1:0]      s_wr_data;
  logic [1:0]                      s_t0_wr_en;
  logic [1:0][1:0]                 s_t0_data;
  logic [1:0][2:0]                 s_prov, s_alt, s_alloc_tbl;
  logic [1:0]                      s_u_new, s_alloc;

  always_comb begin
    for (int s = 0; s < 2; s++) begin
      s_bank[s]      = i_upd_pc[s][5:4];
      s_bank_idx[s]  = i_upd_pc[s][14:6];
      // PER_PC：训练侧键的 off = **预测时**的块内半字号（`i_upd_off` = meta.off）。
      // 这是 I-69 的核心：读侧（F1）用的就是这个值（uBTB 命中项存的 off），两侧
      // 同源 ⇒ 训练一定写回"本次读出来的那一项"。旧的实测 `pc[3:1]` 只在 uBTB
      // 命中且 uBTB 项新鲜时才等于它，否则写另一项（I-65）。
      s_t0_idx[s]    = bpu_t0_idx_pc(i_upd_pc[s], i_upd_off[s], PER_PC);
      s_t0_wr_en[s]  = 1'b0;
      s_t0_data[s]   = 2'd0;
      s_prov[s]      = i_upd_provider[s];
      s_alt[s]       = i_upd_alt[s];
      s_alloc_tbl[s] = i_upd_alloc_tbl[s];
      // provider 是否判错（T0 用 2 位基表计数）；alt 是否恰好正确（决定 u 位）
      s_u_new[s] = (s_prov[s] == 3'd0)
                   ? ((bpu_t0_taken(i_upd_t0_ctr[s]) == i_upd_taken[s])
                      ? 1'b0
                      : (bpu_t0_taken(i_upd_t0_ctr[s]) == i_upd_taken[s]))
                   : ((bpu_tage_taken(i_upd_prov_ctr[s]) == i_upd_taken[s])
                      ? i_upd_prov_u[s]
                      : ((s_alt[s] == 3'd0 ? bpu_t0_taken(i_upd_t0_ctr[s])
                                           : bpu_tage_taken(i_upd_alt_ctr[s]))
                         == i_upd_taken[s]));
      s_alloc[s] = ((s_prov[s] == 3'd0)
                    ? (bpu_t0_taken(i_upd_t0_ctr[s]) != i_upd_taken[s])
                    : ((bpu_tage_taken(i_upd_prov_ctr[s]) != i_upd_taken[s]) &&
                       (!i_upd_prov_u[s])));
      for (int t = 0; t < NT; t++) begin
        s_idx[s][t]     = bpu_tage_idx_pc(s_bank_idx[s], i_upd_fold[s][t],
                                          i_upd_off[s], PER_PC);
        s_tag[s][t]     = bpu_tage_tag_pc(i_upd_pc[s][VA_W-1:12], i_upd_fold[s][t],
                                          i_upd_off[s], PER_PC);
        s_wr_en[s][t]   = 1'b0;
        s_wr_data[s][t] = '0;
      end
    end

    for (int s = 0; s < 2; s++) begin
      if (i_upd_valid[s]) begin
        // ---- T0 基表 ------------------------------------------------------
        // candidate B（PredT0Always）：每条条件分支都训练 T0。旧 RTL 只在 T0 是
        // provider 时训练，一旦某条分支被 tagged 表接管，T0 的对应项就冻结在旧值；
        // provider 因别名/失效回落时，2 位弱计数给出的方向是错的。
        if (T0_ALWAYS || (s_prov[s] == 3'd0)) begin
          s_t0_wr_en[s] = 1'b1;
          s_t0_data[s]  = i_upd_taken[s] ? sat_inc2(i_upd_t0_ctr[s])
                                         : sat_dec2(i_upd_t0_ctr[s]);
        end
        if (s_prov[s] == 3'd0) begin
          // 基表判错也可以向 tagged 表分配（否则 TAGE 永远学不到第一项）
          if (s_alloc[s] && (s_alloc_tbl[s] != 3'd0)) begin
            s_wr_en[s][s_alloc_tbl[s]-1]   = 1'b1;
            s_wr_data[s][s_alloc_tbl[s]-1] = {s_tag[s][s_alloc_tbl[s]-1],
                                              i_upd_taken[s] ? 3'd4 : 3'd3,
                                              1'b0};
          end
        end else begin
          // 主表计数器 ±1，并按 spec 更新 u 位（盲写：整项重写，tag 用本次散列）
          s_wr_en[s][s_prov[s]-1]   = 1'b1;
          s_wr_data[s][s_prov[s]-1] = {s_tag[s][s_prov[s]-1],
                                       i_upd_taken[s] ? sat_inc3(i_upd_prov_ctr[s])
                                                      : sat_dec3(i_upd_prov_ctr[s]),
                                       s_u_new[s]};
          // ---- alt 表训练（PredTageFull）---------------------------------
          // provider 计数器处在弱态（3/4）时它的方向"随时会翻"，此时同时把次长
          // 匹配表（alt）的计数器往实测方向推：provider 翻错时 alt 立即接管正确
          // 方向。alt 必然是命中项（alt!=0 只在其 tag 匹配时成立），故按本次散列
          // 写回的 tag 就是它自己的 tag；u 写 1（命中项标记为有用，避免被误分配）。
          // 不引入额外读口：alt_ctr 与 alt 表号由预测快照带回。
          if (TAGE_FULL &&
              ((i_upd_prov_ctr[s] == 3'd3) || (i_upd_prov_ctr[s] == 3'd4)) &&
              (s_alt[s] != 3'd0) && (s_alt[s] != s_prov[s])) begin
            s_wr_en[s][s_alt[s]-1]   = 1'b1;
            s_wr_data[s][s_alt[s]-1] = {s_tag[s][s_alt[s]-1],
                                        i_upd_taken[s] ? sat_inc3(i_upd_alt_ctr[s])
                                                       : sat_dec3(i_upd_alt_ctr[s]),
                                        1'b1};
          end
          // provider 错且 u==0：在更长表中分配新项（ctr ∈ {3,4}、u=0）
          if (s_alloc[s] && (s_alloc_tbl[s] != 3'd0) && (s_alloc_tbl[s] > s_prov[s])) begin
            s_wr_en[s][s_alloc_tbl[s]-1]   = 1'b1;
            // 新项弱预测实测方向：taken → 4（弱 taken），not-taken → 3
            s_wr_data[s][s_alloc_tbl[s]-1] = {s_tag[s][s_alloc_tbl[s]-1],
                                              i_upd_taken[s] ? 3'd4 : 3'd3,
                                              1'b0};
          end
        end
      end
    end
  end

  // ---- 每个 bank 的写口仲裁：BHT_INV > slot0 > slot1 ------------------------
  always_comb begin
    tage_rd_en = '0;
    tage_rd_addr = '0;
    tage_wr_en = '0;
    tage_wr_addr = '0;
    tage_wr_data = '0;
    t0_wr_en = '0;
    t0_wr_addr = '0;
    t0_wr_data = '0;

    for (int t = 0; t < NT; t++) begin
      for (int b = 0; b < NB; b++) begin
        tage_rd_en[t][b]   = f2_valid_q;
        tage_rd_addr[t][b] = idx_f2_q[b][t];
      end
    end

    for (int b = 0; b < NB; b++) begin
      // T0：所有 bank 同拍扫掠；训练时只写目标 bank
      t0_wr_en[b]   = inv_busy_q;
      t0_wr_addr[b] = inv_cnt_q[9:0];
      t0_wr_data[b] = 2'd2;                       // 复位值：弱 taken（bpu.md §10）
      if (!inv_busy_q) begin
        for (int s = 0; s < 2; s++) begin
          if (i_upd_valid[s] && (s_bank[s] == b[1:0]) && s_t0_wr_en[s]) begin
            t0_wr_en[b]   = 1'b1;
            t0_wr_addr[b] = s_t0_idx[s];
            t0_wr_data[b] = s_t0_data[s];
          end
        end
      end
    end

    for (int t = 0; t < NT; t++) begin
      for (int b = 0; b < NB; b++) begin
        if (inv_busy_q && !inv_cnt_q[9]) begin
          tage_wr_en[t][b]   = 1'b1;
          tage_wr_addr[t][b] = inv_cnt_q[IW-1:0];
          // tag 无法保留（1R1W 无读改写），见模块头 @spec-invariant
          tage_wr_data[t][b] = {{TW{1'b0}}, 3'd3, 1'b0};
        end else begin
          // slot1 先判、slot0 覆盖，实现 slot0 优先
          for (int s = 1; s >= 0; s--) begin
            if (i_upd_valid[s] && (s_bank[s] == b[1:0]) && s_wr_en[s][t]) begin
              tage_wr_en[t][b]   = 1'b1;
              tage_wr_addr[t][b] = s_idx[s][t];
              tage_wr_data[t][b] = s_wr_data[s][t];
            end
          end
        end
      end
    end
  end

  openpif_sram_bpu_tage u_tage_tbl (
      .clk_i      (clk_i),
      .rd_en_i    (tage_rd_en),
      .rd_addr_i  (tage_rd_addr),
      .rd_data_o  (tage_rd_data),
      .bit_flip_i ('0),
      .wr_en_i    (tage_wr_en),
      .wr_addr_i  (tage_wr_addr),
      .wr_data_i  (tage_wr_data)
  );

  openpif_sram_bpu_t0 u_t0_tbl (
      .clk_i      (clk_i),
      .rd_en_i    (t0_rd_en_c),
      .rd_addr_i  (t0_idx_c),
      .rd_data_o  (t0_rd_c),
      .bit_flip_i ('0),
      .wr_en_i    (t0_wr_en),
      .wr_addr_i  (t0_wr_addr),
      .wr_data_i  (t0_wr_data)
  );

  // ---------------------------------------------------------------------------
  // F3 判定：四块各选 provider/alt（最长匹配优先），按阈值定方向。
  // 组合深度：4 路标签比较 → 优先级编码 → 3 位 ctr 比较，见 timing budget。
  // ---------------------------------------------------------------------------
  logic [NB-1:0][NT-1:0] hit;
  logic [NB-1:0][2:0]    prov, altc;
  logic [NB-1:0][2:0]    prov_ctr, alt_ctr;
  logic [NB-1:0]         prov_u;
  // T0W：弱 provider 单向回落 T0（见下方 always_comb 的说明）
  logic [NB-1:0]         weak_prov;

  always_comb begin
    hit = '0;
    for (int b = 0; b < NB; b++) begin
      prov[b]     = 3'd0;
      altc[b]     = 3'd0;
      prov_ctr[b] = {1'b0, t0_f2_q[b]};
      alt_ctr[b]  = {1'b0, t0_f2_q[b]};
      prov_u[b]   = 1'b0;
      for (int t = 0; t < NT; t++) begin
        hit[b][t] = (tage_rd_data[t][b][EW-1:EW-TW] == tag_f3_q[b][t]);
      end
      // 从最长历史（T4）向 T1 扫描：首个匹配为 provider，次个为 alt
      for (int t = NT-1; t >= 0; t--) begin
        if (hit[b][t]) begin
          if (prov[b] == 3'd0) begin
            prov[b]     = t[2:0] + 3'd1;
            prov_ctr[b] = tage_rd_data[t][b][3:1];
            prov_u[b]   = tage_rd_data[t][b][0];
          end else if (altc[b] == 3'd0) begin
            altc[b]     = t[2:0] + 3'd1;
            alt_ctr[b]  = tage_rd_data[t][b][3:1];
          end
        end
      end
    end
  end

  // T0W（TAGE 弱项回落 T0）：弱 provider 单向回落 T0。
  //   条件：provider 是 tagged 表（prov≠0）、计数器处在弱态（3/4）、u=0（从未被判定
  //   有用）、且 T0 基表判 taken。满足时用 T0 的方向（即把这次 not-taken 改判 taken）。
  //   为什么：弱态 + u=0 的项只可能来自盲写分配（ctr∈{3,4}）,它携带的方向信息量极低
  //   ——实测这类项 33% 判错（强态项 11%）；CoreMark i10 上它们占 tagged provider 样本
  //   的 19%、却贡献 36% 的 tagged 侧方向错。T0 是按 PC 稳定训练的 2 位计数器，在
  //   taken 方向比这种"刚生成/正在翻转"的项可靠。
  //   为什么单向：反方向（T0 判 not-taken 而 provider 判 taken）实测净损失（i1 cond_dir
  //   +232），因为被 consult 的分支以 taken 为主，改判 not-taken 会制造新的漏预测。
  //   训练不受影响：provider 计数器、u 位、分配全部按原规则更新（本项只改方向输出）。
  // PredTageAlt2：弱 provider 回落时先咨询 alt（次长历史表）而非直接 T0。
  //   prov 弱（tagged 表、u=0、ctr∈{3,4}）说明该表被别名污染、方向不可信；
  //   仅当 alt 恰为 T1（双模表，fold=0 ⇒ 索引/标签按 PC 稳定、不受历史别名污染）
  //   且 alt 不在弱态时才采信 alt 方向；alt 为 T0/T2/T3/T4 时维持 T0 回落。
  //   只改方向输出，不改训练。
  // PredTageT1Fb：弱历史表 provider（T2/T4）回落时改读 T1 双模计数器。
  //   T2/T4 的错误多为 tag 别名（同 PC 多分支撞同 tag、每分支只见部分历史），
  //   计数器被污染而方向不可信；此时若 T1（双模、fold=0、按 PC 稳定）也命中该分支
  //   且不在弱态，就用 T1 的方向，而不是回落 T0。T1 计数器已随本拍读口取回
  //   （tage_rd_data[0]），不增读口、不改训练。
  logic [NB-1:0] alt2_use;
  logic [NB-1:0] t1fb_use;
  always_comb begin
    for (int b = 0; b < NB; b++) begin
      weak_prov[b] = (prov[b] != 3'd0) && !prov_u[b] &&
                     ((prov_ctr[b] == 3'd3) || (prov_ctr[b] == 3'd4)) &&
                     bpu_t0_taken(t0_f2_q[b]);
      alt2_use[b] = TAGE_ALT2 && weak_prov[b] && (altc[b] == 3'd1) &&
                    (alt_ctr[b] != 3'd3) && (alt_ctr[b] != 3'd4);
      t1fb_use[b] = TAGE_T1FB && weak_prov[b] && !alt2_use[b] &&
                    ((prov[b] == 3'd2) || (prov[b] == 3'd4)) &&
                    hit[b][0] &&
                    (tage_rd_data[0][b][3:1] != 3'd3) &&
                    (tage_rd_data[0][b][3:1] != 3'd4);
    end
  end

  always_comb begin
    o_f3_valid   = f3_valid_q;
    o_f3_dir     = '0;
    o_f3_provider = prov;
    o_f3_alt     = altc;
    o_f3_prov_ctr = prov_ctr;
    o_f3_prov_u  = prov_u;
    o_f3_alt_ctr = alt_ctr;
    o_f3_t0_ctr  = t0_f2_q;
    o_f3_conf    = '0;
    for (int b = 0; b < NB; b++) begin
      if (f3_valid_q) begin
        o_f3_dir[b] = i_bpe &&
                      ((prov[b] == 3'd0 || weak_prov[b])
                         ? (alt2_use[b]  ? bpu_tage_taken(alt_ctr[b])
                            : t1fb_use[b] ? bpu_tage_taken(tage_rd_data[0][b][3:1])
                            : bpu_t0_taken(t0_f2_q[b]))
                         : bpu_tage_taken(prov_ctr[b]));
        o_f3_conf[b] = {(prov[b] != 3'd0), (|hit[b])};
      end
    end
  end

endmodule
