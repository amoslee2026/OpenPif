// openpif_hist.sv — 分支历史（GHR 256 / ih 56 / 折叠 / 4 检查点）
//
// 职责
//   维护全局方向历史 GHR[255:0] 与间接历史 ih[55:0]，每拍按解析序移入最多 4 条
//   已解析分支（E1，正常最多 2 条），并向 TAGE/ITTAGE 提供组合折叠值。
//   4 个检查点（`br_id` 索引，与 RAT checkpoint 一一对应）保存 GHR/ih 快照；
//   重定向时恢复，恢复后折叠寄存器由 GHR 组合重算（bpu.md §5.3 的 S_HIST）。
//
// 时钟 / 复位
//   单时钟 `clk_i`，异步置位 `rst_n`（同步释放由顶层负责）：GHR/ih=0、检查点无效。
//   `i_clear`（satp 写 / sfence.vma rs1=x0）清 GHR 与 ih（bpu.md §10）。
//
// 关键不变量
//   I-1 移位顺序 A→B→C→D（A 先入历史的最低位段）；同拍 4 条按解析序生效。
//   I-2 TAGE 四张表只用 GHR[63:0]，`GHR[255:64]` 不参与折叠（bpu.md §5.3），
//       故重定向后无需长历史清零。
//   I-3 折叠值由 GHR/ih 组合重算（非增量寄存器），与"与 GHR 同拍更新"等价且无
//       跨检查点的增量状态需要回滚。
//   I-4 恢复优先级高于同拍历史更新（flush 优先，guideline §2）。
//
// @spec-ref spec/design/microarch/bpu.md §2.1、§5.3、§5.4、§6（历史表）、§10（satp 写）
// @spec-ref spec/design/microarch/interface.md §1（flush 优先级）
// @spec-invariant ih 只用解析的间接分支的 `hash(target)[5:0]` 移位（bpu.md §5.4）；
//   GHR 只用 cond 分支（call/ret/jal 不移入），与 §6 表格一致。
// @agent-caution 折叠是 4 组 256 位异或树：直接挂在 F1 组合路径上，任何加宽
//   （例如 T4 扩到历史 128）都要重跑 timing budget 的 input_arrival。

module openpif_hist
  import openpif_params_pkg::*;
  import openpif_bpu_pkg::*;
#(
    // v2 candidate-B 保真度（缺省 0 = 已交付行为；bpu_top 传 BPU_V2_* 常量）
    parameter bit HIST_FIX = 1'b0,   // PredHistFix：恢复后补插本拍已解析结果
    parameter bit GHR_SPEC = 1'b0    // PredGhrSpec：F3 定案拍即插入预测方向
) (
    input  logic                                    clk_i,
    input  logic                                    rst_n,

    // ---- E1 历史更新（每拍最多 4 条，A 先）--------------------------------
    input  logic [BPU_FETCH_BLOCKS-1:0]             i_upd_valid,
    input  logic [BPU_FETCH_BLOCKS-1:0]             i_upd_cond,      // 参与 GHR 的条件分支
    input  logic [BPU_FETCH_BLOCKS-1:0]             i_upd_taken,
    input  logic [BPU_FETCH_BLOCKS-1:0]             i_upd_indirect,  // 参与 ih 的间接分支
    input  logic [BPU_FETCH_BLOCKS-1:0][VA_W-2:0]   i_upd_target,
    // 程序序与 checkpoint 标签：重定向恢复后只补插"正确路径"那几条
    input  logic [BPU_FETCH_BLOCKS-1:0][3:0]        i_upd_seq,
    input  logic [BPU_FETCH_BLOCKS-1:0][BPU_BR_ID_W-1:0] i_upd_br_id,
    // "该分支所在组没有 F3 预测快照"：GHR_SPEC 模式下预测侧没插过它，解析时补插，
    // 否则重定向后首个未被预测的组里的条件分支永远进不了历史（上下文丢一位）。
    input  logic [BPU_FETCH_BLOCKS-1:0]             i_upd_fb,

    // ---- F3 预测侧插入（PredGhrSpec）--------------------------------------
    // 与 o_f3_dir 同拍：i_f3_ins[b] = 本块预测了一条 cond 分支且该块在预测路径上
    // （A→D 顺序，含第一个 taken 块；其后的块不再取指，不插历史）。
    input  logic                                    i_f3_vld,
    input  logic [BPU_FETCH_BLOCKS-1:0]             i_f3_ins,
    input  logic [BPU_FETCH_BLOCKS-1:0]             i_f3_bit,

    // ---- 折叠输出（F1 组合）----------------------------------------------
    output logic [BPU_TAGE_TABLES-1:0][9:0]         o_fold_tage,
    output logic [BPU_ITTAGE_TABLES-1:0][7:0]       o_fold_ittage,
    output logic [BPU_GHR_BITS-1:0]                 o_ghr,
    output logic [BPU_IH_BITS-1:0]                  o_ih,

    // ---- 检查点（D2，每拍最多 2 个 br_id）---------------------------------
    input  logic [1:0]                              i_chk_valid,
    input  logic [1:0][BPU_BR_ID_W-1:0]             i_chk_br_id,

    // ---- 重定向恢复（E1）--------------------------------------------------
    input  logic                                    i_restore_valid,
    input  logic [BPU_BR_ID_W-1:0]                  i_restore_br_id,
    input  logic [3:0]                              i_restore_seq,

    // ---- 全局清零（satp 写 / sfence.vma rs1=x0）--------------------------
    input  logic                                    i_clear
);

  localparam int NB  = BPU_FETCH_BLOCKS;
  localparam int GW  = BPU_GHR_BITS;
  localparam int IW  = BPU_IH_BITS;
  localparam int NF  = BPU_CHKPT;

  // TAGE/ITTAGE 四条历史长度：TAGE 侧的唯一来源在 openpif_bpu_pkg（BPU_TAGE_HIST），
  // 单元 TB 与这里引用同一常量，避免"改了一处、TB 还按旧值判"（历史全 0 时
  // `fold10(ghr,0)=0`，T1 退化成"带标签的 3 位双模"，理由与实测见该常量注释）。
  localparam int IT_HIST   [0:BPU_ITTAGE_TABLES-1] = '{4, 10, 24, 56};

  logic [GW-1:0]         ghr_q;
  logic [IW-1:0]         ih_q;
  logic [NF-1:0]         chk_vld_q;
  // 检查点阵列表体来自 rtl/mem：openpif_sram_bpu_aux_hist_chk（4×312 flop_array，
  // {GHR[255:0], ih[55:0]}，RDLAT=0，1R/2W，无复位）；有效位 chk_vld_q 留在 flop。
  logic                 chk_rd_en;
  logic [BPU_BR_ID_W-1:0] chk_rd_addr;
  logic [311:0]         chk_rd_data;
  logic [1:0]           chk_wr_en;
  logic [1:0][BPU_BR_ID_W-1:0] chk_wr_addr;
  logic [1:0][311:0]    chk_wr_data;

  // ---------------------------------------------------------------------------
  // 组合：按解析序把 4 条分支移入历史
  //   GHR：cond 分支左移 1 位并把 taken 写入 bit0（最老在最高位）
  //   ih ：间接分支左移 6 位并写入 hash(target)[5:0]
  // ---------------------------------------------------------------------------
  function automatic logic [5:0] hash6(input logic [VA_W-2:0] t);
    return t[5:0] ^ t[11:6] ^ t[17:12] ^ t[23:18] ^ t[29:24] ^ t[35:30] ^ {4'd0, t[37:36]};
  endfunction

  logic [GW-1:0] ghr_nxt;
  logic [IW-1:0] ih_nxt;

  always_comb begin
    ghr_nxt = ghr_q;
    ih_nxt  = ih_q;
    for (int b = 0; b < NB; b++) begin
      if (i_upd_valid[b] && i_upd_cond[b]) begin
        ghr_nxt = {ghr_nxt[GW-2:0], i_upd_taken[b]};
      end
      if (i_upd_valid[b] && i_upd_indirect[b]) begin
        ih_nxt = {ih_nxt[IW-7:0], hash6(i_upd_target[b])};
      end
    end
  end

  // ---- F3 预测侧插入（PredGhrSpec）-----------------------------------------
  // 定案拍就把预测方向插进 GHR：旧 RTL 只在 E1 解析后插入，历史比取指流落后整个
  // FTQ→rename→issue 深度，之后每个分支的 TAGE 索引都用了过期上下文。
  // 修复在重定向（恢复 > 插入，见 always_ff 的优先级）；无快照时只能近似。
  logic [GW-1:0] ghr_spec_nxt;
  always_comb begin
    ghr_spec_nxt = ghr_q;
    if (GHR_SPEC) begin
      // 先插"无快照"的已解析分支（程序序更老），再插 F3 预测（更新）
      for (int b = 0; b < NB; b++) begin
        if (i_upd_valid[b] && i_upd_cond[b] && i_upd_fb[b]) begin
          ghr_spec_nxt = {ghr_spec_nxt[GW-2:0], i_upd_taken[b]};
        end
      end
      for (int b = 0; b < NB; b++) begin
        if (i_f3_vld && i_f3_ins[b]) begin
          ghr_spec_nxt = {ghr_spec_nxt[GW-2:0], i_f3_bit[b]};
        end
      end
    end
  end

  // ---- 重定向恢复 + 补插（PredHistFix）-------------------------------------
  // 旧 RTL 在恢复拍整拍丢弃已解析更新（`else if (i_restore_valid)` 直接覆盖），
  // 于是重定向分支自己永远不进历史，后续上下文整体错一位。
  // 现在：先恢复快照（无快照则保持当前值），再把本拍解析结果里**属于正确路径**的
  // 那几条按程序序补插。判定与 SUQ 的 I-3 同口径：delta = seq - restore_seq，
  // 1..7 为更年轻（错误路径，丢弃）；0（重定向分支自身）与 8..15（更老）保留。
  // 另加 br_id 相等判据：core_top 目前 `i_restore_seq` 恒 0（WAIT exec），只有
  // br_id 能唯一标出重定向分支；两个来源在正确实现下一致。
  logic [1:0] keep_lane;
  always_comb begin
    for (int s = 0; s < 2; s++) begin
      logic [3:0] d;
      d = i_upd_seq[s] - i_restore_seq;
      keep_lane[s] = i_upd_valid[s] &&
                     ((i_upd_br_id[s] == i_restore_br_id) ||
                      !((d != 4'd0) && (d <= 4'd7)));
    end
  end

  logic [GW-1:0] ghr_rst_nxt;
  logic [IW-1:0] ih_rst_nxt;
  always_comb begin
    ghr_rst_nxt = chk_vld_q[i_restore_br_id] ? chk_rd_data[311:56] : ghr_q;
    ih_rst_nxt  = chk_vld_q[i_restore_br_id] ? chk_rd_data[55:0]   : ih_q;
    if (HIST_FIX) begin
      for (int b = 0; b < NB; b++) begin
        if (keep_lane[b] && i_upd_cond[b]) begin
          ghr_rst_nxt = {ghr_rst_nxt[GW-2:0], i_upd_taken[b]};
        end
        if (keep_lane[b] && i_upd_indirect[b]) begin
          ih_rst_nxt = {ih_rst_nxt[IW-7:0], hash6(i_upd_target[b])};
        end
      end
    end
  end

  // ---------------------------------------------------------------------------
  // 时序：恢复 > 清零 > 正常更新；检查点快照与更新同拍
  // ---------------------------------------------------------------------------
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      ghr_q     <= '0;
      ih_q      <= '0;
      chk_vld_q <= '0;
    end else if (i_restore_valid) begin
      // 快照无效时保持当前历史（旧 RTL 也是保持），PredHistFix 再补插本拍已解析项
      ghr_q <= ghr_rst_nxt;
      ih_q  <= ih_rst_nxt;
    end else if (i_clear) begin
      ghr_q     <= '0;
      ih_q      <= '0;
      chk_vld_q <= '0;
    end else begin
      ghr_q <= GHR_SPEC ? ghr_spec_nxt : ghr_nxt;
      ih_q  <= ih_nxt;
      for (int f = 0; f < 2; f++) begin
        if (i_chk_valid[f]) begin
          chk_vld_q[i_chk_br_id[f]] <= 1'b1;
        end
      end
    end
  end

  // 检查点阵列读写：恢复读 1 项（组合），快照写最多 2 项（同拍两个 br_id）
  always_comb begin
    chk_rd_en   = i_restore_valid;
    chk_rd_addr = i_restore_br_id;
    chk_wr_en   = {i_chk_valid[1], i_chk_valid[0]};
    chk_wr_addr = {i_chk_br_id[1], i_chk_br_id[0]};
    chk_wr_data = {{ghr_q, ih_q}, {ghr_q, ih_q}};
  end

  openpif_sram_bpu_aux_hist_chk u_chk_store (
      .clk_i      (clk_i),
      .rd_en_i    (chk_rd_en),
      .rd_addr_i  (chk_rd_addr),
      .rd_data_o  (chk_rd_data),
      .bit_flip_i ('0),
      .wr_en_i    (chk_wr_en),
      .wr_addr_i  (chk_wr_addr),
      .wr_data_i  (chk_wr_data)
  );

  // ---------------------------------------------------------------------------
  // 折叠输出（组合重算）
  // ---------------------------------------------------------------------------
  always_comb begin
    o_ghr = ghr_q;
    o_ih  = ih_q;
    for (int t = 0; t < BPU_TAGE_TABLES; t++) begin
      o_fold_tage[t] = bpu_fold10(ghr_q, BPU_TAGE_HIST[t]);
    end
    for (int t = 0; t < BPU_ITTAGE_TABLES; t++) begin
      o_fold_ittage[t] = bpu_fold8_ih(ih_q, IT_HIST[t]);
    end
  end

endmodule
