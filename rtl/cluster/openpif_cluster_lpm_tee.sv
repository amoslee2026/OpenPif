// openpif_cluster_lpm_tee.sv — cluster 低功耗 / TEE pad 层（SI-B5/B6/B7）
//
// 职责（只做 pad 口径的汇聚与扇出，不含核内语义）
//   1) 低功耗状态：把每核的 `core_lpmd_b[1:0]` 原样引出（`LPM_EN=1`）；
//      `LPM_EN=0`（默认）恒 `2'b11`，与未接端口前逐位等价。
//   2) `cpu_pad_no_op`：所有核 `lpmd_b==2'b00` 且每核 L2 都无在飞（`busy` 低）
//      时有效；`LPM_EN=0` 恒 0。
//   3) L2 flush 四相握手（集 §9.2.4 p76）：`pad_cpu_l2cache_flush_req` 扇出到
//      各核；`cpu_pad_l2cache_flush_done` = req 保持期间所有核的 `flush_done`
//      同时有效（核内 done 已含 `cmo_done && !busy`）。req 拉低后本层下一拍
//      done 即落低（纯组合 AND，无锁存）。
//   4) `pad_core(x)_iso_en`：手册明确「CPU 内部没有任何逻辑，为 SoC 预留」，
//      本层只接收并汇聚到 unused 观测（不产生功能副作用）。
//   5) TEE（集 §4.10 p46）：`pad_cpu_mdbgen`/`pad_cpu_zdbgen[15:0]` 扇出到
//      各核；`core(x)_pad_zoneid[3:0]`、`core(x)_pad_par_violation[4:0]` 原样
//      引出。`TEE_EN=0`（默认）时 mdbgen=1、zdbgen=16'hFFFF（全放行，保持
//      现有行为），zoneid/par_violation 恒 0（手册复位值）。
//
// 端口极性 / 复位值（集 表 4.9 p46、表 4.10 p46）
//   core(x)_pad_lpmd_b   O 初值 2'b11（normal）
//   cpu_pad_no_op        O 初值 1'b0
//   flush_req            I 高有效；flush_done O 初值 1'b0
//   mdbgen/zdbgen        I；zoneid/par_violation O 初值 0
//
// @spec-ref spec/design/soc_integration.md §1.8 §1.9 §3 SI-B5/B6/B7
// @spec-ref inputs_docs/integration_manual_r2s1/integration_manual_r2s1.md
//           §4.8（p46）、§4.9（p46）、§9.1–§9.3（p74–p77）
module openpif_cluster_lpm_tee
  import openpif_params_pkg::*;
#(
    parameter int unsigned N_CORES = 1,
    // 0（默认）= pad 低功耗端口保持既有常量行为；1 = 启用核侧状态/握手。
    parameter bit LPM_EN = 1'b0,
    // 0（默认）= TEE pad 全放行（mdbgen=1、zdbgen=全 1）；1 = 由 pad 控制。
    parameter bit TEE_EN = 1'b0
) (
    input  logic                      clk_i,
    input  logic                      rst_n_i,

    // ---- LPM pad 侧 ------------------------------------------------------
    input  logic                      pad_flush_req_i,
    input  logic                      pad_l2cache_init_disable_i,
    input  logic [N_CORES-1:0]        pad_iso_en_i,
    output logic [N_CORES-1:0][1:0]   core_lpmd_o,
    output logic                      no_op_o,
    output logic                      flush_done_o,

    // ---- LPM 核侧（未接核时由上层 tie 常量）------------------------------
    input  logic [N_CORES-1:0][1:0]   core_lpmd_i,
    input  logic [N_CORES-1:0]        core_l2_busy_i,
    input  logic [N_CORES-1:0]        core_flush_done_i,
    output logic [N_CORES-1:0]        core_flush_req_o,
    output logic [N_CORES-1:0]        core_init_disable_o,

    // ---- TEE pad 侧 ------------------------------------------------------
    input  logic                      pad_mdbgen_i,
    input  logic [15:0]               pad_zdbgen_i,
    output logic [N_CORES-1:0][3:0]   core_zoneid_o,
    output logic [N_CORES-1:0][4:0]   core_par_violation_o,
    // 全 cluster 篡改指示 OR（手册表 4.10：「集成可将各 bit 做 OR」后接复位逻辑）
    output logic                      par_violation_o,

    // ---- TEE 核侧 --------------------------------------------------------
    input  logic [N_CORES-1:0][3:0]   core_zoneid_i,
    input  logic [N_CORES-1:0][4:0]   core_par_violation_i,
    output logic                      core_mdbgen_o,
    output logic [15:0]               core_zdbgen_o
);

  // =========================================================================
  // 1. 低功耗状态汇聚
  // =========================================================================
  logic core_all_sleep;   // 每个核都报告 lpmd_b==2'b00
  logic core_l2_idle;     // 每个核的 L2 都无在飞传输

  always_comb begin
    core_all_sleep = 1'b1;
    core_l2_idle   = 1'b1;
    for (int c = 0; c < N_CORES; c++) begin
      core_all_sleep &= (core_lpmd_i[c] == 2'b00);
      core_l2_idle    &= ~core_l2_busy_i[c];
    end
  end

  // lpmd_b：LPM_EN=0 时恒 2'b11（normal），与加端口前等价。
  assign core_lpmd_o = LPM_EN ? core_lpmd_i : {N_CORES{2'b11}};

  // no_op：全核低功耗 且 全核 L2 空闲；未启用时恒 0（手册初值）。
  assign no_op_o = LPM_EN && core_all_sleep && core_l2_idle;

  // flush 请求扇出：SoC 的 req 是电平（保持到 done 有效），各核同时收到。
  assign core_flush_req_o = {N_CORES{LPM_EN && pad_flush_req_i}};

  // done：req 保持期间所有核握手完成才有效；req 拉低后组合立即落低。
  logic core_flush_all_done;
  always_comb begin
    core_flush_all_done = 1'b1;
    for (int c = 0; c < N_CORES; c++) core_flush_all_done &= core_flush_done_i[c];
  end
  assign flush_done_o = LPM_EN && pad_flush_req_i && core_flush_all_done;

  // L2 init 旁路：pad 引脚直接扇出（SI-B6）。默认引脚为 0 ⇒ 既有 INIT 行为。
  assign core_init_disable_o = {N_CORES{pad_l2cache_init_disable_i}};

  // iso_en 在 CPU 内部无逻辑（手册表 4.9）：仅接收，聚合到 unused 观测。
  logic unused_iso_en;
  assign unused_iso_en = ^pad_iso_en_i;

  // =========================================================================
  // 2. TEE pad 扇出 / 汇聚
  // =========================================================================
  // TEE_EN=0：安全调试全放行（mdbgen=1、zdbgen=全 1），zone/par 观测恒 0。
  assign core_mdbgen_o = TEE_EN ? pad_mdbgen_i : 1'b1;
  assign core_zdbgen_o = TEE_EN ? pad_zdbgen_i : 16'hFFFF;

  assign core_zoneid_o        = TEE_EN ? core_zoneid_i        : {N_CORES{4'd0}};
  assign core_par_violation_o = TEE_EN ? core_par_violation_i : {N_CORES{5'd0}};

  // 手册表 4.10：集成可把各核 `par_violation` 各 bit 做 OR 后接系统复位逻辑。
  // `TEE_EN=0` 时本层不引出（恒 0），与未加该端口前等价。
  logic par_any;
  always_comb begin
    par_any = 1'b0;
    for (int c = 0; c < N_CORES; c++) par_any |= core_par_violation_o[c];
  end
  assign par_violation_o = TEE_EN && par_any;

  // =========================================================================
  // 3. SIM 不变式（SVA；VCS 默认检查，Verilator 需 --assert）
  // =========================================================================
`ifndef SYNTHESIS
  for (genvar g_chk = 0; g_chk < N_CORES; g_chk++) begin : g_chk_sva
    // lpmd_b 只有两个合法编码：00=低功耗、11=normal。
    assert property (@(posedge clk_i) disable iff (!rst_n_i)
        ((core_lpmd_o[g_chk] == 2'b00) || (core_lpmd_o[g_chk] == 2'b11)))
      else $error("cluster_lpm_tee: core %0d lpmd_b=%b is not 00/11",
                  g_chk, core_lpmd_o[g_chk]);

    // no_op 有效 ⇒ 该核必须已报告低功耗。
    assert property (@(posedge clk_i) disable iff (!rst_n_i)
        (no_op_o |-> (core_lpmd_i[g_chk] == 2'b00)))
      else $error("cluster_lpm_tee: no_op asserted while core %0d is not asleep", g_chk);
  end

  // flush_done 不得在 req 为低时有效（手册：req 拉低后下一拍 done 落低）。
  assert property (@(posedge clk_i) disable iff (!rst_n_i)
      (flush_done_o |-> pad_flush_req_i))
    else $error("cluster_lpm_tee: flush_done asserted without pad_flush_req");
`endif

endmodule
