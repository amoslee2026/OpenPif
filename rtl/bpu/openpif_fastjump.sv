// openpif_fastjump.sv — 快速跳转对目标缓存（4 项全相联，F1 组合查表）
//
// 职责
//   uBTB 之外的第二条零气泡路径：缓存最近解析的 2 组「跳转对」目标（组内两条跳转、
//   或跨组的后一条跳转），F1 按 16 B 块地址全相联比较，命中即给出该块改道目标与
//   块内槽号。因为按**块地址**（含跨组）索引并保留两条，组内对、跨组对与回边
//   循环（目标 < pc）都用同一份硬件覆盖。
//
// 时钟 / 复位
//   单时钟 `clk_i`，异步置位 `rst_n`（同步释放由顶层负责）。表体是 rtl/mem 生成的
//   无复位阵列，清空只能靠写 vld=0：复位后 2 拍扫掠（每拍 2 项）清全部 4 项，
//   `i_inval`（fence.i / satp 写）复用同一扫掠，故无效化后第 3 拍起才保证全 miss。
//
// 参数
//   4 项 × 77 bit = 308 bit（valid1 + blk_pc35 + off3 + target38），阵列由
//   rtl/mem 的 openpif_sram_bpu_aux_fastjump 提供（guideline §6）。
//
// 关键不变量
//   I-1 全相联按块地址精确匹配（`pc[VA-1:4]`），不做部分标签，避免误改道。
//   I-2 分配优先空项，满则按 2 位轮转指针替换（无 LRU）。
//   I-3 `o_pair_*` 按块序 A→D 给出最早的两条命中，供 F1 一次改道两条跳转。
//   I-4 `i_en=0` 时 `o_hit` 全 0（与 uBTB 的 L0BTB 使能同源）。
//
// @spec-ref spec/design/microarch/bpu.md §4（F1 零气泡快预测）、§8（组内四块仲裁）
// @spec-ref spec/design/microarch/bpu.md §5.1（uBTB 快路径的补充，非替代）
// @spec-invariant flop 阵列（308 bit）而非 SRAM：读必须与 F1 pc 同拍组合成立，
//   容量远低于 guideline §6 的 1 Kbit 阈值，故以 RDLAT=0 的生成式 flop 阵列实现。
// @agent-caution 本结构与 uBTB 命中可能不一致：顶层必须以 uBTB（F1 主路径）优先，
//   本缓存只在其未命中时补位，避免两条零气泡路径互相打架。

module openpif_fastjump
  import openpif_params_pkg::*;
  import openpif_bpu_pkg::*;
(
    input  logic                                    clk_i,
    input  logic                                    rst_n,

    // ---- 使能 -------------------------------------------------------------
    input  logic                                    i_en,

    // ---- F1 四块查询 ------------------------------------------------------
    input  logic [BPU_FETCH_BLOCKS-1:0]             i_f1_valid,
    input  logic [BPU_FETCH_BLOCKS-1:0][VA_W-5:0]   i_f1_blk_pc,    // pc[VA-1:4]
    output logic [BPU_FETCH_BLOCKS-1:0]             o_hit,
    output logic [BPU_FETCH_BLOCKS-1:0][2:0]        o_off,
    output logic [BPU_FETCH_BLOCKS-1:0][VA_W-2:0]   o_target,
    // 组内最早两条命中（跳转对）
    output logic [1:0]                              o_pair_vld,
    output logic [1:0][VA_W-2:0]                    o_pair_target,

    // ---- 训练（E1+1，每拍最多 2 条跳转）---------------------------------
    input  logic [1:0]                              i_wr_valid,
    input  logic [1:0][VA_W-1:0]                    i_wr_pc,
    input  logic [1:0][2:0]                         i_wr_off,
    input  logic [1:0][VA_W-2:0]                    i_wr_target,

    // ---- 无效化（fence.i / satp 写，单拍脉冲）-----------------------------
    input  logic                                    i_inval
);

  localparam int NB  = BPU_FETCH_BLOCKS;
  localparam int NE  = 4;
  localparam int TW  = VA_W - 4;      // blk_pc 宽度
  localparam int DW  = VA_W - 1;      // target 宽度

  // 阵列表体来自 rtl/mem：openpif_sram_bpu_aux_fastjump（4×77 flop_array，
  // RDLAT=0，1 逻辑读返回全部 4 项，2 写口，无复位）。项 = {vld, blk_pc[VA-1:4],
  // off[2:0], target[VA-2:0]}，字段序与本模块 TW/DW 一致。
  logic [NE-1:0][76:0] fj_rd;
  logic [1:0]          fj_wr_en;
  logic [1:0][1:0]     fj_wr_addr;
  logic [1:0][76:0]    fj_wr_data;

  logic [NE-1:0]        vld;
  logic [NE-1:0][TW-1:0] tag;
  logic [NE-1:0][2:0]   off;
  logic [NE-1:0][DW-1:0] tgt;

  // 无复位阵列：复位后先跑 2 拍清空（每拍 2 项），i_inval 复用同一扫掠。
  logic                 clr_busy_q;
  logic                 clr_idx_q;

  // ---------------------------------------------------------------------------
  // 写口分配：优先空项，满则 2 位轮转替换
  // ---------------------------------------------------------------------------
  logic [NE-1:0]        occ;
  logic [1:0]           rr_nxt;
  logic [1:0]           rr_q;
  logic [1:0]           wr_idx [0:1];
  logic [1:0]           wr_ok;
  logic                 found;

  always_comb begin
    occ    = vld;
    rr_nxt = rr_q;
    wr_ok  = '0;
    found  = 1'b0;
    for (int s = 0; s < 2; s++) begin
      wr_idx[s] = 2'd0;
    end

    for (int s = 0; s < 2; s++) begin
      if (i_wr_valid[s]) begin
        wr_ok[s] = 1'b1;
        found = 1'b0;
        for (int e = 0; e < NE; e++) begin
          if (!occ[e] && !found) begin
            wr_idx[s] = 2'(e);
            found = 1'b1;
          end
        end
        if (!found) begin
          wr_idx[s] = rr_nxt;
        end
        rr_nxt = rr_nxt + 2'd1;
        occ[wr_idx[s]] = 1'b1;
      end
    end
  end

  // 写口：清空扫掠优先于训练写（两者互斥）
  always_comb begin
    fj_wr_en   = 2'b00;
    fj_wr_addr = '0;
    fj_wr_data = '0;
    if (clr_busy_q) begin
      fj_wr_en[0]   = 1'b1;
      fj_wr_addr[0] = {1'b0, clr_idx_q};
      fj_wr_en[1]   = 1'b1;
      fj_wr_addr[1] = {1'b0, clr_idx_q} + 2'd1;
      fj_wr_data    = '0;                     // vld=0 即失效
    end else begin
      for (int s = 0; s < 2; s++) begin
        if (wr_ok[s]) begin
          fj_wr_en[s]   = 1'b1;
          fj_wr_addr[s] = wr_idx[s];
          fj_wr_data[s] = {1'b1,
                           i_wr_pc[s][VA_W-1:4],
                           i_wr_off[s],
                           i_wr_target[s]};
        end
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      rr_q       <= '0;
      clr_busy_q <= 1'b1;
      clr_idx_q  <= 1'b0;
    end else if (i_inval) begin
      rr_q       <= '0;
      clr_busy_q <= 1'b1;
      clr_idx_q  <= 1'b0;
    end else if (clr_busy_q) begin
      if (clr_idx_q == 1'b1) begin
        clr_busy_q <= 1'b0;
      end else begin
        clr_idx_q <= clr_idx_q + 1'b1;
      end
    end else begin
      rr_q <= rr_nxt;
    end
  end

  openpif_sram_bpu_aux_fastjump u_fj_store (
      .clk_i      (clk_i),
      .rd_en_i    (1'b1),
      .rd_data_o  (fj_rd),
      .bit_flip_i ('0),
      .wr_en_i    (fj_wr_en),
      .wr_addr_i  (fj_wr_addr),
      .wr_data_i  (fj_wr_data)
  );

  always_comb begin
    for (int e = 0; e < NE; e++) begin
      vld[e] = fj_rd[e][76];
      tag[e] = fj_rd[e][75:41];
      off[e] = fj_rd[e][40:38];
      tgt[e] = fj_rd[e][37:0];
    end
  end

  // ---------------------------------------------------------------------------
  // F1 全相联比较 + 跳转对输出
  // ---------------------------------------------------------------------------
  logic [NB-1:0][NE-1:0] match;

  always_comb begin
    match  = '0;
    o_hit  = '0;
    o_off  = '0;
    o_target = '0;
    for (int b = 0; b < NB; b++) begin
      for (int e = 0; e < NE; e++) begin
        match[b][e] = vld[e] && (tag[e] == i_f1_blk_pc[b]);
      end
      // 多项同 tag 不会出现（写口保证块地址唯一），仍按项序取最低项
      for (int e = NE-1; e >= 0; e--) begin
        if (match[b][e]) begin
          o_hit[b]    = i_en && i_f1_valid[b];
          o_off[b]    = off[e];
          o_target[b] = tgt[e];
        end
      end
    end
  end

  // 组内最早两条命中（块序 A→D）
  always_comb begin
    o_pair_vld    = '0;
    o_pair_target = '0;
    for (int b = 0; b < NB; b++) begin
      if (o_hit[b]) begin
        if (o_pair_vld[0] == 1'b0) begin
          o_pair_vld[0]    = 1'b1;
          o_pair_target[0] = o_target[b];
        end else if (o_pair_vld[1] == 1'b0) begin
          o_pair_vld[1]    = 1'b1;
          o_pair_target[1] = o_target[b];
        end
      end
    end
  end

endmodule
