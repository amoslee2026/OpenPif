// openpif_btb.sv — FTB/BTB 目标预测表（4 bank × 512 组 × 2 路 × 2 槽）
//
// 职责
//   F2 按组索引（pc[14:6]）读两路，F3 比标签（pc[38:15]）后给出该 16 B 块内的
//   taken 槽（slot0.off < slot1.off，最多 2 条），供 F3 定案目标与块内掩码。
//   每组维护 1 位伪 LRU（优先替换未命中路）。
//
// 时钟 / 复位
//   单时钟 `clk_i`，异步置位 `rst_n`（同步释放由顶层负责）。表体无复位；
//   `i_inval`（mcor.BTB_INV）以 512 拍扫掠清两路 valid 并复位 LRU（bpu.md §10）。
//
// 参数
//   `openpif_bpu_pkg`：4096 项 = 4 bank × 512 组 × 2 路；项 115 bit = valid1 +
//   tag24 + 2×45（valid1+off3+target38+cond1+btype2）（bpu.md §2.3）。
//
// 关键不变量
//   I-1 写是**整项盲写**：读口在 F2 被预测占用，训练时由调用方（SUQ 元数据）
//       提供完整 115 bit 项，模块只做 LRU 更新（与 bpu.md §5.2「同块就地改槽」等价）。
//   I-2 `o_f3_slot_*` 取自命中路；miss 时取路 0 的内容，`o_f3_way_hit` 全 0。
//   I-3 同拍两槽落同一 bank 时 slot0 优先（bpu.md §4：A/B bank 各一）。
//   I-4 无效化优先级高于训练写。
//
// @spec-ref spec/design/microarch/bpu.md §5.2、§8、§10（BTB_INV）
// @spec-ref spec/design/microarch/interface.md §6（F3 比较/选择预算）
// @spec-invariant LRU 只在命中（F3）与写入（E1+1）时更新；写 valid 的同拍必写 LRU，
//   故任何可命中的项其 LRU 位都已定义，阵列无需复位（BTB_INV 扫掠时一并清 0）。
// @agent-caution FTB 每 bank 两路是两个独立阵列（bpu.md §2.3 的 8 阵列口径），
//   不得合并为 2R 宏；改动需同步 timing budget 的 SRAM 行。

module openpif_btb
  import openpif_params_pkg::*;
  import openpif_bpu_pkg::*;
(
    input  logic                                        clk_i,
    input  logic                                        rst_n,

    // ---- 使能（mhcr.BTB，电平）-------------------------------------------
    input  logic                                        i_btb_en,

    // ---- F2 读（四块各读自己的 bank）-------------------------------------
    input  logic                                        i_f2_valid,
    input  logic [BPU_FETCH_BLOCKS-1:0][VA_W-1:0]       i_f2_pc,

    // ---- F3 结果 ----------------------------------------------------------
    output logic                                        o_f3_valid,
    output logic [BPU_FETCH_BLOCKS-1:0][1:0]            o_f3_way_hit,
    output logic [BPU_FETCH_BLOCKS-1:0][1:0]            o_f3_slot_vld,
    output logic [BPU_FETCH_BLOCKS-1:0][1:0][2:0]       o_f3_slot_off,
    output logic [BPU_FETCH_BLOCKS-1:0][1:0][VA_W-2:0]  o_f3_slot_target,
    output logic [BPU_FETCH_BLOCKS-1:0][1:0]            o_f3_slot_cond,
    output logic [BPU_FETCH_BLOCKS-1:0][1:0][1:0]       o_f3_slot_btype,
    output logic [BPU_FETCH_BLOCKS-1:0]                 o_f3_lru_way,   // 下次优先替换的路

    // ---- E1+1 训练写（2 槽，整项盲写）-----------------------------------
    input  logic [1:0]                                  i_wr_valid,
    input  logic [1:0][VA_W-1:0]                        i_wr_pc,
    input  logic [1:0]                                  i_wr_way,
    input  logic [1:0][BPU_FTB_W-1:0]                   i_wr_data,

    // ---- BTB_INV（mcor.BTB_INV，单拍脉冲）--------------------------------
    input  logic                                        i_inval,
    output logic                                        o_busy
);

  localparam int NB  = BPU_FETCH_BLOCKS;
  localparam int NW  = BPU_FTB_WAYS;
  localparam int EW  = BPU_FTB_W;
  localparam int SET = BPU_FTB_SETS;

  // 项字段（LSB 起）：slot0 | slot1 | tag | valid
  localparam int SLOT_W    = BPU_FTB_SLOT_W;
  localparam int SLOT1_LSB = 0;
  localparam int SLOT0_LSB = SLOT_W;
  localparam int TAG_LSB   = 2 * SLOT_W;
  localparam int VLD_LSB   = EW - 1;

  // 槽字段（LSB 起）：btype | cond | target | off | valid
  localparam int SB_LSB = 0;                    // btype 2 bit
  localparam int SC_LSB = SB_LSB + 2;           // cond  1 bit
  localparam int ST_LSB = SC_LSB + 1;           // target VA[38:1]
  localparam int SO_LSB = ST_LSB + (VA_W - 1);  // off 3 bit
  localparam int SV_LSB = SO_LSB + 3;           // valid 1 bit

  // ---------------------------------------------------------------------------
  // 无效化扫掠：512 组，每拍四 bank 同时写两路
  // ---------------------------------------------------------------------------
  logic        inv_busy_q;
  logic [9:0]  inv_cnt_q;
  logic        inv_last;
  assign inv_last = (inv_cnt_q == 10'(SET - 1));

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      inv_busy_q <= 1'b0;
      inv_cnt_q  <= '0;
    end else if (i_inval) begin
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

  // ---------------------------------------------------------------------------
  // 读口 / 写口
  // ---------------------------------------------------------------------------
  logic [NB-1:0]            rd_en;
  logic [NB-1:0][8:0]       rd_addr;
  logic [NB-1:0][NW-1:0][EW-1:0] rd_data;
  logic [NB-1:0][NW-1:0][EW-1:0] rd_data_pre;   // I-214：预寄存组合读出（F2 同拍可见）
  logic [NB-1:0][NW-1:0]    wr_en;
  logic [NB-1:0][8:0]       wr_addr;
  logic [NB-1:0][NW-1:0][EW-1:0] wr_data;

  // F2→F3 寄存（SRAM RDLAT=1 已在 F2 末寄存数据，这里只延 valid；
  // I-214 后 tag 比较整体前移到 F2 拍（way_hit_pre_q），tag_f3_q 不再需要）
  logic                       f3_valid_q;
  logic [NB-1:0][NW-1:0]    way_hit_pre_q;

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      f3_valid_q <= 1'b0;
      way_hit_pre_q <= '0;
    end else begin
      f3_valid_q <= i_f2_valid;
      for (int b = 0; b < NB; b++) begin
        for (int w = 0; w < NW; w++) begin
          way_hit_pre_q[b][w] <= i_f2_valid && rd_data_pre[b][w][VLD_LSB] &&
              (rd_data_pre[b][w][TAG_LSB+:BPU_FTB_TAG_W] == i_f2_pc[b][VA_W-1:15]);
        end
      end
    end
  end


  always_comb begin
    rd_en   = '0;
    rd_addr = '0;
    wr_en   = '0;
    wr_addr = '0;
    wr_data = '0;

    for (int b = 0; b < NB; b++) begin
      rd_en[b]   = i_f2_valid;
      rd_addr[b] = i_f2_pc[b][14:6];
      wr_addr[b] = inv_busy_q ? inv_cnt_q[8:0] : i_wr_pc[0][14:6];
    end

    if (inv_busy_q) begin
      for (int b = 0; b < NB; b++) begin
        wr_en[b]   = 2'b11;
        wr_data[b] = '0;                        // valid=0 即失效
      end
    end else begin
      // 每个 bank 只有一个写地址（8 个 1R1W 阵列：4 bank × 2 way），但两个训练
      // lane 可能命中**同一个 bank 的不同组**（bank = pc[5:4]，与组号 pc[14:6]
      // 无关）。旧实现把两个 lane 的 wr_en 都置位、地址取最后一个 lane 的组号：
      // 后一个 lane 的整项会被写进前一个 lane 的组——双槽保留（会带"另一槽"）
      // 后这是结构性错误（别的行的槽被搬进本组）。按 bank 只放行一个 lane：
      // 优先 lane0（程序序更老），lane1 同 bank 时本拍丢弃（预测表是 cache，
      // 丢一次训练只损失精度，绝不写错项）。
      for (int b = 0; b < NB; b++) begin
        if (i_wr_valid[0] && (i_wr_pc[0][5:4] == 2'(b))) begin
          wr_addr[b]                = i_wr_pc[0][14:6];
          wr_en[b][i_wr_way[0]]     = 1'b1;
          wr_data[b][i_wr_way[0]]   = i_wr_data[0];
        end else if (i_wr_valid[1] && (i_wr_pc[1][5:4] == 2'(b))) begin
          wr_addr[b]                = i_wr_pc[1][14:6];
          wr_en[b][i_wr_way[1]]     = 1'b1;
          wr_data[b][i_wr_way[1]]   = i_wr_data[1];
        end
      end
    end
  end

  openpif_sram_bpu_btb u_btb (
      .clk_i      (clk_i),
      .rd_en_i    (rd_en),
      .rd_addr_i  (rd_addr),
      .rd_data_o  (rd_data),
      .rd_data_pre_o(rd_data_pre),
      .bit_flip_i ('0),
      .wr_en_i    (wr_en),
      .wr_addr_i  (wr_addr),
      .wr_data_i  (wr_data)
  );

  // ---------------------------------------------------------------------------
  // 标签比较、槽解码与 LRU 维护
  // ---------------------------------------------------------------------------
  logic [NB-1:0][NW-1:0]     way_hit;
  logic [NB-1:0][2:0]        sel_way;      // 命中路（多路命中取路 0）
  logic [NB-1:0][EW-1:0]     sel_data;

  always_comb begin
    way_hit  = '0;
    sel_way  = '0;
    sel_data = '0;
    for (int b = 0; b < NB; b++) begin
      for (int w = 0; w < NW; w++) begin
        // I-214：比较在 F2 拍完成并寄存（way_hit_pre_q），F3 只用 flop —— 摘掉
        // 27b tag 比较锥；`tag_f3_q` 保留（sel_data 的字段仍从 rd_data 取）。
        way_hit[b][w] = f3_valid_q && way_hit_pre_q[b][w];
      end
      // 两路都可能命中（同 tag 不同项）：路 0 优先
      sel_way[b]  = way_hit[b][0] ? 3'd0 : (way_hit[b][1] ? 3'd1 : 3'd2);
      sel_data[b] = way_hit[b][0] ? rd_data[b][0] : rd_data[b][1];
    end
  end

  always_comb begin
    o_f3_valid      = f3_valid_q;
    o_f3_way_hit    = way_hit;
    o_f3_slot_vld   = '0;
    o_f3_slot_off   = '0;
    o_f3_slot_target = '0;
    o_f3_slot_cond  = '0;
    o_f3_slot_btype = '0;
    for (int b = 0; b < NB; b++) begin
      for (int s = 0; s < BPU_FTB_SLOTS; s++) begin
        logic [SLOT_W-1:0] sl;
        sl = (s == 0) ? sel_data[b][SLOT0_LSB+:SLOT_W]
                      : sel_data[b][SLOT1_LSB+:SLOT_W];
        o_f3_slot_vld[b][s]    = i_btb_en && (sel_way[b] != 3'd2) && sl[SV_LSB];
        o_f3_slot_off[b][s]    = sl[SO_LSB+:3];
        o_f3_slot_target[b][s] = sl[ST_LSB+:VA_W-1];
        o_f3_slot_cond[b][s]   = sl[SC_LSB];
        o_f3_slot_btype[b][s]  = sl[SB_LSB+:2];
      end
    end
  end

  // ---------------------------------------------------------------------------
  // 伪 LRU：每个 {bank, set} 1 位，记录下次优先替换的路。
  // 命中（F3）或写入（E1+1）时把另一位（即刚用过的另一路）标为 victim。
  // 四块各占独立 bank，故同拍四条更新互不冲突；同 bank 内按块序 A→D 覆盖。
  // ---------------------------------------------------------------------------
  // 阵列表体来自 rtl/mem：openpif_sram_bpu_aux_btb_lru（4 bank × 512×1，
  // 每 bank 1R1W，RDLAT=0，无复位端口）。BTB_INV 的 512 拍扫掠同址写 0，
  // 与 valid 清空同拍完成；复位后不额外清零——写 valid 的同拍必写 LRU
  // （write-before-read 不变量），故任何有效项读到的 LRU 位都已定义。
  logic [NB-1:0]      lru_we;
  logic [NB-1:0][8:0] lru_addr;
  logic [NB-1:0]      lru_val;
  logic [NB-1:0]      lru_rd;

  always_comb begin
    lru_we   = '0;
    lru_addr = '0;
    lru_val  = '0;
    if (inv_busy_q) begin
      for (int b = 0; b < NB; b++) begin
        lru_we[b]   = 1'b1;
        lru_addr[b] = inv_cnt_q[8:0];
        lru_val[b]  = 1'b0;
      end
    end else begin
      for (int b = 0; b < NB; b++) begin
        if (i_wr_valid[0] && (i_wr_pc[0][5:4] == 2'(b))) begin
          lru_we[b]   = 1'b1;
          lru_addr[b] = i_wr_pc[0][14:6];
          lru_val[b]  = ~i_wr_way[0];
        end else if (i_wr_valid[1] && (i_wr_pc[1][5:4] == 2'(b))) begin
          lru_we[b]   = 1'b1;
          lru_addr[b] = i_wr_pc[1][14:6];
          lru_val[b]  = ~i_wr_way[1];
        end else if (i_f2_valid && (|way_hit[b])) begin
          lru_we[b]   = 1'b1;
          lru_addr[b] = i_f2_pc[b][14:6];
          lru_val[b]  = ~way_hit[b][1];     // 命中的另一路优先被替换
        end
      end
    end
  end

  openpif_sram_bpu_aux_btb_lru u_lru_store (
      .clk_i      (clk_i),
      .rd_en_i    (4'hF),
      .rd_addr_i  ({i_f2_pc[3][14:6], i_f2_pc[2][14:6],
                    i_f2_pc[1][14:6], i_f2_pc[0][14:6]}),
      .rd_data_o  (lru_rd),
      .bit_flip_i ('0),
      .wr_en_i    (lru_we),
      .wr_addr_i  (lru_addr),
      .wr_data_i  (lru_val)
  );

  always_comb begin
    for (int b = 0; b < NB; b++) begin
      o_f3_lru_way[b] = lru_rd[b];
    end
  end

endmodule
