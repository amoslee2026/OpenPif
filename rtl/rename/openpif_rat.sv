// openpif_rat.sv — 投机 RAT + 架构 RAT（am_rat）+ 4 个 checkpoint 快照
//
// 状态（rename_dispatch.md §3，按 rtl/mem 交付的阵列口径落地）
//   spec_rat_int / spec_rat_fp : 32 × 9 b（`openpif_sram_rat_int/_fp`），12 读 + 32 写 + 32 tap
//   am_rat_int / am_rat_fp     : 32 × 9 b，只由退休写（A4），全截断重建的唯一来源
//   ckpt[4]                    : 611 b/个（`openpif_sram_rat_ckpt`）= int RAT 288 + fp RAT 288
//                                + int head/tail 18 + fp head/tail 16 + valid；1R/1W
//
// 端口口径
//   源读：6 lane × 2 src × {int,fp} = 各 12 个组合读口（x0/f0 映射恒为 preg 0）。
//   目的写：6 lane × 1 dst × {int,fp}（fp 域含 LOAD-FP；fflags/vec 不重命名）。
//   checkpoint：分配 = 1 拍快照（32 项 tap + 本组不晚于分支 lane 的写旁路）；
//   恢复 = 1 拍写满 32 项（32 个写口全用，此时 dispatch 已 stall）。
//
// 无复位口的初始化
//   `rtl/mem` 阵列没有复位口。复位释放后 init FSM 用两拍把恒等映射灌进 spec RAT 与
//   am_rat（x_i → p_i），期间 `init_busy_o=1`，rename_top 让 dispatch 保持 stall（S6）。
//
// 全截断重建（§7.2）
//   `rebuild_en_i` 一拍把 spec RAT 从 am_rat 写回；1 拍 busy 让 dispatch 维持 stall。
//   freelist 的重建在 openpif_freelist 内完成，映射来源是 am_*_map_o。
//
// @spec-ref spec/design/microarch/rename_dispatch.md §3/§7.1/§7.2/§8
// @spec-ref spec/design/microarch/interface.md §5（恢复顺序第 2 步）
// @agent-caution 快照必须包含「本组不晚于分支 lane」的 RAT 写：同一 decode 组的年轻 lane
//   会被 br_mask 截断，若快照取整组写前的值会漏掉分支自身及更老 lane 的映射。

module openpif_rat
  import openpif_params_pkg::*;
  import openpif_rename_pkg::*;
(
    input  logic                        clk_i,
    input  logic                        rst_n,
    // ---- 源读（int: 6 lane × 2 src；fp: 6 lane × 3 src —— 第 3 源 = FMA rs3）
    input  logic [CORE_WIDTH-1:0][1:0][4:0]        src_int_arch_i,
    output logic [CORE_WIDTH-1:0][1:0][8:0]        src_int_preg_o,
    input  logic [CORE_WIDTH-1:0][2:0][4:0]        src_fp_arch_i,
    output logic [CORE_WIDTH-1:0][2:0][8:0]        src_fp_preg_o,
    // ---- 目的写（6 lane × 域）---------------------------------------------
    input  logic [CORE_WIDTH-1:0]                  dst_int_en_i,
    input  logic [CORE_WIDTH-1:0][4:0]             dst_int_arch_i,
    input  logic [CORE_WIDTH-1:0][8:0]             dst_int_preg_i,
    // I-110：第二整数目的（`th.ldd` 的 rd2）。走 spec RAT 的第 7..12 号写口
    // （阵列 32 写口，0..5 是 lane 主目的）；同组更年轻的写者优先，由本模块的
    // 写口抑制逻辑保证（见 `dst2_we`）。
    input  logic [CORE_WIDTH-1:0]                  dst_int2_en_i,
    input  logic [CORE_WIDTH-1:0][4:0]             dst_int2_arch_i,
    input  logic [CORE_WIDTH-1:0][8:0]             dst_int2_preg_i,
    input  logic [CORE_WIDTH-1:0]                  dst_fp_en_i,
    input  logic [CORE_WIDTH-1:0][4:0]             dst_fp_arch_i,
    input  logic [CORE_WIDTH-1:0][8:0]             dst_fp_preg_i,
    output logic [31:0][8:0]            rat_int_all_o,
    output logic [31:0][8:0]            rat_fp_all_o,
    // ---- checkpoint --------------------------------------------------------
    input  logic                        ck_alloc_en_i,
    input  logic [BR_ID_W-1:0]          ck_alloc_id_i,
    input  logic [CORE_WIDTH-1:0]                  ck_alloc_lane_mask_i,
    // 同拍 lane ≤ 分支 lane 的 freelist 分配弹出数（快照 head 必须已含这些弹出）
    input  logic [NUM_W-1:0]            ck_alloc_int_num_i,
    input  logic [NUM_W-1:0]            ck_alloc_fp_num_i,
    input  logic                        ck_rel_en_i,
    input  logic [BR_ID_W-1:0]          ck_rel_id_i,
    input  logic                        ck_restore_en_i,
    input  logic [BR_ID_W-1:0]          ck_restore_id_i,
    input  logic                        ck_clear_all_i,
    output logic [RAT_CHECKPOINTS-1:0]  ck_valid_o,
    output logic                        ck_free_o,
    // ---- freelist 游标快照 / 恢复 ------------------------------------------
    input  logic [9:0]                  fl_int_head_i,
    input  logic [8:0]                  fl_fp_head_i,
    output logic [9:0]                  fl_int_head_o,
    output logic [8:0]                  fl_fp_head_o,
    output logic                        fl_restore_o,
    // ---- 架构 RAT（退休写）-------------------------------------------------
    // I-110：int 侧 12 个写口 —— 0..5 = 各 lane 主目的，6..11 = 第二目的（`th.ldd`
    // 的 rd2）。退休侧保证同一架构寄存器只有一个有效写口（最年轻的 lane 赢）。
    input  logic [2*CORE_WIDTH-1:0]     am_int_en_i,
    input  logic [2*CORE_WIDTH-1:0][4:0] am_int_arch_i,
    input  logic [2*CORE_WIDTH-1:0][8:0] am_int_preg_i,
    input  logic [CORE_WIDTH-1:0]                  am_fp_en_i,
    input  logic [CORE_WIDTH-1:0][4:0]             am_fp_arch_i,
    input  logic [CORE_WIDTH-1:0][8:0]             am_fp_preg_i,
    output logic [31:0][8:0]            am_int_map_o,
    output logic [31:0][8:0]            am_fp_map_o,
    // ---- 全截断重建 --------------------------------------------------------
    input  logic                        rebuild_en_i,
    output logic                        rebuild_busy_o,
    // ---- 初始化 ------------------------------------------------------------
    output logic                        init_busy_o
);


  // ---- 投机 RAT -----------------------------------------------------------
  // 外部读口 = lane × 源数（int 2、fp 3）；地址向量由 lane 循环生成，
  // 不再手写 [0]..[5] 的拼接（那是 6 宽的硬编码）。
  logic [2*CORE_WIDTH-1:0][8:0] rd_int_data;
  logic [3*CORE_WIDTH-1:0][8:0] rd_fp_data;
  logic [2*CORE_WIDTH-1:0][4:0] int_rd_addr;
  logic [3*CORE_WIDTH-1:0][4:0] fp_rd_addr;
  logic [31:0][8:0] rint_all, rfp_all;
  logic [31:0]      rint_we, rfp_we;
  logic [31:0][4:0] rint_wa, rfp_wa;
  logic [31:0][8:0] rint_wd, rfp_wd;

  // 地址向量按 lane 生成：lane l 的 int 源 0/1 → 读口 2l/2l+1；fp 源 0/1/2 → 3l..3l+2
  always_comb begin
    for (int l = 0; l < CORE_WIDTH; l++) begin
      int_rd_addr[2*l]   = src_int_arch_i[l][0];
      int_rd_addr[2*l+1] = src_int_arch_i[l][1];
      fp_rd_addr[3*l]    = src_fp_arch_i[l][0];
      fp_rd_addr[3*l+1]  = src_fp_arch_i[l][1];
      fp_rd_addr[3*l+2]  = src_fp_arch_i[l][2];
    end
  end

  openpif_rename_arr_rat #(.IS_FP(1'b0), .RD_N(2*CORE_WIDTH)) u_rat_int (
      .clk_i (clk_i),
      .rd_addr_i (int_rd_addr),
      .rd_data_o (rd_int_data), .all_o (rint_all),
      .wr_en_i (rint_we), .wr_addr_i (rint_wa), .wr_data_i (rint_wd)
  );

  // 3*CORE_WIDTH 个外部读口 = lane × 3 源（[2] = FMA 的 rs3；非 FMA 用 0，读值丢弃）
  openpif_rename_arr_rat #(.IS_FP(1'b1), .RD_N(3*CORE_WIDTH)) u_rat_fp (
      .clk_i (clk_i),
      .rd_addr_i (fp_rd_addr),
      .rd_data_o (rd_fp_data), .all_o (rfp_all),
      .wr_en_i (rfp_we), .wr_addr_i (rfp_wa), .wr_data_i (rfp_wd)
  );

  always_comb begin
    rat_int_all_o = rint_all;
    rat_fp_all_o  = rfp_all;
    for (int l = 0; l < CORE_WIDTH; l++) begin
      src_int_preg_o[l][0] = rd_int_data[2*l];
      src_int_preg_o[l][1] = rd_int_data[2*l+1];
      src_fp_preg_o[l][0]  = rd_fp_data[3*l];
      src_fp_preg_o[l][1]  = rd_fp_data[3*l+1];
      src_fp_preg_o[l][2]  = rd_fp_data[3*l+2];
    end
  end

  // ---- 架构 RAT -----------------------------------------------------------
  logic [31:0]      am_int_we, am_fp_we;
  logic [31:0][4:0] am_int_wa, am_fp_wa;
  logic [31:0][8:0] am_int_wd, am_fp_wd;

  openpif_rename_arr_am_rat #(.IS_FP(1'b0), .RD_N(2*CORE_WIDTH)) u_am_int (
      .clk_i (clk_i),
      .wr_en_i (am_int_we), .wr_addr_i (am_int_wa), .wr_data_i (am_int_wd),
      .all_o (am_int_map_o)
  );

  openpif_rename_arr_am_rat #(.IS_FP(1'b1), .RD_N(3*CORE_WIDTH)) u_am_fp (
      .clk_i (clk_i),
      .wr_en_i (am_fp_we), .wr_addr_i (am_fp_wa), .wr_data_i (am_fp_wd),
      .all_o (am_fp_map_o)
  );

  // ---- checkpoint 存储 ----------------------------------------------------
  logic [610:0] ck_rd, ck_wd;

  openpif_rename_arr_ckpt u_ckpt (
      .clk_i (clk_i),
      .wr_id_i (ck_alloc_id_i), .wr_en_i (ck_alloc_en_i), .wr_data_i (ck_wd),
      .rd_id_i (ck_restore_id_i), .rd_data_o (ck_rd)
  );

  // checkpoint 年龄序列：每次分配 +1，恢复时用环绕安全差值判龄。
  //
  // 宽度决定"判龄"的无歧义窗口：差值判龄（同 `tag_younger` 的符号位约定）只在
  // 分配距离 < 2^(W-1) 时正确。距离的硬上界：活 ck 的分支尚未 resolve ⇒ 它在 ROB
  // 里的项未完成 ⇒ 提交指针不能越过它 ⇒ 此后最多再分配 ROB_DEPTH-1 个 tag，而每次
  // ck 分配至少消耗 1 个 tag，故任意两个活 ck 的分配距离 < ROB_DEPTH = 256。
  // 4 bit 只有 8 的距离窗口（一条高速取指流一拍就能分配多个 ck），因此把宽度放到
  // 16 bit：窗口 32768，比结构上界大两个数量级，判龄在架构上不可能歧义。
  localparam int CK_SEQ_W = 16;

  logic [RAT_CHECKPOINTS-1:0]    ck_valid_q;
  logic [RAT_CHECKPOINTS-1:0][CK_SEQ_W-1:0] ck_seq_q;
  logic [CK_SEQ_W-1:0]           ck_alloc_cnt_q;
  logic [RAT_CHECKPOINTS-1:0][9:0] ck_int_head_q;
  logic [RAT_CHECKPOINTS-1:0][8:0] ck_fp_head_q;

  // 候选 ck 是否不比恢复点更老（相等也随恢复作废：恢复点自身即被清）。
  // 差必须先截到 CK_SEQ_W 位再判符号位：零扩展后相减会在序列环绕时把"年轻"
  // 算成正的/把"老"算成负的，正是 4-bit 版本误清老 ck 的根因。
  function automatic logic ck_not_older(input logic [CK_SEQ_W-1:0] a,
                                        input logic [CK_SEQ_W-1:0] b);
    logic [CK_SEQ_W-1:0] diff;
    diff = a - b;
    return (diff == '0) || !diff[CK_SEQ_W-1];
  endfunction

  // 快照内容 = 当前 spec RAT（上一组末值）+ 本组不晚于分支 lane 的写
  //
  // I-110：第二目的（`dst_int2`）也进快照。阵列 32 写口里主目的用 0..5、第二目的
  // 用 6..11；**同一架构寄存器的多个写者必须"最年轻的赢"**，否则阵列端口顺序会
  // 让老 lane 的第二目的盖掉年轻 lane 的主目的。这里用与下面 `dst2_we` 完全同口径
  // 的抑制规则（先按 lane 序写主目的，再按 lane 序写未被更年轻写者覆盖的第二目的），
  // 保证快照值与实时 RAT 的落点逐位一致。
  logic [31:0][8:0] snap_int, snap_fp;
  logic [CORE_WIDTH-1:0]       dst2_snap_we;
  always_comb begin
    snap_int = rint_all;
    snap_fp  = rfp_all;
    for (int l = 0; l < CORE_WIDTH; l++) begin
      if (ck_alloc_lane_mask_i[l] && dst_int_en_i[l]) snap_int[dst_int_arch_i[l]] = dst_int_preg_i[l];
      if (ck_alloc_lane_mask_i[l] && dst_fp_en_i[l])  snap_fp[dst_fp_arch_i[l]]   = dst_fp_preg_i[l];
    end
    for (int l = 0; l < CORE_WIDTH; l++) begin
      automatic logic sup = 1'b0;
      for (int j = l + 1; j < CORE_WIDTH; j++) begin
        if (ck_alloc_lane_mask_i[j] &&
            ((dst_int_en_i[j]  && (dst_int_arch_i[j]  == dst_int2_arch_i[l])) ||
             (dst_int2_en_i[j] && (dst_int2_arch_i[j] == dst_int2_arch_i[l]))))
          sup = 1'b1;
      end
      dst2_snap_we[l] = ck_alloc_lane_mask_i[l] && dst_int2_en_i[l] && !sup;
      if (dst2_snap_we[l]) snap_int[dst_int2_arch_i[l]] = dst_int2_preg_i[l];
    end
  end

  // checkpoint 的 freelist 头快照必须保存**扩展游标**（2*DEPTH 空间），而不是环形索引：
  // openpif_freelist 恢复时用 count = (tail_now − head_snap) mod 2*DEPTH 重算空闲数，
  // 环形索引会让 count 差一个 DEPTH（冲突侧倒/双分配）。
  // 同一拍 freelist 会为 lane ≤ 分支 lane 的目弹出 ck_alloc_*_num_i 个表头，快照点
  // 必须是**这些弹出之后**的 head（否则回滚会把仍有效的 uop 的 preg 还给空闲表）。
  logic [9:0] int_head_snap;
  logic [8:0] fp_head_snap;
  // 尾段改造（零拍）：`fl_*_head_i + ck_alloc_*_num_i` 的 10/9 位加 + 回绕减（~7 级）
  // 换成「预计算 2^NUM_W 个候选 + mux」（加法与寄存器并行，锥上只剩 mux ~3 级）。
  // num 只有 NUM_W=3 bit（0..7），候选表精确覆盖；回绕规则与旧写法逐位一致
  // （head ≤ 2*DEPTH−1、k ≤ 7 < 2*DEPTH ⇒ 至多回绕一次）。
  localparam int CK_NUM_MAX = 1 << NUM_W;
  logic [CK_NUM_MAX-1:0][9:0] int_snap_tab;
  logic [CK_NUM_MAX-1:0][8:0] fp_snap_tab;
  always_comb begin
    for (int k = 0; k < CK_NUM_MAX; k++) begin
      automatic logic [10:0] si = 11'(fl_int_head_i) + 11'(k);
      automatic logic [9:0]  sf = 10'(fl_fp_head_i) + 10'(k);
      int_snap_tab[k] = (si >= 11'(2 * FL_INT_DEPTH)) ? 10'(si - 11'(2 * FL_INT_DEPTH))
                                                      : si[9:0];
      fp_snap_tab[k]  = (sf >= 10'(2 * FL_FP_DEPTH))  ? 9'(sf - 10'(2 * FL_FP_DEPTH))
                                                      : sf[8:0];
    end
    int_head_snap = int_snap_tab[ck_alloc_int_num_i];
    fp_head_snap  = fp_snap_tab[ck_alloc_fp_num_i];
    ck_wd = '0;
    for (int i = 0; i < 32; i++) begin
      ck_wd[9*i +: 9]       = snap_int[i];
      ck_wd[288 + 9*i +: 9] = snap_fp[i];
    end
    // 611 b 布局：[576 +: 10] int head（扩展）、[586 +: 9] fp head（扩展）、[610] valid；
    // 其余位保留 0（int/fp 的 tail 在 FIFO 变体下不需要，恢复只回滚 head）。
    ck_wd[576 +: 10] = int_head_snap;
    ck_wd[586 +: 9]  = fp_head_snap;
    ck_wd[610]       = 1'b1;
  end

  // ---- 初始化 FSM（阵列无复位口）----------------------------------------
  logic [1:0] init_ph_q;   // 0 = 写 spec RAT 恒等映射，1 = 写 am_rat，2 = 完成
  logic       rb_q;

  // ---- spec RAT 32 写口仲裁 ----------------------------------------------
  // I-110：第二目的（写口 6..11）的"最年轻的赢"抑制。判据只用**本拍真的要写的**
  // 那些 lane（`dst_int_en_i`/`dst_int2_en_i` 已被 rename 的 `ren_valid` 门控）。
  logic [CORE_WIDTH-1:0] dst2_we;
  always_comb begin
    for (int l = 0; l < CORE_WIDTH; l++) begin
      automatic logic sup = 1'b0;
      for (int j = l + 1; j < CORE_WIDTH; j++) begin
        if ((dst_int_en_i[j]  && (dst_int_arch_i[j]  == dst_int2_arch_i[l])) ||
            (dst_int2_en_i[j] && (dst_int2_arch_i[j] == dst_int2_arch_i[l])))
          sup = 1'b1;
      end
      dst2_we[l] = dst_int2_en_i[l] && !sup;
    end
  end

  always_comb begin
    rint_we = '0; rint_wa = '0; rint_wd = '0;
    rfp_we  = '0; rfp_wa  = '0; rfp_wd  = '0;
    if (init_ph_q == 2'd0) begin
      for (int i = 0; i < 32; i++) begin
        rint_we[i] = 1'b1; rint_wa[i] = 5'(i); rint_wd[i] = 9'(i);
        rfp_we[i]  = 1'b1; rfp_wa[i]  = 5'(i); rfp_wd[i]  = 9'(i);
      end
    end else if (rebuild_en_i) begin
      for (int i = 0; i < 32; i++) begin
        rint_we[i] = 1'b1; rint_wa[i] = 5'(i); rint_wd[i] = am_int_map_o[i];
        rfp_we[i]  = 1'b1; rfp_wa[i]  = 5'(i); rfp_wd[i]  = am_fp_map_o[i];
      end
    end else if (ck_restore_en_i) begin
      for (int i = 0; i < 32; i++) begin
        rint_we[i] = 1'b1; rint_wa[i] = 5'(i); rint_wd[i] = ck_rd[9*i +: 9];
        rfp_we[i]  = 1'b1; rfp_wa[i]  = 5'(i); rfp_wd[i]  = ck_rd[288 + 9*i +: 9];
      end
    end else begin
      for (int l = 0; l < CORE_WIDTH; l++) begin
        rint_we[l] = dst_int_en_i[l];
        rint_wa[l] = dst_int_arch_i[l];
        rint_wd[l] = dst_int_preg_i[l];
        rfp_we[l]  = dst_fp_en_i[l];
        rfp_wa[l]  = dst_fp_arch_i[l];
        rfp_wd[l]  = dst_fp_preg_i[l];
        // I-110：第二整数目的写口 6..11（阵列有 32 个写口，只用 12 个）。
        // 同架构多写者按"最年轻的赢"抑制：某 lane 的第二目的若被更年轻 lane 的
        // 主/第二目的写同一架构寄存器覆盖，则不得写（否则端口号更大的一方反而赢）。
        rint_we[CORE_WIDTH+l] = dst2_we[l];
        rint_wa[CORE_WIDTH+l] = dst_int2_arch_i[l];
        rint_wd[CORE_WIDTH+l] = dst_int2_preg_i[l];
      end
    end
  end

  // ---- am_rat 写口仲裁（init 灌恒等映射，其余拍退休写）--------------------
  always_comb begin
    am_int_we = '0; am_int_wa = '0; am_int_wd = '0;
    am_fp_we  = '0; am_fp_wa  = '0; am_fp_wd  = '0;
    if (init_ph_q == 2'd1) begin
      for (int i = 0; i < 32; i++) begin
        am_int_we[i] = 1'b1; am_int_wa[i] = 5'(i); am_int_wd[i] = 9'(i);
        am_fp_we[i]  = 1'b1; am_fp_wa[i]  = 5'(i); am_fp_wd[i]  = 9'(i);
      end
    end else begin
      for (int l = 0; l < CORE_WIDTH; l++) begin
        am_int_we[l] = am_int_en_i[l];
        am_int_wa[l] = am_int_arch_i[l];
        am_int_wd[l] = am_int_preg_i[l];
        am_fp_we[l]  = am_fp_en_i[l];
        am_fp_wa[l]  = am_fp_arch_i[l];
        am_fp_wd[l]  = am_fp_preg_i[l];
        // I-110：第二目的（写口 6..11）。退休侧已按"最年轻的同架构写者"抑制，
        // 这里不再二次判优。
        am_int_we[CORE_WIDTH+l] = am_int_en_i[CORE_WIDTH+l];
        am_int_wa[CORE_WIDTH+l] = am_int_arch_i[CORE_WIDTH+l];
        am_int_wd[CORE_WIDTH+l] = am_int_preg_i[CORE_WIDTH+l];
      end
    end
  end

  // ---- checkpoint 生命周期 ------------------------------------------------
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      ck_valid_q     <= '0;
      ck_seq_q       <= '0;
      ck_alloc_cnt_q <= '0;
      ck_int_head_q  <= '0;
      ck_fp_head_q   <= '0;
      rb_q           <= 1'b0;
      init_ph_q      <= 2'd0;
    end else begin
      rb_q <= rebuild_en_i;
      if (init_ph_q != 2'd2) init_ph_q <= init_ph_q + 2'd1;

      if (ck_clear_all_i) ck_valid_q <= '0;

      // **释放先写、分配后写** ⇒ 同拍同 id 复用（alloc-vs-release 竞争）时分配赢。
      // 反过来的顺序会把刚分配的 checkpoint 立刻抹掉（本次修复前的行为），而
      // rename_top 已把"正在释放的 id"当作空闲参与分配。两个事件同拍同 id 是
      // b10 的常态（DispGap 实测 60.79%），不是异常路径。
      if (ck_rel_en_i) ck_valid_q[ck_rel_id_i] <= 1'b0;

      if (ck_alloc_en_i && (init_ph_q == 2'd2)) begin
        ck_valid_q[ck_alloc_id_i]    <= 1'b1;
        ck_seq_q[ck_alloc_id_i]      <= ck_alloc_cnt_q;
        ck_int_head_q[ck_alloc_id_i] <= int_head_snap;
        ck_fp_head_q[ck_alloc_id_i]  <= fp_head_snap;
        ck_alloc_cnt_q               <= ck_alloc_cnt_q + CK_SEQ_W'(1);
      end


      if (ck_restore_en_i) begin
        // 恢复点及其**更年轻**（seq >= restore seq）的 checkpoint 都随 mispredict
        // 一并作废：被 squash 的年轻分支不会 resolve，其 ck 若不清就永久泄漏，
        // 4 次错误预测后 ck_valid 恒满 → SEV_CKPT 死锁。seq 为 16-bit 单调计数，
        // 判龄只在"距离 < 2^15"时无歧义，而活 ck 的结构上界 < ROB_DEPTH（见上方
        // CK_SEQ_W 的推导），故这里不会歧义。
        for (int c = 0; c < RAT_CHECKPOINTS; c++) begin
          if (ck_valid_q[c] && ck_not_older(ck_seq_q[c], ck_seq_q[ck_restore_id_i]))
            ck_valid_q[c] <= 1'b0;
        end
      end
    end
  end

  always_comb begin
    fl_restore_o   = ck_restore_en_i;
    fl_int_head_o  = ck_int_head_q[ck_restore_id_i];
    fl_fp_head_o   = ck_fp_head_q[ck_restore_id_i];
    ck_valid_o     = ck_valid_q;
    ck_free_o      = ~&ck_valid_q;
    rebuild_busy_o = rebuild_en_i | rb_q;
    init_busy_o    = (init_ph_q != 2'd2);
  end

  // ---- SIM 不变量：活 ck 的分配距离必须 < 2^(CK_SEQ_W-1) --------------------
  // 判龄只在这半个窗口内无歧义。结构上界是 ROB_DEPTH-1（活 ck 的分支未完成 ⇒
  // 提交无法越过它 ⇒ 之后最多再分配 ROB_DEPTH-1 个 tag，而每次 ck 分配至少吃 1
  // 个 tag），2^15 留了两个数量级余量；断言触发即说明"活 ck 的分支一定还在 ROB
  // 窗口内"这一前提被破坏，必须重新评估宽度，而不是把断言放宽。
`ifndef SYNTHESIS
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (rst_n && ck_alloc_en_i && (init_ph_q == 2'd2)) begin
      for (int c = 0; c < RAT_CHECKPOINTS; c++) begin
        if (ck_valid_q[c] && (BR_ID_W'(c) != ck_alloc_id_i)) begin
          automatic logic [CK_SEQ_W-1:0] d = ck_alloc_cnt_q - ck_seq_q[c];
          assert (!d[CK_SEQ_W-1])
            else $error("rat: live ck %0d allocation distance %0d >= 2^%0d, age test ambiguous",
                        c, d, CK_SEQ_W - 1);
        end
      end
    end
  end
`endif

endmodule
