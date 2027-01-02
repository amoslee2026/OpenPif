// openpif_l1d.sv — L1D tag/data 阵列访问、miss 取行与 store 写（memory.md §5 §6 §15）
//
// 职责
//   1) 用 `rtl/mem` 的 `openpif_sram_l1d_tag` / `openpif_sram_l1d_data` 做查表：
//      tag 读在 A 级发、B 级比较（含 way 选择）、C 级出数据，`ld_rsp_*` 用 valid
//      流水对齐（RDLAT=1，禁止假设 0 延迟）；
//   2) 2 个 load 读口 + 1 个 store 写口（16 B 字节掩码）；
//   3) 多笔 miss 流程（`L1D_MSHR_N` 项 MSHR，memory.md §6）：选 victim（每组
//      3 bit 轮转，替代 §5 的 3-bit 树 PLRU）、脏行写回（4 × 16 B，写回引擎单笔
//      串行、由 `wb_pend` 与分配同拍登记）、按项 id 向 L2 发 `RD_FILL`（id =
//      1 + entry，0/1/2 保留给 NC/PTW、3 为 posted 写）、响应按 id 认领进本项的
//      fill 缓冲并 4 拍填 data + 最后拍写 tag；`fill_done` 按项 id 唤醒等待者
//      （LQ 以 `wait_id` 等本项的行，不再靠全 0 广播）；
//   4) MMIO/nc 请求**不**进本模块：top 通过 `openpif_lsu_nc_path` 直接走 L2
//      `NC_LD/NC_ST`（memory.md §13、§15），本模块只服务可缓存访问；
//   5) PTW 只读 probe 口（memory.md §5.1）：任意行状态（含 DIRTY）返回行内 8 B，
//      核心优先、可被等待、不分配 MSHR；miss 只报 `probe_miss_o`，由 top 走
//      独立 id 的 L2 NC 读（本模块不填充行）；
//   6) fence.i clean-all（memory.md §5.2）：位图挑脏行 → 4 拍读 + 4 拍写回 L2，
//      全部写完并排空后给 `clean_all_done_o`（≤ 12·N_dirty + 4 拍）。
//   7) CustCmo 整表维护（isa.md §2.10）：`cmo_req_i/cmo_kind_i` 驱动
//      `rtl/l1d/openpif_l1d_inval_all.sv` 的序列器 —— call 复用 clean-all 引擎做
//      clean（行保持有效）、iall 逐 set 把 8 way 同拍写 INVALID（不写回）、
//      ciall = clean → 扫表两段串行。req 保持期间 load/store/probe 一律不授予，
//      req 撤销即回 IDLE；完成后 `cmo_done_o` 为电平（req 期间）。
//
// 时钟 / 复位
//   单时钟 `clk_i`，异步置位/同步释放 `rst_n_i`；valid/miss/writeback 状态全 flop。
//
// 关键不变量
//   I-1 VIPT：index = PA[12:6]，tag 行存 28 bit = PA[39:12]（含 PA[12]），
//       别名访问必然在比较处失败（§5）；行格式 {tag[27:0], state[1:0], dirty, lock}。
//   I-2 数据口 2R1W：两 lane 同 set 才共享 tag 读；set 不同则一拍一个 lane
//       （top 用 `ld_req_ready_o` 背压），store 只在无 load 时拿 tag 口。
//       `ld_req_ready_o` 的语义 = "**若有请求本拍一定授予**"（与 `ld_req_valid_i`
//       无关，`grantX = valid_X && ready_X`）：top 在 I1 拍就发请求，请求有效本身
//       依赖受理、受理又要看授权 ⇒ ready 里若含 valid 会成组合环（见 grant 块）。
//   I-3 跨 16 B 窗口的 load 占用两个读口（word w 与 w+1），当拍不服务第二个 lane。
//   I-4 多笔 miss（`mshr_full_o`=全部 `L1D_MSHR_N` 项占用 + 写回/维护窗口在途）：
//       未满时同 tag 行的新 miss 合并进 `waiter_vec`，未命中行/超额的 rsp 带
//       `mshr_full`，由 LQ 以 `wait_id`（该行 MSHR 的 id）等 `fill_done` 后重发。
//   I-5 tag 写口按 way 分发：fill 写 CLEAN 行、store 命中写 DIRTY 行。
//   I-6 脏 victim 写回：WB_PRE（让在途读口排空）→ 4 拍读 → 4 × 16 B beat；
//       期间只接不跨窗的 lane0。
//   I-7 store 写口是"请求/应答"握手：每个被 `st_ready_o` 接受的请求**恰好**回一拍
//       `st_done_o`（已写入）或 `st_miss_o`（已消费但未写：行缺失/读口被占/被 fill
//       抢占），调用方据 miss 重发；不得对已消费的请求沉默（否则单笔在途的 drain
//       无法区分"在途"与"已消费未写"）。
//   I-8 Phase-2 一致性（`COH_EN=1`）：store 在拿 tag 口前必须先向 CIU 取得**行独占
//       令牌**（`coh_own_req_o/coh_own_addr_o/coh_own_gnt_i`）；CIU 的 snoop 与 LSU 的
//       按行 CMO 共用按行引擎，由 `openpif_l1d_coh.svh` 的 owner 状态机串行仲裁。
//       `COH_EN=0`（缺省）时所有新端口为常量/直通，行为与 Phase-1 逐位一致。
//
// @spec-ref spec/design/microarch/memory.md §5（几何/别名/ECC 钩子）、§6（refill）、
//           §15（L1D↔L2 通道类型与 id 配对）、§11（总线 error 走非精确路径）
// @spec-ref rtl/mem/README.md（RDLAT、字节写掩码、校验位语义）
// @agent-caution tag 行宽 32 bit 只能容纳 PA[39:12]；PA48 构建需要更宽 tag 行
//   （已作为 inventory 变更请求上报）。不要用 `L1D_TAG_W` 裁掉 PA[12]。
// @agent-caution SEC-DED 已接入（`openpif_l1d_ecc`，§5）：data 每 32 bit 一码、
//   tag 每 32 bit 一码（`EXT_CHK_W`=7）。字节掩码写入必须先在 C 级读回旧 16 B 字、
//   与写数据按字节合并后再整字写入并重算校验位（`st_pend_q` 路径），否则校验位与
//   数据不一致；这是"掩码写 + 校验位同址存取"的唯一正确做法（阵列 wrapper 只按
//   掩码合并数据，不合并校验位）。

module openpif_l1d
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_lsu_pkg::*;
 #(
    // 一致性总开关：默认 0（全树行为与加本参数前逐位一致）。
    parameter bit COH_EN = 1'b0,
    // L1D MSHR 深度：MSHR 项数（memory.md §6 的 `MSHR_D` 名义 16 项）。
    //   实现注记：spec 口径是 16 项各自带 fill 数据缓冲/写 tag 口/写回引擎；本实现
    //   把这三者保留为**共享**（每笔 fill 仍是 4 拍整行写 + 单笔写回引擎），项级
    //   状态（valid/id/set/tag/way/sent/waiter_vec/amo_lock）与 L2 请求按项发出 ——
    //   因此 `MSHR_D` 是真实上限（受 fill 共享序列化器约束），不是占位符。
     parameter int L1D_MSHR_N = openpif_params_pkg::MSHR_D - 4,  // 12 项（id 4..15）
    // L1I 端口在 L2 复合 id 空间里的类号（core_top 接线用；默认 = MSHR_D-8）。
    //   L2 的两路 id 回显（l1d/l1i）取自同一 `c_id` 寄存器：L1I 若仍用 0，其响应
    //   的 `l1i_rsp_id[3:0]` 会与"L1D entry -1 的行填充"撞类（entry=1 ⇒ id 0）。
    //   类号由 core_top 给（与 L1D 的 1+entry 空间互斥），本模块原样透传。
    parameter int L1I_ID_BASE = openpif_params_pkg::MSHR_D - 16
) (
    input  logic                       clk_i,
    input  logic                       rst_n_i,
    // ---- load 访问（A 级发请求，C 级出 rsp）------------------------------
    input  logic [1:0]                 ld_req_valid_i,
    output logic [1:0]                 ld_req_ready_o,
    input  logic [1:0][PA_W-1:0]       ld_req_pa_i,
    input  logic [1:0][3:0]            ld_req_off_i,
    input  logic [1:0][3:0]            ld_req_nbytes_i,
    output logic [1:0]                 ld_rsp_valid_o,
    output logic [1:0]                 ld_rsp_hit_o,
    output logic [1:0]                 ld_rsp_miss_o,
    output logic [1:0]                 ld_rsp_mshr_full_o,
    output logic [1:0][3:0]            ld_rsp_miss_id_o,  // 本拍 miss 行的 MSHR 项 id（LQ wait_id）
    output logic [1:0][3:0]            ld_rsp_off_o,
    output logic [1:0][3:0]            ld_rsp_nbytes_o,
    output logic [1:0][255:0]          ld_rsp_win_o,
    // ---- store 写口（SQ drain，1 条/拍）--------------------------------
    input  logic                       st_valid_i,
    output logic                       st_ready_o,
    input  logic [PA_W-1:0]            st_pa_i,
    input  logic [127:0]               st_data_i,
    input  logic [15:0]                st_be_i,
    output logic                       st_done_o,   // 该请求已写入阵列
    output logic                       st_miss_o,   // 该请求已消费但未写入（等行存在后重发）
    // ---- L2 读 fill 请求 / 响应 -----------------------------------------
    output logic                       l2_req_valid_o,
    input  logic                       l2_req_ready_i,
    output logic [2:0]                 l2_req_type_o,
    output logic [PA_W-1:0]            l2_req_pa_o,
    output logic [3:0]                 l2_req_id_o,
    input  logic                       l2_rsp_valid_i,
    input  logic [3:0]                 l2_rsp_id_i,
    input  logic [511:0]               l2_rsp_data_i,
    input  logic [1:0]                 l2_rsp_err_i,
    // ---- 写回通道（脏 victim，4 × 16 B beat）----------------------------
    output logic                       l2_wr_valid_o,
    input  logic                       l2_wr_ready_i,
    output logic [PA_W-1:0]            l2_wr_pa_o,
    output logic [127:0]               l2_wr_data_o,
    // ---- PTW 只读 probe 口（memory.md §5.1）-----------------------------
    //   PTW 需要在**任意状态**（含 DIRTY / 已写但未写回）下行内直接读到最新的
    //   8 B，且不得干扰核心 load/store 的时序。语义：
    //     * 每拍最多 1 次；核心优先（load lane0/1、store drain 拿不到 tag 口时
    //       才轮到 probe），因此 `probe_req_ready_o` 只在**真的拿到 tag 口**时为 1
    //       —— 请求方保持 valid 即可，永不丢弃；
    //     * `probe_hit_o` 单拍脉冲：`probe_data_o` 是该 8 B 的行内值（脏行即最新值）；
    //     * `probe_miss_o` 单拍脉冲：该行缺失/标签不可纠错，调用方自行转发 L2
    //       NC 读（本模块不分配 MSHR、不填充行，避免与核心 miss 流互相干扰）；
    //     * `probe_err_o`：数据字 2 bit 错（不可纠错），数据无意义。
    //   probe 的 tag/data 读都在 fill/writeback 之外的拍进行，不与填充/写回
    //   争用阵列读写口（可被等待，见 memory.md §5.1）。
    input  logic                       probe_req_valid_i,
    output logic                       probe_req_ready_o,
    input  logic [PA_W-1:0]            probe_req_pa_i,     // 8 B 对齐字节地址
    output logic                       probe_hit_o,
    output logic                       probe_miss_o,
    output logic [63:0]                probe_data_o,
    output logic                       probe_err_o,
    // ---- fence.i 的 L1D clean-all（memory.md §9 clean-all / §5.2）---------
    //   保持 req 直到 done：把**全部脏行**写回 L2（4 × 16 B beat/行）并排空。
    //   只在 fence 通道（fence.i / fence.tso）等待期间使用，语义见 memory.md §9。
    input  logic                       clean_all_req_i,
    output logic                       clean_all_done_o,   // req 期间：无脏行且写回排空
    output logic                       dirty_any_o,        // 仍有脏行（SIM 断言/PMU 用）
    // ---- CustCmo 整表维护（dcache.call / ciall / iall）------------------
    //   与 clean-all 同法：**保持 req 直到 done**（done 是电平，只在 req 期间为 1）。
    //   kind：01 = call  （clean：脏行写回，行保持有效；isa.md §2.10 表）
    //         10 = ciall （clean 后整表 invalidate，两段串行）
    //         11 = iall  （整表 invalidate，不写回）
    //   00 = 无操作（立即 done；只作兜底，正常不会驱动）。
    //   期间 load/store/probe 一律不授予（`cmo_req_i` 电平互锁），新 miss 也不分配。
    input  logic                       cmo_req_i,
    input  logic [1:0]                 cmo_kind_i,
    output logic                       cmo_done_o,         // req 期间：维护完成且已静默
    // ---- CustCmo 按行维护（I-595：cpa/cva/ipa/iva/cipa/civa/cpal1/cval1）--
    //   与整表同法：**保持 req 直到 done**（done 电平，只在 req 期间为 1）。
    //   op：00 = clean（脏行写回 L2、行保留、清脏）   ← cpa/cva/cpal1/cval1
    //       01 = invalidate（不写回，行置 INVALID）  ← ipa/iva
    //       10 = clean+invalidate（先写回后失效）    ← cipa/civa
    //   pa：rs1 原值（VA 类按「有效地址==物理地址」口径直用，U-ISA-5/ISA-P-5 遗留）。
    //   期间 load/store/probe/新 miss 一律不授予（与整表 cmo_req 同一互锁锥）。
    //   L2 相位（作用域含 L2CACHE 的 6 条）由调用方（ex_sys）经 CIU 口另行完成。
    input  logic                       line_cmo_req_i,
    input  logic [1:0]                 line_cmo_op_i,
    input  logic                       line_cmo_sw_i,     // 1 = set/way（csw/cisw/isw）
    input  logic [PA_W-1:0]            line_cmo_pa_i,
    output logic                       line_cmo_done_o,    // req 期间：单行维护完成
    // ---- 状态/事件 -------------------------------------------------------
    output logic                       fill_done_valid_o,
    output logic [3:0]                 fill_done_id_o,   // 本项在 L2 的行级 id（fill_id_active）
    output logic                       mshr_full_o,
    output logic                       evt_miss_o,
    output logic                       l2_rsp_err_o,
    output logic                       parity_err_o,
    // ECC 细粒度（I-581 / B4′）：真实错误源给 ECC 上报用。
    //   `ecc_fatal_o`  = 本次上报里有**不可纠正**错误（2 bit）；
    //   `ecc_ramid_o`  = 3 = DATA（SEC-DED 数据域）/ 2 = TAG（spec/ecc.md §1）。
    output logic                       ecc_fatal_o,
    output logic [2:0]                 ecc_ramid_o,
    // ---- E1（B 级）快口：命中延迟 2 拍时本拍即出数 -------------------------
    //   与 `ld_rsp_*`（M1/C 级）**并联**，不替代：`ld_rsp_*` 的拍位在两种模式
    //   下都不变（load 的完成/写回仍在 M1），本口只把"最终值"提前一拍交给 LSU
    //   做同拍唤醒/前递（对应 LSU 的 `e2wb_*` 提前一拍的同类通路）。
    //   `L1D_FASTHIT=0` 时恒 0（逐拍等价）。
    output logic [1:0]                 ld_e1_valid_o,      // 本 lane 在 E1 有可用数据
    output logic [1:0]                 ld_e1_hit_o,        // 命中且数据可纠错
    output logic [1:0][3:0]            ld_e1_off_o,
    output logic [1:0][3:0]            ld_e1_nbytes_o,
    output logic [1:0][255:0]          ld_e1_win_o,
    // ---- store 整字写事件（断言/PMU 用；不影响任何时序路径）-----------------
    //   `st_wr_pulse_o`：本拍有一笔 store/AMO 的 RMW 合并结果在时钟沿写入阵列
    //   （单拍，对应 I-15 里"最紧的那个窗口"：写入拍 = load 数据读的下一拍）。
    output logic                       st_wr_pulse_o,
    output logic [8:0]                 st_wr_sw_o,        // {set[6:0], word[1:0]}
    output logic [15:0]                st_wr_be_o,
    output logic [26:0]                st_wr_tag_o,       // 该行 tag[27:1] = PA[39:13]
    // ---- AMO lock（memory.md §6/§5：AMO 目标 miss 时先 REQ→FILL 再 RMW）----
    //   AMO 的目标行已在某项 MSHR 在飞（L1D 认领 `ld_rsp_mshr_full`）时，LSU 用本口
    //   把它该项的 `amo_lock` 挂上：该项的行在 fill 完成前不被 store RMW 改写
    //   （fill 数据直接整字落阵列，AMO 的读旧值在 `fill_done` 后从阵列重读），
    //   fill 结束（tag 写完）即清。非 AMO 拍恒 0。
    input  logic                       amo_lock_req_i,
    //   AMO 归并等待者的登记由 LSU 在 M1 拍给出（`op_m1`/`sq_dr_i` 在 LSU 模块内、
    //   本模块不可见）：`amo_lock_enq[l]` = 本拍 lane l 是"归并进既有 MSHR 项的
    //   load/AMO"，`amo_lock_enq_idx[l]` = 归并目标项索引。恒 0 时本模块不做归并
    //   登记（归并项的行 id 仍由 `m1_line_id_q` 交给 LQ 等 `fill_done`）。
    input  logic [1:0]                 amo_lock_enq,
    input  logic [1:0][$clog2(L1D_MSHR_N)-1:0] amo_lock_enq_idx,  // MSHR_W 是 include 后的 localparam，端口处不可见
    input  logic [SQ_W-1:0]            sq_dr_i,
    output logic                       amo_lock_gnt_o,   // 挂上了：目标行有在飞 MSHR
    output logic [$clog2(L1D_MSHR_N)-1:0] amo_lock_idx_o,  // 被挂住的项（SIM/PMU 用）
    // ---- Phase-2 一致性（`COH_EN=0` 默认：输出恒 0、输入忽略，逐位零回归）----
    //   a) 写许可：每次 store 在真正拿 tag 口前向 CIU 申请该行独占权；只有持有
    //      "本行独占令牌"时 `st_ready_o` 才会授予该 store（见 ace.md §4.4）。
    //   b) snoop 接收：CIU 的探针 → 复用按行维护引擎（clean/invalidate/clean+inval）。
    //      语义/拍级契约见 `spec/design/ace_if.md` §4。
    output logic                       coh_own_req_o,     // 电平：申请行独占权
    output logic [PA_W-1:0]            coh_own_addr_o,    // 行地址（低 6 bit 为 0）
    input  logic                       coh_own_gnt_i,     // 单拍：授予
    input  logic                       snp_valid_i,       // 探针请求（保持到 ready）
    output logic                       snp_ready_o,
    input  logic [PA_W-1:0]            snp_addr_i,        // 行地址
    input  logic [1:0]                 snp_op_i,          // 00=clean 01=inval 10=clean+inval
    output logic                       snp_done_o,        // 单拍：探针完成
    output logic                       snp_hit_o,         // done 拍有效：命中原行
    // ---- Phase-2 DVM 接收（CIU 的 sfence.vma 广播，v1.1.0）----------------
    //   契约（`spec/design/ace_if.md` §10）：
    //   * `dvm_valid_i` 电平保持到 `dvm_ready_o`（本模块无 snoop/维护/在飞扩展时受理）；
    //   * 受理后对**整表**做 clean+invalidate（脏行先写回 L2，再整组写 INVALID）；
    //     粒度位 `dvm_op_i`（ALL/ASID/VA）只作观测：tag 行没有 ASID/VA 字段，
    //     三种粒度一律落成保守超集（整表），见 ace.md §6.4；
    //   * 完成后单拍 `dvm_done_o`；`dvm_ready_o` 在完成前保持 0。
    //   `COH_EN=0`：`dvm_ready_o`/`dvm_done_o` 恒 0，输入忽略（不刷任何东西）。
    input  logic                       dvm_valid_i,
    output logic                       dvm_ready_o,
    input  logic [1:0]                 dvm_op_i,          // ciu_dvm_op_e（观测）
    input  logic [15:0]                dvm_asid_i,        // 观测（本阶段不按 ASID 过滤）
    input  logic [PA_W-1:0]            dvm_va_i,          // 观测（本阶段不按 VA 过滤）
    output logic                       dvm_done_o,        // 单拍：整表已 clean+invalidate
    // ---- L1I 端口的 id 透传（core_top 接线用；见 decl 的注释）------------
    //   L1I 的行级 id 由常量 0 改为 `L1I_ID_BASE`（默认 4'd8）：L1D 的 fill id
    //   空间扩到 {1+entry}，而 L2 的两路 id 回显（l1d/l1i）取自同一 `c_id` 寄存器
    //   —— L1D 行级 id 不得再压住 L1I 的 3 bit id 空间（memory.md §15）。
    input  logic [2:0]                 l1i_req_id_i,
    output logic [2:0]                 l1i_rsp_id_o
);

  `include "rtl/lsu/openpif_l1d_decl.svh"
  `include "rtl/lsu/openpif_l1d_tag.svh"
  `include "rtl/lsu/openpif_l1d_data.svh"
  `include "rtl/lsu/openpif_l1d_mshr.svh"
  `include "rtl/lsu/openpif_l1d_l2i.svh"
  `include "rtl/lsu/openpif_l1d_sim.svh"
  `include "rtl/lsu/openpif_l1d_coh.svh"

endmodule
