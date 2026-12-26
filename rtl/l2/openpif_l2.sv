// openpif_l2.sv — L2 控制器：tag/data 阵列、MSHR、refill/写回、CMO、SYNC
//
// 职责
//   1) 4 源（L1D/L1I/CIU/PF）经 `openpif_l2_arb` 进两个 bank 槽位，每 bank 一个请求
//      引擎（`l2_bus.md` §2 §5 §6.1）；
//   2) 命中：TAG 16 路一次读出（`openpif_l2_tag_bank`）→ 16 路比较 → 数据整行读
//      （`openpif_l2_data_bank`）→ ECC/格式 → 响应；默认 10 拍（accept 拍为第 0 拍，
//      `rsp_valid` 落在第 9 拍，§5 表）；
//   3) 未命中：分配/合并 MSHR（32 项）→ 选 victim（`openpif_l2_evict`）→ 脏行写回
//      （`openpif_l2_wb`）→ AR（`AxID={class,slot}`，读 8 槽）→ R beat 填阵列
//      （`openpif_l2_fill`）→ 重读阵列并响应（含合并等待者）；
//   4) 写命中：整行读 + 字节合并回写（write-back + write-allocate，§7）；
//   5) CMO：行级（clean/flush/invalid）本地更新 + 可选写回；整表按 bank 并行扫描
//      512 组 × 16 路，脏行入写回队列后置 I；
//   6) INIT：复位后后台把两 bank 全部 way 置 I（512×16 拍/ bank）；期间请求照常 miss；
//   7) SYNC：本地排空（无在飞 MSHR/写回）后转发总线 `sync_req`，收到 ack 回 CPU。
//
// 关键不变量
//   I-1 每 bank 任一时刻只有一个请求占用 tag/数据读口（`bank_ready` 背压 arb）。
//   I-2 MSHR 同址最多两个等待者；行有效性只在 fill 完成时建立。
//   I-3 victim 脏行未完成写回前，该 (bank,set,way) 的 AR 被 `mshr_wb_pend` 屏蔽；
//       完成事件必须按 **way** 匹配才能放行（I-L2-WBDONE-WAY）。
//   I-4 响应按端口各自握手；PF 端口响应直接丢弃（不占带宽）。
//   I-5 `ECC_EN=0` 时按无校验运行（不写/不查校验位）。
//
// @spec-ref spec/design/microarch/l2_bus.md §4 §5 §6 §7 §10 §11
// @spec-ref spec/ip/ecc.md（SEC-DED、2 bit → 行无效 + PLIC）
module openpif_l2
  import openpif_params_pkg::*;
  import openpif_l2_pkg::*;
  import openpif_bus_pkg::*;
#(
    parameter bit ECC_EN  = (L2_ECC_EN != 0),
    parameter bit SYNC_EN = 1'b1,
    parameter bit CMO_EN  = 1'b1,
    // AxID 位宽（默认取 pkg BUS_ID_W=4；可配 8，内部 4-bit ID 码零扩展）
    parameter int ID_W    = BUS_ID_W,
    // 4 拍读 burst 以 WRAP4 发出（L2 行填充地址 64 B 对齐，数据顺序等价）
    parameter bit WRAP4_EN = (BUS_WRAP4_EN != 0),
    // SI-B6：=1 跳过复位后的后台 INIT 扫描（整表置 I），init_done 复位即 1。
    //   默认 0 保持既有行为；集 §4.3 p37 / §9.1 p74 的 l2cache_init_disable
    //   在核内由该参数（静态档）或 `init_disable_i` 引脚（动态档，见补丁）。
    parameter bit INIT_DISABLE = 1'b0
) (
    input  logic                       clk_i,
    input  logic                       rst_n_i,
    // SI-B6：动态 INIT 旁路引脚（复位释放前采样；与 `INIT_DISABLE` 参数取或）。
    input  logic                       init_disable_i,
    // ---- L1D 请求 / 响应 --------------------------------------------------
    input  logic                       l1d_req_valid_i,
    output logic                       l1d_req_ready_o,
    input  logic [2:0]                 l1d_req_op_i,
    input  logic [PA_W-1:0]            l1d_req_addr_i,
    input  logic [255:0]               l1d_req_wdata_i,
    input  logic [31:0]                l1d_req_wstrb_i,
    input  logic [3:0]                 l1d_req_id_i,
    // 独占访问属性（非缓存 LR/SC/AMO 经 NC 通道下发；0 = 普通访问）
    input  logic                       l1d_req_lock_i,
    output logic                       l1d_rsp_valid_o,
    input  logic                       l1d_rsp_ready_i,
    output logic [511:0]               l1d_rsp_rdata_o,
    output logic                       l1d_rsp_err_o,
    // 本笔响应是否为独占成功（AXI EXOKAY）：NC 的 LR/SC/AMO 用它判 hit
    output logic                       l1d_rsp_excl_o,
    output logic [3:0]                 l1d_rsp_id_o,
    // ---- L1I 请求 / 响应（只读）------------------------------------------
    input  logic                       l1i_req_valid_i,
    output logic                       l1i_req_ready_o,
    input  logic [PA_W-1:6]            l1i_req_addr_i,
    input  logic [2:0]                 l1i_req_id_i,
    output logic                       l1i_rsp_valid_o,
    input  logic                       l1i_rsp_ready_i,
    output logic [511:0]               l1i_rsp_rdata_o,
    output logic                       l1i_rsp_err_o,
    output logic [2:0]                 l1i_rsp_id_o,
    // ---- CIU（snoop fill / self CMO）-------------------------------------
    input  logic                       ciu_req_valid_i,
    output logic                       ciu_req_ready_o,
    input  logic [1:0]                 ciu_req_op_i,
    // I-594：SELF_CMO_ALL 的子操作（0=clean-all 保留行 1=flush 2=invalidate）
    input  logic [1:0]                 ciu_req_subop_i,
    input  logic [PA_W-1:0]            ciu_req_addr_i,
    // SI-B3：DCP 从口经 CIU 口进入（L2_CIU_DCP）。32 B 写粒度与 L1D 同口径。
    input  logic                       ciu_req_wr_i,
    input  logic [255:0]               ciu_req_wdata_i,
    input  logic [31:0]                ciu_req_wstrb_i,
    output logic                       ciu_rsp_valid_o,
    input  logic                       ciu_rsp_ready_i,
    output logic [1:0]                 ciu_rsp_state_o,
    output logic                       ciu_rsp_hit_o,
    output logic [511:0]               ciu_rsp_data_o,
    // ---- 预取 -------------------------------------------------------------
    input  logic                       pf_en_i,
    // ---- 总线主口（读 / 写）----------------------------------------------
    output logic                       bus_rd_valid_o,
    input  logic                       bus_rd_ready_i,
    output logic [PA_W-1:0]            bus_rd_addr_o,
    output logic [ID_W-1:0]            bus_rd_id_o,
    output logic [7:0]                 bus_rd_len_o,
    output logic [1:0]                 bus_rd_burst_o,
    output logic [3:0]                 bus_rd_snoop_o,
    output logic                       bus_rd_lock_o,
    output logic                       bus_wr_valid_o,
    input  logic                       bus_wr_ready_i,
    output logic [PA_W-1:0]            bus_wr_addr_o,
    output logic [ID_W-1:0]            bus_wr_id_o,
    output logic [7:0]                 bus_wr_len_o,
    output logic [3:0]                 bus_wr_snoop_o,
    output logic                       bus_wr_lock_o,
    output logic                       bus_w_valid_o,
    input  logic                       bus_w_ready_i,
    output logic [127:0]               bus_w_data_o,
    output logic [15:0]                bus_w_strb_o,
    output logic                       bus_w_last_o,
    input  logic                       bus_r_valid_i,
    output logic                       bus_r_ready_o,
    input  logic [127:0]               bus_r_data_i,
    input  logic [3:0]                 bus_r_resp_i,
    input  logic                       bus_r_last_i,
    input  logic [ID_W-1:0]            bus_r_id_i,
    input  logic                       bus_b_valid_i,
    output logic                       bus_b_ready_o,
    input  logic [1:0]                 bus_b_resp_i,
    input  logic [ID_W-1:0]            bus_b_id_i,
    // ---- CMO 下传（ACE CMO 通道）-----------------------------------------
    output logic                       cmo_valid_o,
    input  logic                       cmo_ready_i,
    output logic [1:0]                 cmo_op_o,
    output logic [PA_W-1:0]            cmo_addr_o,
    input  logic                       cmo_done_i,
    // ---- SYNC -------------------------------------------------------------
    input  logic                       sync_req_i,
    output logic                       sync_ack_o,
    output logic                       bus_sync_req_o,
    input  logic                       bus_sync_ack_i,
    // ---- 状态 / 事件 ------------------------------------------------------
    output logic                       init_done_o,
    output logic                       bypass_o,
    output logic                       evt_hit_o,
    output logic                       evt_miss_o,
    output logic                       evt_bank_conflict_o,
    output logic                       evt_mshr_full_o,
    output logic                       evt_refill_o,
    output logic                       evt_wb_err_o,
    output logic                       evt_wb_dirty_o,
    output logic                       evt_ecc_corr_o,
    output logic                       evt_ecc_uncorr_o,
    output logic                       evt_pf_issue_o,
    output logic                       evt_pf_useful_o
);


  // =========================================================================
  // 1. 源请求 → L0 仲裁
  // =========================================================================
  logic [3:0]             src_valid;
  logic [3:0]             src_ready;
  logic [3:0][PA_W-1:0]   src_addr;
  logic [3:0][2:0]        src_op;
  logic [3:0][3:0]        src_id;
  logic [3:0][255:0]      src_wdata;
  logic [3:0][31:0]       src_wstrb;
  logic [3:0][1:0]        src_ciu_state;

  logic [1:0]             slot_valid;
  logic [1:0][PA_W-1:0]   slot_addr;
  logic [1:0][2:0]        slot_op;
  logic [1:0][1:0]        slot_port;
  logic [1:0][3:0]        slot_id;
  logic [1:0][255:0]      slot_wdata;
  logic [1:0][31:0]       slot_wstrb;
  logic [1:0][1:0]        slot_ciu_state;
  logic [1:0]             bank_ready;

  logic                   pf_valid;
  logic [PA_W-1:0]        pf_addr;
  logic                   pf_useful;
  logic                   pf_miss_pulse;

  // NC_LD/NC_ST 不进 bank 流水（不分配 tag/MSHR），由旁路引擎直接发总线事务。
  logic                   nc_sel;
  logic                   nc_is_wr;
  assign nc_sel   = (l1d_req_op_i == 3'(L2_OP_NC_LD)) ||
                    (l1d_req_op_i == 3'(L2_OP_NC_ST));
  assign nc_is_wr = (l1d_req_op_i == 3'(L2_OP_NC_ST));

  assign src_valid[0]     = l1d_req_valid_i && !nc_sel;
  assign src_addr[0]      = l1d_req_addr_i;
  assign src_op[0]        = l1d_req_op_i;
  assign src_id[0]        = l1d_req_id_i;
  assign src_wdata[0]     = l1d_req_wdata_i;
  assign src_wstrb[0]     = l1d_req_wstrb_i;
  assign src_ciu_state[0] = 2'b00;

  assign src_valid[1]     = l1i_req_valid_i;
  assign src_addr[1]      = {l1i_req_addr_i, 6'b000000};
  assign src_op[1]        = L2_OP_RD;
  assign src_id[1]        = {1'b0, l1i_req_id_i};
  assign src_wdata[1]     = '0;
  assign src_wstrb[1]     = '0;
  assign src_ciu_state[1] = 2'b00;

  assign src_valid[2]     = ciu_req_valid_i;
  assign src_addr[2]      = ciu_req_addr_i;
  // I-594/I-595：SELF_CMO = 按行（L2_OP_CMO_ADDR，子操作在 wstrb[1:0]，I-595 起
  //   由 `ciu_req_subop_i` 给出：0=clean 1=flush 2=invalidate）；SELF_CMO_ALL =
  //   th.l2cache.* 整表（L2_OP_CMO_SETWAY 走 scan 引擎，子操作同口径）。
  // SI-B3：op=3 为 DCP 从口事务，rd/wr 由 ciu_req_wr_i 选择；其余保持
  //   snoop-fill（op=0）与自维护（op=1/2）原口径。DCP 的 5-bit AxID 在从口
  //   终结，不进 L2 的 4-bit 主口 ID 空间（两者互不复用）。
  assign src_op[2]        = (ciu_req_op_i == L2_CIU_SELF_CMO)     ? L2_OP_CMO_ADDR
                          : (ciu_req_op_i == L2_CIU_SELF_CMO_ALL) ? L2_OP_CMO_SETWAY
                          : (ciu_req_op_i == L2_CIU_DCP)
                              ? (ciu_req_wr_i ? L2_OP_WR : L2_OP_RD)
                              : L2_OP_RD;
  assign src_id[2]        = 4'd0;
  assign src_wdata[2]     = (ciu_req_op_i == L2_CIU_DCP) ? ciu_req_wdata_i : '0;
  assign src_wstrb[2]     = (ciu_req_op_i == L2_CIU_SELF_CMO)     ? {30'b0, ciu_req_subop_i}
                          : (ciu_req_op_i == L2_CIU_SELF_CMO_ALL) ? {30'b0, ciu_req_subop_i}
                          : (ciu_req_op_i == L2_CIU_DCP)          ? ciu_req_wstrb_i
                                                                  : 32'h0000_0000;
  assign src_ciu_state[2] = 2'b00;

  assign src_valid[3]     = pf_valid;
  assign src_addr[3]      = pf_addr;
  assign src_op[3]        = L2_OP_RD;
  assign src_id[3]        = 4'd0;
  assign src_wdata[3]     = '0;
  assign src_wstrb[3]     = '0;
  assign src_ciu_state[3] = 2'b00;

  // ---- NC 旁路引擎（单笔在途；见 openpif_l2_nc 的 I-1）-------------------
  logic                   nc_req_ready;
  logic                   nc_rsp_valid;
  logic                   nc_rsp_ready;
  logic                   nc_rsp_err;
  logic [511:0]           nc_rsp_data;
  logic [3:0]             nc_rsp_id;
  logic                   nc_rd_valid, nc_rd_ready;
  logic [PA_W-1:0]        nc_rd_addr;
  logic [3:0]             nc_rd_id;
  logic                   nc_wr_valid, nc_wr_ready;
  logic [PA_W-1:0]        nc_wr_addr;
  logic [3:0]             nc_wr_id;
  // 主口 AxID 可配 8 bit；L2 内部 ID 码仍为 4 bit（class+slot/N C 专用码），
  // 在边界零扩展/截断 —— 默认 BUS_ID_W=4 时逐位不变。
  logic [3:0]             bus_r_id_lo;
  logic [3:0]             bus_b_id_lo;
  logic                   nc_w_valid, nc_w_ready;
  assign bus_r_id_lo = bus_r_id_i[3:0];
  assign bus_b_id_lo = bus_b_id_i[3:0];
  logic [127:0]           nc_w_data;
  logic [15:0]            nc_w_strb;
  logic                   nc_b_ready;
  logic                   nc_rd_lock, nc_wr_lock;
  logic                   nc_rsp_excl;

  assign l1d_req_ready_o  = nc_sel ? nc_req_ready : src_ready[0];
  assign l1i_req_ready_o  = src_ready[1];
  assign ciu_req_ready_o  = src_ready[2];


  openpif_l2_nc u_nc (
      .clk_i        (clk_i),
      .rst_n_i      (rst_n_i),
      .req_valid_i  (l1d_req_valid_i && nc_sel),
      .req_ready_o  (nc_req_ready),
      .req_is_wr_i  (nc_is_wr),
      .req_addr_i   (l1d_req_addr_i),
      .req_wdata_i  (l1d_req_wdata_i[63:0]),
      .req_wstrb_i  (l1d_req_wstrb_i[7:0]),
      .req_id_i     (l1d_req_id_i),
      .req_lock_i   (l1d_req_lock_i),
      .rsp_valid_o  (nc_rsp_valid),
      .rsp_ready_i  (nc_rsp_ready),
      .rsp_data_o   (nc_rsp_data),
      .rsp_err_o    (nc_rsp_err),
      .rsp_excl_o   (nc_rsp_excl),
      .rsp_id_o     (nc_rsp_id),
      .rd_valid_o   (nc_rd_valid),
      .rd_ready_i   (nc_rd_ready),
      .rd_addr_o    (nc_rd_addr),
      .rd_id_o      (nc_rd_id),
      .rd_lock_o    (nc_rd_lock),
      .wr_valid_o   (nc_wr_valid),
      .wr_ready_i   (nc_wr_ready),
      .wr_addr_o    (nc_wr_addr),
      .wr_id_o      (nc_wr_id),
      .wr_lock_o    (nc_wr_lock),
      .w_valid_o    (nc_w_valid),
      .w_ready_i    (nc_w_ready),
      .w_data_o     (nc_w_data),
      .w_strb_o     (nc_w_strb),
      .r_valid_i    (bus_r_valid_i),
      .r_data_i     (bus_r_data_i),
      .r_resp_i     (bus_r_resp_i),
      .r_last_i     (bus_r_last_i),
      .r_id_i       (bus_r_id_lo),
      .b_valid_i    (bus_b_valid_i),
      .b_resp_i     (bus_b_resp_i),
      .b_id_i       (bus_b_id_lo)
  );

  /* verilator lint_off PINCONNECTEMPTY */
  // 声明前置（VCS 首用隐式 net 化 —— Error-IBLHS-NT/INAN/TCF-IOTO 五连的根因；
  //   首用是下方 u_arb 的 scan_busy_i 实口，先声明后实例，与 I-594 修一同族）。
  logic [1:0]                scan_pending_q;
  openpif_l2_arb u_arb (
      .clk_i            (clk_i),
      .rst_n_i          (rst_n_i),
      .src_valid_i      (src_valid),
      .src_ready_o      (src_ready),
      .src_addr_i       (src_addr),
      .src_op_i         (src_op),
      .src_id_i         (src_id),
      .src_wdata_i      (src_wdata),
      .src_wstrb_i      (src_wstrb),
      .src_ciu_state_i  (src_ciu_state),
      .bank_ready_i       (bank_ready),
      .scan_busy_i        (|scan_pending_q),
      .slot_valid_o     (slot_valid),
      .slot_addr_o      (slot_addr),
      .slot_op_o        (slot_op),
      .slot_port_o      (slot_port),
      .slot_id_o        (slot_id),
      .slot_wdata_o     (slot_wdata),
      .slot_wstrb_o     (slot_wstrb),
      .slot_ciu_state_o (slot_ciu_state),
      .bank_conflict_o  (evt_bank_conflict_o),
      .accept_o         ()
  );
  /* verilator lint_on PINCONNECTEMPTY */

  // =========================================================================
  // 2. TAG / DATA 阵列
  // =========================================================================
  logic [1:0]                       tag_req_valid;
  logic [1:0][L2_LSET_W-1:0]        tag_req_set;
  logic [1:0][L2_TAG_W-1:0]         tag_req_tag;
  logic [1:0]                       cmp_valid;
  logic [1:0]                       cmp_hit;
  logic [1:0][L2_WAY_W-1:0]         cmp_way;
  logic [1:0]                       cmp_uncorr;
  logic [1:0][L2_WAYS-1:0]          way_e1;
  logic [1:0][L2_WAYS-1:0]          way_e2;
  logic [1:0][L2_WAYS*L2_TAG_W-1:0] cmp_tags;
  logic [1:0][L2_WAYS*8-1:0]        cmp_states;
  logic [1:0][L2_WAYS-1:0][7:0]     tag_states_now;   // 组合状态字（早一拍）

  logic [1:0]                       tag_wr_en;
  logic [1:0][L2_LSET_W-1:0]        tag_wr_set;
  logic [1:0][L2_WAY_W-1:0]         tag_wr_way;
  logic [1:0][L2_TAG_W-1:0]         tag_wr_tag;
  logic [1:0][7:0]                  tag_wr_state;

  openpif_l2_tag_bank #(.ECC_EN(ECC_EN)) u_tag_bank (
      .clk_i        (clk_i),
      .rst_n_i      (rst_n_i),
      .req_valid_i  (tag_req_valid),
      .req_set_i    (tag_req_set),
      .req_tag_i    (tag_req_tag),
      .cmp_valid_o  (cmp_valid),
      .hit_o        (cmp_hit),
      .way_o        (cmp_way),
      .ecc_uncorr_o (cmp_uncorr),
      .way_e1_o     (way_e1),
      .way_e2_o     (way_e2),
      .tags_o       (cmp_tags),
      .states_o     (cmp_states),
      .states_now_o (tag_states_now),
      .wr_en_i      (tag_wr_en),
      .wr_set_i     (tag_wr_set),
      .wr_way_i     (tag_wr_way),
      .wr_tag_i     (tag_wr_tag),
      .wr_state_i   (tag_wr_state),
      .tag_flip_i   ('0),
      .st_flip_i    ('0)
  );

  logic [1:0]                       dat_rd_en;
  logic [1:0][L2_LSET_W-1:0]        dat_rd_set;
  logic [1:0][L2_WAY_W-1:0]         dat_rd_way;
  logic [1:0][511:0]                dat_rd_data;
  logic [1:0]                       dat_rd_err1;
  logic [1:0]                       dat_rd_err2;
  logic [1:0]                       dat_wr_en;
  logic [1:0][L2_LSET_W-1:0]        dat_wr_set;
  logic [1:0][L2_WAY_W-1:0]         dat_wr_way;
  logic [1:0][511:0]                dat_wr_data;
  logic [1:0][63:0]                 dat_wr_strb;

  openpif_l2_data_bank #(.ECC_EN(ECC_EN)) u_data_bank (
      .clk_i      (clk_i),
      .rst_n_i    (rst_n_i),
      .rd_en_i    (dat_rd_en),
      .rd_set_i   (dat_rd_set),
      .rd_way_i   (dat_rd_way),
      .rd_data_o  (dat_rd_data),
      .rd_err1_o  (dat_rd_err1),
      .rd_err2_o  (dat_rd_err2),
      .wr_en_i    (dat_wr_en),
      .wr_set_i   (dat_wr_set),
      .wr_way_i   (dat_wr_way),
      .wr_data_i  (dat_wr_data),
      .wr_strb_i  (dat_wr_strb),
      .bit_flip_i ('0)
  );

  // ---- 地址字段 ----------------------------------------------------------
  /* verilator lint_off UNUSEDSIGNAL */
  // 说明：物理地址按字段切片使用，未用位是地址宽度的自然结果。
  function automatic logic [L2_LSET_W-1:0] lset_of(input logic [PA_W-1:0] a);
    lset_of = a[BLK_W+L2_SET_W-1:BLK_W+1];
  endfunction

  function automatic logic [L2_TAG_W-1:0] tag_of(input logic [PA_W-1:0] a);
    tag_of = a[PA_W-1:BLK_W+L2_SET_W];
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  function automatic logic bank_of(input logic [PA_W-1:0] a);
    bank_of = a[BLK_W];
  endfunction

  // 由 tag/组/bank 拼出行物理地址（写回与扫描写回必须用「被写回行」的地址，
  // 不能用触发替换的 miss 地址，见 B-20 / M-10）。
  function automatic logic [PA_W-1:0] line_addr(input logic [L2_TAG_W-1:0] tg,
                                                input logic [L2_LSET_W-1:0] st,
                                                input logic                 bk);
    line_addr = '0;
    line_addr[PA_W-1:BLK_W+L2_SET_W] = tg;
    line_addr[BLK_W+L2_SET_W-1:BLK_W+1] = st;
    line_addr[BLK_W] = bk;
  endfunction

  // =========================================================================
  // 3. 替换 / MSHR / 写回 / fill / CMO / 预取
  // =========================================================================
  // ---- 替换选择（T-06）--------------------------------------------------
  // evict 从 tag_bank 的**组合**状态字取数（`states_now_o`，与 16 路比较同拍），
  // 其输出在**下一拍**与 `cmp_valid/cmp_hit/cmp_tags` 一起可用 ⇒ 原来那条
  // `states_o → victim → mshr.addr_q` 的单拍长锥被摊成相邻两拍，
  // **不增流水级**（bank FSM/miss 延迟/CPI 全不变，I-86 同拍原子性保持）。
  logic [1:0][L2_WAY_W-1:0] victim_way_c;
  logic [1:0]               victim_dirty_c;
  logic [1:0][4:0]          next_age_c;
  logic [1:0][L2_WAY_W-1:0] victim_way;
  logic [1:0]               victim_dirty;
  logic [1:0][4:0]          next_age;

  genvar gb;
  /* verilator lint_off PINCONNECTEMPTY */
  generate
    for (gb = 0; gb < 2; gb++) begin : g_evict
      openpif_l2_evict u_evict (
          .states_i       (tag_states_now[gb]),
          .victim_way_o   (victim_way_c[gb]),
          .victim_dirty_o (victim_dirty_c[gb]),
          .victim_state_o (),
          .next_age_o     (next_age_c[gb]),
          .has_invalid_o  ()
      );
    end
  endgenerate
  /* verilator lint_on PINCONNECTEMPTY */

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      victim_way   <= '0;
      victim_dirty <= 2'b00;
      next_age     <= '0;
    end else begin
      victim_way   <= victim_way_c;
      victim_dirty <= victim_dirty_c;
      next_age     <= next_age_c;
    end
  end

  logic                     alloc_bank;
  logic                     mshr_alloc;
  logic [PA_W-1:0]          mshr_alloc_addr;
  logic [L2_WAY_W-1:0]      mshr_alloc_way;
  logic [4:0]               mshr_alloc_age;
  logic [1:0]               mshr_alloc_port;
  logic [3:0]               mshr_alloc_id;
  logic                     mshr_alloc_wr;
  logic                     mshr_alloc_ok;
  logic                     mshr_alloc_merge;
  logic [L2_MSHR_W-1:0]     mshr_alloc_idx;
  logic                     mshr_full;
  logic                     mshr_ar_valid;
  logic                     mshr_ar_ready;
  logic [PA_W-1:0]          mshr_ar_addr;
  logic [L2_MSHR_W-1:0]     mshr_ar_idx;
  logic [L2_MSHR-1:0]       mshr_ar_mask;
  logic                     mshr_beat_valid;
  logic [L2_MSHR_W-1:0]     mshr_beat_idx;
  logic                     mshr_beat_last;
  logic                     mshr_fill_done;
  logic [L2_MSHR_W-1:0]     mshr_fill_idx;
  logic [L2_MSHR-1:0]       mshr_rel_mask;
  logic [L2_MSHR-1:0]            mshr_valid;
  logic [L2_MSHR-1:0][PA_W-1:0]  mshr_addr;
  logic [L2_MSHR-1:0][L2_WAY_W-1:0] mshr_way;
  logic [L2_MSHR-1:0][4:0]       mshr_age;
  logic [L2_MSHR-1:0][1:0]       mshr_state;
  logic [L2_MSHR-1:0][1:0]       mshr_port;
  logic [L2_MSHR-1:0][3:0]       mshr_id;
  logic [L2_MSHR-1:0]            mshr_mvalid;
  logic [L2_MSHR-1:0][1:0]       mshr_mport;
  logic [L2_MSHR-1:0][3:0]       mshr_mid;
  logic [L2_MSHR-1:0]            mshr_is_wr;

  openpif_l2_mshr u_mshr (
      .clk_i            (clk_i),
      .rst_n_i          (rst_n_i),
      .alloc_valid_i    (mshr_alloc),
      .alloc_addr_i     (mshr_alloc_addr),
      .alloc_way_i      (mshr_alloc_way),
      .alloc_age_i      (mshr_alloc_age),
      .alloc_port_i     (mshr_alloc_port),
      .alloc_id_i       (mshr_alloc_id),
      .alloc_is_wr_i    (mshr_alloc_wr),
      .alloc_ok_o       (mshr_alloc_ok),
      .alloc_merge_o    (mshr_alloc_merge),
      .alloc_idx_o      (mshr_alloc_idx),
      .full_o           (mshr_full),
      .ar_valid_o       (mshr_ar_valid),
      .ar_ready_i       (mshr_ar_ready),
      .ar_addr_o        (mshr_ar_addr),
      .ar_idx_o         (mshr_ar_idx),
      .ar_ok_mask_i     (mshr_ar_mask),
      .beat_valid_i     (mshr_beat_valid),
      .beat_idx_i       (mshr_beat_idx),
      .beat_last_i      (mshr_beat_last),
      .fill_done_valid_o(mshr_fill_done),
      .fill_done_idx_o  (mshr_fill_idx),
      .rel_mask_i       (mshr_rel_mask),
      .valid_o          (mshr_valid),
      .addr_o           (mshr_addr),
      .way_o            (mshr_way),
      .age_o            (mshr_age),
      .state_o          (mshr_state),
      .port_o           (mshr_port),
      .id_o             (mshr_id),
      .mvalid_o         (mshr_mvalid),
      .mport_o          (mshr_mport),
      .mid_o            (mshr_mid),
      .is_wr_o          (mshr_is_wr)
  );

  // ---- 写回 --------------------------------------------------------------
  logic                     wb_push;
  logic                     wb_push_ready;
  logic [PA_W-1:0]          wb_push_addr;
  logic [L2_LSET_W-1:0]     wb_push_set;
  logic [L2_WAY_W-1:0]      wb_push_way;
  logic                     wb_push_bank;
  logic                     wb_push_bank_sel;
  logic [1:0]               wb_push_src;
  logic                     wb_rd_req_valid;
  logic                     wb_rd_req_ready;
  logic [L2_LSET_W-1:0]     wb_rd_set;
  logic [L2_WAY_W-1:0]      wb_rd_way;
  logic                     wb_rd_bank;
  logic                     wb_rd_data_valid;
  logic [511:0]             wb_rd_data;
  logic                     wb_busy;
  logic                     wb_err;
  logic                     evt_wb_dirty;
  logic                     wb_done_valid;
  logic                     wb_done_bank;
  logic [L2_LSET_W-1:0]     wb_done_set;
  logic [L2_WAY_W-1:0]      wb_done_way;
  logic [L2_MSHR-1:0]       mshr_wb_pend;

  // ---- 写通道 owner 仲裁（写回引擎 vs NC 旁路）--------------------------
  // 写通道同时只有一个事务在飞（AW 已发、B 未回期间只有 owner 能驱动 AW/W，
  // 另一方的 valid 被压住但不丢请求），因此 W beat 不会在两笔突发间交错。
  logic        wb_wr_valid, wb_wr_ready;
  logic [PA_W-1:0] wb_wr_addr;
  logic [3:0]  wb_wr_id;
  logic [7:0]  wb_wr_len;
  logic [3:0]  wb_wr_snoop;
  logic        wb_w_valid, wb_w_ready;
  logic [127:0] wb_w_data;
  logic [15:0] wb_w_strb;
  logic        wb_w_last;
  logic        wb_b_ready;
  logic        wr_inflight_q;
  logic        wr_own_nc_q;
  logic        wr_sel_nc;

  assign wr_sel_nc = wr_inflight_q ? wr_own_nc_q : nc_wr_valid;

  assign bus_wr_valid_o = wr_sel_nc ? nc_wr_valid : wb_wr_valid;
  assign bus_wr_addr_o  = wr_sel_nc ? nc_wr_addr  : wb_wr_addr;
  assign bus_wr_id_o    = ID_W'(wr_sel_nc ? nc_wr_id : wb_wr_id);
  assign bus_wr_len_o   = wr_sel_nc ? 8'd0        : wb_wr_len;
  assign bus_wr_snoop_o = wr_sel_nc ? ACE_AW_WRITE_UNIQUE : wb_wr_snoop;
  // AWLOCK 只给 NC 的独占写（非缓存 SC/AMO）；写回/CMO 永不锁定。
  assign bus_wr_lock_o  = wr_sel_nc && nc_wr_lock;

  assign bus_w_valid_o = wr_sel_nc ? nc_w_valid : wb_w_valid;
  assign bus_w_data_o  = wr_sel_nc ? nc_w_data  : wb_w_data;
  assign bus_w_strb_o  = wr_sel_nc ? nc_w_strb  : wb_w_strb;
  assign bus_w_last_o  = wr_sel_nc ? 1'b1       : wb_w_last;

  assign wb_wr_ready   = bus_wr_ready_i && !wr_sel_nc;
  assign wb_w_ready    = bus_w_ready_i  && !wr_sel_nc;
  assign nc_wr_ready   = bus_wr_ready_i &&  wr_sel_nc;
  assign nc_w_ready    = bus_w_ready_i  &&  wr_sel_nc;
  assign nc_b_ready    = wr_own_nc_q;

  // B 只回给当前 owner（另一方即使处于等 B 状态也收不到，避免误吞）
  assign bus_b_ready_o = wr_inflight_q ? (wr_own_nc_q ? nc_b_ready : wb_b_ready)
                                       : 1'b0;

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      wr_inflight_q <= 1'b0;
      wr_own_nc_q   <= 1'b0;
    end else begin
      if (bus_wr_valid_o && bus_wr_ready_i) begin
        wr_inflight_q <= 1'b1;
        wr_own_nc_q   <= wr_sel_nc;
      end else if (bus_b_valid_i && bus_b_ready_o) begin
        wr_inflight_q <= 1'b0;
      end
    end
  end

  openpif_l2_wb u_wb (
      .clk_i           (clk_i),
      .rst_n_i         (rst_n_i),
      .wb_valid_i      (wb_push),
      .wb_ready_o      (wb_push_ready),
      .wb_addr_i       (wb_push_addr),
      .wb_set_i        (wb_push_set),
      .wb_way_i        (wb_push_way),
      .wb_bank_i       (wb_push_bank),
      .wb_src_i        (wb_push_src),
      .rd_req_valid_o  (wb_rd_req_valid),
      .rd_req_ready_i  (wb_rd_req_ready),
      .rd_req_set_o    (wb_rd_set),
      .rd_req_way_o    (wb_rd_way),
      .rd_req_bank_o   (wb_rd_bank),
      .rd_data_valid_i (wb_rd_data_valid),
      .rd_data_i       (wb_rd_data),
      .wr_valid_o      (wb_wr_valid),
      .wr_ready_i      (wb_wr_ready),
      .wr_addr_o       (wb_wr_addr),
      .wr_id_o         (wb_wr_id),
      .wr_len_o        (wb_wr_len),
      .wr_snoop_o      (wb_wr_snoop),
      .w_valid_o       (wb_w_valid),
      .w_ready_i       (wb_w_ready),
      .w_data_o        (wb_w_data),
      .w_strb_o        (wb_w_strb),
      .w_last_o        (wb_w_last),
      .b_valid_i       (bus_b_valid_i),
      .b_ready_o       (wb_b_ready),
      .b_resp_i        (bus_b_resp_i),
      .b_id_i          (bus_b_id_lo),
      .wb_err_o        (wb_err),
      .busy_o          (wb_busy),
      .evt_wb_dirty_o  (evt_wb_dirty),
      .done_valid_o    (wb_done_valid),
      .done_bank_o     (wb_done_bank),
      .done_set_o      (wb_done_set),
      .done_way_o      (wb_done_way)
  );

  // ---- fill --------------------------------------------------------------
  logic                      fill_beat_valid;
  logic [127:0]              fill_beat_data;
  logic                      fill_beat_last;
  logic [1:0]                fill_beat_idx;
  logic                      fill_beat_err;   // 本笔 refill 出现过错误响应（不落阵列）
  logic                      fill_tgt_bank;
  logic [L2_LSET_W-1:0]      fill_tgt_set;
  logic [L2_WAY_W-1:0]       fill_tgt_way;
  logic [1:0]                fill_wr_en;
  logic [1:0][L2_LSET_W-1:0] fill_wr_set;
  logic [1:0][L2_WAY_W-1:0]  fill_wr_way;
  logic [1:0][511:0]         fill_wr_data;
  logic [1:0][63:0]          fill_wr_strb;
  logic                      fill_line_done;
  logic [L2_LSET_W-1:0]      fill_done_set;
  logic                      fill_done_bank;

  /* verilator lint_off PINCONNECTEMPTY */
  openpif_l2_fill u_fill (
      .clk_i        (clk_i),
      .rst_n_i      (rst_n_i),
      .beat_valid_i (fill_beat_valid),
      .beat_data_i  (fill_beat_data),
      .beat_last_i  (fill_beat_last),
      .beat_idx_i   (fill_beat_idx),
      .beat_err_i   (fill_beat_err),
      .tgt_bank_i   (fill_tgt_bank),
      .tgt_set_i    (fill_tgt_set),
      .tgt_way_i    (fill_tgt_way),
      .wr_en_o      (fill_wr_en),
      .wr_set_o     (fill_wr_set),
      .wr_way_o     (fill_wr_way),
      .wr_data_o    (fill_wr_data),
      .wr_strb_o    (fill_wr_strb),
      .beat_ack_o   (),
      .line_done_o  (fill_line_done),
      .done_set_o   (fill_done_set),
      .done_bank_o  (fill_done_bank)
  );
  /* verilator lint_on PINCONNECTEMPTY */

  // ---- 预取 --------------------------------------------------------------
  /* verilator lint_off PINCONNECTEMPTY */
  openpif_l2_prefetch u_prefetch (
      .clk_i            (clk_i),
      .rst_n_i          (rst_n_i),
      .pf_en_i          (pf_en_i),
      .miss_valid_i     (pf_miss_pulse),
      .miss_addr_i      (mshr_alloc_addr),
      .pf_valid_o       (pf_valid),
      .pf_ready_i       (src_ready[3]),
      .pf_addr_o        (pf_addr),
      .dem_hit_valid_i  (evt_hit_o),
      .dem_hit_addr_i   (slot_addr[0]),
      .useful_o         (pf_useful),
      .busy_o           ()
  );
  /* verilator lint_on PINCONNECTEMPTY */

  assign evt_pf_useful_o = pf_useful;

  // 行级 CMO 判定的输入（cmp 拍上下文）
  // DC 要求「先声明后使用」（VER-956）：以下信号在本文件后面才被声明，前置到使用之前（仅搬声明）。
  logic [1:0][1:0] cmo_subop;
  logic [1:0][1:0] cmo_st_in;
  logic [1:0]      cmo_dirty;
  logic [1:0][31:0]          c_wstrb;
  logic [1:0][1:0]           c_state_in;   // CMO 当前行状态
  logic [1:0]                c_dirty;
  logic [L2_MSHR-1:0]         mshr_err_q;
  logic [1:0] rel_now;
  logic [1:0] scan_need_wr;
  logic [1:0] scan_need_wb;
  logic [1:0] cmo_bcast;
  always_comb begin
    for (int b = 0; b < 2; b++) begin
      cmo_subop[b] = c_wstrb[b][1:0];
      cmo_st_in[b] = c_state_in[b];
      cmo_dirty[b] = c_dirty[b];
    end
  end

  // ---- 行级 CMO 判定（每 bank 一份，组合）--------------------------------
  logic [1:0][1:0] cmo_st_out;
  logic [1:0]      cmo_wb_need;
  logic [1:0]      cmo_hit;

  generate
    for (gb = 0; gb < 2; gb++) begin : g_cmo
      openpif_l2_cmo u_cmo (
          .subop_i   (cmo_subop[gb]),
          .state_i   (cmo_st_in[gb]),
          .dirty_i   (cmo_dirty[gb]),
          .state_o   (cmo_st_out[gb]),
          .wb_need_o (cmo_wb_need[gb]),
          .is_hit_o  (cmo_hit[gb])
      );
    end
  endgenerate

  // =========================================================================
  // 4. 每 bank 请求引擎
  // =========================================================================
  typedef enum logic [3:0] {
    B_IDLE   = 4'd0,
    B_TAG    = 4'd1,
    B_RETAG  = 4'd2,
    B_RD     = 4'd3,
    B_FMT    = 4'd4,
    B_RESP   = 4'd5,
    B_WMERGE = 4'd6,
    B_CMO    = 4'd7,
    B_CMOWAIT= 4'd8,
    B_CMOWR  = 4'd9,
    B_SCAN   = 4'd10,
    B_PENDW  = 4'd11,
    B_MRSP   = 4'd12,
    B_RESP_X = 4'd13,
    B_CMOWAIT2 = 4'd14
  } bst_e;

  bst_e                 bst_q [1:0];
  logic [1:0]           fmt_dly_q;
  logic [1:0][1:0]      scan_phase_q;

  // 请求上下文
  logic [1:0][2:0]           c_op;
  logic [1:0][PA_W-1:0]      c_addr;
  logic [1:0][1:0]           c_port;
  logic [1:0][3:0]           c_id;
  logic [1:0][255:0]         c_wdata;
  logic [1:0][L2_MSHR_W-1:0] c_midx;
  logic [1:0]                c_hit;
  logic [1:0][L2_WAY_W-1:0]  c_way;
  logic [1:0][511:0]         c_line;       // 读出的整行（合并/响应源）
  logic [1:0][511:0]         c_merge;      // 合并后的整行
  logic [1:0][63:0]          c_merge_strb;
  logic [1:0]                c_two;        // MRSP：是否还有合并等待者
  logic [1:0]                c_from_miss;
  logic [1:0]                second_sent_q;
  logic [1:0][L2_WAYS*8-1:0] scan_states;
  logic [1:0][L2_WAYS*L2_TAG_W-1:0] scan_tags;
  logic [1:0][L2_TAG_W-1:0]  cmo_tag;
  logic [1:0][4:0]           c_age;
  logic [1:0][1:0]           c_ciu_state;

  // 响应寄存器
  logic [1:0]                rsp_vld;
  logic [1:0][511:0]         rsp_data;
  logic [1:0][1:0]           rsp_port;
  logic [1:0]                rsp_err;
  logic [1:0][3:0]           rsp_id;
  logic [1:0][1:0]           rsp_state;
  logic [1:0]                rsp_gnt_l1d;
  logic [1:0]                rsp_gnt_l1i;
  logic [1:0]                rsp_gnt_ciu;
  logic [1:0]                rsp_fire;

  // 扫描 / 初始化
  logic [1:0][L2_LSET_W-1:0] scan_set;
  logic [1:0][L2_WAY_W-1:0]  scan_way;
  // 整表 CMO 必须覆盖两个 bank（每个 bank 各自 512 组 × 16 路）；由收到 CMO_SETWAY
  // 的 bank 作 owner 负责回响应，另一个 bank 在空闲时并行扫描（M-10）。
  // （scan_pending_q 声明已前置到 u_arb 实例之前 —— 首用在 scan_busy_i 实口。）
  logic                      scan_owner_q;
  logic [1:0]                scan_subop_q;   // I-594：整表扫描子操作（0=clean 1=flush 2=inval）
  logic [1:0]                scan_resume_q;  // I-594：让位窗口标记（B_IDLE 一拍后续扫）
  logic [1:0]                scan_resume_hold_q; // I-594：让位后首拍再等一拍，让 grant 落槽
  // I-594：owner 的完成响应上下文 —— 让位窗口里处理的普通请求会改写 c_port/c_id，
  //   phase3 的 CIU 响应必须用扫描受理时锁存的 port/id，否则完成响应送错口（挂死）。
  logic [1:0][1:0]           scan_rsp_port_q;
  logic [1:0][3:0]           scan_rsp_id_q;
  logic [1:0][L2_LSET_W-1:0] init_set;
  logic [1:0][L2_WAY_W-1:0]  init_way;
  logic [1:0]                init_done_b;
  logic [1:0]                init_done_eff;   // 扫描完成或静态 strap 旁路（组合有效判据）
  // LB-01/LB-03：INIT 旁路窗口标记（见 §8 输出段的 assign l2_bp）。
  logic                      l2_bp;
  logic [1:0]                init_wr_req;
  logic [1:0]                init_wr_gnt;
  logic [1:0]                init_skip_set;   // 该组已被真实写占用：扫描整组跳过
  // INIT 扫描的"真实流量"保护（I-144）：每个 bank 记录哪些组已经被真实写建立过。
  //   背景扫描靠盲写 INVALID 清理上电垃圾，但它原本无条件走遍所有 (set,way) ——
  //   真实流量在扫描指针**后面**建立的行（含 L1D clean-all / victim 写回刚合并进来
  //   的脏行）会被抹掉；脏行只存在于 L2 时就是永久数据丢失。
  //   实测（m3_xt）：clean-all 把 0x8000_0500 的脏行合并进 L2 后（cycle 356..386），
  //   扫描指针在 cycle 391 把该行清零，随后 prefetch 以 AXI 旧值整行覆盖，L1I 冷
  //   回填读到 0 ⇒ fence.i 首触可见性丢失。这里让扫描跳过已承载真实写的组。
  logic [1:0][511:0]         set_touched_q;

  // 读口
  logic [1:0]                fsm_rd_req;
  logic [1:0]                fsm_rd_vld;
  logic [1:0]                rd_vld_q [1:0];
  logic [1:0]                rd_own_q [1:0];
  // 写口 / tag 写口
  logic [1:0]                merge_wr_req;
  logic [1:0]                merge_wr_gnt;
  logic [1:0]                fsm_tag_req;
  logic [1:0]                fsm_tag_gnt;
  logic [1:0][L2_LSET_W-1:0] fsm_tag_set;
  logic [1:0][L2_WAY_W-1:0]  fsm_tag_way;
  logic [1:0][L2_TAG_W-1:0]  fsm_tag_tag;
  logic [1:0][7:0]           fsm_tag_state;

  // fill 完成 → tag/state 写入
  logic [1:0]                fill_tag_req;
  logic [1:0][L2_LSET_W-1:0] fill_tag_set;
  logic [1:0][L2_WAY_W-1:0]  fill_tag_way;
  logic [1:0][L2_TAG_W-1:0]  fill_tag_tag;
  logic [1:0][7:0]           fill_tag_state;

  // 组合判定（cmp 拍）
  logic [1:0]                dec_is_rd;
  logic [1:0]                dec_is_wr;
  logic [1:0]                dec_is_cmo;
  logic [1:0]                dec_is_scan;
  logic [1:0]                dec_rd_issue;
  logic [1:0]                cmp_req;      // cmp 结果对应「本笔请求」（bank 停在 B_TAG）
  logic [1:0]                wr_hazard;
  logic [1:0]                mrsp_found;
  logic [1:0][L2_MSHR_W-1:0] mrsp_idx;
  // T-06：同址在飞 / DONE 项搜索的平衡树节点
  logic [1:0][L2_MSHR-1:0]   whz_l;
  logic [1:0][L2_MSHR-1:0]   mrsp_l;
  logic [1:0][L2_MSHR/2-1:0]              mr1_f;
  logic [1:0][L2_MSHR/2-1:0][L2_MSHR_W-1:0] mr1_i;
  logic [1:0][L2_MSHR/4-1:0]              mr2_f;
  logic [1:0][L2_MSHR/4-1:0][L2_MSHR_W-1:0] mr2_i;
  logic [1:0][L2_MSHR/8-1:0]              mr3_f;
  logic [1:0][L2_MSHR/8-1:0][L2_MSHR_W-1:0] mr3_i;
  logic [1:0][L2_MSHR/16-1:0]             mr4_f;
  logic [1:0][L2_MSHR/16-1:0][L2_MSHR_W-1:0] mr4_i;
  logic [1:0]                             mr5_f;
  logic [1:0][L2_MSHR_W-1:0]              mr5_i;

  // ---- cmp 拍判定 --------------------------------------------------------
  // `cmp_valid` 只说明「4 拍前的那次 tag 读比对完了」，并不说明它就是本笔请求的
  // 比对：B_RETAG 与 B_TAG 各发一次读、B_SCAN 每个组也发一次读，它们的 cmp 会在
  // 之后的某一拍落下来。只有 bank 仍停在 B_TAG 等这一拍时，cmp 才代表当前请求
  // （c_op/c_addr）。不过滤就会用陈旧的 c_op/c_addr 误判 miss：整表 CMO 扫描的
  // 第一个组比对（tag=0，必然 miss）会被当成上一笔请求的 miss 去分配 MSHR，
  // 写类请求留下 is_wr=1 的项（`mrsp_found` 排除 is_wr、且没有任何 bank 在
  // B_PENDW 认领）→ 永久孤儿（I-27）。
  always_comb begin
    for (int b = 0; b < 2; b++) begin
      cmp_req[b] = cmp_valid[b] && (bst_q[b] == B_TAG);
    end
  end

  always_comb begin
    for (int b = 0; b < 2; b++) begin
      dec_is_rd[b]   = (c_op[b] == L2_OP_RD);
      dec_is_wr[b]   = (c_op[b] == L2_OP_WR) || (c_op[b] == L2_OP_PROBE_RSP);
      dec_is_cmo[b]  = (c_op[b] == L2_OP_CMO_ADDR);
      dec_is_scan[b] = (c_op[b] == L2_OP_CMO_SETWAY);
      // 写命中前必须确认同址没有在飞 MSHR（顺序：等 fill 完成后再写）
      // 同址在飞检测：按位与后做**归约 OR**（DC 生成平衡树，不是 32 级串行链）
      for (int i = 0; i < L2_MSHR; i++) begin
        whz_l[b][i] = mshr_valid[i] &&
                      (mshr_addr[i][PA_W-1:BLK_W] == c_addr[b][PA_W-1:BLK_W]);
      end
      wr_hazard[b] = |whz_l[b];
      // 命中且需要整行数据（读 / 写合并 / snoop）
      dec_rd_issue[b] = cmp_req[b] && cmp_hit[b] && !cmp_uncorr[b] &&
                        (dec_is_rd[b] || (dec_is_wr[b] && !wr_hazard[b]));
      // DONE 项（本 bank）供 miss 响应。`is_wr` 项被排除：写 miss 的合并数据只在
      // 分配它的 bank 的上下文里（c_wdata），别的 bank 无法重放该响应；因此写项
      // 必须由分配它的 bank 自己走完 B_PENDW→B_RD→B_WMERGE→B_RESP 后释放。这条
      // 依赖由 `mshr_orphan` 断言兜底（见 §9 SIM 断言）：写项停在 DONE 而没有
      // bank 认领即为 bug（I-27 的根因是扫描的 tag 比对误分配，已在 cmp_req 修掉）。
      // T-06：32 深度串行扫描 → 5 级平衡树（低位索引优先，与「降序 + 后赋值生效」等价）
      for (int i = 0; i < L2_MSHR; i++) begin
        mrsp_l[b][i] = mshr_valid[i] && (mshr_state[i] == L2_MSHR_DONE) &&
                       (mshr_addr[i][BLK_W] == b[0]) && !mshr_is_wr[i];
      end
      for (int i = 0; i < L2_MSHR/2; i++) begin
        mr1_f[b][i] = mrsp_l[b][2*i] | mrsp_l[b][2*i+1];
        mr1_i[b][i] = mrsp_l[b][2*i] ? L2_MSHR_W'(2*i) : L2_MSHR_W'(2*i+1);
      end
      for (int i = 0; i < L2_MSHR/4; i++) begin
        mr2_f[b][i] = mr1_f[b][2*i] | mr1_f[b][2*i+1];
        mr2_i[b][i] = mr1_f[b][2*i] ? mr1_i[b][2*i] : mr1_i[b][2*i+1];
      end
      for (int i = 0; i < L2_MSHR/8; i++) begin
        mr3_f[b][i] = mr2_f[b][2*i] | mr2_f[b][2*i+1];
        mr3_i[b][i] = mr2_f[b][2*i] ? mr2_i[b][2*i] : mr2_i[b][2*i+1];
      end
      for (int i = 0; i < L2_MSHR/16; i++) begin
        mr4_f[b][i] = mr3_f[b][2*i] | mr3_f[b][2*i+1];
        mr4_i[b][i] = mr3_f[b][2*i] ? mr3_i[b][2*i] : mr3_i[b][2*i+1];
      end
      mr5_f[b] = mr4_f[b][0] | mr4_f[b][1];
      mr5_i[b] = mr4_f[b][0] ? mr4_i[b][0] : mr4_i[b][1];
      mrsp_found[b] = mr5_f[b];
      mrsp_idx[b]   = mr5_i[b];
    end
  end

  // ---- tag 读请求：IDLE 接受槽位、RETAG 重试、SCAN 扫描 ------------------
  // bank_ready 决定 L0 仲裁能否把新请求装进本 bank 的槽位寄存器。槽位只有 1 级，
  // 且只能由「下一拍仍处于 B_IDLE」的 bank 消费，因此除「bank 空闲」外还必须
  // 排除三种下一拍会离开 B_IDLE 的情形：槽位里已有待消费请求、有待交付的 miss
  // 响应（mrsp_found → B_MRSP）、有待启动的整表扫描。否则握手已经完成
  // （源看到 ready=1）的请求会在槽位寄存器里被静默丢弃 —— L1I/L1D 永久等填充。
  always_comb begin
    tag_req_valid = 2'b00;
    tag_req_set   = '0;
    tag_req_tag   = '0;
    bank_ready    = 2'b00;
    for (int b = 0; b < 2; b++) begin
      // 扫描未完成期间该 bank 原则上不受理新请求（整表 CMO 需要覆盖两个 bank）；
      // I-594：每 8 组让位一拍（scan_resume_q）—— 让位拍的 B_IDLE 消费挂起的
      //   槽位/miss 响应（见 B_IDLE 优先级），否则上万拍的 scan 会把 L1D refill
      //   饿到 LQ replay 看门狗超时（m3_cmo 实测 $stop）。
      //   **fire 拍除外**：hold=1 的那一拍 FSM 下拍就回 B_SCAN，本拍受理的
      //   grant 会落空（"slot lost"）—— ready 必须排除 fire 拍（T4/核级实测）。
      bank_ready[b] = (bst_q[b] == B_IDLE) &&
                      (!scan_pending_q[b] ||
                       (scan_resume_q[b] && !scan_resume_hold_q[b])) &&
                      !slot_valid[b] && !mrsp_found[b];
      unique case (bst_q[b])
        B_IDLE: begin
          if (slot_valid[b]) begin
            tag_req_valid[b] = 1'b1;
            tag_req_set[b]   = lset_of(slot_addr[b]);
            tag_req_tag[b]   = tag_of(slot_addr[b]);
          end
        end
        B_RETAG: begin
          tag_req_valid[b] = 1'b1;
          tag_req_set[b]   = lset_of(c_addr[b]);
          tag_req_tag[b]   = tag_of(c_addr[b]);
        end
        B_SCAN: begin
          if (scan_phase_q[b] == 2'd0) begin
            tag_req_valid[b] = 1'b1;
            tag_req_set[b]   = scan_set[b];
            tag_req_tag[b]   = '0;
          end
        end
        default: ;
      endcase
    end
  end

  // ---- 数据读口仲裁：wb > FSM -------------------------------------------
  // I-594：wb 的数据读与 bank FSM 的数据读共用每 bank 一条读管线（2 拍深，
  //   owner 逐拍随 vld 移位）。scan 让位窗口里「wb 写回读 + refill 处理读」会
  //   同口相邻：后发的 FSM 读把 owner 位压成 0，wb 的 rd_data_valid 被冒名顶替
  //   （WB_WAIT 永久挂死；m3_cmo 核级实测）。因此 wb 读发起后 2 拍（读管线
  //   深度）内冻结 FSM 读 —— WB_WAIT 期间同样冻结，代价 ≤2 拍/bank。
  logic [1:0] wb_rd_win_q;
  logic       wb_rd_inflight;
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      wb_rd_win_q <= 2'b00;
    end else begin
      wb_rd_win_q <= {wb_rd_win_q[0],
                      wb_rd_req_valid && wb_rd_req_ready};
    end
  end
  assign wb_rd_inflight = (wb_rd_win_q != 2'b00) || (u_wb.st_q == 3'd2); // 2=WB_WAIT
  always_comb begin
    dat_rd_en       = 2'b00;
    dat_rd_set      = '0;
    dat_rd_way      = '0;
    wb_rd_req_ready = 1'b0;
    for (int b = 0; b < 2; b++) begin
      if (wb_rd_req_valid && (wb_rd_bank == b[0])) begin
        dat_rd_en[b]    = 1'b1;
        dat_rd_set[b]   = wb_rd_set;
        dat_rd_way[b]   = wb_rd_way;
        wb_rd_req_ready = 1'b1;
      end else if (fsm_rd_req[b] && !wb_rd_inflight) begin
        dat_rd_en[b]  = 1'b1;
        dat_rd_set[b] = lset_of(c_addr[b]);
        // cmp 拍发起的读必须用本次比较出的路号：c_way 此刻还是上一笔请求的残留值，
        // 若用它读，B_RD 会把错误路的数据当成命中数据返回（B-21）。
        dat_rd_way[b] = dec_rd_issue[b] ? cmp_way[b] : c_way[b];
      end
    end
  end

  // 读数据 2 拍后有效；owner 0 = FSM，1 = wb。
  // I-594：owner 跟随必须与 vld **同构移位**（idle 拍 {own[0],0}，不是复制
  //   {own[0],own[0]}）—— 复制会让「wb 读后紧跟 bank FSM 读」的两笔在途读共享
  //   同一 owner 位，后发的 FSM 读把 wb 的数据判给 FSM（wb 从此等不到
  //   rd_data_valid，WB_WAIT 永久挂死；m3_cmo 核级实测）。复制在单读场合等价，
  //   两读在途（scan 让位窗口内 wb 写回读 + refill 处理读同口相邻）必错。
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      for (int b = 0; b < 2; b++) begin
        rd_vld_q[b] <= 2'b00;
        rd_own_q[b] <= 2'b00;
      end
    end else begin
      for (int b = 0; b < 2; b++) begin
        rd_vld_q[b] <= {rd_vld_q[b][0], dat_rd_en[b]};
        if (dat_rd_en[b]) begin
          rd_own_q[b] <= {rd_own_q[b][0],
                          (wb_rd_req_valid && (wb_rd_bank == b[0])) ? 1'b1 : 1'b0};
        end else begin
          rd_own_q[b] <= {rd_own_q[b][0], 1'b0};
        end
      end
    end
  end

  always_comb begin
    wb_rd_data_valid = 1'b0;
    wb_rd_data       = '0;
    fsm_rd_vld       = 2'b00;
    for (int b = 0; b < 2; b++) begin
      if (rd_vld_q[b][1] && (rd_own_q[b][1] == 1'b1) && (wb_rd_bank == b[0])) begin
        wb_rd_data_valid = 1'b1;
        wb_rd_data       = dat_rd_data[b];
      end
      if (rd_vld_q[b][1] && (rd_own_q[b][1] == 1'b0)) begin
        fsm_rd_vld[b] = 1'b1;
      end
    end
  end

  // ---- 数据写口：fill > FSM merge ---------------------------------------
  always_comb begin
    dat_wr_en    = 2'b00;
    dat_wr_set   = '0;
    dat_wr_way   = '0;
    dat_wr_data  = '0;
    dat_wr_strb  = '0;
    merge_wr_gnt = 2'b00;
    for (int b = 0; b < 2; b++) begin
      if (fill_wr_en[b]) begin
        dat_wr_en[b]   = 1'b1;
        dat_wr_set[b]  = fill_wr_set[b];
        dat_wr_way[b]  = fill_wr_way[b];
        dat_wr_data[b] = fill_wr_data[b];
        dat_wr_strb[b] = fill_wr_strb[b];
      end else if (merge_wr_req[b]) begin
        dat_wr_en[b]    = 1'b1;
        dat_wr_set[b]   = lset_of(c_addr[b]);
        dat_wr_way[b]   = c_way[b];
        dat_wr_data[b]  = c_merge[b];
        dat_wr_strb[b]  = c_merge_strb[b];
        merge_wr_gnt[b] = 1'b1;
      end
    end
  end

  // ---- tag 写口：fill > FSM > INIT --------------------------------------
  always_comb begin
    tag_wr_en    = 2'b00;
    tag_wr_set   = '0;
    tag_wr_way   = '0;
    tag_wr_tag   = '0;
    tag_wr_state = '0;
    fsm_tag_gnt  = 2'b00;
    init_wr_gnt  = 2'b00;
    for (int b = 0; b < 2; b++) begin
      if (fill_tag_req[b]) begin
        tag_wr_en[b]    = 1'b1;
        tag_wr_set[b]   = fill_tag_set[b];
        tag_wr_way[b]   = fill_tag_way[b];
        tag_wr_tag[b]   = fill_tag_tag[b];
        tag_wr_state[b] = fill_tag_state[b];
      end else if (fsm_tag_req[b]) begin
        tag_wr_en[b]    = 1'b1;
        tag_wr_set[b]   = fsm_tag_set[b];
        tag_wr_way[b]   = fsm_tag_way[b];
        tag_wr_tag[b]   = fsm_tag_tag[b];
        tag_wr_state[b] = fsm_tag_state[b];
        fsm_tag_gnt[b]  = 1'b1;
      end else if (init_wr_req[b] && !l2_bp) begin
        // LB-01：tag 写口的最低优先级让给请求引擎；l2_bp 置起的窗口里本拍
        //   不取 INIT 项（init_wr_gnt=0 ⇒ 扫描指针停在本 (set,way)）。
        tag_wr_en[b]    = 1'b1;
        tag_wr_set[b]   = init_set[b];
        tag_wr_way[b]   = init_way[b];
        tag_wr_tag[b]   = '0;
        tag_wr_state[b] = {5'd0, 1'b0, L2_ST_I};
        init_wr_gnt[b]  = 1'b1;
      end
    end
  end

  // ---- INIT 计数器（后台无效化；跳过有在飞 MSHR 的 set）-----------------
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      for (int b = 0; b < 2; b++) begin
        init_set[b]    <= '0;
        init_way[b]    <= '0;
        init_done_b[b] <= INIT_DISABLE;  // 常量复位；动态 strap 不进异步复位值
        set_touched_q[b] <= '0;
      end
    end else begin
      for (int b = 0; b < 2; b++) begin
        // "组已被真实写占用"：整组跳过（一个脉冲推进到下一组）
        if (init_skip_set[b]) begin
          init_way[b] <= '0;
          if (init_set[b] == L2_LSET_W'(512 - 1)) begin
            init_done_b[b] <= 1'b1;
          end else begin
            init_set[b] <= init_set[b] + L2_LSET_W'(1);
          end
        end else if (!init_done_b[b] && init_wr_gnt[b]) begin
          if (init_way[b] == L2_WAY_W'(L2_WAYS - 1)) begin
            init_way[b] <= '0;
            if (init_set[b] == L2_LSET_W'(512 - 1)) begin
              init_done_b[b] <= 1'b1;
            end else begin
              init_set[b] <= init_set[b] + L2_LSET_W'(1);
            end
          end else begin
            init_way[b] <= init_way[b] + L2_WAY_W'(1);
          end
        end
        // 真实写（fill / merge / scrub 落到数据阵列）⇒ 该组归真实流量所有
        if (dat_wr_en[b] && (dat_wr_strb[b] != '0)) begin
          set_touched_q[b][dat_wr_set[b]] <= 1'b1;
        end
      end
    end
  end

  always_comb begin
    for (int b = 0; b < 2; b++) begin
      // 有效完成 = 扫描完成 或 静态 strap 旁路（INIT_DISABLE 已折进复位值）。
      // init_disable_i 按 spec 是复位前稳定的 strap；不进异步复位值，避免
      // DC 不能表示动态 async load（推断成 latch / 无 AR/AS 的 FF）。
      init_done_eff[b] = init_done_b[b] | init_disable_i;
      // 已被真实写建立过的组：整组跳过（不清、不覆盖），指针同拍前进
      init_skip_set[b] = !init_done_eff[b] && set_touched_q[b][init_set[b]];
      init_wr_req[b]   = !init_done_eff[b] && !init_skip_set[b];
      // 该 set 有在飞 MSHR 时让路（避免覆盖刚分配的行）
      for (int i = 0; i < L2_MSHR; i++) begin
        if (mshr_valid[i] && (mshr_addr[i][BLK_W] == b[0]) &&
            (lset_of(mshr_addr[i]) == init_set[b])) begin
          init_wr_req[b] = 1'b0;
        end
      end
    end
  end

  // =========================================================================
  // 5. 每 bank 主状态机
  // =========================================================================
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      for (int b = 0; b < 2; b++) begin
        bst_q[b]       <= B_IDLE;
        fmt_dly_q[b]   <= 1'b0;
        scan_phase_q[b]<= 2'd0;
        c_op[b]        <= '0;
        c_addr[b]      <= '0;
        c_port[b]      <= '0;
        c_id[b]        <= '0;
        c_wdata[b]     <= '0;
        c_wstrb[b]     <= '0;
        c_midx[b]      <= '0;
        c_hit[b]       <= 1'b0;
        c_way[b]       <= '0;
        c_line[b]      <= '0;
        c_merge[b]     <= '0;
        c_merge_strb[b]<= '0;
        c_state_in[b]  <= L2_ST_I;
        c_dirty[b]     <= 1'b0;
        rsp_vld[b]     <= 1'b0;
        rsp_data[b]    <= '0;
        rsp_port[b]    <= '0;
        rsp_err[b]     <= 1'b0;
        rsp_id[b]      <= '0;
        rsp_state[b]   <= L2_ST_I;
        scan_set[b]    <= '0;
        scan_way[b]    <= '0;
      end
      scan_pending_q <= 2'b00;
      scan_owner_q   <= 1'b0;
      scan_subop_q   <= 2'd1;
      scan_resume_q  <= 2'b00;
      scan_resume_hold_q <= 2'b00;
      scan_rsp_port_q <= '0;
      scan_rsp_id_q   <= '0;
    end else begin
      for (int b = 0; b < 2; b++) begin
        unique case (bst_q[b])
          B_IDLE: begin
            fmt_dly_q[b] <= 1'b0;
            // 优先级（I-594 改）：槽位请求 > miss 响应交付 > 扫描续跑/启动。
            // 整表 scan 每 8 组让位一拍（scan_resume_q），期间的槽位/响应必须
            // 先被消费，否则 refill 在 scan 窗口内饿死（m3_cmo 的 LQ replay
            // 看门狗 8K 拍实测触发）。
            if (slot_valid[b]) begin
              c_op[b]        <= slot_op[b];
              c_addr[b]      <= slot_addr[b];
              c_port[b]      <= slot_port[b];
              c_id[b]        <= slot_id[b];
              c_wdata[b]     <= slot_wdata[b];
              c_wstrb[b]     <= slot_wstrb[b];
              c_ciu_state[b] <= slot_ciu_state[b];
              bst_q[b]       <= B_TAG;
            end else if (mrsp_found[b]) begin
              c_midx[b]      <= mrsp_idx[b];
              c_addr[b]      <= mshr_addr[mrsp_idx[b]];
              c_way[b]       <= mshr_way[mrsp_idx[b]];
              c_port[b]      <= mshr_port[mrsp_idx[b]];
              c_id[b]        <= mshr_id[mrsp_idx[b]];
              bst_q[b]       <= B_MRSP;
            end else if (scan_pending_q[b]) begin
              if (scan_resume_q[b]) begin
                // 续跑：set/way/phase 原样保留（从让位点继续）。让位后**首拍再
                //   停一拍**（hold）：让位拍 bank_ready=1 时 arb 的 grant 要到
                //   下一拍才落进槽位 —— 直接续跑会把已受理的请求丢掉
                //   （"slot lost" 断言，T4 实测）。
                if (scan_resume_hold_q[b]) begin
                  scan_resume_hold_q[b] <= 1'b0;
                  scan_resume_q[b]      <= 1'b0;
                  bst_q[b]              <= B_SCAN;
                end else begin
                  scan_resume_hold_q[b] <= 1'b1;
                  // bst 保持 B_IDLE（bank_ready=1，等让位拍的 grant 落槽）
                end
              end else begin
                // 全新启动（另一 bank 被 owner 唤醒 / owner 从 B_TAG 进入）
                scan_set[b]     <= '0;
                scan_way[b]     <= '0;
                scan_phase_q[b] <= 2'd0;
                bst_q[b] <= B_SCAN;
              end
            end
          end
          B_RETAG: bst_q[b] <= B_TAG;
          B_TAG: begin
            if (cmp_req[b]) begin
              c_hit[b]    <= cmp_hit[b];
              c_way[b]    <= cmp_way[b];
              c_age[b]    <= cmp_states[b][cmp_way[b]*8 + 3 +: 5];
              c_line[b]   <= '0;
              if (dec_is_scan[b] && !l2_bp) begin
                // LB-01：扫描启动要等 INIT 旁路窗口让出 —— 否则 INIT 扫描会被
                //   真实流量排干后立刻续跑，把 8192 拍的后台清理无限期推迟。
                //   整表 CMO：两个 bank 的阵列都要扫（本 bank 是 owner，负责回响应）
                scan_pending_q <= 2'b11;
                scan_owner_q   <= b[0];
                // I-594：子操作随请求锁存（另一 bank 不经过槽位，从这里统一取）
                scan_subop_q   <= c_wstrb[b][1:0];
                // I-594：完成响应上下文锁存（让位窗口的普通请求会改写 c_port/c_id）
                scan_rsp_port_q[b] <= c_port[b];
                scan_rsp_id_q[b]   <= c_id[b];
                scan_set[b]     <= '0;
                scan_way[b]     <= '0;
                scan_phase_q[b] <= 2'd0;
                bst_q[b]        <= B_SCAN;
              end else if (dec_is_cmo[b]) begin
                c_state_in[b] <= cmp_hit[b] ? cmp_states[b][cmp_way[b]*8 +: 2]
                                            : L2_ST_I;
                c_dirty[b]    <= cmp_hit[b] ? cmp_states[b][cmp_way[b]*8 + 2]
                                            : 1'b0;
                cmo_tag[b]    <= cmp_tags[b][cmp_way[b]*L2_TAG_W +: L2_TAG_W];
                bst_q[b]      <= B_CMO;
              end else if (cmp_hit[b] && dec_is_wr[b] && !wr_hazard[b]) begin
                bst_q[b] <= B_RD;    // 读整行后合并
              end else if (cmp_hit[b] && dec_is_rd[b] && !cmp_uncorr[b]) begin
                bst_q[b] <= B_RD;
              end else if (cmp_hit[b] && cmp_uncorr[b]) begin
                // 2 bit 错误：行无效 + 报错响应
                bst_q[b]    <= B_RESP_X;
              end else if (cmp_hit[b] && dec_is_wr[b] && wr_hazard[b]) begin
                // 同址 fill 未完成：必须重新发 tag 读（B_RETAG），B_TAG 自身不发读
                bst_q[b] <= B_RETAG;
              end else if (!cmp_hit[b]) begin
                // miss：分配/合并 MSHR（victim 脏行需先拿到写回槽）
                // 分配口只有一个：两 bank 同拍 miss 时只有 alloc_bank 那一路可以前进，
                // 另一路回 B_RETAG 重试（M-10）。写回槽条件已折进 `mshr_alloc`
                // （I-86）：本拍没被选中（含 wb 满）就不分配，避免孤儿 MSHR。
                if (mshr_alloc_ok && (alloc_bank == b[0])) begin
                  c_midx[b] <= mshr_alloc_idx;
                  // 数据要读回被填入的 victim 路。**同址合并项**（已有 MSHR 在飞）
                  // 的填充目标是该 MSHR 登记的路号，不是本拍重新选的 victim
                  // —— 用 victim_way 会把合并写落到另一条行上。
                  c_way[b]  <= mshr_alloc_merge ? mshr_way[mshr_alloc_idx]
                                                : victim_way[b];
                  // 读/写 miss 都停在 B_PENDW 等 fill 完成，随后重读阵列再响应
                  // （读 miss 若直接回 B_IDLE，CPU 侧将永远等不到响应）
                  bst_q[b]  <= B_PENDW;
                end else begin
                  bst_q[b] <= B_RETAG;
                end
              end else begin
                bst_q[b] <= B_RETAG;
              end
            end
          end
          B_RD: begin
            if (fsm_rd_vld[b]) begin
              c_line[b]  <= dat_rd_data[b];
              c_merge[b] <= l2_merge_line(dat_rd_data[b], c_wdata[b],
                                          c_wstrb[b], c_addr[b][5]);
              c_merge_strb[b] <= l2_merge_strb(c_wstrb[b], c_addr[b][5]);
              // 读命中：FMT/RESP 对齐到默认第 10 拍；写命中先做合并写
              bst_q[b] <= dec_is_wr[b] ? B_WMERGE : B_FMT;
            end
          end
          B_FMT: begin
            if (!fmt_dly_q[b]) begin
              fmt_dly_q[b] <= 1'b1;
            end else begin
              rsp_vld[b]   <= 1'b1;
              rsp_data[b]  <= c_line[b];
              rsp_port[b]  <= c_port[b];
              rsp_id[b]    <= c_id[b];
              // miss 且总线读失败时不建立行，响应带错误（l2_bus.md §10）
              rsp_err[b]   <= c_from_miss[b] && mshr_err_q[c_midx[b]];
              rsp_state[b] <= L2_ST_E;
              c_two[b]     <= 1'b0;
              bst_q[b]     <= B_RESP;
            end
          end
          B_RESP: begin
            if (rsp_fire[b]) begin
              if (c_two[b] && !second_sent_q[b]) begin
                // 合并等待者：第二笔响应（同数据，换 port/id）
                second_sent_q[b] <= 1'b1;
                rsp_vld[b]       <= 1'b1;
                rsp_port[b]      <= mshr_mport[c_midx[b]];
                rsp_id[b]        <= mshr_mid[c_midx[b]];
              end else begin
                rsp_vld[b]       <= 1'b0;
                second_sent_q[b] <= 1'b0;
                c_from_miss[b]   <= 1'b0;
                c_two[b]         <= 1'b0;
                bst_q[b]         <= B_IDLE;
              end
            end
          end
          B_WMERGE: begin
            // 合并写需要数据写口与 tag 写口同拍授权（重复授权幂等）
            if (merge_wr_gnt[b] && fsm_tag_gnt[b]) begin
              rsp_vld[b]   <= 1'b1;
              rsp_data[b]  <= c_merge[b];
              rsp_port[b]  <= c_port[b];
              rsp_id[b]    <= c_id[b];
              rsp_err[b]   <= 1'b0;
              rsp_state[b] <= L2_ST_M;
              c_two[b]     <= 1'b0;
              bst_q[b]     <= B_RESP;
            end
          end
          B_CMO: begin
            if (l2_bp) begin
              // LB-01：INIT 旁路窗口内等扫描让出，再回 tag 写口发本笔的行级 CMO 写
              //   （tag 写口的 FSM 优先级高于 INIT，让出后不会被扫描抢先）。
            end else if (cmo_hit[b] && cmo_wb_need[b] && !wb_push_ready) begin
              // 等写回槽
            end else begin
              c_state_in[b] <= cmo_st_out[b];
              bst_q[b]      <= cmo_bcast[b] ? B_CMOWAIT : B_CMOWR;
            end
          end
          B_CMOWAIT: begin
            if (cmo_ready_i) begin
              bst_q[b] <= B_CMOWAIT2;
            end
          end
          B_CMOWAIT2: begin
            if (cmo_done_i) begin
              bst_q[b] <= B_CMOWR;
            end
          end
          B_CMOWR: begin
            if (fsm_tag_gnt[b] || !c_hit[b]) begin
              rsp_vld[b]   <= 1'b1;
              rsp_data[b]  <= '0;
              rsp_port[b]  <= c_port[b];
              rsp_id[b]    <= c_id[b];
              rsp_err[b]   <= 1'b0;
              rsp_state[b] <= c_hit[b] ? cmo_st_out[b] : L2_ST_I;
              c_two[b]     <= 1'b0;
              bst_q[b]     <= B_RESP;
            end
          end
          B_RESP_X: begin
            if (!l2_bp) begin
              // LB-01：同 B_CMO，等扫描让出再发本笔响应。
              rsp_vld[b]   <= 1'b1;
              rsp_data[b]  <= '0;
              rsp_port[b]  <= c_port[b];
              rsp_id[b]    <= c_id[b];
              rsp_err[b]   <= 1'b1;
              rsp_state[b] <= L2_ST_I;
              c_two[b]     <= 1'b0;
              bst_q[b]     <= B_RESP;
            end
          end
          B_PENDW: begin
            // 读/写 miss：等 fill 完成 → 读整行 →（写则合并写）→ 响应/释放。
            // 绝不能在「项已释放」上等待（I-86）：合并等待者/项被提前释放时，
            // 重新比对（行此时已由 fill 建立，通常会直接命中）。
            if (mshr_state[c_midx[b]] == L2_MSHR_DONE) begin
              c_from_miss[b] <= 1'b1;
              bst_q[b]       <= B_RD;
            end else if (!mshr_valid[c_midx[b]]) begin
              bst_q[b] <= B_RETAG;
            end
          end
          B_MRSP: begin
            if (fsm_rd_vld[b]) begin
              rsp_vld[b]       <= 1'b1;
              rsp_data[b]      <= dat_rd_data[b];
              rsp_port[b]      <= c_port[b];
              rsp_id[b]        <= c_id[b];
              rsp_err[b]       <= mshr_err_q[c_midx[b]];
              rsp_state[b]     <= (c_port[b] == L2_PORT_CIU) ? c_ciu_state[b]
                                                             : L2_ST_E;
              c_two[b]         <= mshr_mvalid[c_midx[b]];
              c_from_miss[b]   <= 1'b1;
              second_sent_q[b] <= 1'b0;
              bst_q[b]         <= B_RESP;
            end
          end
          B_SCAN: begin
            if (scan_phase_q[b] == 2'd0) begin
              scan_phase_q[b] <= 2'd1;
            end else if (scan_phase_q[b] == 2'd1) begin
              if (cmp_valid[b]) begin
                scan_states[b]  <= cmp_states[b];
                scan_tags[b]    <= cmp_tags[b];
                scan_way[b]     <= '0;
                scan_phase_q[b] <= 2'd2;
                bst_q[b]        <= B_SCAN;
              end
            end else if (scan_phase_q[b] == 2'd3) begin
              // owner 等另一个 bank 也扫完再回响应。等待期间若有 miss 响应要交付
              //（scan 窗口内落地的 fill），让位一拍先交付（I-594：交付与续跑
              //  由 scan_resume_q 接力，phase=3 原样保留）。
              if (!scan_pending_q[~b[0]]) begin
                rsp_vld[b]   <= 1'b1;
                rsp_data[b]  <= '0;
                rsp_port[b]  <= scan_rsp_port_q[b];
                rsp_id[b]    <= scan_rsp_id_q[b];
                rsp_err[b]   <= 1'b0;
                rsp_state[b] <= L2_ST_I;
                c_two[b]     <= 1'b0;
                bst_q[b]     <= B_RESP;
              end else if (mrsp_found[b]) begin
                scan_resume_q[b] <= 1'b1;
                bst_q[b]         <= B_IDLE;
              end
            end else begin
              // phase 2：逐路无效化（脏行先入写回队列）
              if ((!scan_need_wr[b] || fsm_tag_gnt[b]) &&
                  (!scan_need_wb[b] ||
                   (wb_push && wb_push_ready && (wb_push_bank_sel == b[0])))) begin
                  if (scan_way[b] == L2_WAY_W'(L2_WAYS - 1)) begin
                    scan_way[b] <= '0;
                    if (scan_set[b] == L2_LSET_W'(512 - 1)) begin
                      scan_pending_q[b] <= 1'b0;
                      if (scan_owner_q == b[0]) begin
                        scan_phase_q[b] <= 2'd3;
                        bst_q[b]        <= B_SCAN;
                      end else begin
                        bst_q[b]        <= B_IDLE;
                      end
                    end else begin
                      scan_set[b]     <= scan_set[b] + L2_LSET_W'(1);
                      scan_phase_q[b] <= 2'd0;
                      // I-594：每 8 组让位一拍 —— 回 B_IDLE 消费挂起的 refill/
                      // 响应（slot > mrsp > scan 续跑），否则上万拍的 scan 窗口
                      // 会把 L1D refill 饿到 LQ replay 看门狗超时（m3_cmo 实测）。
                      if (scan_set[b][2:0] == 3'b111) begin
                        scan_resume_q[b] <= 1'b1;
                        bst_q[b]         <= B_IDLE;
                      end else begin
                        bst_q[b] <= B_SCAN;
                      end
                    end
                  end else begin
                  scan_way[b] <= scan_way[b] + L2_WAY_W'(1);
                end
              end
            end
          end
          default: bst_q[b] <= B_IDLE;
        endcase
      end
    end
  end

  // =========================================================================
  // 6. 派生请求（MSHR 分配 / 写回入队 / tag 写）
  // =========================================================================
  // 分配与 bank 的「接受」必须同拍原子化（I-86）：只有本 bank 真的会进入
  // B_PENDW 时才让 MSHR 分配。否则出现「MSHR 已分配、bank 却回 B_RETAG」的
  // 孤儿项：写类项被 `mrsp_found` 排除、又没有任何 bank 认领 ⇒ 永久占位；
  // 后续同址写请求在 `wr_hazard` 上无限 RETAG（bank_ready 恒 0、无 AXI），
  // 最终 `mshr_full` 卡死整个 L2。写回槽不可用的失败重试因此不再预先分配。
  always_comb begin
    mshr_alloc       = 1'b0;
    alloc_bank       = 1'b0;
    mshr_alloc_addr  = '0;
    mshr_alloc_way   = '0;
    mshr_alloc_age   = '0;
    mshr_alloc_port  = '0;
    mshr_alloc_id    = '0;
    mshr_alloc_wr    = 1'b0;
    for (int b = 1; b >= 0; b--) begin
      if (cmp_req[b] && !cmp_hit[b] && (c_op[b] != L2_OP_CMO_ADDR) &&
          (c_op[b] != L2_OP_CMO_SETWAY) &&
          (!victim_dirty[b] || wb_push_ready)) begin
        mshr_alloc      = 1'b1;
        // MSHR / AXI AR 一律按 **64 B 行地址**登记：`addr_q` 直接作为 `ar_addr_o`
        //   发总线（见 `openpif_l2_mshr.sv`），而可缓存读的请求方可给 8 B 粒度
        //   地址（PTW 的 PTE 读）。非块对齐地址会让 AR 落在 16 B 对齐的错位起点，
        //   整条 refill 数据按 `req[5:4]` 位移（2026-12-09 boot：fixmap pmd 表项
        //   0x81c4dfa8 被填成 0x…fa0 起的行 ⇒ PTW 读到 0 ⇒ store page fault 15）。
        mshr_alloc_addr = {c_addr[b][PA_W-1:BLK_W], {BLK_W{1'b0}}};
        mshr_alloc_way  = victim_way[b];
        mshr_alloc_age  = next_age[b];
        mshr_alloc_port = c_port[b];
        mshr_alloc_id   = c_id[b];
        mshr_alloc_wr   = (c_op[b] == L2_OP_WR) || (c_op[b] == L2_OP_PROBE_RSP);
        alloc_bank      = b[0];
      end
    end
  end

  // 写回入队：优先 miss 的脏 victim，其次 CMO/扫描
  // 地址必须是被写回行（victim / CMO 行 / 扫描行）的 PA，而不是触发替换的 miss 地址。
  always_comb begin
    wb_push       = 1'b0;
    wb_push_addr  = '0;
    wb_push_set   = '0;
    wb_push_way   = '0;
    wb_push_bank  = 1'b0;
    wb_push_src   = 2'd0;
    wb_push_bank_sel = 1'b0;
    for (int b = 1; b >= 0; b--) begin
      if (mshr_alloc && mshr_alloc_ok && cmp_req[b] && !cmp_hit[b] &&
          victim_dirty[b] && (c_op[b] != L2_OP_CMO_ADDR) &&
          (c_op[b] != L2_OP_CMO_SETWAY) && (alloc_bank == b[0])) begin
        wb_push       = 1'b1;
        wb_push_addr  = line_addr(cmp_tags[b][victim_way[b]*L2_TAG_W +: L2_TAG_W],
                                  lset_of(c_addr[b]), b[0]);
        wb_push_set   = lset_of(c_addr[b]);
        wb_push_way   = victim_way[b];
        wb_push_bank  = b[0];
        wb_push_src   = 2'd0;
        wb_push_bank_sel = b[0];
      end else if (bst_q[b] == B_CMO && cmo_wb_need[b]) begin
        wb_push       = 1'b1;
        wb_push_addr  = line_addr(cmo_tag[b], lset_of(c_addr[b]), b[0]);
        wb_push_set   = lset_of(c_addr[b]);
        wb_push_way   = c_way[b];
        wb_push_bank  = b[0];
        wb_push_src   = 2'd1;
        wb_push_bank_sel = b[0];
      end else if (bst_q[b] == B_SCAN && (scan_phase_q[b] == 2'd2) &&
                   scan_need_wb[b]) begin
        wb_push       = 1'b1;
        wb_push_addr  = line_addr(scan_tags[b][scan_way[b]*L2_TAG_W +: L2_TAG_W],
                                  scan_set[b], b[0]);
        wb_push_set   = scan_set[b];
        wb_push_way   = scan_way[b];
        wb_push_bank  = b[0];
        wb_push_src   = 2'd1;
        wb_push_bank_sel = b[0];
      end
    end
  end

  // fill 完成 → 写 tag/state（错误行不建立有效性）
  always_comb begin
    for (int b = 0; b < 2; b++) begin
      fill_tag_req[b]   = fill_line_done && (fill_done_bank == b[0]) &&
                          !mshr_err_q[mshr_fill_idx];
      fill_tag_set[b]   = fill_done_set;
      fill_tag_way[b]   = mshr_way[mshr_fill_idx];
      fill_tag_tag[b]   = mshr_addr[mshr_fill_idx][PA_W-1:BLK_W+L2_SET_W];
      fill_tag_state[b] = {mshr_age[mshr_fill_idx], 1'b0, L2_ST_E};
    end
  end

  // =========================================================================
  // 7. 总线读请求（AR）与 R beat 路由
  // =========================================================================
  logic [15:0]                ar_busy;
  logic [15:0]                ar_map_valid;
  logic [15:0][L2_MSHR_W-1:0] ar_map_idx;
  logic [15:0][1:0]           ar_map_beat;
  // I-L2-WB-LOSS：每 AR 槽的**突发级**读错误累积（任一 beat 的 RRESP 非 OKAY）。
  //   AXI 的 RRESP 是 per-beat，旧实现只在 `last` 拍看本拍 RRESP ⇒ 中间拍报错的
  //   突发被当成成功。这里按槽累积，既修正错误判据，也供 `fill_beat_err` 阻止
  //   出错行落阵列（见 openpif_l2_fill I-4）。
  logic [15:0]                ar_map_err;
  logic                       ar_slot_free;
  logic [3:0]                 ar_alloc_id;
  logic                       ar_fire;
  logic                       mshr_ar_req;
  logic                       r_mshr_valid;
  logic [L2_MSHR_W-1:0]       r_mshr_idx;
  // I-161：`sync_active_q` 已删除。它是 SYNC 机制重做（I-125：电平转发 + seen 位）
  //   之前的遗留：只在异步复位分支赋 0、**没有任何时钟路径更新**，因此 DC 把它
  //   推成 **latch**（ELAB-978, blk_l2 run.log: `sync_active_q_reg | Latch`）。
  //   它原本唯一的用处是 `mshr_ar_req` 上的 `!sync_active_q` 门控——那个门控正是
  //   "总线 sync 期间 AW 长期不受理 ⇒ NC 写拿不到 B ⇒ SQ 排不空" 那个 bug 的来源
  //   （见下方 SYNC 段注释），重做时已被去掉；残留的是一个恒 0 的死寄存器。
  logic                       sync_pend_q;
  // `sync_req_i` 是**电平**（LSU 保持到本地 barrier 排空）：用 seen 位保证每个
  // 请求电平只向总线发一次 sync，否则 ack 后立刻重新置起（见 SYNC 段注释）。
  logic                       sync_seen_q;
  logic                       l2_quiet;

  function automatic logic slot_ok(input logic [1:0] p, input int i);
    unique case (p)
      L2_PORT_L1D: slot_ok = (i < 4);
      L2_PORT_L1I: slot_ok = (i >= 4) && (i < 6);
      L2_PORT_PF:  slot_ok = (i == 8);
      default:     slot_ok = (i == 12);
    endcase
  endfunction

  always_comb begin
    ar_slot_free = 1'b0;
    ar_alloc_id  = 4'd0;
    for (int i = 15; i >= 0; i--) begin
      if (!ar_busy[i] && slot_ok(mshr_port[mshr_ar_idx], i)) begin
        ar_slot_free = 1'b1;
        ar_alloc_id  = 4'(i);
      end
    end
  end

  assign mshr_ar_req = mshr_ar_valid && ar_slot_free;   // I-161：去掉了恒 0 的 `!sync_active_q` 项

  // AR：NC 优先（NC 的 AR 只保持 1~2 拍），其余拍照旧给 MSHR。
  // 读通道允许多笔在飞，因此不需要 owner 寄存器；ID 空间区分（14 = NC）。
  assign bus_rd_valid_o = nc_rd_valid | mshr_ar_req;
  assign bus_rd_addr_o  = nc_rd_valid ? nc_rd_addr : mshr_ar_addr;
  assign bus_rd_id_o    = ID_W'(nc_rd_valid ? nc_rd_id : ar_alloc_id);
  // 4 拍行填充在 64 B 对齐地址上发 WRAP4（数据顺序与 INCR 一致）；单拍/NC 仍 INCR。
  assign bus_rd_burst_o = (WRAP4_EN && !nc_rd_valid && (bus_rd_len_o == 8'd3))
                          ? 2'b10 : 2'b01;
  assign bus_rd_len_o   = nc_rd_valid ? 8'd0       : 8'd3;
  assign bus_rd_snoop_o = nc_rd_valid ? ACE_AR_READ_ONCE
                                      : ((mshr_port[mshr_ar_idx] == L2_PORT_PF)
                                         ? ACE_AR_READ_ONCE
                                         : ACE_AR_READ_NOT_SHDIRTY);
  // ARLOCK 只给 NC 的独占读（非缓存 LR/AMO）；fill/预取永不锁定。
  assign bus_rd_lock_o  = nc_rd_valid && nc_rd_lock;

  assign ar_fire       = bus_rd_valid_o && bus_rd_ready_i && !nc_rd_valid;
  assign mshr_ar_ready = ar_fire;
  assign nc_rd_ready   = bus_rd_valid_o && bus_rd_ready_i && nc_rd_valid;

  // 写回在飞时屏蔽对应 MSHR 的 AR
  //   屏蔽位 `mshr_wb_pend[i]` 在分配（脏 victim 入写回队列）时置起，只由
  //   **同一 (bank,set,way)** 的写回完成事件清除（I-L2-WBDONE-WAY）——见下方
  //   `wb_done_valid` 处的比较。
  always_comb begin
    for (int i = 0; i < L2_MSHR; i++) begin
      mshr_ar_mask[i] = !mshr_wb_pend[i];
    end
  end

  // R beat → fill / MSHR（NC 的读 ID 不与任何 MSHR 槽重叠，显式排除更稳）
  assign r_mshr_valid    = ar_map_valid[bus_r_id_lo] &&
                           (bus_r_id_lo != L2_NC_BUS_RD_ID);
  assign r_mshr_idx      = ar_map_idx[bus_r_id_lo];
  assign fill_beat_valid = bus_r_valid_i && r_mshr_valid;
  assign fill_beat_data  = bus_r_data_i;
  assign fill_beat_last  = bus_r_last_i;
  assign fill_beat_idx   = ar_map_beat[bus_r_id_lo];
  assign fill_tgt_bank   = mshr_addr[r_mshr_idx][BLK_W];
  assign fill_tgt_set    = mshr_addr[r_mshr_idx][BLK_W+L2_SET_W-1:BLK_W+1];
  assign fill_tgt_way    = mshr_way[r_mshr_idx];
  // 本笔 refill 的突发级错误（已收到的 beat 累积 + 当前 beat 的 RRESP）：
  //   出错的行**不得**写入数据阵列 —— 出错时 tag 不建立（见下方 fill_tag_req），
  //   旧内容（victim 行）必须保持，否则该 way 的 tag 仍指向 victim，其数据已被
  //   出错 refill 的 beat 覆盖 ⇒ 之后对该行的命中返回错误数据（I-L2-WB-LOSS：
  //   PA=0 取指得到 SLVERR，其 refill 的 4 拍 0 覆盖了脏行 0x8060_0000）。
  assign fill_beat_err = ar_map_err[bus_r_id_lo] ||
                         (bus_err_code(bus_decode_rresp(bus_r_resp_i)) != 2'd0);
  assign bus_r_ready_o   = 1'b1;
  assign mshr_beat_valid = fill_beat_valid;
  assign mshr_beat_idx   = r_mshr_idx;
  assign mshr_beat_last  = fill_beat_last;

  // 两 bank 可同拍各自完成一笔 miss 响应：逐项置位（同址合并时两位相同，幂等）
  always_comb begin
    mshr_rel_mask = '0;
    for (int b = 0; b < 2; b++) begin
      if (rel_now[b]) begin
        mshr_rel_mask[c_midx[b]] = 1'b1;
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      ar_busy      <= '0;
      ar_map_valid <= '0;
      ar_map_idx   <= '0;
      ar_map_beat  <= '0;
      ar_map_err   <= '0;
      mshr_err_q   <= '0;
      mshr_wb_pend <= '0;
      sync_pend_q   <= 1'b0;
      sync_seen_q   <= 1'b0;
      bus_sync_req_o <= 1'b0;
      sync_ack_o     <= 1'b0;
    end else begin
      // AR 登记（新事务开始）
      if (ar_fire) begin
        ar_busy[ar_alloc_id]      <= 1'b1;
        ar_map_valid[ar_alloc_id] <= 1'b1;
        ar_map_idx[ar_alloc_id]   <= mshr_ar_idx;
        ar_map_beat[ar_alloc_id]  <= 2'd0;
        ar_map_err[ar_alloc_id]   <= 1'b0;   // 新突发：错误累积清零
      end
      // 错误标记必须按 MSHR 项索引：在分配该项时清（旧代码用 AR 槽号清除，
      // 与 MSHR 索引别名，会把别的 MSHR 的错误标记清掉/置错，M-10）。
      if (mshr_alloc && mshr_alloc_ok && !mshr_alloc_merge) begin
        mshr_err_q[mshr_alloc_idx] <= 1'b0;
      end
      // R beat 记账
      if (bus_r_valid_i && r_mshr_valid) begin
        // 错误按**突发**累积（RRESP 是 per-beat）：任一 beat 报错 ⇒ 整笔失败。
        ar_map_err[bus_r_id_lo] <= ar_map_err[bus_r_id_lo] |
                                   (bus_err_code(bus_decode_rresp(bus_r_resp_i)) != 2'd0);
        if (bus_r_last_i) begin
          ar_busy[bus_r_id_lo]      <= 1'b0;
          ar_map_valid[bus_r_id_lo] <= 1'b0;
          // RRESP 按 ACE 4 bit 编码解码：仅 SLVERR/DECERR 是错误，
          // EXOKAY（含 RRESP[2]=1 的 4'b0100）不是错误（M-12）。
          // 用槽上的累积值（而不是只看本拍），中间拍报错同样成立。
          if (ar_map_err[bus_r_id_lo] ||
              (bus_err_code(bus_decode_rresp(bus_r_resp_i)) != 2'd0)) begin
            mshr_err_q[r_mshr_idx] <= 1'b1;
          end
        end else begin
          ar_map_beat[bus_r_id_lo] <= ar_map_beat[bus_r_id_lo] + 2'd1;
        end
      end
      // 写回完成：放行同 bank/set/**way** 的 AR（I-L2-WBDONE-WAY）
      //   只按 (bank,set) 匹配是不够的：同一 (bank,set) 上可以同时挂着两笔不同 way
      //   的脏行写回（行级 CMO `clean` 先把脏行入队、行转 S 仍留在 cache；随后一笔
      //   新 miss 的 victim 落在另一路且也是脏的）。此时前一笔写回的完成若按
      //   (bank,set) 就清掉后一笔的 pend，后者的 AR 会在**自己的数组读之前**发出：
      //   只要写回引擎排在它前面（队列里更早的项还在等 AW/W/B），refill 就会先覆盖
      //   该 way，写回读到的是新行数据 ⇒ 新行数据被写到 victim 地址（静默损坏）。
      //   加上 way 后只有「该项自己这一路」的完成才放行。
      if (wb_done_valid) begin
        for (int i = 0; i < L2_MSHR; i++) begin
          if (mshr_wb_pend[i] && (mshr_addr[i][BLK_W] == wb_done_bank) &&
              (mshr_addr[i][BLK_W+L2_SET_W-1:BLK_W+1] == wb_done_set) &&
              (mshr_way[i] == wb_done_way)) begin
            mshr_wb_pend[i] <= 1'b0;
          end
        end
      end
      // 新 miss 的脏 victim → 挂起该 MSHR 的 AR 直到写回完成
      if (mshr_alloc && mshr_alloc_ok && !mshr_alloc_merge &&
          victim_dirty[alloc_bank]) begin
        mshr_wb_pend[mshr_alloc_idx] <= 1'b1;
      end
      for (int i = 0; i < L2_MSHR; i++) begin
        if (mshr_rel_mask[i]) begin
          mshr_wb_pend[i] <= 1'b0;
        end
      end

      // ---- SYNC ---------------------------------------------------------
      sync_ack_o <= 1'b0;
      if (!SYNC_EN) begin
        sync_ack_o     <= sync_req_i;
        bus_sync_req_o <= 1'b0;
      end else begin
        // `sync_req_i` 是 CPU 侧**电平**请求（LSU 一直保持到本地 barrier 排空）。
        // 每个电平只转发一次总线 sync：旧实现 ack 后 `sync_req_i` 仍为 1 ⇒ 下一
        // 拍重新置起 `bus_sync_req_o`；总线主口 `aw_ok` 被 `sync_req_i`（以及
        // 已删除的 `sync_active_q`）门住 ⇒ AW 长期不受理，NC 写拿不到 B、SQ 排不空、
        // barrier 永不完成（i100_unalign / plic_int 的 printf NC 写第二笔起无 B）。
        if (!sync_req_i) sync_seen_q <= 1'b0;
        if (!sync_pend_q && !sync_seen_q && sync_req_i && l2_quiet) begin
          sync_pend_q    <= 1'b1;
          sync_seen_q    <= 1'b1;
          bus_sync_req_o <= 1'b1;
        end
        if (sync_pend_q && bus_sync_ack_i) begin
          sync_pend_q    <= 1'b0;
          bus_sync_req_o <= 1'b0;
          sync_ack_o     <= 1'b1;
        end
      end
    end
  end

  // 响应端口授权 / 握手
  always_comb begin
    rsp_gnt_l1d = 2'b00;
    rsp_gnt_l1i = 2'b00;
    rsp_gnt_ciu = 2'b00;
    rsp_fire    = 2'b00;
    if (rsp_vld[0] && (rsp_port[0] == L2_PORT_L1D)) begin
      rsp_gnt_l1d[0] = 1'b1;
    end else if (rsp_vld[1] && (rsp_port[1] == L2_PORT_L1D)) begin
      rsp_gnt_l1d[1] = 1'b1;
    end
    if (rsp_vld[0] && (rsp_port[0] == L2_PORT_L1I)) begin
      rsp_gnt_l1i[0] = 1'b1;
    end else if (rsp_vld[1] && (rsp_port[1] == L2_PORT_L1I)) begin
      rsp_gnt_l1i[1] = 1'b1;
    end
    if (rsp_vld[0] && (rsp_port[0] == L2_PORT_CIU)) begin
      rsp_gnt_ciu[0] = 1'b1;
    end else if (rsp_vld[1] && (rsp_port[1] == L2_PORT_CIU)) begin
      rsp_gnt_ciu[1] = 1'b1;
    end
    for (int b = 0; b < 2; b++) begin
      if (rsp_vld[b] && (rsp_port[b] == L2_PORT_PF)) begin
        rsp_fire[b] = 1'b1;                       // 预取响应直接丢弃
      end else if (rsp_gnt_l1d[b] && l1d_rsp_ready_i) begin
        rsp_fire[b] = 1'b1;
      end else if (rsp_gnt_l1i[b] && l1i_rsp_ready_i) begin
        rsp_fire[b] = 1'b1;
      end else if (rsp_gnt_ciu[b] && ciu_rsp_ready_i) begin
        rsp_fire[b] = 1'b1;
      end
    end
  end


  always_comb begin
    for (int b = 0; b < 2; b++) begin
      rel_now[b]     = 1'b0;
      scan_need_wr[b] = 1'b0;
      scan_need_wb[b] = 1'b0;
      if ((bst_q[b] == B_RESP) && c_from_miss[b] && rsp_fire[b] &&
          !(c_two[b] && !second_sent_q[b])) begin
        rel_now[b] = 1'b1;
      end
      if ((bst_q[b] == B_SCAN) && (scan_phase_q[b] == 2'd2)) begin
        // LB-01：让出窗口内 B_SCAN 停发本笔 tag 写（scan_need_* 清零）
        scan_need_wr[b] = (scan_states[b][scan_way[b]*8 +: 2] != L2_ST_I) && !l2_bp;
        // I-594：子操作 2=invalidate 不写回（脏数据丢弃，与 l1d iall 同口径）；
        // 0=clean / 1=flush 都先写回脏行。
        scan_need_wb[b] = scan_states[b][scan_way[b]*8 + 2] &&
                          (scan_subop_q != 2'd2) && !l2_bp;
      end
      cmo_bcast[b] = CMO_EN && c_hit[b] &&
                     ((c_wstrb[b][1:0] == 2'd1) || (c_wstrb[b][1:0] == 2'd2));
    end
  end

  // FSM 的 tag 写请求（合并写 / CMO 状态更新 / 扫描无效化）
  always_comb begin
    for (int b = 0; b < 2; b++) begin
      fsm_tag_req[b]   = 1'b0;
      fsm_tag_set[b]   = lset_of(c_addr[b]);
      fsm_tag_way[b]   = c_way[b];
      fsm_tag_tag[b]   = tag_of(c_addr[b]);
      fsm_tag_state[b] = {5'd0, 1'b0, L2_ST_I};
      if (bst_q[b] == B_WMERGE) begin
        fsm_tag_req[b]   = 1'b1;
        // 行 tag 必须来自**本笔请求的地址**。旧实现取 `cmp_tags[c_way]`（比较拍
        // 的旧内容）：写**命中**时二者相等，但写 **miss**（fill→合并）时
        // `cmp_tags[c_way]` 还是被替换行的旧 tag ⇒ 合并写把这一行改成旧 tag，
        // 刚 fill 的行走不到（后续访问继续 miss、连踩多个 victim 路），脏行写回
        // 静默丢失（F-3：sha-ver 的 heap 行回填旧值）。
        fsm_tag_tag[b]   = tag_of(c_addr[b]);
        fsm_tag_state[b] = {(c_from_miss[b] && mshr_valid[c_midx[b]])
                              ? mshr_age[c_midx[b]] : c_age[b], 1'b1, L2_ST_M};
      end else if ((bst_q[b] == B_CMOWR) && c_hit[b]) begin
        fsm_tag_req[b]   = 1'b1;
        fsm_tag_tag[b]   = cmo_tag[b];
        fsm_tag_state[b] = {c_age[b], 1'b0, cmo_st_out[b]};
      end else if ((bst_q[b] == B_SCAN) && (scan_phase_q[b] == 2'd2) &&
                   scan_need_wr[b] && !l2_bp) begin
        // LB-01：让出窗口里 scan_need_wr 已被清零，这里再挡一道保险（与
        //   scan_need_* 双保险）。
        fsm_tag_req[b]   = 1'b1;
        fsm_tag_set[b]   = scan_set[b];
        fsm_tag_way[b]   = scan_way[b];
        // I-594：clean-all（子操作 0）保留行 —— 保留 tag、行转 S、清 dirty；
        // flush/invalidate 全部行置 INVALID（tag 清零，既有行为）。
        fsm_tag_tag[b]   = (scan_subop_q == 2'd0)
                           ? scan_tags[b][scan_way[b]*L2_TAG_W +: L2_TAG_W]
                           : '0;
        fsm_tag_state[b] = (scan_subop_q == 2'd0)
                           ? {scan_states[b][scan_way[b]*8 + 7 -: 5], 1'b0, L2_ST_S}
                           : {5'd0, 1'b0, L2_ST_I};
      end
    end
  end

  // 数据读请求：cmp 拍直接发起（保证 10 拍命中），其余状态按需
  always_comb begin
    for (int b = 0; b < 2; b++) begin
      fsm_rd_req[b] = dec_rd_issue[b] ||
                      (bst_q[b] == B_RD) ||
                      (bst_q[b] == B_MRSP);
    end
  end

  always_comb begin
    for (int b = 0; b < 2; b++) begin
      merge_wr_req[b] = (bst_q[b] == B_WMERGE);
    end
  end

  // =========================================================================
  // 8. 输出
  // =========================================================================
  // NC 响应与 bank 响应共用 L1D 端口：bank 响应优先，NC 的一直保持到被取走。
  logic                       l1d_rsp_l2;
  assign l1d_rsp_l2    = rsp_gnt_l1d[0] | rsp_gnt_l1d[1];
  assign nc_rsp_ready  = l1d_rsp_ready_i && !l1d_rsp_l2;

  assign l1d_rsp_valid_o = l1d_rsp_l2 | nc_rsp_valid;
  assign l1d_rsp_rdata_o = !l1d_rsp_l2 ? nc_rsp_data :
                           (rsp_gnt_l1d[0] ? rsp_data[0] : rsp_data[1]);
  assign l1d_rsp_err_o   = !l1d_rsp_l2 ? nc_rsp_err :
                           (rsp_gnt_l1d[0] ? rsp_err[0]  : rsp_err[1]);
  assign l1d_rsp_excl_o  = !l1d_rsp_l2 && nc_rsp_excl;
  assign l1d_rsp_id_o    = !l1d_rsp_l2 ? nc_rsp_id :
                           (rsp_gnt_l1d[0] ? rsp_id[0]   : rsp_id[1]);

  assign l1i_rsp_valid_o = rsp_gnt_l1i[0] | rsp_gnt_l1i[1];
  assign l1i_rsp_rdata_o = rsp_gnt_l1i[0] ? rsp_data[0] : rsp_data[1];
  assign l1i_rsp_err_o   = rsp_gnt_l1i[0] ? rsp_err[0]  : rsp_err[1];
  assign l1i_rsp_id_o    = rsp_gnt_l1i[0] ? rsp_id[0][2:0] : rsp_id[1][2:0];

  assign ciu_rsp_valid_o = rsp_gnt_ciu[0] | rsp_gnt_ciu[1];
  assign ciu_rsp_state_o = rsp_gnt_ciu[0] ? rsp_state[0] : rsp_state[1];
  assign ciu_rsp_hit_o   = ciu_rsp_valid_o && (ciu_rsp_state_o != L2_ST_I);
  assign ciu_rsp_data_o  = rsp_gnt_ciu[0] ? rsp_data[0] : rsp_data[1];

  assign cmo_valid_o = CMO_EN && ((bst_q[0] == B_CMOWAIT) ||
                                  (bst_q[1] == B_CMOWAIT));
  assign cmo_op_o    = (bst_q[0] == B_CMOWAIT) ? c_wstrb[0][1:0]
                                               : c_wstrb[1][1:0];
  assign cmo_addr_o  = (bst_q[0] == B_CMOWAIT) ? c_addr[0] : c_addr[1];

  assign init_done_o = init_done_eff[0] & init_done_eff[1];
  // LB-01（l2_bus.md §11 第 2 条 / §11.1 as-built）：INIT 旁路窗口。
  //   `bypass_o` 原先只是状态输出、无消费方（I-144 登记）；现由本窗口消费：
  //   l2_bp = 任一 bank 仍在后台扫描或尚未扫完 —— 此时 INIT 扫描让出 tag 写口、
  //   tag 数据读口与写回读口给真实请求，等请求流排干（本窗口结束）再继续。
  //   boot 取指（L1I 冷 miss → AXI 总线事务）因此不被 INIT 扫描挤占；扫描本身
  //   仍按 §11.1 的顺序推进（让出 = 暂停，不改扫描顺序），总量不变。
  assign l2_bp       = !init_done_o && (scan_pending_q[0] || scan_pending_q[1]);
  assign bypass_o    = !init_done_o;

  assign evt_hit_o    = (cmp_req[0] & cmp_hit[0]) | (cmp_req[1] & cmp_hit[1]);
  assign evt_miss_o   = (cmp_req[0] & !cmp_hit[0]) | (cmp_req[1] & !cmp_hit[1]);
  assign evt_mshr_full_o = mshr_full;
  assign evt_refill_o = mshr_fill_done && !mshr_err_q[mshr_fill_idx];
  assign evt_wb_err_o = wb_err;
  assign evt_wb_dirty_o = evt_wb_dirty;
  assign evt_ecc_corr_o = (|way_e1[0]) | (|way_e1[1]) |
                          (|dat_rd_err1);
  assign evt_ecc_uncorr_o = (|way_e2[0]) | (|way_e2[1]) |
                            (|dat_rd_err2) | cmp_uncorr[0] | cmp_uncorr[1];
  assign pf_miss_pulse   = evt_miss_o;
  assign evt_pf_issue_o  = |(src_ready[3:3] & src_valid[3:3]);
  // SYNC 的"本地静默"必须包含 NC 旁路引擎：它在等 AW/AR 时仍是一笔在飞的本地
  // 事务。旧判据漏了它 ⇒ 先向总线发 sync_req，总线 sync_active 又把 AW 挡住
  // ⇒ NC 写永远等不到 B、SQ 排不空、sync 永不完成（与 `sync_seen_q` 同一个
  // 活锁的两条入口）。`nc_req_ready` 仅在 NC 引擎 IDLE 时为 1。
  assign l2_quiet        = (mshr_valid == '0) && !wb_busy && (rsp_vld == 2'b00) &&
                           nc_req_ready;

  // 合并辅助：把 256 bit 写数据按字节掩码并入整行（addr[5] 选择半行）
  function automatic logic [511:0] l2_merge_line(input logic [511:0] line,
                                                  input logic [255:0] wd,
                                                  input logic [31:0]  ws,
                                                  input logic        hi);
    logic [511:0] r;
    r = line;
    for (int i = 0; i < 32; i++) begin
      if (ws[i]) begin
        r[((hi ? 32 : 0) + i)*8 +: 8] = wd[i*8 +: 8];
      end
    end
    return r;
  endfunction

  function automatic logic [63:0] l2_merge_strb(input logic [31:0] ws,
                                                 input logic        hi);
    logic [63:0] r;
    r = '0;
    for (int i = 0; i < 32; i++) begin
      if (ws[i]) begin
        r[(hi ? 32 : 0) + i] = 1'b1;
      end
    end
    return r;
  endfunction

`ifndef SYNTHESIS
  // ---- SIM 断言：跨 way 的写回完成不得放行别的 way 的 AR（I-L2-WBDONE-WAY）------
  //   同一 (bank,set) 上可以同时挂着两笔**不同 way** 的脏行写回：行级 CMO `clean`
  //   先把脏行入队、行转 S 但仍留在 cache；随后一笔新 miss 的脏 victim 落在另一路。
  //   若较早那笔的完成把另一路的 `mshr_wb_pend` 也清掉，那条 AR 就会在自己的数组读
  //   之前发出 —— 只要写回引擎排在它前面，refill 先覆盖该 way，写回就把**新行数据**
  //   写到 victim 地址（静默数据损坏）。
  //   变异：把完成比较里的 `mshr_way[i] == wb_done_way` 去掉 ⇒ 本断言与
  //   `verification/tb/unit/l2/tb_l2_wb_way.sv` 同时打停。
  logic               xway_hz_q;
  logic [L2_MSHR-1:0] xway_idx_q;
  always_ff @(posedge clk_i) begin
    if (!rst_n_i) begin
      xway_hz_q  <= 1'b0;
      xway_idx_q <= '0;
    end else begin
      xway_hz_q <= wb_done_valid;
      for (int i = 0; i < L2_MSHR; i++) begin
        xway_idx_q[i] <= wb_done_valid && mshr_wb_pend[i] &&
                         (mshr_addr[i][BLK_W] == wb_done_bank) &&
                         (mshr_addr[i][BLK_W+L2_SET_W-1:BLK_W+1] == wb_done_set) &&
                         (mshr_way[i] != wb_done_way);
      end
      for (int i = 0; i < L2_MSHR; i++) begin
        if (xway_hz_q && xway_idx_q[i] && !mshr_wb_pend[i]) begin
          $error("[l2] cross-way wb-done released an AR: mshr=%0d way=%0d done(bank=%0b,set=%0h,way=%0d)",
                 i, mshr_way[i], wb_done_bank, wb_done_set, wb_done_way);
        end
      end
    end
  end

  // 结构不变量：一个 (bank,set,way) 至多对应一项 pend（写回队列里同一路不会有
  //   两项 —— 行级 CMO 会先把该行转 S/清脏，替换只对脏行入队）。这是「按 way
  //   放行」的充分性前提；若将来放开多笔在飞 miss 或允许同一路重复入队，本断言
  //   即报警，需要升级成按写回队列项（entry id）放行。
  always_ff @(posedge clk_i) begin
    if (rst_n_i) begin
      for (int i = 0; i < L2_MSHR; i++) begin
        for (int j = i + 1; j < L2_MSHR; j++) begin
          if (mshr_wb_pend[i] && mshr_wb_pend[j] &&
              (mshr_addr[i][BLK_W] == mshr_addr[j][BLK_W]) &&
              (mshr_addr[i][BLK_W+L2_SET_W-1:BLK_W+1] ==
               mshr_addr[j][BLK_W+L2_SET_W-1:BLK_W+1]) &&
              (mshr_way[i] == mshr_way[j])) begin
            $error("[l2] duplicate wb_pend for same (bank,set,way): mshr=%0d/%0d way=%0d set=%0h",
                   i, j, mshr_way[i], mshr_addr[i][BLK_W+L2_SET_W-1:BLK_W+1]);
          end
        end
      end
    end
  end
`endif

`ifndef SYNTHESIS
  // ---- SIM：bank 停滞看门狗 / 状态转储（I-86）---------------------------
  // `bank_ready=0` 且本 bank 不在扫描期间、总线上也没有任何事务时，正常情况
  // 只会持续一个事务的处理窗口（最坏 ~ 一次 miss 的 AR+R 往返）。超过 4K 拍
  // 说明 FSM 在等一个永远不会到来的事件（I-86：16 B 部分行写回后 L2 不再受理）。
  // 转储点（256 拍起每 1024 拍一次）给出全部授权项，便于直接定位卡住的状态。
  logic l2_axi_act;
  int   bank_nr_cnt [1:0];
  int   bank_nr_all [1:0];
  int   l1d_nr_cnt;
  assign l2_axi_act = bus_rd_valid_o | bus_wr_valid_o | bus_w_valid_o |
                      bus_r_valid_i | bus_b_valid_i;
  always_ff @(posedge clk_i) begin
    if (!rst_n_i) begin
      for (int b = 0; b < 2; b++) begin
        bank_nr_cnt[b] <= 0;
        bank_nr_all[b] <= 0;
      end
      l1d_nr_cnt <= 0;
    end else begin
      // L1D 端口直接看门狗：请求一直摆着但 ready=0，逐项展开 ready 的组成。
      if (l1d_req_valid_i && !l1d_req_ready_o) begin
        l1d_nr_cnt <= l1d_nr_cnt + 1;
        if ((l1d_nr_cnt == 512) ||
            ((l1d_nr_cnt > 512) && ((l1d_nr_cnt & 2047) == 0))) begin
          $display("[l1d-port-stall] t=%0t nr=%0d op=%0d addr=%h nc_sel=%0b nc_rdy=%0b src_v=%0b src_rdy=%0b bank_rdy=%0b sbank=%0b bst=%0d/%0d slot=%0b/%0b mrsp=%0b/%0b scan=%0b/%0b axi=%0b",
                   $time, l1d_nr_cnt, l1d_req_op_i, l1d_req_addr_i, nc_sel,
                   nc_req_ready, src_valid[0], src_ready[0], bank_ready,
                   src_addr[0][BLK_W], bst_q[0], bst_q[1], slot_valid[0],
                   slot_valid[1], mrsp_found[0], mrsp_found[1],
                   scan_pending_q[0], scan_pending_q[1], l2_axi_act);
        end
      end else begin
        l1d_nr_cnt <= 0;
      end
      for (int b = 0; b < 2; b++) begin
        // 无条件计数（含扫描/总线活动），仅用于 512 拍后的状态转储
        if (!bank_ready[b]) bank_nr_all[b] <= bank_nr_all[b] + 1;
        else                bank_nr_all[b] <= 0;
        if (!bank_ready[b] && !scan_pending_q[b] && ((bank_nr_all[b] == 512) ||
            ((bank_nr_all[b] > 512) && ((bank_nr_all[b] & 2047) == 0)))) begin
          $display("[l2-stall-any] t=%0t bank=%0d nr=%0d bst=%0d slot_v=%0b mrsp_f=%0b scan_p=%0b op=%0d addr=%h wr_haz=%0b midx=%0d mshr_v=%0b mshr_st=%0d c_from_miss=%0b rsp_vld=%0b axi_act=%0b mshr_vld=%h",
                   $time, b, bank_nr_all[b], bst_q[b], slot_valid[b],
                   mrsp_found[b], scan_pending_q[b], c_op[b], c_addr[b],
                   wr_hazard[b], c_midx[b], mshr_valid[c_midx[b]],
                   mshr_state[c_midx[b]], c_from_miss[b], rsp_vld[b],
                   l2_axi_act, mshr_valid);
        end
        if (!bank_ready[b] && !l2_axi_act && !scan_pending_q[b]) begin
          bank_nr_cnt[b] <= bank_nr_cnt[b] + 1;
          if ((bank_nr_cnt[b] == 256) || ((bank_nr_cnt[b] > 256) &&
                                          ((bank_nr_cnt[b] & 1023) == 0))) begin
            $display("[l2-stall] t=%0t bank=%0d nr=%0d bst=%0d slot_v=%0b mrsp_f=%0b scan_p=%0b op=%0d addr=%h wr_haz=%0b midx=%0d mshr_v=%0b mshr_st=%0d c_from_miss=%0b rsp_vld=%0b l1d_v/r=%0b/%0b mshr_vld=%h",
                     $time, b, bank_nr_cnt[b], bst_q[b], slot_valid[b],
                     mrsp_found[b], scan_pending_q[b], c_op[b], c_addr[b],
                     wr_hazard[b], c_midx[b], mshr_valid[c_midx[b]],
                     mshr_state[c_midx[b]], c_from_miss[b], rsp_vld[b],
                     l1d_req_valid_i, l1d_req_ready_o, mshr_valid);
          end
          if (bank_nr_cnt[b] >= 4096) begin
            $error("[l2-stall] bank=%0d ready=0 for %0d cycles with no AXI activity (bst=%0d slot_v=%0b mrsp_f=%0b scan_p=%0b op=%0d addr=%h midx=%0d mshr_v=%0b mshr_st=%0d)",
                   b, bank_nr_cnt[b], bst_q[b], slot_valid[b], mrsp_found[b],
                   scan_pending_q[b], c_op[b], c_addr[b], c_midx[b],
                   mshr_valid[c_midx[b]], mshr_state[c_midx[b]]);
          end
        end else begin
          bank_nr_cnt[b] <= 0;
        end
      end
    end
  end

  // ---- SIM 断言：MSHR 分配与 bank 进入 B_PENDW 同拍原子化（I-86）--------
  // 分配只允许发生在「该 bank 本拍确定进入 B_PENDW」的分支里；否则 MSHR 会被
  // 分配却没人认领（写项永远不会被 `mrsp_found` 捡起）→ 永久孤儿。除了
  // `mshr_full` 卡死外，同址写请求还会在 `wr_hazard` 上无限 RETAG。
  logic                 al_vld_q;
  logic [L2_MSHR_W-1:0] al_idx_q;
  logic                 al_bank_q;
  always_ff @(posedge clk_i) begin
    if (!rst_n_i) begin
      al_vld_q  <= 1'b0;
      al_idx_q  <= '0;
      al_bank_q <= 1'b0;
    end else begin
      al_vld_q  <= mshr_alloc && mshr_alloc_ok && !mshr_alloc_merge;
      al_idx_q  <= mshr_alloc_idx;
      al_bank_q <= alloc_bank;
      if (al_vld_q &&
          !((bst_q[al_bank_q] == B_PENDW) && (c_midx[al_bank_q] == al_idx_q))) begin
        $error("[l2] mshr alloc not claimed atomically: idx=%0d bank=%0d bst=%0d c_midx=%0d (orphan MSHR)",
               al_idx_q, al_bank_q, bst_q[al_bank_q], c_midx[al_bank_q]);
      end
    end
  end

  // ---- SIM 断言：槽位不丢失 ---------------------------------------------
  // L0 槽位只有 1 级寄存器，源看到 `ready=1` 就认为请求已交付。因此「槽位置位
  // 且 bank 不在 B_IDLE」就意味着一个已经握手的请求被丢弃（L1I/L1D 会永久等
  // 填充）。`bank_ready` 已经把「槽位非空 / 有待交付的 miss 响应 / 有待启动的
  // 扫描」三种下一拍会离开 B_IDLE 的情形排除，这里做兜底。
  always_ff @(posedge clk_i) begin
    if (rst_n_i) begin
      for (int b = 0; b < 2; b++) begin
        if (slot_valid[b] && (bst_q[b] != B_IDLE)) begin
          $error("[l2] slot lost: bank=%0d state=%0d op=%0d addr=%h port=%0d id=%0d",
                 b, bst_q[b], slot_op[b], slot_addr[b], slot_port[b], slot_id[b]);
        end
      end
    end
  end

  // ---- SIM 断言：MSHR 项不得成为孤儿（I-27）-----------------------------
  // 一项 MSHR 停在 DONE 后必须有人消费：写项（is_wr）的合并数据只在分配它的
  // bank 的上下文（c_wdata）里，只能由该 bank 走完 B_WMERGE/B_RESP 交付，无法
  // 由 `mrsp_found`（B_MRSP 重放）捡起；读项则可以由 `mrsp_found` 在本 bank
  // 回到 B_IDLE 时捡起。因此「DONE + 无 bank 认领 + (写项 或 不可被 mrsp 捡起)」
  // 就意味着该项会永久占位（MSHR 泄漏，最终 mshr_full 卡死全 L2）。
  logic [L2_MSHR-1:0] mshr_owned;
  always_comb begin
    mshr_owned = '0;
    for (int i = 0; i < L2_MSHR; i++) begin
      for (int b = 0; b < 2; b++) begin
        unique case (bst_q[b])
          B_PENDW, B_RD, B_WMERGE, B_FMT, B_RESP_X, B_RESP, B_MRSP: begin
            if (c_midx[b] == L2_MSHR_W'(i)) mshr_owned[i] = 1'b1;
          end
          default: ;
        endcase
      end
    end
  end

  always_ff @(posedge clk_i) begin
    if (rst_n_i) begin
      for (int i = 0; i < L2_MSHR; i++) begin
        if (mshr_valid[i] && (mshr_state[i] == L2_MSHR_DONE) &&
            !mshr_owned[i] &&
            (mshr_is_wr[i] || !mrsp_found[mshr_addr[i][BLK_W]])) begin
          $error("[l2] mshr orphan: idx=%0d addr=%h is_wr=%0d port=%0d id=%0d",
                 i, mshr_addr[i], mshr_is_wr[i], mshr_port[i], mshr_id[i]);
        end
      end
    end
  end
`endif





`ifndef SYNTHESIS
  // F-3 永久护栏（安全性，SIM）：合并写（B_WMERGE）写回 tag 阵列的那一刻，写入的
  //   tag 必须等于**本笔请求地址**的 tag。旧实现取比较拍的 `cmp_tags[c_way]`：
  //   写命中时二者相等，但写 miss（fill→合并）时它是被替换行的旧 tag ⇒ 合并后的
  //   行走不到（后续同址访问继续 miss、连踩多个 victim 路），脏行写回静默丢失
  //   （sha-ver 的 heap 行回填旧值 / F-3）。变异：把 `fsm_tag_tag` 改回
  //   `cmp_tags[b][c_way*L2_TAG_W +: L2_TAG_W]` ⇒ 首次写 miss 合并即打停。
  always_ff @(posedge clk_i) begin
    if (rst_n_i) begin
      for (int b = 0; b < 2; b++) begin
        if ((bst_q[b] == B_WMERGE) && fsm_tag_gnt[b]) begin
          assert (fsm_tag_tag[b] == tag_of(c_addr[b]))
            else $error("l2: merge-write tag mismatch (bank=%0d addr=%h written=%h request=%h from_miss=%0b)",
                        b, c_addr[b], fsm_tag_tag[b], tag_of(c_addr[b]), c_from_miss[b]);
          // 同一行：合并读写必须落在 MSHR 登记 / 命中的那一路（防止把合并写
          // 落到另一个 victim 路上）。
          assert (!c_from_miss[b] || (c_way[b] == mshr_way[c_midx[b]]))
            else $error("l2: merge-write way != fill way (bank=%0d addr=%h c_way=%0d mshr_way=%0d)",
                        b, c_addr[b], c_way[b], mshr_way[c_midx[b]]);
        end
      end
    end
  end
`endif

`ifndef SYNTHESIS
  // I-144（安全性，SIM）：INIT 扫描不得覆盖"真实流量已建立"的组。
  //   复位扫描与真实流量并发（见 l2_bus.md §11.1 as-built）：扫描器必须整组跳过
  //   已承载真实写的组（`set_touched_q`），否则刚由 L1D clean-all / victim 写回合并
  //   进来的脏行会被 INVALID 覆盖 ⇒ dirty 数据只存在于 L2 时永久丢失。
  //   本断言是那条 as-built 规则的回归护栏（正常路径恒不触发）。
  always_ff @(posedge clk_i) begin
    if (rst_n_i) begin
      for (int b = 0; b < 2; b++) begin
        if (init_wr_gnt[b] && set_touched_q[b][init_set[b]])
          $error("l2: INIT sweep clobbered a live set (bank=%0d set=%0d way=%0d)",
                 b, init_set[b], init_way[b]);
      end
    end
  end
`endif

endmodule
