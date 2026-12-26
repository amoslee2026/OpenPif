// openpif_wb_arb.sv — 8 条写回总线广播/仲裁：PRF、ROB、LSQ、CSR
//
// 职责
//   把 M1 末的 8 条写回总线（w0–w5 整数、fw0/fw1 浮点）扇出到四个消费方：
//     - PRF：整数 6 个写口 + 浮点 2 个写口。同拍多个总线写同一 `preg` 时只允许
//       一个写口生效（低编号端口优先，稳定且无年龄比较），其余标记为冲突；
//       `preg==0`（架构零寄存器）与纯 store 总线不写 PRF。
//     - ROB：8 条完成项（valid/tag/fflags/异常/ser_done/CSR side-band），**逐条**交付，
//       不因同 preg 冲突丢弃（每条 uop 都必须完成）。ROB 的完成口就是 8 条
//       （`openpif_rob` 的 wb_*_i 为 8 lane），因此这 8 条一一对应、既不截断也不合并；
//       ROB 侧的异常明细/CSR 写数据用全相联侧表接收，冲突不再丢数据。
//     - LSQ：`wb_lsq_i | wb_store_i` 的总线进旁路（load 数据/AMO 结果、store 数据），
//       携带 `rob_tag`、`is_fp`、`is_store`，不写 PRF。
//     - CSR：从 CSR 类总线（w3）中选最老/最低编号的一条输出单口写请求；架构可见
//       副作用仍由 ROB 在 W1 提交（`ret_csr_addr_o`/`ret_csr_wdata_o` 取 ROB 侧全相联
//       表，才是权威路径）。本端口只是给 CSR block 的预取/监测侧带，**不是**提交路径，
//       同拍多于一条 CSR 写时这里只给最低编号的那条。
//
// 时钟 / 复位
//   无（纯组合）。所有输出都是输入的单拍函数，不含握手反馈，因此不存在
//   组合环；`flush_mask_i` 当拍屏蔽对应总线，集成侧由 `rob_tag` 与重定向点
//   的比较结果生成（全局 flush 时 mask 全 1）。
//
// 关键不变量
//   I-1 同一整数 `preg` 每拍最多一个 PRF 写使能（低编号 lane 胜）；浮点同理
//       （fw0 胜 fw1）。`same_preg_conflict_o` 标出被压掉的总线。
//   I-2 `wb_valid_i & ~flush_mask_i` 是唯一有效性来源；被屏蔽的 lane 不写 PRF、
//       不进 ROB/LSQ/CSR，也不参与同 preg 仲裁。
//   I-3 写 `x0` 的整数总线不产生 PRF 写（与 `openpif_prf` 的抑制一致，避免
//       无意义翻转）；浮点 f0 是真实寄存器，不受此规则影响。
//   I-4 纯 store 总线（`wb_store_i=1`）不进 PRF，但一定进 ROB 与 LSQ 旁路。
//
// @spec-ref spec/design/microarch/backend.md §1（M1 末 8 写口：6 int + 2 fp）
// @spec-ref spec/design/microarch/backend.md §3.1（w0–w5 / fw0–fw1 端口映射）
// @spec-ref spec/design/microarch/backend.md §4（bypass 广播源）
// @spec-ref spec/design/microarch/backend.md §5.2（flush_mask 门控写使能）
// @spec-ref spec/design/microarch/interface.md §5（写回契约 / fflags side-band）
// @spec-ref plan/ongoing/phase3_rtl_plan.md §4.2（集成胶合波）
// @spec-invariant PRF 的 x0 只由 rename 保证“不分配”，本模块的抑制是第二道闸；
//   两者语义一致，不改变任何架构可见结果。
// @agent-caution 本模块不接收 ROB 的 `wb_ready_o`：固定延迟流水的结果不能重放，
//   任何反压都无处停放。契约因此定为「ROB 完成口 8 条 + 无损」：`openpif_rob` 的
//   `wb_*_i` 已扩到 8 条，异常明细/CSR 写数据改为全相联侧表（见 openpif_rob 文件头），
//   所以 `wb_ready_o` 结构上恒 1（由 rename_top 引出供集成断言），本模块不能、
//   也不需要丢完成项。若将来执行级要加完成 skid buffer，ready 才有真实含义。
module openpif_wb_arb
  import openpif_params_pkg::*;
(
    // ---- 8 条写回总线：0..5 = w0..w5（int），6..7 = fw0/fw1（fp）-----------
    input  logic [7:0]                  wb_valid_i,
    input  logic [7:0][ROB_W-1:0]       wb_rob_tag_i,
    input  logic [5:0][PREG_W-1:0]      wb_int_preg_i,
    input  logic [1:0][7:0]              wb_fp_preg_i,   // = $clog2(PRF_FP_ENTRIES)
    input  logic [7:0][63:0]            wb_data_i,
    input  logic [7:0][4:0]             wb_fflags_i,
    input  logic [7:0]                  wb_exc_valid_i,
    input  logic [7:0][4:0]             wb_exc_cause_i,
    input  logic [7:0][VA_W-1:0]        wb_exc_tval_i,
    input  logic [7:0][63-VA_W:0]       wb_exc_tval_hi_i,   // I-206 P3：tval 高位
    input  logic [7:0]                  wb_exc_epc_v_i,     // I-206 P3：epc 取 tval
    input  logic [7:0]                  wb_ser_done_i,
    input  logic [7:0]                  wb_csr_en_i,
    input  logic [7:0][11:0]            wb_csr_addr_i,
    input  logic [7:0][63:0]            wb_csr_wdata_i,
    input  logic [7:0]                  wb_wr_preg_i,    // 该总线写 PRF
    input  logic [7:0]                  wb_lsq_i,        // 该总线更新 LSQ
    input  logic [7:0]                  wb_store_i,      // 纯 store 数据总线
    input  logic [7:0]                  flush_mask_i,    // 1 = 本拍取消该 lane

    // ---- PRF 整数写口（6）--------------------------------------------------
    output logic [5:0]                  prf_int_wr_en_o,
    output logic [5:0][PREG_W-1:0]      prf_int_wr_addr_o,
    output logic [5:0][63:0]            prf_int_wr_data_o,

    // ---- PRF 浮点写口（2）--------------------------------------------------
    output logic [1:0]                  prf_fp_wr_en_o,
    output logic [1:0][7:0]              prf_fp_wr_addr_o, // = $clog2(PRF_FP_ENTRIES)
    output logic [1:0][63:0]            prf_fp_wr_data_o,

    // ---- ROB 完成项（8 条，逐条交付）--------------------------------------
    output logic [7:0]                  rob_wb_valid_o,
    output logic [7:0][ROB_W-1:0]       rob_wb_tag_o,
    output logic [7:0][4:0]             rob_wb_fflags_o,
    output logic [7:0]                  rob_exc_valid_o,
    output logic [7:0][4:0]             rob_exc_cause_o,
    output logic [7:0][VA_W-1:0]        rob_exc_tval_o,
    output logic [7:0][63-VA_W:0]       rob_exc_tval_hi_o,
    output logic [7:0]                  rob_exc_epc_v_o,
    output logic [7:0]                  rob_ser_done_o,
    output logic [7:0]                  rob_csr_en_o,
    output logic [7:0][11:0]            rob_csr_addr_o,
    output logic [7:0][63:0]            rob_csr_wdata_o,

    // ---- LSQ 旁路（load/AMO 数据与 store 数据）-----------------------------
    output logic [7:0]                  lsq_wb_valid_o,
    output logic [7:0][ROB_W-1:0]       lsq_wb_tag_o,
    output logic [7:0][63:0]            lsq_wb_data_o,
    output logic [7:0]                  lsq_wb_is_fp_o,
    output logic [7:0]                  lsq_wb_is_store_o,

    // ---- CSR 单口汇总（最低编号 CSR 总线胜）--------------------------------
    output logic                        csr_wr_valid_o,
    output logic [11:0]                 csr_wr_addr_o,
    output logic [63:0]                 csr_wr_wdata_o,
    output logic [ROB_W-1:0]            csr_wr_rob_tag_o,

    // ---- 仲裁状态 ----------------------------------------------------------
    output logic [7:0]                  same_preg_conflict_o,
    output logic [3:0]                  prf_int_wr_cnt_o,
    output logic [1:0]                  prf_fp_wr_cnt_o,

    // ---- lane 局部「写 PRF」谓词（**不含同 preg 去重**）--------------------
    // 供 IQ 唤醒总线用（I-203）：`prf_int_wr_*_o` 带跨 lane 的同 preg 去重
    // （`int_dup` 比较其它 5 条 lane 的 `eff`/`preg`），而 lane0..3 的 `eff`/`preg`
    // 是**当拍发射的组合结果** ⇒ 经去重后的写使能再送回 IQ 选择逻辑就成组合环
    // （DC `OPT-150`/`OPT-314`）。唤醒只需要"本 lane 是否真的写 PRF"这个 lane 局部
    // 事实：同 preg 冲突时被压掉的 lane 与胜出 lane 的 `preg` 相同，唤醒效果一致，
    // 因此唤醒口径用本信号、PRF 写口仍用去重后的 `prf_int_wr_*_o`。
    output logic [7:0]                  wr_preg_lane_o
);


  // 写回总线数 / 整浮点拆分来自 params_pkg（WB_PORTS = WB_INT_PORTS+WB_FP_PORTS）：
  // 它由发射口（8）决定，**不随 CORE_WIDTH 变**（退休宽度与写回带宽是两回事）。
  localparam int INT_PORTS = WB_INT_PORTS;    // w0..w5
  localparam int FP_BASE   = WB_INT_PORTS;    // fw0 的 lane 编号

  logic [7:0] eff;

  // ---- 有效性：valid 且未被 flush 屏蔽 ------------------------------------
  always_comb begin
    eff = wb_valid_i & ~flush_mask_i;
  end

  // ---- PRF 整数写口：同 preg 低编号胜、x0/store 抑制 -----------------------
  logic int_dup;
  logic [5:0] conflict_int;

  always_comb begin
    prf_int_wr_en_o        = '0;
    prf_int_wr_addr_o      = '0;
    prf_int_wr_data_o      = '0;
    conflict_int           = '0;

    for (int w = 0; w < INT_PORTS; w++) begin
      prf_int_wr_addr_o[w] = wb_int_preg_i[w];
      prf_int_wr_data_o[w] = wb_data_i[w];

      int_dup = 1'b0;
      for (int v = 0; v < w; v++) begin
        if (eff[v] && wb_wr_preg_i[v] && !wb_store_i[v] &&
            (wb_int_preg_i[v] != '0) &&
            (wb_int_preg_i[v] == wb_int_preg_i[w]))
          int_dup = 1'b1;
      end

      prf_int_wr_en_o[w] = eff[w] && wb_wr_preg_i[w] && !wb_store_i[w] &&
                           (wb_int_preg_i[w] != '0) && !int_dup;
      if (int_dup && eff[w] && wb_wr_preg_i[w] && !wb_store_i[w])
        conflict_int[w] = 1'b1;
    end
  end

  // ---- 唤醒口径：lane 局部「写 PRF」谓词（I-203）--------------------------
  // **必须单独一个 always_comb**：Verilator 的组合环分析按「变量块」粒度，同一个
  // always_comb 的全部输出被当成依赖它的全部输入。若与上面的去重链写在同一块里，
  // `int_dup`（要读其它 lane 的 `eff`/`preg`，那些是当拍发射的组合结果）就会被
  // 连到 `wr_preg_lane_o` 上 ⇒ 唤醒总线绕回 IQ 选择逻辑，报出 UNOPTFLAT（以及 DC
  // 综合后的真环 `OPT-150`/`OPT-314`）。拆块后每个 lane 的唤醒只依赖本 lane 的位。
  always_comb begin
    for (int w = 0; w < INT_PORTS; w++)
      wr_preg_lane_o[w] = wb_valid_i[w] && !flush_mask_i[w] &&
                          wb_wr_preg_i[w] && !wb_store_i[w] &&
                          (wb_int_preg_i[w] != '0);
    // fp 两条 lane（fw0/fw1）：f0 是真实寄存器，无 x0 抑制规则。
    for (int g = 0; g < 2; g++)
      wr_preg_lane_o[FP_BASE+g] = wb_valid_i[FP_BASE+g] && !flush_mask_i[FP_BASE+g] &&
                                  wb_wr_preg_i[FP_BASE+g] && !wb_store_i[FP_BASE+g];
  end

  // ---- PRF 浮点写口：fw0 优先 --------------------------------------------
  logic fp_dup;
  logic conflict_fp;

  always_comb begin
    fp_dup = eff[FP_BASE] && wb_wr_preg_i[FP_BASE] && !wb_store_i[FP_BASE] &&
             eff[FP_BASE+1] && wb_wr_preg_i[FP_BASE+1] && !wb_store_i[FP_BASE+1] &&
             (wb_fp_preg_i[0] == wb_fp_preg_i[1]);

    prf_fp_wr_addr_o[0] = wb_fp_preg_i[0];
    prf_fp_wr_addr_o[1] = wb_fp_preg_i[1];
    prf_fp_wr_data_o[0] = wb_data_i[FP_BASE];
    prf_fp_wr_data_o[1] = wb_data_i[FP_BASE+1];

    prf_fp_wr_en_o[0] = eff[FP_BASE] && wb_wr_preg_i[FP_BASE] &&
                        !wb_store_i[FP_BASE];
    prf_fp_wr_en_o[1] = eff[FP_BASE+1] && wb_wr_preg_i[FP_BASE+1] &&
                        !wb_store_i[FP_BASE+1] && !fp_dup;

    conflict_fp = fp_dup;
  end

  assign same_preg_conflict_o = {conflict_fp, 1'b0, conflict_int};

  // ---- 写口计数（PMU/断言用）---------------------------------------------
  always_comb begin
    prf_int_wr_cnt_o = '0;
    for (int w = 0; w < INT_PORTS; w++)
      prf_int_wr_cnt_o = prf_int_wr_cnt_o + {3'b0, prf_int_wr_en_o[w]};

    prf_fp_wr_cnt_o = '0;
    for (int w = 0; w < 2; w++)
      prf_fp_wr_cnt_o = prf_fp_wr_cnt_o + {1'b0, prf_fp_wr_en_o[w]};
  end

  // ---- ROB：8 条完成项逐条交付（flush 屏蔽，不做同 preg 合并）--------------
  assign rob_wb_valid_o  = eff;
  assign rob_wb_tag_o    = wb_rob_tag_i;
  assign rob_wb_fflags_o = wb_fflags_i;
  assign rob_exc_valid_o = wb_exc_valid_i & eff;
  assign rob_exc_cause_o = wb_exc_cause_i;
  assign rob_exc_tval_o  = wb_exc_tval_i;
  assign rob_exc_tval_hi_o = wb_exc_tval_hi_i;
  assign rob_exc_epc_v_o  = wb_exc_epc_v_i;
  assign rob_ser_done_o  = wb_ser_done_i & eff;
  assign rob_csr_en_o    = wb_csr_en_i & eff;
  assign rob_csr_addr_o  = wb_csr_addr_i;
  assign rob_csr_wdata_o = wb_csr_wdata_i;

  // ---- LSQ 旁路：内存类总线（load/AMO 结果、store 数据）-------------------
  always_comb begin
    lsq_wb_valid_o    = '0;
    lsq_wb_tag_o      = '0;
    lsq_wb_data_o     = '0;
    lsq_wb_is_fp_o    = '0;
    lsq_wb_is_store_o = '0;
    for (int w = 0; w < WB_PORTS; w++) begin
      lsq_wb_valid_o[w]    = eff[w] && (wb_lsq_i[w] || wb_store_i[w]);
      lsq_wb_tag_o[w]      = wb_rob_tag_i[w];
      lsq_wb_data_o[w]     = wb_data_i[w];
      lsq_wb_is_fp_o[w]    = (w >= FP_BASE);
      lsq_wb_is_store_o[w] = wb_store_i[w];
    end
  end

  // ---- CSR：从 CSR 类总线中选最低编号一条 ---------------------------------
  logic       csr_sel_v;
  logic [2:0] csr_sel;

  always_comb begin
    csr_sel_v = 1'b0;
    csr_sel   = '0;
    for (int w = 0; w < WB_PORTS; w++) begin
      if (!csr_sel_v && eff[w] && wb_csr_en_i[w]) begin
        csr_sel_v = 1'b1;
        csr_sel   = 3'(w);
      end
    end

    csr_wr_valid_o   = csr_sel_v;
    csr_wr_addr_o    = csr_sel_v ? wb_csr_addr_i[csr_sel]  : 12'd0;
    csr_wr_wdata_o   = csr_sel_v ? wb_csr_wdata_i[csr_sel] : 64'd0;
    csr_wr_rob_tag_o = csr_sel_v ? wb_rob_tag_i[csr_sel]   : '0;
  end

endmodule
