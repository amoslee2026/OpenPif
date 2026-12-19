// openpif_ittage.sv — ITTAGE 间接目标预测（4 bank × 4 表 × 16 项 × 48 bit）
//
// 职责
//   为不经过 RAS 的 JALR/C.JR/C.JALR 提供目标：F1 用 pc 与间接历史 ih 折叠算
//   索引/标签，F2 四块 × 四表组合读（flop 阵列），F3 取最长匹配表。
//   四张表历史长度 {4,10,24,56}，表内索引 4 位、标签 8 位，项含 target[38:1] + ctr2。
//
// 时钟 / 复位
//   单时钟 `clk_i`，异步置位 `rst_n`（同步释放由顶层负责）。表体无复位；
//   `i_inval`（mcor.IBP_INV）以 16 拍扫掠清全部项（每拍 16 个阵列各清一项）。
//
// 关键不变量
//   I-1 只在「目标与预测不同」或「未命中分配」时写表；命中且目标相同不写，
//       故写口是盲写（无需读改写），与 bpu.md §5.4 的更新语义一致。
//   I-2 预测优先级：最长匹配表 → （顶层）FTB 历史目标 → 顺序地址。
//   I-3 读延迟 0：`o_*` 在 F3 由 F2 末寄存的读数据与标签确定。
//
// @spec-ref spec/design/microarch/bpu.md §5.4、§2.3（12,288 bit / 48 bit 项）、§10（IBP_INV）
// @spec-invariant 复位/无效化把有效项清 0（tag=target=ctr=0）：ITTAGE 无 valid 位，
//   命中要求 tag 相等，清 0 后只有 tag 散列为 0 的地址可能误命中，靠 E1 校正自愈。
// @agent-caution 四张表必须独立阵列；合并会破坏 bpu.md §4 的 F2 同拍四表读。

module openpif_ittage
  import openpif_params_pkg::*;
  import openpif_bpu_pkg::*;
(
    input  logic                                        clk_i,
    input  logic                                        rst_n,

    // ---- 使能（mhcr.IBPE，电平）-----------------------------------------
    input  logic                                        i_ibpe,

    // ---- F1：四块 pc + 四张表的 ih 折叠 ---------------------------------
    input  logic                                        i_f1_valid,
    input  logic [BPU_FETCH_BLOCKS-1:0][VA_W-1:0]       i_f1_pc,
    input  logic [BPU_ITTAGE_TABLES-1:0][7:0]           i_fold,

    // ---- F3：目标判定 ----------------------------------------------------
    output logic                                        o_f3_valid,
    output logic [BPU_FETCH_BLOCKS-1:0]                 o_hit,
    output logic [BPU_FETCH_BLOCKS-1:0][2:0]            o_tbl,       // 1..4，0=miss
    output logic [BPU_FETCH_BLOCKS-1:0][VA_W-2:0]       o_target,

    // ---- E1+1：训练（命中改写 / 分配）-----------------------------------
    input  logic [1:0]                                  i_upd_valid,
    input  logic [1:0][VA_W-1:0]                        i_upd_pc,
    input  logic [1:0][BPU_ITTAGE_TABLES-1:0][7:0]      i_upd_fold,
    input  logic [1:0][2:0]                             i_upd_tbl,        // 0=不写
    input  logic [1:0][VA_W-2:0]                        i_upd_target,
    input  logic [1:0][1:0]                             i_upd_ctr,        // 写入的新计数器

    // ---- IBP_INV（mcor.IBP_INV，单拍脉冲）--------------------------------
    input  logic                                        i_inval,
    output logic                                        o_busy
);

  localparam int NB = BPU_FETCH_BLOCKS;
  localparam int NT = BPU_ITTAGE_TABLES;
  localparam int IW = BPU_ITTAGE_IDX_W;
  localparam int TW = BPU_ITTAGE_TAG_W;
  localparam int EW = BPU_ITTAGE_W;

  localparam int CTR_LSB = 0;
  localparam int TGT_LSB = 2;
  localparam int TAG_LSB = TGT_LSB + (VA_W - 1);

  // ---------------------------------------------------------------------------
  // 无效化扫掠：16 项/bank，每拍 4 bank × 4 表各清一项
  // ---------------------------------------------------------------------------
  logic       inv_busy_q;
  logic [4:0] inv_cnt_q;
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      inv_busy_q <= 1'b0;
      inv_cnt_q  <= '0;
    end else if (i_inval) begin
      inv_busy_q <= 1'b1;
      inv_cnt_q  <= '0;
    end else if (inv_busy_q) begin
      inv_cnt_q <= inv_cnt_q + 5'd1;
      if (inv_cnt_q == 5'(BPU_ITTAGE_DEPTH - 1)) begin
        inv_busy_q <= 1'b0;
      end
    end
  end

  assign o_busy = inv_busy_q;

  // ---------------------------------------------------------------------------
  // F1 组合散列 → F2 地址寄存器
  // ---------------------------------------------------------------------------
  logic [NB-1:0][NT-1:0][IW-1:0] idx_c;
  logic [NB-1:0][NT-1:0][TW-1:0] tag_c;

  always_comb begin
    for (int b = 0; b < NB; b++) begin
      for (int t = 0; t < NT; t++) begin
        idx_c[b][t] = bpu_ittage_idx(i_f1_pc[b][7:4], i_fold[t]);
        tag_c[b][t] = bpu_ittage_tag(i_f1_pc[b][VA_W-1:12], i_fold[t]);
      end
    end
  end

  logic                          f2_valid_q, f3_valid_q;
  logic [NB-1:0][NT-1:0][IW-1:0] idx_f2_q;
  logic [NB-1:0][NT-1:0][TW-1:0] tag_f2_q, tag_f3_q;
  // flop 阵列 RDLAT=0：读数据与 idx_f2_q 同拍组合有效，必须在 F2 末锁存后再进 F3
  logic [NB-1:0][NT-1:0][EW-1:0] dat_f3_q;

  // 读口 / 写口（声明必须在 F2 寄存器块之前：DC 要求变量先声明后使用，否则 VER-956）
  logic [NB-1:0][NT-1:0]         rd_en;
  logic [NB-1:0][NT-1:0][IW-1:0] rd_addr;
  logic [NB-1:0][NT-1:0][EW-1:0] rd_data;
  logic [NB-1:0][NT-1:0]         wr_en;
  logic [NB-1:0][NT-1:0][IW-1:0] wr_addr;
  logic [NB-1:0][NT-1:0][EW-1:0] wr_data;

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      f2_valid_q <= 1'b0;
      f3_valid_q <= 1'b0;
      idx_f2_q   <= '0;
      tag_f2_q   <= '0;
      tag_f3_q   <= '0;
      dat_f3_q   <= '0;
    end else begin
      f2_valid_q <= i_f1_valid;
      f3_valid_q <= f2_valid_q;
      idx_f2_q   <= idx_c;
      tag_f2_q   <= tag_c;
      tag_f3_q   <= tag_f2_q;
      dat_f3_q   <= rd_data;
    end
  end

  // ---------------------------------------------------------------------------
  // 读口 / 写口的驱动（声明见 F2 寄存器块之前）
  // ---------------------------------------------------------------------------
  logic [1:0][IW-1:0]            s_idx;
  logic [1:0][TW-1:0]            s_tag;
  logic [1:0][1:0]               s_bank;

  always_comb begin
    s_idx  = '0;
    s_tag  = '0;
    s_bank = '0;
    for (int s = 0; s < 2; s++) begin
      s_bank[s] = i_upd_pc[s][5:4];
      s_idx[s]  = bpu_ittage_idx(i_upd_pc[s][7:4], i_upd_fold[s][i_upd_tbl[s] == 3'd0
                                                              ? 0 : i_upd_tbl[s]-1]);
      s_tag[s]  = bpu_ittage_tag(i_upd_pc[s][VA_W-1:12],
                                 i_upd_fold[s][i_upd_tbl[s] == 3'd0
                                               ? 0 : i_upd_tbl[s]-1]);
    end
  end

  always_comb begin
    rd_en   = '0;
    rd_addr = '0;
    wr_en   = '0;
    wr_addr = '0;
    wr_data = '0;

    for (int b = 0; b < NB; b++) begin
      for (int t = 0; t < NT; t++) begin
        rd_en[b][t]   = f2_valid_q;
        rd_addr[b][t] = idx_f2_q[b][t];
      end
    end

    for (int b = 0; b < NB; b++) begin
      for (int t = 0; t < NT; t++) begin
        if (inv_busy_q) begin
          wr_en[b][t]   = 1'b1;
          wr_addr[b][t] = inv_cnt_q[IW-1:0];
          wr_data[b][t] = '0;
        end else begin
          for (int s = 1; s >= 0; s--) begin
            if (i_upd_valid[s] && (s_bank[s] == 2'(b)) &&
                (i_upd_tbl[s] == 3'(t + 1))) begin
              wr_en[b][t]   = 1'b1;
              wr_addr[b][t] = s_idx[s];
              wr_data[b][t] = {s_tag[s], i_upd_target[s], i_upd_ctr[s]};
            end
          end
        end
      end
    end
  end

  openpif_sram_bpu_ittage u_ittage (
      .clk_i      (clk_i),
      .rd_en_i    (rd_en),
      .rd_addr_i  (rd_addr),
      .rd_data_o  (rd_data),
      .bit_flip_i ('0),
      .wr_en_i    (wr_en),
      .wr_addr_i  (wr_addr),
      .wr_data_i  (wr_data)
  );

  // ---------------------------------------------------------------------------
  // F3：最长匹配表优先
  // ---------------------------------------------------------------------------
  always_comb begin
    o_f3_valid = f3_valid_q;
    o_hit      = '0;
    o_tbl      = '0;
    o_target   = '0;
    for (int b = 0; b < NB; b++) begin
      for (int t = NT-1; t >= 0; t--) begin
        if (dat_f3_q[b][t][TAG_LSB+:TW] == tag_f3_q[b][t]) begin
          if (o_tbl[b] == 3'd0) begin
            o_tbl[b]    = 3'(t + 1);       // 从最长历史开始扫，首个匹配即最长
            o_target[b] = dat_f3_q[b][t][TGT_LSB+:VA_W-1];
          end
        end
      end
      o_hit[b] = i_ibpe && f3_valid_q && (o_tbl[b] != 3'd0);
    end
  end

`ifdef SIM
  // I-174：表项无 valid 位，清零态（tag=target=0）只能靠"散列值永不为 0"来区分。
  // 这条断言把该不变量钉死在 RTL 上：任何让 tag 落回 0 的散列改动都会立刻红。
  always_ff @(posedge clk_i) begin
    if (f3_valid_q) begin
      for (int b = 0; b < NB; b++) begin
        for (int t = 0; t < NT; t++) begin
          assert (tag_f3_q[b][t] != '0)
            else $error("ittage: tag hash produced 0 (cleared entry would falsely hit)");
        end
      end
    end
  end
`endif

endmodule
