// openpif_core_top.sv — OPENPIF 核顶层集成（只做连线与参数，不含指令语义）
//
// 结构（自左向右）
//   frontend(fetch_top + bpu_top) → FTQ → rename_top(含 ROB) → issue_top
//   → exec_top / mdu_top / fpu_top / prf → lsu → l2_top(内含 openpif_bus)
//   旁路控制：csr / trap / pmp / sfence；提交控制：wb_arb / retire / flush_ctrl / suq
//
// flush：全局只有 `openpif_flush_ctrl` 的一条广播；停顿由各 block 的 valid/ready 产生。
//
// 芯片边界
//   clk_i / sys_clk_i / rst_n + ACE-lite(AXI4) 主口 + 中断/计时/调试桩 + 退休 trace。
//
// 本文件内的集成适配器（结构性映射，不含指令语义）
//   A1 decode（openpif_decode 6 lane → uop_t）  A2 issue P0..P7 → exec/MDU/FPU/LSU
//   A3 写回合流（wb_arb 6 条 int lane）  A4 L1I fill  A5 L2 请求仲裁
//
// ============================================================================
// WAIT 列表（接口缺口；本文件只做占位连线，等对应 owner 补端口后再连接）
// ============================================================================
// WAIT(exec, exec_top.redirect_ftq_id_o, FTQ 部分重定向需要分支所属组的 ftq_id；
//      exec 只输出 br_id/rob_tag。
//      **I-58 已闭合**：E1 mispredict 的 FTQ 作废不再整窗置 seen，rename 用
//      `flush_tag` 在 FTQ 窗口内重建该分支所属组的 id（组首 tag 映射）并按
//      `[redir_id, tail)` 精确作废（只在窗口内、且不比重定向组更老）。exec 端口
//      若将来导出真 id，可直接替换这份重建。**前端 F3 精预测改道已按 id 精确
//      作废**：它自带"错误路径最老组"的 ftq_id（F2 级），不需要 exec 的端口，
//      见下面第 3.1 节。
// F3 精预测（TAGE 方向 / FTB 目标 / br_mask / br_slots）—— **已闭合（I-52）**：
//      本文件把整束接进 fetch_top：F2 级流水索引流改为"停顿期间指向 F2 的组"
//      （TAGE/ITTAGE 的读在 F1 发、F3 比较，索引流必须与 F3 的组同源），F3 定案拍
//      由 fetch_pipe 用 `o_f3_br_mask` 定组内截断点、与随组携带的 F1 预测不一致时
//      发一次 F3 改道（pc_gen 选目标，优先级低于 trap/E1），并经 FTQ 的 redir 口
//      按 ftq_id 作废年轻组、按 id 回填预测快照。`o_f3_way_pred`/`o_f3_ras_action`
//      仍无消费者（路预测属暂停的 way-predictor 分支；RAS 的权威更新在 E1+1），
//      接进 unused_bits1 保留。

// WAIT(frontend, bpu.e1_meta provider/alt/ctr/fold/btb_way) —— **已闭合（I-25）**：
//      BPU 在 F3 生成每组预测快照（`o_f3_meta`，4 块 × 20 b + fold 40 b + valid），
//      经 FTQ 的 meta 通道（`meta_upd_*` 回填 / `e1_id_i`→`e1_meta_o` 回读）送到
//      E1 的 `bpu_e1_meta`；`is_call/is_ret/ftq_id` 走 IQ BR 分区的 pred side-band。
// WAIT(rename, bpu.i_chk_valid/br_id, checkpoint 分配事件不在 rename_top 端口上；接 '0)
// 已清（I-132）：`mdu_pkg::mdu_op_e` 已加宽到 5 bit（0..15 不动，追加 MAC/CMOV 的
//      16..23），`core_top` 按整宽透传 `uop_t.mdu_op[4:0]`，不再是「4 b 枚举 + 高
//      1 位恒 0」的临时口径。
// WAIT(uop_t, cmp_sel / int_signed / int_w[1:0] / neg_prod / neg_add 未携带：
//      FP 比较三选一、fcvt 整数宽/符号、fnmsub/fnmadd 语义仍缺)
// WAIT(uop_t/bpu, br_pred_taken/br_pred_target 未随 uop 下传（只影响 mispredict 率）)
//      I-18 契约（最小载体，需 uop_t/iq_entry_t owner 落地两处改动）：
//        1) `uop_t` 增 `pred_taken`(1) + `pred_target`(VA_W-1，2 B 粒度) 两个字段，
//           在 A1（decode 入口）由前端随 uop 束给出：取指组内该 PC 覆盖的
//           **F1 预测**（uBTB/快速跳转对 → 上面 `fe_bpu_pred_*`）。同一组只有一个
//           taken 项时命中它的就是预测分支；没有 taken 项则 pred_taken=0。
//        2) `iq_entry_t` + `iq_to_uop` 透传这两个字段（IQ 现在只搬 fu/寄存器/立即数，
//           漏掉任何字段 exec 侧就只能看到 0）。
//      接上后 `ebr_pred_taken/ebr_pred_target`（本文件 A2）与 `bpu_e1_meta
//      .pred_taken/.pred_target` 同时有源：前者让 branch 单元不再把每个 taken 分支
//      都判成 mispredict，后者让 BPU 的 F1 命中率统计/训练样本可用。
//      provider/alt/ctr/fold 等 bpu_meta_t 字段属 TAGE 训练保真度，可在同一束里
//      后续扩（FTQ meta 通道 `alloc_meta_i/ren_meta_o` 已预留在 openpif_ftq 上，
//      更适合放"每组一份"的 TAGE 观测快照；uop 只带 per-branch 的 taken/target）。
// WAIT(exec, branch program-seq, bpu_top.i_e1_seq/i_restore_seq 无程序序来源；
//      core_top 用单调 4 位入队计数器 + restore_seq=0（保守作废训练）)
// WAIT(issue, issue_top.disp_ready_o, rename 需要 ren_ready_i；issue_top 无接收端
//      ready（只有 free_o 信用）；现 ren_ready_i 恒 1)
// WAIT(csr, csr 读查询口, openpif_csr 只有提交口一个地址入口；ex_sys 的读探针
//      复用该口（op=NOP）：retire 提交优先，同拍真实提交 + 探针时探针读数不可用)
// WAIT(csr, csr.pmp_csr_*, pmp 的 CSR 从口在 csr 上没有转发口；现由 retire 的
//      CSR 提交直连 pmp)
// WAIT(wb_arb, wb_arb.ROB_W, wb_arb 的 ROB_W=8 而 issue_top.wb_tag_i 为 9 位；
//      core_top 在 issue 侧零扩展（tag 高位恒 0），不改 block)
// DONE(mmu, lsu.dtlb_req_*)：DTLB 3 端口已由 LSU（`openpif_lsu_dtlb_ports`）驱动，
//      数据访存的 PA/属性/故障全部来自翻译；见 plan/wiring_req/mmu_lsu_wiring.md
// DONE(mmu, lsu.ptw_req/rsp)：PTW 走查经 LSU 的只读 probe 口（见 “PTW 访存口” 段）
// WAIT(mmu, csr.pmp_perm, mmu.i_pmp_perm 无来源；接 3'b111)
// WAIT(retire, ex_sys 的 xret_valid/wfi/ebreak/dret E1 完成脉冲无消费者
//      （架构副作用由 retire 在 W1 按 ROB 项执行）；仅作观测)
// WAIT(lsu, rename.lsu_load_o/lsu_store_o/lsu_sq_idx_o, LSU 已改用 issue 侧
//      uop.lq_idx/sq_idx（IQ 带 sideband）；dispatch 的这三个输出无入口，仅作观测)
// WAIT(retire, retire.sfence_va_i/sfence_asid_i, ROB 项无 sfence 操作数字段；接 0)
// WAIT(fpu, fpu.fp_ld_preg_i, LSU 写回口只有 rob_tag，没有物理寄存器号；接 0)
// WAIT(fpu, fpu.req_i.src2/src3, fp PRF 只有 2 读口而 FMA 需 3 源；接 0)
// WAIT(fpu/lsu, fp_st_fmt/fp_st_data 是单端口：同拍两条不同宽度 FP store 无法表达；
//      core_top 按 store opcode 选 lane，并在 SIM 断言同拍至多一条 FP store)
// DONE(pmp, o_if_deny/o_ld_deny/o_st_deny/o_ptw_deny)：I-216 三个消费点已接线 ——
//      数据侧（LSU 的 I1 候选 PA → cand.fault）、取指侧（fetch_pipe 的 ITLB 响应
//      拍 → f4 exc 槽）、PTE 走查（LSU 的 probe 口 → 合成 err 响应）。
// WAIT(frontend, fetch_top.fe_cer_*, 缓存 ECC 错误上报无对端（MCER/SCER）)
// WAIT(l2, l2.cmo_*, LSU 的 CMO 请求没有专用端口；现 ciu/cmo 口悬空)
// WAIT(sfence, sfence.o_flush_req/o_done, MMU 的 sfence 握手由 flush_ctrl 驱动；
//      sfence 模块目前只贡献非法判决/状态观测)
// ============================================================================
//
// @spec-ref spec/design/microarch/interface.md §1/§3/§6
// @spec-ref spec/design/microarch/backend.md §2/§3.1
// @spec-ref spec/design/microarch/system.md §6（WFI 睡眠）、§10（core_sleep_o / clk_en_o 钩子）
// @spec-ref plan/ongoing/phase3_rtl_plan.md §4.2

module openpif_core_top
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_exec_pkg::*;
  import openpif_mdu_pkg::*;
  import openpif_fpu_pkg::*;
  import openpif_fe_types_pkg::*;
  import openpif_bpu_pkg::*;
  import openpif_csr_pkg::*;
  import openpif_l2_pkg::*;
  import openpif_mmu_pkg::*;
  import openpif_pmu_evt_pkg::*;
#(
    // 复位向量缺省（system.md §12：复位 PC = 引脚 `rvba[39:1]` 左移 1 位）。
    // 端口 `boot_pc_i` 就是该引脚；集成方不接（tie 0）时回落到本参数，
    // 因此非 TB 用法保持原 `RESET_VEC` 行为（0x8000_0000）。
    parameter logic [63:0] BOOT_PC_DFLT = RESET_VEC,
    // SI-B3：DCP 从口生成开关（默认 0：l2_top 不例化从口、端口常量）
    parameter bit DCP_ENABLE = openpif_params_pkg::DCP_EN
)
(
    // ---- 时钟 / 复位 -------------------------------------------------------
    input  logic                        clk_i,
    input  logic                        sys_clk_i,
    input  logic                        rst_n,
    // ---- 复位向量引脚（rvba；mrvbr 只读镜像）--------------------------------
    // 复位释放后 F1 从 `boot_pc_i` 开始取指；tie 0 ⇒ 用 `BOOT_PC_DFLT`。
    // 该引脚是静态 strap：必须在 `rst_n` 有效期间稳定（异步复位直接采样）。
    input  logic [63:0]                 boot_pc_i,
    // ---- hart 身份引脚（pad_core(x)_hartid；静态 strap）---------------------
    // mhartid(0xF14) 的读值 = 本引脚零扩展；写/非 M 访问仍按只读 CSR 非法。
    // 单核集成不接（tie 0）时 mhartid=0，行为与加端口前一致。
    input  logic [HART_ID_W-1:0]        hartid_i,

    // ---- 低功耗 / L2 init / TEE pad（SI-B5/B6/B7；cluster pad 层驱动）------
    // lpmd_b[1:0]：00 = WFI 低功耗，11 = normal（集 表 4.9 p46）。
    output logic [1:0]                  lpmd_b_o,
    // SYS-10（SC-SLEEP）：WFI 睡眠的**核级** ICG 关闭请求（system.md §10）。
    //   = u_trap 的 sleep（`wfi_state_q && !irq_pending_any && !dbg_req`），
    //   即「wfi 已退休且无任何唤醒事件」；进入后的下一拍起本核停止退休，直到
    //   中断待决 / 调试请求 / 复位把它拉低（见 rtl/csr/openpif_trap.sv 的 WFI 段）。
    output logic                        core_sleep_o,
    // SYS-11（SC-SLEEP）：四域时钟门控请求（system.md §10），高有效。
    //   [0]=前端 FE、[1]=后端 BE、[2]=LSU、[3]=CSR；集成层按位插 ICG。
    //   as-built：正常 4'b1111；`trap_sleep` 当拍起 4'b0000；唤醒（`trap_sleep`
    //   1→0）后再保持 2 拍 4'b0000 作唤醒去抖，第 3 拍恢复 4'b1111。复位值
    //   4'b1111。纯输出钩子：本模块内部逻辑不受它门控，唤醒检测旁路由集成层
    //   按 `core_sleep_o` 的撤除沿处理。
    output logic [3:0]                  clk_en_o,
    // L2 无在飞传输（cpu_pad_no_op 的核侧条件）。
    output logic                        l2_busy_o,
    // L2 整表 flush 四相握手：req 电平保持到 done；done 在 req 拉低后落低。
    input  logic                        l2cache_flush_req_i,
    output logic                        l2cache_flush_done_o,
    // L2 上电 INIT 旁路（集 §4.3 p37 / §9.1 p74）。
    input  logic                        l2cache_init_disable_i,
    // TEE：安全调试使能（M 态 / 每 Zone S 态）与状态输出（集 表 4.10 p46）。
    input  logic                        mdbgen_i,
    input  logic [15:0]                 zdbgen_i,
    output logic [3:0]                  zoneid_o,
    output logic [4:0]                  par_violation_o,

    // ---- 中断 / 计时 / 调试桩 ---------------------------------------------
    input  logic [16:0]                 irq_src_i,
    input  logic [63:0]                 mtime_i,
    input  logic                        dbg_req_i,
    input  logic                        dbg_halt_i,
    // ---- 调试 hook（RISC-V External Debug 0.13.2；契约见
    //      spec/design/mas_debug.md §6 / §7.5 B。方向按**本模块**视角命名：
    //      DM 的 `o_hart_*` 是本模块的输入，`i_hart_*` 是本模块的输出）------
    input  logic                        dbg_halt_req_i,     // DM o_hart_halt_req（电平）
    input  logic                        dbg_resume_req_i,   // DM o_hart_resume_req（1 拍）
    input  logic                        dbg_resethaltreq_i, // DM o_hart_resethaltreq
    input  logic                        dbg_step_i,         // DM o_hart_step（= dcsr.step）
    // 抽象寄存器访问（1 拍发、N 拍回；CSR 同拍、GPR 走 PB 微序列）
    input  logic                        dbg_reg_vld_i,
    input  logic                        dbg_reg_wr_i,
    input  logic                        dbg_reg_is_csr_i,
    input  logic [15:0]                 dbg_reg_addr_i,
    input  logic [63:0]                 dbg_reg_wdata_i,
    input  logic [1:0]                  dbg_reg_size_i,
    output logic                        dbg_reg_rsp_vld_o,
    output logic                        dbg_reg_err_o,
    output logic [63:0]                 dbg_reg_rdata_o,
    // PB/ITR 取指注入握手（progbuf[idx] 由 DM 给出）
    input  logic                        dbg_pb_vld_i,
    input  logic [31:0]                 dbg_pb_insn_i,
    input  logic                        dbg_pb_itr_i,
    output logic [3:0]                  dbg_pb_idx_o,
    output logic                        dbg_pb_done_o,
    output logic                        dbg_pb_err_o,
    // hart 状态回灌（DM 的 i_hart_*）
    output logic                        dbg_halted_o,
    output logic                        dbg_mode_o,
    output logic [3:0]                  dbg_halt_cause_o,
    output logic [63:0]                 dbg_dpc_o,
    output logic [1:0]                  dbg_dcsr_prv_o,
    output logic                        dbg_dcsr_step_o,

    // ---- AXI/ACE-lite 主口（SYS 域）---------------------------------------
    output logic [BUS_ID_W-1:0]         m_arid,
    output logic [PA_W-1:0]             m_araddr,
    output logic [7:0]                  m_arlen,
    output logic [2:0]                  m_arsize,
    output logic [1:0]                  m_arburst,
    output logic                        m_arlock,
    output logic [3:0]                  m_arcache,
    output logic [2:0]                  m_arprot,
    output logic [1:0]                  m_ardomain,
    output logic [3:0]                  m_arsnoop,
    output logic                        m_arvalid,
    input  logic                        m_arready,
    input  logic [BUS_ID_W-1:0]         m_rid,
    input  logic [127:0]                m_rdata,
    input  logic [3:0]                  m_rresp,
    input  logic                        m_rlast,
    input  logic                        m_rvalid,
    output logic                        m_rready,

    output logic [BUS_ID_W-1:0]         m_awid,
    output logic [PA_W-1:0]             m_awaddr,
    output logic [7:0]                  m_awlen,
    output logic [2:0]                  m_awsize,
    output logic [1:0]                  m_awburst,
    output logic                        m_awlock,
    output logic [3:0]                  m_awcache,
    output logic [2:0]                  m_awprot,
    output logic [2:0]                  m_awbar,
    output logic [1:0]                  m_awdomain,
    output logic [3:0]                  m_awsnoop,
    output logic                        m_awvalid,
    input  logic                        m_awready,
    output logic [127:0]                m_wdata,
    output logic [15:0]                 m_wstrb,
    output logic                        m_wlast,
    output logic                        m_wvalid,
    input  logic                        m_wready,
    input  logic [BUS_ID_W-1:0]         m_bid,
    input  logic [1:0]                  m_bresp,
    input  logic                        m_bvalid,
    output logic                        m_bready,

    // ---- 低功耗通道（BIU，SYS；集 表 4.5 p40）-----------------------------
    input  logic                        pad_biu_csysreq,
    output logic                        biu_pad_csysack,
    output logic                        biu_pad_cactive,
    // ---- DCP AXI4 从口（SYS；集 表 4.6 p41–p43 / §6.3）-------------------
    // DCP_ENABLE=0（默认）时输出为常量（ready=0，valid=0）。
    input  logic                        slvif_clk_en,
    input  logic [PA_W-1:0]             pad_slvif_araddr,
    input  logic [1:0]                  pad_slvif_arburst,
    input  logic [3:0]                  pad_slvif_arcache,
    input  logic [DCP_ID_W-1:0]         pad_slvif_arid,
    input  logic [7:0]                  pad_slvif_arlen,
    input  logic                        pad_slvif_arlock,
    input  logic [2:0]                  pad_slvif_arprot,
    input  logic [2:0]                  pad_slvif_arsize,
    input  logic                        pad_slvif_aruser,
    input  logic                        pad_slvif_arvalid,
    output logic                        slvif_pad_arready,
    output logic [DCP_DATA_W-1:0]       slvif_pad_rdata,
    output logic [DCP_ID_W-1:0]         slvif_pad_rid,
    output logic [1:0]                  slvif_pad_rresp,
    output logic                        slvif_pad_rlast,
    output logic                        slvif_pad_rvalid,
    input  logic                        pad_slvif_rready,
    input  logic [PA_W-1:0]             pad_slvif_awaddr,
    input  logic [1:0]                  pad_slvif_awburst,
    input  logic [3:0]                  pad_slvif_awcache,
    input  logic [DCP_ID_W-1:0]         pad_slvif_awid,
    input  logic [7:0]                  pad_slvif_awlen,
    input  logic                        pad_slvif_awlock,
    input  logic [2:0]                  pad_slvif_awprot,
    input  logic [2:0]                  pad_slvif_awsize,
    input  logic                        pad_slvif_awuser,
    input  logic                        pad_slvif_awvalid,
    output logic                        slvif_pad_awready,
    input  logic [DCP_DATA_W-1:0]       pad_slvif_wdata,
    input  logic [(DCP_DATA_W/8)-1:0]   pad_slvif_wstrb,
    input  logic                        pad_slvif_wlast,
    input  logic                        pad_slvif_wvalid,
    output logic                        slvif_pad_wready,
    output logic [DCP_ID_W-1:0]         slvif_pad_bid,
    output logic [1:0]                  slvif_pad_bresp,
    output logic                        slvif_pad_bvalid,
    input  logic                        pad_slvif_bready,

    // ---- 退休 trace / 状态 -------------------------------------------------
    // 退休 trace：**固定 6 lane 窗口**（TB 端口契约，不随 CORE_WIDTH 变）：
    // 只报告最老的 ≤TRACE_LANES 条退休项；CORE_WIDTH=8 时第 7/8 条不进 trace
    // （架构可见的退休计数走 instret_o，不受影响）。
    output logic [5:0]                  retire_valid_o,
    output logic [5:0][VA_W-1:0]        retire_pc_o,
    output logic [5:0][31:0]            retire_inst_o,
    output logic [5:0][4:0]             retire_rd_o,
    output logic [5:0][63:0]            retire_wdata_o,   // 仅仿真 trace：退休项的写回数据（x0/未写回 = 0）
    output logic [1:0]                  retire_priv_o,
    output logic [63:0]                 instret_o,
    output logic [63:0]                 mcause_o,
    output logic                        halted_o,
    // ---- PMU 事件总线（观测用；同一份送给 csr 的 i_evt_pulse）---------------
    output logic [63:0]                 o_pmu_evt_pulse
);

  localparam int FP_PREG_W_ = $clog2(PRF_FP_ENTRIES);
  // FTQ 的 meta 通道承载**每组**的 BPU 预测快照（I-25）：4 块 × 20 b + fold 40 b + valid。
  localparam int FTQ_META_W = $bits(bpu_grp_meta_t);

  // ---- 复位向量（I-03）---------------------------------------------------
  // `boot_pc_i` 为芯片引脚 rvba（mrvbr 只读镜像）：复位释放后 pc_gen 从这里取指。
  // tie 0（非 TB 集成、未接引脚）时回落到参数 `BOOT_PC_DFLT`（默认 RESET_VEC）。
  // 有效地址只取 VA_W 位（VA_W=39），高位必须为 0（见文件末 SIM 断言）。
  logic [63:0] boot_pc_eff;
  assign boot_pc_eff = (boot_pc_i == 64'd0) ? BOOT_PC_DFLT : boot_pc_i;

  // DC 要求「先声明后使用」（VER-956）：下列集成连线信号在本文件后半段才被驱动/使用，
  // 统一前置到模块体顶部声明（仅搬声明，无任何逻辑/连接改动）。
  logic                  ftq_alloc_valid;
  logic                  ftq_alloc_ready;
  logic [FTQ_ID_W-1:0]            ftq_alloc_id;
  logic [7:0]                   issue_valid;
  logic [1:0]                   exec_br_taken;
  logic [1:0][PREG_W-1:0]       ebr_dst;      // 分支目的 preg（jal/jalr 的 rd）
  logic [1:0][2:0]              ebr_len;      // 分支指令字节数（链接值 = pc + len）
  logic [1:0][VA_W-1:0]         exec_br_target;
  logic [1:0][BR_ID_W-1:0]      exec_br_id;
  logic [PRF_INT_WR_PORTS-1:0]         exec_bypass_valid;
  logic [PRF_INT_WR_PORTS-1:0][PREG_W-1:0] exec_bypass_preg;
  logic [PRF_INT_WR_PORTS-1:0][63:0]   exec_bypass_data;
  logic [PRF_FP_WR_PORTS-1:0]          exec_fp_bypass_valid;
  logic [PRF_FP_WR_PORTS-1:0][FP_PREG_W_-1:0] exec_fp_bypass_preg;
  logic [PRF_FP_WR_PORTS-1:0][63:0]    exec_fp_bypass_data;
  logic                         fp_st_lane0;
  logic                         fp_st_lane1;
  logic                         fp_st_req0;       // 该 lane 上"有一条 FP store"（未看发射确认）
  logic                         fp_st_req1;
  logic [1:0]                   lsu_issue_mask;   // IQ pop 与 LSU 收 op 的唯一确认源
  logic                         lsu_fence_done;
  logic                         lsu_sync_done;
  logic                         lsu_cmo_done;
  logic                         lsu_sq_empty;
  // PTW → LSU 只读 probe（PTE 走查；驱动见 "PTW 访存口" 段）
  logic                         ptw_probe_req_valid;
  logic [PA_W-1:0]              ptw_probe_req_addr;
  logic                         ptw_probe_req_ready;
  logic                         ptw_probe_rsp_valid;
  logic [63:0]                  ptw_probe_rsp_data;
  logic                         ptw_probe_rsp_err;
  logic [LQ_W:0]                lsu_lq_free;
  logic [SQ_W:0]                lsu_sq_free;
  logic [SQ_ENTRIES-1:0]        lsu_sq_free_vec;
  logic [LQ_ENTRIES-1:0]        lsu_lq_free_vec;
  // I-576：LSU 每拍落位事件（idx, rob_tag）→ rename 的预留清除（按 tag 匹配）
  logic [1:0]                   lsu_lq_alloc_evt;
  logic [1:0][LQ_W-1:0]         lsu_lq_alloc_idx;
  logic [1:0][ROB_W-1:0]        lsu_lq_alloc_tag;
  logic [1:0]                   lsu_sq_alloc_evt;
  logic [1:0][SQ_W-1:0]         lsu_sq_alloc_idx;
  logic [1:0][ROB_W-1:0]        lsu_sq_alloc_tag;
`ifdef OPENPIF_CFG_TIMING
  // I-640：SQ drain 释放事件 → rename 的 SQ 空闲索引 FIFO（F1 入队）
  logic                         lsu_sq_rel_vld;
  logic [SQ_W-1:0]              lsu_sq_rel_idx;
`endif
  logic                         retire_ld_cmt_valid;
  logic [ROB_W-1:0]             retire_ld_cmt_tag;
  logic [1:0]                   trap_prv;
  logic                         fc_w1_ack;
  logic [63:0]                  csr_mstatus;
  logic                         csr_irq_valid;
  logic [4:0]                   csr_irq_code;
  logic                         csr_irq_to_s;
  logic [63:0]                  csr_rdata;
  logic [63:0]                  csr_mcor_pulse;   // MCOR 写 1 的单拍操作脉冲（I-118）
  logic                         csr_hit;
  logic                         csr_illegal;
  logic                         mmu_sfence_ready;
  logic                         mmu_sfence_done;
  // FE-12：映射变更（sfence.vma / satp 写）完成脉冲送前端的边沿锁存。
  // `bpu_satp_wr` 声明在 :1132（BPU 接线段）、`mmu_sfence_done` 由 u_mmu_top 驱动，
  // 均晚于 :644 的 u_fetch_top（stock DC 先声明后使用）⇒ 这里只声明，OR 赋值在
  // `bpu_satp_wr` 声明之后（:4945）。
  logic                         fe_sfence_flush_raw;
  logic                         fe_sfence_flush_q;
  logic                         fe_sfence_flush_edge;
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      fe_sfence_flush_q    <= 1'b0;
      fe_sfence_flush_edge <= 1'b0;
    end else begin
      fe_sfence_flush_q    <= fe_sfence_flush_raw;
      fe_sfence_flush_edge <= fe_sfence_flush_raw & ~fe_sfence_flush_q;
    end
  end

  // ---- SI-B5/B6/B7：低功耗 / L2 flush / TEE pad 状态 ----------------------
  // WFI 睡眠由 u_trap 的 `trap_sleep` 给出（wfi_q && !irq_pending && !dbg_req）。
  logic [1:0]                   lpmd_b_q;
  // L2 整表 flush FSM（pad_cpu_l2cache_flush_req → cpu_pad_l2cache_flush_done）。
  localparam logic [1:0]        L2FL_IDLE = 2'd0;
  localparam logic [1:0]        L2FL_WAIT = 2'd1;
  localparam logic [1:0]        L2FL_DONE = 2'd2;
  logic [1:0]                   l2flush_st_q;
  logic                         l2flush_issue;
  logic                         l2flush_done_q;
  // mzoneid[3:0] 镜像（zoneid 状态输出）与 TEE 调试鉴权。
  logic [3:0]                   zoneid_q;
  logic                         dbg_sec_en;
  logic                         dbg_reg_vld_g;
  logic                         dbg_pb_vld_g;
  logic                         dbg_req_g;
  logic                         dbg_halt_req_g;
  logic                         dbg_wake_req;      // SYS-10：中断/复位之外的调试唤醒（见 dbg_sec_en 段）
  logic                         dbg_resume_req_g;
  logic                         dbg_resethaltreq_g;
  logic                         dbg_step_g;
  logic                         dbg_pb_itr_g;
  logic [31:0]                  dbg_pb_insn_g;
  logic                         dbg_reg_deny;
  logic                         dbg_pb_deny;


  // =========================================================================
  // 1. frontend：fetch_top
  // =========================================================================
  logic                fe_redirect_valid;
  logic [VA_W-1:0]     fe_redirect_pc;
  logic [BR_ID_W-1:0]  fe_redirect_br_id;
  logic [2:0]          fe_redirect_way;
  logic                fe_trap_redirect_valid;
  logic [VA_W-1:0]     fe_trap_redirect_pc;
  logic                fe_fence_i_flush;
  logic                fe_fence_i_icmo_line;   // I-593：fencei_op_q 子类位

  logic                fe_f1_valid;
  logic [VA_W-1:0]     fe_f1_pc;
  logic                fe_f1_stall;

  logic                fe_bpu_pred_valid;
  logic                fe_bpu_pred_taken;
  logic [VA_W-1:0]     fe_bpu_pred_pc;
  logic [VA_W-1:0]     fe_bpu_pred_target;
  // I-201：F1 预测分支自身是 16 bit（uBTB 训练时记录的分支长度）
  logic                fe_bpu_pred_rvc;
  logic [2:0]          fe_bpu_pred_way;
  // BPU_V2_DELIVER_TAKEN2：F1 第二候选侧带（fetch_top 透传给 fetch_pipe 的 f3_pick）
  logic                fe_bpu_pred2_valid;
  logic [VA_W-1:0]     fe_bpu_pred2_pc;
  logic [VA_W-1:0]     fe_bpu_pred2_target;
  // BPU 的 F1 索引必须是 64 B 组基址（bpu_top 端口契约 5）：F1 的 `fe_f1_pc` 可能
  // 落在行中部（重定向目标未对齐），直接拿去索引会让"块号 ≠ pc[5:4]"且块跨行，
  // uBTB 只按 pc[38:12] 打标签 ⇒ 行首块被误命中（I-17 幻影循环）。
  // 这里在声明处就赋好值，避免下游 always_ff 先使用后声明（DC VER-956）。
  //
  // I-52 契约对齐：bpu_top 的 i_f1_*/i_f2_* 约定"i_f2_pc 与 i_f1_pc 同组、晚 1 拍"。
  // TAGE/ITTAGE 在 i_f1_pc（F1 拍）算索引并寄存，BTB 在 i_f2_pc（F2 拍）读，
  // 三者在 F3 拍汇合——只有保持"F1 流晚 1 拍"的馈送，o_f3_* 才描述**同一组**。
  // 因此索引流仍取 F1 流水（不下沉到 F2），再由 F3 影子（F1 流晚 2 拍）复核
  // "o_f3_* 与 fetch_pipe 的 F3 组是否同组"：F2 停顿（路扫描/ITLB/ICACHE）时
  // 影子对不上，该组的 F3 预测即被丢弃（保守、无副作用）。
  logic [VA_W-1:0]     bpu_f1_line_pc;
  logic                fe_f2_valid;
  logic [VA_W-1:0]     fe_f2_pc;
  logic                fe_f2_hold;
  logic [FTQ_ID_W-1:0]          fe_f2_ftq_id;
  logic [FTQ_ID_W-1:0]          fe_f3_ftq_id;
  logic [FTQ_ID_W-1:0]          fe_f3_redirect_ftq_id;
  logic                fe_f3_meta_valid;
  logic                fe_f3_redirect;
  logic [VA_W-1:0]     fe_f3_redirect_pc;
  logic                fe_f3_redirect_ftq_valid;
  logic [FTQ_ENTRIES-1:0] fe_inflight_mask;  // 前端在飞组掩码（I-CMP-CJPEG v2）
  // BPU F3 束（在 fetch_top 实例之前声明：本文件按源序先声明后使用）
  logic [3:0]          bpu_f3_dir;
  logic [3:0][VA_W-1:0] bpu_f3_target;
  logic [3:0]          bpu_f3_override;
  logic [1:0][15:0]    bpu_f3_br_mask;
  logic [3:0][1:0]     bpu_f3_br_slots;
  logic                bpu_busy;
  // F1 索引流的两级延迟（契约：F2 = 晚 1 拍，F3 影子 = 晚 2 拍）
  logic                bpu_f2_valid_q;
  logic [VA_W-1:0]     bpu_f2_pc_q;
  logic                bpu_f3_shadow_valid_q;
  logic [VA_W-1:0]     bpu_f3_shadow_pc_q;
`ifdef OPENPIF_CFG_TIMING
  // I-F3R（时序）：BPU 出口寄存器把 `o_f3_*` 整体后移 1 拍（见 openpif_bpu_top_f3
  // 的出口寄存段）。出口寄存值在拍 T 描述 `bpu_f1_line_pc[T-3]`（= F1 馈入于
  // T-3 的组），而 `bpu_f3_shadow_pc_q` 仍是晚 2 拍（描述 T-2 的组）——两者错开
  // 1 拍：组基址复核（fetch_pipe 的 `f3_pred_pc_i` 三处门）若沿用晚 2 拍影子，会拿
  // **上一组**的基址去比 **本出口寄存值**的定案，定案被错配到相邻组。故 TIMING 档
  // 影子链多延一级（晚 3 拍），与出口寄存值严格同组。
  //   * valid：出口寄存值与 `bpu_f1_valid[T-3]` 同拍成立，等价于晚 1 拍的
  //     `bpu_f2_valid_q`（馈入流恒定时；馈入流切换拍二者亦同拍翻转，见 I-57b），
  //     故 `bpu_f3_valid_i` 仍取 `bpu_f2_valid_q`。
  //   * PC：新增晚 3 拍 `bpu_f3_shadow3_pc_q` 专供 `bpu_f3_pc_i`，与出口寄存值同组。
  logic [VA_W-1:0] bpu_f3_shadow3_pc_q;
  logic [VA_W-1:0] bpu_f3_pc_sel;
  assign bpu_f3_pc_sel = bpu_f3_shadow3_pc_q;
`else
  logic [VA_W-1:0] bpu_f3_pc_sel;
  assign bpu_f3_pc_sel = bpu_f3_shadow_pc_q;
`endif

  // I-F3R：`bpu_f3_valid_i` 的两档选择（TIMING = `bpu_f2_valid_q`，与出口寄存值
  //  `o_f3_dir` 同拍成立；PERF = 晚 2 拍的组合出口影子 `bpu_f3_shadow_valid_q`）。
  // 两值同为 `bpu_f1_valid` 的一级延迟，差别只在相位语义。
  logic bpu_f3_valid_sel;
  assign bpu_f3_valid_sel = `ifdef OPENPIF_CFG_TIMING bpu_f2_valid_q
                            `else bpu_f3_shadow_valid_q `endif;

  // I-57b：索引流在 F2 停顿时跟随 F2 里的组，使 BPU 的 F3 定案与本模块 F3 里的
  // 组严格同拍。BPU 的 o_f3_* 恒描述"两拍前 i_f1 的组"；F2 停顿时原来的馈送让
  // i_f1 停在**后继**组上，于是 o_f3_* 描述的不是 F3 里那一组，F3 定案被整组丢弃
  // （selftest_loop：959 个 F3 组只有 344 个在定案拍对齐）。`fe_f2_*` 是 fetch_pipe
  // 已经导出的 F2 级观测，本处把它接进索引流（原为纯观测）。
  assign bpu_f1_line_pc = fe_f2_hold ? {fe_f2_pc[VA_W-1:6], 6'b0}
                                     : {fe_f1_pc[VA_W-1:6], 6'b0};

  logic                itlb_req_valid;
  logic [VA_W-1:0]     itlb_req_va;
  logic                itlb_req_ready;
  logic                itlb_resp_valid;
  logic [PPN_W-1:0]    itlb_resp_ppn;
  logic [2:0]          itlb_resp_perm;
  logic [1:0]          itlb_resp_fault;
  logic [5:0]          itlb_resp_attr;
  logic [4:0]          itlb_resp_cause;

  logic                l1i_req_valid;
  logic [PA_W-1:0]     l1i_req_pa;
  logic                l1i_req_ready;

  // fill 观测（旧名保留：`openpif_core_dut_rtl` 的 IF 追踪按这些名字采样）
  /* verilator lint_off UNUSEDSIGNAL */
  logic                l1i_fill_tag_we;
  logic [9:0]          l1i_fill_tag_addr;
  logic [PA_W-1:0]     l1i_out_pa_q;
  /* verilator lint_on UNUSEDSIGNAL */

  logic [CORE_WIDTH-1:0]              dec_valid;
  logic [CORE_WIDTH-1:0][VA_W-1:0]    dec_pc;
  logic [CORE_WIDTH-1:0][31:0]        dec_inst;
  logic [CORE_WIDTH-1:0][1:0]         dec_len;
  logic [CORE_WIDTH-1:0][1:0]         dec_uop_cnt;
  logic [CORE_WIDTH-1:0][FTQ_ID_W-1:0]         dec_ftq_id;
  logic [CORE_WIDTH-1:0][5:0]         dec_pred;
  // ---- 调试注入级（§7.5 C）：fetch_top 的 D1 输出先过 `u_dbg_pb` 再到 decode ----
  // `fe_dec_*_raw` = u_fetch_top 的原始 D1 流；`dec_*` = u_dbg_pb 的输出（注入
  // 优先，Debug Mode 期间正常流冻结）。dec_* 的消费者（u_decode）一字不改。
  logic [CORE_WIDTH-1:0]              fe_dec_valid_raw;
  logic [CORE_WIDTH-1:0][VA_W-1:0]    fe_dec_pc_raw;
  logic [CORE_WIDTH-1:0][31:0]        fe_dec_inst_raw;
  logic [CORE_WIDTH-1:0][1:0]         fe_dec_len_raw;
  logic [CORE_WIDTH-1:0][1:0]         fe_dec_uop_cnt_raw;
  logic [CORE_WIDTH-1:0][FTQ_ID_W-1:0]         fe_dec_ftq_id_raw;
  logic [CORE_WIDTH-1:0][5:0]         fe_dec_pred_raw;
  logic [CORE_WIDTH-1:0]              fe_dec_exc_valid_raw;
  logic [CORE_WIDTH-1:0][4:0]         fe_dec_exc_cause_raw;
  logic [CORE_WIDTH-1:0]              fe_dec_exc_p2_raw;   // I-230：exc mtval = pc+2
  logic [CORE_WIDTH-1:0]              fe_dec_pred_taken_raw;
  logic [CORE_WIDTH-1:0][VA_W-1:0]    fe_dec_pred_target_raw;
  logic                               fe_loop_hit_raw;
  // ---- 调试 halt/resume FSM 的状态量（驱动见 §15b）-------------------------
  //   `dbg_front_stop`：前端冻结（fetch 不拿 FTQ id、ibuf 不弹、D1 不交付）
  //   `dbg_ingest_stop`：rename 不收新 lane（D1→rename 的 valid 掩码）
  logic                               dbg_front_stop;
  logic                               dbg_dec_ready_fe;    // 给 fetch_top 的 dec_ready
  logic [NUM_W-1:0]                   dbg_acc_num_fe;      // 给 fetch_top 的 dec_acc_num
  logic                               ftq_alloc_valid_fe;  // 给 FTQ 的 alloc_valid
  logic                               ftq_alloc_ready_fe;  // 给 fetch_top 的 alloc_ready
  logic [CORE_WIDTH-1:0]              du_valid_eff;        // 给 rename 的 dec_valid
  logic                               dbg_mode_q;          // 处于 Debug Mode（halted）
  logic                               dbg_redir_req;       // 本拍发调试全截断广播
  logic [VA_W-1:0]                    dbg_redir_pc;
  logic [7:0]                         dbg_redir_tag;
  logic                               dbg_entry;
  logic [3:0]                         dbg_entry_cause;
  logic [VA_W-1:0]                    dbg_entry_pc;
  logic                               dbg_ebreak_entry;
  logic                               dbg_halt_take;
  logic                               dbg_step_halt;
  logic                               dbg_resume_go;
  logic                               dbg_resethalt_taken_q;
  logic                               dbg_pb_start;
  logic                               dbg_pb_itr;
  logic                               dbg_pb_vld;
  logic [31:0]                        dbg_pb_insn;
  logic [VA_W-1:0]                    dbg_pb_addr;
  logic                               dbg_pb_end;
  logic                               dbg_pb_ready;
  logic                               dbg_pb_ack;
  logic                               dbg_pb_done;
  logic                               dbg_pb_err;
  logic                               dbg_pb_abort;
  logic                               dbg_pb_busy;
  logic [3:0]                         dbg_pb_idx_raw;
  logic                               dbg_dm_win_q;        // DM 的 postexec 窗口打开
  logic                               dbg_dm_win_itr_q;    // 该窗口是 ITR 单条
  logic                               dbg_seq_act_q;       // 核自发 PB 微序列（抽象 GPR 访问）
  logic                               dbg_in_pb_exc;       // 注入指令异常（退役可见）
  logic                               dbg_in_pb_ebreak;    // 注入指令 ebreak（窗口结束）
  logic                               dbg_in_pb_retire;    // 本条退休组里有注入指令
  logic                               dbg_irq_mask;        // 单步期间屏蔽中断
  // I-18：随条目携带的分支预测（只有"本组预测 taken"的那条 lane 有效）
  logic [CORE_WIDTH-1:0]              dec_pred_taken;
  logic [CORE_WIDTH-1:0][VA_W-1:0]    dec_pred_target;
  logic [CORE_WIDTH-1:0]              dec_exc_valid;
  logic [CORE_WIDTH-1:0][4:0]         dec_exc_cause;
  logic [CORE_WIDTH-1:0]              dec_exc_p2;         // I-230
  logic                               dec_ready;
  // I-19b：E1 分支正确解析（无 mispredict/异常）→ 释放它的 checkpoint。
  // 声明必须在 rename_top 实例之前（DC 先声明后使用），赋值在 ebr_* 处。
  logic                               br_ok_rel_valid;
  logic [BR_ID_W-1:0]                 br_ok_rel_id;
  // I-19：rename 本拍实际接收的 lane 数（前缀条数）；fetch_top 用它决定 ibuf
  // 只弹多少条。声明必须在 fetch_top 实例之前（DC 先声明后使用）。
  logic [NUM_W-1:0]                   ren_acc_num;

  logic                               fe_loop_hit;
  logic [LOOP_RD_PORTS-1:0]           fe_loop_valid;
  logic [LOOP_RD_PORTS-1:0][VA_W-1:0] fe_loop_pc;
  logic [LOOP_RD_PORTS-1:0][31:0]     fe_loop_inst;
  logic [LOOP_RD_PORTS-1:0][1:0]      fe_loop_len;
  logic [LOOP_RD_PORTS-1:0][VA_W-1:0] fe_loop_next_pc;
  fetch_pkt_t                         fe_fetch_pkt;
  logic                               fe_fetch_exc_valid;
  logic [4:0]                         fe_fetch_exc_cause;
  logic [VA_W-1:0]                    fe_fetch_exc_tval;
  logic [VA_W-1:0]                    fe_fetch_exc_pc;
  logic                               fe_cer_valid;
  logic [1:0]                         fe_cer_type;
  logic [2:0]                         fe_cer_way;
  logic [6:0]                         fe_cer_index;
  logic [3:0]                         pmu_fe_f2id;
  logic [3:0]                         pmu_fe_stall;
  logic                               fe_bpu_redirect;
  logic [BR_ID_W-1:0]                 fe_bpu_redirect_br_id;
  logic                               pmu_fe_evt_valid;
  logic [3:0]                         pmu_fe_evt_id;
  logic [63:0]                        csr_mhint;

  // PMP / LSU 侧 deny 与检查请求：VCS 要求**先声明后使用**（这些在 fetch_top 实例
  // 端口上就被引用；隐式 net 会让后续显式声明被判 “Second declaration … ignored”）

  // PMP 相关中间信号：VCS 要求先声明后使用（隐式 net 会让后置显式声明被判
  // “Second declaration … ignored”，Verilator 只告警）
  logic [1:0]                   pmp_ld_deny;
  logic [1:0]                   pmp_st_deny;
  logic                         pmp_if_deny;
  logic                         pmp_ptw_deny_all;
  // `pma_ptw_mem`（PTE 页可缓存）在文件后段由 `u_pma_ptw` 产生，但 LSU 在更早处
  // 实例化 ⇒ 这里先声明转发线，避免隐式 net（VCS/Verilator 都会静默建 1 bit 网）。
  logic                         pma_ptw_mem_lsu;
  logic [1:0]                   lsu_pmp_ld_chk_req;
  logic [63:0]                  pmp_csr_rdata;
  logic                         pmp_csr_hit;
  logic                         pmp_csr_illegal;
  logic [63:0]                  ecc_csr_rdata;
  logic                         ecc_csr_hit, ecc_csr_illegal;
  logic                         ecc_mcip, ecc_l2_irq;
  logic                         ecc_inj_l1_en, ecc_inj_l1_fatal;
  logic [2:0]                   ecc_inj_l1_ramid;
  logic                         ecc_inj_l2_en, ecc_inj_l2_fatal;
  logic [2:0]                   ecc_inj_l2_ramid;
  logic                         pmp_ptw_deny;
  logic [1:0]                   lsu_pmp_st_chk_req;
  logic [1:0][PA_W-1:0]         lsu_pmp_ld_chk_pa;
  logic [1:0][PA_W-1:0]         lsu_pmp_st_chk_pa;
  logic [1:0][3:0]              lsu_pmp_ld_chk_nbytes;
  logic [1:0][3:0]              lsu_pmp_st_chk_nbytes;
  logic                         fe_pmp_if_chk_req;
  logic [PA_W-1:0]              fe_pmp_if_chk_pa;
  logic [11:0]                  pmp_csr_addr;
  logic                         pmp_csr_we;
  logic [63:0]                  pmp_csr_wdata;
  logic                         pmp_csr_valid;

  // I-593：icache 行类 CMO 的核内走线（显式声明前置：隐式网 + 后置重复声明会触发
  // VCS IPDW/PCWM-W，见 run-20261202T121957Z warncheck）。
  logic          exec_sys_icmo_req, exec_sys_icmo_done;
  logic [63:0]   exec_sys_icmo_va;

  // A4：L1I 通道信号前置声明（DC 要求先声明后使用；原声明在 L2 接线段落，
  //     但 fetch_top 实例已作为端口实参使用它们）。
  logic [2:0]                 l1i_req_id;
  logic                       l1i_rsp_valid;
  logic [511:0]               l1i_rsp_data;
  logic                       l1i_rsp_err;
  logic [2:0]                 l1i_rsp_id;
  logic                       l1i_fill_obs_we;
  logic [9:0]                 l1i_fill_obs_addr;
  logic [PA_W-1:0]            l1i_fill_obs_pa;

  openpif_fetch_top u_fetch_top (
      .clk_i                 (clk_i),
      .rst_n_i               (rst_n),
      .boot_pc_i             (boot_pc_eff[VA_W-1:0]),
      .fe_redirect_valid_i   (fe_redirect_valid),
      .fe_redirect_pc_i      (fe_redirect_pc),
      .fe_redirect_br_id_i   (fe_redirect_br_id),
      .fe_redirect_way_i     (fe_redirect_way),
      .trap_redirect_valid_i (fe_trap_redirect_valid),
      .trap_redirect_pc_i    (fe_trap_redirect_pc),
      .fe_fence_i_flush_i    (fe_fence_i_flush),
      // I-593：行类 icache CMO 的 retire 脉冲子类位（抑制整表 sweep）与
      // ex_sys 驱动的 L1I cacheop 电平握手
      .fe_icmo_line_flush_i  (fe_fence_i_icmo_line),
      .l1i_cmo_req_i         (exec_sys_icmo_req),
      .l1i_cmo_op_i          (2'b10),
      .l1i_cmo_va_i          (exec_sys_icmo_va),
      .l1i_cmo_done_o        (exec_sys_icmo_done),
      // FE-12：映射变更（sfence.vma / satp 写）送前端。loop body 是影子副本，命中
      // 时不查 L1I/ITLB，映射一变旧副本即错（frontend.md §6「映射变更必须在册」）。
      // 两个来源各是一拍级脉冲（均寄存输出）：`mmu_sfence_done`（MMU 失效扫描完成，
      // mmu_top I-3）与 `bpu_satp_wr`（flush_ctrl 的 SRC_CSR+satp 广播拍）。OR 后经
      // `fe_sfence_flush_edge` 锁存：fetch_top 的 loop_invalidate 在上升沿拍进失效
      // 分支，两个完成事件互不叠加、也不拖住 armed。
      .fe_sfence_flush_i     (fe_sfence_flush_edge),
      .fe_mhint_lpe_i        (csr_mhint[0]),
      .fe_mhint_iwpe_i       (csr_mhint[1]),
      .fe_mhint_ipld_i       (csr_mhint[2]),
      .ftq_alloc_id_i        (ftq_alloc_id),
      .ftq_alloc_ready_i     (ftq_alloc_ready_fe),
      .ftq_alloc_valid_o     (ftq_alloc_valid),
      .bpu_pred_valid_i      (fe_bpu_pred_valid),
      .bpu_pred_taken_i      (fe_bpu_pred_taken),
      .bpu_pred_pc_i         (fe_bpu_pred_pc),
      .bpu_pred_target_i     (fe_bpu_pred_target),
      .bpu_pred_rvc_i        (fe_bpu_pred_rvc),
      .bpu_pred_way_i        (fe_bpu_pred_way),
      .bpu_pred_br_id_i      ('0),
      .bpu_pred2_valid_i     (fe_bpu_pred2_valid),
      .bpu_pred2_pc_i        (fe_bpu_pred2_pc),
      .bpu_pred2_target_i    (fe_bpu_pred2_target),
      // I-52：F3 精预测（定案拍）+ F2/F3 级观测回传
      // I-F3R：TIMING 档 `o_f3_*` 是出口寄存值（晚 1 拍成立），valid 取与
      //   `o_f3_dir` 同拍的 `bpu_f2_valid_q`；PERF 档是组合出口（成立拍 = 影子拍），
      //   valid 取晚 2 拍的 `bpu_f3_shadow_valid_q`。两值在数值上同为 `bpu_f1_valid`
      //   的一级延迟，差别只在相位语义（见 openpif_bpu_top 头部契约 2 的 I-F3R 段）。
      .bpu_f3_valid_i        (bpu_f3_valid_sel),
      .bpu_f3_pc_i           (bpu_f3_pc_sel),
      .bpu_f3_dir_i          (bpu_f3_dir),
      .bpu_f3_target_i       (bpu_f3_target),
      .bpu_f3_br_mask_i      (bpu_f3_br_mask),
      .bpu_f3_br_slots_i     (bpu_f3_br_slots),
      .bpu_f3_busy_i         (bpu_busy),
      .bpu_f3_override_i     (bpu_f3_override),
      .fe_f2_valid_o         (fe_f2_valid),
      .fe_f2_pc_o            (fe_f2_pc),
      .fe_f2_hold_o          (fe_f2_hold),
      .fe_f2_ftq_id_o        (fe_f2_ftq_id),
      .fe_f3_ftq_id_o        (fe_f3_ftq_id),
      .fe_f3_meta_valid_o    (fe_f3_meta_valid),
      .fe_f3_redirect_o      (fe_f3_redirect),
      .fe_f3_redirect_pc_o   (fe_f3_redirect_pc),
      .fe_f3_redirect_ftq_id_o (fe_f3_redirect_ftq_id),
      .fe_f3_redirect_ftq_valid_o (fe_f3_redirect_ftq_valid),
      .fe_inflight_mask_o    (fe_inflight_mask),
      .itlb_req_valid_o      (itlb_req_valid),
      .itlb_req_va_o         (itlb_req_va),
      .itlb_req_ready_i      (itlb_req_ready),
      .itlb_resp_valid_i     (itlb_resp_valid),
      .itlb_resp_ppn_i       (itlb_resp_ppn),
      .itlb_resp_perm_i      (itlb_resp_perm),
      .itlb_resp_fault_i     (itlb_resp_fault),
      .itlb_resp_attr_i      (itlb_resp_attr),
      .pmp_if_chk_req_o      (fe_pmp_if_chk_req),
      .pmp_if_chk_pa_o       (fe_pmp_if_chk_pa),
      .pmp_if_deny_i         (pmp_if_deny),
      .l1i_req_valid_o       (l1i_req_valid),
      .l1i_req_pa_o          (l1i_req_pa),
      .l1i_req_ready_i       (l1i_req_ready),
      .l1i_req_id_o          (l1i_req_id),
      .l1i_rsp_valid_i       (l1i_rsp_valid),
      .l1i_rsp_data_i        (l1i_rsp_data),
      .l1i_rsp_err_i         (l1i_rsp_err),
      .l1i_rsp_id_i          (l1i_rsp_id),
      .l1i_fill_obs_we_o     (l1i_fill_obs_we),
      .l1i_fill_obs_addr_o   (l1i_fill_obs_addr),
      .l1i_fill_obs_pa_o     (l1i_fill_obs_pa),
      // 直写口恒 0：fill 全部由前端 MSHR（openpif_l1i_mshr）经 id 回填驱动。
      .l1i_fill_tag_we_i     (1'b0),
      .l1i_fill_tag_addr_i   ('0),
      .l1i_fill_tag_data_i   ('0),
      .l1i_fill_data_we_i    (1'b0),
      .l1i_fill_data_addr_i  ('0),
      .l1i_fill_data_i       ('0),
      .l1i_fill_data_strb_i  ('0),
      .l1i_fill_err_i        (1'b0),
      .l1i_fill_err_pa_i     ('0),
      .dec_ready_i           (dbg_dec_ready_fe),
      .dec_acc_num_i         (dbg_acc_num_fe),
      .dec_valid_o           (fe_dec_valid_raw),
      .dec_pc_o              (fe_dec_pc_raw),
      .dec_inst_o            (fe_dec_inst_raw),
      .dec_len_o             (fe_dec_len_raw),
      .dec_uop_cnt_o         (fe_dec_uop_cnt_raw),
      .dec_ftq_id_o          (fe_dec_ftq_id_raw),
      .dec_pred_o            (fe_dec_pred_raw),
      .dec_pred_taken_o      (fe_dec_pred_taken_raw),
      .dec_pred_target_o     (fe_dec_pred_target_raw),
      .dec_exc_valid_o       (fe_dec_exc_valid_raw),
      .dec_exc_cause_o       (fe_dec_exc_cause_raw),
      .dec_exc_p2_o          (fe_dec_exc_p2_raw),
      .loop_hit_o            (fe_loop_hit_raw),
      .loop_valid_o          (fe_loop_valid),
      .loop_pc_o             (fe_loop_pc),
      .loop_inst_o           (fe_loop_inst),
      .loop_len_o            (fe_loop_len),
      .loop_next_pc_o        (fe_loop_next_pc),
      .fe_fetch_pkt_o        (fe_fetch_pkt),
      .fe_fetch_valid_o      (fe_f1_valid),
      .fe_fetch_pc_o         (fe_f1_pc),
      .fe_fetch_stall_o      (fe_f1_stall),
      .fe_fetch_exc_valid_o  (fe_fetch_exc_valid),
      .fe_fetch_exc_cause_o  (fe_fetch_exc_cause),
      .fe_fetch_exc_tval_o   (fe_fetch_exc_tval),
      .fe_fetch_exc_pc_o     (fe_fetch_exc_pc),
      .fe_cer_valid_o        (fe_cer_valid),
      .fe_cer_type_o         (fe_cer_type),
      .fe_cer_way_o          (fe_cer_way),
      .fe_cer_index_o        (fe_cer_index),
      .pmu_fe_f2id_o         (pmu_fe_f2id),
      .pmu_fe_stall_o        (pmu_fe_stall),
      .fe_bpu_redirect_o     (fe_bpu_redirect),
      .fe_bpu_redirect_br_id_o (fe_bpu_redirect_br_id),
      .pmu_fe_evt_valid_o    (pmu_fe_evt_valid),
      .pmu_fe_evt_id_o       (pmu_fe_evt_id)
  );

  // =========================================================================
  // 1b. 调试注入级（P7-7 收尾 / §7.5 C）：D1 交付边界插入 PB/ITR 通道
  //   把 `u_fetch_top` 的 D1 流改名为 `fe_dec_*_raw`，经本模块后仍叫 `dec_*`
  //   （decode 的接线一字不改）。Debug Mode 期间正常流被冻结、只交付注入条目；
  //   注入条目的 PC = PB_BASE + 4*idx（DM postexec）或 PB_BASE + 4*k（核自发的
  //   抽象 GPR 微序列，见 §15b）。**不碰 fetch_pipe 内部**（I-189）。
  // =========================================================================
  openpif_dbg_pb u_dbg_pb (
      .clk_i             (clk_i),
      .rst_n_i           (rst_n),
      .fe_valid_i        (fe_dec_valid_raw),
      .fe_pc_i           (fe_dec_pc_raw),
      .fe_inst_i         (fe_dec_inst_raw),
      .fe_len_i          (fe_dec_len_raw),
      .fe_uop_cnt_i      (fe_dec_uop_cnt_raw),
      .fe_ftq_id_i       (fe_dec_ftq_id_raw),
      .fe_pred_i         (fe_dec_pred_raw),
      .fe_pred_taken_i   (fe_dec_pred_taken_raw),
      .fe_pred_target_i  (fe_dec_pred_target_raw),
      .fe_exc_valid_i    (fe_dec_exc_valid_raw),
      .fe_exc_cause_i    (fe_dec_exc_cause_raw),
      .fe_exc_p2_i       (fe_dec_exc_p2_raw),
      .fe_loop_hit_i     (fe_loop_hit_raw),
      .i_dec_ready       (dec_ready),
      .i_dec_acc_num     (ren_acc_num),
      .dec_valid_o       (dec_valid),
      .dec_pc_o          (dec_pc),
      .dec_inst_o        (dec_inst),
      .dec_len_o         (dec_len),
      .dec_uop_cnt_o     (dec_uop_cnt),
      .dec_ftq_id_o      (dec_ftq_id),
      .dec_pred_o        (dec_pred),
      .dec_pred_taken_o  (dec_pred_taken),
      .dec_pred_target_o (dec_pred_target),
      .dec_exc_valid_o   (dec_exc_valid),
      .dec_exc_cause_o   (dec_exc_cause),
      .dec_exc_p2_o      (dec_exc_p2),
      .loop_hit_o        (fe_loop_hit),
      .dbg_halted_i      (dbg_mode_q),
      .dbg_halt_req_i    (dbg_halt_req_g),
      .pb_start_i        (dbg_pb_start),
      .pb_itr_i          (dbg_pb_itr),
      .pb_end_i          (dbg_pb_end),
      .pb_vld_i          (dbg_pb_vld),
      .pb_insn_i         (dbg_pb_insn),
      .pb_addr_i         (dbg_pb_addr),
      .pb_ftq_id_i       ('0),          // 调试期 FTQ 冻结：注入条目统一挂 id 0
      .pb_idx_o          (dbg_pb_idx_raw),
      .pb_ready_o        (dbg_pb_ready),
      .pb_ack_o          (dbg_pb_ack),
      .pb_done_o         (dbg_pb_done),
      .pb_abort_o        (dbg_pb_abort),
      .pb_busy_o         (dbg_pb_busy)
  );
  // pred_taken/pred_target 由 `u_dbg_pb` 自己按"注入优先/冻结清零/正常透传"给出
  // （见该模块的 D1 交付分支），顶层不再二次驱动（会 MULTIDRIVEN）。
  assign dbg_pb_idx_o    = dbg_pb_idx_raw;
  assign dbg_pb_done_o   = dbg_pb_done;
  assign dbg_pb_err_o    = dbg_pb_err | dbg_pb_deny;


  // =========================================================================
  // 2. FTQ（fetch group 窗口）
  // =========================================================================
  logic                  ftq_alloc_fire;
  logic                  ftq_rel_valid;
  logic [FTQ_ID_W-1:0]            ftq_rel_id;
  logic                  ftq_rel_hit;

`ifdef FTQ_REL_DELAY_SIM
  // I-195 断环等价性测试（默认关）：把 rename 的归还握手整拍打一拍再送进 FTQ。
  //   若 i10 与不打的版本**逐拍相同**（crc/retired 也相同），则证明 FTQ 的 alloc
  //   侧（`alloc_ready_o`/`alloc_id_o`）不消费同拍 `ftq_rel_*` 的组合结果 ——
  //   这既是"环已断"的行为侧证据，也是 `FTQ_FLOW_REG=1` 唯一延迟项的量化。
  //   打开：`+define+FTQ_REL_DELAY_SIM`（仅仿真；综合路径不含此分支）。
  logic       ftq_rel_valid_d;
  logic [FTQ_ID_W-1:0] ftq_rel_id_d;
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      ftq_rel_valid_d <= 1'b0;
      ftq_rel_id_d    <= '0;
    end else begin
      ftq_rel_valid_d <= ftq_rel_valid;
      ftq_rel_id_d    <= ftq_rel_id;
    end
  end
  wire        ftq_rel_valid_u = ftq_rel_valid_d;
  wire [FTQ_ID_W-1:0]  ftq_rel_id_u    = ftq_rel_id_d;
`else
  wire        ftq_rel_valid_u = ftq_rel_valid;
  wire [FTQ_ID_W-1:0]  ftq_rel_id_u    = ftq_rel_id;
`endif
  logic [7:0]            ftq_rel_mask;
  logic [7:0]            ftq_kill_mask;
  logic [7:0]            ftq_kill_mask_u;   // I-151：FTQ 给出的作废集合（单一真源）
  logic                  ftq_redir_valid;
  logic [FTQ_ID_W-1:0]            ftq_redir_id;
  logic                  exec_squash_v;      // I-184-c1: exec 拍重定向（由 exec 段驱动）
  logic [7:0]            exec_squash_tag;    //   分支 rob_tag（同上）
  logic                  ftq_squash_valid;   // I-184-c1: rename 的可回收边界（exec/T+1 两拍）
  logic [FTQ_ID_W-1:0]            ftq_squash_from;
  logic                  ftq_redir_stale;
  logic [3:0]            ftq_kill_cnt;
  logic                  ftq_flush_all;
  logic [3:0]            ftq_count;
  logic                  ftq_empty;
  logic                  ftq_full;
  logic [FTQ_ID_W-1:0]            ftq_oldest_id;
  logic                  ftq_oldest_valid;
  logic                  ftq_ibuf_valid;
  logic [VA_W-1:0]       ftq_ibuf_pc;
  logic [6:0]            ftq_ibuf_size;
  logic [FTQ_META_W-1:0] ftq_ibuf_meta;
  logic                  ftq_ren_valid;
  logic [VA_W-1:0]       ftq_ren_pc;
  logic [6:0]            ftq_ren_size;
  logic [FTQ_META_W-1:0] ftq_ren_meta;

  // ---- I-25 / I-56：BPU 预测快照的 FTQ 回填 / E1 回读 ---------------------
  // 快照归属**按产生它的那次索引**定位（I-56 修正），而不是按"当前 F3 里的组"：
  //   bpu_top 的 `o_f3_meta.valid = snap_vld_f3_q` 是 `i_f1_valid` 的两级延迟，
  //   `o_f3_meta.line = f3_blk_pc_q` 同样来自 `blk_pc`（= i_f1_pc）的两级延迟，
  //   即快照**恒描述两拍前 F1 上的那个取指组**。旧实现（I-25）取"F3 组的 id +
  //   `fe_f3_meta_valid`"，后者要求"影子 pc 与 F3 组 pc 同行"（fetch_pipe 的
  //   `f3_align`）——只有 F2 从不停顿的理想流水里两者才指同一组；一旦 F2 停顿
  //   （路扫描 / ITLB / ICACHE / F4 反压），F3 里的组要等很多拍才进去，而它自己
  //   的快照只在一拍内有效，于是绝大多数组永远拿不到快照（实测 selftest_loop：
  //   810 个组只有 202 次回填，794 拍不匹配）。
  // 改为把 (valid, alloc_id) 与 F1 索引流一起打两拍，按该 id 直接回填：
  //   * id 在窗口内 ⇒ 仍是同一个组（FTQ 不变量 I-1：在飞 id 两两不同），
  //     免疫 id 复用（8 项环回）与"组已被释放"两类错写；
  //   * 全清拍由 FTQ 的 flush 分支优先，这里再挡一层。
  logic                  ftq_meta_upd_valid;
  logic [FTQ_ID_W-1:0]            ftq_meta_upd_id;
  logic [FTQ_ID_W-1:0]            bpu_e1_ftq_id;      // E1 分支所属取指组（来自 IQ side-band）
  logic                  ftq_e1_valid;       // 该 ftq_id 仍在 FTQ 窗口内
  bpu_grp_meta_t         ftq_meta_upd_data;
  bpu_grp_meta_t         bpu_f3_meta;
  bpu_grp_meta_t         ftq_e1_meta;

  // I-56：BPU 的 F1 索引有效位。`fe_fetch_valid_o` 被 fetch_top 的 flush_all 门控，
  // 重定向/陷阱当拍恒为 0；而 pc_gen 同拍**确实**为"重定向目标组"分配了 FTQ id
  // （`ftq_alloc_fire=1`，组 PC/大小写进 FTQ）。若不同时给 BPU 一拍有效索引：
  //   * 目标组拿不到 F1 uBTB 预测 ⇒ 循环体首个 taken 分支永远靠 E1 解；
  //   * 目标组拿不到 F3 快照 ⇒ 它的 E1 训练样本 `bpu_e1_meta.valid=0`，
  //     TAGE/uBTB 永远学不到"这个组里的分支"（实测 selftest_loop：每轮循环的
  //     重定向目标组都缺快照，201/202 个 taken 分支只有第 1 个能训练）。
  // 只对"重定向/陷阱当拍的目标组分配"补这一拍（普通 F1 前进时 fe_f1_valid 已为 1）。
  logic bpu_f1_valid;
  assign bpu_f1_valid = fe_f2_hold ? fe_f2_valid :
                        (fe_f1_valid |
                        (ftq_alloc_fire & (fe_redirect_valid | fe_trap_redirect_valid)));

  // I-56：快照归属的两拍延迟链（与 bpu_top 的 `snap_vld_f2/f3_q`、
  // `f2/f3_blk_pc_q` 严格同拍；`ftq_alloc_fire` 保证该组当拍真的拿到了 id）。
  logic                  ftq_meta_src_vld_d1, ftq_meta_src_vld_d2;
  logic [FTQ_ID_W-1:0]            ftq_meta_src_id_d1,  ftq_meta_src_id_d2;
  logic                  ftq_meta_src_inwin;
  // I-57b：被索引的组在停顿时是 F2 的组（它早已分配过 id），停顿拍没有新的
  // `ftq_alloc_fire`；不改这一处会打断 I-56 的快照回填 id 链。
  logic                bpu_idx_vld;
  logic [FTQ_ID_W-1:0]          bpu_idx_id;
  assign bpu_idx_vld = fe_f2_hold ? fe_f2_valid
                                  : (bpu_f1_valid && ftq_alloc_fire);
  assign bpu_idx_id  = fe_f2_hold ? fe_f2_ftq_id : ftq_alloc_id;
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      ftq_meta_src_vld_d1 <= 1'b0;
      ftq_meta_src_vld_d2 <= 1'b0;
      ftq_meta_src_id_d1  <= '0;
      ftq_meta_src_id_d2  <= '0;
    end else begin
      ftq_meta_src_vld_d1 <= bpu_idx_vld;
      ftq_meta_src_id_d1  <= bpu_idx_id;
      ftq_meta_src_vld_d2 <= ftq_meta_src_vld_d1;
      ftq_meta_src_id_d2  <= ftq_meta_src_id_d1;
    end
  end
  // 窗口判定用 FTQ 的寄存状态（`count_o`/`oldest_id_o`），不引入组合环。
  assign ftq_meta_src_inwin = (ftq_count != '0) &&
                              ((FTQ_CNT_W'(ftq_meta_src_id_d2[FTQ_DEPTH_W-1:0] - ftq_oldest_id[FTQ_DEPTH_W-1:0])
                                & FTQ_CNT_W'(FTQ_ENTRIES-1)) < ftq_count);

  assign ftq_meta_upd_valid = ftq_meta_src_vld_d2 && ftq_meta_src_inwin && !ftq_flush_all;
  assign ftq_meta_upd_id    = ftq_meta_src_id_d2;
  assign ftq_meta_upd_data  = bpu_f3_meta;

  // ftq_alloc_valid 由 fetch_top/pc_gen 产生（本组离开 F1 或重定向当拍分配）
  assign ftq_flush_all   = fe_trap_redirect_valid | fe_fence_i_flush;
  // I-52：F3 精预测改道按 id 作废 `[F2 的组, tail)`：F2 里那一组是错误路径最老组
  // （F3 的组更老、且还没写进 ibuf，必须保留）。F2 空时窗口内没有错误组（F1 上的
  // 组尚未分配），不发作废；`pc_gen` 同拍的重定向分配直接复用 tail。
  //
  // I-184（**未交付**，结论与证据见 ticket）：执行级重定向按 id 提前回收 FTQ 组
  //   做过两版实现（exec 拍 `branch_ftq_id+1`、前端拍 rename 的"截断后存活数=0 边界"），
  //   i10 都能到 **1,839,505/1,839,606（−3.34%）**、`noid@redir`→0、`ibuf p50` 3.93→3.24，
  //   但都会破坏 rename 的 `FTQ ledger`（`sum(cnt)==0 vs ROB in-flight`）不变量：
  //   提前回收会让"组已离开 FTQ 窗口、而其 uop 仍在 ROB"的情形出现，3 bit id 无 epoch，
  //   记账无法跨代区分。修它需要 rename 侧的多组归还/代计数（`seen`/`cnt` 的代清零）
  //   或加宽 id，超出本波文件域，故作废；保留这里的 in-window 门控（它对 **F3 改道**
  //   是真 bug 修复：执行级作废/回收会把 F3 那个更年轻的组带走，之后 F3 的 id 落在
  //   窗口外，FTQ 的"保守整窗作废"会抹掉存活组账目）。
  logic ftq_f3_kill_ok;
  // I-184：F3 改道作废的安全门（rename 给出：后缀里没有已派发的组才允许作废）
  logic ftq_f3_kill_safe;
  assign ftq_f3_kill_ok = ((FTQ_CNT_W'(fe_f3_redirect_ftq_id[FTQ_DEPTH_W-1:0] - ftq_oldest_id[FTQ_DEPTH_W-1:0])
                            & FTQ_CNT_W'(FTQ_ENTRIES-1)) < ftq_count);
  // I-184 候选 1：**执行级重定向的可回收边界由 rename 当拍给出**
  //   `ftq_squash_valid/from`（exec 拍用分支 rob_tag，前端拍用广播 flush_tag）⇒
  //   FTQ 同拍 kill_from+再分配，重定向目标组当拍拿到 id，不必等 rename 逐组归还。
  //   作废集合按构造只含"截断后存活 uop 数为 0"的组（见 rename 的
  //   `ftq_keep_after`），不会让有在飞 uop 的组离开窗口。
  //   F3 精预测改道仍需 in-window 门控（它的 id 可能被打得更老的作废带走）。
  assign ftq_redir_valid = ftq_squash_valid |
                           (fe_f3_redirect_ftq_valid && ftq_f3_kill_ok && ftq_f3_kill_safe);
  assign ftq_redir_id    = ftq_squash_valid ? ftq_squash_from : fe_f3_redirect_ftq_id;

  openpif_ftq #(
      .META_W (FTQ_META_W)
  ) u_ftq (
      .clk_i            (clk_i),
      .rst_n_i          (rst_n),
      .alloc_valid_i    (ftq_alloc_valid_fe),
      .alloc_ready_o    (ftq_alloc_ready),
      .alloc_pc_i       (fe_f1_pc),
      .alloc_size_i     ((fe_f1_pc[5:0] == 6'd0) ? 7'd64 : (7'd64 - {1'b0, fe_f1_pc[5:0]})),
      .alloc_meta_i     ('0),   // I-25：分配当拍还没有快照（TAGE 在 F2 读、F3 定案），
                                // 真实值由 meta_upd_* 在两拍后回填
      .alloc_id_o       (ftq_alloc_id),
      .alloc_fire_o     (ftq_alloc_fire),
      .rel_valid_i      (ftq_rel_valid_u),
      .rel_id_i         (ftq_rel_id_u),
      .rel_hit_o        (ftq_rel_hit),
      .ibuf_id_i        (ftq_oldest_id),
      .ibuf_valid_o     (ftq_ibuf_valid),
      .ibuf_pc_o        (ftq_ibuf_pc),
      .ibuf_size_o      (ftq_ibuf_size),
      .ibuf_meta_o      (ftq_ibuf_meta),
      .ren_id_i         (ftq_oldest_id),
      .ren_valid_o      (ftq_ren_valid),
      .ren_pc_o         (ftq_ren_pc),
      .ren_size_o       (ftq_ren_size),
      .ren_meta_o       (ftq_ren_meta),
      // I-25：F3 定案的预测快照按两级延迟的 alloc_id 回填；E1 训练样本按 ftq_id 回读。
      .meta_upd_valid_i (ftq_meta_upd_valid),
      .meta_upd_id_i    (ftq_meta_upd_id),
      .meta_upd_i       (ftq_meta_upd_data),
      .e1_id_i          (bpu_e1_ftq_id),
      .e1_valid_o       (ftq_e1_valid),
      .e1_meta_o        (ftq_e1_meta),
      .redir_valid_i    (ftq_redir_valid),
      .redir_id_i       (ftq_redir_id),
      .redir_stale_o    (ftq_redir_stale),
      .redir_kill_cnt_o (ftq_kill_cnt),
      .redir_kill_mask_o(ftq_kill_mask_u),
      .flush_all_i      (ftq_flush_all),
      .count_o          (ftq_count),
      .empty_o          (ftq_empty),
      .full_o           (ftq_full),
      .oldest_id_o      (ftq_oldest_id),
      .oldest_valid_o   (ftq_oldest_valid)
  );

  // rename_top 的 FTQ 组回收/作废掩码：**由 FTQ 自己给出**（I-151 单一真源）。
  // I-52：F3 精预测改道是这里唯一的按 id 来源（执行级 E1 mispredict 的提前回收尚未
  //   交付，见 I-184 的结论注释：3 bit id 无 epoch，提前回收会破坏 rename 的
  //   `FTQ ledger` 不变量）。
  // I-151：这里曾经用 FTQ 的寄存窗口状态（`count_o`/`oldest_id_o`）**重算**一遍
  //   作废区间，与 FTQ 内部的作废集合是两份实现 —— "同拍归还 head"时两者会差一组
  //   （多杀/少杀已归还组），少杀的那一组离开 FTQ 窗口而 rename 侧 `cnt>0`，
  //   只能靠"ROB 空"兜底清。现在改为直接消费 `redir_kill_mask_o`：
  //   · 与 FTQ 的窗口更新同一条表达式（`kill_from_m`/`kill_cnt_m`），逐位同源；
  //   · 该输出只依赖 `redir_*`/`flush_all` 与寄存器 `head_q/count_q`，**不含
  //     `rel_*`** ⇒ 不会形成 `mask → rel_valid_o → rel_fire → mask` 的组合环
  //     （Verilator UNOPTFLAT 判据），与 `FTQ_FLOW_REG=1` 的断环前提一致；
  //   · 不引入额外一拍：本拍作废本拍可见（I-184-1 不变）。
  assign ftq_kill_mask = ftq_kill_mask_u;

  // =========================================================================
  // 3. BPU（F1 粗预测 / F2 bank 读 / F3 精预测 / E1 更新）
  // =========================================================================
  // 注：`bpu_f3_*`/`bpu_busy` 在 fetch_top 实例之前已声明（I-52 的 F3 连线）。
  logic [3:0]             bpu_f1_taken;
  logic [3:0][VA_W-1:0]   bpu_f1_target;
  logic [3:0]             bpu_f1_pred;
  logic [3:0][1:0]        bpu_f1_btype;
  logic [3:0][2:0]        bpu_f1_off;
  // I-201：各块命中项的分支指令长度（1 = RVC），随预测折成一路送 pc_gen
  logic [3:0]             bpu_f1_rvc;
  // BPU_V2_DELIVER_TAKEN2：每块第二条 taken 的侧带（另一 uBTB 槽）
  logic [3:0]             bpu_f1_taken2;
  logic [3:0][VA_W-1:0]   bpu_f1_target2;
  logic [3:0][2:0]        bpu_f1_off2;
  logic [3:0][2:0]        bpu_f3_way_pred;
  logic [3:0][1:0]        bpu_f3_ras_action;
  logic [63:0]            bpu_pmu_evt;
  logic [31:0]            bpu_dbg_ubtb_hit;
  logic [31:0]            bpu_dbg_ftb_hit;
  logic [31:0]            bpu_dbg_tage_mispred;
  logic [31:0]            bpu_dbg_ittage_mispred;
  logic [127:0]           bpu_dbg;

  // F1 索引流的两级延迟：F2 = 晚 1 拍（bpu_top 的 i_f2_* 契约）；影子 = 晚 2 拍，
  // 与 o_f3_* 同拍，用来复核"BPU 的 F3 定案属于 fetch_pipe 里哪个组"。
  // （BPU 没有 `o_f3_valid`，这是契约 2 要求的取指组限定。）
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      bpu_f2_valid_q        <= 1'b0;
      bpu_f2_pc_q           <= '0;
      bpu_f3_shadow_valid_q <= 1'b0;
      bpu_f3_shadow_pc_q    <= '0;
`ifdef OPENPIF_CFG_TIMING
      bpu_f3_shadow3_pc_q   <= '0;
`endif
    end else begin
`ifdef OPENPIF_CFG_TIMING
      // I-F3R：TIMING 档影子链比 PERF 多延一级（晚 3 拍），与出口寄存值
      // `o_f3_dir`（描述 `bpu_f1_line_pc[T-3]`）严格同组；晚 2 拍的
      // `bpu_f3_shadow_pc_q` 仅供 PERF 档沿用（此处不消费）。
      bpu_f3_shadow3_pc_q  <= bpu_f3_shadow_pc_q;
      bpu_f3_shadow_valid_q   <= bpu_f2_valid_q;
      bpu_f3_shadow_pc_q      <= bpu_f2_pc_q;
      bpu_f2_valid_q          <= bpu_f1_valid;
      bpu_f2_pc_q             <= bpu_f1_line_pc;
`else
      bpu_f3_shadow_valid_q   <= bpu_f2_valid_q;
      bpu_f3_shadow_pc_q      <= bpu_f2_pc_q;
      bpu_f2_valid_q          <= bpu_f1_valid;
      bpu_f2_pc_q             <= bpu_f1_line_pc;
`endif
    end
  end

  // F1 粗预测 → fetch_top 的单组预测口（I-17）
  //   四块的 taken/off/target 由 `openpif_f1_pred_sel` 折成一次改道：
  //   分支 PC = 行基址 + 16*块号 + 2*off（RVC 2 B 粒度），且只有分支 PC 不早于
  //   当前 F1 PC（本组还没走过）的块才参与；否则给出"无预测"（顺序取指）。
  logic [1:0] bpu_pred_blk;
  openpif_f1_pred_sel u_f1_pred_sel (
      .clk_i        (clk_i),
      .f1_valid_i   (fe_f1_valid),
      .f1_pc_i      (fe_f1_pc),
      .taken_i      (bpu_f1_taken),
      .off_i        (bpu_f1_off),
      .target_i     (bpu_f1_target),
      .rvc_i        (bpu_f1_rvc),
      .taken2_i     (bpu_f1_taken2),
      .off2_i       (bpu_f1_off2),
      .target2_i    (bpu_f1_target2),
      .pred_valid_o (fe_bpu_pred_valid),
      .pred_taken_o (fe_bpu_pred_taken),
      .pred_pc_o    (fe_bpu_pred_pc),
      .pred_target_o(fe_bpu_pred_target),
      .pred_blk_o   (bpu_pred_blk),
      .pred_rvc_o   (fe_bpu_pred_rvc),
      .pred2_valid_o (fe_bpu_pred2_valid),
      .pred2_pc_o    (fe_bpu_pred2_pc),
      .pred2_target_o(fe_bpu_pred2_target)
  );
  assign fe_bpu_pred_way = 3'd0;

  logic [1:0]             bpu_e1_br_valid;
  logic [1:0][BR_ID_W-1:0]  bpu_e1_br_id;
  logic [1:0][3:0]        bpu_e1_seq;
  logic [1:0]             bpu_e1_rvc;
  logic [3:0]             bpu_restore_seq;
  logic [3:0]             bpu_enq_seq_q;
  logic [1:0][2:0]        bpu_e1_btype;
  logic [1:0][1:0]        bpu_e1_call_ret;
  logic [1:0][VA_W-1:0]   bpu_e1_pc;
  logic [1:0]             bpu_e1_taken;
  logic [1:0][VA_W-1:0]   bpu_e1_target;
  bpu_meta_t [1:0]        bpu_e1_meta;

  logic                   bpu_restore_valid;
  logic [BR_ID_W-1:0]     bpu_restore_br_id;
  logic                   bpu_trap_flush;
  logic                   bpu_fence_i;
  logic                   bpu_satp_wr;
  logic [1:0]             bpu_chk_valid;
  logic [1:0][BR_ID_W-1:0]  bpu_chk_br_id;

  // BR 分区的 op 选择子（VCS 要求声明先于使用：下面的 `bpu_e1_btype` 就要读它）
  br_op_e [1:0]           ebr_op;

  // br_op → BPU btype（bpu.md §11 的训练口径；两套枚举的显式映射）
  function automatic logic [2:0] br_op_to_btype(input br_op_e op);
    case (op)
      BR_BEQ, BR_BNE, BR_BLT, BR_BGE, BR_BLTU, BR_BGEU: return BPU_BTYPE_COND;
      BR_JAL:                                           return BPU_BTYPE_JAL;
      BR_JALR:                                          return BPU_BTYPE_JALR;
      default:                                          return BPU_BTYPE_NONE;
    endcase
  endfunction

  // I-16：`uop_t.is_branch` 不在 IQ 表项里（iq_entry_t 无该字段、iq_to_uop 不重建），
  // 读 IQ 输出恒为 0 ⇒ BPU 的 E1 样本/训练永不触发。BR 分区只承载 FU_BR/FU_CSR/
  // FU_SYS，故用 `fu == FU_BR` 作分支分类（与 decode 的 is_branch 等价）。
  assign bpu_e1_br_valid = {1'b0, (issue_valid[3] && (issue_uop[3].fu == FU_BR))};
  assign bpu_e1_br_id    = exec_br_id[0];
  // I-25（部分闭合）：E1 训练样本的 btype。`iq_entry_t` 没有 btype 字段，
  // IQ 发射后重建的 uop 里恒 0 ⇒ BPU 既不给条件分支打分（TAGE 永不训练），
  // 也不出 0x06/0x07 事件，方向预测停在复位态（实测每个 taken 分支都算
  // mispredict）。br_op 由 BR 分区 side-band 透传，是等价信息源：
  //   BEQ/BNE/BLT/BGE/BLTU/BGEU → COND；JAL → JAL；JALR → JALR。
  assign bpu_e1_btype    = {3'd0, br_op_to_btype(ebr_op[0])};
  assign bpu_e1_call_ret = {2'd0, issue_uop[3].is_ret, issue_uop[3].is_call};
  assign bpu_e1_pc       = {VA_W'(0), issue_uop[3].pc};
  assign bpu_e1_taken    = {1'b0, exec_br_taken[0]};
  assign bpu_e1_target   = {VA_W'(0), exec_br_target[0]};
  // I-25：E1 训练元数据来自 BPU 在 F3 留下的"每组预测快照"。分支所属取指组由
  // `uop.ftq_id` 给出（经 IQ 的 BR side-band 带回），块号取 `pc[5:4]`（= TAGE/BTB
  // 的 bank 号，与 F3 预测时的块索引同一口径）。快照缺失（该组在 F1 未被预测、
  // 或 FTQ 项已不在窗口）时 valid=0：bpu_top 侧据此不训练，避免用 0 元数据把
  // 正在学习中的计数器写坏。
  assign bpu_e1_ftq_id = issue_uop[3].ftq_id;

  always_comb begin
    automatic logic [1:0] blk = issue_uop[3].pc[5:4];
    bpu_e1_meta                = '0;
    bpu_e1_meta[0].valid       = (|bpu_e1_br_valid) && ftq_e1_valid &&
                                 ftq_e1_meta.valid;
    // 快照归属：把本组 64 B 组基址随样本送到训练侧（BTB 双槽保留必须确认快照
    // 属于同一行；ftq_id 会复用）。来源是 BPU 在 F3 回填进 FTQ 的快照字段。
    bpu_e1_meta[0].line        = ftq_e1_meta.line;
    bpu_e1_meta[0].provider    = ftq_e1_meta.blk[blk].provider;
    bpu_e1_meta[0].alt         = ftq_e1_meta.blk[blk].alt;
    bpu_e1_meta[0].prov_ctr    = ftq_e1_meta.blk[blk].prov_ctr;
    bpu_e1_meta[0].alt_ctr     = ftq_e1_meta.blk[blk].alt_ctr;
    bpu_e1_meta[0].prov_u      = ftq_e1_meta.blk[blk].prov_u;
    bpu_e1_meta[0].t0_ctr      = ftq_e1_meta.blk[blk].t0_ctr;
    bpu_e1_meta[0].itbl        = ftq_e1_meta.blk[blk].itbl;
    bpu_e1_meta[0].btb_way     = ftq_e1_meta.blk[blk].btb_way;
    bpu_e1_meta[0].btb_way_vld = ftq_e1_meta.blk[blk].btb_way_vld;
    // PredBtbTwoSlot（v2 candidate B）：把 F3 读出的两个 FTB 槽带回训练侧，
    // 整项盲写时保留未被本次训练覆盖的那一槽（bpu_top 的 BTB_2SLOT_EN）。
    bpu_e1_meta[0].btb_slot    = ftq_e1_meta.blk[blk].btb_slot;
    bpu_e1_meta[0].off         = ftq_e1_meta.blk[blk].off;   // I-69/IR-6
    bpu_e1_meta[0].fold        = ftq_e1_meta.fold;
    bpu_e1_meta[0].pred_taken  = issue_uop[3].pred_taken;
    bpu_e1_meta[0].pred_target = issue_uop[3].pred_target[VA_W-1:1];
  end
  assign bpu_chk_valid   = '0;   // WAIT(rename, bpu.i_chk_valid)

  // 程序序：exec/rename 都不产出 branch program-seq，用单调 4 位入队计数器代替
  // （bpu_top 只要求 i_e1_seq 单调、i_restore_seq 与之同源）。
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n)                    bpu_enq_seq_q <= 4'd0;
    else if (|bpu_e1_br_valid)     bpu_enq_seq_q <= bpu_enq_seq_q + 4'd1;
  end
  assign bpu_e1_seq      = {bpu_enq_seq_q + 4'd1, bpu_enq_seq_q};
  // WAIT(exec, 分支程序序无来源)：保守取 0（作废全部在队训练项，不产生错误训练）
  assign bpu_restore_seq = 4'd0;
  // 分支是否为压缩指令：由 decode 侧 RVC 位提供（pred 分支 lane 的 len==2）
  // 同上：`uop_t.rvc` 不过 IQ，用原始指令字的 RVC 判定（训练精度，不影响正确性）
  assign bpu_e1_rvc      = {1'b0, ((issue_uop[3].inst[1:0] != 2'b11) & issue_valid[3])};
  assign bpu_chk_br_id   = '0;

  openpif_bpu_top u_bpu_top (
      .clk_i                (clk_i),
      .rst_n                (rst_n),
      // F1 索引必须是 64 B 组基址（bpu_top 端口契约 5）：uBTB 的 bank 号由
      // blk_pc[b] = f1_pc + 16*b 推出，fastjump 直接按 pc[VA-1:4] 全相联比较。
      // 传未对齐的 `fe_f1_pc` 会把行尾块映射到下一行（0x914+48 = 0x944），
      // 使 0x946 的分支被当成 0x936：组内截断点前移 16 B，0x93a..0x946
      // 被误截（I-30 的首个真实分歧）。`openpif_f1_pred_sel` 仍用未对齐 PC
      // 做"分支是否已走过"的过滤。
      .i_f1_pc              (bpu_f1_line_pc),
      .i_f1_valid           (bpu_f1_valid),
      .i_f1_way_pred        ('0),
      .o_f1_taken           (bpu_f1_taken),
      .o_f1_target          (bpu_f1_target),
      .o_f1_pred            (bpu_f1_pred),
      .o_f1_btype           (bpu_f1_btype),
      .o_f1_off             (bpu_f1_off),
      .o_f1_rvc             (bpu_f1_rvc),
      .o_f1_taken2          (bpu_f1_taken2),
      .o_f1_target2         (bpu_f1_target2),
      .o_f1_off2            (bpu_f1_off2),
      // 契约 5：i_f2_pc = F1 索引流晚 1 拍（与 TAGE/ITTAGE 的 F1 索引同组）。
      .i_f2_pc              (bpu_f2_pc_q),
      .i_f2_valid           (bpu_f2_valid_q),
      .o_f3_dir             (bpu_f3_dir),
      .o_f3_target          (bpu_f3_target),
      .o_f3_override        (bpu_f3_override),
      .o_f3_br_mask         (bpu_f3_br_mask),
      .o_f3_br_slots        (bpu_f3_br_slots),
      .o_f3_way_pred        (bpu_f3_way_pred),
      .o_f3_ras_action      (bpu_f3_ras_action),
      .o_f3_meta            (bpu_f3_meta),
      .i_e1_br_valid        (bpu_e1_br_valid),
      .i_e1_br_id           (bpu_e1_br_id),
      .i_e1_seq             (bpu_e1_seq),
      .i_e1_btype           (bpu_e1_btype),
      .i_e1_call_ret        (bpu_e1_call_ret),
      .i_e1_pc              (bpu_e1_pc),
      .i_e1_taken           (bpu_e1_taken),
      .i_e1_target          (bpu_e1_target),
      .i_e1_rvc             (bpu_e1_rvc),
      .i_e1_meta            (bpu_e1_meta),
      .i_chk_valid          (bpu_chk_valid),
      .i_chk_br_id          (bpu_chk_br_id),
      .i_restore_valid      (bpu_restore_valid),
      .i_restore_br_id      (bpu_restore_br_id),
      .i_restore_seq        (bpu_restore_seq),
      .i_trap_flush         (bpu_trap_flush),
      .i_fence_i            (bpu_fence_i),
      .i_satp_wr            (bpu_satp_wr),
      .i_mhcr_bpe           (1'b1),
      .i_mhcr_btb           (1'b1),
      .i_mhcr_ibpe          (1'b1),
      .i_mhcr_rs            (1'b1),
      .i_mhcr_l0btb         (1'b1),
      .i_mcor_bht_inv       (csr_mcor_pulse[MCOR_BHT_INV]),
      .i_mcor_btb_inv       (csr_mcor_pulse[MCOR_BTB_INV]),
      .i_mcor_ibp_inv       (csr_mcor_pulse[MCOR_IBP_INV]),
      // L0BTB/RAS 的 MCOR 位号手册图 19.30 错行、无厂商宏互证（pkg 注释）⇒ 保持关闭
      .i_mcor_l0btb_inv     (1'b0),
      .i_mcor_ras_inv       (1'b0),
      .o_pmu_evt            (bpu_pmu_evt),
      .o_dbg_ubtb_hit       (bpu_dbg_ubtb_hit),
      .o_dbg_ftb_hit        (bpu_dbg_ftb_hit),
      .o_dbg_tage_mispred   (bpu_dbg_tage_mispred),
      .o_dbg_ittage_mispred (bpu_dbg_ittage_mispred),
      .o_dbg                (bpu_dbg),
      .o_busy               (bpu_busy)
  );

  // =========================================================================
  // 5. A1：decode（6 lane 组合译码，fetch 的取指异常由 decode 合并在 uop 上）
  // =========================================================================
  // mxstatus（CSR 输出）：decode 的厂商门控位（I-130）与 LSU 的 `.mm_i` 都要用，
  // 故必须**在 decode 例化之前**声明 —— VCS 对前向引用会按首次引用建 1 bit 隐式
  // wire，之后 64 bit 声明被忽略（`[15]` 越界取 X、`o_mxstatus` 被截 1 bit：
  // hello_world/plic_int 在 VCS 上 `mm_i=X → lsu_wb_accept_ok=X → IQ 不 pop` 停摆）。
  logic [63:0]                  csr_mxstatus;
  logic                         csr_mcper_sper;   // MCPER.SPER（A-169 门控，csr → ex_sys）
  // fcsr 家族视图（I-143）：`fflags`(0x001)/`frm`(0x002)/`fcsr`(0x003) 由 CSR 持有，
  // 这里只做跨 block 连线（与 `csr_mxstatus` 同理，**必须先声明后用** —— VCS 前向
  // 引用会建 1 bit 隐式 wire）。
  //   驱动：u_csr 的 `o_fflags/o_frm`（软件写与 FPU 累积都已在 CSR 内部完成）；
  //   消费：ex_sys（csrrs/csrrc 合并且 csrr 读回 fcsr）、fpu_top（DYN 舍入用 frm）。
  logic [4:0]                   csr_fflags;
  logic [2:0]                   csr_frm;
  // fxcr.BP16（bit31）：16 bit 浮点按 bfloat16 解释（I-109 切片 A）。
  //   驱动：u_csr 的 `o_fxcr_bp16`（fxcr 自有存储位）；
  //   消费：fpu_top 的 `fmt_bf16_i`（在派遣拍把 16 bit 的 fmt 定型成 bf16）。
  logic                         csr_fxcr_bp16;
  logic [CORE_WIDTH-1:0]        du_valid;
  uop_t [CORE_WIDTH-1:0]        du_uop;
  logic [CORE_WIDTH-1:0]        du_pred_mismatch;
  logic                         ren_ready;
  logic                         ren_dec_ready;

  // synopsys translate_off
`ifndef SYNTHESIS
  // ---- A2（I-198 永久护栏）：decode 入端的 len 与 inst 必须自洽 -----------------
  //   规则同 ibuf 的 A1（2'd2 = 2 B / 2'd0 = 4 B）：
  //     len==2 ⇒ inst[1:0] != 2'b11（RVC）；len==0 ⇒ inst[1:0] == 2'b11（32 位）。
  //   A1 先响 ⇒ 前端（`fetch_pipe` 的 f4_bypass 两源 mux / ibuf 直通 lane）丢 len；
  //   A2 先响而 A1 未响 ⇒ 前端给对了、这条链的下游接错（lane 索引/打包）。
  //   取指 fault 组是 `inst=0/len=2`（inst[1:0]=00 ≠ 11）⇒ 天然满足，不误报。
  //   位置说明：`openpif_decode` 是纯组合模块（无 clk 端口），而它唯一的实例在这里，
  //   故这条"时钟沿求值"的断言挂在**它的输入端口线**上（不改 decode 接口）。
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (rst_n && $test$plusargs("lenchk")) begin   // 门控：默认静默
      for (int l = 0; l < CORE_WIDTH; l++) begin
        if (dec_valid[l] &&
            !((dec_len[l] == 2'd2) && (dec_inst[l][1:0] != 2'b11)) &&
            !((dec_len[l] == 2'd0) && (dec_inst[l][1:0] == 2'b11)))
          $error("[A2-len] decode in lane%0d pc=%h: len=%0d inst=%h —— len 与 inst[1:0] 不自洽",
                 l, dec_pc[l], dec_len[l], dec_inst[l]);
      end
    end
  end
`endif
  // synopsys translate_on

  openpif_decode u_decode (
      .dec_valid_i         (dec_valid),
      .dec_pc_i            (dec_pc),
      .dec_inst_i          (dec_inst),
      .dec_len_i           (dec_len),
      .dec_uop_cnt_i       (dec_uop_cnt),
      .dec_ftq_id_i        (dec_ftq_id),
      .dec_pred_i          (dec_pred),
      .dec_pred_taken_i    (dec_pred_taken),
      .dec_pred_target_i   (dec_pred_target),
      .dec_exc_valid_i     (dec_exc_valid),
      .dec_exc_cause_i     (dec_exc_cause),
      .dec_exc_p2_i        (dec_exc_p2),
      .dec_ready_i         (ren_dec_ready),
      .dec_ready_o         (dec_ready),
      .dec_valid_o         (du_valid),
      .dec_uop_o           (du_uop),
      .dec_pred_mismatch_o (du_pred_mismatch),
      // 厂商门控（I-130）：decode 是 inst 的纯函数，门控位只能由 CSR 静态送进来。
      .cust_isa_ee_i     (csr_mxstatus[MX_CUST_ISA_EE]),    // MXSTATUS bit22
      .copin_ste_ee_i      (csr_mxstatus[MX_COPINSTEE]),  // MXSTATUS bit24
      .frm_i               (csr_frm)                      // I-150：保留 frm × DYN ⇒ 非法
  );

  // =========================================================================
  // 6. rename_top（内部含 ROB）
  // =========================================================================
  // rename → dispatch/后端：**lane 数随 CORE_WIDTH**。发给 IQ 的那一段再按
  // DISP_W 截取（见 back_disp_*），因为 IQ 的 disp 端口数是固定的后端契约。
  logic [CORE_WIDTH-1:0]        ren_valid;
  uop_t [CORE_WIDTH-1:0]        ren_uop;
  logic [3:0][6:0]              iq_free;
  logic [6:0]                   iq_mem_free;
  logic [CORE_WIDTH-1:0]        ren_lsu_load;
  logic [CORE_WIDTH-1:0]        ren_lsu_store;
  logic [CORE_WIDTH-1:0][6:0]   ren_lsu_sq_idx;

  logic [CORE_WIDTH-1:0]        ret_valid;
  rob_entry_t [CORE_WIDTH-1:0]  ret_entry;
  logic [CORE_WIDTH-1:0][2:0]   ret_free_en;
  logic [CORE_WIDTH-1:0][2:0][8:0] ret_free_preg;
  logic [CORE_WIDTH-1:0]        ret_store_commit;
  logic                         ret_csr_req;
  logic [11:0]                  ret_csr_addr;
  logic [63:0]                  ret_csr_wdata;
  logic [NUM_W-1:0]             ret_num;
  logic                         instret_en;
  logic                         retire_stall;
  logic [VA_W-1:0]              ret_next_pc;
  logic                         exc_commit;
  logic [LANE_W-1:0]            exc_lane;
  logic [38:0]                  exc_pc;
  logic [4:0]                   exc_cause;
  logic [38:0]                  exc_tval;
  logic [63-VA_W:0]             exc_tval_hi;      // I-206 P3
  logic                         exc_epc_from_tval; // I-206 P3：epc 取 tval
  logic [8:0]                   rob_count;
  logic                         rob_full;
  logic [RAT_CHECKPOINTS-1:0]   ck_valid;
  logic [8:0]                   fl_int_count;
  logic [8:0]                   fl_fp_count;
  logic [2:0]                   stall_cause;
  logic [NUM_W-1:0]             ren_num;
  logic                         init_busy;
  logic                         rebuild_busy;
  logic [8:0]                   rob_head_ext;
  logic [8:0]                   rob_tail_ext;

  // S2/M4：完成 lane 数 = wb_arb 8 条 + 向量 lane 8（仅 RVV_VEC_PORT 构建存在）
  localparam int WB_LANES_C = 8 +
      ((openpif_params_pkg::RVV_VEC_PORT && openpif_params_pkg::RVV_VEC_PART_READY) ? 1 : 0);
  logic [WB_LANES_C-1:0]                   rob_wb_valid;
  logic [WB_LANES_C-1:0][7:0]              rob_wb_tag;
  logic [WB_LANES_C-1:0][4:0]              rob_wb_fflags;
  logic [WB_LANES_C-1:0]                   rob_exc_valid;
  logic [WB_LANES_C-1:0][4:0]              rob_exc_cause;
  logic [WB_LANES_C-1:0][38:0]             rob_exc_tval;
  logic [WB_LANES_C-1:0][63-VA_W:0]        rob_exc_tval_hi;   // I-206 P3
  logic [WB_LANES_C-1:0]                   rob_exc_epc_v;     // I-206 P3：epc 取 tval
  logic [WB_LANES_C-1:0]                   rob_ser_done;
  logic [WB_LANES_C-1:0]                   rob_csr_en;
  logic [WB_LANES_C-1:0][11:0]             rob_csr_addr;
  logic [WB_LANES_C-1:0][63:0]             rob_csr_wdata;

  // PRF 写口窄口（wb_arb 输出，见 §12）：rename 的就绪记分板与 IQ 唤醒都用
  // 这组 9 b 物理号；8 b rob_wb_tag 只给 ROB。
  logic [WB_INT_PORTS-1:0]      wb_arb_int_wr_en;
  logic [WB_INT_PORTS-1:0][PREG_W-1:0] wb_arb_int_wr_addr;
  logic [1:0]                   wb_arb_fp_wr_en;
  logic [1:0][7:0]              wb_arb_fp_wr_addr;
  logic [7:0]                   issue_wb_valid;
  // ---- E2 提前写回（load-use 3→2）：LSU 在 M1 拍的直接消费口 -------------
  //   `lsu_e2*` = LSU 原始输出（M1 拍）；`lsu_e2_wb*` = 本层按 rob_tag→preg
  //   属主门控后的版本，只供 exec 的读口前递与 issue 的同拍唤醒。
  //   **不写 PRF、不完成 ROB**：那两条仍只由 w5（`lsu_wb_*`，下一拍）表征。
  //   flush 当拍 / 死代 / 槽死 已在 LSU 的 `e2wb_valid_o` 内门控（与 `wb_valid_o`
  //   同一组判据），这里只补"tag 的属主 preg 是否仍是它"这一条。
  logic [1:0]                   lsu_e2_valid;
  logic [1:0][ROB_W-1:0]        lsu_e2_tag;
  logic [1:0][63:0]             lsu_e2_data;
  logic [1:0][PREG_W-1:0]       lsu_e2_dst_preg;
  logic [1:0]                   lsu_e2_wb_valid;
  logic [1:0][63:0]             lsu_e2_wb_data;
  logic [1:0][PREG_W-1:0]       lsu_e2_wb_preg;
  logic [7:0][8:0]              issue_wb_tag;

  logic                         ren_br_resolve_valid;
  logic                         ren_br_mispredict;
  logic [BR_ID_W-1:0]           ren_br_resolve_id;
  logic                         ren_flush_ext_valid;
  logic                         ren_wb_ready;
  logic                         ret_ready;
  logic [7:0]                   flush_tag;
  // I-180：本次 flush 的 arch next-PC（= flush_ctrl 广播的 redirect pc），供 ROB 在
  // "截断点比候选更老"或"ROB 已被清空、前端还没送出重取点"时当中断 epc。flush_ctrl 的
  // 实例在本实例之后 ⇒ 先声明（端口上头要用）、后面用 assign 驱动（DC/VCS 要求先声明）。
  logic [VA_W-1:0]              ren_flush_pc;

  assign ren_ready = 1'b1;   // WAIT(issue, issue_top.disp_ready_o)

  // I-643：tag 复用前的“在途完成”门（声明先于 rename 端口使用；驱动在 LSU 完成
  //   通路声明之后，见下方 `wb_tag_inflight` 的 always_comb）。
  logic [255:0] wb_tag_inflight;

  // ---- S2/M4：向量执行簇（VR 堆 + 记分板 + 执行核 + 发射门）--------------
  //   仅 RVV_VEC_PORT 构建例化（默认档整块消失，网表逐位不变）。
  logic        vu_req_valid, vu_ready, vec_issue_valid, vec_issue_ready;
  logic        vu_hold;                     // ROB-head 门（并进 vu_exec 的 ready）
  logic        vu_vstart_wr_vld;
  logic [openpif_vec_defs_pkg::VEC_VSTART_W-1:0] vu_vstart_wr_val;
  logic        vu_wb_valid, vu_wb_exc_valid, rob_ser_pend_valid;
  logic        vu_vmem_bar_v;                // 在飞向量访存（IQ_P_MEM 年龄门）
  logic [7:0]  vu_vmem_bar_tag;
  logic        vu_vr_dirty, vec_iq_full;
  logic        unused_vu_default;
  logic [63:0] vu_req_scalar;
  logic [63:0] vu_req_scalar2;              // strided 的步长 GPR（exec rp8.s1）
  logic        vu_vl_wr_vld;                // FFO 的 vl 截断回写脉冲
  logic [openpif_vec_defs_pkg::VEC_VL_W-1:0] vu_vl_wr_val;
  logic        vu_vxsat;                    // 在飞数据类向量指令的饱和累积
  // vxsat sticky 的置位口在**提交**拍给（退休侧折入，见下方 pending 块）：
  //   `vxsat_cmt_set`   = 本拍提交的项里有 pending 饱和事件
  //   `vxsat_set_last`  = 该事件晚于同拍的 vxsat/vcsr 软件写（组内 lane 序）
  logic        vxsat_cmt_set;
  logic        vxsat_set_last;
  uop_t        vec_issue_uop, vu_req_uop;
  logic [7:0]  vec_issue_tag, vu_wb_tag, rob_ser_pend_tag;
  logic [4:0]  vu_wb_exc_cause, vu_wb_fflags;
  logic [38:0] vu_wb_exc_tval;
  logic [6:0]  vec_iq_free;
  assign vec_iq_full    = (vec_iq_free == 7'd0);

  // ---- 数据类向量 uop 只在 ROB head 发射 ---------------------------------
  //   两个理由都要求「所有更老项已退休」：
  //   ① 向量访存（vle*/vse*）的元素写（VR）与存储是**立即可见**的架构副作用，
  //      而 VU 没有 checkpoint/回滚；元素 fault 又要在完成拍走精确异常通道
  //      ⇒ 只有 head 才能保证不会被更老的冲刷/异常打断（结构上不可能）。
  //   ② 所有数据类向量 uop 在**执行拍**快照 vtype/vl/vstart；ROB 的 `ser_pend`
  //      只覆盖最老 6 项，比 head 远的 vset/CSR 写看不到 ⇒ 会拿旧配置执行
  //      （2026-12-04 m5_rvv T9 实测：vill 置位后 8 条之外的 `vadd.vv` 用旧
  //      vtype 合法执行、没报 cause 2）。压到 head 后快照必然是最新配置。
  //   代价：向量代码不再与更老的标量指令重叠（每次多等一次退休边界）。向量
  //   单元本来就是单飞 + 非投机点，且非向量负载（参考 TB 19 / ACT / CoreMark）
  //   没有向量指令 ⇒ 那些门禁的周期数逐拍不变。
  logic        vec_issue_is_vecop;
  assign vec_issue_is_vecop = (vec_issue_uop.fu == FU_VEC) && !vec_issue_uop.is_vset;
  // 门必须并进 vu_exec 的 ready（`vu_hold`）：IQ 的 pop 与 VU 的 grant 同源。
  assign vu_hold = vec_issue_is_vecop &&
                   (rob_head_ext[7:0] != vec_issue_uop.rob_tag);
  // 默认档（WB_LANES_C=8）下 lane-8 完成项无消费者：结构性 sink（向量构建
  // 常量折叠为 0，lane 已被 ROB 读取）。
  assign unused_vu_default = (WB_LANES_C == 9) ? 1'b0 :
                             ^{vu_wb_valid, vu_wb_tag, vu_wb_fflags,
                               vu_wb_exc_valid, vu_wb_exc_cause, vu_wb_exc_tval,
                               vec_issue_tag};

  openpif_rename_top #(
      // S2/M4：完成 lane 数（默认 8；向量构建 9 = +VU lane 8）
      .WB_N_P (WB_LANES_C)
  ) u_rename_top (
      .clk_i              (clk_i),
      .rst_n              (rst_n),
      .dec_valid_i        (du_valid_eff),
      .dec_uop_i          (du_uop),
      .dec_ready_o        (ren_dec_ready),
      .acc_num_o          (ren_acc_num),
      .ren_valid_o        (ren_valid),
      .ren_uop_o          (ren_uop),
      .ren_ready_i        (ren_ready),
      .iq_free_i          (iq_free),
      // D-RVV-01：向量分区满（S2 起由 issue_top 的 vec_free_o 给出；默认档
      //   RVV_VEC_PORT=0 ⇒ dispatch 的该项常量折叠，与本位取值无关）
      .vec_iq_full_i      (vec_iq_full),
      .iq_mem_free_i      (iq_mem_free),
      .lq_free_i          (8'(lsu_lq_free)),
      .sq_free_i          (8'(lsu_sq_free)),
      .sq_free_vec_i      (lsu_sq_free_vec),
      .lq_free_vec_i      (lsu_lq_free_vec),
      .lq_alloc_evt_i     (lsu_lq_alloc_evt),
      .lq_alloc_idx_i     (lsu_lq_alloc_idx),
      .lq_alloc_tag_i     (lsu_lq_alloc_tag),
      .sq_alloc_evt_i     (lsu_sq_alloc_evt),
      .sq_alloc_idx_i     (lsu_sq_alloc_idx),
      .sq_alloc_tag_i     (lsu_sq_alloc_tag),
`ifdef OPENPIF_CFG_TIMING
      // I-640：drain 释放的 SQ 索引 → F1 空闲索引 FIFO 入队（程序序最老）
      .sq_rel_vld_i       (lsu_sq_rel_vld),
      .sq_rel_idx_i       (lsu_sq_rel_idx),
`endif
      // I-643：仍有在途完成的 tag 不得复用（派发前缀在此截断）
      .tag_block_i        (wb_tag_inflight),
      .lsu_load_o         (ren_lsu_load),
      .lsu_store_o        (ren_lsu_store),
      .lsu_sq_idx_o       (ren_lsu_sq_idx),
      .wb_valid_i         (rob_wb_valid),
      .wb_tag_i           (rob_wb_tag),
      .wb_fflags_i        (rob_wb_fflags),
      .wb_exc_valid_i     (rob_exc_valid),
      .wb_exc_cause_i     (rob_exc_cause),
      .wb_exc_tval_i      (rob_exc_tval),
      .wb_exc_tval_hi_i   (rob_exc_tval_hi),
      .wb_exc_epc_v_i     (rob_exc_epc_v),
      .wb_ser_done_i      (rob_ser_done),
      .wb_csr_en_i        (rob_csr_en),
      .wb_csr_wdata_i     (rob_csr_wdata),
      .wb_int_wr_i        (wb_arb_int_wr_en),
      .wb_int_preg_i      (wb_arb_int_wr_addr),
      .wb_fp_wr_i         (wb_arb_fp_wr_en),
      .wb_fp_preg_i       (wb_arb_fp_wr_addr),
      .wb_ready_o         (ren_wb_ready),
      .ret_ready_i        (ret_ready),
      .ret_valid_o        (ret_valid),
      .ret_entry_o        (ret_entry),
      .ret_free_en_o      (ret_free_en),
      .ret_free_preg_o    (ret_free_preg),
      .ret_store_commit_o (ret_store_commit),
      .ret_csr_req_o      (ret_csr_req),
      .ret_csr_addr_o     (ret_csr_addr),
      .ret_csr_wdata_o    (ret_csr_wdata),
      .ret_num_o          (ret_num),
      .instret_en_o       (instret_en),
      .retire_stall_o     (retire_stall),
      .empty_pc_i         (fe_f1_pc),
      .ret_next_pc_o      (ret_next_pc),
      .exc_commit_o       (exc_commit),
      .exc_lane_o         (exc_lane),
      .exc_pc_o           (exc_pc),
      .exc_cause_o        (exc_cause),
      .exc_tval_o         (exc_tval),
      .exc_tval_hi_o      (exc_tval_hi),
      .exc_epc_from_tval_o(exc_epc_from_tval),
      .br_resolve_valid_i (ren_br_resolve_valid),
      .br_resolve_id_i    (ren_br_resolve_id),
      .br_mispredict_i    (ren_br_mispredict),
      .br_ok_rel_valid_i  (br_ok_rel_valid),
      .br_ok_rel_id_i     (br_ok_rel_id),
      .br_flush_tag_i     (flush_tag),
      .flush_pc_i         (ren_flush_pc),
      .flush_ext_valid_i  (ren_flush_ext_valid),
      .rob_count_o        (rob_count),
      .rob_full_o         (rob_full),
      .ck_valid_o         (ck_valid),
      .fl_int_count_o     (fl_int_count),
      .fl_fp_count_o      (fl_fp_count),
      .stall_cause_o      (stall_cause),
      .ren_num_o          (ren_num),
      .init_busy_o        (init_busy),
      .rebuild_busy_o     (rebuild_busy),
      .rob_head_ext_o     (rob_head_ext),
      .rob_tail_ext_o     (rob_tail_ext),
      // S2/M4：最老未完成串行项（vu_exec 的向量发射门）
      .ser_pend_valid_o   (rob_ser_pend_valid),
      .ser_pend_tag_o     (rob_ser_pend_tag),
      .ftq_rel_valid_o    (ftq_rel_valid),
      .ftq_rel_id_o       (ftq_rel_id),
      .ftq_rel_mask_o     (ftq_rel_mask),
      .ftq_kill_mask_i    (ftq_kill_mask),
      .ftq_head_i         (ftq_oldest_id),
      // I-58：FTQ 寄存窗口的组数（`[head, head+count)`），rename 用它区分
      // "窗口内的组"与本拍新分配/已离开窗口的 id，mispredict 只作废窗口内区间。
      .ftq_count_i        (ftq_count),
      // I-184 候选 1：exec 拍就把分支 rob_tag 送进 rename，T 拍算出可回收边界
      .exec_squash_valid_i (exec_squash_v),
      .exec_squash_tag_i   (exec_squash_tag),
      .ftq_squash_valid_o  (ftq_squash_valid),
      .ftq_squash_from_o   (ftq_squash_from),
      // I-184：F3 改道作废的安全门（见 rename 同名端口注释）
      .ftq_f3_kill_valid_i (fe_f3_redirect_ftq_valid),
      .ftq_f3_kill_id_i    (fe_f3_redirect_ftq_id),
      .ftq_f3_kill_safe_o  (ftq_f3_kill_safe),
      // I-CMP-CJPEG v2：尾部收口（`seen && idle_ok`）按 **head 组自己的** 在飞掩码
      // 判定（不再是"整条前端排空"）
      .fe_inflight_mask_i  (fe_inflight_mask)
  );

  // =========================================================================
  // 7. issue_top
  // =========================================================================
  logic [7:0]                   issue_ready;
  logic [7:0][7:0]              issue_tag;
  uop_t [7:0]                   issue_uop;
  logic [2:0]                   issue_empty;
  logic                         issue_flush_valid;
  logic [7:0]                   issue_flush_tag;
  logic                         issue_redirect_valid;
  logic                         issue_iq_empty;   // PMU：五个分区全空
  logic                         issue_lduse;      // PMU：load-use 停顿拍

  // ---- 后端（IQ）的派发槽：固定 DISP_W 个 ---------------------------------
  // dispatch 的 plan 已被 `DISP_W` 收口（见 openpif_dispatch），故
  // `ren_valid[CORE_WIDTH-1:DISP_W]` 结构上恒 0；这里显式截取而不是让工具静默
  // 截断连接（WIDTHTRUNC），并在时钟沿断言高 lane 恒无效（I-185：判据在沿上）。
  logic [DISP_W-1:0]            back_disp_valid;
  uop_t [DISP_W-1:0]            back_disp_uop;
  generate
    if (CORE_WIDTH > DISP_W) begin : g_back_slice
      assign back_disp_valid = ren_valid[DISP_W-1:0];
      assign back_disp_uop   = ren_uop[DISP_W-1:0];
`ifndef SYNTHESIS
      always_ff @(posedge clk_i or negedge rst_n) begin
        if (rst_n)
          assert (ren_valid[CORE_WIDTH-1:DISP_W] == '0)
            else $error("core_top: rename produced lanes >= DISP_W (%0d) the IQ cannot accept",
                        DISP_W);
      end
`endif
    end else begin : g_back_noslice
      assign back_disp_valid = ren_valid;
      assign back_disp_uop   = ren_uop;
    end
  endgenerate

  // D-1：LSU 观测/确认口。`po_base_obs/ead_seq_obs` = 同源审计对账（`g_so_ead`）；
  //   `ead_ack_*` = SQ 的**确认**（写后一拍，含确认拍视图位）—— IQ 的 `has_ead`
  //   影子改用它置位："尝试写"不再置影子（变异自检 ① 的红灯就是这条对齐）。
  //   声明必须在 `u_issue_top` 实例之前（VCS 先用后声明 ⇒ 1 bit 隐式线网，IPDW）。
  logic [openpif_lsu_pkg::SEQ_W-1:0] po_base_obs;
  logic [openpif_lsu_pkg::SEQ_W-1:0] ead_seq_obs;
  logic [openpif_lsu_pkg::SEQ_W-1:0] so_wr_seq;
  logic [7:0]  so_rt_ack;   // 与 SQ 确认（写后一拍）对齐的 rob_tag
  logic        ead_ack_v;
  logic [6:0]  ead_ack_idx_w;
  logic        ead_ack_view_w;
  // 观测口在默认构建（`SO_FASTPATH=0`）下的消费（`unused*` 命名豁免，lint 不漂）
  logic unused_d1_obs;
  assign unused_d1_obs = ^{po_base_obs, ead_seq_obs, ead_ack_idx_w};

  // BE-01/BE-03：replay 外部源口信号前置声明（DC 先声明后使用；原声明在 exec 侧）。
  logic                         replay_pulse_ok;
  logic [8:0]                   replay_pulse_tag;
  logic                         replay_cxl_ok;
  logic [8:0]                   replay_cxl_tag;

  openpif_issue_top #(
      // load-use 3→2 的 E2 唤醒范围：ALU+MD+MEM 全开（I-180 修复后满足条件 ALU 分区，
      // 见 spec/design/... I-180；A/B 数据见 reports/experiment/openpif-load-use-e2-*.md）。
      .E2_WAKE_ALU (1'b1),
      .E2_WAKE_MD  (1'b1),
      .E2_WAKE_MEM (1'b1),
      // MUL 早一拍（I-506/I-507）：与 exec 侧 `MUL_W4_BYPASS` 同源（exec_pkg 宏，
      // 默认 0）。issue 侧只做 ALU 分区的同拍唤醒，数据由 exec_top 的 w4 读口
      // 前递给出。
      .MUL_W4_BYPASS (MUL_W4_BYPASS)
  ) u_issue_top (
      .clk_i            (clk_i),
      .rst_n            (rst_n),
      .disp_valid_i     (back_disp_valid),
      .disp_uop_i       (back_disp_uop),
      .free_o           (iq_free),
      .mem_free_o       (iq_mem_free),
      .wb_valid_i       (issue_wb_valid),
      .wb_tag_i         (issue_wb_tag),
      // E2 提前写回（load-use 3→2）：load 在 M1 拍就唤醒消费者（同拍发射）
      .e2_wb_valid_i    (lsu_e2_wb_valid),
      .e2_wb_tag_i      (lsu_e2_wb_preg),   // 唤醒按目的 preg 匹配（与 wb_tag_i 同口径）
      // MUL 早一拍：**exec 的真实写使能/写地址**（int_wr_en[4]/int_wr_addr[4]，
      // 含 flush_i && rob_younger、wb_dead_tag、dst!=0）⇒ 唤醒 ⟺ 本拍 PRF 写。
      // 不用 wb_arb 的 issue_wb_valid[4]/issue_wb_tag[4]（不含 wb_dead_tag）。
      .mul_w4_wb_valid_i (exec_bypass_valid[4]),
      .mul_w4_wb_preg_i  (exec_bypass_preg[4]),
      // BE-01/BE-03：三级 replay 的 pulse/cancel **外部（exec 侧）源**口（§6.3）。
      //   真源在 issue_top 内部的 `openpif_replay_ctl`；本层这四个 assign 恒 0 是
      //   "外部源"口子（本设计的 exec 不产生 replay，`openpif_exec_top` I-4）。
      .pulse_ok_i        (replay_pulse_ok),
      .pulse_tag_i       (replay_pulse_tag),
      .cxl_ok_i          (replay_cxl_ok),
      .cxl_tag_i         (replay_cxl_tag),
      .issue_valid_o    (issue_valid),
      .issue_ready_i    (issue_ready),
      .issue_tag_o      (issue_tag),
      .issue_uop_o      (issue_uop),
      // ---- S2/M4：第 9 发射口（P8，向量分区）--------------------------------
      .vec_valid_o      (vec_issue_valid),
      .vec_ready_i      (vec_issue_ready),
      .vec_tag_o        (vec_issue_tag),
      .vec_uop_o        (vec_issue_uop),
      .vec_free_o       (vec_iq_free),
      .vmem_inflight_v_i  (vu_vmem_bar_v),
      .vmem_inflight_tag_i(vu_vmem_bar_tag),
      .so_ead_ack_valid_i (ead_ack_v),      // SQ 确认（写后一拍；非"尝试写"）
      .so_ead_ack_rt_i    (so_rt_ack),      // 与确认对齐一拍的 rob_tag
      .so_ead_ack_view_i  (ead_ack_view_w), // 确认拍该槽"地址已知"视图位
      .flush_valid_i    (issue_flush_valid),
      .flush_tag_i      (issue_flush_tag),
      .redirect_valid_i (issue_redirect_valid),
      .issue_empty_o    (issue_empty),
      .o_iq_empty_o     (issue_iq_empty),
      .o_evt_lduse_o    (issue_lduse)
  );

  // =========================================================================
  // 8. exec_top + PRF
  // =========================================================================
  logic [3:0]                   alu_valid;
  alu_op_e [3:0]                alu_op;
  logic [3:0][63:0]             alu_a;
  logic [3:0][63:0]             alu_b;
  logic [3:0][VA_W-1:0]         alu_pc;
  logic [3:0][PREG_W-1:0]       alu_dst;
  logic [3:0][ROB_W-1:0]        alu_rob;

  logic [1:0]                   ebr_valid;
  logic [1:0][63:0]             ebr_a;
  logic [1:0][63:0]             ebr_b;
  logic [1:0][VA_W-1:0]         ebr_pc;
  logic [1:0][63:0]             ebr_imm;
  logic [1:0]                   ebr_pred_taken;
  logic [1:0][VA_W-1:0]         ebr_pred_target;
  logic [1:0][BR_ID_W-1:0]      ebr_id;
  logic [1:0][ROB_W-1:0]        ebr_rob;

  logic [1:0]                   agu_valid;
  logic [1:0][63:0]             agu_base;
  logic [1:0][63:0]             agu_offset;
  mem_size_e [1:0]              agu_size;
  logic [1:0]                   agu_is_store;

  logic [PRF_RD_GROUPS-1:0]                  rd_en;
  logic [PRF_RD_GROUPS-1:0][1:0][PREG_W-1:0] rd_addr;
  logic [PRF_RD_GROUPS-1:0][1:0][63:0]       rd_data;

  logic [PRF_FP_RD_PORTS-1:0]                 fp_rd_en;
  logic [PRF_FP_RD_PORTS-1:0][FP_PREG_W_-1:0] fp_rd_addr;
  /* verilator lint_off UNUSEDSIGNAL */
  // 第 5 口（.vf 标量）的读数据只在 exec_top 内部消费；core_top 只驱动地址
  logic [PRF_FP_RD_PORTS-1:0][63:0]           fp_rd_data;
  /* verilator lint_on UNUSEDSIGNAL */
  // PRF 写口：int 侧由 exec 内部生成；fp 侧由 wb_arb 提供（fw0/fw1）
  logic [PRF_FP_WR_PORTS-1:0]                 fp_wr_en;
  logic [PRF_FP_WR_PORTS-1:0][FP_PREG_W_-1:0] fp_wr_addr;
  logic [PRF_FP_WR_PORTS-1:0][63:0]           fp_wr_data;

  wb_pkt_t [3:0]                exec_wb;
  logic [1:0]                   exec_br_misp;
  logic [1:0][ROB_W-1:0]        exec_br_rob;
  logic [1:0]                   exec_br_exc_valid;
  exc_cause_e [1:0]             exec_br_exc_cause;
  logic [1:0][VA_W-1:0]         exec_br_exc_tval;
  logic [1:0][63-VA_W:0]        exec_br_exc_tval_hi;   // I-206 P3
  logic                         exec_redirect_valid;
  logic [VA_W-1:0]              exec_redirect_pc;
  logic [BR_ID_W-1:0]           exec_redirect_br_id;
  logic [ROB_W-1:0]             exec_redirect_rob;
  logic [1:0]                   exec_agu_addr_valid;
  logic [1:0][VA_W-1:0]         exec_agu_vaddr;
  // I-206 数据侧（I-220）：AGU 的 canonical 判定与 64 位 VA 高位（只进 LSU 的
  //   `cand[].fault` 汇聚点与 mtval，不进地址通路）
  logic [1:0]                   exec_agu_canon_fault;
  logic [1:0][63-VA_W:0]        exec_agu_vaddr_hi;
  // I-221：canonical 判定的**唯一**使能（取指侧与数据侧同源）。语义 = Sv39 生效
  //   **且**当前特权级非 M，与 `openpif_itlb` 的 `translate_en`
  //   （rtl/mmu/openpif_itlb.sv:126）逐位同式：M 态下 satp 无效，地址就是物理地址，
  //   非 canonical 由 PMA/PMP 报 access fault（1/5/7），不是 page fault。
  //   漏掉特权项会让「M 态 + satp=8 + PA ≥ 2^38」的正常跳转/访存被误报 page fault。
  logic                         canon_en;
  // I-221b：**数据侧**的 canonical 使能（AGU / LSU 用）。与 `canon_en` 的唯一差别
  //   是特权项取**有效特权** = `MPRV ? MPP : prv`：M 态 + MPRV=1 + MPP=S/U 时
  //   load/store 仍按 satp 翻译（这正是 MPRV 的语义），数据 VA 必须判 canonical；
  //   同拍的取指仍用当前特权（M ⇒ 不翻译 ⇒ 不判 canonical），故取指侧继续用
  //   `canon_en`。MPRV 语义见 Priv 1.12 §3.1.6.1。
  logic [1:0]                   mem_eff_prv;
  logic                         canon_en_mem;
  logic [1:0]                   exec_agu_cross4k;
  logic [1:0]                   exec_agu_misaligned;
  logic [1:0]                   exec_agu_is_store;
  logic                         exec_flush;
  logic [7:0]                   exec_flush_tag;

  wb_pkt_t                      mdu_wb;
  wb_pkt_t                      lsu_wb_pkt;
  wb_pkt_t                      lsu_wb_sel_pkt;   // exec_top 的 w5 输入（FPU 优先；须早于 u_exec_top 端口实参）

  // ---- CSR / SYS（P3 共享口，经 exec_top 的 openpif_ex_sys）---------------
  logic                         sys_valid;
  logic [11:0]                  sys_csr_addr;
  csr_op_e                      sys_csr_op;
  logic [63:0]                  sys_src;
  logic [PREG_W-1:0]            sys_dst;
  logic [ROB_W-1:0]             sys_rob;
  logic [11:0]                  exec_csr_req_addr;
  csr_op_e                      exec_csr_req_op;
  logic [63:0]                  exec_csr_wdata;
  logic                         exec_csr_write;
  logic                         exec_csr_rd_is_x0;
  logic                         exec_csr_wb_en;
  logic [11:0]                  exec_csr_wb_addr;
  logic [63:0]                  exec_csr_wb_wdata;
  logic                         exec_fcsr_wb_en;
  logic [63:0]                  exec_fcsr_wb_wdata;
  logic                         exec_fcsr_we;
  logic [63:0]                  exec_fcsr_wdata;
  logic [2:0]                   exec_frm;
  // S5：向量 FP 的舍入 = frm 的"已解析"形态（与 fpu_top 同一函数/编码）：
  //   rm_hw 2 bit 生成核编码（RNE/RTZ/RUP/RDN），rm_rmm 单独一根（A-227）。
  logic [1:0]                   exec_frm_hw;
  logic                         exec_frm_rmm;
  logic                         exec_rd_valid;
  logic [63:0]                  exec_rd;
  logic                         exec_sys_wb_valid;
  logic [ROB_W-1:0]             exec_sys_wb_rob;
  logic                         exec_ser_req;
  logic                         exec_ser_done;
  // fxcr.BP16 / fcsr.frm 的读取点在 **FPU 派遣拍**（`fpu_top` 把 `fmt_bf16_i`/`frm_i`
  // 直接折进 `stage`），而 CSR 写在退休（W1，`u_csr.i_commit_*`）才生效，IQ 又允许
  // younger FP 项乱序发射 ⇒ 不同步时 `csrw fxcr/frm` 之后的 FP 指令会读到旧值。
  // 闸门用 ex_sys 的串行握手：CSR/SYS 一被 SYS 口选中（`exec_ser_req` 是组合输出，
  // 与 P3 同拍）就压住 FP 口，直到它 commit 那拍（`exec_ser_done`）**之后**再过一拍
  // ——CSR 文件在 commit 拍末才更新，FP 项早一拍就会采到旧值。
  // 只压**比该串行项更年轻**的 FP 项（`rob_younger`）：无条件压会自锁 —— 若 FP 项
  // 更老，它会被压在 IQ 里永不发射，而更年轻的 CSR 永远等不到 ROB head。
  // 年龄取 P3 当前呈现的串行项 tag（`issue_tag[3]`：CSR/SYS 在 fire 前一直占着 P3）。
  // @agent-caution 闸门必须同时作用于 `issue_ready[5]` 与送进 FPU 的 `req_valid_i`：
  //   只压一处会让 IQ 不 pop 而 FPU 已接收（同一 uop 执行两次 + 写回两次）。
  logic                         fp_dis_hold;
  assign fp_dis_hold = (exec_ser_req | exec_ser_done) &&
                       rob_younger(issue_tag[5], issue_tag[3]);
  logic                         exec_fence_req;
  logic                         exec_fence_ack;
  logic                         exec_fence_ack_gated;
  logic                         exec_xret_valid;
  logic                         exec_xret_sret;
  logic                         exec_wfi;
  logic                         exec_ebreak;
  logic                         exec_dret;
  logic                         exec_sys_exc_valid;
  exc_cause_e                   exec_sys_exc_cause;
  logic [VA_W-1:0]              exec_sys_exc_tval;
  logic                         exec_sys_is_fence;
  logic                         exec_sys_is_sync;
  logic                         exec_sys_is_mret;
  logic                         exec_sys_is_sret;
  logic                         exec_csr_req;
  logic                         csr_commit_valid;
  logic [11:0]                  csr_commit_addr;
  csr_op_e                      csr_commit_op;
  // 调试抽象访问插到同一提交口时用的 wdata/rd_is_x0（源见第 14 节）
  logic [63:0]                  csr_commit_wdata;
  logic                         csr_commit_rd_is_x0;

  // ---- I-10d：P5 是否需要一个**整数**源 ---------------------------------
  // `fcvt.{h,s,d}.{w,wu,l,lu}`（FP_CVT_I2F）与 `fmv.{w,d,h}.x`（FP_MV_FX）的 rs1
  // 在整数域（`src_is_fp()` 已按 fp_op 判过），而 `fp_cvt_pipe`/`fp_add_lane`
  // 都从 `src1` 取这个整数位型 ⇒ 只需一个口。
  logic p5_int_src;
  assign p5_int_src = issue_valid[5] && (issue_uop[5].fu == FU_FPU) &&
                      ((issue_uop[5].fp_op == UOP_FP_CVT_I2F) ||
                       (issue_uop[5].fp_op == UOP_FP_MV_FX));

  // ---- I-129/I-132：P4 是否需要**整数第三源**（MAC 的累加数 / CMOV 的兜底值）
  // 第三源走第 7 组的 s1 读口（此前空置），送 `openpif_mdu_top.issue_c_i`。
  // MAC/CMOV 都被译码钉在 P4（FU_MUL）单发射口 ⇒ 每拍至多一条三源 op，单读口
  // 即可，无需跨口 mux 或仲裁。
  logic p4_src3_en;
  assign p4_src3_en = issue_valid[4] && (issue_uop[4].fu == FU_MUL) &&
                      (issue_uop[4].src_preg[2] != 9'd0);

  // ---- I-135：MEM 两条 lane 的**索引 store 数据**也要这个口 ----------------
  // `th.srb/srh/srw/srd` 的被存值在 rd 槽位 ⇒ 是第三源（decode 打 `uses_src2`
  // + idx marker，rename 换名到 `src_preg[2]`）。判据与 LSU 的
  // `u_is_idx_store = lsu_is_idx_imm(imm) && is_store` 同源，外加
  // `src_preg[2] != 0`（`srb x0,…` 存常量零：preg 0 恒 0，不必占口）。
  logic [1:0] p67_src3_en;
  always_comb begin
    for (int m = 0; m < 2; m++)
      p67_src3_en[m] = issue_valid[6+m] && (issue_uop[6+m].fu == FU_LSU) &&
                       issue_uop[6+m].is_store &&
                       (issue_uop[6+m].src_preg[2] != 9'd0);
  end

  // A2：P0..P7 → 各执行口。分支只走 P3；CSR/SYS 串行项在 W1 处理。
  // =========================================================================
  // D-1：store base 的**早期读** + 地址早写（`SO_FASTPATH` 门控）
  //   借用整数 PRF 组 7 的 s0 读口（`rd_en[7]=p5_int_src|p4_src3_en|p67_src3_en`）：
  //   这三路在 CoreMark 恒 0 ⇒ 借用零面积；被占用时**不早读**（该 store 少一次早写，
  //   退回 `STORE_ORDER` 保守挡，正确性不受影响）。
  //   `SO_FASTPATH=0` 时整段被常量折叠 ⇒ 默认构建的 PRF 端口时序零变化。
  //   `so_wr_nb` 固定 16（保守上限）：不区分成对 store 也不会漏别名，代价是靠近
  //   8 B 块边界的少量假别名；拿到 pair 标记后可收窄。
  // =========================================================================
  logic        so_rd_sel;
  logic [8:0]  so_rd_preg;
  logic        so_wr_v;
  logic [6:0]  so_wr_idx;
  logic [11:0] so_wr_off;
  logic [4:0]  so_wr_nb;
  logic [7:0]  so_wr_rt;
  // 声明前移（g_so_ead 的写拍否决要用；VCS 先用后声明 = 1 bit 隐式线网）
  logic [255:0]                 wb_dead_tag_q;

  generate
    if (openpif_params_pkg::SO_FASTPATH) begin : g_so_ead
      // 三级：A=pick(dispatch) → B=PRF 地址（**晚一拍**，避开"本拍写回"的
      //   `src_ready`：rename 的 `int_rdy_eff` 含"本拍写回"，当拍读阵列拿不到值，
      //   而 PRF 影子断言 `STALE-READ` 也不允许；晚一拍后值已落阵列）→ C=写 ead。
      logic        a_v;
      logic [2:0]  a_l;
      logic        b_v;
      logic [8:0]  b_preg;
      logic [6:0]  b_idx, q_idx;
      logic [63:0] b_imm, q_imm;
      logic [7:0]  b_rt,  q_rt;
      logic        q_v;
      logic [7:0]  q_rt_ack;   // 与 SQ 确认（写后一拍）对齐的 rob_tag
      logic [63:0] b_base;     // B 拍（PRF 地址拍）的组合读数据；PRF RDLAT=0
      always_comb begin
        a_v = 1'b0;
        a_l = 3'd0;
        for (int l = DISP_W - 1; l >= 0; l--) begin
          // 索引 store（th.srb 族 / FP th.fsrd 族：`addr = rs1 + (rs2 << imm2)`）
          // **不得早写**：`imm` 是 `lsu_is_idx_imm` 标记（不是地址偏移），真实地址
          // 还需要**索引寄存器 rs2**（第二源），glue 的 "PRF[base]+imm" 算不出它。
          // 早写一个垃圾地址会让 I1 别名检查漏判真实重叠 ⇒ 年轻 load 读到旧值
          // （实测 legacy m3_xt_memidx / m3_cache_cov 在 flip 构建自检失败）。
          if (back_disp_valid[l] && back_disp_uop[l].is_store &&
              back_disp_uop[l].src_ready[0] && !back_disp_uop[l].exc_valid &&
              !openpif_lsu_pkg::lsu_is_idx_imm(back_disp_uop[l].imm)) begin
            a_v = 1'b1;
            a_l = 3'(l);
          end
        end
      end
      // 组 7 被原消费者占用 ⇒ 本拍不早读（该 store 退回保守挡，正确性不受影响）
      // G3 压力版（+mempar_grp7_force）：强制"组 7 恒被占用"⇒ 早读全让位、影子
      //   恒不置位，退回全保守挡 —— 借用零收益路径的回归证明（应与默认态逐位一致）。
      logic d1_grp7_force;
`ifndef SYNTHESIS
      initial d1_grp7_force = $test$plusargs("mempar_grp7_force");
`else
      always_comb d1_grp7_force = 1'b0;
`endif
      assign so_rd_sel  = b_v && !d1_grp7_force &&
                          !(p5_int_src || p4_src3_en || (|p67_src3_en));
      assign so_rd_preg = b_preg;
      always_ff @(posedge clk_i or negedge rst_n) begin
        if (!rst_n) begin
          b_v <= 1'b0; b_preg <= '0; b_idx <= '0; b_imm <= '0; b_rt <= '0;
          q_v <= 1'b0; q_idx <= '0; q_imm <= '0; q_rt <= '0; q_rt_ack <= '0;
          b_base <= '0;
        end else begin
          b_v    <= a_v;
          b_preg <= back_disp_uop[a_l].src_preg[0];
          b_idx  <= 7'(back_disp_uop[a_l].sq_idx);
          b_imm  <= back_disp_uop[a_l].imm;
          b_rt   <= back_disp_uop[a_l].rob_tag;
          q_v    <= so_rd_sel;
          b_base <= rd_data[7][0];   // PRF RDLAT=0：数据只在地址拍有效
          q_idx  <= b_idx;
          q_imm  <= b_imm;
          q_rt   <= b_rt;
          // 与 LSU 的 `so_ead_ack_valid_o`（写后一拍）严格对齐：ack 拍的 rt
          q_rt_ack <= q_rt;
        end
      end
      // 早期写拍必须确认该 store **仍活着**：pick(A)→写(C) 隔两拍，期间 flush/
      //   redirect 杀掉 store 时 glue 流水不会自动取消 —— 死 store 的 ead 写会在
      //   SQ 留下永久 `eadv=1` 幽灵（没有任何清零点，I1 视图挡死更年轻 load ⇒
      //   ROB 头停摆）。用 `wb_dead_tag_q`（与 LSU 完成门同一"本代已作废"机制）
      //   在写拍否决；与写拍同沿的 flush 由 SQ 的"清胜于写"次序兜底。
      assign so_wr_v   = q_v && !wb_dead_tag_q[q_rt];
      assign so_wr_idx = q_idx;
      assign so_wr_off = 12'(b_base + q_imm);
      assign so_wr_nb  = 5'd16;
      assign so_wr_rt  = q_rt;
      assign so_rt_ack = q_rt_ack;
      // D-1 同源审计拷贝：**同一拍**的 LSU 基准（`po_base_o`）+ 包内唯一公式
      //   `lsu_po_seq()`（禁止手写差式 —— 第一版 D-1 死锁的类别），与 LSU 内部键
      //   逐拍对账（断言见下）。
      assign so_wr_seq = openpif_lsu_pkg::lsu_po_seq(po_base_obs, rob_head_ext[ROB_W-1:0], so_wr_rt);
    end else begin : g_no_so_ead
      assign so_rd_sel  = 1'b0;
      assign so_rd_preg = '0;
      assign so_wr_v    = 1'b0;
      assign so_wr_idx  = '0;
      assign so_wr_off  = '0;
      assign so_wr_nb   = '0;
      assign so_wr_rt   = '0;
      assign so_rt_ack  = '0;
      assign so_wr_seq  = '0;
    end
  endgenerate

`ifndef SYNTHESIS
  // D-1 同源断言（逐拍）：core_top 审计拷贝（共享函数 + 同拍 `po_base_o`）必须
  //   与 LSU 内部键（`ead_seq_o`）位相等。等价输入下不可能不等 ⇒ 一旦报错即
  //   公式双写/基准漂移（第一版 D-1 死锁的类别）。
  always_ff @(posedge clk_i) begin
    if (rst_n && openpif_params_pkg::SO_FASTPATH && so_wr_v &&
        (so_wr_seq !== ead_seq_obs)) begin
      $error("d1core: so_wr_seq 同源断言失败 rt=%0d core=%0d lsu=%0d",
             so_wr_rt, 16'(so_wr_seq), 16'(ead_seq_obs));
    end
  end
`endif


  always_comb begin
    for (int p = 0; p < 4; p++) begin
      // P0..P2 = ALU 分区；P3 = BR/CSR/SYS（ALU 永不出自 P3）。
      // 分区已由 `fu` 唯一决定（issue_pkg::fu_to_part），故不再用 is_branch 二次过滤
      // ——IQ 输出的 is_branch 恒 0（见 bpu_e1_br_valid 处说明），该条件无意义。
      alu_valid[p] = issue_valid[p] && (issue_uop[p].fu == FU_ALU);
      alu_op[p]    = alu_op_e'(issue_uop[p].alu_op);
      alu_a[p]     = rd_data[p][0];
      alu_b[p]     = issue_uop[p].alu_b_sel ? issue_uop[p].imm : rd_data[p][1];
      alu_pc[p]    = issue_uop[p].pc;
      alu_dst[p]   = issue_uop[p].dst_preg[0];
      alu_rob[p]   = issue_uop[p].rob_tag;
    end

    // 用 fu 判分支：`uop_t.is_branch` 不在 IQ 表项里（iq_entry_t 无该字段，
    // iq_to_uop 也不重建），IQ 输出的 is_branch 恒 0。BR 分区只承载
    // FU_BR/FU_CSR/FU_SYS，故 `fu == FU_BR` 与 decode 的 is_branch 等价。
    ebr_valid[0]    = issue_valid[3] && (issue_uop[3].fu == FU_BR);
    ebr_valid[1]    = 1'b0;        // 单分支端口（backend.md §3.1）
    ebr_op[0]       = br_op_e'(issue_uop[3].br_op);
    ebr_op[1]       = BR_NONE;
    ebr_a[0]        = rd_data[3][0];
    ebr_b[0]        = rd_data[3][1];
    ebr_a[1]        = '0;
    ebr_b[1]        = '0;
    ebr_pc[0]       = issue_uop[3].pc;
    ebr_pc[1]       = '0;
    ebr_imm[0]      = issue_uop[3].imm;
    ebr_imm[1]      = '0;
    // I-18：预测随 uop 经 IQ 的 BR side-band 下来（pred_taken 只在本分支被
    // 预测 taken 时为 1；目标 2 B 粒度）。branch 单元据此不再把每个 taken 分支
    // 都判成 mispredict。
    ebr_pred_taken[0]  = issue_uop[3].pred_taken;
    ebr_pred_target[0] = issue_uop[3].pred_target;
    ebr_pred_taken[1]  = 1'b0;
    ebr_pred_target[1] = '0;
    ebr_id[0]       = issue_uop[3].br_id;
    ebr_id[1]       = '0;
    ebr_rob[0]      = issue_uop[3].rob_tag;
    ebr_rob[1]      = '0;
    ebr_dst[0]      = issue_uop[3].dst_preg[0];
    ebr_dst[1]      = '0;
    // 指令长度（链接值 = pc + len）。`uop_t.len`/`rvc` **有意不进** IQ 表项/sideband
    // （FC-08/SC-ILEN by-design：长度是原始指令字的纯函数，再传一份就是双源）。
    // 若按「发射后重建的 uop.len」取，恒 0 ⇒ RVC 的 `c.jalr/c.jal` 会把返回地址
    // 写成 pc+4，2 mod 4 的返回点被跳过（I-30 第三处分歧：0x258 `c.jalr s6` 的
    // ra 应是 0x25a，RTL 给 0x25c）。判据用 sideband 里透传的原始指令字：
    // decode 的 `uop.inst` 是取指原文（RVC 为 16 bit 零扩展，不展开），低 2 位
    // != 11 ⇔ 16 b。派生口径的唯一性由本文件尾部的 SC-ILEN (b)/(c) 断言钉住，
    // 全部长度消费者见 interface.md §4 与 frontend.md §7。
    ebr_len[0]      = (issue_uop[3].inst[1:0] != 2'b11) ? 3'd2 : 3'd4;
    ebr_len[1]      = 3'd4;

    for (int m = 0; m < 2; m++) begin
      agu_valid[m]    = issue_valid[6+m];
      agu_base[m]     = rd_data[5+m][0];
      agu_offset[m]   = issue_uop[6+m].imm;
      agu_size[m]     = issue_uop[6+m].mem_size;
      agu_is_store[m] = issue_uop[6+m].is_store;
    end

    // PRF 读组：rp0..rp4 ← P0..P4，rp5 ← P6，rp6 ← P7
    rd_en   = '0;
    rd_addr = '0;
    for (int g = 0; g < 5; g++) begin
      rd_en[g]      = issue_valid[g];
      rd_addr[g][0] = issue_uop[g].src_preg[0];
      rd_addr[g][1] = issue_uop[g].src_preg[1];
    end
    rd_en[5]      = issue_valid[6];
    rd_addr[5][0] = issue_uop[6].src_preg[0];
    rd_addr[5][1] = issue_uop[6].src_preg[1];
    rd_en[6]      = issue_valid[7];
    rd_addr[6][0] = issue_uop[7].src_preg[0];
    rd_addr[6][1] = issue_uop[7].src_preg[1];
    // I-10d：rp7 = P5 的**整数源**（`fcvt.*.{w,wu,l,lu}` / `fmv.*.x` 的 rs1）。
    // I-129/I-132：**同一个组的 s1 读口**改作「整数第三源」专用口（MAC/CMOV 的
    // rd 旧值）。该口此前恒不选通、`rd_data[7][1]` 全文件无消费者，复用不新增
    // PRF 端口、不动 `p = 2g+s` 映射与生成宏（exec_pkg:34-37 明令不可加口）。
    // 结构保证「每拍至多一条三源 int op」：MAC/CMOV 都被钉在 P4（FU_MUL）单发射
    // 口，第三读口只有这一条，因此不存在两条三源 op 抢口。
    // `src_preg[2] != 0` 是充分且必要的选通条件：除 MAC/CMOV 外，P4 上的 uop
    // 的 `src_preg[2]` 恒为 0（rename 对普通指令填 0）；FMA 的三源在 P5，不在此口。
    // rd == x0 时 src_preg[2] = 0 ⇒ 不读口，第三源取 preg 0 = 0，与 x0 一致。
    // P5 是整数源（s0）与 P4 是三源 op 时同拍各读一次本组的一个口：s0/s1 独立
    // 选通，`rd_data[7][0]` 只在 p5_int_src 时被选择（见 fp_req.src1 处），无冲突。
    // 三个需求方共用 rp7.s1：P5 整数源用 s0、P4（MAC/CMOV）与 P6/P7（索引 store
    // 数据）争 s1。优先级 = P4 > lane0 > lane1，被挡的一方由 `lsu_issue_mask`
    // 反压回 IQ（见下方仲裁），因此本拍选中的那个值就是唯一有效值。
    rd_en[7]      = p5_int_src || p4_src3_en || (|p67_src3_en);
    rd_addr[7][0] = issue_uop[5].src_preg[0];
    // D-1：让位给 store base 早期读（`SO_FASTPATH=0` 时下面两句被常量折叠）
    if (openpif_params_pkg::SO_FASTPATH && so_rd_sel) begin
      rd_en[7]      = 1'b1;
      rd_addr[7][0] = so_rd_preg;
    end
    rd_addr[7][1] = p4_src3_en    ? issue_uop[4].src_preg[2] :
                    p67_src3_en[0] ? issue_uop[6].src_preg[2] :
                    p67_src3_en[1] ? issue_uop[7].src_preg[2] : 9'd0;

    // fp 读口（4R，fpu_vector.md §2.1.1 / §4）：
    //   fp0/fp1/fp2 = P5 的 fs1/fs2/fs3（FMA 三源；非 FMA 的 fs3 不读）
    //   fp3         = FP store 数据源（P6/P7）
    // P5(FP) 与 P6/P7(MEM) 可同拍发射（issue_top 是单 IQ 8 grant），所以 store
    // 数据不能复用 fp1 —— 4R 是「同拍 FP uop + FP store」唯一无结构互锁的解。
    // 整数源的 uop（I-10d）没有 fp 源：fs1/fs2 不选通（否则会拿整数物理号的
    // 低 8 位去读 fp 阵列，返回无关数据且白耗一个读口）。
    fp_rd_en[0]   = issue_valid[5] && !p5_int_src;
    fp_rd_addr[0] = p5_int_src ? '0 : issue_uop[5].src_preg[0][FP_PREG_W_-1:0];
    fp_rd_en[1]   = issue_valid[5] && !p5_int_src;
    fp_rd_addr[1] = p5_int_src ? '0 : issue_uop[5].src_preg[1][FP_PREG_W_-1:0];
    fp_rd_en[2]   = issue_valid[5] && (issue_uop[5].fu == FU_FMA);
    fp_rd_addr[2] = issue_uop[5].src_preg[2][FP_PREG_W_-1:0];
    // S5 切片 2b：第 5 fp 读口 = 向量 .vf 的标量源（rs1 = f 寄存器，FP 域）
    // 第 9 口（P8）不在 issue_valid[7:0] 里：它走 exec_top 的 vec 口
    fp_rd_en[4]   = vec_issue_valid &&
                    (vec_issue_uop.fp_op == UOP_FP_VF_SCALAR);
    fp_rd_addr[4] = vec_issue_uop.src_preg[0][FP_PREG_W_-1:0];
    fp_rd_en[3]   = fp_st_lane0 | fp_st_lane1;
    fp_rd_addr[3] = fp_st_lane1 ? issue_uop[7].src_preg[1][FP_PREG_W_-1:0]
                  : fp_st_lane0 ? issue_uop[6].src_preg[1][FP_PREG_W_-1:0]
                                : issue_uop[7].src_preg[1][FP_PREG_W_-1:0];
  end

  // I-19b：正确解析的分支释放自己的 checkpoint（E1 单分支口 ⇒ 至多一个事件/拍）。
  // mispredict 分支由 flush_ctrl 的 ren_br_resolve 走 restore 路径释放。
  assign br_ok_rel_valid = ebr_valid[0] && !exec_br_misp[0] && !exec_br_exc_valid[0];

  // I-184 候选 1：exec 拍的截断信息送到 rename（用于同拍算出可回收边界）。
  // `exec_redirect_valid`/`exec_redirect_rob` 在 FTQ 实例之后才声明，故先声明别名
  // （`exec_squash_v/tag`）在这里驱动 —— 否则 VCS 会给端口连接造隐式 1 bit 网络。
  assign exec_squash_v   = exec_redirect_valid;
  assign exec_squash_tag = exec_redirect_rob;
  assign br_ok_rel_id    = exec_br_id[0];

  // PRF 由 exec_top 内部持有（openpif_prf 已在 exec block 内例化）：
  // core_top 只提供读地址/使能与写口（fp 写口来自 wb_arb，int 写口由 exec 内部
  // 的 w0..w5 + mdu_wb/lsu_wb 形成），读数据从 exec_top.rd_data_o/fp_rd_data_o 取。

  // ---- A2b：P3 的 CSR/SYS 口（ex_sys）-----------------------------------
  // CSR 与 SYS 共用 P3：该口的 ALU 结果由 exec_top 在 sys_valid 期间丢弃。
  // S1（2026-12-02）：vset 族（FU_VEC）同走 P3 的 ex_sys 槽（is_vecop_c 路径）；
  //   不并入时 op_valid 恒 0 ⇒ fire 恒 0 ⇒ issue_ready[3] 永不放行（死锁）。
  assign sys_valid    = issue_valid[3] &&
                        ((issue_uop[3].fu == FU_CSR) || (issue_uop[3].fu == FU_SYS) ||
                         (issue_uop[3].fu == FU_VEC));
  assign sys_csr_addr = issue_uop[3].csr_addr;
  assign sys_csr_op   = issue_uop[3].csr_op;
  // I-158：CSR **立即数**形态（csrrwi/csrrsi/csrrci，SYSTEM opcode 0x73 + funct3=101/110/111）
  // 的写值是 zimm，不是 rs1 寄存器值。decode 对这三种形态做的是
  // `r.imm = {59'd0, rs1[4:0]}(=zimm); r.rs1 = 5'd0`（decode_pkg「CSR 立即数形式」段），
  // 所以 rd_data[3][0] 恒为 x0=0 —— 只接寄存器值会让**所有 CSR 立即数写都写成 0**，
  // 且 `csrrsi/csrrci` 的 src=0 还会被 ex_sys 的 `rd_only_form_c` 判成"只读、不写 CSR"。
  // 症状：官方 ISA_IMAC 的 `MIE_CSRRWI`（csrrwi mie,31 后读回应为 0xA）读到 0。
  // `imm` 随 IQ 透传（issue_pkg 的 entry 打包/重建都带 imm），等价于 inst[19:15] 零扩展
  // （uimm5 仅 5 bit）；FENCE/ECALL 等 SYS 形态 funct3=000 ⇒ 条件不成立，仍用寄存器值。
  // S1（2026-12-02）：vsetivli（opcode 0x57 + funct3=111 + bits31:30=11）的 AVL 同是
  //   uimm5 立即数（decode 写进 uop.imm、rs1 清 0）——不并入此门时 src 取到 x0=0，
  //   vl 恒 0（m4_vset T6 实测 a0=0）。
  logic sys_csr_imm;
  assign sys_csr_imm  = ((issue_uop[3].inst[6:0] == 7'h73) &&
                         (issue_uop[3].inst[14:12] >= 3'b101)) ||
                        ((issue_uop[3].inst[6:0] == 7'h57) &&
                         (issue_uop[3].inst[14:12] == 3'b111) &&
                         (issue_uop[3].inst[31:30] == 2'b11));
  assign sys_src      = sys_csr_imm ? issue_uop[3].imm : rd_data[3][0];
  assign sys_dst      = issue_uop[3].dst_preg[0];
  assign sys_rob      = issue_uop[3].rob_tag;
  // fence 类（fence/fence.tso/fence.i/SYNC）：ex_sys 要求 SQ 空 + LSU 排空 ack；
  // MRET/SRET/WFI/EBREAK/DRET/SFENCE 不等排空（与 ROB 的 ser_done 口径一致）。
  // `uop_t` 的 is_mret/is_sret/is_wfi/is_ebreak/is_dret 与 fence_i/fence_tso 都
  // **不随 IQ 透传**（iq_entry_t 203 b 与 iq_sb_t 50 b 都没有这些位）⇒ 发射口
  // 重建的 uop 上它们恒 0，直接用会把 WFI/EBREAK/DRET 当成 fence、并让
  // ebreak/ecall 静默 NOP。这里与 dispatch 的 dec_mret/dec_sret 同法，用架构
  // 编码从 `uop.inst` 恢复（`openpif_exec_pkg::sys_is_*`，唯一口径）。
  logic exec_sys_is_ecall, exec_sys_is_ebreak, exec_sys_is_wfi, exec_sys_is_dret;
  logic exec_sys_is_xt_cache;   // A-169：th.*cache.* 21 条（按编码重建，同下法）
  logic exec_sys_is_fencei, exec_sys_is_fence_enc, exec_sys_is_fence_tso;
  assign exec_sys_is_mret   = openpif_rename_pkg::dec_mret(issue_uop[3].inst);
  assign exec_sys_is_sret   = openpif_rename_pkg::dec_sret(issue_uop[3].inst);
  assign exec_sys_is_ecall  = openpif_exec_pkg::sys_is_ecall(issue_uop[3].inst);
  assign exec_sys_is_ebreak = openpif_exec_pkg::sys_is_ebreak(issue_uop[3].inst);
  assign exec_sys_is_wfi    = openpif_exec_pkg::sys_is_wfi(issue_uop[3].inst);
  assign exec_sys_is_xt_cache = openpif_decode_pkg::xth_is_cache(issue_uop[3].inst);
  // I-634/G1：三个整表 CMO 的维护类型（01=call 10=ciall 11=iall）。
  // QY_CMO_WIRE=1：kind 交给 LSU（三态 FSM + L1D 维护引擎），其余 CMO 指令
  // （按行 / L1C-icache / L2 作用域）kind=00，继续走 SYNC 屏障通道。
  // **必须同时判 opcode = custom-0 (0x0b)**：`xth_cmo_kind` 只按 f12 位段判，
  //   同一 f12 在别的 opcode 上可能合法（如 vsetvli vtypei=0x01 且 rs1=x0），
  //   P3 槽上的非 CMO 指令因此可能被误判成一条整表 CMO。
  localparam bit QY_CMO_WIRE = 1'b1;
  logic [1:0]    exec_sys_cmo_kind;
  logic          exec_sys_is_cmo;
  assign exec_sys_cmo_kind = (QY_CMO_WIRE && (issue_uop[3].inst[6:0] == 7'h0b))
                           ? openpif_decode_pkg::xth_cmo_kind(issue_uop[3].inst[31:20])
                           : 2'b00;
  assign exec_sys_is_cmo   = (exec_sys_cmo_kind != 2'b00);
  // I-593：行类 icache CMO（iva/ipa）判定（编码唯一口径 = xth_icmo_op）。
  // 整表类（iall/ialls）由 exec_pkg::sys_is_fencei 并入 fence.i 通道，不经此。
  // 走线 exec_sys_icmo_* 已前置声明（u_fetch_top 实例化之前）。
  logic          exec_sys_is_icmo_line;
  assign exec_sys_is_icmo_line =
      (issue_uop[3].inst[6:0] == 7'h0b) &&
      (openpif_decode_pkg::xth_icmo_op(issue_uop[3].inst[31:20],
                                       issue_uop[3].inst[19:15]) == 2'b10);
  // I-594：th.l2cache.*（call/iall/ciall）——子操作沿用 L2 的 wstrb[1:0] 口径
  // （0=clean 1=flush 2=invalidate；2'b11=非 l2cache）。序列化点 = fence 类屏障
  // （exec_sys_is_sync 通道），ack 后经 CIU 口发 L2 整表 scan、等完成回执再退休。
  logic          exec_sys_is_l2cmo, exec_sys_l2cmo_req, exec_sys_l2cmo_done;
  logic [1:0]    exec_sys_l2cmo_subop;
  logic          l2_ciu_cmo_sent_q;
  assign exec_sys_l2cmo_subop =
      openpif_decode_pkg::xth_l2cmo_subop(issue_uop[3].inst[31:20]);
  assign exec_sys_is_l2cmo = (issue_uop[3].inst[6:0] == 7'h0b) &&
                             (exec_sys_l2cmo_subop != 2'b11);
  // I-595：按行 dcache CMO（cpa/cva/ipa/iva/cipa/civa/cpal1/cval1）——
  //   序列化点 = fence 类屏障（SYNC 通道），ack 后 ① L1D 单行引擎（LSU 透传）
  //   ② l2_en 的 6 条再经 CIU 按行 CMO（L2_CIU_SELF_CMO，addr=rs1）→ 放行退休。
  //   VA 类按「有效地址==物理地址」口径直用 rs1（U-ISA-5/ISA-P-5 遗留）。
  logic [5:0]    exec_sys_dcmo_f;
  logic          exec_sys_is_dcmo, exec_sys_dcmo_l2_en, exec_sys_dcmo_req;
  logic [1:0]    exec_sys_dcmo_op, exec_sys_dcmo_l2_subop;
  logic [PA_W-1:0] exec_sys_dcmo_pa;
  logic          exec_sys_dcmo_done, exec_sys_dcmo_l2_req, exec_sys_dcmo_l2_done;
  logic [PA_W-1:0] exec_sys_dcmo_l2_addr;
  // G1：按 set/way 的 dcache CMO（csw/cisw/isw）—— 与按行同一序列化点与 L1D
  //   单行引擎，只有寻址方式不同：rs1 = {way=rs1[31], set=rs1[13:6]}，无 L2
  //   相位（手册 §18.4：仅操作当前核）。编码 opcode=0x0b、funct3=0、rd=0、
  //   bit25=1、操作号 1/2/3（与整表 call/ciall/iall 共用操作号，靠 bit25 区分；
  //   与 decode 的 `xth_cmo_legal` 同表）。子操作沿用按行 op 编码：
  //   1=csw=clean、3=cisw=clean+inval、2=isw=inval。
  //   rs1 的取用依赖 decode 的 `r.rs1 = imm12[5] ? rs1 : 0`（bit25=1 才读）。
  logic          exec_sys_is_swcmo;
  logic [1:0]    exec_sys_swcmo_op;
  always_comb begin
    exec_sys_is_swcmo = 1'b0;
    exec_sys_swcmo_op = 2'b00;
    if ((issue_uop[3].inst[6:0] == 7'h0b) &&
        (issue_uop[3].inst[14:12] == 3'b000) &&      // funct3=0
        (issue_uop[3].inst[11:7] == 5'd0) &&         // rd=0
        issue_uop[3].inst[25]) begin                 // 携带 rs1 的形态
      unique case (issue_uop[3].inst[24:20])
        5'h01: begin exec_sys_is_swcmo = 1'b1; exec_sys_swcmo_op = 2'b00; end  // csw
        5'h02: begin exec_sys_is_swcmo = 1'b1; exec_sys_swcmo_op = 2'b01; end  // isw
        5'h03: begin exec_sys_is_swcmo = 1'b1; exec_sys_swcmo_op = 2'b10; end  // cisw
        default: ;
      endcase
    end
  end
  assign exec_sys_dcmo_f  = exec_sys_is_swcmo
                          ? {1'b1, 1'b0, 2'b00, exec_sys_swcmo_op}
                          : openpif_decode_pkg::xth_dcmo_line(issue_uop[3].inst[31:20]);
  assign exec_sys_is_dcmo = (issue_uop[3].inst[6:0] == 7'h0b) && exec_sys_dcmo_f[5];
  assign exec_sys_dcmo_l2_en    = exec_sys_dcmo_f[4];
  assign exec_sys_dcmo_l2_subop = exec_sys_dcmo_f[3:2];
  assign exec_sys_dcmo_op       = exec_sys_dcmo_f[1:0];
  assign exec_sys_is_dret   = openpif_exec_pkg::sys_is_dret(issue_uop[3].inst);
  assign exec_sys_is_fencei = openpif_exec_pkg::sys_is_fencei(issue_uop[3].inst);
  // FENCE / vendor SYNC 的 MISC-MEM 编码（f3 != 001，即非 fence.i）
  assign exec_sys_is_fence_enc = openpif_exec_pkg::sys_is_fence(issue_uop[3].inst);
  assign exec_sys_is_fence_tso = (issue_uop[3].inst == 32'h8330_000F);
  // 需要 LSU 排空的集合：MISC-MEM 的 fence/fence.tso/fence.i + 带 serializing 的
  // 非 SYSTEM 串行项（vendor SYNC）。SYSTEM 子类（ecall/ebreak/wfi/dret/xret）
  // 本身也是 serializing，但不等排空。
  // S1（2026-12-02）：`FU_VEC`（vset 族）也带 serializing，但其完成判据是
  //   is_rob_head（ex_sys 的 vecop 路径），**不经过 LSU 排空通道**——若不排除，
  //   vset 被当成 SYNC 等待 fence_ack，而 fence_req_o 只由 is_sys_c 拉高
  //   （LSU 永远不会 arm），自锁死（m4_vset 首跑实测：retire 冻在 10）。
  assign exec_sys_is_fence = exec_sys_is_fence_enc |
                             (issue_uop[3].serializing &
                              (issue_uop[3].fu != FU_VEC) &
                              ~(exec_sys_is_ecall | exec_sys_is_ebreak |
                                exec_sys_is_wfi | exec_sys_is_dret |
                                exec_sys_is_mret | exec_sys_is_sret));
  // SYNC 子类：fence 类里非 fence.i / 非 fence.tso 的那部分（vendor SYNC 与普通
  // fence 共用同一 bar_done 判据，只是 LSU 用另一个通道认领）。
  assign exec_sys_is_sync  = exec_sys_is_fence & ~exec_sys_is_fencei &
                             ~exec_sys_is_fence_tso;
  // LSU 排空完成：fence / sync / CMO 三个通道的 done 脉冲即 ack（bar_done 判据
  // 相同；CMO 通道额外要求 L1D 维护序列完成，见 openpif_lsu 的 CMO 三态序列）。
  assign exec_fence_ack    = lsu_fence_done | lsu_sync_done | lsu_cmo_done;

  // 声明前置（stock DC 按序解析 SV）：exec_top 的 `fp_wr_tag_i` 用到这两条 FP 写回
  // ROB tag。正式定义仍在 fpu 小节，此处只把名字提到首次使用之前，逻辑不变。
  logic [ROB_W-1:0]             fpu_fp_wb_rob;
  logic [ROB_W-1:0]             fpu_fp_wb1_rob;

  // 每个 ROB tag 当前那一代的**目的 preg**（rename 分配时写）。迟到完成的
  // (tag, preg) 与它不一致 ⇒ 该完成属于上一代（已被 squash），必须整笔屏蔽；
  // 这也消除了"tag 被重分配后 wb_dead_tag 清位 ⇒ 迟到完成漏检"的窗口
  // （hello_world 实测：tag 253 重分配时仍有一笔写 PRF 的完成在途）。
  // I-110：`{preg2, preg1}` 18 bit —— 双目的条（`th.ldd`）的两笔完成分别写
  // preg1/preg2，两笔都要能通过这道理迟完成判据（否则第二笔被永久吞掉 ⇒ ROB
  // 认为还欠一笔 ⇒ head 卡死）。
  logic [255:0][17:0]           wb_tag_preg_q;
  logic                         lsu_wb_head_dead;
  logic                         lsu_wb_head_preg_ok;

  // D-RVV-01：向量配置单元（main 的 P1 切片：i_set_* 同拍 o_set_*）+ 7 条向量 CSR。
  //   **必须前置声明**：exec_top 实例（下方）先用这些信号；stock DC 按序解析 SV，
  //   先用后声明会先造隐式网络、再显式声明 ⇒ `VER-954 already been defined`（2026-12-02 DC 实测）。
  // D-RVV-01：向量配置单元（main 的 P1 切片：i_set_* 同拍 o_set_*）+ 7 条向量 CSR
  logic                         vec_csr_hit, vec_csr_ro, vec_csr_wr_ill, vec_csr_we;
  logic [63:0]                  vec_csr_rdata;
  logic [63:0]                  vec_set_rd;
  logic                         vec_set_wr_rd, vec_set_vill, vec_set_dirty;
  logic [63:0]                  vec_set_vtype, vec_set_avl;
  logic                         vec_set_valid, vec_set_avl_vlmax, vec_set_rd_x0;
  logic [63:0]                  vec_state_vtype;
  logic [7:0]                   vec_state_vl;
  logic [6:0]                   vec_state_vstart;
  logic [1:0]                   vec_state_vxrm;
  logic                         vec_state_vxsat, vec_state_vill;

  openpif_exec_top #(
      // S2/M4：向量执行面（第 9 发射口 + 第 9 PRF 读组），仅 RVV 构建例化逻辑
      .VEC_RD_GROUP (openpif_params_pkg::RVV_VEC_PORT &&
                     openpif_params_pkg::RVV_VEC_PART_READY)
  ) u_exec_top (
      .clk_i            (clk_i),
      .rst_n_i          (rst_n),
      .alu_valid_i      (alu_valid),
      .alu_op_i         (alu_op),
      .alu_a_i          (alu_a),
      .alu_b_i          (alu_b),
      .alu_pc_i         (alu_pc),
      .alu_dst_i        (alu_dst),
      .alu_rob_i        (alu_rob),
      .br_valid_i       (ebr_valid),
      .br_op_i          (ebr_op),
      .br_a_i           (ebr_a),
      .br_b_i           (ebr_b),
      .br_pc_i          (ebr_pc),
      .br_imm_i         (ebr_imm),
      .br_pred_taken_i  (ebr_pred_taken),
      .br_pred_target_i (ebr_pred_target),
      .br_id_i          (ebr_id),
      .br_rob_i         (ebr_rob),
      .agu_valid_i      (agu_valid),
      .agu_base_i       (agu_base),
      .agu_offset_i     (agu_offset),
      .canon_en_i       (canon_en),          // 取指侧（branch）：当前特权
      .canon_en_mem_i   (canon_en_mem),      // 数据侧（AGU）：有效特权（MPRV/MPP）
      .agu_size_i       (agu_size),
      .agu_is_store_i   (agu_is_store),
      .sys_valid_i          (sys_valid),
      .sys_fu_i             (issue_uop[3].fu),
      .sys_csr_addr_i       (sys_csr_addr),
      .sys_csr_op_i         (sys_csr_op),
      .sys_src_i            (sys_src),
      .sys_dst_i            (sys_dst),
      // rd == x0 的判定用 **dst_preg == 0**，不能用 `issue_uop.dst_arch`：
      // `dst_arch` 不进 IQ 表项（iq_entry_t 只有物理号），发射后重建的 uop 里它恒 0
      // ⇒ `dst_is_x0_i` 恒 1 ⇒ ex_sys 的 rd 写回被永久抑制（I-40：rdcycle 的值
      // 从不进 PRF，消费者读到该 preg 的旧内容）。"preg 0 = 无目的"本来就是本
      // 核的全局契约（rename 不给 x0 分配、wb_arb/PRF 都按 preg!=0 门控）。
      .sys_dst_is_x0_i      (sys_dst == '0),
      .sys_rob_i            (sys_rob),
      .sys_pc_i             (issue_uop[3].pc),
      .sys_inst_i           (issue_uop[3].inst),
      .sys_is_rob_head_i    (rob_head_ext[7:0] == issue_uop[3].rob_tag),
      .sys_is_fence_i       (exec_sys_is_fence),
      .sys_is_fencei_i      (exec_sys_is_fencei),
      // I-593：行类 icache CMO 的 L1I cacheop
      .sys_is_icmo_line_i   (exec_sys_is_icmo_line),
      .sys_icmo_req_o       (exec_sys_icmo_req),
      .sys_icmo_va_o        (exec_sys_icmo_va),
      .sys_icmo_done_i      (exec_sys_icmo_done),
      // I-594：th.l2cache.* 的 L2 整表 CMO
      .sys_is_l2cmo_i       (exec_sys_is_l2cmo),
      .sys_l2cmo_req_o      (exec_sys_l2cmo_req),
      .sys_l2cmo_done_i     (exec_sys_l2cmo_done),
      // I-595：按行 dcache CMO
      .sys_is_dcmo_i        (exec_sys_is_dcmo),
      .sys_dcmo_l2_en_i     (exec_sys_dcmo_l2_en),
      .sys_dcmo_req_o       (exec_sys_dcmo_req),
      .sys_dcmo_pa_o        (exec_sys_dcmo_pa),
      .sys_dcmo_done_i      (exec_sys_dcmo_done),
      .sys_dcmo_l2_req_o    (exec_sys_dcmo_l2_req),
      .sys_dcmo_l2_addr_o   (exec_sys_dcmo_l2_addr),
      .sys_dcmo_l2_done_i   (exec_sys_dcmo_l2_done),
      .sys_is_wfi_i         (exec_sys_is_wfi),
      .sys_is_ebreak_i      (exec_sys_is_ebreak),
      .sys_is_mret_i        (exec_sys_is_mret),
      .sys_is_sret_i        (exec_sys_is_sret),
      .sys_is_dret_i        (exec_sys_is_dret),
      .sys_is_ecall_i       (exec_sys_is_ecall),
      .sys_dec_exc_valid_i  (issue_uop[3].exc_valid),
      .sys_dec_exc_cause_i  (issue_uop[3].exc_cause),
      .sys_dec_exc_tval_i   (issue_uop[3].exc_tval),
      .sys_prv_i            (trap_prv),
      .sys_mstatus_i        (csr_mstatus),
      .sys_is_xt_cache_i    (exec_sys_is_xt_cache),
      .mcper_sper_i         (csr_mcper_sper),
      .mx_ucme_i            (csr_mxstatus[MX_UCME]),
      // D-RVV-01：vset 族（FU_VEC，P3 槽）
      .vec_rs1_val_i        (rd_data[3][0]),
      .vec_src2_i           (rd_data[3][1]),
      .vec_set_rd_i         (vec_set_rd),
      .vec_set_wr_rd_i      (vec_set_wr_rd),
      .vec_set_vill_i       (vec_set_vill),
      .vec_set_valid_o      (vec_set_valid),
      .vec_set_vtype_o      (vec_set_vtype),
      .vec_set_avl_o        (vec_set_avl),
      .vec_set_avl_vlmax_o  (vec_set_avl_vlmax),
      .vec_set_rd_x0_o      (vec_set_rd_x0),
      .csr_rdata_i          (csr_rdata),
      .csr_hit_i            (csr_hit),
      .csr_illegal_i        (csr_illegal),
      .sq_empty_i           (lsu_sq_empty),
      .fence_ack_i          (exec_fence_ack),
      .fflags_i             (csr_fflags),   // I-143：fcsr 家族由 CSR 持有
      .frm_i                (csr_frm),
      .csr_req_o            (exec_csr_req),
      .csr_addr_o           (exec_csr_req_addr),
      .csr_op_o             (exec_csr_req_op),
      .csr_wdata_o          (exec_csr_wdata),
      .csr_write_o          (exec_csr_write),
      .csr_rd_is_x0_o       (exec_csr_rd_is_x0),
      .csr_wb_en_o          (exec_csr_wb_en),
      .csr_wb_addr_o        (exec_csr_wb_addr),
      .csr_wb_wdata_o       (exec_csr_wb_wdata),
      .fcsr_wb_en_o         (exec_fcsr_wb_en),
      .fcsr_wb_wdata_o      (exec_fcsr_wb_wdata),
      .fcsr_we_o            (exec_fcsr_we),
      .fcsr_wdata_o         (exec_fcsr_wdata),
      .frm_o                (exec_frm),
      .sys_rd_valid_o       (exec_rd_valid),
      .sys_rd_o             (exec_rd),
      .sys_wb_valid_o       (exec_sys_wb_valid),
      .sys_wb_rob_o         (exec_sys_wb_rob),
      .ser_req_o            (exec_ser_req),
      .ser_done_o           (exec_ser_done),
      .fence_req_o          (exec_fence_req),
      .fence_ack_o          (exec_fence_ack_gated),
      .xret_valid_o         (exec_xret_valid),
      .xret_sret_o          (exec_xret_sret),
      .wfi_o                (exec_wfi),
      .ebreak_o             (exec_ebreak),
      .dret_o               (exec_dret),
      .sys_exc_valid_o      (exec_sys_exc_valid),
      .sys_exc_cause_o      (exec_sys_exc_cause),
      .sys_exc_tval_o       (exec_sys_exc_tval),
      .flush_i          (exec_flush),
      .flush_tag_i      (exec_flush_tag),
      // I-98：被 squash 的 tag 位图（exec 侧迟到完成不得写 PRF / 唤醒）
      .wb_dead_tag_i    (wb_dead_tag_q),
      .mdu_wb_valid_i   (mdu_wb.valid),
      .mdu_wb_i         (mdu_wb),
      .lsu_wb_valid_i   (lsu_wb_sel_pkt.valid),
      .lsu_wb_i         (lsu_wb_sel_pkt),
      // E2 提前写回（load-use 3→2）：读口前递源（比 w5 早一拍，不写 PRF）
      .lsu_e2_wb_valid_i (lsu_e2_wb_valid),
      .lsu_e2_wb_preg_i  (lsu_e2_wb_preg),
      .lsu_e2_wb_data_i  (lsu_e2_wb_data),
      .rd_en_i          (rd_en),
      .rd_addr_i        (rd_addr),
      .rd_data_o        (rd_data),
      .fp_rd_en_i       (fp_rd_en),
      .fp_rd_addr_i     (fp_rd_addr),
      .fp_rd_data_o     (fp_rd_data),
      .fp_wr_en_i       (fp_wr_en),
      .fp_wr_addr_i     (fp_wr_addr),
      .fp_wr_data_i     (fp_wr_data),
      .fp_wr_tag_i      ({fpu_fp_wb1_rob, fpu_fp_wb_rob}),
      .wb_o             (exec_wb),
      .br_taken_o       (exec_br_taken),
      .br_target_o      (exec_br_target),
      .br_misp_o        (exec_br_misp),
      .br_id_o          (exec_br_id),
      .br_rob_o         (exec_br_rob),
      .br_dst_i         (ebr_dst),
      .br_len_i         (ebr_len),
      .br_exc_valid_o   (exec_br_exc_valid),
      .br_exc_cause_o   (exec_br_exc_cause),
      .br_exc_tval_o    (exec_br_exc_tval),
      .br_exc_tval_hi_o (exec_br_exc_tval_hi),
      .redirect_valid_o (exec_redirect_valid),
      .redirect_pc_o    (exec_redirect_pc),
      .redirect_br_id_o (exec_redirect_br_id),
      .redirect_rob_o   (exec_redirect_rob),
      .agu_addr_valid_o (exec_agu_addr_valid),
      .agu_vaddr_o      (exec_agu_vaddr),
      .agu_canon_fault_o (exec_agu_canon_fault),
      .agu_vaddr_hi_o   (exec_agu_vaddr_hi),
      .agu_cross4k_o    (exec_agu_cross4k),
      .agu_misaligned_o (exec_agu_misaligned),
      .agu_is_store_o   (exec_agu_is_store),
      .bypass_valid_o   (exec_bypass_valid),
      .bypass_preg_o    (exec_bypass_preg),
      .bypass_data_o    (exec_bypass_data),
      .fp_bypass_valid_o (exec_fp_bypass_valid),
      .fp_bypass_preg_o  (exec_fp_bypass_preg),
      .fp_bypass_data_o  (exec_fp_bypass_data),
      // ---- S2/M4：第 9 发射口中继（VU 簇见下方 u_vu_exec）------------------
      .vec_valid_i       (vec_issue_valid),
      .vec_uop_i         (vec_issue_uop),
      .vu_ready_i        (vu_ready),
      .vec_ready_o       (vec_issue_ready),
      .vu_valid_o        (vu_req_valid),
      .vu_uop_o          (vu_req_uop),
      .vu_scalar_o       (vu_req_scalar),
      .vu_scalar2_o      (vu_req_scalar2)
  );

  // =========================================================================
  // 9. MDU（P4）与 FPU（P5）
  // =========================================================================
  logic                         mdu_issue_ready;
  logic                         mdu_div_busy;

  openpif_mdu_top u_mdu_top (
      .clk_i         (clk_i),
      .rst_n_i       (rst_n),
      .flush_i       (exec_flush),
      .flush_tag_i   (exec_flush_tag),
      .issue_valid_i (issue_valid[4]),
      // I-132：`mdu_op_e` 已加宽到 5 bit（追加 MAC/CMOV 的 16..23），uop_t.mdu_op
      // 本身就是 5 b，这里整宽透传 —— 不要再截 `[3:0]`（会把 16..23 折回旧编码）。
      .issue_op_i    (mdu_op_e'(issue_uop[4].mdu_op)),
      .issue_a_i     (rd_data[4][0]),
      .issue_b_i     (rd_data[4][1]),
      // I-129/I-132：整数第三源（rd 旧值）—— 第 7 组 s1 读口（见 p4_src3_en）。
      // MAC 作累加数、CMOV 作条件不成立时的兜底值；其余 P4 uop 该值不被选中
      // （src_preg[2]=0 ⇒ 读到 preg 0 的 0）。
      .issue_c_i     (rd_data[7][1]),
      // I-584：累加数旁路的 tag 必须是**累加数的物理号**（换名后链式 mula 每条读的
      // 是 P_{k-1}，不是消费者自己的 dst_preg）⇒ 取 src_preg[2]（decode 打的第三源，
      // rename 已换成 rd 旧物理号）；src_preg[2]==0 时旁路恒不命中。
      .issue_c_preg_i(issue_uop[4].src_preg[2]),
      .issue_dst_i   (issue_uop[4].dst_preg[0]),
      .issue_rob_i   (issue_uop[4].rob_tag),
      .issue_ready_o (mdu_issue_ready),
      .div_busy_o    (mdu_div_busy),
      .wb_o          (mdu_wb)
  );

  // ---- LSU 写回（M1 末，2 lane）-----------------------------------------
  logic [1:0]                   lsu_issue_ready;
  logic [1:0]                   lsu_wb_valid;
  logic [1:0][ROB_W-1:0]        lsu_wb_tag;
  logic [1:0][63:0]             lsu_wb_data;
  logic [1:0]                   lsu_wb_is_fp;
  // LSU 完成项的目的 preg：由 LSU 随 op 携带（E1/E2/M1 + replay + nc 通路），
  // 不能用"当前发射中的 uop"推断——LSU 写回晚于发射，且 replay 会重发。
  logic [1:0][PREG_W-1:0]       lsu_wb_dst_preg;
  logic [1:0]                   lsu_wb_is_store;   // LSU 的纯 store 完成项（不进 PRF）

  logic                         lsu_wb_store;      // 当前 lsu_wb_pkt 是否为纯 store
  logic [63:0]                  lsu_fp_ld_data;
  logic                         lsu_fp_ld_valid;
  logic [ROB_W-1:0]             lsu_fp_ld_rob;
  logic [FP_PREG_W_-1:0]        lsu_fp_ld_preg;

  // ---- I-10b：FPU 的**整数目的**结果抢 LSU 的 int 写回 lane（w5）------------
  // feq/flt/fle、fclass、fmv.x、fcvt.f2i/f2u 的 rename 目的是整数 preg（见
  // `rename_pkg::dst_is_fp`），完成项必须走 int 写回：`fpu_top.int_wb_*` 优先级
  // 高于 LSU FIFO 头（FIFO 不弹出 ⇒ 无损，下一拍重放）。这样复用了 w5 已有的
  // int PRF 写口（含 exec 的同拍前递）、wb_arb 的 lane（ROB 完成/唤醒/flush_mask）、
  // rename 的就绪置位与 IQ 的 int 唤醒口，不需要新增任何 lane/端口/唤醒源。
  logic        lsu_take_fpu_int;      // 本拍 w5 由 FPU 整数结果占用
  wb_pkt_t     fpu_int_wb_pkt;        // wb_arb 用（含 fflags：feq/flt/fle 会置 NV）
  wb_pkt_t     fpu_int_wb_pkt_exec;   // exec_top 用（w4/w5 契约：无 fp/fflags/异常）

  // exec 的 bypass 观测口（core_top 内不消费，只做结构性留痕）

  // A3b：LSU 的 2 条写回 lane 合成 exec/wb_arb 的 w5 单口（见下面的 4 深 FIFO）
  wb_pkt_t [1:0]                lsu_wb_int_pkt;   // 两 lane 的 int 完成项（FP load 走 fw1）
  logic [1:0]                   lsu_issue_ready_g; // 信用门控后的 LSU 发射就绪
  logic                         lsu_wb_accept_ok;
  // I-74：同拍两条 mem 候选都是 nc 时压住更年轻的 lane1（判据见
  // `openpif_issue_nc_arb`；赋值在下面 sysmap 声明之后）
  logic                         lsu_issue_nc_lane1_ok;
  // LSU 的 M1 异常汇总（首次使用在下方 lsu_wb_int_pkt 合成；声明前移，行为不变）
  logic [1:0]                   lsu_exc_valid;
  logic [1:0][4:0]              lsu_exc_cause;
  logic [1:0][VA_W-1:0]         lsu_exc_tval;
  // I-206 数据侧（I-220）：tval 的高位（只有非 canonical VA 给精确值，其余按
  //   `exc_tval` 的符号扩展 —— 口径与 P3 的 `wb_pkt_t.exc_tval_hi` 约定一致）
  logic [1:0][63-VA_W:0]        lsu_exc_tval_hi;

  always_comb begin
    for (int k = 0; k < 2; k++) begin
      lsu_wb_int_pkt[k]             = '0;
      lsu_wb_int_pkt[k].valid       = lsu_wb_valid[k] && !lsu_wb_is_fp[k];
      lsu_wb_int_pkt[k].rob_tag     = lsu_wb_tag[k];
      lsu_wb_int_pkt[k].data        = lsu_wb_data[k];
      lsu_wb_int_pkt[k].dst_preg    = lsu_wb_dst_preg[k];
      // 异常的"无异常"哨兵是 EXC_NONE(=31)，不是 0（0 = 指令地址非对齐）。
      // LSU 在 M1 判定异常的拍同时给出完成项（tag 有效、无数据），必须原样带给
      // ROB，否则 load 异常永远提交不了。
      lsu_wb_int_pkt[k].exception   = lsu_exc_valid[k];
      lsu_wb_int_pkt[k].exc_cause   = lsu_exc_valid[k] ? exc_cause_e'(lsu_exc_cause[k])
                                                       : EXC_NONE;
      lsu_wb_int_pkt[k].exc_tval    = lsu_exc_tval[k];
      lsu_wb_int_pkt[k].exc_tval_hi = lsu_exc_tval_hi[k];
    end
  end

  // ---- LSU → int WB 序列化（LSU 每拍最多 2 条完成，int WB 只给 LSU 1 条 lane）--
  // 旧实现是"1 条保持寄存器"，两 lane 同拍完成时后一条被静默丢弃 → ROB 项永不
  // 完成（实测 store 成对完成时丢一半，永久 not-ready 死锁）。
  // 现实现：8 深 FIFO，头项每拍输出 1 条；当 FIFO 已积压 ≥2 条时暂停接收新的
  // LSU 发射。LSU 的完成项只可能来自 E1/E2/M1 三级流水（≤2 lane × 3 级 = 6 条
  // 在途，miss 走 LQ 重发后重新进入该流水），因此关闸后 3 拍内的突发 ≤ 6 条，
  // 加已有 2 条 ≤ 8 = FIFO 深度，完成项零丢失（SIM 断言兜底）。
  localparam int LSU_WB_D = 8;

  wb_pkt_t [LSU_WB_D-1:0] lsu_fifo_q;
  logic    [LSU_WB_D-1:0] lsu_fifo_st_q;
  // flush 广播（I-68）：FPU 也按 tag 杀严格年轻项；声明须早于 u_fpu_top 端口实参，
  // 也早于下面 I-98 的完成 FIFO 作废判据（`lsu_fifo_kill`）。VCS 要求声明先于使用。
  logic                         flush_valid;

  // ---- I-98：被 squash 的 ROB tag 位图 -----------------------------------
  //   LSU 的完成通路有**跨多拍**的缓冲（w5 的 8 深 FIFO、nc 写回保持寄存器
  //   `ncwb_*`），而 wb_arb/exec 的 flush 屏蔽只看**冲刷当拍**。于是被 squash 的
  //   nc load 的完成在十几拍后才播出，写进已被 rename 重新分配给别的 tag 的 preg
  //   （实测 I-beq-00：tag 125 的 nc load 在 c=4740 被 flush_tag=81 打消，其完成在
  //   c=4755 经 ncwb 写出 preg 272；而 preg 272 已在 c=4746 分配给了 tag 91）。
  //   这里按 ROB tag 记住"本代已作废"：flush 置位所有比冲刷点年轻的 tag，
  //   该 tag 被 rename 重新分配时清位。写回侧按它屏蔽迟到完成。
  //   正确性依据：ROB tag 只有在重新分配后才会再次出现，而重新分配必然先经
  //   `ren_valid/ren_ready`（清位）；被 squash 的 tag 距重新分配还有 ~256 次分配，
  //   远长于任何完成缓冲区（FIFO 深 8 / nc 保持 1 项）。残留窗口：若某笔完成
  //   在途超过 256 条分配，则会因清位而漏检（当前无此路径，见 I-98 报告）。

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      wb_dead_tag_q  <= '0;
      wb_tag_preg_q  <= '0;
    end else begin
      // I-110：成对 load 的 `rd1 == x0` 形态没有第一 preg，但第二目的照常存在
      // （影子也必须写，否则第二笔完成会被"迟到完成"判据误杀而永不完成）。
      for (int l = 0; l < CORE_WIDTH; l++)
        if (ren_valid[l] && ren_ready &&
            ((ren_uop[l].dst_preg[0] != '0) || (ren_uop[l].dst_preg[1] != '0)))
          wb_tag_preg_q[ren_uop[l].rob_tag] <= {ren_uop[l].dst_preg[1],
                                                ren_uop[l].dst_preg[0]};
      if (flush_valid) begin
        for (int t = 0; t < 256; t++)
          if (rob_younger(8'(t), flush_tag)) wb_dead_tag_q[t] <= 1'b1;
      end
      // 重新分配 = 该 tag 进入新的一代（同一拍以分配为准：rename 在冲刷拍不派发，
      // 且新分配项的完成至少晚 3 拍）。
      // **单源门控**：LSU 完成项的 PRF 写使能（exec_top 的 `lsu_wb_valid_i`）与
      // ROB 完成/唤醒（wb_arb 的 w5）都只认 `lsu_wb_head.valid` 这一位，见
      // `lsu_wb_head` 与 `wb8_flush_mask[5]`；任何新增消费者都必须同源，否则会再次
      // 出现"广播了 preg 却没人写 PRF"（core_top 的
      // `[wake/write] int PRF write w5 has no wake/ready update` 断言即反向保护）。
      for (int l = 0; l < CORE_WIDTH; l++)
        if (ren_valid[l] && ren_ready) wb_dead_tag_q[ren_uop[l].rob_tag] <= 1'b0;
    end
  end

  // I-98：逐槽有效。完成项从 M1 进 FIFO 到它被播到 w5 至少隔 1 拍，而
  // `wb8_flush_mask` 只在**冲刷当拍**有效 ⇒ 被 squash 的 uop 的完成会逃过屏蔽，
  // 写进已重新分配给别的 ROB tag 的 preg，并在同一根唤醒线上把消费者提前唤醒
  // （实测 I-beq-00：w5 播 tag=125/preg=272，而 preg 272 的属主已是 tag=91，
  // 值 0x143 来自被 squash 的 load）。故 FIFO 需按 tag 记住"本代已作废"。
  logic    [LSU_WB_D-1:0] lsu_fifo_v_q;
  logic    [LSU_WB_D-1:0] lsu_fifo_kill;
  logic    [3:0]          lsu_fifo_cnt_q;
  logic    [3:0]          fpld_fifo_cnt_q;   // FP-load 完成 FIFO 的余量（见下文 I-10f）
  logic    [1:0]          lsu_push_v;
  logic                   lsu_fifo_pop;
  logic    [2:0]          lsu_tail;
  logic    [2:0]          lsu_tail1;

  // 冲刷当拍就到 M1 的完成项同样不得入队（它的 tag 年轻于冲刷点 ⇒ 指令已死）
  assign lsu_push_v[0] = lsu_wb_valid[0] && !lsu_wb_is_fp[0] &&
                         !(flush_valid && rob_younger(lsu_wb_tag[0], flush_tag));
  assign lsu_push_v[1] = lsu_wb_valid[1] && !lsu_wb_is_fp[1] &&
                         !(flush_valid && rob_younger(lsu_wb_tag[1], flush_tag));
  // FPU 占用 lane5 的拍不弹出：完成项留在 FIFO 头，下一拍原样重放（无损）。
  assign lsu_fifo_pop  = (lsu_fifo_cnt_q != '0) && !lsu_take_fpu_int;
  assign lsu_tail      = lsu_fifo_cnt_q[2:0] - 3'(lsu_fifo_pop);
  // lane1 的落点必须"紧接已经压入的 lane"：只有 lane1 完成（lane0 空闲）时若仍写
  // `tail+1`，会留下一个空洞 —— cnt 仍 +1，而头部槽是空的；下一拍移位把该项移到
  // slot0 的同时又被 lane0 的新项覆盖 ⇒ 完成项丢失、ROB 项永不完成（I-30 的
  // CoreMark 0x80002e5c 死锁就是这样：lane1 的 tag=124 加载完成被吞）。
  assign lsu_tail1     = lsu_tail + 3'(lsu_push_v[0]);

  // 逐槽作废掩码：冲刷拍把 FIFO 里所有比冲刷点年轻的完成项作废（组合判定，
  // 由下面的移位逻辑折进次态，避免"先移后清"读旧值的竞争）
  always_comb begin
    for (int i = 0; i < LSU_WB_D; i++)
      lsu_fifo_kill[i] = flush_valid && lsu_fifo_v_q[i] &&
                         rob_younger(lsu_fifo_q[i].rob_tag, flush_tag);
  end

  // 头项按逐槽有效出队：被冲刷作废的槽（I-98）必须对**所有消费者**同时呈现为
  // 无效 —— wb_arb 的完成/唤醒与 exec_top 的 PRF 写使能是两个独立消费者，
  // 只在 wb_arb 侧门控会让 PRF 写入与唤醒不一致（实测 core_top 的
  // "[wake/write] int PRF write w5 ... has no wake" 断言）。故在源头门控一次。
  // 头项 (tag, preg) 是否与 rename 当前分配一致；`dst_preg==0`（store / 异常项，
  // 不写 PRF）不参与该判据。
  // I-110：双目的条的两笔完成分别写 preg1/preg2 ⇒ 两个都要放行。
  always_comb begin
    lsu_wb_head_preg_ok = (lsu_wb_pkt.dst_preg == '0) ||
                          (lsu_wb_pkt.dst_preg == wb_tag_preg_q[lsu_wb_pkt.rob_tag][8:0]) ||
                          (lsu_wb_pkt.dst_preg == wb_tag_preg_q[lsu_wb_pkt.rob_tag][17:9]);
  end

  // **单源门控**：wake/PRF 写只认这一个 `valid`（exec_top 的 `lsu_wb_valid_i` 与
  // wb_arb 的 w5 都取自它），因此"广播了 preg 却没人写 PRF"（反向断言
  // `[wake/write] int PRF write w5 has no wake/ready update`）不会发生。
  wb_pkt_t lsu_wb_head;
  always_comb begin
    lsu_wb_head       = lsu_fifo_q[0];
    lsu_wb_head.valid = lsu_fifo_q[0].valid & lsu_fifo_v_q[0] &
                        lsu_wb_head_preg_ok &
                        ~wb_dead_tag_q[lsu_fifo_q[0].rob_tag];
  end

  // 头项是否属于已被 squash 的一代（含 nc 写回保持寄存器路径：那里的 tag/preg
  // 从 LSU 的 `ncwb_*` 进 `lsu_wb_pkt`，同样受这一位门控）
  assign lsu_wb_head_dead = wb_dead_tag_q[lsu_wb_pkt.rob_tag] ||
                            !lsu_wb_head_preg_ok;

  assign lsu_wb_pkt   = lsu_wb_head;
  assign lsu_wb_store = lsu_fifo_st_q[0];

  // ---- E2 提前写回：属主（代）门控 ---------------------------------------
  //   LSU 侧已按 死槽 / 死代（`wb_dead_tag_q`）/ flush 当拍 / 数据形态 门控过
  //   （见 `e2wb_valid_o`）。这里只补一条与 `lsu_wb_head_preg_ok` 同源的判据：
  //   该 rob_tag **当前**的属主 preg 必须仍是这笔完成的目的 preg —— 若 tag 已被
  //   rename 重新分配（旧代完成在途），dst_preg 属主已换人，前递会把数据送给
  //   新指令的消费者。I-110：成对 load 的两笔完成分别写 preg1/preg2，两个都放行。
  always_comb begin
    for (int k = 0; k < 2; k++) begin
      lsu_e2_wb_valid[k] = lsu_e2_valid[k] && !wb_dead_tag_q[lsu_e2_tag[k]] &&
                           ((lsu_e2_dst_preg[k] == '0) ||
                            (lsu_e2_dst_preg[k] == wb_tag_preg_q[lsu_e2_tag[k]][8:0]) ||
                            (lsu_e2_dst_preg[k] == wb_tag_preg_q[lsu_e2_tag[k]][17:9]));
      lsu_e2_wb_data[k]  = lsu_e2_data[k];
      lsu_e2_wb_preg[k]  = lsu_e2_dst_preg[k];
    end
  end
  // 节流门槛 = 3（不是 1）。`<=1` 是 I-30 期的临时保险：LSU 每拍可完成 2 条、
  // 而 int WB 只给 1 条 lane（w5），于是"只允许 1 条在飞"。实测（CoreMark 小 ELF，
  // 全 ISS 对拍）`<=1` 会在 retired=356185 处停死（LSU 完成项反压住发射，
  // 20k 拍不涨）；放宽到 3 后整程序跑完：retired=359295 cycles=509143
  // tohost=2，退休 trace 与 ISS 逐条一致（TRACE MATCH 359294，extra_rtl=1）。
  // 安全性：FIFO 深 8，本拍最多压入 2 条 ⇒ 次态 cnt ≤ 5，且 SIM 侧有
  // "完成项零丢失/不溢出" 断言；真正的修法是第二条 int WB lane（I-46）。
  // 合并信用（int 完成 FIFO + FP-load 完成 FIFO 任一接近满就关闸）。两处余量
  // 的溢出证明分别见本段与 I-10f 的 FP-load FIFO 注释。
  assign lsu_wb_accept_ok = (lsu_fifo_cnt_q <= 4'd3) && (fpld_fifo_cnt_q <= 4'd3);

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      lsu_fifo_q     <= '0;
      lsu_fifo_st_q  <= '0;
      lsu_fifo_v_q   <= '0;
      lsu_fifo_cnt_q <= '0;
    end else begin
      lsu_fifo_cnt_q <= lsu_fifo_cnt_q + 4'(lsu_push_v[0]) + 4'(lsu_push_v[1])
                        - 4'(lsu_fifo_pop);
      if (lsu_fifo_pop) begin
        for (int i = 1; i < LSU_WB_D; i++) begin
          lsu_fifo_q[i-1]    <= lsu_fifo_q[i];
          lsu_fifo_st_q[i-1] <= lsu_fifo_st_q[i];
          // 作废位随项一起搬（`lsu_fifo_kill[i]` 用的是移位前的状态）
          lsu_fifo_v_q[i-1]  <= lsu_fifo_v_q[i] & ~lsu_fifo_kill[i];
        end
        lsu_fifo_q[LSU_WB_D-1]    <= '0;
        lsu_fifo_st_q[LSU_WB_D-1] <= 1'b0;
        lsu_fifo_v_q[LSU_WB_D-1]  <= 1'b0;
      end else begin
        // 不弹出（FPU 整数结果占用 w5 的拍）：头项原地保留，但仍可被本拍冲刷作废
        lsu_fifo_v_q[0] <= lsu_fifo_v_q[0] & ~lsu_fifo_kill[0];
      end
      // 压入排在移位之后（同槽位以新项为准；新项在压入前已按冲刷门控）
      if (lsu_push_v[0]) begin
        lsu_fifo_q[lsu_tail]    <= lsu_wb_int_pkt[0];
        lsu_fifo_st_q[lsu_tail] <= lsu_wb_is_store[0];
        lsu_fifo_v_q[lsu_tail]  <= 1'b1;
      end
      if (lsu_push_v[1]) begin
        lsu_fifo_q[lsu_tail1]    <= lsu_wb_int_pkt[1];
        lsu_fifo_st_q[lsu_tail1] <= lsu_wb_is_store[1];
        lsu_fifo_v_q[lsu_tail1]  <= 1'b1;
      end
    end
  end

`ifndef SYNTHESIS
  // 完成项永不丢失：FIFO 不允许溢出
  always_ff @(posedge clk_i) begin
    if (rst_n && ((lsu_fifo_cnt_q + 4'(lsu_push_v[0]) + 4'(lsu_push_v[1])
                   - 4'(lsu_fifo_pop)) > 4'(LSU_WB_D)))
      $error("core_top: LSU wb FIFO overflow cnt=%0d push=%b", lsu_fifo_cnt_q, lsu_push_v);
  end
`endif

  // ---- FP load 完成项序列化（I-10f）--------------------------------------
  // LSU 的两条 M1 lane 都可能给出 FP load（`wb_is_fp_o[1:0]`），而同拍还可能叠加
  // 一条 FPU 结果 ⇒ 最坏 3 条 fp 域完成项/拍。但 fp 域的落地资源只有 2 份：
  // fp PRF 2 个写口（`fw0`=P5、`fw1`=FP load）、ROB 8 条完成 lane（6 int + 2 fp）、
  // IQ 2 个 fp 唤醒口。旧实现直接取一条 lane（`lsu_wb_is_fp[0] ? lane0 : lane1`），
  // 同拍两条 fld 完成时另一条被**静默丢弃** → 该 ROB 项永不完成（I-10f 实测
  // retired=76 停死，probe 抓到 tag=75/76、78/79 两组同拍完成）。
  // 现实现与 int 侧同构（见上面 LSU→w5 的 8 深 FIFO）：两 lane 都可压入，
  // 每拍只弹出 1 条到 `fw1`；余量并入 `lsu_wb_accept_ok` 关闸。
  // 无溢出证明：FP load 的在途上限 = 2 lane × 3 级流水（E1/E2/M1）+ 1 个 nc 保持
  // 寄存器 = 7 条；关闸点在 `cnt <= 3`，最坏情形 cnt 从 4 起、后续 3 拍最多再压
  // 2×3 = 6 条、同期至少弹出 3 条 ⇒ 峰值 4+6−3 = 7 < 8 = 深度。
  localparam int FP_LD_D = 8;

  typedef struct packed {
    logic [ROB_W-1:0]      tag;
    logic [FP_PREG_W_-1:0] preg;
    logic [63:0]           data;
  } fpld_pkt_t;

  fpld_pkt_t [FP_LD_D-1:0] fpld_fifo_q;
  // I-98：与 int 侧同构，逐槽有效 + 冲刷作废（fp load 的完成项也在 FIFO 里跨拍）
  logic      [FP_LD_D-1:0] fpld_fifo_v_q;

  // I-643：单一代际（tag 复用）不得与在途完成共存。完成通路跨多拍；
  //   `wb_dead_tag_q` 在复用拍清位后，旧代完成与新代同 (tag,preg) 无法区分
  //   （core_top 的 `[I98 window]` 断言即该窗口，par-perf 74,944,953 实测）。
  //   这里把“仍有在途完成的 tag”送给 dispatch：该 tag 的旧代完成排空前不复用。
  //
  //   【完成源清单（必须与 `wb_tag_inflight` 的聚合逐项对应）】
  //     1) `lsu_fifo_v_q` 全槽（w5 的 8 深完成 FIFO；含被 squash 作废槽等待移位出队）
  //     2) `fpld_fifo_v_q` 全槽（FP-load 完成 FIFO）
  //     3) `u_lsu.ncwb_vld_q / ncwb_tag_q`（nc 写回保持寄存器）
  //     4) `u_lsu.ncld_pend_q / ncld_tag_q`（nc load 保持项）
  //     5) 本拍 M1 两条非 store lane（`lsu_wb_valid/tag/is_store`；store 不写 PRF，
  //        不参与 (tag,preg) 歧义）
  //
  //   **新增任何多拍完成源（新的写回 FIFO / 保持寄存器 / 迟发完成 lane）必须同步
  //   加入此汇总，否则会复现 I-643：tag 代数残留 ⇒ 旧代完成误写新代 preg。**
  //   禁退行登记：plan/ongoing/no_revert.tsv（I643-tag-inflight-drain）。
  always_comb begin
    wb_tag_inflight = '0;
    for (int i = 0; i < LSU_WB_D; i++)
      if (lsu_fifo_v_q[i]) wb_tag_inflight[lsu_fifo_q[i].rob_tag] = 1'b1;
    for (int i = 0; i < FP_LD_D; i++)
      if (fpld_fifo_v_q[i]) wb_tag_inflight[fpld_fifo_q[i].tag] = 1'b1;
    if (u_lsu.ncwb_vld_q) wb_tag_inflight[u_lsu.ncwb_tag_q] = 1'b1;
    if (u_lsu.ncld_pend_q) wb_tag_inflight[u_lsu.ncld_tag_q] = 1'b1;
    for (int k = 0; k < 2; k++)
      if (lsu_wb_valid[k] && !lsu_wb_is_store[k])
        wb_tag_inflight[lsu_wb_tag[k]] = 1'b1;
  end
  logic      [FP_LD_D-1:0] fpld_fifo_kill;
  logic      [1:0]         fpld_push_v;
  logic                    fpld_pop;
  logic      [2:0]         fpld_tail;
  logic      [2:0]         fpld_tail1;

  assign fpld_push_v[0] = lsu_wb_valid[0] && lsu_wb_is_fp[0] &&
                          !(flush_valid && rob_younger(lsu_wb_tag[0], flush_tag));
  assign fpld_push_v[1] = lsu_wb_valid[1] && lsu_wb_is_fp[1] &&
                          !(flush_valid && rob_younger(lsu_wb_tag[1], flush_tag));
  always_comb begin
    for (int i = 0; i < FP_LD_D; i++)
      fpld_fifo_kill[i] = flush_valid && fpld_fifo_v_q[i] &&
                          rob_younger(fpld_fifo_q[i].tag, flush_tag);
  end
  assign fpld_pop       = (fpld_fifo_cnt_q != '0);
  assign fpld_tail      = fpld_fifo_cnt_q[2:0] - 3'(fpld_pop);
  assign fpld_tail1     = fpld_tail + 3'(fpld_push_v[0]);

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      fpld_fifo_q     <= '0;
      fpld_fifo_v_q   <= '0;
      fpld_fifo_cnt_q <= '0;
    end else begin
      fpld_fifo_cnt_q <= fpld_fifo_cnt_q + 4'(fpld_push_v[0]) + 4'(fpld_push_v[1])
                         - 4'(fpld_pop);
      if (fpld_pop) begin
        for (int i = 1; i < FP_LD_D; i++) begin
          fpld_fifo_q[i-1]   <= fpld_fifo_q[i];
          fpld_fifo_v_q[i-1] <= fpld_fifo_v_q[i] & ~fpld_fifo_kill[i];
        end
        fpld_fifo_q[FP_LD_D-1]   <= '0;
        fpld_fifo_v_q[FP_LD_D-1] <= 1'b0;
      end else begin
        fpld_fifo_v_q[0] <= fpld_fifo_v_q[0] & ~fpld_fifo_kill[0];
      end
      if (fpld_push_v[0]) begin
        fpld_fifo_q[fpld_tail]   <= '{tag: lsu_wb_tag[0],
                                      preg: lsu_wb_dst_preg[0][FP_PREG_W_-1:0],
                                      data: lsu_wb_data[0]};
        fpld_fifo_v_q[fpld_tail] <= 1'b1;
      end
      if (fpld_push_v[1]) begin
        fpld_fifo_q[fpld_tail1]   <= '{tag: lsu_wb_tag[1],
                                       preg: lsu_wb_dst_preg[1][FP_PREG_W_-1:0],
                                       data: lsu_wb_data[1]};
        fpld_fifo_v_q[fpld_tail1] <= 1'b1;
      end
    end
  end

`ifndef SYNTHESIS
  // 完成项永不丢失：FP-load 完成 FIFO 不允许溢出
  always_ff @(posedge clk_i) begin
    if (rst_n && ((fpld_fifo_cnt_q + 4'(fpld_push_v[0]) + 4'(fpld_push_v[1])
                   - 4'(fpld_pop)) > 4'(FP_LD_D)))
      $error("core_top: FP-load wb FIFO overflow cnt=%0d push=%b", fpld_fifo_cnt_q, fpld_push_v);
  end
`endif

  // FIFO 头 → fpu_top 的 fp_ld_* → 写回 lane 7（`fw1`）
  // `lsu_fp_ld_data` 是 LSU 的单总线输出（两 lane 合成一条，`wb_is_fp_o` 至多一位），
  // 这里**不能**再驱动它（会与 LSU 的 `fp_ld_data_o` 抢同一根线）；FIFO 头的数据
  // 走独立的 `fpld_head_data` 进 `fpu_top.fp_ld_data_i`。
  logic [63:0] fpld_head_data;
  assign fpld_head_data  = fpld_fifo_q[0].data;
  assign lsu_fp_ld_valid = fpld_pop && fpld_fifo_v_q[0];   // I-98：死项不播
  assign lsu_fp_ld_rob   = fpld_fifo_q[0].tag;
  assign lsu_fp_ld_preg  = fpld_fifo_q[0].preg;

  logic                         fpu_req_ready;
  logic                         fpu_fp_wb_valid;
  logic [FP_PREG_W_-1:0]        fpu_fp_wb_preg;
  logic [63:0]                  fpu_fp_wb_data;
  logic [4:0]                   fpu_fp_wb_fflags;
  logic                         fpu_int_wb_valid;
  logic [63:0]                  fpu_int_wb_data;
  logic [ROB_W-1:0]             fpu_int_wb_rob;
  logic [4:0]                   fpu_int_wb_fflags;
  logic [PREG_W-1:0]            fpu_int_wb_preg;   // I-10b：整数目的的 9 b 物理号
  logic                         fpu_illegal;
  logic [ROB_W-1:0]             fpu_illegal_rob;
  logic                         fpu_fs_dirty;   // FPU 的 dispatch 级电平：仅观测（见 fp_wb_dirty）
  logic                         fp_wb_dirty;    // FPU 真实写回 → mstatus.FS=Dirty
  logic                         fpu_fdsu_busy;
  logic                         fpu_fp_wb1_valid;
  logic [FP_PREG_W_-1:0]        fpu_fp_wb1_preg;
  logic [63:0]                  fpu_fp_wb1_data;
  logic [63:0]                  fpu_fp_st_data;
  fp_req_t                      fpu_req;
  logic [63:0]                  fpu_st_src;
  // FP store（FSH/FSW/FSD）：判型用 `uop.is_fp`（I-10c），宽度/格式用 `fp_fmt`。
  // fpu_top 只有一个 fp_st_fmt_i/fp_st_data_o，故契约是「同拍至多一条 FP store」。
  fp_fmt_e                      fp_st_fmt;

  always_comb begin
    // FP store 判型用 `is_fp`（I-10c）：MEM 分区的发射口 `inst` 恒 0（`inst` 只在
    // BR/FP 分区的 side-band 里），按 opcode 判会永远认不出 FSW/FSD。
    fp_st_req0 = issue_valid[6] && issue_uop[6].is_store && issue_uop[6].is_fp;
    fp_st_req1 = issue_valid[7] && issue_uop[7].is_store && issue_uop[7].is_fp;
  end
  // 只有**真正被确认送进 LSU** 的 lane 才算 FP store（I-10f：同拍两条时 lane1 被
  // `lsu_issue_mask[1]` 压回 IQ）。若这里用未确认的判定，`fp_st_fmt` 与
  // `fp_rd_data[3]` 会取到被压住的 lane1 ⇒ lane0 的 store 用错格式/数据（串台）。
  assign fp_st_lane0 = fp_st_req0 && lsu_issue_mask[0];
  assign fp_st_lane1 = fp_st_req1 && lsu_issue_mask[1];
  assign fp_st_fmt = fp_st_lane1 ? fp_fmt_e'(issue_uop[7].fp_fmt)
                                 : fp_fmt_e'(issue_uop[6].fp_fmt);

`ifndef SYNTHESIS
  // 契约按**时钟沿**采样：`fp_st_lane0/1` 由 issue_valid/issue_uop 的组合译码得到，
  // 而 `always_comb` 在同一个沿上被多个进程按任意顺序刷新，仿真器可能看到"只有
  // 一部分 flop 已更新"的中间态（Verilator 实测会误报，见 wake/PRF 契约）。逐拍
  // 不变量只在沿上取样才有意义。
  always_ff @(posedge clk_i) begin
    if (rst_n && fp_st_lane0 && fp_st_lane1)
      $error("core_top: two FP stores in one cycle (LSU/fpu_top expose a single fp_st port)");
  end
`endif

  always_comb begin
    fpu_req          = '0;
    fpu_req.op       = fp_op_e'(issue_uop[5].fp_op);
    fpu_req.fmt      = fp_fmt_e'(issue_uop[5].fp_fmt);
    fpu_req.dst_fmt  = fp_fmt_e'(issue_uop[5].dst_fmt);
    fpu_req.rm       = issue_uop[5].fp_rm;
    // I-10：执行期选择子逐位取自已发射 uop（decode 产出、IQ FP side-band 透传），
    // 不得在 core_top 按 inst 反推 —— 漏接任一行会让所有谓词/变体同结果。
    fpu_req.cmp_sel    = issue_uop[5].fp_cmp_sel;
    fpu_req.int_signed = issue_uop[5].fp_int_signed;
    fpu_req.int_w      = issue_uop[5].fp_int_w;
    fpu_req.neg_prod   = issue_uop[5].fp_neg_prod;
    fpu_req.neg_add    = issue_uop[5].fp_neg_add;
    // I-10d：整数源（fcvt.*.{w,wu,l,lu}/fmv.*.x）从 rp7.s0 取，不用 fp 读口。
    fpu_req.src1     = p5_int_src ? rd_data[7][0] : fp_rd_data[0];
    fpu_req.src2     = p5_int_src ? 64'd0       : fp_rd_data[1];
    fpu_req.src3     = fp_rd_data[2];
    // A-232：th.fma.acc 的晚到加数旁路需要第三源的物理号（FPU 只在 FMA 通路用）。
    fpu_req.src3_preg = issue_uop[5].src_preg[2];
    // 9 b：fp 目的用低 8 位，整数目的（I-10b）要完整 9 位才能写 int PRF。
    fpu_req.dst_preg = issue_uop[5].dst_preg[0];
    fpu_req.rob_tag  = issue_uop[5].rob_tag;
    fpu_st_src       = fp_rd_data[3];
  end

  openpif_fpu_top u_fpu_top (
      .clk_i           (clk_i),
      .rst_n_i         (rst_n),
      .req_valid_i     (issue_valid[5] && !fp_dis_hold),
      .req_ready_o     (fpu_req_ready),
      .req_i           (fpu_req),
      .frm_i           (csr_frm),            // I-143：DYN 舍入取 fcsr.frm
      .fmt_bf16_i      (csr_fxcr_bp16),      // fxcr.BP16：16 bit 按 bfloat16 解释
      // I-68：redirect 取消在飞 FP 项。广播的 flush_tag 对 mispredict 是分支自身
      // 的 rob_tag、对 trap/csr/sfence 是"最后一条已提交项"的 tag；FPU 只杀严格
      // 年轻于它的项（与 wb_arb 的 wb8_flush_mask 同口径），flush 点自身必须完成。
      .flush_i         (flush_valid),
      .flush_tag_i     (flush_tag),
      .fp_wb_valid_o   (fpu_fp_wb_valid),
      .fp_wb_preg_o    (fpu_fp_wb_preg),
      .fp_wb_rob_o     (fpu_fp_wb_rob),
      .fp_wb_data_o    (fpu_fp_wb_data),
      .fp_wb_fflags_o  (fpu_fp_wb_fflags),
      .int_wb_valid_o  (fpu_int_wb_valid),
      .int_wb_data_o   (fpu_int_wb_data),
      .int_wb_rob_o    (fpu_int_wb_rob),
      .int_wb_fflags_o (fpu_int_wb_fflags),
      .int_wb_preg_o   (fpu_int_wb_preg),
      .illegal_o       (fpu_illegal),
      .illegal_rob_o   (fpu_illegal_rob),
      .fs_dirty_o      (fpu_fs_dirty),
      .fdsu_busy_o     (fpu_fdsu_busy),
      .fp_ld_valid_i   (lsu_fp_ld_valid),
      .fp_ld_preg_i    (lsu_fp_ld_preg),
      .fp_ld_rob_i     (lsu_fp_ld_rob),
      .fp_ld_data_i    (fpld_head_data),
      .fp_wb1_valid_o  (fpu_fp_wb1_valid),
      .fp_wb1_preg_o   (fpu_fp_wb1_preg),
      .fp_wb1_rob_o    (fpu_fp_wb1_rob),
      .fp_wb1_data_o   (fpu_fp_wb1_data),
      .fp_st_data_i    (fpu_st_src),
      .fp_st_fmt_i     (fp_st_fmt),
      .fp_st_data_o    (fpu_fp_st_data)
  );

`ifndef SYNTHESIS
  // ---- I-150：FPU 的 `illegal_o` 已被译码期判定"接管"------------------------
  // `rm` 保留（含 `rm=DYN` 且 `frm` 保留）现在由 `openpif_decode_pkg` 按
  // `openpif_types_pkg::fp_insn_rm_legal()` 在**译码期**判非法（uop 变 FU_NOP，
  // ROB 派发即置完成+异常），所以 FPU 根本收不到这类 uop，`illegal_o` 不应再拉高。
  // 它一旦拉高，就意味着「decode 看到的 frm」与「FPU 接收时的 frm」不一致 ——
  // 那会退化成 ROB 项永不完成的挂死（ISA_FP 曾经 51107 拍 idle 的形态），
  // 必须显式报错而不是静默卡住。
  always_ff @(posedge clk_i) begin
    if (rst_n && fpu_illegal)
      $error("core_top: FPU reports illegal rounding (rob_tag=%0h) - decode/frm mismatch?",
             fpu_illegal_rob);
  end
`endif

  // ---- I-10b：FPU 整数目的完成项 → lane5（w5）------------------------------
  // 两个视图：`fpu_int_wb_pkt` 带 fflags 给 wb_arb（ROB 合并 NV），
  // `fpu_int_wb_pkt_exec` 去掉 fp/fflags/异常 side-band 给 exec_top（w4/w5 契约
  // 只允许干净 int 写回，见 exec_top 的 SIM 契约检查）。
  always_comb begin
    fpu_int_wb_pkt             = '0;
    fpu_int_wb_pkt.valid       = fpu_int_wb_valid;
    fpu_int_wb_pkt.rob_tag     = fpu_int_wb_rob;
    fpu_int_wb_pkt.dst_preg    = fpu_int_wb_preg;
    fpu_int_wb_pkt.data        = fpu_int_wb_data;
    fpu_int_wb_pkt.fflags      = fpu_int_wb_fflags;
    fpu_int_wb_pkt.is_fp       = 1'b0;
    fpu_int_wb_pkt.exception   = 1'b0;
    fpu_int_wb_pkt.exc_cause   = EXC_NONE;
    fpu_int_wb_pkt.exc_tval    = '0;

    fpu_int_wb_pkt_exec           = fpu_int_wb_pkt;
    fpu_int_wb_pkt_exec.fflags    = '0;
  end

  // FPU 的整数结果**永远**优先占 w5：FPU 只可能每拍给 1 条（`int_occ` 预约），
  // 而 LSU 的完成项有 FIFO 兜底（不弹出即不丢），所以这条路径没有反压需求。
  assign lsu_take_fpu_int = fpu_int_wb_valid;
  assign lsu_wb_sel_pkt   = lsu_take_fpu_int ? fpu_int_wb_pkt_exec : lsu_wb_pkt;

  assign issue_ready[4] = mdu_issue_ready;
  // FP 口：CSR/SYS 在飞（含当拍被 SYS 口选中）时压住（见 `fp_dis_hold` 的注释）
  assign issue_ready[5] = fpu_req_ready && !fp_dis_hold;
  assign issue_ready[2:0] = 3'h7;
  // P3 承载 ALU/BR/CSR/SYS 三类。CSR/SYS 由 ex_sys 单拍完成，且只有
  // **它是 ROB head 且排空条件满足**那一拍才 fire；ex_sys 没有 ready 反压口
  // （`wb_valid_o = fire_c`）。原来 P3 恒 ready 会让 IQ 在 CSR/SYS 还没轮到
  // ROB head 时就把它 pop 掉，ex_sys 不 fire、IQ 里也没有了 → 该项永不完成
  // （I-26c：CoreMark 的 rdcycle @0x80002950, tag 86 提前发射后 ROB head 悬挂）。
  // 因此 CSR/SYS 只在真正 fire 的那拍才确认离队；分支仍单拍完成。
  // S1（2026-12-02）：`FU_VEC`（vset 族）同边界——serializing + 只有 ROB head 拍
  //   才 fire（ex_sys vecop 路径）。不并入此门时 vset 在 grant 拍即被 IQ pop、
  //   ex_sys 再也看不到它，ROB head 永久悬挂（m4_vset 首跑实测死锁同型 I-26c）。
  assign issue_ready[3] = ((issue_uop[3].fu == FU_CSR) || (issue_uop[3].fu == FU_SYS) ||
                           (issue_uop[3].fu == FU_VEC))
                          ? exec_sys_wb_valid : 1'b1;
  // MEM 两条 lane 的**发射确认掩码**：IQ 的 pop（`issue_ready`）与 LSU 的收 op
  // （`issue_valid_i`）必须同源，否则一条 uop 会被 LSU 执行两次而 IQ 里还留着。
  //   [0] int 完成 FIFO / FP-load 完成 FIFO 的信用（`lsu_wb_accept_ok`）
  //   [1] 再加 I-10f 的 FP store 单口约束：`fpu_top` 只有一个 `fp_st_*`（数据来自
  //       fp PRF 第 4 读口），同拍两条 FP store 的数据/格式会串台。做法是**反压**
  //       lane1（留在 IQ 下一拍再发），不是执行期丢弃。
  //   [1] 再加 I-74 的 nc 单笔在途约束：同拍两条候选都落 nc 时 LSU 只能受理一条
  //       （`nc_req_v`/`ncld_pend_q` 单口），lane1 会被静默丢弃 ⇒ 它的 ROB 项永不
  //       完成。判据与 LSU 的 `cand.nc` 同源（见 `openpif_issue_nc_arb`）。
  always_comb begin
    lsu_issue_mask[0] = lsu_wb_accept_ok;
    lsu_issue_mask[1] = lsu_wb_accept_ok && !(fp_st_req0 && fp_st_req1) &&
                        lsu_issue_nc_lane1_ok;
    // I-129/I-132/I-135：第三读口（rp7.s1）同拍只能服务一个需求方。
    //   优先级 P4（MAC/CMOV）> lane0 索引 store > lane1 索引 store。
    //   被挡的项 `issue_ready=0` ⇒ 留在 IQ 下拍重试（不计 replay、不丢项）；
    //   只挡「真要这个口」的 lane，普通 load/store 不受影响。
    if (p4_src3_en) begin
      if (p67_src3_en[0]) lsu_issue_mask[0] = 1'b0;
      if (p67_src3_en[1]) lsu_issue_mask[1] = 1'b0;
    end else if (p67_src3_en[0] && p67_src3_en[1]) begin
      lsu_issue_mask[1] = 1'b0;
    end
  end
  assign lsu_issue_ready_g = lsu_issue_ready & lsu_issue_mask;
  assign issue_ready[7:6] = lsu_issue_ready_g;

  // =========================================================================
  // 10. LSU
  // =========================================================================
  logic                         lsu_l2_req_valid;
  logic                         lsu_l2_req_ready;
  logic [2:0]                   lsu_l2_req_type;
  logic [PA_W-1:0]              lsu_l2_req_pa;
  logic [3:0]                   lsu_l2_req_id;
  // I-170/I-171：非缓存原子/独占访问的 ARLOCK/AWLOCK 与 EXOKAY 回传
  logic                         lsu_l2_req_lock;
  logic                         lsu_l2_rsp_excl;
  logic [63:0]                  lsu_l2_nc_wdata;
  logic [7:0]                   lsu_l2_nc_wstrb;
  logic                         lsu_l2_rsp_valid;
  logic [3:0]                   lsu_l2_rsp_id;
  logic [511:0]                 lsu_l2_rsp_data;
  logic [1:0]                   lsu_l2_rsp_err;
  logic                         lsu_l2_wr_valid;
  logic                         lsu_l2_wr_ready;
  logic [PA_W-1:0]              lsu_l2_wr_pa;
  logic [127:0]                 lsu_l2_wr_data;
  logic                         lsu_port_free;
  logic                         lsu_replay_valid;
  logic [ROB_W-1:0]             lsu_replay_tag;
  // BE-01/BE-03：三级 replay 的 IQ 侧广播（backend.md §6.3）。真源在 issue_top
  //   内部（`openpif_replay_ctl`：VAR-LD/VAR-DIV deadline 超期 → cancel，超期项
  //   写 PRF 拍 → pulse）。本层这四个 assign = **外部（exec 侧）源**口子，恒 0 是预期。
  //   第 3 级（LSU refill 重醒）由 `wb_valid[5]`（LSU 写 PRF 那拍）承载，不是 `[4]`。
  //   （`replay_*` 声明已前置到 u_issue_top 之前，满足 DC 先声明后使用。）
  logic                         lsu_blk;
  logic                         lsu_evt_miss;
  logic                         lsu_evt_ld_miss;
  logic                         lsu_evt_st_miss;
  logic                         lsu_evt_replay;
  logic                         lsu_evt_mshr_full;
  logic                         lsu_parity_err;
  logic                         lsu_ecc_fatal;     // I-582（B4'）：L1D 不可纠正（2 bit）
  logic [2:0]                   lsu_ecc_ramid;     // I-582（B4'）：2=TAG / 3=DATA
  logic                         lsu_flush_valid;
  logic [7:0]                   lsu_flush_tag;
  logic [1:0]                   lsu_flush_kind;   // I-171：01=mispredict / 10=架构事件
  logic [3:0]                   retire_sq_cmt_valid;
  logic [3:0][SQ_W-1:0]         retire_sq_cmt_idx;
  logic                         lsu_fence_req;
  logic                         lsu_sync_req;
  logic                         lsu_cmo_req;
  logic [1:0]                   lsu_cmo_kind;
  // `csr_mxstatus` 的声明已前移到 A1 decode 段之前（见 §5 开头，I-130）：
  // decode 的门控位与 LSU 的 `.mm_i` 共用同一根 64 bit 线，只允许一处声明。

  // ---- sysmap / PMA（8 段，唯一一份；LSU 与 MMU/DTLB 共用）---------------
  // `openpif_sysmap` 是 CSR 存储（0x7C8..0x7CF），复位即给出可启动地图；
  // LSU 用它在 AGU 输出拍判 nc/mmio（bare 模式 PA=VA），MMU 用它做 uTLB 属性合成。
  logic [7:0][PA_W-13:0]        sysmap_base;
  logic [7:0][PA_W-13:0]        sysmap_mask;
  pma_attr_t [7:0]              sysmap_attr;
  logic [63:0]                  sysmap_csr_rdata;
  logic                         sysmap_csr_hit;
  logic                         sysmap_csr_illegal;
  logic                         sysmap_wr;      // I-330：段 CSR 重写脉冲 → 全 TLB flush
  logic                         csr_ext_hit;
  logic [63:0]                  csr_ext_rdata;
  logic                         csr_ext_illegal;

  // ---- I-74：MEM 双 lane 的 nc 同拍仲裁（接上面的 `lsu_issue_mask[1]`）----
  // 判据：同拍两条候选都是 nc ⇒ 只放行更老的 lane0，更年轻的 lane1 留在 IQ。
  // 地址/属性口径与 LSU 完全同源（base+imm 截 VA_W、PMA 同一张 sysmap 表）。
  openpif_issue_nc_arb u_issue_nc_arb (
      .issue_valid_i  (issue_valid[7:6]),
      .issue_uop_i    (issue_uop[7:6]),
      .base_i         ({rd_data[6][0][VA_W-1:0], rd_data[5][0][VA_W-1:0]}),
      .sysmap_base_i  (sysmap_base),
      .sysmap_mask_i  (sysmap_mask),
      .sysmap_attr_i  (sysmap_attr),
      .issue_unc_i    (2'b00),
      .lane1_ok_o     (lsu_issue_nc_lane1_ok)
  );

  // 索引 store 的被存值（第三读口）。同拍只有一条 lane 持有该口（见仲裁）。
  logic [1:0][63:0] lsu_sidx;
  assign lsu_sidx[0] = rd_data[7][1];
  assign lsu_sidx[1] = rd_data[7][1];

  // ---- MMU ---------------------------------------------------------------
  // 声明必须早于首次使用（LSU 的 DTLB 端口与 `u_sfence` 的 `i_flush_ack` 都在
  // 本例化点之前用它）：否则 VCS 在首次使用处造隐式 wire，后面再声明就成了
  // IPDW「Identifier previously declared」= warncheck 的 FATAL（I-110 前就存在，
  // 本单顺手把声明块前移到 `u_lsu` 之前，语义不变）。
  logic [2:0]                   mmu_dtlb_req_valid;
  logic [2:0]                   mmu_dtlb_req_ready;
  logic [2:0][VA_W-1:0]         mmu_dtlb_req_va;
  logic [2:0][1:0]              mmu_dtlb_req_acc;
  logic [2:0]                   mmu_dtlb_resp_valid;
  logic [2:0][PA_W-1:0]         mmu_dtlb_resp_pa;
  logic [2:0][2:0]              mmu_dtlb_resp_perm;
  logic [2:0][1:0]              mmu_dtlb_resp_fault;
  logic [2:0][4:0]              mmu_dtlb_resp_cause;
  logic [2:0][VA_W-1:0]         mmu_dtlb_resp_tval;
  logic [2:0][5:0]              mmu_dtlb_resp_attr;
  logic                         mmu_sfence_busy;
  logic                         mmu_ptw_req_valid;
  logic                         mmu_ptw_req_ready;
  logic [PA_W-1:0]              mmu_ptw_req_pa;
  logic                         mmu_ptw_req_amo;
  logic [63:0]                  mmu_ptw_req_wdata;
  logic                         mmu_ptw_rsp_valid;
  logic [63:0]                  mmu_ptw_rsp_data;
  logic                         mmu_ptw_rsp_err;
  logic                         mmu_evt_itlb_miss;
  logic                         mmu_evt_dtlb_miss;
  logic                         mmu_evt_l2tlb_miss;
  logic                         mmu_evt_ptw_busy;
  logic                         mmu_tlb_busy;
  logic                         mmu_parity_err;

  // PMP / LSU 侧 deny 与检查请求（VCS 要求先声明后使用：这些在 u_lsu 端口上就被引用）

  // ---- RVV S3：向量访存（元素定序器 → 适配层 → LSU 组口）-------------------
  //   `openpif_vec_mem`（rtl/vector/，RvvM4Impl 交付）按元素发请求；适配层
  //   `u_lsu_vec_intf` 直通到 LSU 的组口（≤16 B + be），响应恰好一次。
  //   未接定序器时（默认 `ENABLE_RVV=0`）元素侧恒 0 ⇒ LSU 组口无请求。
  /* verilator lint_off UNUSEDSIGNAL */
  logic                     vec_elem_req_valid;
  logic                     vec_elem_req_ready;
  logic                     vec_elem_we;
  logic [63:0]              vec_elem_va;
  logic [3:0]               vec_elem_nbytes;
  logic [63:0]              vec_elem_wdata;
  logic [7:0]               vec_elem_idx;
  logic                     vec_elem_rsp_valid;
  logic [63:0]              vec_elem_rsp_data;
  logic                     vec_elem_rsp_fault;
  logic [4:0]               vec_elem_rsp_cause;
  logic [VA_W-1:0]          vec_elem_rsp_tval;
  /* verilator lint_on UNUSEDSIGNAL */
  // 适配层 → LSU 组口（组宽 ≤16 B + be）
  logic                     vec_grp_req_valid, vec_grp_req_ready, vec_grp_we;
  logic [VA_W-1:0]          vec_grp_va;
  logic [4:0]               vec_grp_nbytes;
  logic [127:0]             vec_grp_wdata;
  logic [15:0]              vec_grp_be;
  logic [7:0]               vec_grp_elem_idx;
  logic                     vec_grp_rsp_valid, vec_grp_rsp_ready;
  logic [127:0]             vec_grp_rsp_rdata;
  logic [15:0]              vec_grp_rsp_be;
  logic [7:0]               vec_grp_rsp_elem_idx;
  logic                     vec_grp_rsp_fault;
  logic [4:0]               vec_grp_rsp_cause;
  logic [VA_W-1:0]          vec_grp_rsp_tval;
  logic [3:0]               vec_grp_rsp_fault_boff;

  openpif_lsu u_lsu (
      .clk_i           (clk_i),
      .rst_n_i         (rst_n),
      // 必须与 IQ 的 pop 条件一致：LSU 收到 valid 就会被压进自己的队列，
      // 若这里用未门控的 valid 而 IQ 因信用不足不 pop，同一条会被执行两次且
      // IQ 里留下永不消亡的陈旧条目（实测死锁）。
      .issue_valid_i   (issue_valid[7:6] & lsu_issue_mask),
      .issue_ready_o   (lsu_issue_ready),
      .issue_uop_i     (issue_uop[7:6]),
      .issue_base_i    ({rd_data[6][0][VA_W-1:0], rd_data[5][0][VA_W-1:0]}),
      // I-206 数据侧（I-220）：非 canonical VA 判定来自 exec 的 AGU（那里才保有
      //   64 位 base+offset），LSU 只在 `cand[].fault` 汇聚点注入 13/15 与 64 位 mtval
      .agu_canon_fault_i (exec_agu_canon_fault),
      .agu_vaddr_hi_i  (exec_agu_vaddr_hi),
      .issue_sdata_i   ({rd_data[6][1], rd_data[5][1]}),
      // I-135 索引 store 数据（= rd 槽位 = 第三读口 rp7.s1）：与 AGU 的索引
      // （`issue_sdata_i`）**同拍不同源**。两条 lane 复用同一个口：上面的
      // `lsu_issue_mask` 仲裁保证同拍至多一条索引 store 在发，另一条被反压，
      // 因此 lane1 直接取同一值即可（它被发放时 lane0 不可能是索引 store）。
      .issue_sidx_i    (lsu_sidx),
      .fp_st_data_i    (fpu_fp_st_data),
      .issue_unc_i     (2'b00),                 // PBMT 覆盖：未接（见 LSU 端口注释）
      .issue_mmio_i    (2'b00),
      // 数据翻译是否生效（satp.MODE=Sv && 有效特权 != M，含 MPRV/MPP）：跨 4 KiB
      // 拆分的「VA 侧 PMA 资格」只在 **bare** 下有意义；分页时 VA 不落 sysmap，
      // 用 VA 判 nc 会把所有跨页访问误判成不可拆（MPRV 下实测：S 态 VA 的跨页
      // 8 B load 报 cause 4）。判据与 `canon_en_mem` 同源。
      .translate_en_i  (canon_en_mem),
      // I-100b：mxstatus.MM（bit15，复位 1）；不接则跨 4 KiB 整数访存恒 trap。
      .mm_i            (csr_mxstatus[15]),
      .sysmap_base_i   (sysmap_base),
      .sysmap_mask_i   (sysmap_mask),
      .sysmap_attr_i   (sysmap_attr),
      .issue_lq_idx_i  ({issue_uop[7].lq_idx, issue_uop[6].lq_idx}),
      .issue_sq_idx_i  ({issue_uop[7].sq_idx, issue_uop[6].sq_idx}),
      .rob_head_ext_i  (rob_head_ext),
      // D-1 观测/确认口（见 `g_so_ead` 与同源断言）
      .po_base_o       (po_base_obs),
      .ead_seq_o       (ead_seq_obs),
      .so_ead_ack_valid_o (ead_ack_v),
      .so_ead_ack_idx_o   (ead_ack_idx_w),
      .so_ead_ack_view_o  (ead_ack_view_w),
      .ead_wr_valid_i  (so_wr_v),
      .ead_wr_idx_i    (so_wr_idx),
      .ead_wr_off_i    (so_wr_off),
      .ead_wr_nbytes_i (so_wr_nb),
      .ead_wr_rt_i     (so_wr_rt),
      // I-98：死代完成不得写 PRF/唤醒/完成 ROB（ncwb 保持寄存器路径也吃这一位）
      .wb_dead_tag_i   (wb_dead_tag_q),
      .wb_valid_o      (lsu_wb_valid),
      .wb_tag_o        (lsu_wb_tag),
      .wb_data_o       (lsu_wb_data),
      .wb_is_fp_o      (lsu_wb_is_fp),
      .wb_dst_preg_o   (lsu_wb_dst_preg),
      .wb_is_store_o   (lsu_wb_is_store),
      .fp_ld_data_o    (lsu_fp_ld_data),
      .e2wb_valid_o    (lsu_e2_valid),
      .e2wb_tag_o      (lsu_e2_tag),
      .e2wb_data_o     (lsu_e2_data),
      .e2wb_dst_preg_o (lsu_e2_dst_preg),
      .exc_valid_o     (lsu_exc_valid),
      .exc_cause_o     (lsu_exc_cause),
      .exc_tval_o      (lsu_exc_tval),
      .exc_tval_hi_o   (lsu_exc_tval_hi),
      .cmt_valid_i     (retire_sq_cmt_valid),
      .cmt_sq_idx_i    (retire_sq_cmt_idx),
      .ld_cmt_valid_i  (retire_ld_cmt_valid),
      .ld_cmt_tag_i    (retire_ld_cmt_tag),
      .flush_valid_i   (lsu_flush_valid),
      .flush_tag_i     (lsu_flush_tag),
      .flush_kind_i    (lsu_flush_kind),
      .fence_valid_i   (lsu_fence_req),
      .sync_valid_i    (lsu_sync_req),
      .cmo_valid_i     (lsu_cmo_req),
      .cmo_kind_i      (lsu_cmo_kind),
      // I-595：按行 dcache CMO（ex_sys 序列化点直驱）
      .line_cmo_req_i  (exec_sys_dcmo_req),
      .line_cmo_op_i   (exec_sys_dcmo_op),
      .line_cmo_sw_i   (exec_sys_is_swcmo),
      .line_cmo_pa_i   (exec_sys_dcmo_pa),
      .line_cmo_done_o (exec_sys_dcmo_done),
      .fence_done_o    (lsu_fence_done),
      .sync_done_o     (lsu_sync_done),
      .cmo_done_o      (lsu_cmo_done),
      .sq_empty_o      (lsu_sq_empty),
      .lsu_port_free_o (lsu_port_free),
      // PTW 只读 probe（PTE 走查与 L1D 一致；见 "PTW 访存口" 段）
      .ptw_probe_req_valid_i (ptw_probe_req_valid),
      .ptw_probe_req_addr_i  (ptw_probe_req_addr),
      .ptw_probe_req_ready_o (ptw_probe_req_ready),
      .ptw_probe_rsp_valid_o (ptw_probe_rsp_valid),
      .ptw_probe_rsp_data_o  (ptw_probe_rsp_data),
      .ptw_probe_rsp_err_o   (ptw_probe_rsp_err),
      // ---- DTLB 翻译（I-104；端口/握手见 `openpif_dtlb.sv` I-5/I-6）--------
      //   端口 0/1 = 两个 load lane，端口 2 = 本拍唯一那条 store/AMO。
      //   `dtlb_resp_perm` 不进 LSU（PMP 合成在 DTLB 内完成，见 I-104 的单）。
      .dtlb_req_valid_o      (mmu_dtlb_req_valid),
      .dtlb_req_ready_i      (mmu_dtlb_req_ready),
      .dtlb_req_va_o         (mmu_dtlb_req_va),
      .dtlb_req_acc_o        (mmu_dtlb_req_acc),
      .dtlb_resp_valid_i     (mmu_dtlb_resp_valid),
      .dtlb_resp_pa_i        (mmu_dtlb_resp_pa),
      .dtlb_resp_fault_i     (mmu_dtlb_resp_fault),
      .dtlb_resp_cause_i     (mmu_dtlb_resp_cause),
      .dtlb_resp_tval_i      (mmu_dtlb_resp_tval),
      .dtlb_resp_attr_i      (mmu_dtlb_resp_attr),
      // ---- PMP 准入（I-216）：I1 候选的 PA/宽度送 matcher，deny 回灌 fault ----
      .pmp_ld_chk_req_o      (lsu_pmp_ld_chk_req),
      .pmp_ld_chk_pa_o       (lsu_pmp_ld_chk_pa),
      .pmp_ld_chk_nbytes_o   (lsu_pmp_ld_chk_nbytes),
      .pmp_st_chk_req_o      (lsu_pmp_st_chk_req),
      .pmp_st_chk_pa_o       (lsu_pmp_st_chk_pa),
      .pmp_st_chk_nbytes_o   (lsu_pmp_st_chk_nbytes),
      .pmp_ld_deny_i         (pmp_ld_deny),
      .pmp_st_deny_i         (pmp_st_deny),
      .pmp_ptw_deny_i        (pmp_ptw_deny_all),
      .pma_ptw_mem_i         (pma_ptw_mem_lsu),
      .lq_free_o       (lsu_lq_free),
      .lq_free_vec_o   (lsu_lq_free_vec),
      .sq_free_o       (lsu_sq_free),
      .sq_free_vec_o   (lsu_sq_free_vec),
      .lq_alloc_evt_o  (lsu_lq_alloc_evt),
      .lq_alloc_idx_o  (lsu_lq_alloc_idx),
      .lq_alloc_tag_o  (lsu_lq_alloc_tag),
      .sq_alloc_evt_o  (lsu_sq_alloc_evt),
      .sq_alloc_idx_o  (lsu_sq_alloc_idx),
      .sq_alloc_tag_o  (lsu_sq_alloc_tag),
`ifdef OPENPIF_CFG_TIMING
      .sq_rel_vld_o    (lsu_sq_rel_vld),
      .sq_rel_idx_o    (lsu_sq_rel_idx),
`endif
      .replay_valid_o  (lsu_replay_valid),
      .replay_tag_o    (lsu_replay_tag),
      .blk_o           (lsu_blk),
      .l2_req_valid_o  (lsu_l2_req_valid),
      .l2_req_ready_i  (lsu_l2_req_ready),
      .l2_req_type_o   (lsu_l2_req_type),
      .l2_req_pa_o     (lsu_l2_req_pa),
      .l2_req_id_o     (lsu_l2_req_id),
      .l2_req_lock_o   (lsu_l2_req_lock),
      .l2_nc_wdata_o   (lsu_l2_nc_wdata),
      .l2_nc_wstrb_o   (lsu_l2_nc_wstrb),
      .l2_rsp_valid_i  (lsu_l2_rsp_valid),
      .l2_rsp_id_i     (lsu_l2_rsp_id),
      .l2_rsp_data_i   (lsu_l2_rsp_data),
      .l2_rsp_err_i    (lsu_l2_rsp_err),
      .l2_rsp_excl_i   (lsu_l2_rsp_excl),
      .l2_wr_valid_o   (lsu_l2_wr_valid),
      .l2_wr_ready_i   (lsu_l2_wr_ready),
      .l2_wr_pa_o      (lsu_l2_wr_pa),
      .l2_wr_data_o    (lsu_l2_wr_data),
      .evt_miss_o      (lsu_evt_miss),
      .evt_ld_miss_o   (lsu_evt_ld_miss),
      .evt_st_miss_o   (lsu_evt_st_miss),
      .evt_replay_o    (lsu_evt_replay),
      .evt_mshr_full_o (lsu_evt_mshr_full),
      .parity_err_o    (lsu_parity_err),
      .ecc_fatal_o     (lsu_ecc_fatal),
      .ecc_ramid_o     (lsu_ecc_ramid),
      // ---- RVV S3：向量访存组口（组宽 ≤16 B + 字节掩码；恰好一次响应）----
      .vec_req_valid_i       (vec_grp_req_valid),
      .vec_req_ready_o       (vec_grp_req_ready),
      .vec_req_we_i          (vec_grp_we),
      .vec_req_va_i          (vec_grp_va),
      .vec_req_nbytes_i      (vec_grp_nbytes),
      .vec_req_wdata_i       (vec_grp_wdata),
      .vec_req_be_i          (vec_grp_be),
      .vec_req_elem_idx_i    (vec_grp_elem_idx),
      .vec_rsp_valid_o       (vec_grp_rsp_valid),
      .vec_rsp_ready_i       (vec_grp_rsp_ready),
      .vec_rsp_rdata_o       (vec_grp_rsp_rdata),
      .vec_rsp_be_o          (vec_grp_rsp_be),
      .vec_rsp_elem_idx_o    (vec_grp_rsp_elem_idx),
      .vec_rsp_fault_o       (vec_grp_rsp_fault),
      .vec_rsp_cause_o       (vec_grp_rsp_cause),
      .vec_rsp_tval_o        (vec_grp_rsp_tval),
      .vec_rsp_fault_boff_o  (vec_grp_rsp_fault_boff)
  );

  // ---- RVV S3：元素定序器 ↔ LSU 组口 的适配层（直通 + 掩码/打包）----------
  openpif_lsu_vec_intf u_lsu_vec_intf (
      .clk_i              (clk_i),
      .rst_n_i            (rst_n),
      .elem_req_valid_i   (vec_elem_req_valid),
      .elem_req_ready_o   (vec_elem_req_ready),
      .elem_we_i          (vec_elem_we),
      .elem_va_i          (vec_elem_va),
      .elem_nbytes_i      (vec_elem_nbytes),
      .elem_wdata_i       (vec_elem_wdata),
      .elem_idx_i         (vec_elem_idx),
      .elem_rsp_valid_o   (vec_elem_rsp_valid),
      .elem_rsp_data_o    (vec_elem_rsp_data),
      .elem_rsp_fault_o   (vec_elem_rsp_fault),
      .elem_rsp_cause_o   (vec_elem_rsp_cause),
      .elem_rsp_tval_o    (vec_elem_rsp_tval),
      .vec_req_valid_o    (vec_grp_req_valid),
      .vec_req_ready_i    (vec_grp_req_ready),
      .vec_req_we_o       (vec_grp_we),
      .vec_req_va_o       (vec_grp_va),
      .vec_req_nbytes_o   (vec_grp_nbytes),
      .vec_req_wdata_o    (vec_grp_wdata),
      .vec_req_be_o       (vec_grp_be),
      .vec_req_elem_idx_o (vec_grp_elem_idx),
      .vec_rsp_valid_i    (vec_grp_rsp_valid),
      .vec_rsp_ready_o    (vec_grp_rsp_ready),
      .vec_rsp_rdata_i    (vec_grp_rsp_rdata),
      .vec_rsp_be_i       (vec_grp_rsp_be),
      .vec_rsp_elem_idx_i (vec_grp_rsp_elem_idx),
      .vec_rsp_fault_i    (vec_grp_rsp_fault),
      .vec_rsp_cause_i    (vec_grp_rsp_cause),
      .vec_rsp_tval_i     (vec_grp_rsp_tval),
      .vec_rsp_fault_boff_i (vec_grp_rsp_fault_boff)
  );

  // ---- RVV S3：元素侧接线点 ------------------------------------------------
  //   元素请求由 `u_vu_exec` 内的定序器 `openpif_vec_mem` 驱动（见下面的
  //   vu_exec 端口连接）；`ENABLE_RVV=0` 构建里 decode 不产出向量访存 ⇒ 恒无
  //   请求（LSU 组口空闲，标量路径逐位不变）。

  // =========================================================================
  // 11. L2 / bus + L1I fill 适配 + L2 请求仲裁
  // =========================================================================
  logic                       l2_l1d_req_valid;
  logic                       l2_l1d_req_ready;
  logic [2:0]                 l2_l1d_req_op;
  logic [PA_W-1:0]            l2_l1d_req_addr;
  logic [255:0]               l2_l1d_req_wdata;
  logic [31:0]                l2_l1d_req_wstrb;
  logic [3:0]                 l2_l1d_req_id;
  logic                       l2_l1d_req_lock;    // I-170：非缓存独占访问
  logic                       l2_l1d_rsp_valid;
  logic                       l2_l1d_rsp_ready;
  logic [511:0]               l2_l1d_rsp_rdata;
  logic                       l2_l1d_rsp_err;
  logic                       l2_l1d_rsp_excl;   // I-170：本笔 EXOKAY
  logic [3:0]                 l2_l1d_rsp_id;

  logic                       l2_l1i_req_valid;
  logic                       l2_l1i_req_ready;
  logic [PA_W-1:6]            l2_l1i_req_addr;
  logic [2:0]                 l2_l1i_req_id;
  // L1I 与 L1D 在 L2 上是**独立通道**：L1D 通道 id 为 4 bit（fill 用 4..15，
  //   写回/NC/PTW 用保留 id 0..3），L1I 通道 id 为 3 bit，两者空间互不相交。
  //   L1I 侧取 4（而非 0）：0 与 L1D 的保留类别号重合，回显时易被误认。
  logic                       l2_l1i_rsp_valid;
  logic                       l2_l1i_rsp_ready;
  logic [511:0]               l2_l1i_rsp_rdata;
  logic                       l2_l1i_rsp_err;
  logic [2:0]                 l2_l1i_rsp_id;

  logic                       l2_sync_ack;
  logic                       l2_init_done;
  logic                       l2_bypass;
  logic                       l2_busy;
  logic                       l2_evt_hit;
  logic                       l2_evt_miss;
  logic                       l2_evt_bank_conflict;
  logic                       l2_evt_mshr_full;
  logic                       l2_evt_refill;
  logic                       l2_evt_wb_err;
  logic                       l2_evt_wb_dirty;
  logic                       l2_evt_ecc_corr;
  logic                       l2_evt_ecc_uncorr;
  logic                       l2_evt_pf_issue;
  logic                       l2_evt_pf_useful;
  logic                       l2_err_refill;
  logic                       l2_err_pf;
  logic                       l2_err_wb;
  logic                       l2_err_cmo;
  logic [1:0]                 l2_err_code;
  logic                       l2_ciu_req_ready;
  logic                       l2_ciu_rsp_valid;
  logic [1:0]                 l2_ciu_rsp_state;
  logic                       l2_ciu_rsp_hit;
  logic [511:0]               l2_ciu_rsp_data;

  // A5：dirty 写回优先占用 L1D 请求口，其次才是 LSU 的 miss/nc 请求
  logic                       l2_wb_sel;
  assign l2_wb_sel = lsu_l2_wr_valid;

  assign l2_l1d_req_valid = l2_wb_sel | lsu_l2_req_valid;
  assign l2_l1d_req_op    = l2_wb_sel ? 3'd1 : lsu_l2_req_type;   // 1 = L2_OP_WR
  assign l2_l1d_req_addr  = l2_wb_sel ? lsu_l2_wr_pa : lsu_l2_req_pa;
  // 16 B beat 的定位契约（I-83）：L1D 写回通道每拍给 128 bit 数据 + 16 B 全 1 掩码，
  // 地址是**本拍 16 B 的字节地址**。L2 的 cacheable 写端口按 32 B 半区组织：
  // `c_addr[5]` 选高/低半区，`l2_merge_line/l2_merge_strb` 的位号是「半区内的字节号」
  // （合并数据 `c_wdata` 是 256 bit = 32 B，低 128 bit 是半区低 16 B，高 128 bit 是
  // 高 16 B）。因此数据与掩码都必须按 `addr[4]` 放到半区的高/低 16 B；只用
  // `addr[5]` 会让 0x..10/0x..30 两个 beat 落到 0x..00/0x..20 上，把同拍写进去的
  // 数据覆盖掉（m3_fencei_selfmod：L1I 失效后从 L2 重取到全 0，取指 illegal）。
  assign l2_l1d_req_wdata = l2_wb_sel ? (lsu_l2_wr_pa[4] ? {lsu_l2_wr_data, 128'b0}
                                                         : {128'b0, lsu_l2_wr_data})
                                      : {192'b0, lsu_l2_nc_wdata};
  assign l2_l1d_req_wstrb = l2_wb_sel ? (lsu_l2_wr_pa[4] ? 32'hFFFF_0000
                                                         : 32'h0000_FFFF)
                                      : {24'b0, lsu_l2_nc_wstrb};
  // 回程 `rsp_id` 是**请求类**标签：0 = L1D 行 refill（LSU 的 `l1d_l2_rsp_v`）、
  //   1 = NC 旁路、2 = PTW probe。L1D 的写回/clean 通道（`lsu_l2_wr_*`）是 posted
  //   写：L1D **没有**写响应输入（`l2_wr_*` 只有 valid/ready），它的完成响应必须
  //   没有任何消费者。若沿用 id 0，L2 的写完成响应会被当成"本 L1D 的 refill 数据"
  //   —— I-200 的机制：fence.i 的 clean-all 每行 4 拍写回产生 4 个 id=0 的响应，
  //   紧随其后的行填充（L1D miss）只要在响应窗口内 ms_valid=1 就会把**被 clean 的
  //   那一行**当成自己的回填数据（实测：行 0x8000_0080/0x00c0 被写成
  //   `0x8010_0000` 的内容，向量行 0x00fc 的 `c.j` 丢失 ⇒ 取指 cause=2）。
  //   因此写通道用保留 id 3（没有任何消费方认领），响应被丢弃。
  assign l2_l1d_req_id    = l2_wb_sel ? 4'd3 : lsu_l2_req_id;
  // 独占属性同样只属于核心 NC 通路（写回通道是 posted 写，无独占语义）
  assign l2_l1d_req_lock  = !l2_wb_sel && lsu_l2_req_lock;

`ifndef SYNTHESIS
  // I-200 永久护栏（时钟沿）：posted 写（L1D 脏行写回 / fence.i clean-all）**不得**
  //   使用 L1D refill 的响应 id 类（0）。写通道没有响应端口，而 L2 对每拍写都回
  //   一个 `id = 请求 id` 的完成 ack；只要它与 refill 同类，LSU 的
  //   `l1d_l2_rsp_v`（id==0）就会把"被 clean 的那一行"当成缺失行的回填数据
  //   （I-200 现场）。变异：把上一行的 4'd3 改回 4'd0 ⇒ 本条在第一次写回即打停。
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (rst_n && lsu_l2_wr_valid)
      assert (l2_l1d_req_id != 4'd0)
        else $error("core_top: posted L1D writeback/clean used the L1D refill response id 0 (I-200): pa=%h",
                    lsu_l2_wr_pa);
  end
`endif

  assign lsu_l2_req_ready = l2_l1d_req_ready && !l2_wb_sel;
  assign lsu_l2_wr_ready  = l2_l1d_req_ready &&  l2_wb_sel;
  assign l2_l1d_rsp_ready = 1'b1;

  assign lsu_l2_rsp_valid = l2_l1d_rsp_valid;
  assign lsu_l2_rsp_id    = l2_l1d_rsp_id;
  assign lsu_l2_rsp_data  = l2_l1d_rsp_rdata;
  assign lsu_l2_rsp_err   = {2{l2_l1d_rsp_err}};
  assign lsu_l2_rsp_excl  = l2_l1d_rsp_excl;

  // A4：L1I 通道直通 —— MSHR 已搬到前端（rtl/frontend/openpif_l1i_mshr.sv）：
  //   请求 id = MSHR 项号，L2 原样回显（`l2_l1i_req_id` / `l2_l1i_rsp_id`）。
  //   多笔在飞后核里不再有"唯一在飞 PA"：fill 的 {way, set, tag} 由 MSHR 用项上
  //   锁存的 PA/way 自己算，这里只搬数据。
  //   （`l1i_*` 声明已前置到 u_fetch_top 之前，满足 DC 先声明后使用。）

  assign l2_l1i_req_valid = l1i_req_valid;
  assign l2_l1i_req_addr  = l1i_req_pa[PA_W-1:6];
  assign l2_l1i_req_id    = l1i_req_id;     // L1I 通道私有的 3 bit id 空间
  assign l1i_req_ready    = l2_l1i_req_ready;
  assign l2_l1i_rsp_ready = 1'b1;

  assign l1i_rsp_valid = l2_l1i_rsp_valid;
  assign l1i_rsp_data  = l2_l1i_rsp_rdata;
  assign l1i_rsp_err   = l2_l1i_rsp_err;
  assign l1i_rsp_id    = l2_l1i_rsp_id;

  // 观测名沿用旧口径（`openpif_core_dut_rtl` 的 IF 追踪读这三个名字）。
  assign l1i_fill_tag_we   = l1i_fill_obs_we;
  assign l1i_fill_tag_addr = l1i_fill_obs_addr;
  assign l1i_out_pa_q      = l1i_fill_obs_pa;

  // ---- I-594：th.l2cache.* 的 CIU 请求收口 --------------------------------
  // ex_sys 的 `l2cmo_req_o` 是电平；这里把它转成「单笔受理」：req && !sent 打到
  // CIU 口，ready 拍置 sent；CIU 完成响应（scan 结束后 owner 回的 1 拍）即
  // `exec_sys_l2cmo_done` 单拍脉冲，ex_sys 据此 fire。flush 拍整个请求作废
  //（若已受理，scan 会照常完成，只是结果不再被任何人等待 —— 与 fence.i 的
  // flush 语义一致，L2 侧操作本身无架构可见的「撤销」）。
  // I-595：按行 dcache CMO 的 CIU 相位共用同一 sent 位收口（两类操作分属不同
  //   序列化指令，ex_sys 保证不同时在飞）：op=L2_CIU_SELF_CMO（按行）、
  //   addr=rs1、subop=0/1/2。
  logic l2_ciu_req_valid;
  logic l2_ciu_req_is_all;
  // ---- SI-B6：pad_cpu_l2cache_flush_req → L2 整表 flush（CMO_ALL/子操作=flush）
  //   SoC 在最后一个核下电后发 req 并保持到 done。flush 只在核内 CIU 空闲
  //   （无 th.l2cache 在飞）时受理；受理后独占总线，直到扫描完成且 L2 空闲。
  //   done 保持到 req 拉低（手册 §9.2.4 p76），拉低后下一拍落低。
  assign l2flush_issue = (l2flush_st_q == L2FL_IDLE) && l2cache_flush_req_i &&
                         !l2_ciu_cmo_sent_q &&
                         !exec_sys_l2cmo_req && !exec_sys_dcmo_l2_req;
  assign l2_ciu_req_is_all = exec_sys_l2cmo_req && !l2_ciu_cmo_sent_q;
  assign l2_ciu_req_valid  = l2flush_issue ||
                             l2_ciu_req_is_all ||
                             (exec_sys_dcmo_l2_req && !l2_ciu_cmo_sent_q &&
                              (l2flush_st_q == L2FL_IDLE));
  assign exec_sys_l2cmo_done = l2_ciu_cmo_sent_q && l2_ciu_rsp_valid;
  assign exec_sys_dcmo_l2_done = exec_sys_l2cmo_done; // 同一脉冲，按需各自采样

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      l2_ciu_cmo_sent_q <= 1'b0;
    end else if (flush_valid || (l2_ciu_cmo_sent_q && l2_ciu_rsp_valid)) begin
      l2_ciu_cmo_sent_q <= 1'b0;
    end else if (l2_ciu_req_valid && l2_ciu_req_ready) begin
      l2_ciu_cmo_sent_q <= 1'b1;
    end
  end

  // L2 flush FSM：issue → wait（rsp 且 L2 空闲）→ done（保持到 req 低）
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      l2flush_st_q   <= L2FL_IDLE;
      l2flush_done_q <= 1'b0;
    end else begin
      case (l2flush_st_q)
        L2FL_IDLE: begin
          l2flush_done_q <= 1'b0;
          if (l2flush_issue && l2_ciu_req_ready) l2flush_st_q <= L2FL_WAIT;
        end
        L2FL_WAIT: begin
          // CMO（整表 flush）完成响应即 flush 完成：L2 的行级脏数据已全部
          // 写回/失效。总线排空由 `cpu_pad_no_op`（全核低功耗 且 L2 无在飞）
          // 单独指示 —— 集 §9.2.4 p76 第 4/5 步正是先等 done 再等 no_op，
          // 两者不能合并（否则 done 会被写回排空无限期延后）。
          if (l2_ciu_rsp_valid) begin
            l2flush_st_q   <= L2FL_DONE;
            l2flush_done_q <= 1'b1;
          end
        end
        L2FL_DONE: begin
          if (!l2cache_flush_req_i) begin
            l2flush_st_q   <= L2FL_IDLE;
            l2flush_done_q <= 1'b0;
          end
        end
        default: begin
          l2flush_st_q   <= L2FL_IDLE;
          l2flush_done_q <= 1'b0;
        end
      endcase
    end
  end

  openpif_l2_top #(
      // 总线位宽由 params_pkg 统一（BUS_BUSTYPE 缺省 1，行为与硬编码 1 相同；
      // FpgaIp 的窄总线配置由此生效）
      .BUSTYPE        (BUS_BUSTYPE),
      .RATIO          (BUS_CLK_RATIO),
      .ECC_EN         (L2_ECC_EN != 0),
      .CMO_EN         (1'b1),
      .DCP_ENABLE     (DCP_ENABLE),
      .DCP_DATA_WIDTH (DCP_DATA_W)
  ) u_l2_top (
      .init_disable_i     (l2cache_init_disable_i),
      .clk_i              (clk_i),
      .sys_clk_i          (sys_clk_i),
      .rst_n_i            (rst_n),
      .l1d_req_valid_i    (l2_l1d_req_valid),
      .l1d_req_ready_o    (l2_l1d_req_ready),
      .l1d_req_op_i       (l2_l1d_req_op),
      .l1d_req_addr_i     (l2_l1d_req_addr),
      .l1d_req_wdata_i    (l2_l1d_req_wdata),
      .l1d_req_wstrb_i    (l2_l1d_req_wstrb),
      .l1d_req_id_i       (l2_l1d_req_id),
      .l1d_req_lock_i     (l2_l1d_req_lock),
      .l1d_rsp_valid_o    (l2_l1d_rsp_valid),
      .l1d_rsp_ready_i    (l2_l1d_rsp_ready),
      .l1d_rsp_rdata_o    (l2_l1d_rsp_rdata),
      .l1d_rsp_err_o      (l2_l1d_rsp_err),
      .l1d_rsp_excl_o     (l2_l1d_rsp_excl),
      .l1d_rsp_id_o       (l2_l1d_rsp_id),
      .l1i_req_valid_i    (l2_l1i_req_valid),
      .l1i_req_ready_o    (l2_l1i_req_ready),
      .l1i_req_addr_i     (l2_l1i_req_addr),
      .l1i_req_id_i       (l2_l1i_req_id),
      .l1i_rsp_valid_o    (l2_l1i_rsp_valid),
      .l1i_rsp_ready_i    (l2_l1i_rsp_ready),
      .l1i_rsp_rdata_o    (l2_l1i_rsp_rdata),
      .l1i_rsp_err_o      (l2_l1i_rsp_err),
      .l1i_rsp_id_o       (l2_l1i_rsp_id),
      .ciu_req_valid_i    (l2_ciu_req_valid),
      .ciu_req_ready_o    (l2_ciu_req_ready),
      // I-594/I-595：整表（SELF_CMO_ALL，addr 无关）与按行（SELF_CMO，addr=rs1）
      .ciu_req_op_i       ((l2flush_issue || l2_ciu_req_is_all)
                               ? L2_CIU_SELF_CMO_ALL : L2_CIU_SELF_CMO),
      .ciu_req_subop_i    (l2flush_issue ? 2'd1 /* flush-all */
                           : l2_ciu_req_is_all ? exec_sys_l2cmo_subop
                                          : exec_sys_dcmo_l2_subop),
      .ciu_req_addr_i     (exec_sys_dcmo_l2_addr),
      .ciu_rsp_valid_o    (l2_ciu_rsp_valid),
      .ciu_rsp_ready_i    (1'b1),
      .ciu_rsp_state_o    (l2_ciu_rsp_state),
      .ciu_rsp_hit_o      (l2_ciu_rsp_hit),
      .ciu_rsp_data_o     (l2_ciu_rsp_data),
      .pf_en_i            (1'b1),
      // I-594：th.l2cache.* 的序列化走 LSU **本地**屏障（SQ/LQ/流水排空），
      //   **不得**触发 L2→总线级 sync：l2cmo 的扫描本身要靠 AXI 通道写回脏行，
      //   而总线 sync 语义 = 排空期间阻塞 AW/W —— 两者互锁即死锁（实测：sync_req
      //   在握手中途被 fire 门撤下后总线 master 卡死 → wb 队列满 → scan 停在
      //   第一个脏 set）。th.sync 本身（lsu_sync_req 短持）不受影响。
      .sync_req_i         (lsu_sync_req && !exec_sys_is_l2cmo && !exec_sys_is_dcmo),
      .sync_ack_o         (l2_sync_ack),
      .init_done_o        (l2_init_done),
      .bypass_o           (l2_bypass),
      .busy_o             (l2_busy),
      .evt_hit_o          (l2_evt_hit),
      .evt_miss_o         (l2_evt_miss),
      .evt_bank_conflict_o(l2_evt_bank_conflict),
      .evt_mshr_full_o    (l2_evt_mshr_full),
      .evt_refill_o       (l2_evt_refill),
      .evt_wb_err_o       (l2_evt_wb_err),
      .evt_wb_dirty_o     (l2_evt_wb_dirty),
      .evt_ecc_corr_o     (l2_evt_ecc_corr),
      .evt_ecc_uncorr_o   (l2_evt_ecc_uncorr),
      .evt_pf_issue_o     (l2_evt_pf_issue),
      .evt_pf_useful_o    (l2_evt_pf_useful),
      .err_refill_o       (l2_err_refill),
      .err_pf_o           (l2_err_pf),
      .err_wb_o           (l2_err_wb),
      .err_cmo_o          (l2_err_cmo),
      .err_code_o         (l2_err_code),
      .m_arid             (m_arid),
      .m_araddr           (m_araddr),
      .m_arlen            (m_arlen),
      .m_arsize           (m_arsize),
      .m_arburst          (m_arburst),
      .m_arlock           (m_arlock),
      .m_arcache          (m_arcache),
      .m_arprot           (m_arprot),
      .m_ardomain         (m_ardomain),
      .m_arsnoop          (m_arsnoop),
      .m_arvalid          (m_arvalid),
      .m_arready          (m_arready),
      .m_rid              (m_rid),
      .m_rdata            (m_rdata),
      .m_rresp            (m_rresp),
      .m_rlast            (m_rlast),
      .m_rvalid           (m_rvalid),
      .m_rready           (m_rready),
      .m_awid             (m_awid),
      .m_awaddr           (m_awaddr),
      .m_awlen            (m_awlen),
      .m_awsize           (m_awsize),
      .m_awburst          (m_awburst),
      .m_awlock           (m_awlock),
      .m_awcache          (m_awcache),
      .m_awprot           (m_awprot),
      .m_awbar            (m_awbar),
      .m_awdomain         (m_awdomain),
      .m_awsnoop          (m_awsnoop),
      .m_awvalid          (m_awvalid),
      .m_awready          (m_awready),
      .m_wdata            (m_wdata),
      .m_wstrb            (m_wstrb),
      .m_wlast            (m_wlast),
      .m_wvalid           (m_wvalid),
      .m_wready           (m_wready),
      .m_bid              (m_bid),
      .m_bresp            (m_bresp),
      .m_bvalid           (m_bvalid),
      .m_bready           (m_bready),
      // ---- 低功耗通道 ----
      .csysreq_i          (pad_biu_csysreq),
      .csysack_o          (biu_pad_csysack),
      .cactive_o          (biu_pad_cactive),
      // ---- DCP AXI4 从口 ----
      .slvif_clk_en_i     (slvif_clk_en),
      .pad_slvif_araddr   (pad_slvif_araddr),
      .pad_slvif_arburst  (pad_slvif_arburst),
      .pad_slvif_arcache  (pad_slvif_arcache),
      .pad_slvif_arid     (pad_slvif_arid),
      .pad_slvif_arlen    (pad_slvif_arlen),
      .pad_slvif_arlock   (pad_slvif_arlock),
      .pad_slvif_arprot   (pad_slvif_arprot),
      .pad_slvif_arsize   (pad_slvif_arsize),
      .pad_slvif_aruser   (pad_slvif_aruser),
      .pad_slvif_arvalid  (pad_slvif_arvalid),
      .slvif_pad_arready  (slvif_pad_arready),
      .slvif_pad_rdata    (slvif_pad_rdata),
      .slvif_pad_rid      (slvif_pad_rid),
      .slvif_pad_rresp    (slvif_pad_rresp),
      .slvif_pad_rlast    (slvif_pad_rlast),
      .slvif_pad_rvalid   (slvif_pad_rvalid),
      .pad_slvif_rready   (pad_slvif_rready),
      .pad_slvif_awaddr   (pad_slvif_awaddr),
      .pad_slvif_awburst  (pad_slvif_awburst),
      .pad_slvif_awcache  (pad_slvif_awcache),
      .pad_slvif_awid     (pad_slvif_awid),
      .pad_slvif_awlen    (pad_slvif_awlen),
      .pad_slvif_awlock   (pad_slvif_awlock),
      .pad_slvif_awprot   (pad_slvif_awprot),
      .pad_slvif_awsize   (pad_slvif_awsize),
      .pad_slvif_awuser   (pad_slvif_awuser),
      .pad_slvif_awvalid  (pad_slvif_awvalid),
      .slvif_pad_awready  (slvif_pad_awready),
      .pad_slvif_wdata    (pad_slvif_wdata),
      .pad_slvif_wstrb    (pad_slvif_wstrb),
      .pad_slvif_wlast    (pad_slvif_wlast),
      .pad_slvif_wvalid   (pad_slvif_wvalid),
      .slvif_pad_wready   (slvif_pad_wready),
      .slvif_pad_bid      (slvif_pad_bid),
      .slvif_pad_bresp    (slvif_pad_bresp),
      .slvif_pad_bvalid   (slvif_pad_bvalid),
      .pad_slvif_bready   (pad_slvif_bready)
  );

  // =========================================================================
  // 12. wb_arb（8 条写回总线 → PRF/ROB/LSQ/CSR）
  // =========================================================================
  logic [7:0]                   wb_arb_rob_valid;
  logic [7:0][7:0]              wb_arb_rob_tag;
  logic [7:0][4:0]              wb_arb_rob_fflags;
  logic [7:0]                   wb_arb_exc_valid;
  logic [7:0][4:0]              wb_arb_exc_cause;
  logic [7:0][VA_W-1:0]         wb_arb_exc_tval;
  logic [7:0][63-VA_W:0]        wb_arb_exc_tval_hi;   // I-206 P3
  logic [7:0]                   wb_arb_exc_epc_v;     // I-206 P3
  logic [7:0]                   wb_arb_ser_done;
  logic [7:0]                   wb_arb_csr_en;
  logic [7:0][11:0]             wb_arb_csr_addr;
  logic [7:0][63:0]             wb_arb_csr_wdata;
  logic                         wb_arb_csr_valid;
  logic [11:0]                  wb_arb_csr_wr_addr;
  logic [63:0]                  wb_arb_csr_wdata_o;
  logic [ROB_W-1:0]             wb_arb_csr_rob;
  logic [7:0]                   wb_arb_lsq_valid;
  logic [7:0][ROB_W-1:0]        wb_arb_lsq_tag;
  logic [7:0][63:0]             wb_arb_lsq_data;
  logic [7:0]                   wb_arb_lsq_is_fp;
  logic [7:0]                   wb_arb_lsq_is_store;
  logic [7:0]                   wb_arb_same_preg;
  logic [3:0]                   wb_arb_int_cnt;
  logic [1:0]                   wb_arb_fp_cnt;
  logic [1:0][63:0]             wb_arb_fp_wr_data;
  logic [7:0]                   wb_arb_lane_wr;   // 唤醒口径：lane 局部写 PRF（I-203）

  logic [7:0]                   wb8_valid;
  logic [7:0][ROB_W-1:0]        wb8_tag;
  logic [5:0][PREG_W-1:0]       wb8_int_preg;
  logic [1:0][7:0]              wb8_fp_preg;
  // wb_arb 的 int PRF 写口：PRF 单实例在 exec_top 内（w0..w5 由 exec 内部产生），
  // 这里只保留端口连接供观测，避免重复 256 项 PRF。
  logic [5:0][63:0]             wb_arb_int_wr_data;
  logic [7:0][63:0]             wb8_data;
  logic [7:0][4:0]              wb8_fflags;
  logic [7:0]                   wb8_exc_valid;
  logic [7:0][4:0]              wb8_exc_cause;
  logic [7:0][VA_W-1:0]         wb8_exc_tval;
  logic [7:0][63-VA_W:0]        wb8_exc_tval_hi;   // I-206 P3
  logic [7:0]                   wb8_exc_epc_v;     // I-206 P3
  logic [7:0]                   wb8_ser_done;
  logic [7:0]                   wb8_csr_en;
  logic [7:0][11:0]             wb8_csr_addr;
  logic [7:0][63:0]             wb8_csr_wdata;
  logic [7:0]                   wb8_wr_preg;
  logic [7:0]                   wb8_lsq;
  logic [7:0]                   wb8_store;
  logic [7:0]                   wb8_flush_mask;

  always_comb begin
    // lane0..3：exec 的 ALU/BR 写回
    for (int l = 0; l < 4; l++) begin
      wb8_valid[l]     = exec_wb[l].valid;
      wb8_tag[l]       = exec_wb[l].rob_tag;
      wb8_int_preg[l]  = exec_wb[l].dst_preg;
      wb8_data[l]      = exec_wb[l].data;
      wb8_fflags[l]    = '0;
      wb8_exc_valid[l] = exec_wb[l].exception;
      wb8_exc_cause[l] = exec_wb[l].exc_cause;
      wb8_exc_tval[l]  = exec_wb[l].exc_tval;
      wb8_exc_tval_hi[l] = exec_wb[l].exc_tval_hi;
      wb8_exc_epc_v[l]   = exec_wb[l].exc_epc_from_tval;
    end
    // lane4：MUL/DIV（mdu 内部仲裁）
    wb8_valid[4]     = mdu_wb.valid;
    wb8_tag[4]       = mdu_wb.rob_tag;
    wb8_int_preg[4]  = mdu_wb.dst_preg;
    wb8_data[4]      = mdu_wb.data;
    wb8_fflags[4]    = '0;
    wb8_exc_valid[4] = 1'b0;
    wb8_exc_cause[4] = '0;
    wb8_exc_tval[4]  = '0;
    wb8_exc_tval_hi[4] = '0;
    wb8_exc_epc_v[4]   = 1'b0;
    // lane5：LSU load/AMO 数据（A3b 合流）∪ FPU 的**整数目的**结果（I-10b）。
    // FPU 结果优先：LSU FIFO 头留在原地，下一拍重放（`lsu_fifo_pop` 已门控）。
    wb8_valid[5]     = lsu_take_fpu_int | lsu_wb_pkt.valid;
    wb8_tag[5]       = lsu_take_fpu_int ? fpu_int_wb_pkt.rob_tag : lsu_wb_pkt.rob_tag;
    wb8_int_preg[5]  = lsu_take_fpu_int ? fpu_int_wb_pkt.dst_preg : lsu_wb_pkt.dst_preg;
    wb8_data[5]      = lsu_take_fpu_int ? fpu_int_wb_pkt.data : lsu_wb_pkt.data;
    wb8_fflags[5]    = lsu_take_fpu_int ? fpu_int_wb_pkt.fflags : '0;
    // 纯 store 完成项标志在下面的公共默认循环里统一赋值（lane5 = lsu_wb_store）。
    // 不能在循环前先写 wb8_store[5]：默认循环在它之后执行会把该位清零，store
    // 完成项就会以 preg=0 的普通写回进入 wb_arb / 写回影子表。
    wb8_exc_valid[5] = lsu_take_fpu_int ? 1'b0 : lsu_wb_pkt.exception;
    wb8_exc_cause[5] = lsu_take_fpu_int ? EXC_NONE : lsu_wb_pkt.exc_cause;
    wb8_exc_tval[5]  = lsu_take_fpu_int ? '0 : lsu_wb_pkt.exc_tval;
    // I-220：LSU 现在自带 tval 高位（`exc_tval_hi_o`）——非 canonical VA 给**精确**
    //   的高 25 位，其余异常由 LSU 自己填符号扩展（口径见 openpif_lsu 的
    //   `exc_tval_hi_o` 注释）。这里必须原样透传，**不能再**按 `exc_tval[VA_W-1]`
    //   重新合成，否则 64 位 mtval 的高位会被抹平（ACT `Sv_sv39_canonical_*`
    //   逐位比对会报 "Mismatch in stval value"）。
    wb8_exc_tval_hi[5] = lsu_take_fpu_int ? '0 : lsu_wb_pkt.exc_tval_hi;
    wb8_exc_epc_v[5]   = 1'b0;   // LSU 异常属于访存指令本身 ⇒ epc = 指令 PC
    // lane6/7：FPU 结果与 FP load
    wb8_valid[6]     = fpu_fp_wb_valid;
    wb8_tag[6]       = fpu_fp_wb_rob;
    wb8_fp_preg[0]   = fpu_fp_wb_preg;
    wb8_data[6]      = fpu_fp_wb_data;
    wb8_fflags[6]    = fpu_fp_wb_fflags;
    wb8_valid[7]     = fpu_fp_wb1_valid;
    wb8_tag[7]       = fpu_fp_wb1_rob;
    wb8_fp_preg[1]   = fpu_fp_wb1_preg;
    wb8_data[7]      = fpu_fp_wb1_data;
    wb8_fflags[7]    = '0;
    for (int l = 6; l < 8; l++) begin
      wb8_exc_valid[l] = 1'b0;
      wb8_exc_cause[l] = '0;
      wb8_exc_tval[l]  = '0;
      wb8_exc_tval_hi[l] = '0;
      wb8_exc_epc_v[l]   = 1'b0;
    end

    for (int l = 0; l < 8; l++) begin
      wb8_ser_done[l]   = 1'b0;
      wb8_csr_en[l]     = 1'b0;    // 仅 w3 有 CSR/SYS side-band（见下）
      wb8_csr_addr[l]   = '0;
      wb8_csr_wdata[l]  = '0;
      wb8_wr_preg[l]    = 1'b1;
      // lane5 被 FPU 整数结果占用时不是访存完成项：不更新 LSQ 旁路、不是 store。
      wb8_lsq[l]        = ((l == 5) && !lsu_take_fpu_int) || (l == 7);
      wb8_store[l]      = ((l == 5) && !lsu_take_fpu_int) ? lsu_wb_store : 1'b0;
      // flush 只取消**比 flush 点年轻**的完成项（wrap-safe）。`tag == flush_tag`
      // 的那条（通常是触发重定向的分支本身）必须完成，否则 ROB 头永不完成。
      wb8_flush_mask[l] = flush_valid && rob_younger(wb8_tag[l], flush_tag);
    end
    // I-98：w5 上迟到的 LSU 完成项（FIFO/ncwb 跨拍）若属于已 squash 的一代，
    // 即使本拍没有 flush 也必须屏蔽（PRF 写 + ROB 完成 + 唤醒一起屏蔽）。
    // FPU 整数结果占用 w5 的拍不在本判据范围内（它没有多拍完成缓冲）。
    if (lsu_wb_head_dead && !lsu_take_fpu_int) wb8_flush_mask[5] = 1'b1;

    // I-98：exec 侧（w0..w4）的完成/唤醒与被 squash 的 tag 同源屏蔽 —— exec_top 的
    // `int_wr_en[]` 用同一张 `wb_dead_tag_i` 门控 PRF 写，两处必须一致，否则会出现
    // "广播了 preg 却没写 PRF"（core_top 的反向断言）。lane5 走 `lsu_wb_head.valid`
    // （含 FIFO/ncwb 判据），lane6/7（fp）仍由 fpu_top 自己的 flush 门控。
    for (int l = 0; l < 5; l++) wb8_valid[l] = wb8_valid[l] & ~wb_dead_tag_q[wb8_tag[l]];

    // w3 = P3 的 CSR/SYS：提交侧带与串行完成来自 ex_sys（ROB 靠 ser_done 放行
    // serializing 项；CSR 写值与地址进 ROB 侧表，W1 由 retire 提交）
    wb8_csr_en[3]    = exec_csr_wb_en;
    wb8_csr_addr[3]  = exec_csr_wb_addr;
    wb8_csr_wdata[3] = exec_csr_wb_wdata;
    wb8_ser_done[3]  = exec_ser_done;
  end

  assign fp_wr_en   = {wb_arb_fp_wr_en[1:0]};
  assign fp_wr_addr = {wb_arb_fp_wr_addr[1], wb_arb_fp_wr_addr[0]};
  assign fp_wr_data = {wb_arb_fp_wr_data[1], wb_arb_fp_wr_data[0]};

  openpif_wb_arb u_wb_arb (
      .wb_valid_i        (wb8_valid),
      .wb_rob_tag_i      (wb8_tag),
      .wb_int_preg_i     (wb8_int_preg),
      .wb_fp_preg_i      (wb8_fp_preg),
      .wb_data_i         (wb8_data),
      .wb_fflags_i       (wb8_fflags),
      .wb_exc_valid_i    (wb8_exc_valid),
      .wb_exc_cause_i    (wb8_exc_cause),
      .wb_exc_tval_i     (wb8_exc_tval),
      .wb_exc_tval_hi_i  (wb8_exc_tval_hi),
      .wb_exc_epc_v_i    (wb8_exc_epc_v),
      .wb_ser_done_i     (wb8_ser_done),
      .wb_csr_en_i       (wb8_csr_en),
      .wb_csr_addr_i     (wb8_csr_addr),
      .wb_csr_wdata_i    (wb8_csr_wdata),
      .wb_wr_preg_i      (wb8_wr_preg),
      .wb_lsq_i          (wb8_lsq),
      .wb_store_i        (wb8_store),
      .flush_mask_i      (wb8_flush_mask),
      .prf_int_wr_en_o   (wb_arb_int_wr_en),
      .prf_int_wr_addr_o (wb_arb_int_wr_addr),
      .prf_int_wr_data_o (wb_arb_int_wr_data),
      .prf_fp_wr_en_o    (wb_arb_fp_wr_en),
      .prf_fp_wr_addr_o  (wb_arb_fp_wr_addr),
      .prf_fp_wr_data_o  (wb_arb_fp_wr_data),
      .rob_wb_valid_o    (wb_arb_rob_valid),
      .rob_wb_tag_o      (wb_arb_rob_tag),
      .rob_wb_fflags_o   (wb_arb_rob_fflags),
      .rob_exc_valid_o   (wb_arb_exc_valid),
      .rob_exc_cause_o   (wb_arb_exc_cause),
      .rob_exc_tval_o    (wb_arb_exc_tval),
      .rob_exc_tval_hi_o (wb_arb_exc_tval_hi),
      .rob_exc_epc_v_o   (wb_arb_exc_epc_v),
      .rob_ser_done_o    (wb_arb_ser_done),
      .rob_csr_en_o      (wb_arb_csr_en),
      .rob_csr_addr_o    (wb_arb_csr_addr),
      .rob_csr_wdata_o   (wb_arb_csr_wdata),
      .lsq_wb_valid_o    (wb_arb_lsq_valid),
      .lsq_wb_tag_o      (wb_arb_lsq_tag),
      .lsq_wb_data_o     (wb_arb_lsq_data),
      .lsq_wb_is_fp_o    (wb_arb_lsq_is_fp),
      .lsq_wb_is_store_o (wb_arb_lsq_is_store),
      .csr_wr_valid_o    (wb_arb_csr_valid),
      .csr_wr_addr_o     (wb_arb_csr_wr_addr),
      .csr_wr_wdata_o    (wb_arb_csr_wdata_o),
      .csr_wr_rob_tag_o  (wb_arb_csr_rob),
      .same_preg_conflict_o(wb_arb_same_preg),
      .prf_int_wr_cnt_o  (wb_arb_int_cnt),
      .prf_fp_wr_cnt_o   (wb_arb_fp_cnt),
      .wr_preg_lane_o    (wb_arb_lane_wr)
  );

  // wb_arb 的完成 lane 全宽进入 rename/ROB（含 fw0/fw1；lane 8 = VU，见下方合流）
  // IQ 唤醒 = 完成 lane 写进的**物理寄存器号**（不是 ROB tag）。
  // IQ 的 sp0/1/2 影子是 src_preg（9 b 物理号）；ROB tag 只有 8 b，两者是两个
  // 编号空间，用 ROB tag 当唤醒标签永远不会命中 → 消费者永远 not-ready。
  // 唤醒口径取 wb_arb 的 **lane 局部** `wr_preg_lane_o`（`eff & 写PRF & !store &
  // preg!=0`，**不含同 preg 去重**），地址仍取 `prf_*_wr_addr_o`（lane 局部的 preg）。
  // 不能用 `prf_int_wr_en_o`：它的 `int_dup` 要比较其它 5 条 lane 的 `eff`/`preg`，
  // 而 lane0..3 的 `eff`/`preg` 是**当拍发射的组合结果**；`wake_early`（lane5 的
  // 同拍唤醒，喂 IQ 选择逻辑的组合输入 `ely`）因此会绕回自己 → 真组合环
  // （I-203：DC `OPT-150` ×2 / `OPT-314` ×372，Verilator UNOPTFLAT 被豁免注释藏掉）。
  // 同 preg 冲突时被压掉的 lane 与胜出 lane 的 preg 相同 ⇒ 唤醒效果一致。
  // lane 6/7 是 fp（fw0/fw1），fp preg 8 b，零扩展到 9 b。
  for (genvar g = 0; g < WB_INT_PORTS; g++) begin : g_issue_tag_int
    assign issue_wb_tag[g]   = wb_arb_int_wr_addr[g];
    assign issue_wb_valid[g] = wb_arb_lane_wr[g];
  end
  for (genvar g = 0; g < 2; g++) begin : g_issue_tag_fp
    assign issue_wb_tag[g+6]   = {1'b0, wb_arb_fp_wr_addr[g]};
    assign issue_wb_valid[g+6] = wb_arb_lane_wr[g+6];
  end
  // BE-01/BE-03（backend.md §6.3）：三级 replay 广播接到 issue_top 的 pulse/cancel 口。
  //   * 第 3 级（LSU refill 重醒）由既有 `issue_wb_valid[5]`/`issue_wb_tag[5]`
  //     （LSU 写 PRF 的那一拍）承载——那才是"数据返回拍"的正确唤醒时机。
  //     **不是 `[4]`**：w4 = MDU 写回（见 wb8_int_preg[4]/[5] 的赋值）。
  //   * `lsu_replay_valid/tag` 由 LSU 真实驱动（`openpif_lsu_l2.svh:107-108` 的
  //     `lq_rpl_v` / `lq_rd_entry.rob_tag`，core_top 从 `u_lsu.replay_valid_o/
  //     replay_tag_o` 接入），但本设计**刻意不消费**：它是 LQ 的重发**请求**，
  //     比数据返回早若干拍，直接当 pulse 会在数据未到时提前唤醒消费者
  //     （实测 l2cmo crt0 停摆 984/39376 拍）。故它不作源。
  //   * 真源在 `openpif_issue_top` 内部的 `openpif_replay_ctl`（BE-03）：VAR-LD/
  //     VAR-DIV 的 deadline 超期 ⇒ cancel（撤就绪 + 同拍压 fire），超期项写 PRF
  //     拍 ⇒ pulse（重醒 + `pri_q`）。本层这四个口 = 外部（exec 侧）源。
  assign replay_pulse_ok  = 1'b0;
  assign replay_pulse_tag = 9'd0;
  assign replay_cxl_ok    = 1'b0;
  assign replay_cxl_tag   = 9'd0;
  // S2/M4：全部完成 lane（含 lane 8 = VU 完成项，wb_valid 已含 flush 年龄屏蔽；
  //   无 PRF 写/无唤醒）。合流改在 always_comb（避免与旧 assign 双驱动）。
  //   默认构建 WB_LANES_C=8，lane 8 不存在、拼接常量折叠。
  always_comb begin
    rob_wb_valid[7:0]  = wb_arb_rob_valid;
    rob_wb_tag[7:0]    = wb_arb_rob_tag;
    rob_wb_fflags[7:0] = wb_arb_rob_fflags;
    rob_exc_valid[7:0] = wb_arb_exc_valid;
    rob_exc_cause[7:0] = wb_arb_exc_cause;
    rob_exc_tval[7:0]  = wb_arb_exc_tval;
    rob_exc_tval_hi[7:0] = wb_arb_exc_tval_hi;
    rob_exc_epc_v[7:0]   = wb_arb_exc_epc_v;
    rob_ser_done[7:0]  = wb_arb_ser_done;
    rob_csr_en[7:0]    = wb_arb_csr_en;
    rob_csr_addr[7:0]  = wb_arb_csr_addr;
    rob_csr_wdata[7:0] = wb_arb_csr_wdata;
  end
  // lane 8 仅在向量构建（WB_LANES_C=9）存在；generate 使默认档无 [8] 选择
  generate
    if (WB_LANES_C == 9) begin : g_vu_wb_lane
      always_comb begin
        rob_wb_valid[8]  = vu_wb_valid;
        rob_wb_tag[8]    = vu_wb_tag;
        rob_wb_fflags[8] = vu_wb_fflags;
        rob_exc_valid[8] = vu_wb_exc_valid;
        rob_exc_cause[8] = vu_wb_exc_cause;
        rob_exc_tval[8]  = vu_wb_exc_tval;
        // VU 侧只有 VA_W 位 ⇒ 高位按符号扩展（P3 口径：高半区 canonical VA 正确）。
        rob_exc_tval_hi[8] = {(64-VA_W){vu_wb_exc_tval[VA_W-1]}};
        rob_exc_epc_v[8]   = 1'b0;   // 向量访存异常属访存指令本身
        rob_ser_done[8]  = 1'b0;
        rob_csr_en[8]    = 1'b0;
        rob_csr_addr[8]  = 12'd0;
        rob_csr_wdata[8] = 64'd0;
      end
    end
  endgenerate

  // =========================================================================
  // 13. retire + flush_ctrl
  // =========================================================================
  logic                         retire_ret_ready;
  logic                         retire_commit_valid;
  logic [NUM_W-1:0]             retire_commit_num;
  // SYS-10：本拍**已提交**的 wfi（openpif_retire.wfi_commit_o）。睡眠只认它，
  // 不认 E1 的推测完成脉冲 `exec_wfi`（错误路径上的 wfi 也会拉高后者）。
  logic                         retire_wfi_commit;
  logic                         retire_instret_valid;
  logic [NUM_W-1:0]             retire_instret_num;
  logic                         retire_fflags_we;
  logic [4:0]                   retire_fflags;
  logic                         retire_csr_commit_valid;
  logic [11:0]                  retire_csr_commit_addr;
  csr_op_e                      retire_csr_commit_op;
  logic [63:0]                  retire_csr_commit_wdata;
  logic                         retire_csr_commit_rd_is_x0;
  logic                         retire_exc_valid;
  logic [7:0]                   retire_exc_tag;
  logic [BR_ID_W-1:0]           retire_exc_br_id;
  logic [VA_W-1:0]              retire_exc_redirect_pc;
  logic [4:0]                   retire_exc_cause;
  logic [VA_W-1:0]              retire_exc_tval;
  logic [63-VA_W:0]             retire_exc_tval_hi;   // I-206 P3
  logic                         retire_exc_epc_v;     // I-206 P3：epc 取 tval
  logic [VA_W-1:0]              retire_exc_epc;
  logic                         retire_intr_valid;
  logic [7:0]                   retire_intr_tag;
  logic [VA_W-1:0]              retire_intr_redirect_pc;
  logic [VA_W-1:0]              retire_intr_epc;
  logic [4:0]                   retire_intr_cause;
  logic                         retire_intr_to_s;
  logic                         retire_xret_valid;
  logic                         retire_xret_sret;
  logic [7:0]                   retire_xret_tag;
  logic [BR_ID_W-1:0]           retire_xret_br_id;
  logic [VA_W-1:0]              retire_xret_redirect_pc;
  logic                         retire_csr_flush_valid;
  logic [7:0]                   retire_csr_flush_tag;
  logic                         retire_csr_flush_satp;
  logic [VA_W-1:0]              retire_csr_flush_pc;
  logic                         retire_sfence_valid;
  logic [7:0]                   retire_sfence_tag;
  logic [VA_W-1:0]              retire_sfence_va;
  logic [15:0]                  retire_sfence_asid;
  logic                         retire_sfence_all;
  logic [VA_W-1:0]              retire_sfence_pc;
  logic                         retire_fence_i_valid;
  logic                         retire_fence_i_icmo_line;  // I-593：fencei_op_q 子类位
  logic [7:0]                   retire_fence_i_tag;
  logic [VA_W-1:0]              retire_fence_i_pc;

  logic [4:0]                   trap_cause;
  logic [63:0]                  trap_tval;
  logic [VA_W-1:0]              trap_vector;
  logic [63:0]                  trap_xret_pc;
  logic                         trap_valid;
  logic                         trap_intr;
  logic                         trap_to_s;
  logic                         trap_flush;
  logic                         trap_xret_valid;
  logic                         trap_xret_sret;
  logic                         trap_priv_illegal;
  logic                         trap_wfi_state;
  logic                         trap_sleep;

  openpif_retire u_retire (
      .clk_i             (clk_i),
      .rst_n             (rst_n),
      .ret_valid_i       (ret_valid),
      .ret_entry_i       (ret_entry),
      .ret_num_i         (ret_num),
      .head_tag_i        (rob_head_ext[7:0]),
      .exc_commit_i      (exc_commit),
      .exc_lane_i        (exc_lane),
      .exc_pc_i          (exc_pc[VA_W-1:0]),
      .exc_cause_i       (exc_cause),
      .exc_tval_i        (exc_tval[VA_W-1:0]),
      .exc_tval_hi_i     (exc_tval_hi),
      .exc_epc_v_i       (exc_epc_from_tval),
      .ret_ready_o       (retire_ret_ready),
      .commit_valid_o    (retire_commit_valid),
      .commit_num_o      (retire_commit_num),
      .wfi_commit_o      (retire_wfi_commit),
      .instret_valid_o   (retire_instret_valid),
      .instret_num_o     (retire_instret_num),
      .fflags_we_o       (retire_fflags_we),
      .fflags_o          (retire_fflags),
      .csr_req_i         (ret_csr_req),          // ROB：只读 CSR 访问不置位（不提交写）
      .csr_wdata_i       (ret_csr_wdata),        // ROB 全相联侧表按 csr lane 的 tag 命中
      .csr_commit_valid_o(retire_csr_commit_valid),
      .csr_commit_addr_o (retire_csr_commit_addr),
      .csr_commit_op_o   (retire_csr_commit_op),
      .csr_commit_wdata_o(retire_csr_commit_wdata),
      .csr_commit_rd_is_x0_o(retire_csr_commit_rd_is_x0),
      .sq_cmt_valid_o    (retire_sq_cmt_valid),
      .sq_cmt_idx_o      (retire_sq_cmt_idx),
      // 单步（STEP0/STEP1）且 dcsr.stepie=0 ⇒ 屏蔽中断（spec/debug.md §5.2）；
      // Debug Mode 下 `csr_irq_valid` 本身已被 u_dbg_csr 清零。
      .irq_valid_i       (csr_irq_valid && !dbg_irq_mask),
      .irq_code_i        (csr_irq_code),
      .irq_to_s_i        (csr_irq_to_s),
      .trap_target_i     (trap_vector),
      .xret_target_i     (trap_xret_pc[VA_W-1:0]),
      .next_pc_i         (ret_next_pc),
      .sfence_va_i       ('0),                    // WAIT(retire, sfence_va)
      .sfence_asid_i     ('0),                    // WAIT(retire, sfence_asid)
      .flush_ack_i       (fc_w1_ack),
      .exc_valid_o       (retire_exc_valid),
      .exc_tag_o         (retire_exc_tag),
      .exc_br_id_o       (retire_exc_br_id),
      .exc_redirect_pc_o (retire_exc_redirect_pc),
      .exc_cause_o       (retire_exc_cause),
      .exc_tval_o        (retire_exc_tval),
      .exc_tval_hi_o     (retire_exc_tval_hi),
      .exc_epc_from_tval_o(retire_exc_epc_v),
      .exc_epc_o         (retire_exc_epc),
      .intr_valid_o      (retire_intr_valid),
      .intr_tag_o        (retire_intr_tag),
      .intr_redirect_pc_o(retire_intr_redirect_pc),
      .intr_epc_o        (retire_intr_epc),
      .intr_cause_o      (retire_intr_cause),
      .intr_to_s_o       (retire_intr_to_s),
      .xret_valid_o      (retire_xret_valid),
      .xret_sret_o       (retire_xret_sret),
      .xret_tag_o        (retire_xret_tag),
      .xret_br_id_o      (retire_xret_br_id),
      .xret_redirect_pc_o(retire_xret_redirect_pc),
      .csr_flush_valid_o (retire_csr_flush_valid),
      .csr_flush_tag_o   (retire_csr_flush_tag),
      .csr_flush_satp_o  (retire_csr_flush_satp),
      .csr_flush_pc_o    (retire_csr_flush_pc),
      .sfence_valid_o    (retire_sfence_valid),
      .sfence_tag_o      (retire_sfence_tag),
      .sfence_va_o       (retire_sfence_va),
      .sfence_asid_o     (retire_sfence_asid),
      .sfence_all_o      (retire_sfence_all),
      .sfence_pc_o       (retire_sfence_pc),
      .fence_i_valid_o   (retire_fence_i_valid),
      .fence_i_icmo_line_o(retire_fence_i_icmo_line),
      .fence_i_tag_o     (retire_fence_i_tag),
      .fence_i_pc_o      (retire_fence_i_pc),
      .ld_cmt_valid_o    (retire_ld_cmt_valid),
      .ld_cmt_tag_o      (retire_ld_cmt_tag)
  );

  // SYS-10：睡眠期间冻结退休边界。ROB 的 `ret_ready_i=0` ⇒ `commit_n=0`：本拍不提交
  // 任何指令（instret/CSR/store/load-commit/flush 源全为 0），且 `ret_next_pc_o` 退化为
  // ROB head 的 PC（= wfi 的下一条），正是唤醒中断的 epc。只挡 retire、不清流水：wfi
  // 之后的指令保持"已取指未退休"，唤醒后从 head 继续执行（不丢指令）。
  // `trap_sleep` 是 `wfi_state_q && !irq_pending && !dbg_req`，唤醒事件同拍撤除本门。
  assign ret_ready = retire_ret_ready && !trap_sleep;

  // =========================================================================
  // 15b. 调试 halt/resume FSM + 抽象寄存器访问 + PB 微序列（P7-6/P7-8/P7-9 收尾，
  //      接线清单 spec/design/mas_debug.md §7.5 B–E）
  // =========================================================================
  // 采信/重启口径（为什么不需要"等 ROB 排空"）：
  //   `dpc` 的语义是"下一条要执行的指令地址"，本核的 `ret_next_pc` 就是它（ROB 的
  //   epc 逻辑：本拍提交后最老未退休项的 PC；全提交完时取 dispatch/redirect/pcgen
  //   回落）——与 I-180 的中断 epc 同源。因此：
  //     * halt 采信点 = **退休边界**（`retire_commit_num != 0`，或机器本来就空
  //       `rob_count == 0` 时没有边界可等），与中断采信点一致；
  //     * 采信当拍发一条 `kind=FULL` 的全截断广播（tag = 最后一条已提交项），把
  //       在飞项清成"从未执行"；流水下一次从 `dpc` 重新开始 —— 与异常/中断的
  //       精确重启逐条同构。未退休指令的架构效果（store/CSR/异常）只在退休点写，
  //       所以"清掉"不丢状态；反而比"等排空"延迟更低且与 step 的边界同源。
  //     * 同一拍有 W1 动作（异常/中断/xret/CSR 强制重取/sfence/fence.i）时不采信，
  //       推到下一个退休边界（那些动作各自要占同一槽广播，不能被调试重定向吞掉）。
  localparam logic [3:0] DBG_CAUSE_EBREAK    = 4'd1;
  localparam logic [3:0] DBG_CAUSE_HALTREQ   = 4'd3;
  localparam logic [3:0] DBG_CAUSE_STEP      = 4'd4;
  localparam logic [3:0] DBG_CAUSE_RESETHALT = 4'd5;
  localparam logic [3:0] DBG_CAUSE_TRIGGER   = 4'd2;

  typedef enum logic [2:0] {
    DBG_RUN    = 3'd0,   // 正常执行
    DBG_DRAIN  = 3'd1,   // 采信后第 1 拍：前端冻结 + 全截断广播落地
    DBG_HALTED = 3'd2,   // Debug Mode（注入/抽象访问）
    DBG_RESUME = 3'd3,   // 退出：全截断 + 重定向到 dpc
    DBG_STEP0  = 3'd4,   // 单步：等"一条指令"被 rename 接收（只放 lane0）
    DBG_STEP1  = 3'd5    // 单步：等它退休后回 HALTED（cause=4）
  } dbg_state_e;

  dbg_state_e          dbg_state_q;
  logic [63:0]         csr_dbg_dcsr, csr_dbg_dpc, csr_dbg_dscratch0, csr_dbg_dscratch1;
  logic                csr_dbg_ebreak_en, csr_dbg_step, csr_dbg_stepie;
  logic                csr_dbg_stopcount, csr_dbg_mprven;
  logic [1:0]          csr_dbg_prv, csr_dbg_mem_prv;
  // ---- 抽象寄存器访问 / PB 微序列的状态量（15b.1 驱动）---------------------
  logic        dbg_acc_q;            // 一个抽象访问在飞
  logic        dbg_acc_wr_q;
  logic [4:0]  dbg_acc_gpr_q;
  logic [63:0] dbg_acc_wdata_q;
  logic        dbg_rsp_vld_q, dbg_rsp_err_q;
  logic [63:0] dbg_rsp_rdata_q;
  logic [3:0]  dbg_seq_ph_q;         // 0=IDLE 1=OPEN 2=SEND 3=RUN 4=CLOSE 5=DONE
  logic [3:0]  dbg_seq_k_q;          // 已完成的注入条数
  logic [3:0]  dbg_seq_n_q;          // 本序列总条数
  logic        dbg_seq_err_q;
  logic [63:0] dbg_wdata_ext;
  logic        dbg_seq_long_c;
  logic [31:0] dbg_seq_insn_c;
  logic        dbg_seq_open, dbg_seq_send, dbg_seq_end;
  logic        dbg_csr_probe;
  logic        dbg_pb_err_d;
  logic        dbg_dm_win_open;
  logic        dbg_pb_vld_d_q;
  logic        dbg_pb_squash;
  logic [VA_W-1:0] dbg_ebreak_next_pc;
  // ---- mcontrol 触发器引擎（N_TRIG=4；rtl/csr/openpif_trigger.sv）---------
  logic        dbg_tdata1_wr;
  logic        dbg_tdata2_wr;
  logic [3:0]  dbg_tsel;
  logic [63:0] dbg_tdata1, dbg_tdata2;
  logic [63:0] dbg_trig_pc;
  logic        dbg_trig_load, dbg_trig_store;
  logic        dbg_trig_dbg, dbg_trig_bp;

  // ---- TEE 调试鉴权（SI-B7；集 表 4.10 p46 / §7.3 p70）-------------------
  //   安全调试使能：M 态由 `pad_cpu_mdbgen` 放行；S 态按当前 `zoneid[3:0]`
  //   选 `pad_cpu_zdbgen` 对应位。两者任一为 1 即放行（集成交付时默认全放行）。
  //   鉴权失败：halt/resume/step 请求被吞掉，抽象 CSR/GPR 与 PB 访问回 err
  //   （DM 记 cmderr），不进入 Debug Mode。
  assign dbg_sec_en         = mdbgen_i | zdbgen_i[zoneid_q];
  assign dbg_reg_vld_g      = dbg_reg_vld_i      & dbg_sec_en;
  assign dbg_pb_vld_g       = dbg_pb_vld_i       & dbg_sec_en;
  assign dbg_pb_itr_g       = dbg_pb_itr_i       & dbg_sec_en;
  assign dbg_pb_insn_g      = dbg_pb_insn_i      & {32{dbg_sec_en}};
  assign dbg_req_g          = dbg_req_i          & dbg_sec_en;
  assign dbg_halt_req_g     = dbg_halt_req_i     & dbg_sec_en;
  assign dbg_resume_req_g   = dbg_resume_req_i   & dbg_sec_en;
  assign dbg_resethaltreq_g = dbg_resethaltreq_i & dbg_sec_en;
  assign dbg_step_g         = dbg_step_i         & dbg_sec_en;
  // SYS-10：WFI 睡眠的**调试唤醒**。u_trap 的 `i_dbg_req` 只接了这一路的聚合：
  //   · `dbg_req_i`        —— 外部调试请求桩（pad / 平台）；
  //   · `dbg_halt_req_i`   —— DM 的 o_hart_halt_req（电平保持到采信）；
  //   · `dbg_resethaltreq_i` —— DM 的 o_hart_resethaltreq（同样要求进调试）。
  // 只接 `dbg_req_g` 时 `haltreq` 唤不醒 WFI（休眠核会无视 DM 的 halt 请求）。
  // 三者都过 `dbg_sec_en`：鉴权失败时调试请求本就被吞掉，不得唤醒。
  assign dbg_wake_req       = dbg_req_g | dbg_halt_req_g | dbg_resethaltreq_g;
  assign dbg_reg_deny       = dbg_reg_vld_i & ~dbg_sec_en;
  assign dbg_pb_deny        = dbg_pb_vld_i  & ~dbg_sec_en;

  // mzoneid(0x7F5) 写镜像：retire 提交与 DM 的 CSR 写共用 `csr_commit_*`。
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) zoneid_q <= 4'd0;
    else if (csr_commit_valid && (csr_commit_addr == 12'h7F5) &&
             (csr_commit_op != CSR_NOP))
      zoneid_q <= csr_commit_wdata[3:0];
  end

  // ---- PB 区间判定（PB_BASE..PB_BASE+63 同 64 B 行）----------------------
  // 只比较 64 B 行地址高段（PB_BASE..PB_BASE+63）；参数只取高位避免"低位未用"告警
  function automatic logic f_dbg_in_pb(input logic [VA_W-7:0] pc_hi);
    f_dbg_in_pb = (pc_hi == PB_BASE[VA_W-1:6]);
  endfunction

  // ---- 退役侧的注入指令事件 ----------------------------------------------
  always_comb begin
    dbg_in_pb_retire = 1'b0;
    for (int l = 0; l < CORE_WIDTH; l++)
      if (ret_valid[l] && (l < int'(ret_num)) && f_dbg_in_pb(ret_entry[l].pc[VA_W-1:6]))
        dbg_in_pb_retire = 1'b1;
  end
  // 只在**调试态**（已 halt 或正在 halt）才把"PB 地址区间里的异常"认成注入事件：
  // 正常执行（RUN）里即使程序恰好跑在 0x1F00_00xx，也必须走正常 trap 入口。
  assign dbg_in_pb_exc    = (dbg_state_q != DBG_RUN) && retire_exc_valid &&
                            f_dbg_in_pb(retire_exc_epc[VA_W-1:6]) &&
                            (retire_exc_cause != 5'(EXC_BREAKPOINT));
  assign dbg_in_pb_ebreak = (dbg_state_q != DBG_RUN) && retire_exc_valid &&
                            f_dbg_in_pb(retire_exc_epc[VA_W-1:6]) &&
                            (retire_exc_cause == 5'(EXC_BREAKPOINT));

  // ---- 采信条件 ----------------------------------------------------------
  logic dbg_w1_quiet;
  assign dbg_w1_quiet = !(retire_exc_valid | retire_intr_valid | retire_xret_valid |
                          retire_csr_flush_valid | retire_sfence_valid |
                          retire_fence_i_valid);


  // ---- mcontrol 触发器（SYS-01）：退休边界匹配 → 调试/断点动作 --------------
  //   tdata 捕获口与 u_csr 的提交口同形：tselect 选中单元的 tdata1/2/3 写各自
  //   捕获（引擎按单元索引吸收）；调试抽象访问（dbg_csr_probe）同形可捕获。
  always_comb begin
    dbg_tdata1_wr = 1'b0;
    dbg_tdata2_wr = 1'b0;
    dbg_tsel      = 4'd0;
    dbg_tdata1    = 64'd0;
    dbg_tdata2    = 64'd0;
    if (csr_commit_valid && (csr_commit_op != CSR_NOP)) begin
      unique case (csr_commit_addr)
        CSR_TSELECT:  dbg_tsel = 4'(csr_commit_wdata[4:0] & 5'h1F);
        CSR_TDATA1: begin
          if (u_csr.tselect_q[4:0] < 5'd4) begin
            dbg_tdata1_wr = 1'b1;
            dbg_tsel      = 4'(u_csr.tselect_q[4:0]);
            dbg_tdata1    = csr_commit_wdata;
          end
        end
        CSR_TDATA2: begin
          if (u_csr.tselect_q[4:0] < 5'd4) begin
            dbg_tdata2_wr = 1'b1;
            dbg_tsel      = 4'(u_csr.tselect_q[4:0]);
            dbg_tdata2    = csr_commit_wdata;
          end
        end
        default: ;
      endcase
    end
  end

  // 退休边界的最老 lane 即被匹配项（与中断采信点同口径）
  always_comb begin
    dbg_trig_pc    = {{(64-VA_W){1'b0}}, ret_entry[0].pc};
    dbg_trig_load  = ret_entry[0].is_load;
    dbg_trig_store = ret_entry[0].is_store;
  end
  logic [3:0] dbg_trig_hit_idx;
  openpif_trigger u_trigger (
      .clk           (clk_i),
      .rst_n         (rst_n),
      .i_valid       (retire_commit_valid),
      .i_pc          (dbg_trig_pc[VA_W-1:0]),
      .i_is_load     (dbg_trig_load),
      .i_is_store    (dbg_trig_store),
      .i_dbg_mode    (dbg_mode_q),
      .i_mmode       ((trap_prv == 2'b11) && !dbg_mode_q),
      .i_tdata1_wr   (dbg_tdata1_wr),
      .i_tdata2_wr   (dbg_tdata2_wr),
      .i_tsel        (dbg_tsel),
      .i_tdata1      (dbg_tdata1),
      .i_tdata2      (dbg_tdata2),
      .o_trigger_dbg (dbg_trig_dbg),
      .o_trigger_bp  (dbg_trig_bp),
      .o_hit         (/*o_hit*/),
      .o_hit_idx     (dbg_trig_hit_idx)
  );


  // ebreak 进调试：退役侧 breakpoint + 当前特权下 ebreakm/s/u=1，且不在 PB 区间
  assign dbg_ebreak_entry = retire_exc_valid &&
                            (retire_exc_cause == 5'(EXC_BREAKPOINT)) &&
                            csr_dbg_ebreak_en && (dbg_state_q == DBG_RUN) &&
                            !f_dbg_in_pb(retire_exc_epc[VA_W-1:6]);
  // 单步完成：STEP1 期间的首个退休事件（异常也算"这条没完成"，dpc 停在原地）
  assign dbg_step_halt = (dbg_state_q == DBG_STEP1) &&
                         ((retire_commit_num != '0) || retire_exc_valid);
  // haltreq / resethaltreq：退休边界（或空机器）
  assign dbg_halt_take = (dbg_state_q == DBG_RUN) && !dbg_ebreak_entry &&
                         dbg_w1_quiet &&
                         (dbg_halt_req_g ||
                          (dbg_resethaltreq_g && !dbg_resethalt_taken_q)) &&
                         ((retire_commit_num != '0) || (rob_count == 9'd0));

  assign dbg_entry = dbg_ebreak_entry | dbg_halt_take | dbg_step_halt |
                     dbg_trig_dbg;
  assign dbg_entry_cause = dbg_ebreak_entry    ? DBG_CAUSE_EBREAK :
                           dbg_step_halt       ? DBG_CAUSE_STEP  :
                           (dbg_resethaltreq_g && !dbg_resethalt_taken_q)
                                              ? DBG_CAUSE_RESETHALT
                                              : dbg_trig_dbg     ? DBG_CAUSE_TRIGGER
                                                                 : DBG_CAUSE_HALTREQ;
  // ebreak 的"下一条"= ebreak PC + 指令长度（C.EBREAK 是 2 B）
  always_comb begin
    dbg_ebreak_next_pc = retire_exc_epc +
                         ((ret_entry[exc_lane].inst[1:0] == 2'b11) ? VA_W'(4) : VA_W'(2));
  end
  assign dbg_entry_pc = dbg_ebreak_entry ? dbg_ebreak_next_pc : ret_next_pc;

  // ---- 调试重定向广播（全截断；与异常/中断同槽，debug 优先）---------------
  assign dbg_resume_go = (dbg_state_q == DBG_HALTED) && dbg_resume_req_g &&
                         !dbg_acc_q && !dbg_dm_win_q && !dbg_seq_act_q;
  assign dbg_pb_squash = (dbg_state_q == DBG_HALTED) &&
                         (dbg_in_pb_ebreak || dbg_in_pb_exc);
  assign dbg_redir_req = dbg_entry | dbg_resume_go | dbg_pb_squash;
  assign dbg_redir_pc  = (dbg_state_q == DBG_HALTED) ? csr_dbg_dpc[VA_W-1:0]
                                                      : dbg_entry_pc;
  // kind=FULL 的基准 tag = 最后一条已提交项（下游按"比它年轻"清窗）
  assign dbg_redir_tag = rob_head_ext[7:0] + 8'(retire_commit_num) - 8'd1;

  // ---- 状态机 ------------------------------------------------------------
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      dbg_state_q           <= DBG_RUN;
      dbg_mode_q            <= 1'b0;
      dbg_resethalt_taken_q <= 1'b0;
    end else begin
      if (dbg_entry && (dbg_entry_cause == DBG_CAUSE_RESETHALT))
        dbg_resethalt_taken_q <= 1'b1;
      case (dbg_state_q)
        DBG_RUN: begin
          if (dbg_entry) begin
            dbg_state_q <= DBG_DRAIN;
            dbg_mode_q  <= 1'b1;
          end
        end
        DBG_DRAIN:  dbg_state_q <= DBG_HALTED;
        DBG_HALTED: begin
          if (dbg_resume_go) begin
            dbg_state_q <= DBG_RESUME;
            dbg_mode_q  <= 1'b0;
          end
        end
        // step 判定：`dbg_step_i` 是 DM 的 `o_hart_step`（= 本核 dcsr.step 回环），
        // 与本地 `csr_dbg_step` 同源；取或以免集成方漏接回环
        DBG_RESUME: dbg_state_q <= (dbg_step_g | csr_dbg_step) ? DBG_STEP0 : DBG_RUN;
        DBG_STEP0:  if (ren_acc_num != '0) dbg_state_q <= DBG_STEP1;
        DBG_STEP1: begin
          if (dbg_step_halt) begin
            dbg_state_q <= DBG_DRAIN;
            dbg_mode_q  <= 1'b1;
          end
        end
        default: dbg_state_q <= DBG_RUN;
      endcase
    end
  end

  // ---- 前端 / rename 冻结 ------------------------------------------------
  assign dbg_front_stop = (dbg_state_q == DBG_DRAIN) || (dbg_state_q == DBG_HALTED) ||
                          (dbg_state_q == DBG_RESUME) || (dbg_state_q == DBG_STEP1);
  // fetch：不拿 FTQ id（`f1_hold`）、ibuf 不弹（acc_num=0 → I-19 口径）
  assign ftq_alloc_valid_fe = ftq_alloc_valid & ~dbg_front_stop;
  assign ftq_alloc_ready_fe = ftq_alloc_ready & ~dbg_front_stop;
  assign dbg_dec_ready_fe   = dec_ready & ~dbg_front_stop;
  assign dbg_acc_num_fe     = dbg_front_stop ? '0 : ren_acc_num;
  // rename：冻结期不收新 lane（含单步的"只放 1 条"）
  always_comb begin
    unique case (dbg_state_q)
      DBG_STEP0:  du_valid_eff = du_valid & {{(CORE_WIDTH-1){1'b0}}, 1'b1};
      DBG_HALTED: du_valid_eff = du_valid;   // 注入条目（正常流已被 u_dbg_pb 冻结）
      DBG_RUN:    du_valid_eff = du_valid;
      default:    du_valid_eff = '0;         // DRAIN/RESUME/STEP1
    endcase
  end

  // ---- 单步期间屏蔽中断（dcsr.stepie=0 时；spec/debug.md §5.2）-------------
  assign dbg_irq_mask = ((dbg_state_q == DBG_STEP0) || (dbg_state_q == DBG_STEP1)) &&
                        !csr_dbg_stepie;

  // ---- hart 状态导出 -----------------------------------------------------
  assign dbg_halted_o     = dbg_mode_q;
  assign dbg_mode_o       = dbg_mode_q;
  assign dbg_halt_cause_o = {1'b0, csr_dbg_dcsr[8:6]};
  assign dbg_dpc_o        = csr_dbg_dpc;
  assign dbg_dcsr_prv_o   = csr_dbg_prv;
  assign dbg_dcsr_step_o  = csr_dbg_step;

  // =====================================================================
  // 15b.1 抽象寄存器访问（DM 的 o_hart_reg_*）
  //   CSR：读走 u_csr 的组合读口（valid=1/op=NOP，无副作用），写走同一提交口
  //        （op=CSR_RW，与退休级同形），1 拍后回 rsp。
  //   GPR 读：PB 注入 `csrw dscratch0, xN`（1 条），退休后从 dscratch0 读回。
  //   GPR 写：PB 注入 lui/addi（32 bit 可符号扩展时 2 条）或 9 条 64 bit 构造
  //           （见 f_* 序列），由**真实流水执行后退休**（RAT/PRF 一致）。
  //   不新增 PRF/RAT 读口（§7.5 E 的口径修正：读走 scratch，写走注入）。
  //   dscratch0 在 GPR 读后、dscratch1 在 64 bit GPR 写后被覆盖 —— 两者都是
  //   hartinfo.nscratch=2 声明的调试器 scratch；调试器在抽象 GPR 访问期间不得
  //   依赖它们的值。
  // =====================================================================
  // ---- 按 aarsize 符号扩展（Debug 0.13.2 §4.1：小于 XLEN 的写值先符号扩展）
  always_comb begin
    unique case (dbg_reg_size_i)
      2'd0:    dbg_wdata_ext = {{56{dbg_reg_wdata_i[7]}},  dbg_reg_wdata_i[7:0]};
      2'd1:    dbg_wdata_ext = {{48{dbg_reg_wdata_i[15]}}, dbg_reg_wdata_i[15:0]};
      2'd2:    dbg_wdata_ext = {{32{dbg_reg_wdata_i[31]}}, dbg_reg_wdata_i[31:0]};
      default: dbg_wdata_ext = dbg_reg_wdata_i;
    endcase
  end

  function automatic logic [31:0] f_lui(input logic [4:0] rd, input logic [19:0] imm20);
    f_lui = {imm20, rd, 7'b0110111};
  endfunction
  function automatic logic [31:0] f_addi_rr(input logic [4:0] rd, input logic [11:0] imm12);
    f_addi_rr = {imm12, rd, 3'b000, rd, 7'b0010011};
  endfunction
  function automatic logic [31:0] f_slli32(input logic [4:0] rd);
    f_slli32 = {12'h020, rd, 3'b001, rd, 7'b0010011};
  endfunction
  function automatic logic [31:0] f_srli32(input logic [4:0] rd);
    f_srli32 = {12'h020, rd, 3'b101, rd, 7'b0010011};
  endfunction
  function automatic logic [31:0] f_csrrw_ds0(input logic [4:0] rs1);
    f_csrrw_ds0 = {CSR_DSCRATCH0, rs1, 3'b001, 5'd0, 7'b1110011};
  endfunction
  function automatic logic [31:0] f_csrrw_ds1(input logic [4:0] rs1);
    f_csrrw_ds1 = {CSR_DSCRATCH1, rs1, 3'b001, 5'd0, 7'b1110011};
  endfunction
  // csrrs x0, dscratch1, rs1：**只写** csr（ds1 = ds1 | rs1），不动 rd
  function automatic logic [31:0] f_csrrs_ds1_x0(input logic [4:0] rs1);
    f_csrrs_ds1_x0 = {CSR_DSCRATCH1, rs1, 3'b010, 5'd0, 7'b1110011};
  endfunction
  // csrrw rd, dscratch1, x0：rd 拿到 ds1 的旧值，csr 清 0
  function automatic logic [31:0] f_csrrw_ds1_rd(input logic [4:0] rd);
    f_csrrw_ds1_rd = {CSR_DSCRATCH1, 5'd0, 3'b001, rd, 7'b1110011};
  endfunction

  // lui/addi 立即数：hi20 = (imm32 + 0x800) >> 12（lo12 在 addi 里**按符号**参与
  // 加法，不减 0x800 会差 0x1000 —— 例如 lo12=0xFFB 时 lui 少了 1）。
  logic [19:0] dbg_li_hi_lo, dbg_li_hi_hi;
  logic [11:0] dbg_li_lo_lo, dbg_li_lo_hi;
  assign dbg_li_hi_lo = 20'((dbg_acc_wdata_q[31:0]  + 32'h0000_0800) >> 12);
  assign dbg_li_lo_lo = dbg_acc_wdata_q[11:0];
  assign dbg_li_hi_hi = 20'((dbg_acc_wdata_q[63:32] + 32'h0000_0800) >> 12);
  assign dbg_li_lo_hi = dbg_acc_wdata_q[43:32];

  // 序列构造：短路径 w[63:32]==sext(w[31]) ⇒ 2 条；否则 10 条（用 dscratch1 当暂存）
  assign dbg_seq_long_c = (dbg_acc_wdata_q[63:32] != {32{dbg_acc_wdata_q[31]}});
  always_comb begin
    dbg_seq_insn_c = 32'h0000_0013;
    if (!dbg_acc_wr_q) begin
      dbg_seq_insn_c = f_csrrw_ds0(dbg_acc_gpr_q);           // 读：csrw dscratch0, xN
    end else if (!dbg_seq_long_c) begin
      // 短路径（值 = sext32(w[31:0])）：lui + addi
      dbg_seq_insn_c = (dbg_seq_k_q == 4'd0)
                       ? f_lui(dbg_acc_gpr_q, dbg_li_hi_lo)
                       : f_addi_rr(dbg_acc_gpr_q, dbg_li_lo_lo);
    end else begin
      // 长路径（任意 64 bit，dscratch1 当暂存）：
      //   0 lui  hi(lo)     1 addi lo(lo)   2 slli 32        3 srli 32（zext lo）
      //   4 csrrw x0,ds1,rd 5 lui hi(hi)    6 addi lo(hi)    7 slli 32（hi<<32）
      //   8 csrrs x0,ds1,rd（ds1 = lo|hi<<32）  9 csrrw rd,ds1,x0（rd = 全值）
      unique case (dbg_seq_k_q)
        4'd0:    dbg_seq_insn_c = f_lui(dbg_acc_gpr_q, dbg_li_hi_lo);
        4'd1:    dbg_seq_insn_c = f_addi_rr(dbg_acc_gpr_q, dbg_li_lo_lo);
        4'd2:    dbg_seq_insn_c = f_slli32(dbg_acc_gpr_q);
        4'd3:    dbg_seq_insn_c = f_srli32(dbg_acc_gpr_q);
        4'd4:    dbg_seq_insn_c = f_csrrw_ds1(dbg_acc_gpr_q);
        4'd5:    dbg_seq_insn_c = f_lui(dbg_acc_gpr_q, dbg_li_hi_hi);
        4'd6:    dbg_seq_insn_c = f_addi_rr(dbg_acc_gpr_q, dbg_li_lo_hi);
        4'd7:    dbg_seq_insn_c = f_slli32(dbg_acc_gpr_q);
        4'd8:    dbg_seq_insn_c = f_csrrs_ds1_x0(dbg_acc_gpr_q);
        default: dbg_seq_insn_c = f_csrrw_ds1_rd(dbg_acc_gpr_q);
      endcase
    end
  end

  assign dbg_seq_open = (dbg_seq_ph_q == 4'd1);
  assign dbg_seq_send = (dbg_seq_ph_q == 4'd2);
  assign dbg_seq_end  = (dbg_seq_ph_q == 4'd4);
  assign dbg_seq_act_q = (dbg_seq_ph_q != 4'd0);
  assign dbg_csr_probe = dbg_reg_vld_g && dbg_reg_is_csr_i &&
                         (dbg_state_q == DBG_HALTED) && !dbg_acc_q;

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      dbg_acc_q       <= 1'b0;
      dbg_acc_wr_q    <= 1'b0;
      dbg_acc_gpr_q   <= 5'd0;
      dbg_acc_wdata_q <= 64'd0;
      dbg_rsp_vld_q   <= 1'b0;
      dbg_rsp_err_q   <= 1'b0;
      dbg_rsp_rdata_q <= 64'd0;
      dbg_seq_ph_q    <= 4'd0;
      dbg_seq_k_q     <= 4'd0;
      dbg_seq_n_q     <= 4'd0;
      dbg_seq_err_q   <= 1'b0;
      dbg_pb_err_d    <= 1'b0;
    end else begin
      dbg_rsp_vld_q <= 1'b0;
      dbg_pb_err_d  <= dbg_pb_err;
      if (!dbg_mode_q) begin
        // 离开调试：清在飞状态（DM 侧的 busy 由超时/复位收敛）
        dbg_acc_q    <= 1'b0;
        dbg_seq_ph_q <= 4'd0;
      end else if (dbg_reg_vld_g && (dbg_state_q == DBG_HALTED) && !dbg_acc_q) begin
        // ---- 受理一条抽象访问 ------------------------------------------
        dbg_acc_wr_q    <= dbg_reg_wr_i;
        dbg_acc_gpr_q   <= dbg_reg_addr_i[4:0];
        dbg_acc_wdata_q <= dbg_wdata_ext;
        dbg_seq_err_q   <= 1'b0;
        if (dbg_reg_is_csr_i) begin
          // CSR：本拍 combo 读/写已经发生（csr_commit_* mux），1 拍后回执
          dbg_rsp_vld_q   <= 1'b1;
          dbg_rsp_err_q   <= csr_illegal;
          dbg_rsp_rdata_q <= csr_rdata;
          dbg_acc_q       <= 1'b0;
        end else if (dbg_reg_addr_i[4:0] == 5'd0) begin
          // x0：读恒 0、写忽略（不需要注入）
          dbg_rsp_vld_q   <= 1'b1;
          dbg_rsp_err_q   <= 1'b0;
          dbg_rsp_rdata_q <= 64'd0;
          dbg_acc_q       <= 1'b0;
        end else begin
          dbg_acc_q    <= 1'b1;
          dbg_seq_ph_q <= 4'd1;      // OPEN
          dbg_seq_k_q  <= 4'd0;
          // 条数按**本拍输入**判（`dbg_acc_wdata_q` 同拍才锁存）
          dbg_seq_n_q  <= dbg_reg_wr_i
                          ? (((dbg_wdata_ext[63:32] != {32{dbg_wdata_ext[31]}})
                              ? 4'd10 : 4'd2))
                          : 4'd1;
        end
      end else begin
        case (dbg_seq_ph_q)
          4'd1: dbg_seq_ph_q <= 4'd2;                      // pb_start 本拍
          4'd2: if (dbg_pb_ack) dbg_seq_ph_q <= 4'd3;      // 已接收
          4'd3: begin
            if ((ret_num != '0) || retire_exc_valid) begin
              if (dbg_in_pb_exc) begin
                dbg_seq_err_q <= 1'b1;
                dbg_seq_ph_q  <= 4'd4;
              end else if ((dbg_seq_k_q + 4'd1) >= dbg_seq_n_q) begin
                dbg_seq_ph_q  <= 4'd4;
              end else begin
                dbg_seq_k_q   <= dbg_seq_k_q + 4'd1;
                dbg_seq_ph_q  <= 4'd1;
              end
            end
          end
          4'd4: dbg_seq_ph_q <= 4'd5;                      // pb_end 本拍
          4'd5: begin                                      // 回执
            dbg_rsp_vld_q   <= 1'b1;
            dbg_rsp_err_q   <= dbg_seq_err_q;
            dbg_rsp_rdata_q <= dbg_acc_wr_q ? 64'd0 : csr_dbg_dscratch0;
            dbg_acc_q       <= 1'b0;
            dbg_seq_ph_q    <= 4'd0;
          end
          default: dbg_seq_ph_q <= 4'd0;
        endcase
      end
    end
  end

  assign dbg_reg_rsp_vld_o = dbg_rsp_vld_q | dbg_reg_deny;
  assign dbg_reg_err_o     = dbg_rsp_err_q | dbg_reg_deny;
  assign dbg_reg_rdata_o   = dbg_rsp_rdata_q;

  // =====================================================================
  // 15b.2 PB/ITR 窗口接线（DM postexec 与核自发微序列复用同一注入级）
  // =====================================================================
  // 开窗判据是 `o_hart_pb_vld` 的**上升沿**（`dbg_pb_vld_d_q` 记上一拍），不是
  // "vld && 窗口未开"：DM 在 CMD_FIN 才把 `pb_vld_q` 清 0，done 之后它还会高 1 拍，
  // 用后者会立刻重开一个空窗口并把 `dbg_dm_win_q` 卡在 1（resume 被误挡）。
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) dbg_pb_vld_d_q <= 1'b0;
    else        dbg_pb_vld_d_q <= dbg_pb_vld_g;
  end
  assign dbg_dm_win_open = dbg_pb_vld_g && !dbg_pb_vld_d_q &&
                           (dbg_state_q == DBG_HALTED);
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      dbg_dm_win_q     <= 1'b0;
      dbg_dm_win_itr_q <= 1'b0;
    end else if (dbg_dm_win_open) begin
      dbg_dm_win_q     <= 1'b1;
      dbg_dm_win_itr_q <= dbg_pb_itr_i;
    end else if (dbg_pb_done || dbg_pb_err || dbg_pb_err_d || !dbg_mode_q) begin
      dbg_dm_win_q     <= 1'b0;
      dbg_dm_win_itr_q <= 1'b0;
    end
  end

  assign dbg_pb_start = dbg_dm_win_open | dbg_seq_open;
  assign dbg_pb_itr   = dbg_pb_itr_g;
  assign dbg_pb_vld   = dbg_seq_send ? 1'b1 : dbg_pb_vld_g;
  assign dbg_pb_insn  = dbg_seq_send ? dbg_seq_insn_c : dbg_pb_insn_g;
  assign dbg_pb_addr  = dbg_seq_send
                        ? (PB_BASE[VA_W-1:0] + {{(VA_W-6){1'b0}}, dbg_seq_k_q, 2'b00})
                        : (PB_BASE[VA_W-1:0] + {{(VA_W-6){1'b0}}, dbg_pb_idx_raw, 2'b00});
  // 窗口结束：核序列收尾 / DM 窗口的 ebreak·ITR 退休 / 注入异常延后 1 拍关窗
  assign dbg_pb_end   = dbg_seq_end | dbg_pb_err_d |
                        (dbg_dm_win_q && (dbg_in_pb_ebreak ||
                                          (dbg_dm_win_itr_q && dbg_in_pb_retire)));
  // 注入指令异常 → `i_hart_pb_err`（DM 记 cmderr=3）；同拍**不**发 done，否则
  // DM 的 CMD_PB_WAIT 把 done 当成功（done 优先于 err）。
  assign dbg_pb_err   = (dbg_state_q == DBG_HALTED) && dbg_in_pb_exc &&
                        (dbg_dm_win_q || dbg_seq_act_q);

  // ---- 调试 CSR 口的 consumer（u_csr 的输出在此真正接上）-------------------
  //   csr_dbg_mprven / csr_dbg_mem_prv 暂无消费者（LSU 的调试访存特权口属后续
  //   接线：官方 debug 例在 M 态、satp=0，MPRV 语义不影响结果），进 unused 汇聚。


  // ---- flush_ctrl ---------------------------------------------------------
  logic                         fc_flush_valid;
  logic [1:0]                   fc_flush_kind;
  logic [7:0]                   fc_flush_tag;
  logic [BR_ID_W-1:0]           fc_flush_br_id;
  logic [2:0]                   fc_flush_src;
  logic                         fc_redirect_valid;
  logic [VA_W-1:0]              fc_redirect_pc;
  logic                         fc_fe_redirect_valid;
  logic [VA_W-1:0]              fc_fe_redirect_pc;
  logic [BR_ID_W-1:0]           fc_fe_redirect_br_id;
  logic [2:0]                   fc_fe_redirect_way;
  logic                         fc_fe_trap_redirect_valid;
  logic [VA_W-1:0]              fc_fe_trap_redirect_pc;
  logic                         fc_fe_fence_i_flush;
  logic                         fc_ren_flush_valid;
  logic [1:0]                   fc_ren_flush_kind;
  logic [7:0]                   fc_ren_flush_tag;
  logic                         fc_ren_br_resolve_valid;
  logic                         fc_ren_br_mispredict;
  logic [BR_ID_W-1:0]           fc_ren_br_resolve_id;
  logic                         fc_ren_flush_ext_valid;
  logic                         fc_issue_flush_valid;
  logic [7:0]                   fc_issue_flush_tag;
  logic                         fc_issue_redirect_valid;
  logic                         fc_exec_flush;
  logic [7:0]                   fc_exec_flush_tag;
  logic                         fc_lsu_flush_valid;
  logic [7:0]                   fc_lsu_flush_tag;
  logic                         fc_bpu_restore_valid;
  logic [BR_ID_W-1:0]           fc_bpu_restore_br_id;
  logic                         fc_bpu_trap_flush;
  logic                         fc_bpu_fence_i;
  logic                         fc_bpu_satp_wr;
  logic                         fc_mmu_sfence_valid;
  logic [VA_W-1:0]              fc_mmu_sfence_va;
  logic [15:0]                  fc_mmu_sfence_asid;
  logic                         fc_mmu_sfence_all;
  logic                         fc_mmu_satp_wr;

  // 非法 sfence.vma（`u_sfence.o_sfence_illegal`）在 flush_ctrl 的异常源与 u_trap
  // 的特权非法仲裁里都要用；stock DC 按序解析 SV，声明前置（驱动仍在 u_sfence）。
  logic                         sf_illegal;
  // 非法 xret（`u_trap.o_xret_illegal`，本次 trap 就是 mret/sret 的特权非法）：
  // 同样要抑制 retire 的 xret 源并改走异常源（I-218）。
  logic                         trap_xret_illegal;

  openpif_flush_ctrl u_flush_ctrl (
      .clk_i                  (clk_i),
      .rst_n                  (rst_n),
      // 调试重定向同拍不采信异常/中断（u_trap 侧同口径门控）：被清掉的指令在
      // resume 后重放，异常/中断不丢。
      // `sf_illegal`（非法 sfence.vma：U 态恒非法 / TVM=1 的 S 态）与
      // `trap_xret_illegal`（非法 mret/sret：模式非法 / TSR）也走 **异常源**：
      // 它们的唯一正确重定向是 trap 入口（`trap_vector` = mtvec/stvec，已含委托），
      // 而 retire 的 sfence/xret 源只会把前端重取到「该指令之后」/sepc·mepc。
      // tag = 最后一条已提交项（sfence/xret 都是 serializing ⇒ 组首）⇒ 扇出与 ROB
      // 异常完全一致；br_id 取 0（全截断走 am_rat 重建，不恢复非法 xret 的 checkpoint）。
      .exc_valid_i            ((retire_exc_valid || sf_illegal || trap_xret_illegal) &&
                               !dbg_redir_req),
      .exc_tag_i              (retire_exc_valid ? retire_exc_tag :
                               trap_xret_illegal ? retire_xret_tag : retire_sfence_tag),
      .exc_br_id_i            (retire_exc_valid ? retire_exc_br_id : '0),
      .exc_pc_i               (retire_exc_valid ? retire_exc_redirect_pc : trap_vector),
      .intr_valid_i           (retire_intr_valid && !dbg_redir_req),
      .intr_tag_i             (retire_intr_tag),
      .intr_pc_i              (retire_intr_redirect_pc),
      // 非法 xret 不执行、也不走 xret 源（那会把前端送到 sepc/mepc）；它的 trap 由
      // 上面的异常源承担（I-218）。
      .xret_valid_i           (retire_xret_valid && !trap_xret_illegal),
      .xret_tag_i             (retire_xret_tag),
      .xret_br_id_i           (retire_xret_br_id),
      .xret_pc_i              (retire_xret_redirect_pc),
      .csr_flush_valid_i      (retire_csr_flush_valid),
      .csr_flush_tag_i        (retire_csr_flush_tag),
      .csr_flush_satp_i       (retire_csr_flush_satp),
      .csr_flush_pc_i         (retire_csr_flush_pc),
      // 非法 sfence 不刷 TLB（ISA：非法指令无副作用），也不走 sfence 源
      // （否则 mmu_sfence 握手会为一个从未生效的 sfence 发失效）。
      .sfence_valid_i         (retire_sfence_valid && !sf_illegal),
      .sfence_tag_i           (retire_sfence_tag),
      .sfence_va_i            (retire_sfence_va),
      .sfence_asid_i          (retire_sfence_asid),
      .sfence_all_i           (retire_sfence_all),
      .sfence_pc_i            (retire_sfence_pc),
      .fence_i_valid_i        (retire_fence_i_valid),
      .fence_i_icmo_line_i    (retire_fence_i_icmo_line),
      .fence_i_tag_i          (retire_fence_i_tag),
      .fence_i_pc_i           (retire_fence_i_pc),
      .br_misp_valid_i        (exec_redirect_valid),
      .br_misp_tag_i          (exec_redirect_rob),
      .br_misp_br_id_i        (exec_redirect_br_id),
      .br_misp_pc_i           (exec_redirect_pc),
      .br_misp_way_i          (3'd0),
      .dbg_valid_i            (dbg_redir_req),
      .dbg_tag_i              (dbg_redir_tag),
      .dbg_pc_i               (dbg_redir_pc),
      .sfence_ready_i         (mmu_sfence_ready),
      .flush_valid_o          (fc_flush_valid),
      .flush_kind_o           (fc_flush_kind),
      .flush_tag_o            (fc_flush_tag),
      .flush_br_id_o          (fc_flush_br_id),
      .flush_src_o            (fc_flush_src),
      .w1_ack_o               (fc_w1_ack),
      .redirect_valid_o       (fc_redirect_valid),
      .redirect_pc_o          (fc_redirect_pc),
      .fe_redirect_valid_o    (fc_fe_redirect_valid),
      .fe_redirect_pc_o       (fc_fe_redirect_pc),
      .fe_redirect_br_id_o    (fc_fe_redirect_br_id),
      .fe_redirect_way_o      (fc_fe_redirect_way),
      .fe_trap_redirect_valid_o(fc_fe_trap_redirect_valid),
      .fe_trap_redirect_pc_o  (fc_fe_trap_redirect_pc),
      .fe_fence_i_flush_o     (fc_fe_fence_i_flush),
      .fe_fence_i_icmo_line_o (fc_fe_fence_i_icmo_line),
      .ren_flush_valid_o      (fc_ren_flush_valid),
      .ren_flush_kind_o       (fc_ren_flush_kind),
      .ren_flush_tag_o        (fc_ren_flush_tag),
      .ren_br_resolve_valid_o (fc_ren_br_resolve_valid),
      .ren_br_mispredict_o    (fc_ren_br_mispredict),
      .ren_br_resolve_id_o    (fc_ren_br_resolve_id),
      .ren_flush_ext_valid_o  (fc_ren_flush_ext_valid),
      .issue_flush_valid_o    (fc_issue_flush_valid),
      .issue_flush_tag_o      (fc_issue_flush_tag),
      .issue_redirect_valid_o (fc_issue_redirect_valid),
      .exec_flush_o           (fc_exec_flush),
      .exec_flush_tag_o       (fc_exec_flush_tag),
      .lsu_flush_valid_o      (fc_lsu_flush_valid),
      .lsu_flush_tag_o        (fc_lsu_flush_tag),
      .bpu_restore_valid_o    (fc_bpu_restore_valid),
      .bpu_restore_br_id_o    (fc_bpu_restore_br_id),
      .bpu_trap_flush_o       (fc_bpu_trap_flush),
      .bpu_fence_i_o          (fc_bpu_fence_i),
      .bpu_satp_wr_o          (fc_bpu_satp_wr),
      .mmu_sfence_valid_o     (fc_mmu_sfence_valid),
      .mmu_sfence_va_o        (fc_mmu_sfence_va),
      .mmu_sfence_asid_o      (fc_mmu_sfence_asid),
      .mmu_sfence_all_o       (fc_mmu_sfence_all),
      .mmu_satp_wr_o          (fc_mmu_satp_wr)
  );

  assign fe_redirect_valid      = fc_fe_redirect_valid;
  assign fe_redirect_pc         = fc_fe_redirect_pc;
  assign fe_redirect_br_id      = fc_fe_redirect_br_id;
  assign fe_redirect_way        = fc_fe_redirect_way;
  assign fe_trap_redirect_valid = fc_fe_trap_redirect_valid;
  assign fe_trap_redirect_pc    = fc_fe_trap_redirect_pc;
  assign fe_fence_i_flush       = fc_fe_fence_i_flush;
  assign fe_fence_i_icmo_line   = fc_fe_fence_i_icmo_line;

  assign ren_br_resolve_valid = fc_ren_br_resolve_valid;
  assign ren_br_mispredict    = fc_ren_br_mispredict;
  assign ren_br_resolve_id    = fc_ren_br_resolve_id;
  assign ren_flush_ext_valid  = fc_ren_flush_ext_valid;
  // I-180：广播 pc = 本次 flush 后的下一条 PC（kind=01 是分支目标，kind=10 是
  // trap/xret/CSR/sfence 的重取点）；ROB 只在"该边界仍是最老未退休指令"时采信它。
  assign ren_flush_pc         = fc_redirect_pc;
  assign flush_tag            = fc_flush_tag;

  assign issue_flush_valid    = fc_issue_flush_valid;
  assign issue_flush_tag      = fc_issue_flush_tag;
  assign issue_redirect_valid = fc_issue_redirect_valid;

  assign exec_flush     = fc_exec_flush;
  assign exec_flush_tag = fc_exec_flush_tag;
  assign lsu_flush_valid = fc_lsu_flush_valid;
  assign lsu_flush_tag   = fc_lsu_flush_tag;
  assign lsu_flush_kind  = fc_flush_kind;   // I-171：LR 保留位只被架构事件清除

  // ---- BPU checkpoint 恢复（I-06）----------------------------------------
  // 恢复口的 br_id 有两个带 checkpoint 的源（同拍互斥）：
  //   1) E1 mispredict：由**前端重定向通道**携带（`fe_bpu_redirect_*`，与 PC 同拍
  //      送到 fetch_top，再由 fetch_top 原样送回 BPU）。br_id 是 rename 分配、
  //      架构路径上该分支的 checkpoint。
  //   2) W1 xret：fetch 侧走 `trap_redirect`（不带 checkpoint），其 GHR/RAS 回滚
  //      仍由 flush_ctrl 广播给出（`fc_bpu_restore_*`，br_id = xret 项的 checkpoint）。
  // trap/中断/csr/sfence 的重定向**不**回滚历史（bpu_trap_flush / satp 专口负责），
  // 因此当 `fe_redirect_valid=0`（重定向不带分支 checkpoint）时恢复口保持原值。
  logic bpu_restore_fetch_misp;
  assign bpu_restore_fetch_misp = fe_bpu_redirect & fe_redirect_valid;
  assign bpu_restore_valid = bpu_restore_fetch_misp |
                             (fc_bpu_restore_valid & ~fe_redirect_valid);
  assign bpu_restore_br_id = bpu_restore_fetch_misp ? fe_bpu_redirect_br_id
                                                    : fc_bpu_restore_br_id;
  assign bpu_trap_flush    = fc_bpu_trap_flush;
  assign bpu_fence_i       = fc_bpu_fence_i;
  assign bpu_satp_wr       = fc_bpu_satp_wr;
  assign fe_sfence_flush_raw = mmu_sfence_done | bpu_satp_wr;

  assign flush_valid = fc_flush_valid;

  // =========================================================================
  // 14. csr / trap / pmp / sfence / mmu
  // =========================================================================
  logic [63:0]                  csr_misa;
  logic [63:0]                  csr_mtvec;
  logic [63:0]                  csr_mepc;
  logic [63:0]                  csr_mcause;
  logic [63:0]                  csr_mtval;
  logic [63:0]                  csr_medeleg;
  logic [63:0]                  csr_mideleg;
  logic [63:0]                  csr_mie;
  logic [63:0]                  csr_mip;
  logic [63:0]                  csr_mcounteren;
  logic [63:0]                  csr_scounteren;
  logic [63:0]                  csr_satp;
  logic [63:0]                  csr_stvec;
  logic [63:0]                  csr_sepc;
  logic [63:0]                  csr_scause;
  logic [63:0]                  csr_stval;
  logic [63:0]                  csr_mcycle;
  logic [63:0]                  csr_minstret;
  logic [63:0]                  csr_mcountinhibit;
  logic                         csr_irq_pending;
  logic                         csr_lcofi;
  csr_state_t                   csr_state;
  csr_ill_e                     csr_ill_kind;
  // ---- PMP 准入（I-216）：三个消费点 = LSU 数据侧 / fetch_pipe 取指 / PTW 走查 --
  // PTW 拒绝汇合点（choke point）：PMP deny ∨ PMA 页表合法性 deny（PTW-PMA 门控）。
  // lint（guideline §9）：
  //   * `pma_attr_t` 只消费 `so`/`idempotent` 两位，其余位是同一份 base/mask/attr
  //     表的完整译码、不是缺陷；
  //   * `pma_ptw_mem` 的消费方（LSU 的 PTW probe 可缓存读分支）由另一线接入，
  //     本拍只导出结论。
  //   两者均按实例局部豁免，不改功能。
  /* verilator lint_off UNUSEDSIGNAL */
  pma_attr_t                    ptw_pma_attr;
  logic                         pma_ptw_mem;
  /* verilator lint_on UNUSEDSIGNAL */
  // 与 `rtl/lsu` 的 PTW 路由分流共用的两条结论（同一个 PMA 实例，避免二次译码）。
  logic                         pma_ptw_deny;
  logic [63:0]                  trap_tval_q;
  logic [63:0]                  csr_menvcfg;
  logic [VA_W-1:0]              trap_epc;
  logic [63:0]                  trap_vector64;

  assign trap_vector = trap_vector64[VA_W-1:0];

  // CSR 只有一个地址入口（i_commit_addr/valid/op）：retire 的真实提交优先；
  // 其余拍把 ex_sys 的只读读查询接到同一口（op=NOP：不产生写、无副作用），
  // o_rdata/o_csr_hit/o_illegal 直接回 ex_sys。WAIT(csr, 无独立读端口)。
  // 调试抽象访问（§7.5 E）插到同一口的最前面：读 = valid+op=NOP 的纯读探针
  // （`o_rdata`/`o_illegal` 同拍有效），写 = op=CSR_RW（与 W1 退休同形）。
  // 调试模式下流水已排空、且 DM 串行发命令 ⇒ 与 retire/exec 的提交不会同拍。
  assign csr_commit_valid = dbg_csr_probe | retire_csr_commit_valid | exec_csr_req;
  assign csr_commit_addr  = dbg_csr_probe ? dbg_reg_addr_i[11:0]
                          : retire_csr_commit_valid ? retire_csr_commit_addr
                                                    : exec_csr_req_addr;
  assign csr_commit_op    = dbg_csr_probe ? (dbg_reg_wr_i ? CSR_RW : CSR_NOP)
                          : retire_csr_commit_valid ? retire_csr_commit_op
                                                    : CSR_NOP;
  assign csr_commit_wdata = dbg_csr_probe ? dbg_reg_wdata_i : retire_csr_commit_wdata;
  assign csr_commit_rd_is_x0 = dbg_csr_probe ? 1'b0 : retire_csr_commit_rd_is_x0;

  // ---- PMU 事件汇聚 ------------------------------------------------------
  // 事件号/来源见 rtl/core/openpif_pmu_evt.sv 文件头与 spec/ip/pmu.md §4.4。
  // 该向量同时是 csr 的计数输入与芯片边界的观测口（TB/波形用）。
  logic [63:0] pmu_evt_pulse;

  openpif_pmu_evt u_pmu_evt (
      .clk_i          (clk_i),
      .rst_n          (rst_n),
      .l1i_miss_i     (l1i_req_valid),
      .fe_stall_i     (pmu_fe_stall),
      .fe_evt_valid_i (pmu_fe_evt_valid),
      .fe_evt_id_i    (pmu_fe_evt_id),
      .misaligned_i   (|exec_agu_misaligned),
      .bpu_evt_i      (bpu_pmu_evt),
      .lsu_ld_miss_i  (lsu_evt_ld_miss),
      .lsu_st_miss_i  (lsu_evt_st_miss),
      .lsu_stall_i    (lsu_blk | lsu_evt_mshr_full),
      .lsu_replay_i   (lsu_evt_replay),
      .iq_empty_i     (issue_iq_empty),
      .iq_nogrant_i   (|issue_empty),
      .lduse_i        (issue_lduse),
      .redirect_i     (exec_redirect_valid),
      .misp_redirect_i(fc_ren_br_mispredict),
      .evt_o          (pmu_evt_pulse)
  );

  assign o_pmu_evt_pulse = pmu_evt_pulse;

  // ---- fcsr.fflags 的 FPU 累积写口（I-143）--------------------------------
  // 语义：**提交（W1）时**按位或。`ret_entry[l].fflags` 是该 FP 指令写回时随
  // wb_pkt 带上来的硬件标志（wb_arb → ROB 的 fflags side-band），只有**提交**才
  // 允许进架构状态（精确异常：被 squash 的项不计）。同拍最多 6 条提交，而 CSR
  // 只有 5 bit 单口 ⇒ 先 OR 成一份（按位或可结合，顺序无关）。
  // `we` 只要本拍有提交就置位（无标志时 OR 进去的是 0，等价于不写）。
  logic       fp_flags_we;
  logic [4:0] fp_flags;
  always_comb begin
    fp_flags_we = 1'b0;
    fp_flags    = 5'd0;
    for (int l = 0; l < CORE_WIDTH; l++) begin
      if (ret_valid[l]) begin
        fp_flags_we = 1'b1;
        fp_flags    = fp_flags | ret_entry[l].fflags;
      end
    end
  end

  // ---- 调试模式 CSR 接线（§7.5 A.7 / B；状态量在 15b 声明）-----------------
  // `openpif_csr` 内已并入 `openpif_dbg_csr`（dcsr/dpc/dscratch0-1）：
  //   i_dbg_mode = halt FSM 的 Debug Mode；i_dbg_entry/pc/cause/prv = 进入调试那拍
  //   （写 dpc/dcsr.cause/dcsr.prv，不写 mepc/mcause/mtval）；11 个导出全部接上。
  // i_mstatus 是已有 mstatus 视图的旁路（片只用它派生 o_dbg_mem_prv），无组合环。

  // ---- mstatus.FS 的脏位置位源 ------------------------------------------
  // priv §3.1.6.6：FP 指令**执行**后 FS=Dirty。这里取 **FPU 的真实写回**，不取
  // `fpu_fs_dirty`：后者是「有 uop 进入执行」的 dispatch 级电平（见
  // `openpif_fpu_top` 文件头），错误路径上被 flush 取消的 FP 项也会把它拉高。
  // 直接送 CSR 会让 FS 永久停在 Dirty —— ACT `Sv_Sm_sv_mstatus_tvm_test-00`
  // 实测：架构路径上 **0 条 FP 指令退休**（retire trace 3722 条全为整数），
  // mstatus 却读回 0x8000_000a_0010_7800（FS=0b11, SD=1），期望
  // 0x0000_000a_0010_1800（FS=0b00）；失败点 0x8000_2008 的 `csrs mstatus`
  // 按 WMASK 回写旧读值，于是脏位一路带下去。
  // 覆盖面：FP 计算（fw0，lane6）、FPU 的整数目的结果（fcvt/fmv.x，lane5）、
  // FP load（fw1，lane7）。FP store 由 LSU 提交、不经 FPU 写回 ⇒ 本信号不含它
  // （原实现同样不含：FPU 只承接 fp 分区的计算类 uop）。
  // 与 wb_arb 同口径屏蔽当拍被 flush 的完成项；fpu_top 另有按 rob_tag 的 kill。
  assign fp_wb_dirty = (fpu_fp_wb_valid  && !wb8_flush_mask[6]) ||
                       (fpu_int_wb_valid && !wb8_flush_mask[5]) ||
                       (fpu_fp_wb1_valid && !wb8_flush_mask[7]);

  openpif_csr u_csr (
      .o_mcor_pulse      (csr_mcor_pulse),   // → BPU 的 BHT/BTB/IBP 清表（I-118）
      .clk               (clk_i),
      .rst_n             (rst_n),
      // D-RVV-01：向量 CSR 的写由 u_vec_ctrl 接收（vec_csr_we），不回 CSR 文件；
      //   读探针仍进本口（靠 i_ext_hit/i_ext_rdata 认领）。
      .i_commit_valid    (csr_commit_valid & ~vec_csr_we),
      .i_commit_addr     (csr_commit_addr),
      .i_commit_op       (csr_commit_op),
      .i_commit_wdata    (csr_commit_wdata),
      .i_commit_rd_is_x0 (csr_commit_rd_is_x0),
      .i_prv             (trap_prv),
      .i_hart_id         (hartid_i),
      // 调试模式（halt FSM 驱动）：进入那拍写 dcsr.cause/prv 与 dpc（"下一条指令"）
      .i_dbg_mode        (dbg_mode_q),
      .i_dbg_entry       (dbg_entry),
      .i_dbg_entry_cause (dbg_entry_cause),
      .i_dbg_entry_pc    (dbg_entry_pc),
      .i_dbg_entry_prv   (trap_prv),
      .i_mstatus         (csr_mstatus),
      .i_ext_hit         (csr_ext_hit),
      .i_ext_rdata       (csr_ext_rdata),
      .i_ext_illegal     (csr_ext_illegal),
      .i_trap_valid      (trap_valid),
      .i_trap_intr       (trap_intr),
      .i_trap_to_s       (trap_to_s),
      .i_trap_cause      (trap_cause),
      .i_trap_tval       (trap_tval),
      // I-206 取指侧：分支跳到非 canonical 目标时，参考模型把 fault 归到**目标取指**
      //   ⇒ mepc/sepc = 该 64 位目标（= mtval），而不是跳转指令的 PC。其余异常/中断
      //   仍按指令 PC 符号扩展（高半区 canonical VA 才行正确）。
      .i_trap_pc         ((retire_exc_valid && retire_exc_epc_v)
                          ? {retire_exc_tval_hi, retire_exc_tval}
                          : {{(64-VA_W){trap_epc[VA_W-1]}}, trap_epc}),
      .i_xret_valid      (retire_xret_valid),
      .i_xret_sret       (retire_xret_sret),
      // I-581（G5，本轮定位）：MCIP 必须落在 **mip[16]**。旧写法
      //   `{{16{1'b0}}, ecc_mcip}` 是 17 bit 拼接 ⇒ `ecc_mcip` 落在 **bit0**
      //   （= USIP），于是「ECC fatal 上报成功但 mip[16] 永远不 pending」，
      //   `m5_ecc` 的 fail_a1 就是它（MCER 侧记录正常）。
      .i_irq_src         (irq_src_i | {ecc_mcip, 16'd0}),
      .i_mtime           (mtime_i),
      .i_evt_pulse       (pmu_evt_pulse),
      .i_retire_valid    (retire_instret_valid),
      .i_retire_num      (retire_instret_num),
      // PMU Start/End 区间比较用：本组最后一条已提交项的 PC（ret_num-1 lane）
      .i_retire_pc        (ret_num != 0 ? ret_entry[ret_num - 1].pc : ret_entry[0].pc),
      // dcsr.stopcount：**仅在 Debug Mode 内**停计数（退出调试后恢复，符合
      // Debug 0.13.2 "stop counting while in debug mode" 的口径）
      .i_pmu_stop        (csr_dbg_stopcount & dbg_mode_q),
      // mstatus.FS=Dirty：由 FPU **真实写回**置位（见 fp_wb_dirty 注释），
      // 不用 dispatch 级 `fpu_fs_dirty`（错误路径会误置脏）。
      .i_fp_dirty        (fp_wb_dirty),
      // mstatus.VS=Dirty（S1）：vset 族执行脉冲（u_vec_ctrl.o_state_dirty）。
      //   S2 落地向量写回后此处并入 VR 写脉冲（rvv.md 附录 A-4）。
      .i_vec_dirty       (vec_set_dirty | vu_vr_dirty),
      // I-143：FPU 异常标志累积（提交时按位或）+ fcsr 家族视图
      .i_fp_flags_we     (fp_flags_we),
      .i_fp_flags        (fp_flags),
      .o_rdata           (csr_rdata),
      .o_csr_hit         (csr_hit),
      .o_illegal         (csr_illegal),
      .o_ill_kind        (csr_ill_kind),
      // 调试状态导出（phase 2 未接线：进 unused 汇聚）
      .o_dcsr            (csr_dbg_dcsr),
      .o_dpc             (csr_dbg_dpc),
      .o_dscratch0       (csr_dbg_dscratch0),
      .o_dscratch1       (csr_dbg_dscratch1),
      .o_ebreak_en       (csr_dbg_ebreak_en),
      .o_dbg_prv         (csr_dbg_prv),
      .o_dbg_step        (csr_dbg_step),
      .o_dbg_stepie      (csr_dbg_stepie),
      .o_dbg_stopcount   (csr_dbg_stopcount),
      .o_dbg_mprven      (csr_dbg_mprven),
      .o_dbg_mem_prv     (csr_dbg_mem_prv),
      .o_state           (csr_state),
      .o_mstatus         (csr_mstatus),
      .o_misa            (csr_misa),
      .o_mtvec           (csr_mtvec),
      .o_mepc            (csr_mepc),
      .o_mcause          (csr_mcause),
      .o_mtval           (csr_mtval),
      .o_medeleg         (csr_medeleg),
      .o_mideleg         (csr_mideleg),
      .o_mie             (csr_mie),
      .o_mip             (csr_mip),
      .o_mcounteren      (csr_mcounteren),
      .o_scounteren      (csr_scounteren),
      .o_menvcfg         (csr_menvcfg),
      .o_satp            (csr_satp),
      .o_mxstatus        (csr_mxstatus),
      .o_mcper_sper      (csr_mcper_sper),
      .o_mhint           (csr_mhint),
      .o_stvec           (csr_stvec),
      .o_sepc            (csr_sepc),
      .o_scause          (csr_scause),
      .o_stval           (csr_stval),
      .o_mcycle          (csr_mcycle),
      .o_minstret        (csr_minstret),
      .o_mcountinhibit   (csr_mcountinhibit),
      // I-143：fcsr 家族视图（fflags[4:0] / frm[2:0]）
      .o_fflags          (csr_fflags),
      .o_frm             (csr_frm),
      .o_fxcr_bp16       (csr_fxcr_bp16),
      .o_irq_valid       (csr_irq_valid),
      .o_irq_code        (csr_irq_code),
      .o_irq_to_s        (csr_irq_to_s),
      .o_irq_pending     (csr_irq_pending),
      .o_lcofi           (csr_lcofi)
  );

  openpif_trap u_trap (
      .clk           (clk_i),
      .rst_n         (rst_n),
      // 调试路径优先：进入调试/调试中异常时**不**走 trap 入口（不写 mepc/mcause/
      // mtval、不改 prv）——被清掉的指令在 resume 后重放，异常不丢（见 15b 的口径）。
      .i_exc_valid   (retire_exc_valid && !dbg_redir_req && !dbg_in_pb_exc),
      .i_exc_cause   (retire_exc_cause),
      // I-206：tval 通路是 64 位，执行侧只有 VA_W 位 ⇒ 必须**符号扩展**
      // （零扩展会把高半区 canonical VA 的 mtval/stval 显示成 0x0000_007F_..）。
      // I-206 P3：高位来自异常包（分支非 canonical 目标是精确值，其余产生者已按
      // 符号扩展填充），因此这里是**直通拼接**而不是本地符号扩展。
      .i_exc_tval    ({retire_exc_tval_hi, retire_exc_tval}),
      .i_exc_pc      (retire_exc_epc),
      .i_next_pc     (ret_next_pc),
      .i_ecall_exec  (retire_exc_valid &&
                      ((retire_exc_cause == 5'd8) || (retire_exc_cause == 5'd9) ||
                       (retire_exc_cause == 5'd11))),
      // ebreak：进调试（dbg_ebreak_entry）或 PB 窗口结束时不进 trap 入口；
      // 其它情况（ebreakm=0）仍走 breakpoint 异常。
      .i_ebreak_exec (retire_exc_valid && (retire_exc_cause == 5'd3) &&
                      !dbg_redir_req && !dbg_in_pb_exc),
      .i_mret_exec   (retire_xret_valid && !retire_xret_sret),
      .i_sret_exec   (retire_xret_valid &&  retire_xret_sret),
      .i_wfi_exec    (retire_wfi_commit),  // SYS-10：**已提交**的 wfi → wfi_q/sleep
      //   注意：这里必须是 retire 的提交脉冲，不能接 `exec_wfi`（E1 推测完成）——
      //   错误路径上的 wfi 也会拉高 E1 脉冲，那会让核在从未执行 wfi 的情况下睡眠。
      // sfence.vma 的特权非法（U 态恒非法 / TVM=1 时 S 态非法）：`u_sfence` 已按
      // 同一谓词拒绝请求、不刷 TLB，这里只把结论并进 W1 特权非法 trap，
      // cause=2、mtval=指令码（epc 取 ROB head PC，sfence 是 serializing ⇒ 组首）。
      .i_sfence_illegal (sf_illegal),
      .i_inst        (ret_entry[0].inst),
      // I-180：中断的**采信点**必须是退休边界（= retire 的 `intr_valid_o`，它同时是
      // flush_ctrl 的中断源）。此前接的是 `csr_irq_valid`（mip&mie&使能的电平），
      // 于是 trap 入口可以在**任意拍**写 mepc/mcause：那一拍的 `ret_next_pc` 可能指向
      // 正在被全截断的错路径项，或早于本拍退休组，`mret` 之后就从错 PC 重放。
      // 异常路径本来就是 retire 同步的（`i_exc_valid` = `retire_exc_valid`），
      // 中断改成同口径后，trap 入口与 flush 源同拍、epc 与截断点一致。
      .i_irq_valid   (retire_intr_valid && !dbg_redir_req),
      .i_irq_to_s    (csr_irq_to_s),
      .i_irq_code    (csr_irq_code),
      .i_irq_pending (csr_irq_pending),
      .i_dbg_req     (dbg_wake_req),   // SYS-10：debug request / haltreq / resethaltreq 均唤醒
      .i_mstatus     (csr_mstatus),
      .i_mtvec       (csr_mtvec),
      .i_stvec       (csr_stvec),
      .i_mepc        (csr_mepc),
      .i_sepc        (csr_sepc),
      .i_medeleg     (csr_medeleg),
      .o_prv         (trap_prv),
      .o_trap_valid  (trap_valid),
      .o_trap_intr   (trap_intr),
      .o_trap_to_s   (trap_to_s),
      .o_trap_cause  (trap_cause),
      .o_trap_tval   (trap_tval),
      .o_trap_epc    (trap_epc),
      .o_trap_vector (trap_vector64),
      .o_trap_flush  (trap_flush),
      .o_xret_valid  (trap_xret_valid),
      .o_xret_sret   (trap_xret_sret),
      .o_xret_pc     (trap_xret_pc),
      .o_priv_illegal(trap_priv_illegal),
      .o_xret_illegal(trap_xret_illegal),
      .o_wfi_state   (trap_wfi_state),
      .o_sleep       (trap_sleep)
  );

  assign trap_tval_q = '0;

  // PMP / sysmap 的 CSR 口也吃 ex_sys 的 E1 读查询（`exec_csr_req`，we=0）。
  // 它们的 `o_csr_hit/o_csr_illegal` 是纯地址/特权判决（`valid && ...` 才算非法），
  // 不带 NOP 探针的写副作用。若不接，`pmpaddr*`/`pmpcfg*` 在 E1 探针上
  // `i_csr_hit=0` ⇒ 被判"未实现"⇒ 每次写 PMP 都误 trap（m4_mhartid 实测）。
  // 与 u_csr 同一条调试探针（pmpaddr*/pmpcfg*/0x7C8-0x7CF 的抽象访问要被认领，
  // `o_csr_hit/o_rdata` 在 u_csr 侧经 `csr_ext_*` 汇入，地址必须同源）。
  assign pmp_csr_valid = dbg_csr_probe | retire_csr_commit_valid | exec_csr_req;
  assign pmp_csr_addr  = dbg_csr_probe ? dbg_reg_addr_i[11:0]
                        : retire_csr_commit_valid ? retire_csr_commit_addr
                                                 : exec_csr_req_addr;
  assign pmp_csr_we    = dbg_csr_probe ? dbg_reg_wr_i
                        : (retire_csr_commit_valid && (retire_csr_commit_op != CSR_NOP));
  assign pmp_csr_wdata = dbg_csr_probe ? dbg_reg_wdata_i : retire_csr_commit_wdata;

  openpif_pmp #(
      .ENTRIES (PMP_ENTRIES)
  ) u_pmp (
      .clk         (clk_i),
      .rst_n       (rst_n),
      .i_csr_valid (pmp_csr_valid),
      .i_csr_addr  (pmp_csr_addr),
      .i_csr_we    (pmp_csr_we),
      .i_csr_wdata (pmp_csr_wdata),
      .i_prv       (trap_prv),
      .o_csr_rdata (pmp_csr_rdata),
      .o_csr_hit   (pmp_csr_hit),
      .o_csr_illegal(pmp_csr_illegal),
      // 数据侧：LSU 的 I1 候选（PA 来自 DTLB 翻译结果；宽度 = 原始访问宽度）
      .i_ld_req    (lsu_pmp_ld_chk_req),
      .i_ld_pa     (lsu_pmp_ld_chk_pa),
      .i_ld_nbytes (lsu_pmp_ld_chk_nbytes),
      .i_st_req    (lsu_pmp_st_chk_req),
      .i_st_pa     (lsu_pmp_st_chk_pa),
      .i_st_nbytes (lsu_pmp_st_chk_nbytes),
      // 取指侧：ITLB 响应拍的取指页 PA（宽度取 2 B：同 4 KiB 页内等价，最小区域
      //   4 KiB ⇒ 不会因 32 bit 取指在页尾跨页而误判 partial match）
      .i_if_req    (fe_pmp_if_chk_req),
      .i_if_pa     (fe_pmp_if_chk_pa),
      .i_if_nbytes (4'd2),
      // PTE 走查读：probe 地址（8 B 对齐，读 8 B；S 特权、只需 R）
      .i_ptw_req   (ptw_probe_req_valid),
      .i_ptw_pa    (ptw_probe_req_addr),
      .i_mprv      (csr_mstatus[17]),
      .i_mpp       (csr_mstatus[12:11]),
      .o_if_deny   (pmp_if_deny),
      .o_ld_deny   (pmp_ld_deny),
      .o_st_deny   (pmp_st_deny),
      .o_ptw_deny  (pmp_ptw_deny)
  );

  // ---- sysmap（8 段 PMA 属性表，M 态 CSR 0x7C8..0x7CF）------------------
  // 与 PMP 同一条 W1 提交口；地址空间不重叠，两个 claim 直接合并。
  openpif_sysmap u_sysmap (
      .clk_i         (clk_i),
      .rst_n_i       (rst_n),
      .i_csr_valid   (pmp_csr_valid),
      .i_csr_addr    (pmp_csr_addr),
      .i_csr_we      (pmp_csr_we),
      .i_csr_wdata   (pmp_csr_wdata),
      .i_prv         (trap_prv),
      .o_csr_rdata   (sysmap_csr_rdata),
      .o_csr_hit     (sysmap_csr_hit),
      .o_csr_illegal (sysmap_csr_illegal),
      .o_base        (sysmap_base),
      .o_mask        (sysmap_mask),
      .o_attr        (sysmap_attr),
      .o_wr          (sysmap_wr)
  );

  // ---- ECC 上报（I-551；spec/ecc.md §2–§4）--------------------------------
  //   认领 MCER2/SCER2/MSBEPA/MSBEPA2/MEICR/MEICR2；`MCER(0x7C8)` 仍归 sysmap
  //   段 0（I-248/I-540 冲突未解），本模块只内部维护其状态并驱动 MCIP。

  // I-582（B4′）：真实错误源开关。默认 0 ⇒ ECC 只由 MEICR 注错驱动（m5_ecc 口径，
  //   注错=上报侧合成事件，不碰数据通路）；置 1 ⇒ 并入真实源（L1D SEC-DED +
  //   L1I parity）。真实源对 `m5_ecc` 无影响（用例只做注入），对其它用例的 A/B
  //   证据见 reports/experiment/ecc-gc07-20261130.md。
  // 默认 0；A/B 时用 `QY_RTL_DEFINES="-DQY_ECC_USE_REAL_SRC"` 编译（run_core_rtl
  // 与 run_vendor_tb 都认这个环境变量，regress_legacy 会透传）。
`ifdef QY_ECC_USE_REAL_SRC
  localparam bit ECC_USE_REAL_SRC = 1'b1;
`else
  localparam bit ECC_USE_REAL_SRC = 1'b0;
`endif
  logic       ecc_l1_err_src;
  logic       ecc_l1_fatal_src;
  logic [2:0] ecc_l1_ramid_src;
  assign ecc_l1_err_src   = ECC_USE_REAL_SRC
                            ? (lsu_parity_err | mmu_parity_err | fe_cer_valid) : 1'b0;
  // 致命性只信 L1D（L1I 是奇偶：1 bit 以上不可检测 ⇒ 恒非致命，spec/ecc.md §5）
  assign ecc_l1_fatal_src = ECC_USE_REAL_SRC ? lsu_ecc_fatal : 1'b0;
  // RAMID：L1I 报 0/1（TAG/DATA），L1D 报 2/3 —— 取 L1D 侧（有细粒度时）
  assign ecc_l1_ramid_src = ECC_USE_REAL_SRC ? lsu_ecc_ramid : 3'd0;

  openpif_ecc_report u_ecc_report (
      .clk_i          (clk_i),
      .rst_n_i        (rst_n),
      .i_csr_valid    (pmp_csr_valid),
      .i_csr_we       (pmp_csr_we),
      .i_csr_addr     (pmp_csr_addr),
      .i_csr_wdata    (pmp_csr_wdata),
      .i_prv          (trap_prv),
      .o_csr_rdata    (ecc_csr_rdata),
      .o_csr_hit      (ecc_csr_hit),
      .o_csr_illegal  (ecc_csr_illegal),
      // L1 事件源（I-581）：**B 档默认只由 MEICR 注错驱动**（`ECC_USE_REAL_SRC=0`，
      //   ecc_report 内部合成事件）；开关置 1 时并入真实错误源（L1D 的 SEC-DED
      //   `parity_err` + 细粒度 `ecc_fatal/ramid`、L1I 的 `fe_cer_valid`）。
      //   真实源带 WAY/INDEX/PA 仍未导出（缺口 C 档），这里填 0。
      .i_l1_err       (ecc_l1_err_src),
      .i_l1_fatal     (ecc_l1_fatal_src),
      .i_l1_ramid     (ecc_l1_ramid_src),
      .i_l1_way       (3'd0),
      .i_l1_index     (17'd0),
      .i_l1_pa        ({PA_W{1'b0}}),
      // L2：`l2_evt_ecc_corr/uncorr` 已由 L2 给出（uncorr = 2 bit ⇒ ECC_FATAL）
      .i_l2_corr      (l2_evt_ecc_corr),
      .i_l2_fatal     (l2_evt_ecc_uncorr),
      .i_l2_ramid     (3'd0),
      .i_l2_way       (5'd0),
      .i_l2_index     (21'd0),
      .i_l2_pa        ({PA_W{1'b0}}),
      .o_mcip         (ecc_mcip),
      .o_l2_irq       (ecc_l2_irq),
      .o_inj_l1_en    (ecc_inj_l1_en),
      .o_inj_l1_fatal (ecc_inj_l1_fatal),
      .o_inj_l1_ramid (ecc_inj_l1_ramid),
      .o_inj_l2_en    (ecc_inj_l2_en),
      .o_inj_l2_fatal (ecc_inj_l2_fatal),
      .o_inj_l2_ramid (ecc_inj_l2_ramid)
  );

  // ---- D-RVV-01：向量配置单元（main 的 P1 切片，i_set_* 同拍出结果）-----------
  //   `ENABLE_RVV=0`（默认）时：`vec_csr_hit=0`、不接收写、状态恒复位值 ⇒ 既有行为逐位不变。
  openpif_vec_ctrl u_vec_ctrl (
      .clk              (clk_i),
      .rst_n            (rst_n),
      .i_set_valid      (vec_set_valid),
      .i_set_vtype      (vec_set_vtype),
      .i_set_avl        (vec_set_avl),
      .i_set_avl_vlmax  (vec_set_avl_vlmax),
      .i_set_rd_x0      (vec_set_rd_x0),
      .o_set_ready      (),
      .o_set_rd         (vec_set_rd),
      .o_set_wr_rd      (vec_set_wr_rd),
      .o_set_vill       (vec_set_vill),
      .o_state_dirty    (vec_set_dirty),
      .i_csr_addr       (csr_commit_addr),
      .o_csr_rdata      (vec_csr_rdata),
      .o_csr_hit        (vec_csr_hit),
      .o_csr_ro         (vec_csr_ro),
      .i_csr_we         (vec_csr_we),
      .i_csr_addr_w     (csr_commit_addr),
      // 向量 CSR 的有效位都在 [6:0]（vstart 7 / vxrm 2 / vxsat 1 / vcsr 3；RVV 1.0 §6.2）
      .i_csr_wdata      (csr_commit_wdata[6:0]),
      .i_vstart_wr_vld  (vu_vstart_wr_vld),
      .i_vstart_wr_val  (vu_vstart_wr_val),
      .i_vl_wr_vld      (vu_vl_wr_vld),       // FFO 的 vl 截断（完成拍）
      .i_vl_wr_val      (vu_vl_wr_val),
      .i_vxsat_set      (vxsat_cmt_set),
      .i_vxsat_set_last (vxsat_set_last),
      .o_csr_wr_illegal (vec_csr_wr_ill),
      .o_vtype          (vec_state_vtype),
      .o_vl             (vec_state_vl),
      .o_vstart         (vec_state_vstart),
      .o_vxrm           (vec_state_vxrm),
      .o_vxsat          (vec_state_vxsat),
      .o_vill           (vec_state_vill));

  // 可写地址：4 条 URW（vl/vtype/vlenb 只读，由 EX 的 RO 规则判掉）
  logic vec_csr_waddr_ok;
  assign vec_csr_waddr_ok =
      (csr_commit_addr == openpif_vec_defs_pkg::VEC_CSR_VSTART) ||
      (csr_commit_addr == openpif_vec_defs_pkg::VEC_CSR_VXSAT)  ||
      (csr_commit_addr == openpif_vec_defs_pkg::VEC_CSR_VXRM)   ||
      (csr_commit_addr == openpif_vec_defs_pkg::VEC_CSR_VCSR);
  // @spec-invariant 向量 CSR 的 W1 提交数据**已经是最终值**：提交口由 retire 固定用
  //   `CSR_RW`（`openpif_retire.sv:340`「wdata 已由 ex_sys 算好」），而 ex_sys 的
  //   `eff_wdata_c` 已按 op 做过 CSRRS/CSRRC 合并（`ex_sys` I-1）。因此这里 **不得**
  //   再做一次 RS/RC 合并（重复合并会变成两处实现同一规则——`fflags` 之后的老坑）。
  //   下面的断言把这条契约钉住：若将来 retire 改成透明传 op，它会在仿真里立刻红。
  assign vec_csr_we = ENABLE_RVV && csr_commit_valid && !dbg_csr_probe &&
                      (csr_commit_op != CSR_NOP) && vec_csr_waddr_ok;
`ifndef SYNTHESIS
  always_ff @(posedge clk_i) begin
    if (rst_n && vec_csr_we)
      assert (csr_commit_op == CSR_RW)
        else $error("core_top: vector CSR commit must carry the pre-merged value with CSR_RW");
  end
`endif

  assign exec_frm_hw  = fp_rm_hw(exec_frm);
  assign exec_frm_rmm = (exec_frm == FP_RM_RMM);

  // ---- vxsat sticky 置位：**退休侧**折入（CodeReview H1）---------------------
  //   架构副作用只能在**提交**拍生效，不能拿 VU 的完成广播当置位源：
  //   完成项的提交可能被阻塞（`ret_ready_i=0`：load-commit 队列近满 / W1 hold），
  //   这段窗口里到达的中断/调试 KIND_FULL flush 会把该 head 项冲掉、稍后重放；
  //   而 vxsat 是 sticky（只能由 CSR 写清零）⇒ 错误路径上的饱和事件会永久污染
  //   架构状态。旧实现用 `vu_wb_valid && !flush_valid`，只挡住"完成与广播同拍"
  //   这一种情形（flush 广播由 flush_ctrl 寄存一拍，本来就晚于 retire 的判定拍）。
  //
  //   做法与 `fflags` 同构（`ret_entry[l].fflags` 到提交拍才 OR 进 CSR）：完成拍
  //   只在本层挂一个 (valid, tag) 的 pending，**提交该 tag 的那一拍**才向 vec_ctrl
  //   给置位脉冲；pending 项离开 ROB 窗口或被 flush 作废时丢弃。
  //   单 pending 的充分性：数据类向量 uop 只在 ROB head 发射（`vu_hold`），在飞
  //   期间 head 不能前进 ⇒ 任何时刻至多一条"已饱和、未提交"的向量项。
  logic        vxsat_pend_q;        // 存在"已饱和、未提交"的向量项
  logic [7:0]  vxsat_pend_tag_q;    // 它的 ROB tag
  logic [7:0]  vxsat_pend_delta;    // 相对本拍 ROB head 的前向距离
  logic        vxsat_pend_live;     // 该 tag 仍是 ROB 活项
  logic        vxsat_pend_in_grp;   // 本拍退休组包含它
  logic        vxsat_capture;       // 完成拍：挂上 pending
  logic        vxsat_pend_kill;     // 作废：出窗 / 被 flush 冲出

  assign vxsat_pend_delta  = vxsat_pend_tag_q - rob_head_ext[7:0];
  // 在窗判据：在飞项 ≤ ROB_INFLIGHT_MAX(128) ⇒ 8 bit 环差单值（与 rob.sv 同假设）
  assign vxsat_pend_live   = (9'(vxsat_pend_delta) < rob_count);
  // 退休组恒是 head 起的前缀 ⇒ "距离 < 本拍提交条数"即"本拍提交它"
  assign vxsat_pend_in_grp = vxsat_pend_q && vxsat_pend_live &&
                             (9'(vxsat_pend_delta) < 9'(retire_commit_num));
  // 挂上条件 = 「合法完成的饱和项」，只排除异常完成（vmem fault / 非法编码）。
  // **不能**再叠一个全局 `!flush_valid`：flush 只作废比 flush 点年轻的项，而
  // `vu_wb_valid` 已经含 `!done_flush_kill`（`rob_younger(inflight_tag, flush_tag)`）
  // ⇒ 更老的项在 mispredict 拍照样合法完成、稍后正常提交，若在这一拍不挂 pending
  // 就会**丢掉一次 sticky 置位**（旧的"完成拍置位"实现正是这样丢的）。
  assign vxsat_capture     = vu_wb_valid && vu_vxsat && !vu_wb_exc_valid;

  assign vxsat_cmt_set     = vxsat_pend_in_grp;
  // 同拍并存时谁最后落库：`csrw vxsat/vcsr` 是串行项，ROB 组形成必在它之后截断
  // （`lane_trunc = is_store || serializing`）⇒ 同组的 CSR 写恒比饱和项年轻，写值
  // 覆盖置位。等价于组内 lane 序的精确解，不需要逐 lane 比 tag。
  assign vxsat_set_last    = !(vec_csr_we &&
                               ((csr_commit_addr == openpif_vec_defs_pkg::VEC_CSR_VXSAT) ||
                                (csr_commit_addr == openpif_vec_defs_pkg::VEC_CSR_VCSR)));

  // 作废：出窗（任何来源：提交/冲刷/调试）或本拍 flush 冲出。flush 两档的作废集合
  // 与 ROB 的 `flush_apply` 同一套 tag 年龄口径：
  //   * KIND_FULL（trap/中断/xret/CSR/sfence/fence.i/调试）：本拍提交组之外全作废；
  //   * KIND_PARTIAL（mispredict）：只作废比 flush 点年轻的项。
  assign vxsat_pend_kill   = vxsat_pend_q &&
                             (!vxsat_pend_live ||
                              (flush_valid &&
                               ((fc_flush_kind == 2'b10) ? !vxsat_pend_in_grp
                                                         : rob_younger(vxsat_pend_tag_q, flush_tag))));

  // 优先级：新捕获 > 提交消费/作废。两者同拍只会在"本拍完成、本拍又被 flush"
  // 的窗口里出现，而那种完成已被 VU 的 `done_flush_kill` 挡掉；即便漏进来，残留
  // pending 下一拍就因 `!live`（或不在组内）被清掉，且 `vxsat_pend_in_grp` 含
  // `live` 门控 ⇒ 不会产生任何虚假置位。
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      vxsat_pend_q     <= 1'b0;
      vxsat_pend_tag_q <= '0;
    end else if (vxsat_capture) begin
      vxsat_pend_q     <= 1'b1;
      vxsat_pend_tag_q <= vu_wb_tag;
    end else if (vxsat_pend_in_grp || vxsat_pend_kill) begin
      vxsat_pend_q     <= 1'b0;   // 已提交（消费）或被冲刷（丢弃）
    end
  end
`ifndef SYNTHESIS
  // 单飞契约：VU 只在 ROB head 发射，故不可能在旧 pending 仍活（且本拍不提交）
  // 时又来一条饱和完成。违反 ⇒ pending 会被覆盖、丢一次置位 ⇒ 必须显性报错。
  always_ff @(posedge clk_i) begin
    if (rst_n && vxsat_capture && vxsat_pend_q && vxsat_pend_live && !vxsat_pend_in_grp)
      $error("core_top: vxsat pending captured while a live one is outstanding");
  end
`endif

  openpif_vu_exec #(
      .VLEN_P (openpif_params_pkg::VLEN),
      .VREG_N (openpif_params_pkg::VEC_VREG)
  ) u_vu_exec (
      .clk              (clk_i),
      .rst_n            (rst_n),
      .flush_i          (flush_valid),
      .flush_tag_i      (flush_tag),
      .i_vill           (vec_state_vill),
      .i_vta            (vec_state_vtype[6]),
      .i_vma            (vec_state_vtype[7]),
      .i_vsew           (vec_state_vtype[5:3]),
      .i_vlmul          (vec_state_vtype[2:0]),
      .i_vl             (vec_state_vl[openpif_vec_defs_pkg::VEC_VL_W-1:0]),
      .i_vstart         (vec_state_vstart),
      .i_vxrm           (vec_state_vxrm),
      .vu_valid_i       (vu_req_valid),
      .vu_uop_i         (vu_req_uop),
      .vu_scalar_i      (vu_req_scalar),
      .vu_scalar2_i     (vu_req_scalar2),     // strided 的步长 GPR（rp8.s1）
      // 向量访存必须在 ROB head 才 issue（见 vu_hold 的定义）：定序器真的
      // 写 VR / 写内存，且在完成拍给精确异常。
      .vu_ready_o       (vu_ready),
      .vu_hold_i        (vu_hold),
      .vmem_elem_valid_o (vec_elem_req_valid),
      .vmem_elem_ready_i (vec_elem_req_ready),
      .vmem_elem_we_o    (vec_elem_we),
      .vmem_elem_va_o    (vec_elem_va),
      .vmem_elem_nbytes_o(vec_elem_nbytes),
      .vmem_elem_wdata_o (vec_elem_wdata),
      .vmem_elem_idx_o   (vec_elem_idx),
      .vmem_elem_rsp_valid_i (vec_elem_rsp_valid),
      .vmem_elem_rsp_data_i  (vec_elem_rsp_data),
      .vmem_elem_rsp_fault_i (vec_elem_rsp_fault),
      .vmem_elem_rsp_cause_i (vec_elem_rsp_cause),
      .vmem_elem_rsp_tval_i  (vec_elem_rsp_tval),
      .vstart_wr_vld_o  (vu_vstart_wr_vld),
      .vstart_wr_val_o  (vu_vstart_wr_val),
      .vl_wr_vld_o      (vu_vl_wr_vld),
      .vl_wr_val_o      (vu_vl_wr_val),
      .vmem_bar_v_o     (vu_vmem_bar_v),
      .vmem_bar_tag_o   (vu_vmem_bar_tag),
      .ser_pend_valid_i (rob_ser_pend_valid),
      .ser_pend_tag_i   (rob_ser_pend_tag),
      .wb_valid_o       (vu_wb_valid),
      .wb_tag_o         (vu_wb_tag),
      .wb_exc_valid_o   (vu_wb_exc_valid),
      .wb_exc_cause_o   (vu_wb_exc_cause),
      .wb_exc_tval_o    (vu_wb_exc_tval),
      .wb_fflags_o      (vu_wb_fflags),
      .o_vxsat          (vu_vxsat),
      .vr_dirty_o       (vu_vr_dirty),
      // .vf/frm：与 fpu_top `.frm_i` 同源的已解析舍入
      .i_rm_hw          (exec_frm_hw),
      .i_rm_rmm         (exec_frm_rmm)
  );

  // 厂商 A 兼容只读 CSR：sxstatus(0x5C0)。vendor-a 工具链编译的内核在 errata 探测
  // 里无条件 `csrr sxstatus`（实测 kernel PA 0x8022_0722），本核未实现该自定义
  // CSR ⇒ 非法指令（cause=2）并把内核打死。按「无 MAEE/BCLZ 特性」返回 0
  // （写忽略、不报非法），语义等价于不具备这些扩展。
  logic cust_csr_hit;
  assign cust_csr_hit  = pmp_csr_valid && (pmp_csr_addr == 12'h5C0);
  assign csr_ext_hit     = pmp_csr_hit | sysmap_csr_hit | ecc_csr_hit | vec_csr_hit |
                           cust_csr_hit;
  // I-581（B3）：0x7C8 同时被 sysmap 段 0 与 ECC 的 MCER 认领（I-248/I-540）。
  //   裁决：**读**返回 MCER（ecc 侧）；**写**保留 sysmap 段 0（两个模块都收到写：
  //   sysmap 存段属性、ecc 做 W0C 清除）。写不能单落 ecc —— sysmap 段 0 是
  //   tohost 4 KB Device carve-out 的属性寄存器，是**唯一**的设置入口（软件/固件依赖它）。
  assign csr_ext_rdata   = cust_csr_hit ? 64'd0 :
                           vec_csr_hit ? vec_csr_rdata :
                           (ecc_csr_hit && (pmp_csr_addr == CSR_MCER)) ? ecc_csr_rdata :
                           pmp_csr_hit  ? pmp_csr_rdata  :
                           sysmap_csr_hit ? sysmap_csr_rdata : ecc_csr_rdata;
  assign csr_ext_illegal = pmp_csr_illegal | sysmap_csr_illegal | ecc_csr_illegal |
                           (vec_csr_hit && vec_csr_wr_ill);

  // ---- PTE 走查的 PMA 合法性门控（PTW-PMA）------------------------------
  //   手册 §6.1.1 与 `spec/ip/memory_model.md`（M-V3）：`so=1`（Device/强序）
  //   区域**不能存放页表**，PTE 读必须不成功。判据用 PMA 的 `so`/`idempotent`
  //   —— 它们才是「该物理段能否存页表」的属性（`x` 只约束取指，见 GAP-A）。
  //   缺这条的效果：probe 走 NC 旁路把 Device 段读回（TB 上是 0），PTW 把它当
  //   PTE 解出 `V=0` ⇒ 误报**页错误 13**，而基线要求 **access fault 5**
  //   （`translationException(Load(PageTableEntry))`，`m3_fault` T4a/T4b 实测）。
  //   注意 tval 口径与 I-249 不同：这里是**页表访问**故障，规范语义的 tval 是
  //   PTE 地址；I-249 说的是普通 load/store 的 5/7 取原访问 VA —— 两条别混。
  //   实现沿用既有「deny 不碰存储、一拍回 err」通路（与 PMP deny 同一形态），
  //   因此 cause 由 PTW 按原请求类型映射（load=5 / store·AMO=7 / 取指=1）。
  // @spec-ref spec/ip/memory_model.md M-V3（SO=1 区域页表遍历必须不成功）
  // @spec-ref RISC-V Privileged Spec（translationException：PTE 读 access fault）
  openpif_mmu_pma u_pma_ptw (
      .pa_hi_i (ptw_probe_req_addr[PA_W-1:12]),
      .base_i  (sysmap_base),
      .mask_i  (sysmap_mask),
      .attr_i  (sysmap_attr),
      .attr_o  (ptw_pma_attr)
  );

  // PTE 走查的 PMA 结论（`rtl/lsu` 的 probe 路由分流与本处共用，避免二次译码）：
  //   `pma_ptw_deny` = `!idempotent || so` ⇒ PTW probe 报 **cause 5**（页表访问
  //     故障），tval 沿用原访问 VA（`exceptions.md §2.6` 口径，不改 dtlb）；
  //   `pma_ptw_mem`  = `idempotent && !so` ⇒ PTE 页属可缓存内存，probe 必须走
  //     L1D/L2 可缓存读；否则 L1D miss 时走 NC 读会拿到 DRAM 旧值（`m3_fault`
  //     T4c 实证：读到 0 ⇒ 误报页错误 13；同一行被一次 M 态 load 填入 L1D 后
  //     走查立刻读到正确 PTE）。消费方（LSU probe 分支）由另一线接入。
  //   本拍把 deny 折进既有「deny 不碰存储、一拍回 err」通路（choke point =
  //   `pmp_ptw_deny_all`）。
  // `so`/`idempotent` 是「该物理段能否存页表」的唯一判据（`x` 只约束取指，见 GAP-A）。
  assign pma_ptw_deny = !ptw_pma_attr.idempotent || ptw_pma_attr.so;
  assign pma_ptw_mem  = ptw_pma_attr.idempotent && !ptw_pma_attr.so;

  // 开关（I-255 B 档）：PMA 页表合法性门控默认**关**，等 PtwCachePath 的 A 档
  //   （PTW_PMA_CHECK 进入参数包 + PTW probe 可缓存读）落地后统一开，避免在
  //   「probe miss 走 NC 读」还没修好时就把合法的可缓存页表判成 access fault
  //   （`smoke_bus`：lvl-3 页表在 PA 0x242000，probe miss ⇒ 读到 0 ⇒ 误报 12）。
  //   本拍先在核内用同名 localparam 占位，参数包落地时改为引用包内参数。
  localparam bit PTW_PMA_CHECK = 1'b0;

  assign pmp_ptw_deny_all = pmp_ptw_deny || (PTW_PMA_CHECK && pma_ptw_deny);

  // 消费方接线（本条即上文「由另一线接入」的那一线）：PTE 页可缓存时，LSU 的 PTW
  //   probe 在 L1D miss 后用 L2 的**可缓存读**回退（否则 NC 旁路读 DRAM 旧值 ⇒
  //   page fault 循环，见 `rtl/lsu/openpif_lsu.sv` 的「一致性地雷」）。与
  //   `PTW_PMA_CHECK` 解耦：这里只影响"怎么读"，不影响"判不判 deny"。
  assign pma_ptw_mem_lsu = pma_ptw_mem;

  logic                         sf_flush_req;
  logic [VA_W-1:0]              sf_flush_va;
  logic [15:0]                  sf_flush_asid;
  logic                         sf_flush_all;
  logic                         sf_fence_i_req;
  logic                         sf_ready;
  logic                         sf_done;

  openpif_sfence u_sfence (
      .clk            (clk_i),
      .rst_n          (rst_n),
      .i_sfence_exec  (retire_sfence_valid),
      .i_sfence_va    (retire_sfence_va),
      .i_sfence_asid  (retire_sfence_asid),
      .i_prv          (trap_prv),
      .i_tvm          (csr_mstatus[20]),
      .o_sfence_illegal(sf_illegal),
      .o_flush_req    (sf_flush_req),
      .o_flush_va     (sf_flush_va),
      .o_flush_asid   (sf_flush_asid),
      .o_flush_all    (sf_flush_all),
      .i_flush_ack    (mmu_sfence_done),
      .i_fence_i_exec (retire_fence_i_valid),
      .o_fence_i_req  (sf_fence_i_req),
      .i_fence_i_ack  (1'b1),                  // WAIT(sfence, fence_i ack)
      .o_ready        (sf_ready),
      .o_done         (sf_done)
  );

  // ---- MMU ---------------------------------------------------------------
  // 声明已前移到 `u_lsu` 之前（VCS IPDW 要求先声明后使用），此处只留例化。
  // I-221：canonical 判定的唯一出处（取指侧 branch / 数据侧 AGU 共用），
  //   **必须带特权项**，与 itlb 的 `translate_en` 同式；模式用 csr_pkg 常量
  //   （`SATP_MODE_SV` 在 Sv48 构建里是 9，硬编码 4'd8 会失效）。
  assign canon_en = (trap_prv != PRV_M) && (csr_satp[63:60] == SATP_MODE_SV);
  assign mem_eff_prv  = csr_mstatus[17] ? csr_mstatus[12:11] : trap_prv;
  assign canon_en_mem = (mem_eff_prv != PRV_M) && (csr_satp[63:60] == SATP_MODE_SV);
  openpif_mmu_top u_mmu_top (
      .clk_i             (clk_i),
      .rst_n_i           (rst_n),
      .i_satp_mode       (csr_satp[63:60]),
      .i_satp_asid       (csr_satp[59:44]),
      // satp 布局（RV64）：MODE[63:60] | ASID[59:44] | **PPN[43:0]**。Sv39 只用
      // PPN[27:0]（44 位字段的低 28 位 = satp[27:0]）。旧写法 `csr_satp[12+:28]`
      // 取的是 [39:12]，等于把 PPN 右移了 12 位 ⇒ 走查访问错地址（实测
      // root=0x8000C 时 pte_addr=0x80010 而不是 0x8000C010，PTE 读回 0 →
      // 误报 page fault，m3_mprv 的 S 态取指全挂）。
      .i_satp_ppn        (csr_satp[MMU_PPN_W-1:0]),
      .i_satp_wr         (fc_mmu_satp_wr),
      .i_priv            (trap_prv),
      .i_mstatus_sum     (csr_mstatus[18]),
      .i_mstatus_mxr     (csr_mstatus[19]),
      .i_mstatus_mprv    (csr_mstatus[17]),
      .i_mstatus_mpp     (csr_mstatus[12:11]),
      .i_menvcfg_adue    (csr_menvcfg[61]),
      .i_menvcfg_pbmte   (csr_menvcfg[62]),
      .i_pmp_perm        (3'b111),             // WAIT(mmu, pmp_perm)
      .i_sysmap_base     (sysmap_base),
      .i_sysmap_mask     (sysmap_mask),
      .i_sysmap_attr     (sysmap_attr),
      .itlb_req_valid_i  (itlb_req_valid),
      .itlb_req_va_i     (itlb_req_va),
      .itlb_req_ready_o  (itlb_req_ready),
      .itlb_resp_valid_o (itlb_resp_valid),
      .itlb_resp_ppn_o   (itlb_resp_ppn),
      .itlb_resp_perm_o  (itlb_resp_perm),
      .itlb_resp_fault_o (itlb_resp_fault),
      .itlb_resp_attr_o  (itlb_resp_attr),
      .itlb_resp_cause_o (itlb_resp_cause),
      .dtlb_req_valid_i  (mmu_dtlb_req_valid),
      .dtlb_req_ready_o  (mmu_dtlb_req_ready),
      .dtlb_req_va_i     (mmu_dtlb_req_va),
      .dtlb_req_acc_i    (mmu_dtlb_req_acc),
      .dtlb_resp_valid_o (mmu_dtlb_resp_valid),
      .dtlb_resp_pa_o    (mmu_dtlb_resp_pa),
      .dtlb_resp_perm_o  (mmu_dtlb_resp_perm),
      .dtlb_resp_fault_o (mmu_dtlb_resp_fault),
      .dtlb_resp_cause_o (mmu_dtlb_resp_cause),
      .dtlb_resp_tval_o  (mmu_dtlb_resp_tval),
      .dtlb_resp_attr_o  (mmu_dtlb_resp_attr),
      .sfence_valid_i    (fc_mmu_sfence_valid),
      .sfence_ready_o    (mmu_sfence_ready),
      .sfence_va_i       (fc_mmu_sfence_va),
      .sfence_asid_i     (fc_mmu_sfence_asid),
      .sfence_done_o     (mmu_sfence_done),
      // I-250：sfence.vma 入失效队列前等 SQ 排空（store 对走查可见）。用 LSU 已有的
      // `sq_bar_ok`（`!已退休未写回的 store && !写口在途`），不复用整条 fence 屏障
      // （那条还要求 `!l1d_mshr_full`，长 miss 序列里会变成新挂点）。
      .i_sq_quiet        (lsu_sq_empty),
      // I-330 护栏 1：sysmap 段 CSR（0x7C8..0x7CF）重写 → 全 TLB flush。
      .i_sysmap_wr       (sysmap_wr),
      .sfence_busy_o     (mmu_sfence_busy),
      .ptw_req_valid_o   (mmu_ptw_req_valid),
      .ptw_req_ready_i   (mmu_ptw_req_ready),
      .ptw_req_pa_o      (mmu_ptw_req_pa),
      .ptw_req_amo_o     (mmu_ptw_req_amo),
      .ptw_req_wdata_o   (mmu_ptw_req_wdata),
      .ptw_rsp_valid_i   (mmu_ptw_rsp_valid),
      .ptw_rsp_data_i    (mmu_ptw_rsp_data),
      .ptw_rsp_err_i     (mmu_ptw_rsp_err),
      .evt_itlb_miss_o   (mmu_evt_itlb_miss),
      .evt_dtlb_miss_o   (mmu_evt_dtlb_miss),
      .evt_l2tlb_miss_o  (mmu_evt_l2tlb_miss),
      .evt_ptw_busy_o    (mmu_evt_ptw_busy),
      .tlb_busy_o        (mmu_tlb_busy),
      .parity_err_o      (mmu_parity_err)
  );

  // ---- PTW 访存口 → LSU 只读 probe（memory.md §5.1）-----------------------
  // `openpif_mmu_top` 的 PTE 访存只做**读**（Sv39 走查）与可选的 A/D 更新；
  // 读必须与 L1D 一致（脏行即最新值），所以经 LSU 的 probe 口而不是直接打 L2
  // （直接打 L2 会读到 L1D 里脏着的旧 PTE）。probe 口一次一笔、可不丢地等待，
  // 正好匹配 PTW 的单笔在途协议：`req_valid` 保持到 `req_ready`，
  // `rsp_valid` 是单拍脉冲。
  //
  // A/D 硬件更新（menvcfg.ADUE=1 时的 `mem_req_amo_o`）需要**写**回 PTE，而 probe
  // 是只读口 ⇒ 本版只完成走查读、不落 A/D 更新。ADUE 复位为 0，PTW 在
  // `r_need_ad && !ADUE` 时直接报 page fault，因此该路径在 ADUE=1 之前不可达；
  // 一旦被使能，SIM 立即报错（不静默丢更新）。见 system.md §13 未决项。
  assign ptw_probe_req_valid = mmu_ptw_req_valid;
  assign ptw_probe_req_addr  = mmu_ptw_req_pa;
  assign mmu_ptw_req_ready   = ptw_probe_req_ready;
  assign mmu_ptw_rsp_valid   = ptw_probe_rsp_valid;
  assign mmu_ptw_rsp_data    = ptw_probe_rsp_data;
  assign mmu_ptw_rsp_err     = ptw_probe_rsp_err;

`ifndef SYNTHESIS
  always_ff @(posedge clk_i) begin
    if (rst_n && mmu_ptw_req_valid && mmu_ptw_req_amo)
      $error("core_top: PTW A/D update needs a writable probe port (menvcfg.ADUE path unimplemented)");
  end
`endif

  // I-104：`mmu_dtlb_req_*` 由 u_lsu 的 `openpif_lsu_dtlb_ports` 驱动（见 §2.2 的
  //   LSU 实例端口），不再拉 0；DTLB 的 3 个端口已接入数据访存翻译。

  // =========================================================================
  // 15. LSU 串行化请求源（ex_sys 在 ROB head 的 E1 发起）
  // =========================================================================
  // 不能在提交侧（W1）发起：fence 的提交本身要等 ROB 的 ser_done，而 ser_done
  // 又等 LSU 排空 → 死锁。故按 E1 请求/ack 协议发起：
  //   fence/fence.tso/fence.i → fence 通道；SYNC（其余 serializing）→ sync 通道；
  //   dcache.call / ciall / iall（kind≠0）→ cmo 通道（LSU 三态序列 + L1D 维护）。
  assign lsu_fence_req = exec_fence_req && !exec_sys_is_sync && !exec_sys_is_cmo;
  assign lsu_sync_req  = exec_fence_req &&  exec_sys_is_sync && !exec_sys_is_cmo;
  assign lsu_cmo_req   = exec_fence_req &&  exec_sys_is_cmo;
  assign lsu_cmo_kind  = exec_sys_cmo_kind;

  // =========================================================================
  // 16. 退休 trace / 状态输出
  // =========================================================================
  // ROB entry 不保存写回数据；为 trace 对拍在仿真侧维护按 rob_tag 索引的写回值
  // 影子表（完成拍写、退休拍读）。仅用于 `retire_wdata_o`，不参与功能路径。
`ifndef SYNTHESIS
  // 退休 tag trace（+retire_tag=FILE）：把每条退休指令的 (pc, inst, rd, rob_tag)
  // 落盘，用于与 LSU 的 store/load 记录按 tag 对齐（只看 pc 无法区分流水里的
  // 投机执行实例）。verification/tb/core/val_diff.py 消费该文件。
  integer trc_ret_fd;
  string  trc_ret_path;
  initial begin
    trc_ret_fd = 0;
    if ($value$plusargs("retire_tag=%s", trc_ret_path))
      trc_ret_fd = $fopen(trc_ret_path, "w");
  end
  final begin
    if (trc_ret_fd != 0) $fclose(trc_ret_fd);
  end
  always_ff @(posedge clk_i) begin
    if (trc_ret_fd != 0) begin
      for (int l = 0; l < CORE_WIDTH; l++) begin
        if (ret_valid[l] && (l < int'(ret_num)))
          $fwrite(trc_ret_fd, "pc=%016x inst=%08x rd=%02d tag=%0d\n",
                  ret_entry[l].pc, ret_entry[l].inst,
                  ret_entry[l].dst_arch[0], ret_entry[l].rob_tag);
      end
    end
  end

  logic [63:0] trc_wb_data_q [0:ROB_ENTRIES-1];
  always_ff @(posedge clk_i) begin
    for (int w = 0; w < 8; w++) begin
      if (wb8_valid[w] && !wb8_flush_mask[w] && !wb8_store[w] && wb8_wr_preg[w])
        trc_wb_data_q[wb8_tag[w]] <= wb8_data[w];
    end
  end

  // ---- 唤醒/PRF 写入的顺序契约（SIM）--------------------------------------
  // PRF 读旧值（WR_BYPASS=0）：同拍写后读拿到的是**旧值**。因此"消费者在发射口
  // 读到某 preg"与"该 preg 本拍发生写回（即唤醒）"绝不能同拍——唤醒用的是寄存
  // 后的 ready 影子，结构上保证消费者最早在写回后一拍发射；这里把该契约钉死。
  // 同拍命中只可能来自两类错误：①记分板把 preg 提前置 ready（唤醒早于写）；
  // ②消费者拿到的 src_preg 与生产者 dst_preg 不同（映射错）时又恰好撞上别的
  // 写回。两类都必须报错。
  //
  // **w5 例外（feat/v2b-load，LD_USE_BYPASS）**：w5 是 LSU 的 int 写回口。该分支
  // 实现了"load 写 PRF 的同拍 IQ 唤醒 + exec_top 的 w5→rd_data_o 旁路"，消费者
  // 与 PRF 写同拍发射时操作数来自**旁路**而不是 PRF 读（PRF 读旧值的限制因此不
  // 适用），旁路数据由 `openpif_prf_shadow` 的 BYPASS-MISMATCH 逐拍核对。
  //
  // 豁免**只按"这一拍 w5 确实在写 PRF"成立**（有效、未被 flush 门控、非纯 store、
  // 目的 preg 非 0 = 本核"无目的"哨兵）：w5 无效 / 被 flush 掉的拍、或 store 完成
  // 项，谓词返回 0，原断言照常报错。`SIM_W5_SAME_CYCLE_WAKE=0` 回到旧严格口径。
  //
  // **w4 例外（MUL 早一拍，I-506/I-507，`MUL_W4_BYPASS`，默认 0）**：w4 = MDU
  // 写回口，exec_top 把 w4 写总线同拍前递到整数读口（`rd_mul_hit`，`g != 3`），
  // issue 侧用**独立的** `wake_early_mul` 让消费者在写回拍发射。豁免条件与
  // 唤醒同源：`MUL_W4_BYPASS && exec_bypass_valid[4] && !issue_flush_valid`
  // （= "这一拍 w4 真的要写 PRF"），且只覆盖 lane 4 的 int 源。
  // 注意它与 w5 的**双 tag**：同拍 w4/w5 都写时两条唤醒各自生效，互不抢占。
  localparam bit SIM_W5_SAME_CYCLE_WAKE = 1'b1;

  // ---- 寄存器域（int / fp）-----------------------------------------------
  // **关键**：int PRF（288 项）与 fp PRF（160 项）是**两个独立编号空间**，
  // `preg 40` 在整数域与浮点域各有一个互不相关的寄存器。写回 lane 0..5 只写
  // int PRF，6/7（fw0/fw1）只写 fp PRF。因此"消费者源"与"写回 lane"只有
  // **同域**时 preg 相等才是真的相关。不判域会把"int 源 preg 40 + 同拍 fp 写回
  // fp preg 40"误报成冲突（m2_fp 实测：lane3 `csrs mstatus` 的 src0 = int 40，
  // 同拍 fpu 写回 fp 40；两者毫无关系）。
  // 源的域用 `openpif_types_pkg::src_is_fp()`（rename 换名、IQ 唤醒、本断言共用
  // 同一口径），写回 lane 的域用 `openpif_exec_pkg::wb_lane_matches_domain()`。
  logic [7:0][1:0] iss_src_fp;
  always_comb begin
    for (int p = 0; p < 8; p++) begin
      for (int k = 0; k < 2; k++) begin
        iss_src_fp[p][k] = openpif_types_pkg::src_is_fp(
            issue_uop[p].fu, issue_uop[p].fp_op, k,
            issue_uop[p].is_fp, issue_uop[p].is_store);
      end
    end
  end

  // w4 同拍唤醒的豁免谓词（MUL 早一拍，I-506/I-507）：与 exec_pkg 的
  // `MUL_W4_BYPASS` 同生共死，只覆盖 lane 4（w4 = MDU 写回），且要求这一拍
  // **确实**是活的 PRF 写。使能与 issue 侧 `wake_early_mul` 同源（exec 的
  // `int_wr_en[4]`，含 `flush_i && rob_younger`、`wb_dead_tag`、`dst != 0`），
  // 再叠 issue 侧的 flush 闸门（flush 拍同拍唤醒本来就关断）。
  // 定义放在函数之前：DC `VER-956` / VCS `Error-IND` 都要求先声明后使用。
  logic w4_live_wr;
  assign w4_live_wr = MUL_W4_BYPASS && exec_bypass_valid[4] && !issue_flush_valid;

  function automatic logic w4_wake_exempt(input int w, input logic live_wr);
    w4_wake_exempt = MUL_W4_BYPASS && (w == 4) && live_wr;
  endfunction

  // w5 同拍唤醒的豁免谓词（纯组合，供断言与下方反向自检共用）。
  function automatic logic w5_wake_exempt(input int w, input logic w5_live_wr);
    w5_wake_exempt = SIM_W5_SAME_CYCLE_WAKE && (w == 5) && w5_live_wr;
  endfunction

  // 判定：该 (消费者源, 写回 lane) 组合是否**允许**同拍（放行 / 不算冲突）。
  //   1) 不同域 ⇒ 物理号不同空间，放行；
  //   2) 同域且是 w5 的活 PRF 写 ⇒ LD_USE_BYPASS 旁路，放行（见下）；
  //   3) 其余同域同 preg ⇒ 真冲突，报错。
  // 反向自检（time 0）逐条覆盖这三分支，任何一条退化都会立即暴露。
  function automatic logic same_cycle_wake_ok(input int w, input logic src_fp,
                                              input logic w5_live_wr);
    same_cycle_wake_ok = !openpif_exec_pkg::wb_lane_matches_domain(w, src_fp) ||
                         w5_wake_exempt(w, w5_live_wr) ||
                         w4_wake_exempt(w, w4_live_wr);
  endfunction

  // w5 本拍"活的 PRF 写"：与 wb_arb 的 PRF 写使能同源口径（`issue_wb_valid[5]`
  // 已由它导出，这里显式再判一次，防止将来唤醒集合扩展后口径漂移）。flush 拍
  // 不豁免：issue_top 的早唤醒 `wake_ok_early[5] = LD_USE_BYPASS && !flush_valid_i
  // && wb_valid_i[5]` 在 flush 拍是关断的，同拍放行必然是真错。
  logic w5_live_wr;
  assign w5_live_wr = rob_wb_valid[5] && !issue_flush_valid &&
                      !wb8_flush_mask[5] && !wb8_store[5] &&
                      wb8_wr_preg[5] && (wb8_int_preg[5] != '0);

  // 反向定向自检（time 0，纯谓词求值，任何激励下都跑）：三分支 + 域判据的完整
  // 真值表。任何一条退化（域判据丢失 / w5 豁免放宽 / 同域不再报错）立即暴露。
  initial begin
    // w5 豁免：只对"活的 w5 写"成立
    if (w5_wake_exempt(5, 1'b0))  // w5 写无效 / 被 flush 门控 / store / preg=0
      $error("core_top: w5 same-cycle-wake exemption must require a live w5 PRF write");
    if (w5_wake_exempt(4, 1'b1))  // 非 w5 lane 一律不豁免
      $error("core_top: w5 same-cycle-wake exemption must not cover w0..w4");
    if (!w5_wake_exempt(5, 1'b1)) // 活的 w5 写必须放行（有缺陷时立即暴露）
      $error("core_top: w5 same-cycle-wake exemption is disabled");
    if (!SIM_W5_SAME_CYCLE_WAKE && w5_wake_exempt(5, 1'b1))
      $error("core_top: w5 exemption switch is not honoured");
    // w4（MUL 早一拍）豁免：与 `MUL_W4_BYPASS` 同步，只覆盖 lane 4 且要求活的写
    if (MUL_W4_BYPASS && !w4_wake_exempt(4, 1'b1))
      $error("core_top: w4 (MUL) exemption is disabled despite MUL_W4_BYPASS");
    if (w4_wake_exempt(0, 1'b1) || w4_wake_exempt(3, 1'b1) || w4_wake_exempt(4, 1'b0))
      $error("core_top: w4 exemption must require lane 4 and a live w4 PRF write");
    // 域判据：不同域必须放行（int 源 vs fp 写回 / fp 源 vs int 写回）
    if (!same_cycle_wake_ok(6, 1'b0, 1'b0))
      $error("core_top: fp wb lane must not conflict with an int source");
    if (!same_cycle_wake_ok(7, 1'b0, 1'b0))
      $error("core_top: fp wb lane fw1 must not conflict with an int source");
    if (!same_cycle_wake_ok(0, 1'b1, 1'b0))
      $error("core_top: int wb lane must not conflict with an fp source");
    if (!same_cycle_wake_ok(5, 1'b1, 1'b1))
      $error("core_top: int wb lane w5 must not conflict with an fp source");
    // 同域同 preg 必须报错（这才是真冲突）：整数，以及 fp 写回 vs fp 源
    if (same_cycle_wake_ok(0, 1'b0, 1'b0))
      $error("core_top: int source vs int wb lane must be flagged");
    if (same_cycle_wake_ok(4, 1'b0, 1'b0))
      $error("core_top: int source vs w4 must be flagged unless w4 is a live write");
    if (same_cycle_wake_ok(5, 1'b0, 1'b0))
      $error("core_top: int source vs w5 must be flagged unless w5 is a live write");
    if (same_cycle_wake_ok(6, 1'b1, 1'b0))
      $error("core_top: fp source vs fp wb lane must be flagged (no FP same-cycle bypass)");
    if (same_cycle_wake_ok(7, 1'b1, 1'b1))
      $error("core_top: fp source vs fp wb lane must be flagged even when w5 is live");
    // 只有 w5 有旁路：fp 写回 lane 不得借用 w5 豁免
    if (same_cycle_wake_ok(6, 1'b1, 1'b1))
      $error("core_top: w5 exemption must not extend to fp wb lanes");
  end
  // 沿采样：这是"同一拍"的语义契约，而 `issue_valid`/`issue_uop`/`issue_wb_*` 由
  // 不同 flop 组驱动，同一个沿上 `always_comb` 可能被按任意顺序刷新，检查器会看到
  // "一半新一半旧"的中间态（feat/v2b-load 实测：`+qy_probe` 证明生产者 WB 在 2544、
  // 消费者 ISS 在 2546，却在沿后的组合瞬间被判成同拍）。`always_ff` 在沿上取样，
  // 看到的才是该拍的稳定状态。
  always_ff @(posedge clk_i) begin
    if (rst_n) begin
      for (int p = 0; p < 8; p++) begin
        for (int k = 0; k < 2; k++) begin
          for (int w = 0; w < 8; w++) begin
            automatic logic [8:0] sp = issue_uop[p].src_preg[k];
            automatic logic [8:0] wt = issue_wb_tag[w];
            // A-232：th.fma.acc 的 src3 允许与 FP 写回 lane 6 同拍。该拍 I2 读到
            // 的是旧值，但消费者的 E5 在 4 拍后，由 openpif_fp_fma_pipe 的 5 拍
            // 写回历史旁路按 src3_preg 命中并替换加数（结果与 fmadd 逐位相同）。
            automatic logic fp_acc_exempt =
                (p == 5) && (w == 6) && (k == 2) &&
                (issue_uop[p].fu == FU_FMA) &&
                (issue_uop[p].fp_op == UOP_FP_FMA_ACC);
            if (issue_valid[p] && issue_wb_valid[w] && (wt == sp) &&
                !same_cycle_wake_ok(w, iss_src_fp[p][k], w5_live_wr) &&
                !fp_acc_exempt)
              $error("core_top: lane %0d pc=%016x 的 src%0d preg %0d 与 wb lane %0d 的写回同拍",
                     p, issue_uop[p].pc, k, sp, w);
          end
        end
      end
    end
  end
  `endif

  always_comb begin
    // trace 窗口固定 6 lane（TB 契约）：只覆盖最老的 6 条退休项
    for (int l = 0; l < 6; l++) begin
      retire_valid_o[l] = ret_valid[l] && (l < int'(ret_num));
      retire_pc_o[l]    = ret_entry[l].pc;
      retire_inst_o[l]  = ret_entry[l].inst;
      retire_rd_o[l]    = ret_entry[l].dst_arch[0];
`ifndef SYNTHESIS
      retire_wdata_o[l] = (ret_entry[l].dst_arch[0] == 5'd0)
                          ? '0 : trc_wb_data_q[ret_entry[l].rob_tag];
`else
      retire_wdata_o[l] = '0;
`endif
    end
  end
  assign retire_priv_o = trap_prv;
  assign instret_o     = csr_minstret;
  assign mcause_o      = csr_mcause;
  // 调试 halted（**替换**原来的 `trap_sleep`：WFI 睡眠不是调试 halted，两者语义不同；
  // `trap_sleep` 仍由 u_trap 的 WFI 通路持有，进 unused 汇聚）
  assign halted_o      = dbg_mode_q;

  // ---- SI-B5/B6/B7：pad 层状态输出 ---------------------------------------
  // lpmd_b：WFI 睡眠（trap_sleep，含中断/调试唤醒的前一拍）→ 00，否则 11。
  assign lpmd_b_q        = trap_sleep ? 2'b00 : 2'b11;
  assign lpmd_b_o        = lpmd_b_q;
  // SYS-10：核级 ICG 请求与 pad 的 lpmd 同源（同一拍、同一条件），只是语义层级不同：
  // lpmd 报给 pad 做低功耗档位，core_sleep_o 给集成层关本核 ICG。
  assign core_sleep_o    = trap_sleep;
  // ---- SYS-11（SC-SLEEP）：`clk_en_o[3:0]` 四域门控钩子 ----------------------
  // @spec-ref spec/design/microarch/system.md §10（clk_en_o[3:0] 四域门控钩子）
  // 契约（system.md §6/§10）：
  //   * 正常 4'b1111；`trap_sleep` 当拍起 4'b0000；
  //   * 唤醒（`trap_sleep` 1→0）后先保持 4'b0000 整两拍（唤醒去抖，覆盖 F1
  //     重新有效的 2 拍），第 3 拍起恢复 4'b1111；
  //   * 纯输出钩子：不反馈进任何功能路径（内部时钟不受它门控）。
  // 实现：`clk_en_sleep_d_q` 是 `trap_sleep` 打一拍，既覆盖唤醒当拍、又标出唤醒
  // 沿；`clk_en_hold_q` 是显式去抖计数器（复位清 0，不依赖未定义初值），在唤醒
  // 沿装 1，再计一拍 ⇒ 唤醒当拍 + 下一拍共两拍全 0。
  logic       clk_en_sleep_d_q;
  logic [1:0] clk_en_hold_q;

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      clk_en_sleep_d_q <= 1'b0;
      clk_en_hold_q    <= 2'd0;
    end else begin
      clk_en_sleep_d_q <= trap_sleep;
      if (trap_sleep)                 clk_en_hold_q <= 2'd0;
      else if (clk_en_sleep_d_q)      clk_en_hold_q <= 2'd1;
      else if (clk_en_hold_q != 2'd0) clk_en_hold_q <= clk_en_hold_q - 2'd1;
    end
  end

  // 复位值即 4'b1111（两个辅助寄存器复位清 0 ⇒ 全开）。
  assign clk_en_o = (trap_sleep || clk_en_sleep_d_q || (clk_en_hold_q != 2'd0))
                    ? 4'b0000 : 4'b1111;
  assign l2_busy_o       = l2_busy;
  assign l2cache_flush_done_o = l2flush_done_q;
  assign zoneid_o        = zoneid_q;
  // 关键寄存器奇偶错分类（集 表 4.10 p46）：bit0 整数路径（L1D）、bit1 CSR、
  // bit2 TLB、bit3 BPU、bit4 L1I。CSR/BPU 目前无奇偶源（tie 0）。
  assign par_violation_o = {fe_cer_valid, 1'b0, mmu_parity_err,
                            1'b0, lsu_parity_err};

  // =========================================================================
  // 17. 未使用信号汇聚（名称含 unused，Verilator --unused-regexp 默认忽略）
  // =========================================================================
  logic unused_bits0;
  logic unused_bits1;
  logic unused_bits2;
  logic unused_bits3;

  assign unused_bits0 = ^{fe_f1_stall, fe_loop_hit, fe_fetch_exc_valid,
                         fe_fetch_exc_cause, fe_fetch_exc_tval, fe_fetch_exc_pc,
                         fe_cer_valid, fe_cer_type, fe_cer_way, fe_cer_index,
                         pmu_fe_f2id,
                         // I-06：`fe_bpu_redirect{,_br_id}` 已进 BPU `i_restore_*`，
                         // `pmu_fe_evt_{valid,id}` 已进 `openpif_pmu_evt` —— 不再聚合。
                         // I-52：F3 改道的 valid/目标只用于观测（FTQ 作废走
                         // `fe_f3_redirect_ftq_valid/id`，PC 走 fetch_top 内部的
                         // pc_gen），保留给波形/断言。`fe_f2_ftq_id` 同为观测；
                         // `fe_f2_pc`/`fe_f2_hold` 是 F2 级观测（BPU 索引流按契约
                         // 取 F1 流水，不再下沉到 F2），保留给波形/后续路预测分支。
                         fe_f3_redirect, fe_f3_redirect_pc, fe_f2_ftq_id,
                         fe_f2_pc, fe_f2_hold, fe_f2_valid,
                         // I-56：快照回填改按"两拍前 F1 的组 id"定位后，F3 定案拍
                         // 的 (meta_valid, ftq_id) 只剩观测用途（F3 决策仍由
                         // fetch_pipe 的 `f3_align` 门控）。
                         fe_f3_meta_valid, fe_f3_ftq_id};
  assign unused_bits1 = ^{bpu_f1_pred, bpu_f1_btype, bpu_f1_off, bpu_pred_blk,
                         bpu_f1_taken2, bpu_f1_target2, bpu_f1_off2,
                         bpu_f3_way_pred, bpu_f3_ras_action, bpu_pmu_evt,
                         bpu_dbg_ubtb_hit, bpu_dbg_ftb_hit, bpu_dbg_tage_mispred,
                         bpu_dbg_ittage_mispred, bpu_dbg};
  assign unused_bits2 = ^{ftq_rel_hit, ftq_rel_mask, ftq_redir_stale,
                         ftq_kill_cnt, ftq_count, ftq_empty, ftq_full,
                         ftq_oldest_id, ftq_oldest_valid, ftq_ibuf_valid,
                         ftq_ibuf_pc, ftq_ibuf_size, ftq_ibuf_meta,
                         ftq_ren_valid, ftq_ren_pc, ftq_ren_size, ftq_ren_meta,
                         ren_lsu_load, ren_lsu_store, ren_lsu_sq_idx,
                         ret_free_en, ret_free_preg, ret_store_commit,
                         ret_csr_addr};
  assign unused_bits3 = ^{ret_num, instret_en, retire_stall, rob_count, rob_full,
                         ck_valid, fl_int_count, fl_fp_count, stall_cause, ren_num,
                         init_busy, rebuild_busy, rob_tail_ext, issue_tag, issue_empty,
                         exec_br_misp, exec_br_rob, exec_br_exc_valid,
                         exec_br_exc_cause, exec_br_exc_tval, exec_agu_addr_valid,
                         exec_agu_vaddr, exec_agu_cross4k, exec_agu_misaligned,
                         exec_agu_is_store, mdu_div_busy};

  logic unused_bits4;
  logic unused_bits5;
  logic unused_bits6;

  assign unused_bits4 = ^{exec_bypass_valid,
                         exec_bypass_preg, exec_bypass_data, exec_fp_bypass_valid,
                         exec_fp_bypass_preg, exec_fp_bypass_data,
                         // fpu_int_wb_*（I-10b 之后）已进 lane5 写回，不再属于本汇聚
                         fpu_illegal, fpu_illegal_rob,
                         fpu_fdsu_busy, fpu_fp_wb1_data, lsu_exc_valid,
                         lsu_exc_cause, lsu_exc_tval,
                         lsu_cmo_done, lsu_port_free,
                         // BE-01：`lsu_replay_valid/tag` 是 LSU 的 replay 请求，比
                         //   数据返回早——不接 pulse 口（会与 `wb_valid[4]` 的第 3 级
                         //   唤醒重复且提前，实测致 l2cmo 停摆）；pulse 真源是 BE-03
                         //   的 VAR-DIV。 presently 无消费者，回到本汇聚。
                         lsu_replay_valid, lsu_replay_tag,
                         lsu_evt_miss, lsu_parity_err,
                         // ex_sys 的观测口：w3 写回/异常已由 exec_wb[3] 承载，
                         // xret/wfi/ebreak/dret 的架构副作用由 retire 在 W1 执行，
                         // fcsr 无持有者（WAIT(csr/fpu, fcsr)）
                         exec_csr_req_op, exec_csr_wdata, exec_csr_write,
                         exec_csr_rd_is_x0, exec_fcsr_wb_en, exec_fcsr_wb_wdata,
                         exec_fcsr_we, exec_fcsr_wdata, exec_frm,
                         exec_rd_valid, exec_rd, exec_sys_wb_valid, exec_sys_wb_rob,
                         exec_ser_req, exec_fence_ack_gated,
                         // FP load 数据改由 FP-load 完成 FIFO 从 `lsu_wb_data[k]` 取样，
                         // LSU 的单总线输出仅留作观测
                         lsu_fp_ld_data,
                         exec_xret_valid, exec_xret_sret,
                         exec_wfi, exec_ebreak, exec_dret,
                         exec_sys_exc_valid, exec_sys_exc_cause, exec_sys_exc_tval,
                         du_pred_mismatch};
  assign unused_bits5 = ^{csr_state, csr_rdata,
                         // D-RVV-01：向量单元当前无消费者的导出（VS/调试/后续 P2 用）
                         vec_csr_ro, vec_set_dirty, vec_state_vtype, vec_state_vl,
                         vec_state_vstart, vec_state_vxrm, vec_state_vxsat, vec_state_vill,
                         csr_hit, csr_illegal, csr_ill_kind, csr_misa, csr_mepc,
                         csr_mtval, csr_mideleg, csr_mie, csr_mip, csr_mcounteren,
                         csr_scounteren, csr_mxstatus, csr_sepc, csr_scause, csr_stval,
                         csr_mcycle, csr_mcountinhibit, csr_lcofi, retire_fflags_we,
                         retire_fflags, retire_commit_valid, retire_commit_num,
                         // FPU 的 dispatch 级 dirty 只剩观测用途：mstatus.FS 的置脏
                         // 改由 `fp_wb_dirty`（真实写回）驱动，见 u_csr.i_fp_dirty。
                         fpu_fs_dirty};
  assign unused_bits6 = ^{retire_exc_tag, retire_exc_br_id, retire_exc_tval,
                         exec_br_exc_tval_hi,
                         retire_exc_epc, retire_intr_valid, retire_intr_tag,
                         retire_intr_redirect_pc, retire_intr_epc, retire_intr_cause,
                         retire_intr_to_s, retire_xret_tag, retire_xret_br_id,
                         retire_xret_redirect_pc, retire_sfence_tag, retire_sfence_va,
                         retire_sfence_asid, retire_sfence_all, retire_sfence_pc,
                         trap_flush, trap_xret_valid,
                         trap_xret_sret, trap_priv_illegal, trap_wfi_state,
                         trap_tval_q, sf_flush_req, sf_flush_va,
                         sf_flush_asid, sf_flush_all, sf_fence_i_req, sf_ready, sf_done,
                         csr_irq_pending, exec_sys_cmo_kind};  // I-634：QY_CMO_WIRE=0 时只作观测

  logic unused_bits7;
  logic unused_bits8;

  assign unused_bits7 = ^{fc_flush_valid, fc_flush_kind, fc_flush_br_id, fc_flush_src,
                         fc_redirect_valid, fc_redirect_pc, fc_ren_flush_valid,
                         fc_ren_flush_kind, fc_ren_flush_tag, fc_mmu_sfence_valid,
                         fc_mmu_sfence_va, fc_mmu_sfence_asid, fc_mmu_sfence_all,
                         wb_arb_same_preg, wb_arb_int_cnt, wb_arb_fp_cnt,
                         wb_arb_int_wr_en, wb_arb_int_wr_addr, wb_arb_int_wr_data,
                         wb_arb_csr_valid, wb_arb_csr_wr_addr, wb_arb_csr_rob,
                         wb_arb_csr_en, wb_arb_csr_addr, wb_arb_lsq_valid,
                         wb_arb_lsq_tag, wb_arb_lsq_data, wb_arb_lsq_is_fp,
                         wb_arb_lsq_is_store};
  assign unused_bits8 = ^{l2_sync_ack, l2_init_done, l2_bypass, l2_busy, l2_evt_hit,
                         l2_evt_miss, l2_evt_bank_conflict, l2_evt_mshr_full,
                         l2_evt_refill, l2_evt_wb_err, l2_evt_wb_dirty,
                         l2_evt_ecc_corr, l2_evt_ecc_uncorr, l2_evt_pf_issue,
                         l2_evt_pf_useful, l2_err_refill, l2_err_pf, l2_err_wb,
                         l2_err_cmo, l2_err_code, l2_ciu_req_ready, l2_ciu_rsp_valid,
                         l2_ciu_rsp_state, l2_ciu_rsp_hit, l2_ciu_rsp_data,
                         l2_l1i_rsp_id, itlb_resp_cause, itlb_resp_attr,
                         mmu_dtlb_req_ready, mmu_dtlb_resp_valid, mmu_dtlb_resp_pa,
                         mmu_dtlb_resp_perm, mmu_dtlb_resp_fault, mmu_dtlb_resp_cause,
                         mmu_dtlb_resp_tval, mmu_dtlb_resp_attr, mmu_sfence_busy,
                         mmu_ptw_req_valid, mmu_ptw_req_pa, mmu_ptw_req_amo,
                         mmu_ptw_req_wdata, mmu_evt_itlb_miss, mmu_evt_dtlb_miss,
                         mmu_evt_l2tlb_miss, mmu_evt_ptw_busy, mmu_tlb_busy,
                         mmu_parity_err, fe_loop_valid, fe_loop_pc, fe_loop_inst,
                         fe_loop_len, fe_loop_next_pc, fe_fetch_pkt, dbg_halt_i,
                         wb_arb_ser_done, wb_arb_csr_wdata, wb_arb_csr_wdata_o};

  logic unused_bits9;
  assign unused_bits9 = ^{csr_mhint[63:3], exec_br_id[1], exec_br_taken[1],
                          exec_br_target[1], rob_head_ext[8], rob_csr_addr,
                          ren_wb_ready, trap_xret_pc[63:39], trap_vector64[63:39],
                          csr_satp[43:40], csr_satp[11:0],
                          csr_menvcfg[63], csr_menvcfg[60:0]};

  logic unused_bits10;
  // 调试接线的剩余无消费者项（其余已接真实消费者：dp c/dcsr/prv/step/stepie/
  // stopcount/ebreak_en/dscratch0 见 15b）。`csr_dbg_dscratch1` 只写不读；
  // `csr_dbg_mprven`/`csr_dbg_mem_prv` 等 LSU 的调试访存特权口（后续接线）。
  assign unused_bits10 = ^{csr_dbg_dcsr, csr_dbg_dscratch1, csr_dbg_mprven,
                           csr_dbg_mem_prv, dbg_pb_ready, dbg_pb_abort,
                           dbg_pb_busy, dbg_reg_addr_i[15:12],
                           dbg_trig_bp, dbg_trig_hit_idx,
                           dbg_tdata1, dbg_tdata2};

  logic unused_ok;
  assign unused_ok = ^{unused_bits0, unused_bits1, unused_bits2, unused_bits3,
                       unused_bits4, unused_bits5, unused_bits6, unused_bits7,
                       unused_bits8, unused_bits9, unused_bits10};

`ifndef SYNTHESIS
  // ---- 复位向量引脚（I-03）----------------------------------------------
  // 指令必须 2 B 对齐，且本核 VA 只有 VA_W 位：高位非 0 会被截断成另一个地址，
  // 集成错误必须当拍可见（而不是取指到无关位置）。
  always_comb begin
    assert (boot_pc_eff[0] == 1'b0)
      else $error("boot_pc_i=%h must be 2-byte aligned", boot_pc_eff);
    assert (boot_pc_eff[63:VA_W] == '0)
      else $error("boot_pc_i=%h exceeds the %0d-bit VA", boot_pc_eff, VA_W);
  end

  // ---- 唤醒 / 实际 PRF 写一致性（I-55 审计的机检部分）----------------------
  // 生产者可以置位"就绪"的每一条路径都必须与真正写进 PRF 阵列的那一拍、那个
  // preg 完全对应：
  //   唤醒集 = {issue_wb_valid[k], issue_wb_tag[k]}（IQ wake + rename ready bitmap
  //            都由它置位）；
  //   写集   = exec_bypass_*（exec_top 的真实 int 写总线，含 x0 抑制）
  //          ∪ fp_wr_en/addr（wb_arb 的 fp 写口，与唤醒同源）。
  // 两个方向都要相等：
  //   唤醒 ⊄ 写  ⇒ 消费者被置 ready，但值永远不落阵列（读到上一代操作数）；
  //   写 ⊄ 唤醒  ⇒ 写回了但 ready 位不置，消费者永远等不到唤醒（死锁）。
  // 唯一允许的差集来源是 wb_arb 的同 preg 去重（另一条 lane 已写同一 preg），
  // 它在 PRF 里表现为"写口编号大者胜"，值可能不同 ⇒ 这里直接报错。
  bit qy_no_shadow;
  initial qy_no_shadow = $test$plusargs("no_shadow_prf");

  always_ff @(posedge clk_i) begin
    if (rst_n && !qy_no_shadow) begin
      for (int k = 0; k < 6; k++) begin
        // 合法例外：w3 上的 CSR/SYS（rd=x0 或非法）与异常分支只有"完成项"
        // 广播而没有 PRF 写（值永远不需要：它们要么无目的，要么在 W1 抛异常）。
        automatic logic no_wr_ok = 1'b0;
        if (k == 3) begin
          if (sys_valid && !exec_rd_valid)             no_wr_ok = 1'b1;
          else if (!sys_valid && exec_br_exc_valid[0]) no_wr_ok = 1'b1;
        end
        if (issue_wb_valid[k] && !no_wr_ok) begin
          automatic logic hit = 1'b0;
          for (int w = 0; w < PRF_INT_WR_PORTS; w++)
            if (exec_bypass_valid[w] && (exec_bypass_preg[w] == issue_wb_tag[k]))
              hit = 1'b1;
          if (!hit)
            $error("[wake/write] int wake preg=%0h (lane %0d) has no matching PRF write this cycle",
                   issue_wb_tag[k], k);
        end
      end
      for (int w = 0; w < PRF_INT_WR_PORTS; w++) begin
        if (exec_bypass_valid[w]) begin
          automatic logic hit = 1'b0;
          for (int k = 0; k < 6; k++)
            if (issue_wb_valid[k] && (issue_wb_tag[k] == exec_bypass_preg[w]))
              hit = 1'b1;
          if (!hit)
            $error("[wake/write] int PRF write w%0d preg=%0h has no wake/ready update this cycle",
                   w, exec_bypass_preg[w]);
        end
      end
      for (int w = 0; w < PRF_FP_WR_PORTS; w++) begin
        if (fp_wr_en[w] && !issue_wb_valid[6+w])
          $error("[wake/write] fp PRF write fw%0d preg=%0h has no wake this cycle",
                 w, fp_wr_addr[w]);
        if (issue_wb_valid[6+w] && !fp_wr_en[w])
          $error("[wake/write] fp wake (lane %0d) has no PRF write this cycle", 6+w);
      end
      if (|wb_arb_same_preg)
        $error("[wake/write] wb_arb same-preg dedup fired (%b): PRF port order decides data but wake/ROB use the lower lane",
               wb_arb_same_preg);
    end
  end
`endif

  // =========================================================================
  // I-98 不变量（SIM，正式断言）：写回 preg 属主一致 + 冲刷作废
  //   判据只依赖**功能路径**上的两张表（不是诊断影子）：
  //     `wb_tag_preg_q[256][9]`  rename 分配给该 ROB tag 当前一代的目的 preg
  //     `wb_dead_tag_q[255:0]`   flush 置位年轻 tag、rename 重新分配清位
  //     (1) 任一 int 完成 lane 的 (preg, tag) 必须与属主表一致（同 preg 不同 tag
  //         抢写 = 旧代迟到写回 / preg 别名）；
  //     (2) tag 进入新的一代时，若仍有**同 tag 同 preg** 的写 PRF 完成在途
  //         （FIFO / ncwb / ncld / lsu_wb_*），(tag,preg) 判据无法区分新旧代 ⇒ 报错；
  //     (3) 完成 FIFO 里不得存在"已被 flush 作废"的存活槽（冲刷作废未生效）。
  // =========================================================================
`ifndef SYNTHESIS
  always_ff @(posedge clk_i) begin
    if (rst_n) begin
      for (int w = 0; w < 6; w++) begin
        if (issue_wb_valid[w]) begin
          automatic logic [8:0] pp = issue_wb_tag[w];
          // I-110：写回 preg 可以是该 tag 的第一或第二目的（成对 load 两笔）
          if ((pp != wb_tag_preg_q[wb_arb_rob_tag[w]][8:0]) &&
              (pp != wb_tag_preg_q[wb_arb_rob_tag[w]][17:9]))
            $error("[I98 preg-alias] w=%0d preg=%0d tag=%0d owner_preg=%0d val=%h",
                   w, pp, wb_arb_rob_tag[w], wb_tag_preg_q[wb_arb_rob_tag[w]][8:0],
                   wb8_data[w]);
        end
      end
      for (int l = 0; l < CORE_WIDTH; l++) begin
        if (ren_valid[l] && ren_ready && (ren_uop[l].dst_preg[0] != '0) &&
            (wb_tag_preg_q[ren_uop[l].rob_tag][8:0] != ren_uop[l].dst_preg[0])) begin
          automatic logic [7:0] tt = ren_uop[l].rob_tag;
          automatic logic [8:0] pp = ren_uop[l].dst_preg[0];
          automatic bit stale =
              (lsu_fifo_v_q[0] && !lsu_fifo_st_q[0] &&
               (lsu_fifo_q[0].rob_tag == tt) && (lsu_fifo_q[0].dst_preg == pp)) ||
              (fpld_fifo_v_q[0] && (fpld_fifo_q[0].tag == tt) &&
               ({1'b0, fpld_fifo_q[0].preg} == pp)) ||
              (u_lsu.ncwb_vld_q && (u_lsu.ncwb_tag_q == tt) &&
               (u_lsu.ncwb_dst_preg_q == pp)) ||
              (u_lsu.ncld_pend_q && (u_lsu.ncld_tag_q == tt) &&
               (u_lsu.ncld_dst_preg_q == pp)) ||
              (lsu_wb_valid[0] && !lsu_wb_is_store[0] &&
               (lsu_wb_tag[0] == tt) && (lsu_wb_dst_preg[0] == pp)) ||
              (lsu_wb_valid[1] && !lsu_wb_is_store[1] &&
               (lsu_wb_tag[1] == tt) && (lsu_wb_dst_preg[1] == pp));
          if (stale)
            $error("[I98 window] tag=%0d preg=%0d reallocated with an indistinguishable stale completion in flight",
                   tt, pp);
        end
      end
      for (int i = 0; i < LSU_WB_D; i++)
        if (lsu_fifo_v_q[i] && wb_dead_tag_q[lsu_fifo_q[i].rob_tag])
          $error("[I98 stale-wb] int FIFO slot %0d tag=%0d survives its flush",
                 i, lsu_fifo_q[i].rob_tag);
      for (int i = 0; i < FP_LD_D; i++)
        if (fpld_fifo_v_q[i] && wb_dead_tag_q[fpld_fifo_q[i].tag])
          $error("[I98 stale-wb] fp FIFO slot %0d tag=%0d survives its flush",
                 i, fpld_fifo_q[i].tag);
    end
  end
`endif

  // =========================================================================
  // I-180 常开断言：中断采信点 + epc（`SIM`，不用 plusarg 开关）
  //   规则见 openpif_rob 文件头「中断 epc」与下方 `u_trap.i_irq_valid` 的注释。
  // =========================================================================
`ifndef SYNTHESIS
  // 规则 1（采信点）：中断只能在退休边界采信 —— trap 入口拍必须同时是 retire 的
  //   中断脉冲（= flush_ctrl 的中断源）。旧实现把 `csr_irq_valid`（mip&mie 电平）
  //   直接喂 trap，mepc 会在任意拍被写；若那拍 ROB 正在全截断（kind=10）或 head
  //   已是错路径项，mepc 就落到死路径上（I-180 实测 mepc=ret 的顺序后继）。
  always_ff @(posedge clk_i) begin
    if (rst_n && trap_valid && trap_intr && !retire_intr_valid)
      $error("I-180: interrupt trap entry outside a retire boundary (epc=%h)",
             trap_epc);
  end
  // 规则 2（epc）：被中断指令的 arch next-PC。本拍有在飞 mispredict 且其截断点比
  //   「本拍提交后的 ROB 头」更老时，错的项已被判死路径 ⇒ epc 必须是 redirect 目标。
  always_ff @(posedge clk_i) begin
    if (rst_n && retire_intr_valid && fc_flush_valid && (fc_flush_kind == 2'b01) &&
        openpif_rename_pkg::tag_younger(rob_head_ext[7:0] + 8'(ret_num),
                                        fc_flush_tag) &&
        (trap_epc !== fc_redirect_pc))
      $error("I-180: irq epc %h is a dead-path PC, arch next-PC is %h (flush tag %0d head %0d num %0d)",
             trap_epc, fc_redirect_pc, fc_flush_tag, rob_head_ext[7:0], ret_num);
  end
`endif

  // =========================================================================
  // 调试 halt 常开断言（与 I-180 并列；`SIM`，不用 plusarg 开关）
  //   I-185 纪律：全部在时钟沿求值（`always_ff` + 上拍采信的信号）。
  // =========================================================================
`ifndef SYNTHESIS
  // 规则 1（采信点）：haltreq/resethaltreq/step 的调试进入只能发生在退休边界
  //   （本拍有提交）或机器本来就空（没有边界可等）。与 I-180 的中断采信点同源。
  always_ff @(posedge clk_i) begin
    if (rst_n && dbg_entry && !dbg_ebreak_entry &&
        !((retire_commit_num != '0) || (rob_count == 9'd0)))
      $error("DBG: halt accepted outside a retire boundary (commit=%0d rob=%0d)",
             retire_commit_num, rob_count);
  end
  // 规则 2（dpc）：非 ebreak 进入时 `dpc` 必须等于架构下一条 PC（`ret_next_pc`，
  //   与中断 epc 同一口径）；ebreak 进入时 dpc = ebreak PC + 指令长度。
  always_ff @(posedge clk_i) begin
    if (rst_n && dbg_entry) begin
      if (!dbg_ebreak_entry && (dbg_entry_pc !== ret_next_pc))
        $error("DBG: dpc %h != arch next-PC %h", dbg_entry_pc, ret_next_pc);
      if (dbg_ebreak_entry && (dbg_entry_pc !== dbg_ebreak_next_pc))
        $error("DBG: ebreak dpc %h != pc+len %h", dbg_entry_pc, dbg_ebreak_next_pc);
    end
  end
  // 规则 3（隔离）：Debug Mode 期间退休的指令**必须**是注入指令（PB 地址区间）——
  //   证明"前端冻结 + 在飞项全清"真的把真实指令挡在调试窗口之外。
  always_ff @(posedge clk_i) begin
    if (rst_n && (dbg_state_q == DBG_HALTED) && (ret_num != '0) && !dbg_in_pb_retire)
      $error("DBG: a non-injected instruction retired in Debug Mode (pc=%h)",
             ret_entry[0].pc);
  end
  // 规则 4（抽象访问）：GPR 的读/写必须走 PB 注入（`dbg_seq_act_q`）；CSR 走提交口。
  //   例外是 x0（读恒 0/写忽略），由接入口直接回执。
  always_ff @(posedge clk_i) begin
    if (rst_n && dbg_reg_vld_i && (dbg_state_q == DBG_HALTED) &&
        !dbg_reg_is_csr_i && (dbg_reg_addr_i[4:0] != 5'd0) && !dbg_acc_q)
      assert (dbg_seq_ph_q == 4'd0)
        else $error("DBG: abstract GPR access while a micro-sequence is in flight");
  end
`endif

  // =========================================================================
  // FC-08（SC-ILEN）：`uop_t.len`/`rvc` **有意不过 IQ** 的 by-design 契约
  //   审计结论（全部架构相关长度消费者）：分支链接值/顺序后继（`ebr_len`）、
  //   ROB 串行指令的 arch next-PC（中断 epc / CSR·fence.i 重取）、debug ebreak
  //   的 dpc、BPU 训练 RVC 位 —— 全部已按透传的**原始指令字** `inst[1:0]` 派生；
  //   而 `fence.i` 的重取 PC 是硬编码 `pc+4`（fence.i 无 16 b 编码，长度恒 4）。
  //   因此 `len`/`rvc` 不进 IQ 是完备的：长度是 `inst` 的纯函数（RISC-V：
  //   `inst[1:0] != 2'b11` ⇔ 16 b；`uop.inst` 是取指原文、RVC 不展开），再传
  //   一份只会引入双源分歧（I-30/I-35 的根因正是"派生缺失 ⇒ 按 4 B 算"）。
  //   下面把契约钉成四条常开断言（不需要 plusarg）：
  //     (a) 派发口：decode 权威 `uop.len` == `inst[1:0]` 派生值（同一函数在
  //         dispatch 口仍成立 ⇒ 该派生对整条流水线无损）；
  //     (b) 发射口：BR lane 的 `ebr_len` == IQ sideband 原始 `inst[1:0]` 派生值
  //         （sideband `inst` 未被改写/展开）；
  //     (c) 退休口：JAL/JALR/C.JALR 写入 ra 的链接值 == pc + 派生长度
  //         （RVC=2、32 b=4；I-30 的 2 mod 4 返回点）；
  //     (d) 退休口：相邻提交项（前一条非分支/非串行/无异常）的 PC 差 == 派生长度，
  //         且所有指令起点 2 B 对齐（IALIGN=16：32 b 允许落在 4k+2，不查 pc[1]）。
  // =========================================================================
`ifndef SYNTHESIS
  // 函数入参是全宽 `inst`（编码判据只用低 2 位 / opcode / rd），未用位不是遗漏字段。
  /* verilator lint_off UNUSEDSIGNAL */
  // `inst[1:0]` → 字节长度（RISC-V：低 2 位 != 2'b11 ⇔ 16 b 指令）。
  function automatic logic [2:0] sc_ilen_bytes(input logic [31:0] inst);
    sc_ilen_bytes = (inst[1:0] != 2'b11) ? 3'd2 : 3'd4;
  endfunction
  // `inst[1:0]` → `uop.len` 同编码（`2'd2`=2 B / `2'd0`=4 B）。
  function automatic logic [1:0] sc_len_code(input logic [31:0] inst);
    sc_len_code = (inst[1:0] != 2'b11) ? 2'd2 : 2'd0;
  endfunction
  // 本指令是否控制转移（从**原始编码**判定，不依赖 uop.is_branch —— replay 重发
  // 路径的 uop 可能不带该位，用它会把 c.j 误判成顺序指令）。
  function automatic logic sc_is_ctrl(input logic [31:0] inst);
    if (inst[1:0] != 2'b11) begin
      case (inst[15:13])
        3'b101: sc_is_ctrl = 1'b1;                 // c.j
        3'b110, 3'b111: sc_is_ctrl = 1'b1;         // c.beqz / c.bnez
        3'b100: sc_is_ctrl = (inst[6:2] == 5'd0);  // c.jr / c.jalr（c.mv/c.add 不算）
        default: sc_is_ctrl = 1'b0;
      endcase
    end else begin
      sc_is_ctrl = (inst[6:0] == 7'h6f) ||         // JAL
                   (inst[6:0] == 7'h67) ||         // JALR
                   (inst[6:0] == 7'h63);           // BRANCH
    end
  endfunction
  // 本指令是否把链接值写入 ra：32 b JAL/JALR（rd=x1）与 RV64 C.JALR（rd 隐式 x1）。
  // 注意 RV64 没有 C.JAL（quadrant 1 的 001 是 C.ADDIW），故只认 C.JALR。
  function automatic logic sc_writes_link(input logic [31:0] inst);
    case (inst[1:0])
      2'b11:   sc_writes_link = ((inst[6:0] == 7'h6F) || (inst[6:0] == 7'h67)) &&
                                (inst[11:7] == 5'd1);
      2'b10:   sc_writes_link = (inst[15:12] == 4'b1001) &&   // funct4 = C.JALR
                                (inst[6:2]   == 5'd0)  &&    // rs2 = 0 ⇒ rd 隐式 x1
                                (inst[11:7]  != 5'd0);       // rs1 ≠ 0（排除 C.EBREAK）
      default: sc_writes_link = 1'b0;
    endcase
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // (a) 派发口：`uop.len` 与原始指令字自洽（取指异常 lane 的 inst 不可信，排除）。
  always_ff @(posedge clk_i) begin
    if (rst_n) begin
      for (int l = 0; l < DISP_W; l++) begin
        if (ren_valid[l] && ren_ready && !ren_uop[l].exc_valid) begin
          automatic logic [1:0] want = sc_len_code(ren_uop[l].inst);
          if (ren_uop[l].len !== want)
            $error("[SC-ILEN a] dispatch lane%0d pc=%h inst=%h: uop.len=%0d != inst[1:0]-derived %0d",
                   l, ren_uop[l].pc, ren_uop[l].inst, ren_uop[l].len, want);
        end
      end
    end
  end

  // (b) 发射口：BR lane 的长度只由 IQ sideband 的原始指令字派生。
  always_ff @(posedge clk_i) begin
    if (rst_n && issue_valid[3] && (issue_uop[3].fu == FU_BR) &&
        !issue_uop[3].exc_valid) begin
      automatic logic [2:0] want = sc_ilen_bytes(issue_uop[3].inst);
      if (ebr_len[0] !== want)
        $error("[SC-ILEN b] issue pc=%h inst=%h: ebr_len=%0d != inst[1:0]-derived %0d",
               issue_uop[3].pc, issue_uop[3].inst, ebr_len[0], want);
    end
  end

  // (c) 退休口：链接值 = pc + 派生长度（RVC 的 ra 必须落在 2 mod 4 的返回点）。
  always_ff @(posedge clk_i) begin
    if (rst_n) begin
      for (int l = 0; l < CORE_WIDTH; l++) begin
        if (ret_valid[l] && (l < int'(ret_num)) &&
            (ret_entry[l].dst_arch[0] == 5'd1) && sc_writes_link(ret_entry[l].inst)) begin
          automatic logic [63:0] want =
              {{(64 - VA_W){ret_entry[l].pc[VA_W-1]}}, ret_entry[l].pc} +
              {61'd0, sc_ilen_bytes(ret_entry[l].inst)};
          if (trc_wb_data_q[ret_entry[l].rob_tag] !== want)
            $error("[SC-ILEN c] pc=%h inst=%h: link value %h != pc+%0d = %h",
                   ret_entry[l].pc, ret_entry[l].inst,
                   trc_wb_data_q[ret_entry[l].rob_tag],
                   sc_ilen_bytes(ret_entry[l].inst), want);
        end
      end
    end
  end

  // (d) 退休口：程序序 PC 推进与架构对齐。
  //     对齐口径 = IALIGN=16：所有指令起点只需 2 B 对齐；32 b 指令**允许**落在
  //     4k+2（crt0_hp 的 `c.lui` 后就有一条 `csrs mstatus` 在 0x…a，属合法编码，
  //     不是长度错误）——所以这里只查 pc[0]，不查 32 b 的 pc[1:0]。
  always_ff @(posedge clk_i) begin
    if (rst_n) begin
      for (int l = 0; l < CORE_WIDTH; l++) begin
        if (ret_valid[l] && (l < int'(ret_num)) && !ret_entry[l].exception) begin
          if (ret_entry[l].pc[0])
            $error("[SC-ILEN d] pc=%h inst=%h: 指令起点必须 2 B 对齐（IALIGN=16）",
                   ret_entry[l].pc, ret_entry[l].inst);
        end
      end
      // 相邻提交项：非分支/非串行/无异常的指令，其顺序后继必须是 pc + len
      // （控制转移在架构上是新 PC 而不是"推进"；串行项让 ROB 在它之后截断）。
      for (int l = 0; l < CORE_WIDTH - 1; l++) begin
        if (ret_valid[l] && ((l + 1) < int'(ret_num)) && ret_valid[l+1] &&
            !sc_is_ctrl(ret_entry[l].inst) && !ret_entry[l].serializing &&
            !ret_entry[l].exception) begin
          automatic logic [VA_W-1:0] want =
              ret_entry[l].pc + VA_W'(sc_ilen_bytes(ret_entry[l].inst));
          if (ret_entry[l+1].pc !== want)
            $error("[SC-ILEN d] pc=%h inst=%h → next pc=%h, expected pc+%0d=%h",
                   ret_entry[l].pc, ret_entry[l].inst, ret_entry[l+1].pc,
                   sc_ilen_bytes(ret_entry[l].inst), want);
        end
      end
    end
  end
`endif

  // =========================================================================
  // SYS-10（SC-SLEEP）：WFI 睡眠闭环契约（SIM-only）
  //   1) 睡眠期间不得有任何指令提交 —— `ret_ready` 冻结 ROB 的直接后果；
  //   2) `core_sleep_o` 与内部状态一致：wfi 态 且 无唤醒事件待决；
  //   3) 有 wfi 态却无 sleep 请求 ⇔ 唤醒事件已待决（不允许"假醒"）；
  //   4) 睡眠只能由**已提交**的 wfi 进入（错误路径的 wfi 不许让核假睡）；
  //   5) 唤醒后有界拍内必须恢复推进（提交 / 重定向 / trap），否则就是唤醒丢指令。
  // =========================================================================
`ifndef SYNTHESIS
  localparam int unsigned WAKE_PROGRESS_MAX = 4096;
  logic       wfi_cmt_witness_q;   // 见过一次 wfi 提交且尚未退出 wfi 态
  logic [12:0] wake_wait_q;
  logic       sleep_d_q;
  // SYS-10 的**独立参考**（不经过 `trap_sleep` 这根线）：
  //   `u_trap.wfi_q` 是 wfi 状态寄存器本身，`i_irq_pending/i_dbg_req` 是它的唤醒入口。
  //   为什么必须绕开 `trap_sleep`：`core_sleep_o ≡ trap_sleep ≡ wfi_q && !irq && !dbg`
  //   是同一条定义的两次展开，用它做判据的断言永远为真（CodeReview M2）。
  logic       s10_wfi_q, s10_irq_req, s10_dbg_req;
  assign s10_wfi_q   = u_trap.wfi_q;
  assign s10_irq_req = u_trap.i_irq_pending;
  assign s10_dbg_req = u_trap.i_dbg_req;

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      sleep_d_q         <= 1'b0;
      wake_wait_q       <= 13'd0;
      wfi_cmt_witness_q <= 1'b0;
    end else begin
      sleep_d_q <= trap_sleep;
      if (retire_wfi_commit)        wfi_cmt_witness_q <= 1'b1;
      else if (!trap_wfi_state)     wfi_cmt_witness_q <= 1'b0;
      if (trap_sleep)               wake_wait_q <= 13'd0;
      else if (retire_commit_valid || trap_valid || fc_flush_valid)
                                    wake_wait_q <= 13'd0;
      else if (sleep_d_q)           wake_wait_q <= 13'd1;
      else if (wake_wait_q != 13'd0) wake_wait_q <= wake_wait_q + 13'd1;
    end
  end

  always_ff @(posedge clk_i) begin
    if (rst_n) begin
      // (1) 独立参考下的等价断言：左边是单一输出，右边是 u_trap 的**寄存器与入口**，
      //     不经 `o_sleep` 这级 assign ⇒ 门控被改动（=0 / 反相 / 换条件）即红。
      //     旧的三条（`core_sleep_o |-> !trap_wfi_state`、`|-> !irq && !dbg`、
      //     `wfi_state && !core_sleep_o |-> irq || dbg`）是 `trap_sleep` 定义的
      //     重述（`core_sleep_o ≡ trap_sleep ≡ wfi_q && !irq_pending && !dbg_req`），
      //     代数上恒假 ⇒ 假绿，已删除。
      if (core_sleep_o !== (s10_wfi_q && !s10_irq_req && !s10_dbg_req))
        $error("SYS-10: core_sleep_o=%b != (u_trap.wfi_q=%b && !irq_pending=%b && !dbg_req=%b)",
               core_sleep_o, s10_wfi_q, s10_irq_req, s10_dbg_req);
      if (core_sleep_o && retire_commit_valid)
        $error("SYS-10: %0d instruction(s) committed while core_sleep_o is high",
               {59'd0, retire_commit_num});
      if (core_sleep_o && !wfi_cmt_witness_q)
        $error("SYS-10: entered sleep without a committed wfi");
      if ((wake_wait_q == 13'(WAKE_PROGRESS_MAX)) && !trap_sleep)
        $error("SYS-10: no retire/redirect/trap within %0d cycles after wake",
               WAKE_PROGRESS_MAX);
    end
  end
`endif

  // =========================================================================
  // SYS-11（SC-SLEEP）：`clk_en_o[3:0]` 四域门控钩子（SIM-only）
  //   1) `trap_sleep` 当拍四域全关；
  //   2) 唤醒后**恰好**两拍全关（唤醒当拍 + 下一拍），第 3 拍四域全开；
  //   3) 除「睡眠中 / 唤醒去抖窗口」外一律全开（不得凭空门控时钟）。
  //   参考模型：门控当且仅当 `trap_sleep` 的当前值或前两拍任一拍为 1（即
  //   睡眠当拍 + 唤醒后两拍窗口）。检查全部用**上一拍**采样值比对，避免与
  //   组合逻辑在时钟沿的求值顺序耦合。
  // =========================================================================
`ifndef SYNTHESIS
  logic s11_sleep_d1_q;
  logic s11_sleep_d2_q;

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      s11_sleep_d1_q <= 1'b0;
      s11_sleep_d2_q <= 1'b0;
    end else begin
      s11_sleep_d1_q <= trap_sleep;
      s11_sleep_d2_q <= s11_sleep_d1_q;
    end
  end

  // 时钟沿上比对上拍：`trap_sleep`/`clk_en_o` 的读值是上一拍值，`s11_sleep_d1_q`
  // = 上上拍、`s11_sleep_d2_q` = 上上上拍。
  always_ff @(posedge clk_i) begin
    if (rst_n) begin
      if ((trap_sleep || s11_sleep_d1_q || s11_sleep_d2_q) && (clk_en_o != 4'b0000))
        $error("SYS-11: clk_en_o=%b not fully gated in the sleep/wake-debounce window",
               clk_en_o);
      if (!(trap_sleep || s11_sleep_d1_q || s11_sleep_d2_q) && (clk_en_o != 4'b1111))
        $error("SYS-11: clk_en_o=%b gated outside sleep/wake debounce (expected 4'b1111)",
               clk_en_o);
    end
  end
`endif

  // =========================================================================
  // I-184 常开断言：`ftq_id` 饥饿必须有解释
  //   旧行为：E1 mispredict 当拍 FTQ 完全不知情，窗口满 8/8 时 `alloc_ready=0` ⇒
  //   `f1_hold`（= `f1_valid & ~ftq_alloc_ready`）=1，重定向目标组拿不到 id，只能等
  //   rename 逐组归还（R3≈1.62 / `ibuf p50=3`）。规则：**只要本次截断判出"存活
  //   只有全清（trap/fence.i，`flush_all_i`）允许不 ready。（执行级提前回收的
  //   squash 边界版本因 `FTQ ledger` 不变量未解而作废，见上。）
  // =========================================================================
`ifndef SYNTHESIS
  always_ff @(posedge clk_i) begin
    // I-184（常开，保留）：按 id 作废了至少一组 ⇒ 重定向目标组本拍必须能拿到 id
    //   （`pc_gen` 在重定向拍申请；拿不到就是 F1 `f1_hold` 的 refill 饥饿）。
    //   `FTQ_FLOW_REG=1`（I-195 断环）在就绪锥里保留 `redir_valid_i`，故本条不豁免。
    if (rst_n && fe_redirect_valid && (ftq_kill_cnt != 4'd0) && !ftq_alloc_ready)
      $error("I-184: redirect killed %0d groups but no id is ready (count=%0d redir_id=%0d)",
             ftq_kill_cnt, ftq_count, ftq_redir_id);
  end
`endif

  // synopsys translate_off
`ifndef SYNTHESIS
  // ---- I-198 现场探针：异常广播 + trap 落地快照（只读；`+traps` 或常开？见下）-----
  //   目的：拿到 **cause=2 那一次 trap 的 mepc/mtval**（现有日志只有 run 末尾快照）。
  //   两路打印：
  //     (1) `|rob_exc_valid`：异常提交当拍，逐 lane 打 cause/tval（谁报的）；
  //     (2) `csr_mcause` 变化时：trap 落地后的 `mepc/mcause/mtval/mstatus`
  //         —— `mepc` 即**故障 PC**，这是判断"是不是 0x800000fc"的关键。
  //   最多 32 条，随 run 直接可读；不改变任何行为。
  integer   tcnt;
  logic [63:0] mcause_q_probe;
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      tcnt          <= 0;
      mcause_q_probe<= '0;
    end else begin
      if (|rob_exc_valid) begin
        for (int l = 0; l < 8; l++) begin
          if (rob_exc_valid[l] && (tcnt < 32)) begin
            tcnt <= tcnt + 1;
            if ($test$plusargs("trapdbg")) $display("[traps] n=%0d src=rob lane=%0d pc=0x%0h cause=%0h tval=0x%0h mepc=0x%0h mstatus=0x%0h",
                     tcnt, l, csr_mepc, {59'd0, rob_exc_cause[l]}, {rob_exc_tval_hi[l], rob_exc_tval[l]},
                     csr_mepc, csr_mstatus);
          end
        end
      end
      if (csr_mcause != mcause_q_probe) begin
        mcause_q_probe <= csr_mcause;
        if ($test$plusargs("trapdbg")) $display("[traps] n=%0d src=csr  pc=0x%0h cause=%0h tval=0x%0h mepc=0x%0h mstatus=0x%0h",
                 tcnt, csr_mepc, csr_mcause, csr_mtval, csr_mepc, csr_mstatus);
      end
    end
  end
`endif
  // synopsys translate_on
  // =========================================================================
  // 集中式性能监控（SIM-only，不入综合）
  //   · 计数器与一致性断言常开；只有 `+perfmon` 打开时模块每 100k 拍打一行
  //     `[perfmon]`，终值由 TB 在 do_report 里按层次读计数器后打印。
  //   · 本块**不新增可综合端口**，且整段在 DC 读入时被 `ifndef SYNTHESIS` 去掉
  //     ⇒ 网表与本改动前逐位相同。
  //   · 这里只用 **core_top 层可见**的信号（不做任何跨模块层次引用）：任何对 DUT
  //     内部信号的跨模块引用都会扰动 VCS 的调度顺序，把 `openpif_f1_pred_sel.sv`
  //     里既有的断言竞态暴露出来（7 个变体的实验见 perfmon.md §4.5）。
  //     `ibuf 占用 / ready_noissue / fwd` 三个量因此由 TB 以 `*_tb` 字段补进同一行。
  //   · 口径与 TB 的 `+wh2/+fe3/+lu/+fe_probe` 逐条对齐（对照表见
  //     rtl/core/openpif_perfmon.sv 文件头与 spec/design/microarch/perfmon.md）。
  // =========================================================================
`ifndef SYNTHESIS
  logic [1:0]  perf_e1_cls;
  logic [9:0]  perf_iq_occ;
  logic        perf_issue_grant;
  // "本拍有发射"：用 issue_top 的输出 `issue_valid`（= `grant_masked & !redirect`）。
  // `+wh2` 的口径是 `|grant_masked`（redirect 门控**之前**），两者只在"重定向拍同时
  // 有 grant"时有差：i10 实测 95932 个广播拍里只有 3438 拍 grant_masked 为 0，
  // 因此这 92494 拍在 `+wh2` 里落在 `issue` 桶、在本模块里落在 `redir_cyc` 桶。
  // 精确换算式与逐项差值见 spec/design/microarch/perfmon.md §4.3（不计这些拍时
  // 其余桶逐项相等）。`grant_masked` 的跨模块读会扰动 VCS 调度（§4.5），故不取。
  always_comb perf_issue_grant = |issue_valid;

  // IQ 占用积分：`free_o` 是"空闲槽数（本拍离队的槽算可用）"⇒ 占用 = 深度 − 空闲，
  // 与 `openpif_iq` 的 `busy = valid & ~fire_mask` 同口径。
  always_comb begin
    perf_iq_occ = (10'(openpif_issue_pkg::IQ_ALU_N)    - 10'(iq_free[0]))
                + (10'(openpif_issue_pkg::IQ_MULDIV_N) - 10'(iq_free[1]))
                + (10'(openpif_issue_pkg::IQ_BR_N)     - 10'(iq_free[2]))
                + (10'(openpif_issue_pkg::IQ_FP_N)     - 10'(iq_free[3]))
                + (10'(openpif_issue_pkg::IQ_MEM_N)    - 10'(iq_mem_free));
  end

  // E1 误预测分支的类别：BR 分区 side-band 的 op（与 `bpu_e1_btype` 同源），
  // JALR 再按 `is_ret` 分成 ret / 非 ret。
  always_comb begin
    perf_e1_cls = 2'd0;                                  // 条件分支
    if (ebr_op[0] == BR_JAL)        perf_e1_cls = 2'd1;  // jal
    else if (ebr_op[0] == BR_JALR)  perf_e1_cls = issue_uop[3].is_ret ? 2'd3 : 2'd2;
  end

  openpif_perfmon u_perfmon (
      .clk_i               (clk_i),
      .rst_n               (rst_n),
      .issue_grant_i       (perf_issue_grant),
      .rob_empty_i         (rob_count == 9'd0),
      .iq_empty_i          (issue_iq_empty),
      .redirect_i          (issue_redirect_valid),
      .flush_valid_i       (flush_valid),
      .redirect_misp_i     (ren_br_mispredict),
      .e1_redirect_i       (exec_redirect_valid),
      .rob_head_i          (rob_head_ext[7:0]),
      .rob_count_i         (rob_count),
      .flush_tag_i         (flush_tag),
      .retired_num_i       (retire_commit_num),
      .e1_misp_i           (exec_br_misp[0]),
      .e1_cls_i            (perf_e1_cls),
      // A2f：本拍 E1 间接误预测**结构上**不会置 PMU 0x08 的样本。0x08 = (jalr|ret)
      // **且目标不符**；预测 not-taken 时 `dec_lane` 把 pred_target 清 0，于是目标
      // 恰为 0（`jalr x0,0(...)`）的分支比对相等 ⇒ 无事件，但仍广播 SRC_MISP。
      // 判据与 bpu_top 的 `upd_target_diff_q` 逐位同源（pred_target vs target[VA_W-1:1]）。
      .e1_ind_noevt_i      (exec_br_misp[0] && (perf_e1_cls == 2'd2 || perf_e1_cls == 2'd3) &&
                            (ebr_pred_target[0][VA_W-1:1] == exec_br_target[0][VA_W-1:1])),
      // A2g：BPU 侧对**同一个 E1 样本**的合法丢弃口（`upd_vld_q <= e1_br_valid &
      // {2{~trap_flush}}`，见 flush_ctrl 的 @agent-caution：xret/trap/中断广播的同拍样本
      // 故意不进 PMU）。
      .e1_evt_squash_i     (bpu_trap_flush),
      .bpu_cond_misp_i     (bpu_pmu_evt[6]),      // 0x06 条件分支预测错（E1 解析口径）
      .bpu_ind_misp_i      (bpu_pmu_evt[8]),      // 0x08 间接分支预测错
      .iq_occ_i            (perf_iq_occ),
      .fe_stall_i          (pmu_fe_stall),
      .disp_valid_i        (back_disp_valid),
      .l1i_miss_i          (l1i_req_valid),
      .l1d_ld_miss_i       (lsu_evt_ld_miss),
      .l1d_st_miss_i       (lsu_evt_st_miss),
      .replay_i            (lsu_evt_replay),
      .lduse_i             (issue_lduse),
      // ---- bind 观测器的计数器值（只读 64 位量，不做逐信号层次引用）--------
      .fe_stall_fetch_i    (fe_f1_stall)
  );
`endif

endmodule
