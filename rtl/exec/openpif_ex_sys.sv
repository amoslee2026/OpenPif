// openpif_ex_sys.sv — CSR / 系统指令执行单元（P3 共享口，串行）
//
// 职责
//   在 `P3`（ALU/BR + CSR/SYS 共享发射口）上处理 `fu_e = FU_CSR / FU_SYS` 的 uop：
//     - CSR：向 `openpif_csr` 发出**读/合法性查询**（地址 + 操作类型），取回旧值
//       作为 rd（w3 写回），并按 `csr_op` 生成最终写数据；写提交本身仍由 ROB/retire
//       在 W1 做（`ret_csr_addr_o/ret_csr_wdata_o`，architecture D-12）；
//     - SYS：`fence/fence.i/SYNC` 的排空握手、`mret/sret/wfi/ebreak/dret` 的完成
//       脉冲与异常生成；
//     - 串行化：`ser_req` 占住 P3，只在 `is_rob_head` 且排空条件满足时给出**单拍**
//       `ser_done` / `wb_valid`；同一条 uop 被反复呈递时不得重复提交（`fired_q`）。
//
// 时钟 / 复位
//   单时钟 `clk_i`，异步置位、同步释放低有效 `rst_n_i`。唯一状态是「已提交 tag」
//   一位 + ROB_W 位 tag 寄存器；`flush_i` 当拍清掉它（W1 前 flush ⇒ 撤回 ser_req，
//   CSR 写尚未生效，无需回滚，backend.md §8）。
//
// 关键不变量
//   I-1 `csr_wdata_o` 是**按 op 算好的最终写值**（`CSRRW = src`、
//       `CSRRS = rdata | src`、`CSRRC = rdata & ~src`）。依据是提交侧契约：
//       `openpif_retire` 固定用 `csr_commit_op_o = CSR_RW` 提交
//       （"wdata 已由 ex_sys 算好"，retire.sv §CSR W1 提交），`openpif_csr` 的
//       `CSR_RW` 分支 `wdata_eff = i_commit_wdata`，因此 ROB 侧表存的必须是最终值；
//       送未加工源会让 RS/RC 丢效果。CSR 只在 ROB head 发射（system.md §4），
//       E1 读到的 `rdata` 就是提交时的旧值。
//   I-2 rd 值在三种 CSR 操作下都是**旧读值** `i_csr_rdata`，且写回与 `csr_op`
//       无关（csrrs/csrrc 的源为 0 时只是"不改 CSR"，**仍然写 rd**）；只有
//       `rd = x0`（`dst_is_x0_i`）或非法才 `rd_valid_o = 0`。
//   I-3 非法（`i_csr_illegal` / `!i_csr_hit` / 写只读 CSR）不产生 CSR 写、不写 rd，
//       改报 `EXC_ILLEGAL`（`mtval = inst`）。
//   I-3a **写只读 CSR 必须在 E1 判出**：core_top 的读查询用 `CSR_NOP` 探针
//       （见 @agent-caution），`openpif_csr` 的 `illegal_c` 里 `wr_is_write` 项
//       因此在探针上恒 0（RO/TIME 写、计数器写授权两条依赖真实 op）。若不在此
//       补齐，`csrw mhartid` 这类指令会**静默 NOP**（csr 侧 `wr_en` 已关掉写，
//       但没有任何 trap）。只读判据 = ISA 通用规则 `csr[11:10] == 2'b11`
//       **或** pkg 的地址级 `csr_ro_addr`（I-111：覆盖 01 编码的只读地址
//       mcdata0/1 = 0x7D4/0x7D5、mrvbr = 0x7C7）——后者与 `openpif_csr` 的
//       模块级判决同源。
//       判在 E1（而非 W1）是为了让 ROB 走既有的 `exception_q` 组截断：异常指令
//       的 rd **不得**进入架构映射（W1 后置判决已来不及，ROB 会把该 lane 提交）。
//   I-7 ecall 的 cause 由执行时的特权级决定（U=8 / S=9 / M=11，mtval=0）。不能
//       在译码期定：译码到执行之间可能经历 mret/sret 改变模式，而 ecall 只在
//       ROB head 执行（`fire_c`），此处的 `prv_i` 就是执行该指令的模式。
//   I-4 `fcsr/fflags/frm` 由 FPU 持有（csr.md §3.4），CSR 文件不存储：本单元
//       **不**把这三笔写送 `csr_write_o`/`wb_csr_en_o`，而是走独立的
//       `fcsr_we_o/fcsr_wdata_o`（及 `wb_fcsr_en_o/wb_fcsr_wdata_o` 侧带）。
//       读方向要求 core_top 用 `i_ext_hit/i_ext_rdata` 认领（见端口注释）。
//   I-5 串行项只在 `is_rob_head` 且（fence 类）`sq_empty && fence_ack` 时完成；
//       未完成时 `ser_req_o` 保持，`ser_done_o` 恒 0。同一 `rob_tag` 只完成一次。
//   I-6 `flush_i` 当拍不得产生 `ser_done/wb_valid/xret/wfi/ebreak`。
//
// @spec-ref spec/design/microarch/backend.md §3.1（P3 = ALU/BR + CSR/SYS，写 w3）
// @spec-ref spec/design/microarch/backend.md §5.1（CSR 读距离 4，w3）、§8（串行执行）
// @spec-ref spec/design/microarch/backend.md §9（ex_sys 异常字段，W1 提交）
// @spec-ref spec/design/microarch/system.md §4（CSR 访问时序与串行化）、§5（xret）
// @spec-ref spec/design/microarch/interface.md §5（wb_pkt_t / 恢复顺序）
// @spec-ref spec/design/microarch/frontend.md §3.2（行类 CMO 的地址口径 / M8 as-built）
// @spec-ref spec/ip/cmo.md §2.1（VA 类 MUST 先翻译；翻译异常不得产生 cacheop）
// @spec-invariant `fu_e = FU_CSR/FU_SYS` 是本单元的唯一入口；二者共享 P3，同一拍
//   至多一条（`op_valid_i` 单比特）。
// @spec-invariant CSR 幂等性：同一 uop（`rob_tag` 相同）重复呈递只完成一次。
// @agent-caution 本模块**不**包含 AGU 双 lane 或分支/redirect 逻辑。backend.md §3.1
//   的 `ex_agu / ex_sys / redirect` 行是 exec block 的**块边界**端口汇总：
//   `op_valid[1:0]`/`base`/`offset`/`is_store`/`addr_valid`/`vaddr`/`cross4k` 属
//   `openpif_agu`（`exec_top.agu_*`），`br_misp`/`br_id`/`br_target`/`redirect_*`/
//   `flush_mask` 属 `openpif_branch` + flush_ctrl（`exec_top.br_*`/`redirect_*`）。
//   把它们复制进 ex_sys 会造出第二套 AGU/redirect 口径；本实现的端口表见交付报告。
// @agent-caution CSR 读查询（core_top 侧连线）：`openpif_csr` 只有提交口一个
//   地址入口，`o_illegal` 又被 `i_commit_valid` 门控。因此 core_top MUST 用
//   `i_commit_addr = csr_addr_o`、`i_commit_valid = csr_req_o && !ret_csr_req`、
//   `i_commit_op = CSR_NOP` 做**只读探针**（NOP ⇒ csr 不产生写），把
//   `o_rdata/o_csr_hit/o_illegal` 接回本模块的 `i_csr_rdata/i_csr_hit/
//   i_csr_illegal`。探针能判：未实现地址、特权不足、TVM、计数器读授权；
//   **不能**判只读 CSR 被写/计数器写授权（这两条依赖真实 op 且是 W1 判决），
//   由 W1 的 csr 提交路径拦截（system.md §4），本模块不复制该逻辑。
module openpif_ex_sys
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_csr_pkg::*;
  import openpif_decode_pkg::*;     // D-RVV-01：vset 族的编码分类（dec_vset_kind，单一出处）
(
    input  logic              clk_i,
    input  logic              rst_n_i,
    // flush：当拍取消本单元的完成脉冲与「已提交」记录
    input  logic              flush_i,

    // ---- P3（E1）CSR/SYS 微操作 ------------------------------------------
    input  logic              op_valid_i,
    input  fu_e               fu_i,             // FU_CSR / FU_SYS
    input  logic [11:0]       csr_addr_i,
    input  csr_op_e           csr_op_i,
    input  logic [63:0]       src_i,            // rs1 / zimm（未加工）
    // ---- D-RVV-01：vset 族（`fu=FU_VEC`，走同一个 P3 阻塞槽）----------------
    //   `src_i` 对 funct3>=101 的 SYSTEM 形态是 zimm；vsetvli/vsetvl 的 AVL 必须取
    //   **rs1 寄存器的值**，故单独给一路 `rs1_val_i`；vsetivli 的 AVL 是 uimm5（在 imm）。
    input  logic [63:0]       rs1_val_i,        // GPR[rs1] 的原始值
    input  logic [63:0]       src2_i,           // GPR[rs2] 的原始值（仅 vsetvl 的 vtype）
    input  logic [63:0]       vset_rd_i,        // openpif_vec_ctrl.o_set_rd（新 vl）
    input  logic              vset_wr_rd_i,     // o_set_wr_rd（rd≠x0）
    input  logic              vset_vill_i,      // o_set_vill（诊断/断言）
    output logic              vset_valid_o,     // 本拍发出配置请求（= fire）
    output logic [63:0]       vset_vtype_o,     // vtype 值（VLI/IVLI 立即数，VL 取 rs2）
    output logic [63:0]       vset_avl_o,       // AVL（VLI/VL = rs1 值；IVLI = uimm5）
    output logic              vset_avl_vlmax_o, // rs1 == x0 ⇒ AVL = 新 VLMAX
    output logic              vset_rd_x0_o,     // rd == x0
    input  logic              dst_is_x0_i,      // rd == x0 ⇒ 抑制读回写
    input  logic [ROB_W-1:0]  rob_tag_i,
    input  logic [VA_W-1:0]   pc_i,
    input  logic [31:0]       inst_i,           // 非法 CSR / 特权违例的 mtval
    input  logic              is_rob_head_i,

    // ---- SYS 子类（译码置位）---------------------------------------------
    input  logic              is_fence_inst_i,  // fence / SYNC（需排空）
    input  logic              is_fencei_inst_i, // fence.i（同排空，前端另刷 I$）
    input  logic              is_wfi_i,
    input  logic              is_ebreak_i,
    input  logic              is_mret_i,
    input  logic              is_sret_i,
    input  logic              is_dret_i,
    // ecall 在 uop_t 里没有字段（与 mret/sret 同）：core_top 用 `uop.inst` 的
    // 架构编码判定后从本口送入；cause 由当前特权级在本单元内决定（见 I-7）。
    input  logic              is_ecall_i,

    // ---- 译码期已判定的异常（ecall 等）-----------------------------------
    input  logic              dec_exc_valid_i,
    input  exc_cause_e        dec_exc_cause_i,
    input  logic [VA_W-1:0]   dec_exc_tval_i,

    // ---- 特权 / mstatus（xret/wfi 合法性）--------------------------------
    input  logic [1:0]        prv_i,
    input  logic [63:0]       mstatus_i,
    // ---- A-169：th.*cache.* 21 条的权限门控（spec/csr.md:309）-------------
    //   is_xt_cache_i = 本指令属 CMO 类族（uop.is_cmo：cbo.* ∪ th.*cache.*）
    //   mcper_sper_i  = MCPER(0x7D9).SPER（复位 1）
    //   mx_ucme_i     = MXSTATUS.UCME(bit16)
    //   规则：M 态不受限；S 态要求 SPER=1；U 态要求 UCME=1。
    input  logic              is_xt_cache_i,
    input  logic              mcper_sper_i,
    input  logic              mx_ucme_i,

    // ---- CSR 文件读/合法性返回（openpif_csr 组合读口）--------------------
    // 读查询：core_top 把 csr_req_o 期间的 csr_addr_o/csr_op_o 送到 csr 提交口
    // （i_commit_valid=1 用于合法性判决，wdata 无关），返回 o_rdata/o_csr_hit/
    // o_illegal。fcsr/fflags/frm 由 core_top 以 i_ext_hit/i_ext_rdata 认领。
    input  logic [63:0]       i_csr_rdata,
    input  logic              i_csr_hit,
    input  logic              i_csr_illegal,

    // ---- 排空握手（fence / fence.i / SYNC）-------------------------------
    input  logic              sq_empty_i,       // LSU store queue 已排空
    input  logic              fence_ack_i,      // 一致性/失效 ack

    // ---- I-593：行类 icache CMO（iva/ipa）的 L1I cacheop ------------------
    //   fence 通道 ack（含 L1D clean）之后、fire 之前：向 L1I 维护引擎发单行
    //   失效（req 电平 + rs1），等到 done 才放行退休。
    //   **M8 地址口径（2026-12-12）**：本口只在「rs1 已经是 PA」时被驱动 ——
    //   `icache.ipa` 的 rs1 本来就是 PA；`icache.iva` 是 VA 类，分页使能
    //   （satp.MODE!=Bare 且当前特权!=M）时在下面被判非法指令，**到不了**维护
    //   引擎（原因与代价见 spec/design/microarch/frontend.md §3.2 的 M8 as-built）。
    input  logic              is_icmo_line_i,   // 本指令是 icache.iva/ipa
    output logic              icmo_req_o,       // 电平，保持到 done
    output logic [63:0]       icmo_va_o,        // rs1 = PA（iva 仅在 Bare/M 态可达）
    input  logic              icmo_done_i,      // L1I 维护引擎完成（电平，req 期间）

    // ---- I-594：th.l2cache.*（call/iall/ciall）的 L2 整表 CMO --------------
    //   fence 类屏障 ack（SQ 空 + LSU 排空）之后、fire 之前：向 L2 发
    //   L2_OP_CMO_SETWAY（scan 引擎整表扫描），等到 CIU 完成响应才放行退休。
    //   `l2cmo_req_o` 是**电平**（保持到受理；core_top 用 sent 位收口），
    //   `l2cmo_done_i` 是**单拍脉冲**（CIU 响应握手拍）。子操作由 core_top 按
    //   decode_pkg::xth_l2cmo_subop 直接驱动 L2 端口（P3 在等待期被 ser_req 占住，
    //   inst 稳定；fire 之后表项已进 L2 槽位，与 P3 无关）。
    input  logic              is_l2cmo_i,       // 本指令是 th.l2cache.*
    output logic              l2cmo_req_o,      // 电平，保持到受理
    input  logic              l2cmo_done_i,     // L2 完成响应（单拍脉冲）

    // ---- I-595：按行 dcache CMO（cpa/cva/ipa/iva/cipa/civa/cpal1/cval1）----
    //   两段式（作用域含 L2 的 6 条；cpal1/cval1 只有第一段）：
    //     ① fence 类屏障 ack 后 → L1D 单行引擎（req 电平 / done 电平）；
    //     ② l2_en 的 6 条（cpa/cva/ipa/iva/cipa/civa）→ CIU 口按行 CMO（req 电平
    //        + addr=rs1；子操作由 core_top 直驱 CIU 端口，不经过本单元；
    //        core_top 用同一个 sent 位收口）→ 响应脉冲放行退休。
    //   **M8 地址口径（2026-12-12）**：VA 类（cval1/cva/iva/civa）在分页使能
    //   （satp.MODE!=Bare 且当前特权!=M）时被判非法指令，故本口拿到的 rs1 恒为
    //   PA：PA 类（cpal1/cpa/ipa/cipa）本来就是 PA；VA 类只在 Bare/M 态可达。
    input  logic              is_dcmo_i,        // 本指令是按行 dcache CMO
    input  logic              dcmo_l2_en_i,     // 作用域含 L2CACHE
    output logic              dcmo_req_o,       // ① L1D 单行引擎 req（电平）
    output logic [PA_W-1:0]   dcmo_pa_o,        // rs1 = PA（VA 类仅在 Bare/M 态可达）
    input  logic              dcmo_done_i,      // L1D 完成（电平，req 期间）
    output logic              dcmo_l2_req_o,    // ② CIU 按行 CMO req（电平）
    output logic [PA_W-1:0]   dcmo_l2_addr_o,   // CIU 操作地址
    input  logic              dcmo_l2_done_i,   // CIU 完成响应（单拍脉冲）

    // ---- fcsr 现状（FPU 持有）--------------------------------------------
    input  logic [4:0]        i_fflags,
    input  logic [2:0]        i_frm,

    // ---- 对 openpif_csr 的读/合法性查询 ----------------------------------
    output logic              csr_req_o,
    output logic [11:0]       csr_addr_o,
    output csr_op_e           csr_op_o,
    output logic [63:0]       csr_wdata_o,      // 按 op 算好的最终写值（见 I-1）
    output logic              csr_write_o,      // 该 uop 会改 CSR 文件
    output logic              csr_rd_is_x0_o,

    // ---- w3 写回 / ROB 侧带 ----------------------------------------------
    output logic              rd_valid_o,       // 允许写 PRF
    output logic [63:0]       rd_o,             // CSR 旧读值（= w3 data）
    output logic              wb_valid_o,       // 本拍 ROB 完成项
    output logic [ROB_W-1:0]  wb_rob_tag_o,
    output logic              wb_csr_en_o,      // w3 → ROB CSR 侧表（写 CSR 文件）
    output logic [11:0]       wb_csr_addr_o,
    output logic [63:0]       wb_csr_wdata_o,   // 最终写值（I-1）
    output logic              wb_fcsr_en_o,     // w3 → ROB fcsr 侧带（写 FPU fcsr）
    output logic [63:0]       wb_fcsr_wdata_o,

    // ---- 串行化 ----------------------------------------------------------
    output logic              ser_req_o,        // 占住 P3，直到 ser_done
    output logic              ser_done_o,       // 单拍完成
    output logic              fence_req_o,      // 请求排空
    output logic              fence_ack_o,      // 排空条件已满足（块内指示）

    // ---- SYS 完成脉冲 ----------------------------------------------------
    output logic              xret_valid_o,     // mret/sret：W1 重定向
    output logic              xret_sret_o,
    output logic              wfi_o,
    output logic              ebreak_o,
    output logic              dret_o,

    // ---- 异常（W1 类，随完成项进 ROB）------------------------------------
    output logic              exc_valid_o,
    output exc_cause_e        exc_cause_o,
    output logic [VA_W-1:0]   exc_tval_o,

    // ---- fcsr/frm 写契约（FPU）-------------------------------------------
    output logic [63:0]       fcsr_wdata_o,     // {56'd0, frm[2:0], fflags[4:0]}
    output logic              fcsr_we_o,        // 本拍请求写 fcsr（需 W1 排序）
    output logic [2:0]        frm_o             // 合并后的 frm
);

  // =======================================================================
  // 操作分类
  // =======================================================================
  logic is_csr_c, is_sys_c, is_fp_ctrl_c, is_write_c, rd_only_form_c, illegal_c, priv_ill_c;
  // ---- D-RVV-01：vset 族（FU_VEC）-----------------------------------------
  logic        is_vecop_c;
  vset_kind_e  vs_kind_c;
  logic [63:0] vs_vtype_c, vs_avl_c;
  logic        vs_fire_c;
  logic ro_write_c, ecall_c;
  logic csr_rd_c, drain_ok_c, already_done_c, fire_c;
  logic [63:0] eff_wdata_c;
  logic [4:0]  fflags_new_c;
  logic [2:0]  frm_new_c;

  // ---- I-593：行类 icache CMO 的 L1I cacheop ------------------------------
  // fence 通道 ack 那拍锁存请求（`fence_ack_i` 是窄电平，必须当拍采样），
  // 之后 req 电平保持：L1I 维护引擎做单行失效（冻结前端 → PA tag 比较 →
  // 只清命中 way），`icmo_done_i` 回来那拍 fire_c 放行退休。
  // 声明前置：上方 comb 的 `drain_ok_c` 引用 `icmo_done_c`——VCS Error-IND
  //   按**文本序**要求先声明后引用（Verilator 宽容；ubd 棘轮防的就是这族）。
  logic icmo_req_q;
  logic icmo_done_c;
  logic l2cmo_req_q; // I-594：声明前置（fence_req_o 的撤回条件文本序在先，VCS IND 同族）
  // I-595：声明前置同族 —— drain_ok_c 与 fence_req_o 的撤回条件文本序都在前。
  logic dcmo_req_q;
  logic dcmo_l1_done_q;
  assign icmo_done_c = icmo_req_q && icmo_done_i;

  // ---- M8：VA 类行 CMO 在分页使能下的显式不支持（2026-12-12）---------------
  // 判据来源 = spec/ip/cmo.md §2 的「地址」列：VA 类 5 条（`icache.iva`、
  //   `dcache.cval1/cva/iva/civa`）MUST 先翻译再动作。本核**没有** CMO 的翻译
  //   通路（§1.2 提到的 `openpif_cmo_va` 模块并不存在，MMU 也没有与 LSU 并行
  //   的空闲翻译口），把 rs1 直接当 PA 会失效「数值上等于该 VA 的另一个物理
  //   行」，并顺带误清 L1I MSHR 中同数值 PA 的无关在飞项 —— 静默错。
  //   ⇒ 翻译真的生效时判**非法指令**（cause 2，mtval=编码），并保证不产生任何
  //   cacheop / 屏障请求。PA 类（`ipa/cpa/cipa/cpal1`）与 set/way（`csw/isw/
  //   cisw`）的 rs1 本来就不是 VA，分页下照常合法。
  //   「翻译生效」= satp.MODE != Bare **且** 当前特权 != M（priv §4.1.1：M 态
  //   的访存/CMO 不受 satp 约束，与 core_top 的 `canon_en` 同口径；MPRV 只作用
  //   于 load/store，CMO 不是访存所以不参与）。
  // satp 的取法：本单元已用「CSR 提交口 + op=NOP」做只读探针（文件头
  //   @agent-caution），这里把同一口在非 CSR 的 VA 类 CMO 上借给 satp。core_top
  //   对该口硬钉 `CSR_NOP` ⇒ 无写、无副作用；`openpif_csr` 的 `o_rdata` 在
  //   `o_illegal` 时**不**屏蔽（只有 csrrw rd=x0 才清 0），故 S 态 TVM=1 / U 态
  //   下模式位依然正确。
  //   该口优先级是 dbg > retire > exec：retire 的真提交会遮住探针。安全，因为
  //   本判据只在 `fire_c` 拍被消费，而 `fire_c` 要求 `head_q == 本 uop`（
  //   `rob_head_ext_o = head_q` 是寄存器）⇒ 该拍没有更老指令在提交，探针不会被遮。
  //   非 fire 拍采到什么都不影响：`exc_valid_o`/`drain_ok_c`/`fence_req_o` 要么
  //   随 `wb_valid_o`（= fire）走，要么显式带 `is_rob_head_i`。
  logic cmo_va_class_c;   // 本指令是 VA 类行 CMO（iva / cval1 / cva / iva / civa）
  logic cmo_paging_c;     // 分页生效 ⇒ 该 VA 类行 CMO 显式不支持
  assign cmo_va_class_c = (is_icmo_line_i && (inst_i[24:20] == 5'h10)) ||
                          (is_dcmo_i && (inst_i[24:20] inside {5'h04, 5'h05,
                                                               5'h06, 5'h07}));
  assign cmo_paging_c   = cmo_va_class_c && (prv_i != PRV_M) &&
                          (i_csr_rdata[SATP_MODE_L +: 4] != SATP_MODE_BARE);

  always_comb begin
    is_csr_c     = op_valid_i && (fu_i == FU_CSR);
    is_sys_c     = op_valid_i && (fu_i == FU_SYS);
    // vset 族：decode 给 `fu=FU_VEC`（P1 只有这三条合法；其余在 decode 判非法）
    is_vecop_c   = op_valid_i && (fu_i == FU_VEC);
    is_fp_ctrl_c = (csr_addr_i == CSR_FCSR) || (csr_addr_i == CSR_FFLAGS) ||
                   (csr_addr_i == CSR_FRM);
    // csrrs/csrrc 的源为 0（含 zimm=0）时 ISA 规定"不写 CSR、无副作用"：
    // 这一形态只是读（rdcycle/rdinstret/`csrr rd, csr` 都是它）。若把它当成写，
    // 会对着**只读 CSR** 提交一次同值写（W1 判决非法 → 误 trap），并给 ROB 造出
    // 一次本不该有的 CSR 提交。`is_write_c` 只用于 CSR 写/侧带，不用于 rd 写回。
    rd_only_form_c = ((csr_op_i == CSR_RS) || (csr_op_i == CSR_RC)) && (src_i == 64'd0);
    is_write_c   = (csr_op_i != CSR_NOP) && !rd_only_form_c;
    // I-3a：写只读 CSR 由 ISA 通用规则（csr[11:10]=2'b11）+ pkg 地址级判据
    // 共同决定（探针口看到的是 CSR_NOP 读，csr 侧 `wr_is_write` 项恒 0 ⇒
    // E1 必须自己补；0x7D4/0x7D5/0x7C7 是 01 编码的只读地址）。
    ro_write_c   = is_csr_c && is_write_c &&
                   ((csr_addr_i[11:10] == 2'b11) || csr_ro_addr(csr_addr_i));
    // 实现集外地址 / csr 判决非法 / 分页下的 VA 类 CMO：E1 可见的非法来源
    illegal_c    = (is_csr_c && (!i_csr_hit || i_csr_illegal || ro_write_c)) ||
                   (is_vecop_c && (vs_kind_c == VSET_NONE)) ||
                   // M8：分页使能下的 VA 类行 CMO（判据见上方 cmo_paging_c）
                   cmo_paging_c;
    // mret/sret/wfi 的特权检查（system.md §3 / priv spec 表 4.3–4.5）。
    // TSR/TW 只约束 S/U，M 态恒合法；ecall 的 cause 按特权级取（见下方 ecall_c）。
    // `wfi`：M 恒合法；S 仅 TW=1 非法；**U 恒非法（与 TW 无关）**——I-224。
    priv_ill_c   = op_valid_i &&
                   ((is_mret_i && (prv_i != PRV_M)) ||
                    (is_sret_i && ((prv_i == PRV_U) ||
                                   (prv_i == PRV_S && mstatus_i[MS_TSR]))) ||
                    (is_wfi_i  && (prv_i != PRV_M) &&
                     (mstatus_i[MS_TW] || (prv_i == PRV_U))) ||
                    // A-169（spec/csr.md:309）：CMO 类族（21 条 th.*cache.* + cbo.*）
                    //   M 态不受限；S 态要 SPER=1；U 态要 UCME=1。
                    //   U 态与 SPER 正交（UCME 独立决定）。
                    (is_xt_cache_i &&
                     (((prv_i == PRV_S) && !mcper_sper_i) ||
                      ((prv_i == PRV_U) && !mx_ucme_i))));
    // CSR **读**形态（`csrr` = csrrs/csrrc 且源为 0，或 CSR_NOP）：只读、不写 CSR。
    // I-110b（vendor 用例假设）：设备 store 必须对**后续 CSR 读**可见 ——
    //   `didt_wfi_novec` 的 S 态定时器 handler 先 `sw` 写 CLINT 的 `stimecmp`，
    //   紧接着 `csrr sip`（两条指令之间没有 fence）就要求 STIP 已撤销。本核的
    //   store 是"退休后 drain"（A-02/A-5），因此 CSR 读必须等**已退休 store 全部
    //   写回**（`sq_empty_i` = LSU 的屏障静止判据 `sq_bar_ok`，只含 committed 项，
    //   不会被更年轻的未退休 store 卡住）。
    //   刻意**不**复用 fence 的完整屏障：不等 `fence_ack`、不触发 L1D clean、
    //   不等 MSHR/fill —— 只把"设备写已出队"这件事对齐，代价是 CSR 读在 store
    //   出队期间多等几拍。
    //   **只对读生效**：写 CSR（csrw/csrrw/csrs/csrc 带非零源）不等，避免写链上
    //   叠加等待；`csrw` 之后再 `csrr` 的那条读自己会等。
    csr_rd_c     = is_csr_c && !is_write_c;
    // 排空条件：fence/fence.i/SYNC 需 SQ 空 + ack；CSR 读只需 SQ 空；其余不等
    // I-593：行类 icache CMO 在 fence 通道 ack 那拍不 fire，改起 L1I cacheop，
    //   引擎 done 后由 icmo_req_q && icmo_done_i 放行（下方时序块）。
    //   `fence_ack_i` 是 LSU 屏障 done 的窄电平，当拍必须采样锁存，否则丢失。
    // I-594：l2cache.* 同型 —— ack 后起 L2 整表 CMO，CIU 完成响应脉冲放行。
    // I-595：按行 dcache CMO —— ack 后先 L1D 单行引擎（dcmo_req_q && done 电平
    //   置 dcmo_l1_done_q），l2_en 的 4 条再经 CIU 按行 CMO，完成脉冲放行。
    // M8：分页下的 VA 类行 CMO 是**非法指令** ⇒ 不排空、不发起任何维护，直接
    //   由 fire_c 提交精确例外（`!illegal_c` 同时撤掉 fence_req_o）。
    drain_ok_c   = cmo_paging_c ? 1'b1
                 : ((is_sys_c && (is_fence_inst_i || is_fencei_inst_i))
                     ? ((is_fencei_inst_i && is_icmo_line_i) ? (sq_empty_i && icmo_done_c)
                      : (is_l2cmo_i                          ? (sq_empty_i && l2cmo_done_i)
                      : (is_dcmo_i ? (sq_empty_i && (dcmo_l2_en_i ? dcmo_l2_done_i
                                                                  : dcmo_l1_done_q))
                                   : (sq_empty_i && fence_ack_i))))
                     : (csr_rd_c ? sq_empty_i : 1'b1));
    // ecall：uop_t 无字段，由 core_top 用 `uop.inst` 判定后从 `is_ecall_i` 送入
    // （I-7：cause 在本单元按执行时特权级决定）。
    ecall_c      = is_sys_c && is_ecall_i;
  end

  // =======================================================================
  // D-RVV-01：vset 族的操作数（vtype / AVL / rs1=x0）——语义唯一出处 = 编码
  // =======================================================================
  assign vs_kind_c   = dec_vset_kind(inst_i);
  // vtype：vsetvl 取 rs2 的**值**；vsetvli/vsetivli 取指令里的 vtypei（decode_pkg 统一口径）
  assign vs_vtype_c  = (vs_kind_c == VSET_VL) ? src2_i : dec_vtypei(inst_i, vs_kind_c);
  // IVLI 的 AVL 是 uimm5（decode 写进 uop.imm ⇒ core_top 的 sys_csr_imm 通路送到 src_i）
  assign vs_avl_c    = (vs_kind_c == VSET_IVLI) ? src_i : rs1_val_i;
  assign vs_fire_c   = fire_c && is_vecop_c && (vs_kind_c != VSET_NONE);
  assign vset_valid_o     = vs_fire_c;
  assign vset_vtype_o     = vs_vtype_c;
  assign vset_avl_o       = vs_avl_c;
  assign vset_avl_vlmax_o = (inst_i[19:15] == 5'd0);   // rs1 = x0
  assign vset_rd_x0_o     = dst_is_x0_i;

  // ---- 已完成的同一 uop（tag 绑定，跨 uop 无死拍）------------------------
  logic             fired_q;
  logic [ROB_W-1:0] fired_tag_q;

  assign already_done_c = fired_q && (rob_tag_i == fired_tag_q);

  // 串行项完成：有效 + ROB head + 排空满足 + 未完成过 + 当拍无 flush
  assign fire_c = rst_n_i && op_valid_i && (is_csr_c || is_sys_c || is_vecop_c) &&
                  is_rob_head_i && drain_ok_c && !already_done_c && !flush_i;

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      fired_q     <= 1'b0;
      fired_tag_q <= '0;
    end else if (flush_i || !op_valid_i) begin
      fired_q     <= 1'b0;
      fired_tag_q <= '0;
    end else if (fire_c) begin
      fired_q     <= 1'b1;
      fired_tag_q <= rob_tag_i;
    end
  end

  // =======================================================================
  // CSR 读 / 写数据
  // =======================================================================
  // 读查询：地址进 csr，旧值出 o_rdata。CSRRW rd=x0 只抑制读回写，不抑制查询。
  // M8：非 CSR 的 VA 类行 CMO 借同一口读 satp（判据见上方 `cmo_paging_c`）。
  //   两者由 `fu_i` 互斥，`is_csr_c` 优先；core_top 对 exec 探针硬钉
  //   `i_commit_op=CSR_NOP` ⇒ 这次读无写、无副作用。
  assign csr_req_o        = is_csr_c || cmo_va_class_c;
  assign csr_addr_o       = is_csr_c ? csr_addr_i : CSR_SATP;
  assign csr_op_o         = is_csr_c ? csr_op_i : CSR_NOP;
  assign csr_rd_is_x0_o   = dst_is_x0_i;
  always_comb begin
    unique case (csr_op_i)
      CSR_RS:  eff_wdata_c = i_csr_rdata |  src_i;
      CSR_RC:  eff_wdata_c = i_csr_rdata & ~src_i;
      CSR_RW:  eff_wdata_c = src_i;
      default: eff_wdata_c = 64'd0;              // CSR_NOP
    endcase
  end
  // I-1：提交路径（retire 固定 CSR_RW）拿最终值。
  assign csr_wdata_o      = eff_wdata_c;
  // I-143：`is_fp_ctrl_c`（fflags/frm/fcsr/fxcr）**不再**从提交路径剔除 —— fcsr 家族
  // 的存储已经搬进 `openpif_csr`（唯一权威，含 WARL 与 csrrs/csrrc 合并），所以这些
  // 写必须走正常 CSR 提交口；若继续 `&& !is_fp_ctrl_c`，`csrrw fcsr` 会“不 trap 但
  // 写被丢”。下面的 `wb_fcsr_*`/`fcsr_we_o` 旧 FPU side-band 保留但已无对端。
  assign csr_write_o      = is_csr_c && is_write_c && !illegal_c;

  // rd = 旧读值（三种操作一致）；非法、rd=x0 时不写。
  // I-40：**不能用 `is_write_c` 门控**。ISA 语义里 csrrw/csrrs/csrrc 都把 CSR 的
  // **旧值**写给 rd（csrrs/csrrc 只是"是否顺带改 CSR"的差别）；把 rd 的写回绑在
  // "本指令会改 CSR"上，会让 rdcycle/rdinstret（= csrrs rd, c00/c02, x0）以及
  // "csrrs rd, csr, x0" 这类只读访问**永不写 PRF**：写回 lane 依然有效、唤醒/就绪
  // 记分板照样置位，消费者却在 PRF 里读到该 preg 的旧内容（CoreMark 里表现为
  // rdcycle 后的 sd 存下 0xffff...a001）。见 verification/tb/core/selftest/gen_csr_dep.py。
  // vset：rd = o_set_rd（新 vl）；其余 CSR：旧读值
`ifdef QY_MUT_EX_SYS_I2
  // 变异测试专用（`verification/tb/unit/vector/run.sh --mut-i2`）：扰动真 CSR 的 rd 值，
  // 用来证明 I-2 断言没有被放宽成恒真。默认不定义，综合/正常仿真不受影响。
  assign rd_o       = is_vecop_c ? vset_rd_i : (i_csr_rdata ^ 64'd1);
`else
  assign rd_o       = is_vecop_c ? vset_rd_i : i_csr_rdata;
`endif
  assign rd_valid_o = fire_c && !illegal_c && !dst_is_x0_i &&
                      (is_csr_c || (is_vecop_c && vset_wr_rd_i));

  // =======================================================================
  // 完成项 / ROB 侧带（单拍；同一 uop 只一次）
  // =======================================================================
  assign wb_valid_o       = fire_c;
  assign wb_rob_tag_o     = rob_tag_i;
  assign wb_csr_en_o      = fire_c && csr_write_o;
  assign wb_csr_addr_o    = csr_addr_i;
  assign wb_csr_wdata_o   = eff_wdata_c;
  assign wb_fcsr_en_o     = fire_c && is_csr_c && is_write_c && !illegal_c && is_fp_ctrl_c;
  assign wb_fcsr_wdata_o  = {56'd0, frm_new_c, fflags_new_c};

  // =======================================================================
  // fcsr / fflags / frm（FPU 持有；本单元只给合并后的写数据）
  // =======================================================================
  always_comb begin
    fflags_new_c = i_fflags;
    frm_new_c    = i_frm;
    if (is_csr_c && is_write_c && !illegal_c) begin
      if (csr_addr_i == CSR_FCSR) begin
        fflags_new_c = eff_wdata_c[4:0];
        frm_new_c    = eff_wdata_c[7:5];      // FCSR: frm = [7:5]
      end else if (csr_addr_i == CSR_FFLAGS) begin
        fflags_new_c = eff_wdata_c[4:0];
      end else if (csr_addr_i == CSR_FRM) begin
        frm_new_c    = eff_wdata_c[2:0];      // FRM: 3-bit CSR 本体
      end
    end
  end

  assign frm_o        = frm_new_c;
  assign fcsr_we_o    = fire_c && is_csr_c && is_write_c && !illegal_c && is_fp_ctrl_c;
  assign fcsr_wdata_o = {56'd0, frm_new_c, fflags_new_c};

  // =======================================================================
  // 串行化握手
  // =======================================================================
  assign ser_req_o   = rst_n_i && (is_csr_c || is_sys_c || is_vecop_c) &&
                       !already_done_c && !flush_i;
  assign ser_done_o  = fire_c;
  // `fence_req_o` 必须与 `fire_c` 同口径带 `is_rob_head_i`（I-260）。
  //   漏这一位时，一条**投机进入** P3 的 fence（比 ROB 头年轻）也会去拉 LSU 的
  //   排空通道：LSU 每 2 拍 arm/done 一次 `bar_pending_q`，而 `new_ok` 含
  //   `!bar_pending_q` ⇒ 更老的 mem op 被拦在发射口，永远进不了 LSU ⇒ 那条更老
  //   指令永远不退休 ⇒ 这条 fence 永远成不了 ROB 头 ⇒ 自锁。
  //   实测（m3_pte_visibility，S7c 的 `sd zero,0(s3)`）：retire_events 冻在 351、
  //   ROB 头 pc=0x8000051c 从未被 LSU 受理（`+lsu_trace` 无对应 `S` 行），而
  //   `BD kind=010` 每 2 拍一次且 `sq_cnt=0 dr_v=0 lq_cnt=0 pipe=00 nc*=0 mshr=0`
  //   —— 屏障侧全静止，只有那条投机 `sfence.vma`(0x8000054c) 在反复拉排空。
  //   排空判据（只等 committed store）在 fence 不是 ROB 头时本来就没有意义，
  //   故等待期不请求：延迟到 ROB 头那拍再由 `fire_c` 完成同一判据。
  assign fence_req_o = rst_n_i && is_sys_c &&
                       (is_fence_inst_i || is_fencei_inst_i) &&
                       is_rob_head_i &&
                       !already_done_c && !flush_i &&
                       // M8：非法（分页下的 VA 类行 CMO）不得起屏障/L1D clean：
                       //   这条指令只会提交例外，任何维护都会是"用错的地址做实事"。
                       !illegal_c &&
                       // I-593/I-594：cacheop 已起（L1I/L2 维护在跑）就撤屏障通道
                       //   请求 —— 否则 LSU 每 2 拍重新 arm/ack 屏障（l2cache 的
                       //   scan 上万拍），期间反复重跑 clean-all 纯属空转，还会把
                       //   排空后的写回搅进维护窗口。排空已在首个 ack 拍达成。
                       !icmo_req_q && !l2cmo_req_q && !dcmo_req_q;
  assign fence_ack_o = fence_req_o && sq_empty_i && fence_ack_i;

  // ---- I-593：行类 icache CMO 的 L1I cacheop 时序块（声明已前置，VCS 文本序）----
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      icmo_req_q <= 1'b0;
    end else if (flush_i || fire_c || already_done_c) begin
      icmo_req_q <= 1'b0;
    end else if (fence_ack_o && is_fencei_inst_i && is_icmo_line_i) begin
      icmo_req_q <= 1'b1;
    end
  end
  assign icmo_req_o = icmo_req_q && !already_done_c && !flush_i;
  // 操作数：rs1。**只在 rs1 已是 PA 时可达**（M8）：
  //   * `icache.ipa`：rs1 按定义就是 PA；
  //   * `icache.iva`：VA 类，分页生效（satp.MODE!=Bare 且 prv!=M）时被判非法指令
  //     （cmo_paging_c），到不了这里；Bare / M 态下 VA==PA（M 态不受 satp 约束）。
  assign icmo_va_o  = src_i;

  // ---- I-594：th.l2cache.* 的 L2 整表 CMO 请求 ----------------------------
  // fence 类屏障 ack 那拍锁存请求；`l2cmo_req_o` 电平保持到 core_top 侧受理
  // （L2 槽位装载），CIU 完成响应脉冲 `l2cmo_done_i` 当拍 fire_c 放行退休。
  // （l2cmo_req_q 声明已前置。）
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      l2cmo_req_q <= 1'b0;
    end else if (flush_i || fire_c || already_done_c) begin
      l2cmo_req_q <= 1'b0;
    end else if (fence_ack_o && is_l2cmo_i) begin
      l2cmo_req_q <= 1'b1;
    end
  end
  assign l2cmo_req_o = l2cmo_req_q && !already_done_c && !flush_i;

  // ---- I-595：按行 dcache CMO --------------------------------------------
  // ① L1D 单行引擎：fence 类屏障 ack 拍锁存请求，req 电平保持到引擎 done；
  //   done 见到的那拍置 dcmo_l1_done_q（l2_en 的 4 条随即转入 CIU 相位）。
  //   （dcmo_req_q/dcmo_l1_done_q 声明已前置；L1D op 不经过本单元 —— core_top
  //   按 decode_pkg::xth_dcmo_line 直接驱动 LSU 的 line_cmo_op_i。）
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      dcmo_req_q     <= 1'b0;
      dcmo_l1_done_q <= 1'b0;
    end else if (flush_i || fire_c || already_done_c) begin
      dcmo_req_q     <= 1'b0;
      dcmo_l1_done_q <= 1'b0;
    end else begin
      if (fence_ack_o && is_dcmo_i) dcmo_req_q <= 1'b1;
      if (dcmo_req_q && dcmo_done_i) dcmo_l1_done_q <= 1'b1;
    end
  end
  assign dcmo_req_o = dcmo_req_q && !already_done_c && !flush_i;
  // 操作数：rs1 = PA（M8）。PA 类（cpal1/cpa/ipa/cipa）本来就是 PA；VA 类
  // （cval1/cva/iva/civa）在分页生效时被判非法指令，到不了这里。
  assign dcmo_pa_o  = src_i[PA_W-1:0];
  // ② CIU 按行相位（仅 l2_en 的 6 条：cpa/cva/ipa/iva/cipa/civa；core_top 用
  //   sent 位收口，done 脉冲放行）
  assign dcmo_l2_req_o   = dcmo_req_q && dcmo_l1_done_q && dcmo_l2_en_i &&
                           !already_done_c && !flush_i;
  assign dcmo_l2_addr_o  = src_i[PA_W-1:0];

  // =======================================================================
  // SYS 完成脉冲（W1 提交语义由 retire/ROB 执行，这里给单拍完成）
  // =======================================================================
  assign xret_valid_o = fire_c && (is_mret_i || is_sret_i) && !priv_ill_c;
  assign xret_sret_o  = is_sret_i;
  assign wfi_o        = fire_c && is_wfi_i && !priv_ill_c;
  assign ebreak_o     = fire_c && is_ebreak_i;
  assign dret_o       = fire_c && is_dret_i && !priv_ill_c;

  // =======================================================================
  // 异常（优先级：解码期已判定 > 非法 CSR / 写只读 CSR > xret/wfi 特权 >
  //       ebreak > ecall）
  // 只前送 E1 可见判决，W1 的 trap 优先级仍由 retire 统一处理。
  // 前四类互斥（同一条指令只有一种违规）；ebreak 与 ecall 由 `inst` 唯一确定，
  // 也不可能同时成立。ecall 的 cause 依赖执行时的特权级（I-7）。
  // =======================================================================
  always_comb begin
    exc_valid_o = 1'b0;
    exc_cause_o = EXC_NONE;
    exc_tval_o  = '0;
    if (op_valid_i && dec_exc_valid_i) begin
      exc_valid_o = 1'b1;
      exc_cause_o = dec_exc_cause_i;
      exc_tval_o  = dec_exc_tval_i;
    end else if (illegal_c) begin
      exc_valid_o = 1'b1;
      exc_cause_o = EXC_ILLEGAL;
      exc_tval_o  = VA_W'(inst_i);           // mtval = 指令码（system.md §4）
    end else if (priv_ill_c) begin
      exc_valid_o = 1'b1;
      exc_cause_o = EXC_ILLEGAL;
      exc_tval_o  = VA_W'(inst_i);
    end else if (is_ebreak_i) begin
      exc_valid_o = 1'b1;
      exc_cause_o = EXC_BREAKPOINT;
      exc_tval_o  = pc_i;                    // ebreak 的 mtval = 断点 PC
    end else if (ecall_c) begin
      // ecall 的 mtval = 0（priv spec §3.1.16）
      exc_valid_o = 1'b1;
      exc_cause_o = (prv_i == PRV_M) ? EXC_ECALL_M :
                    (prv_i == PRV_S) ? EXC_ECALL_S : EXC_ECALL_U;
      exc_tval_o  = '0;
    end
  end

  // =======================================================================
  // SIM 断言（契约检查，不参与综合）
  // =======================================================================
`ifndef SYNTHESIS
  // 采样方式（2026-12-02，与 I-8/MULW4/f1_pred 同型）：`rd_o` 在 :339 多了一级
  // `is_vecop_c` mux，即使 is_vecop_c=0 也比 i_csr_rdata 晚一个 delta 稳定；
  // VCS 在 `rd_valid_o` 上升的 delta 里求值 always_comb 会采到 mux 未稳定的旧值
  // （ISA_FP/ISA_IMAC/didt_wfi_novec 误报）。判据**逐字不变**，只把采样点移到时钟沿。
  always_ff @(posedge clk_i) begin
    if (is_csr_c && csr_write_o && (csr_wdata_o != eff_wdata_c))
      $error("ex_sys: csr_wdata_o must be the per-op effective value (I-1)");
    // vset：vill 时 o_set_rd 必须为 0（RVV 1.0 §6.4：vill ⇒ vl=0），且不得写非零 rd
    if (is_vecop_c && vset_vill_i && (vset_rd_i != 64'd0))
      $error("ex_sys: vill vset must report vl=0");
    // vset 族走 FU_CSR 子类，但 rd 写的是**计算出的 vl**（RVV §6.x），不是旧 CSR 读值
    // ⇒ I-2 的判据范围必须排除 is_vecop_c（否则 VCS 在 ISA_FP/IMAC/didt 报 80/3/25 次）。
    if (rd_valid_o && is_csr_c && !is_vecop_c && (rd_o != i_csr_rdata))
      $error("ex_sys: rd must be the old CSR read value (I-2)");
    if (ser_done_o && (wb_valid_o !== 1'b1))
      $error("ex_sys: ser_done and wb_valid must be the same single cycle");
    if (flush_i && (ser_done_o || xret_valid_o || wfi_o || ebreak_o || dret_o))
      $error("ex_sys: completion pulse during flush (I-6)");
  end
`endif

endmodule
