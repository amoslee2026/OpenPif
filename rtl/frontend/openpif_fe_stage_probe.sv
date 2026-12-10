// openpif_fe_stage_probe.sv — 对齐级**两级深度探针**（T-05 时序归因用，不进核）
//
// 用途
//   块级 DC 里 `report_timing` 把层次展平（`u_fetch_pipe/Uxxxx`），无法直接判断
//   "scan 级"与"emit 级"各自多深。本模块把 F2 扫描 + F3 发射按真实流水边界串起来
//   （输入寄存 → scan → 寄存 → emit → 寄存），并用**独占的块名**单独综合
//   （`--blocks "frontend:openpif_fe_stage_probe"`），于是：
//     report_timing -to <scan 输出寄存>   ⇒ 扫描级深度
//     report_timing -to <emit 输出寄存>   ⇒ 发射级深度
//   两块寄存器都按真实形态加满（emit 的全部 w_* 都寄存，模拟 f4_entry_q），
//   避免 DC 把未加载的逻辑优化掉导致深度偏乐观。
//
// 不在核里例化（不在 `rtl/core/openpif_core_top.sv` 的接线里），只有 DC 块级会用它。
//
// 时钟/复位
//   单时钟 `clk_i`（DC 块级要求有可识别时钟端口）、异步复位 `rst_n_i`。
//
// @spec-ref plan/ongoing/exploration_timing.md T-05
module openpif_fe_stage_probe
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_fe_types_pkg::*;
(
    input  logic                clk_i,
    input  logic                rst_n_i,
    // ---- 激励端口（对应 fetch_pipe 的 f2_* / f3_* 寄存器）-----------------
    input  logic [511:0]        data_i,
    input  logic [VA_W-1:0]     pc_i,
    input  logic [6:0]          bytes_i,
    input  logic                bt_i,
    input  logic [VA_W-1:0]     bpc_i,
    input  logic [VA_W-1:0]     btgt_i,
    input  logic [FTQ_ID_W-1:0] ftq_i,
    input  logic                fault_i,
    input  logic [5:0]          lane_base_i,
    input  logic                grp_use_b_i,
    input  logic                stitch_v_i,
    input  logic [VA_W-1:0]     stitch_pc_i,
    input  logic [15:0]         stitch_hi_i,
    input  logic [FTQ_ID_W-1:0] stitch_ftq_i,
    input  logic                stitch_page_i,
    // ---- 观测端口（DC 只关心它们后面的寄存器）-----------------------------
    output logic [31:0]         o_bm,
    output logic [31:0][5:0]    o_rank,
    output logic [3:0]          o_cnt
);
  // =========================================================================
  // 级 1 的输入寄存（模型 f3_data_q / f3_pc_q / f3_bytes_q / …）
  // =========================================================================
  logic [511:0]    data_q;
  logic [VA_W-1:0] pc_q, bpc_q, btgt_q, stitch_pc_q;
  logic [6:0]      bytes_q;
  logic [5:0]      lane_base_q;
  logic            bt_q, fault_q, grp_use_b_q, stitch_v_q, stitch_page_q;
  logic [FTQ_ID_W-1:0] ftq_q, stitch_ftq_q;
  logic [15:0]     stitch_hi_q;

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      data_q <= '0; pc_q <= '0; bytes_q <= '0; bt_q <= 1'b0; bpc_q <= '0;
      btgt_q <= '0; ftq_q <= '0; fault_q <= 1'b0; lane_base_q <= '0;
      grp_use_b_q <= 1'b0; stitch_v_q <= 1'b0; stitch_pc_q <= '0;
      stitch_hi_q <= '0; stitch_ftq_q <= '0; stitch_page_q <= 1'b0;
    end else begin
      data_q <= data_i; pc_q <= pc_i; bytes_q <= bytes_i; bt_q <= bt_i;
      bpc_q <= bpc_i; btgt_q <= btgt_i; ftq_q <= ftq_i; fault_q <= fault_i;
      lane_base_q <= lane_base_i; grp_use_b_q <= grp_use_b_i;
      stitch_v_q <= stitch_v_i; stitch_pc_q <= stitch_pc_i;
      stitch_hi_q <= stitch_hi_i; stitch_ftq_q <= stitch_ftq_i;
      stitch_page_q <= stitch_page_i;
    end
  end

  localparam logic [VA_W-1:0] LB_Q = 1'b0;   // 行基址由 pc_q 推出（与 fetch_pipe 同式）
  logic [VA_W-1:0] line_base_q;
  assign line_base_q = {pc_q[VA_W-1:6], 6'b000000};

  // =========================================================================
  // 级 1：扫描（openpif_fe_scan）
  // =========================================================================
  logic [31:0]      s_bm, s_bm_s;
  logic [31:0][5:0] s_rank, s_rank_s;
  openpif_fe_scan u_scan (
      .start_off      (pc_q[5:0]),
      .line           (data_q),
      .r_bm           (s_bm),
      .rank           (s_rank),
      .r_bm_s         (s_bm_s),
      .rank_s         (s_rank_s)
  );

  // 级 1 输出寄存（模型 f3_r_bm_q / f3_rank_q / …）
  logic [31:0]      bm_q, bm_s_q;
  logic [31:0][5:0] rank_q, rank_s_q;
  logic [VA_W-1:0]  pc_1q, lb_1q, bpc_1q, btgt_1q, spc_1q;
  logic [6:0]       bytes_1q;
  logic [5:0]       lane_base_1q;
  logic             grp_use_b_1q, bt_1q, fault_1q, sv_1q, spg_1q;
  logic [FTQ_ID_W-1:0] ftq_1q, sftq_1q;
  logic [15:0]      shi_1q;

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      bm_q <= '0; bm_s_q <= '0; rank_q <= '0; rank_s_q <= '0;
      pc_1q <= '0; lb_1q <= '0; bpc_1q <= '0; btgt_1q <= '0; spc_1q <= '0;
      bytes_1q <= '0; lane_base_1q <= '0; grp_use_b_1q <= 1'b0; bt_1q <= 1'b0;
      fault_1q <= 1'b0; sv_1q <= 1'b0; spg_1q <= 1'b0; ftq_1q <= '0;
      sftq_1q <= '0; shi_1q <= '0;
    end else begin
      bm_q <= s_bm; bm_s_q <= s_bm_s; rank_q <= s_rank; rank_s_q <= s_rank_s;
      pc_1q <= pc_q; lb_1q <= line_base_q; bpc_1q <= bpc_q; btgt_1q <= btgt_q;
      spc_1q <= stitch_pc_q; bytes_1q <= bytes_q; lane_base_1q <= lane_base_q;
      grp_use_b_1q <= grp_use_b_q; bt_1q <= bt_q; fault_1q <= fault_q;
      sv_1q <= stitch_v_q; spg_1q <= stitch_page_q; ftq_1q <= ftq_q;
      sftq_1q <= stitch_ftq_q; shi_1q <= stitch_hi_q;
    end
  end

  // =========================================================================
  // 级 2：发射（openpif_fe_emit）
  // =========================================================================
  logic [FETCH_INST-1:0][31:0]     w_inst;
  logic [FETCH_INST-1:0][VA_W-1:0] w_pc;
  logic [FETCH_INST-1:0][7:0]      w_ofs;
  logic [FETCH_INST-1:0][1:0]      w_len;
  logic [FETCH_INST-1:0][1:0]      w_uop;
  logic [FETCH_INST-1:0][5:0]      w_pred;
  logic [FETCH_INST-1:0]           w_ptaken;
  logic [FETCH_INST-1:0][VA_W-1:0] w_ptgt;
  logic [FETCH_INST-1:0][FTQ_ID_W-1:0] w_ftq;
  logic [3:0]                      w_cnt;
  logic                            w_more;
  logic [5:0]                      w_next_off;
  logic                            w_stitch_valid;
  logic [VA_W-1:0]                 w_stitch_pc;
  logic [15:0]                     w_stitch_hi;
  logic                            w_stitch_page;
  logic                            w_page_cross_hit;
  logic                            w_rvc_stitch_hit;
  logic                            w_use_b;
  logic                            w_lane_valid [FETCH_INST];

  // OFS_IN=0：探针测的是"同拍 select+emit"的原形态，ofs_* 接常量
  logic [6:0]  ofs_zero  [13];
  logic        ofs4_zero [13];
  always_comb begin
    for (int i = 0; i < 13; i++) begin ofs_zero[i] = 7'd0; ofs4_zero[i] = 1'b0; end
  end

  openpif_fe_emit u_emit (
      .r_bm            (bm_q),
      .rank            (rank_q),
      .r_bm_s          (bm_s_q),
      .rank_s          (rank_s_q),
      .lane_base       (lane_base_1q),
      .grp_use_b       (grp_use_b_1q),
      .ofs_A           (ofs_zero),
      .ofs4_A          (ofs4_zero),
      .ofs_B           (ofs_zero),
      .ofs4_B          (ofs4_zero),
      .al_valid        (1'b1),
      .al_pc           (pc_1q),
      .al_data         (data_q),
      .al_bytes        (bytes_1q),
      .al_bt           (bt_1q),
      .al_branch_pc    (bpc_1q),
      .al_btgt         (btgt_1q),
      .al_fault        (fault_1q),
      .al_ftq          (ftq_1q),
      .al_line_base    (lb_1q),
      .stitch_valid_q  (sv_1q),
      .stitch_pc_p2_i  (spc_1q + VA_W'(2)),
      .stitch_pc_q     (spc_1q),
      .stitch_hi_q     (shi_1q),
      .stitch_ftq_q    (sftq_1q),
      .stitch_page_q   (spg_1q),
      .w_inst          (w_inst),
      .w_pc            (w_pc),
      .w_ofs           (w_ofs),
      .w_len           (w_len),
      .w_uop           (w_uop),
      .w_pred          (w_pred),
      .w_ptaken        (w_ptaken),
      .w_ptgt          (w_ptgt),
      .w_ftq           (w_ftq),
      .w_valid_o       (w_lane_valid),
      .w_cnt           (w_cnt),
      .w_more          (w_more),
      .w_next_off      (w_next_off),
      .w_stitch_valid  (w_stitch_valid),
      .w_stitch_pc     (w_stitch_pc),
      .w_stitch_hi     (w_stitch_hi),
      .w_stitch_page   (w_stitch_page),
      .w_page_cross_hit(w_page_cross_hit),
      .w_rvc_stitch_hit(w_rvc_stitch_hit),
      .w_use_b_o       (w_use_b)
  );

  // 级 2 输出寄存（模型 f4_entry_q 的各个字段：全部寄存，保持真实负载）
  logic [FETCH_INST-1:0][31:0]     q_inst;
  logic [FETCH_INST-1:0][VA_W-1:0] q_pc;
  logic [FETCH_INST-1:0][1:0]      q_len, q_uop;
  logic [FETCH_INST-1:0][5:0]      q_pred;
  logic [FETCH_INST-1:0]           q_ptaken;
  logic [FETCH_INST-1:0][VA_W-1:0] q_ptgt;
  logic [FETCH_INST-1:0][FTQ_ID_W-1:0] q_ftq;
  logic [3:0]                      q_cnt;
  logic [5:0]                      q_noff;
  logic [VA_W-1:0]                 q_spc;
  logic [15:0]                     q_shi;
  logic [7:0]                      q_flags;

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      q_inst <= '0; q_pc <= '0; q_len <= '0; q_uop <= '0; q_pred <= '0;
      q_ptaken <= '0; q_ptgt <= '0; q_ftq <= '0; q_cnt <= '0; q_noff <= '0;
      q_spc <= '0; q_shi <= '0; q_flags <= '0;
    end else begin
      q_inst <= w_inst; q_pc <= w_pc; q_len <= w_len; q_uop <= w_uop;
      q_pred <= w_pred; q_ptaken <= w_ptaken; q_ptgt <= w_ptgt;
      q_ftq <= w_ftq; q_cnt <= w_cnt; q_noff <= w_next_off; q_spc <= w_stitch_pc;
      q_shi <= w_stitch_hi;
      q_flags <= {w_more, w_stitch_valid, w_stitch_page, w_page_cross_hit,
                  w_rvc_stitch_hit, w_use_b, 2'b00};
    end
  end

  // 观测口（xor 归并，保证所有寄存器都被读，DC 不会把它们当死逻辑删掉）
  logic unused_lane_valid;
  // 用循环做 XOR 归并：`^unpacked_array` 是 SV 合法写法，但 SpyGlass V-2023.12 的
  // 解析器报 STX_VE_476「multiple bits of an unpacked array cannot be used with
  // arithmetic or logical operators」⇒ RULE CHECKING ABORTED（2026-12-02 实测）。
  always_comb begin
    unused_lane_valid = 1'b0;
    for (int i = 0; i < FETCH_INST; i++) unused_lane_valid ^= w_lane_valid[i];
  end
  assign o_bm   = bm_q ^ {31'd0, q_flags[0]} ^ {31'd0, q_cnt[0]};
  assign o_rank = rank_q;
  assign o_cnt  = q_cnt ^ {q_flags[1], q_flags[2], q_flags[3], q_flags[4]};
endmodule
