// openpif_lsu_dtlb_ports.sv — LSU ↔ DTLB 三端口前端（台账 I-104）
//
// RVV S3 追加：向量访存组引擎的翻译请求**共享端口 2**（不新增第 4 口）。
//   优先级 scalar 在途 > scalar 本拍 store > 向量；向量在途用独立 `vec_os_*`
//   记录并按 `resp_tval` 归属（memory.md §19.2）。
//
// 职责
//   把 LSU 两条访存 lane 的候选访问映射到 `openpif_dtlb` 的 3 个查找端口
//   （端口 0/1 = 两个 load lane，端口 2 = 本拍唯一那条 store/AMO），并给出
//   「本 lane 的翻译结果本拍是否可用」。翻译本身、权限、PMA 属性、页故障全在
//   DTLB/MMU 里，本模块只做端口映射与握手适配。
//
// 端口映射（memory.md §12，DTLB 只有 1 个 store/AMO 端口）
//   * `lane_store_i[l]=1` 的 lane 用端口 2；`lane0` 优先，`lane1` 的 store 在同拍
//     `lane0` 也占端口 2 时**不发请求**（LSU 相应地把 lane1 的发射压后一拍 ⇒
//     2 store/拍降为 1 store/拍；store 写回本来就是串行的，单条吞吐不变）。
//   * 其余（load / LR / LQ 重放）lane[l] 用端口 l。
//
// 握手（DTLB 模块头 I-5 / I-6）
//   * 命中：`resp_valid` 与 `req_valid` **同拍** ⇒ `xlate_ok_o[l]` 同拍为 1，
//     LSU 的「I1 组合翻译 → E1 寄存 PA」不添气泡。
//   * 未命中：`req_valid && req_ready` 那拍 DTLB 受理，本模块记下（端口, VA）并
//     **保持** `req_valid`/VA 直到响应，满足 I-5「在途期间 VA/ACC 不变」。
//   * 响应不带 tag（I-6）：用 `resp_tval_o`（= 该端口当前/在途请求的 VA）与候选
//     VA 比对，只取属于本 lane 当前访问的响应；陈旧响应（被 flush 掉的访问的迟到
//     响应）在这里被丢弃，不会写到别的 lane/别的访问上。
//   * 在途期间候选 VA 变了（被 flush 后换了新指令）：本模块**先停发** `req_valid`
//     （`os_va` 与候选不符），等旧响应清掉在途位后再为新 VA 发请求 —— 既不放任
//     VA 变化违例，也不会拿错 PA。
//
// 关键不变量
//   I-1 每个端口每拍至多 1 笔请求；`os_v_q[p]` 为 1 期间该端口只接受「同 VA」的
//       请求（保证 I-5）。
//   I-2 `xlate_ok_o[l]` 为 1 时 `xlate_*_o[l]` 才是有效结果；`lane_need_i[l]=0`
//       （本地故障 / AMO 读旧值）时 `xlate_ok_o[l]` 恒 1 且输出按 VA 直通占位。
//   I-3 本模块不产生任何状态机的「等待标志」：DTLB 自己保存未命中状态，LSU 只需
//       在 `xlate_ok_o[l]=0` 时不推进该 lane（发射口保持 valid）。
//
// 面积/时序
//   3 组端口 mux + 每位 3 bit 的在途 VA 寄存器（2×39 flop），无阵列、无加法器；
//   关键路径是 `req_va_mux → DTLB CAM/PMA → xlate_pa`，与本模块的组合逻辑叠加
//   只有 mux 一级（DTLB 侧 E2 预算不变）。
//
// @spec-ref spec/design/microarch/memory.md §12（DTLB 端口/命中延时）
// @spec-ref spec/design/microarch/interface.md §3（LSU/TLB 端口职责）
// @spec-ref plan/wiring_req/mmu_lsu_wiring.md §3（LSU 侧接线规格）
// @agent-caution 同拍两条 store 的第二条**必须**由 LSU 侧压后：本模块只保证
//   「端口 2 每拍一笔」，不负责保存被压后的那条；LSU 的 `issue_ready_o[1]`
//   在 `store_port_busy_o=1`（lane0 占端口 2）时必须为 0。
module openpif_lsu_dtlb_ports
  import openpif_params_pkg::*;
  import openpif_mmu_pkg::*;
(
    input  logic                    clk_i,
    input  logic                    rst_n_i,
    // ---- 每 lane 的候选访存（LSU 已按优先级选好来源）-----------------------
    // `lane_v_i`   = 本 lane 本拍有一条要落地的访存 op；
    // `lane_need_i`= 该 op 需要 DTLB 翻译（= 无本地故障；AMO 读旧值 PA 已知 ⇒ 0）；
    // `lane_acc_i` = MMU_ACC_LOAD / MMU_ACC_STORE / MMU_ACC_AMO。
    input  logic [1:0]              lane_v_i,
    input  logic [1:0][VA_W-1:0]    lane_va_i,
    input  logic [1:0]              lane_store_i,
    input  logic [1:0]              lane_need_i,
    input  logic [1:0][1:0]         lane_acc_i,
    // ---- DTLB 查找端口 -----------------------------------------------------
    output logic [2:0]              dtlb_req_valid_o,
    input  logic [2:0]              dtlb_req_ready_i,
    output logic [2:0][VA_W-1:0]    dtlb_req_va_o,
    output logic [2:0][1:0]         dtlb_req_acc_o,
    input  logic [2:0]              dtlb_resp_valid_i,
    input  logic [2:0][PA_W-1:0]    dtlb_resp_pa_i,
    input  logic [2:0][1:0]         dtlb_resp_fault_i,
    input  logic [2:0][4:0]         dtlb_resp_cause_i,
    input  logic [2:0][VA_W-1:0]    dtlb_resp_tval_i,
    input  logic [2:0][5:0]         dtlb_resp_attr_i,
    // ---- 每 lane 翻译结果（`cacheable`/`io` 语义见 openpif_mmu_pkg）---------
    output logic [1:0]              xlate_ok_o,
    output logic [1:0][PA_W-1:0]    xlate_pa_o,
    output logic [1:0][1:0]         xlate_fault_o,   // MMU_OK / MMU_ACCESS / MMU_PAGE
    output logic [1:0][4:0]         xlate_cause_o,
    output logic [1:0][VA_W-1:0]    xlate_tval_o,
    output logic [1:0][5:0]         xlate_attr_o,    // {cacheable,uncached,io,idem,shareable,wa}
    // ---- 端口 2（store/AMO）本拍归 lane0 ⇒ LSU 压后 lane1 的 store -----------
    output logic                    store_port_busy_o,
    // ---- RVV S3：向量访存组引擎的翻译口（**共享**端口 2，不加第 4 口）------
    //   优先级：scalar 端口 2 在途 > scalar 本拍 store > 向量。向量引擎只在
    //   「标量流水静默 + SQ 已排空」时工作（LSU 侧 `vec_blk`），因此正常情况
    //   下不会与 scalar 抢端口；抢到时 scalar 的 store 被压后（其 `xlate_ok_o`
    //   为 0 ⇒ `issue_ready`/drain 保持），不发生语义冲突。
    //   握手与 DTLB I-5/I-6 相同：命中同拍 `vec_ok_o`；未命中由本模块持有
    //   （`vec_os_*`）直到响应，响应按 tval 匹配归属。
    input  logic                    vec_v_i,
    input  logic [VA_W-1:0]         vec_va_i,
    input  logic [1:0]              vec_acc_i,
    output logic                    vec_ok_o,
    output logic [PA_W-1:0]         vec_pa_o,
    output logic [1:0]              vec_fault_o,
    output logic [4:0]              vec_cause_o,
    output logic [VA_W-1:0]         vec_tval_o,
    output logic [5:0]              vec_attr_o
);

  localparam int LANES      = 2;
  localparam int PORTS      = 3;
  localparam int STORE_PORT = 2;

  // ---- 每个端口本拍想发什么 ----------------------------------------------
  logic [PORTS-1:0]            want;
  logic [PORTS-1:0][VA_W-1:0]  want_va;
  logic [PORTS-1:0][1:0]       want_acc;
  logic [PORTS-1:0]            drive;
  logic                        l0_store_like;
  logic                        l1_store_like;
  // RVV S3：向量翻译在端口 2 上的归属/在途状态（与 scalar 的在途寄存器同构）
  logic                        vec_os_v_q;
  logic [VA_W-1:0]             vec_os_va_q;
  logic [1:0]                  vec_os_acc_q;
  logic                        vec_p2_use;
  logic [VA_W-1:0]             vec_p2_va;
  logic [1:0]                  vec_p2_acc;
  // 在途请求寄存器（DTLB 已受理、响应未到）：声明必须在下方 always_comb 之前
  // （VCS 对 use-before-decl 直接 Error-[IND]；Verilator 只告警）
  logic [PORTS-1:0]            os_v_q;
  logic [PORTS-1:0][VA_W-1:0]  os_va_q;

  assign l0_store_like = lane_v_i[0] && lane_need_i[0] && lane_store_i[0];
  assign l1_store_like = lane_v_i[1] && lane_need_i[1] && lane_store_i[1];

  always_comb begin
    want     = '0;
    want_va  = '0;
    want_acc = '0;
    // 端口 0/1：非 store 的 lane（load / LR / LQ 重放）
    if (lane_v_i[0] && lane_need_i[0] && !lane_store_i[0]) begin
      want[0]     = 1'b1;
      want_va[0]  = lane_va_i[0];
      want_acc[0] = lane_acc_i[0];
    end
    if (lane_v_i[1] && lane_need_i[1] && !lane_store_i[1]) begin
      want[1]     = 1'b1;
      want_va[1]  = lane_va_i[1];
      want_acc[1] = lane_acc_i[1];
    end
    // ---- 端口 2 归属：vec 在途 > scalar lane0 > scalar lane1 > vec 新发 ------
    //   `vec_p2_use` 是「本拍端口 2 由向量驱动」的唯一真值（含 vec 在途保持）。
    vec_p2_use = 1'b0;
    vec_p2_va  = vec_va_i;
    vec_p2_acc = vec_acc_i;
    if (vec_os_v_q) begin
      vec_p2_use = 1'b1;                       // 未命中已受理：保持 VA 到响应
      vec_p2_va  = vec_os_va_q;
      vec_p2_acc = vec_os_acc_q;
    end else if (!os_v_q[STORE_PORT] && !l0_store_like && !l1_store_like &&
                 vec_v_i) begin
      vec_p2_use = 1'b1;                       // scalar 端口空闲：接向量新请求
    end

    if (vec_p2_use) begin
      want[2]     = 1'b1;
      want_va[2]  = vec_p2_va;
      want_acc[2] = vec_p2_acc;
    end else if (l0_store_like) begin
      want[2]     = 1'b1;
      want_va[2]  = lane_va_i[0];
      want_acc[2] = lane_acc_i[0];
    end else if (l1_store_like) begin
      want[2]     = 1'b1;
      want_va[2]  = lane_va_i[1];
      want_acc[2] = lane_acc_i[1];
    end
  end

  // ---- 在途请求（DTLB 已受理、响应未到）：必须保持 VA（DTLB I-5）----------
  // （os_v_q/os_va_q 的声明已上移到首次使用之前）

  always_comb begin
    for (int p = 0; p < PORTS; p++) begin
      // 端口上没有在途请求，或本拍候选 VA 与在途 VA 相同 ⇒ 可以驱动/继续保持；
      // 否则先停发，等在途响应把 `os_v_q` 清掉（不能在 DTLB 里换 VA）。
      drive[p] = want[p] && (!os_v_q[p] || (os_va_q[p] == want_va[p]));
    end
    // 注：响应拍**不**额外压低 `drive`。真实 DTLB 在该拍已用填充项可命中，
    // 同 VA 的重复查找是同拍命中（零代价），压低反而会在命中路径上引入
    // `resp_valid → drive` 的组合环（Verilator UNOPTFLAT 实测）。
  end

  assign dtlb_req_valid_o = drive;
  // valid=0 时 VA/ACC 是无关值；不做门控，避免在命中路径上多一级 mux。
  assign dtlb_req_va_o    = want_va;
  assign dtlb_req_acc_o   = want_acc;

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      os_v_q  <= '0;
      os_va_q <= '0;
      vec_os_v_q  <= 1'b0;
      vec_os_va_q <= '0;
      vec_os_acc_q <= '0;
    end else begin
      for (int p = 0; p < PORTS; p++) begin
        // 端口 2 由向量驱动时，scalar 的在途寄存器不得记录该事务（归属分离：
        // 向量在途在 `vec_os_*` 里，响应按 tval 各自匹配）。
        if (p == STORE_PORT && vec_p2_use) begin
          os_v_q[p] <= 1'b0;
        end else if (dtlb_resp_valid_i[p]) begin
          os_v_q[p] <= 1'b0;                 // 响应已到（无论本拍是否取用）
        end else if (drive[p] && dtlb_req_ready_i[p]) begin
          os_v_q[p]  <= 1'b1;                // 未命中：DTLB 受理，保持到响应
          os_va_q[p] <= want_va[p];
        end
      end
      // 向量在途：只在「vec 驱动端口 2 被受理且本拍无响应」时置位；响应按 tval
      // 归属清除（scalar 的在途清除保持原样，不受向量响应影响 —— 两者互斥）。
      if (vec_p2_use && dtlb_req_ready_i[STORE_PORT] &&
          !dtlb_resp_valid_i[STORE_PORT]) begin
        vec_os_v_q   <= 1'b1;
        vec_os_va_q  <= vec_p2_va;
        vec_os_acc_q <= vec_p2_acc;
      end else if (dtlb_resp_valid_i[STORE_PORT] &&
                   (dtlb_resp_tval_i[STORE_PORT] == vec_p2_va)) begin
        vec_os_v_q <= 1'b0;
      end
    end
  end

  // ---- 每 lane 的结果 -----------------------------------------------------
  always_comb begin
    for (int l = 0; l < LANES; l++) begin
      // store 类一律走端口 2（AMO/SC 与普通 store 共用）
      automatic int p = (lane_store_i[l] && lane_need_i[l]) ? STORE_PORT : l;
      automatic logic need = lane_v_i[l] && lane_need_i[l];

      // 命中同拍 ok；未命中要靠响应拍。tval 比对丢弃不属于本 lane 当前 VA 的
      // 陈旧响应（含 lane1 store 被 lane0 占用端口 2 时收到的别的 VA 的响应）。
      xlate_ok_o[l] = !need ||
                      (dtlb_resp_valid_i[p] &&
                       (dtlb_resp_tval_i[p] == lane_va_i[l]));

      if (!need) begin
        xlate_pa_o[l]    = {{(PA_W-VA_W){1'b0}}, lane_va_i[l]};
        xlate_fault_o[l] = MMU_OK;
        xlate_cause_o[l] = 5'd0;
        xlate_tval_o[l]  = lane_va_i[l];
        xlate_attr_o[l]  = 6'b1_0_0_1_0_0;   // 可缓存（本地故障 op 不使用）
      end else begin
        xlate_pa_o[l]    = dtlb_resp_pa_i[p];
        xlate_fault_o[l] = dtlb_resp_fault_i[p];
        xlate_cause_o[l] = dtlb_resp_cause_i[p];
        xlate_tval_o[l]  = dtlb_resp_tval_i[p];
        xlate_attr_o[l]  = dtlb_resp_attr_i[p];
      end
    end
  end

  // 向量占用端口 2 时同时压后两条 scalar store（lane0 的 tlb_ok 自然为 0，
  // lane1 靠本信号在 `pre_ok` 里被挡）。
  assign store_port_busy_o = l0_store_like | vec_p2_use;

  // ---- 向量翻译结果 -------------------------------------------------------
  assign vec_ok_o    = vec_p2_use && dtlb_resp_valid_i[STORE_PORT] &&
                       (dtlb_resp_tval_i[STORE_PORT] == vec_p2_va);
  assign vec_pa_o    = dtlb_resp_pa_i[STORE_PORT];
  assign vec_fault_o = dtlb_resp_fault_i[STORE_PORT];
  assign vec_cause_o = dtlb_resp_cause_i[STORE_PORT];
  assign vec_tval_o  = dtlb_resp_tval_i[STORE_PORT];
  assign vec_attr_o  = dtlb_resp_attr_i[STORE_PORT];

endmodule
