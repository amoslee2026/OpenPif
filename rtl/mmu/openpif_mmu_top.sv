// openpif_mmu_top.sv — MMU 顶层：ITLB(32) + DTLB(48) + L2 TLB(1024) + 2×PTW + 失效队列
//
// 职责
//   1) 端口契约：ITLB 面向取指（F2 当拍请求/响应），DTLB 面向 LSU（2 load + 1
//      store/AMO，各端口独立请求/响应），响应携带 `pa/fault/cause/tval/perm/
//      cacheable/uncached`（`attr[5:0]`）；
//   2) 翻译引擎：uTLB 缺失 -> L2 TLB（3 拍）命中则回填 uTLB；再缺失 -> PTW 走查
//      （DTLB 优先），走查成功后同时填充 L2 TLB 与 uTLB；走查失败把 cause 回给
//      uTLB（memory.md §12 的两级 TLB 填充路径）；
//   3) 2 个 PTW 共享一个 PTE 访存口（走 L1D 请求 / AMO 通路），1 笔在途、DTLB
//      优先；应答按 owner 定向回送；
//   4) 失效：`sfence.vma` 与写 `satp` 进 4 项队列；序列先等三级 TLB 与两个 walker
//      排空（不再接受新查找），再单拍清 uTLB valid、启动 L2 TLB 扫描，扫描完成后
//      弹出队列；`satp` 写具有优先权且总是全表失效，扫描期间到达的 `satp` 写会
//      在其后追加一轮全表失效（不会被丢掉）；
//   5) 特权：DTLB 用 `MPRV ? MPP : priv` 的有效特权；取指侧忽略 MPRV；
//      `M` 态忽略 PTE 权限位但仍要求有效翻译（memory.md §12）。
//
// 时钟 / 复位
//   单时钟 `clk_i`；`rst_n_i` 异步置位、同步释放。全部状态机/项为 flop 或阵列。
//
// 关键不变量
//   I-1 翻译引擎同一时刻只有 1 笔 uTLB 缺失在服务（L2 查找 1 笔在途）；
//       DTLB 优先于 ITLB，L2 TLB 的 miss 才发起走查。
//   I-2 `sfence`/`satp` 期间 `*_req_ready=0`（经 `i_stall`），且失效只在三级
//       TLB 与 walker 全空后执行，不会把失效前的翻译填回。
//   I-3 `sfence_done_o` 是 1 拍脉冲；`sfence_busy_o` 覆盖入队到扫描完成。
//       队列头命令每轮只执行一次并在其完成拍弹出；`satp` 全表失效轮不弹队列；
//       任一 `satp` 写（包括扫描在途时到达的）都会执行一轮全表失效。
//   I-4 L2 TLB 与 PTW 的填充用 valid/ready 保持（L2 扫描期间背压）。
//
// @spec-ref spec/design/microarch/memory.md §12（MMU 组织、延时、A/D、Svnapot/PBMT）
// @spec-ref spec/design/microarch/memory.md §13（PMA/PMP 合成与 attr）
// @spec-ref spec/design/microarch/interface.md §3（LSU/TLB 端口职责）、§6（E2/F2 预算）
// @agent-caution 该顶层把 PTE 读写口当作 LSU L1D 的一个请求者；集成时必须在
//   `openpif_lsu` 的 L1D 端口仲裁中给 PTW 留出读口与 AMO 口，否则走查会饿死。
module openpif_mmu_top
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_mmu_pkg::*;
(
    input  logic                    clk_i,
    input  logic                    rst_n_i,
    // ---- satp / 特权 / menvcfg ---------------------------------------------
    input  logic [3:0]              i_satp_mode,
    input  logic [15:0]             i_satp_asid,
    input  logic [MMU_PPN_W-1:0]    i_satp_ppn,
    input  logic                    i_satp_wr,
    input  logic [1:0]              i_priv,
    input  logic                    i_mstatus_sum,
    input  logic                    i_mstatus_mxr,
    input  logic                    i_mstatus_mprv,
    input  logic [1:0]              i_mstatus_mpp,
    input  logic                    i_menvcfg_adue,
    input  logic                    i_menvcfg_pbmte,
    input  logic [2:0]              i_pmp_perm,
    // ---- sysmap / PMA -------------------------------------------------------
    input  logic [7:0][PA_W-13:0]   i_sysmap_base,
    input  logic [7:0][PA_W-13:0]   i_sysmap_mask,
    input  pma_attr_t [7:0]         i_sysmap_attr,
    // ---- ITLB（frontend F2，当拍请求/响应）---------------------------------
    input  logic                    itlb_req_valid_i,
    input  logic [VA_W-1:0]         itlb_req_va_i,
    output logic                    itlb_req_ready_o,
    output logic                    itlb_resp_valid_o,
    output logic [PPN_W-1:0]        itlb_resp_ppn_o,
    output logic [2:0]              itlb_resp_perm_o,
    output logic [1:0]              itlb_resp_fault_o,
    output logic [5:0]              itlb_resp_attr_o,
    output logic [4:0]              itlb_resp_cause_o,
    // ---- DTLB（LSU 2 load + 1 store/AMO）-----------------------------------
    input  logic [2:0]              dtlb_req_valid_i,
    output logic [2:0]              dtlb_req_ready_o,
    input  logic [2:0][VA_W-1:0]    dtlb_req_va_i,
    input  logic [2:0][1:0]         dtlb_req_acc_i,
    output logic [2:0]              dtlb_resp_valid_o,
    output logic [2:0][PA_W-1:0]    dtlb_resp_pa_o,
    output logic [2:0][2:0]         dtlb_resp_perm_o,
    output logic [2:0][1:0]         dtlb_resp_fault_o,
    output logic [2:0][4:0]         dtlb_resp_cause_o,
    output logic [2:0][VA_W-1:0]    dtlb_resp_tval_o,
    output logic [2:0][5:0]         dtlb_resp_attr_o,
    // ---- sfence.vma ---------------------------------------------------------
    input  logic                    sfence_valid_i,
    output logic                    sfence_ready_o,
    input  logic [VA_W-1:0]         sfence_va_i,
    input  logic [15:0]             sfence_asid_i,
    output logic                    sfence_done_o,
    output logic                    sfence_busy_o,
    // ---- 失效前的 store 可见性门控（I-250 sfence 排空）----------------------
    //   = LSU 的 `sq_bar_ok`（`!已退休未写回的 store` 且 `!写口在途`）。sfence.vma
    //   只有在它之前的所有 store 都已离开 SQ（落进 L1D，故走查的 PTE read 能看到
    //   新值）之后才允许入失效队列；否则「store 写 PTE + sfence + 立刻访问」会读
    //   到旧 PTE（实测 m3_mem: store 只到 SQ，PTW probe 读到 0 ⇒ 伪取指页故障 12）。
    input  logic                    i_sq_quiet,
    // TS-47 I-325/I-330 护栏 1：sysmap 段 CSR（0x7C8..0x7CF）运行时重写 MUST 全
    // TLB flush——attr 已随项缓存，不刷就会用旧属性。CSR 单元在重写拍给 1 拍脉冲
    // （sysmap `o_wr` → core_top → 本口），走 satp 同款全清轮（force_load 插队）。
    input  logic                    i_sysmap_wr,
    // ---- PTE 访存口（L1D 请求 / AMO 通路）----------------------------------
    output logic                    ptw_req_valid_o,
    input  logic                    ptw_req_ready_i,
    output logic [PA_W-1:0]         ptw_req_pa_o,
    output logic                    ptw_req_amo_o,
    output logic [63:0]             ptw_req_wdata_o,
    input  logic                    ptw_rsp_valid_i,
    input  logic [63:0]             ptw_rsp_data_i,
    input  logic                    ptw_rsp_err_i,
    // ---- 事件 / 状态 --------------------------------------------------------
    output logic                    evt_itlb_miss_o,
    output logic                    evt_dtlb_miss_o,
    output logic                    evt_l2tlb_miss_o,
    output logic                    evt_ptw_busy_o,
    output logic                    tlb_busy_o,
    output logic                    parity_err_o
);


  // 逻辑分段（纯结构切片；`include 原位展开，模块/端口/层次不变）。
  `include "rtl/mmu/openpif_mmu_top_miss.svh"
  `include "rtl/mmu/openpif_mmu_top_ptw.svh"
  `include "rtl/mmu/openpif_mmu_top_fsm.svh"

endmodule
