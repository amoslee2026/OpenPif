// openpif_exec_top.sv — ALU 侧执行块顶层（E1：ALU / BR / AGU + PRF）
//
// 职责
//   把本 wave 的五个叶子 IP 连成 block 边界：
//     - `openpif_alu`   ×4：P0/P1/P2（ALU）+ P3（ALU/BR 共用口）；
//     - `openpif_branch`×1：2 lane 分支条件/目标 + mispredict；
//     - `openpif_agu`   ×1：2 lane（P6/P7）地址生成 + 跨 4 KB；
//     - `openpif_ex_sys`×1：P3 共享口的 CSR/SYS（串行、写 w3、fence 排空、xret）；
//     - `openpif_prf`   ×1：9 组 18 读口 / 8 写口（int：8 标量组 + rp8 向量组；
//       读口数见 exec_pkg `PRF_RD_GROUPS_TOTAL`/`PRF_INT_RD_PORTS`）+ fp 4R2W。
//   同时给出 `wb_pkt_t` 兼容的写回包（w0–w3）、最老 mispredict 的重定向请求、
//   CSR 读查询/W1 提交侧带与串行化握手（`csr_*`/`sys_*`/`ser_*`/`xret_*`），
//   以及 I2 bypass 网络要用的有效写总线。
//
// 时钟 / 复位
//   单时钟 `clk_i`；ALU/BR/AGU/PRF 无 flop，`rst_n_i` 只服务 `openpif_ex_sys`
//   的「已完成 tag」寄存器（CSR/SYS 单次提交）。PRF 项有效性由 rename/freelist
//   的 valid 语义屏蔽（rtl/mem PRF 契约）。E1 组合结果不进寄存器——ALU 距离 1
//   依赖 `e1_res` 直通（backend.md §4），加一级寄存器会把 `FIX-1` 距离变成 2。
//
// 关键不变量
//   - I-1 写口分配固定（backend.md §4 表）：w0–w2 = ALU P0–P2，w3 = ALU P3 与
//     ex_sys 的 CSR/SYS 共享（`sys_valid_i` 期间 w3 归 ex_sys，二者同一发射口，
//     结构上互斥）；
//     w4 = MUL/DIV（`mdu_wb_*`，单口，`openpif_mdu_top` 内部仲裁）；
//     w5 = LSU load/AMO（`lsu_wb_*`）；w6/w7 按阵列契约预留、本层不驱动。
//     两个外部写口的 `is_fp`/`fflags`/`exc_*` MUST 为 0（fp 结果走 `fp_wr_*`，
//     异常只在 W1 由 ROB 侧处理）；本层不做类型转换，SIM 下由断言检查该契约。
//   - I-2 flush 门控：`flush_i && rob_younger(tag, flush_tag_i)` 取消该端口的 WB 与
//     PRF 写（interface.md §5 的 `flush_mask` 口径）。比较 MUST 是 wrap-safe 的
//     模 2^ROB_W 有符号差（`openpif_exec_pkg::rob_younger`），裸无符号 `>` 在
//     255→0 回绕时会把「更老」判成「更年轻」，导致已取消的指令仍写 PRF。
//     外部写口在本层**再门控一次**（与 MDU/LSU 自身的 kill 冗余但幂等）。
//   - I-3 重定向只按最老 mispredict 一条：两 lane 同时 mispredict 时取 `rob_tag`
//     更老者（`rob_older`，wrap-safe），另一条被 `br_mask` 语义抑制（backend.md §7）。
//   - I-4 分支错误只走 `flush`，不产生 replay；本层不输出 replay 信号。
//   - I-5 所有输出都是 E1 拍内组合有效（valid 与 payload 同拍），下游在
//     `M1` 末尾采样。
//   - I-6 分支与 AGU 结果不做 flush 门控：分支本身就是 flush 的产生源；
//     AGU 地址进入 LSU 后由 LSU 的 `kill` 语义撤销（memory.md §3）。
//   - I-7 同拍 load 前递（`LD_USE_BYPASS`，默认 1）：w5（LSU load/AMO）写 PRF 的
//     **同一拍**，14 个 int 读口若读到同一 preg，直接返回 `int_wr_data[5]`，不等
//     阵列落盘。这是 issue 侧"同拍唤醒"（`openpif_issue_top` 的同名参数）的数据
//     通路：消费者在生产者写回拍发射，读旧值的阵列会给出陈旧操作数。
//     * 唯一的额外组合路径是 lsu_wb → rd_data_o；w5 的数据来自 LSU 端口，不依赖
//       本层任何读口，**不构成组合环**（区别于 ALU 写口的自反旁路：那需要排除
//       读写同口，本层的前递源只有 w5，且 MEM 口的自身写回在后续拍）。
//     * 命中的前提是 `int_wr_en[5]`（已含 flush 门控与 x0 抑制）——被 flush 的
//       load 不会前递，与 IQ 侧被 flush 掩掉的同拍唤醒集合严格一致。
//     * 置 0 时 `rd_data_o` 回到"纯阵列读旧值"，配合 issue 侧同拍唤醒置 0 即为
//       改动前的时序/口径。
//   - I-8 MUL 早一拍（`MUL_W4_BYPASS`，exec_pkg 宏，默认 0）：w4 = MDU 写回的
//     **同一拍**，命中同 preg 的读口直接返回 w4 写总线数据（`int_wr_data[4]` =
//     `mdu_wb_i.data`，已是最终 64 b：`mulw` 的 32 b 截断 + sext 在 `openpif_mul`
//     内完成，本层不做任何宽度重塑）。消费侧由 issue 侧的同拍唤醒
//     （`wake_early_mul`）保证"被唤醒的消费者本拍就要读这个值"。
//     * 门控与 `int_wr_en[4]` **完全同源**（含 `flush_i && rob_younger`、
//       `wb_dead_tag_i`、`dst_preg != 0`）⇒ "唤醒 ⟺ 本拍 PRF 写"按构造成立；
//       被杀的 MUL 既不写阵列也不前递（`mul` 的 `wb_q.valid` 另有 `!m1_kill`）。
//     * **只做组 0..2（ALU 分区的 P0–P2 读口）**：早唤醒只开 ALU 分区
//       （`MUL_W4_WAKE_ALU`），其余组的项这一拍不可能发射（源就是本拍才写的
//       preg，`rdy_q` 未置位）⇒ 加臂只是负载。组 3（P3 = 分支/CSR）除此之外还有
//       结构理由：读 → 分支 mispredict → flush → `int_wr_en[4]` 是真实组合环。
//     * 四个前递源**互斥**（一个 preg 在飞期只有一个生产者：E2 = load、w4 = MDU、
//       w5 = LSU/FPU-int、其余 = 阵列旧值）⇒ 读 mux 用"掩码或"（DC 映射成
//       AOI22 + INV 两级，与改动前的 3:1 同级），不是优先级链；SIM 断言
//       `MUL_W4_HIT_XOR` 把互斥性变成可观测的硬约束。
//
// @spec-ref spec/design/microarch/backend.md §2（exec block 端口契约）
// @spec-ref spec/design/microarch/backend.md §3（P4 = MUL/DIV 共用发射口）
// @spec-ref spec/design/microarch/backend.md §4（PRF 读组/bypass、e1_res 直通、
//   写口 w4 = MUL/DIV、w5 = LSU load/AMO）
// @spec-ref spec/design/microarch/backend.md §5.1/§5.2（E1 延迟 1、ALU/BR/AGU）
// @spec-ref spec/design/microarch/backend.md §7（最老 mispredict 单点重定向）
// @spec-ref spec/design/microarch/interface.md §5（flush_mask 与恢复顺序）
// @spec-invariant `alu_b_i` 对 LUI/AUIPC 承载立即数，其余 ALU 操作承载 rs2。
// @spec-invariant 外部写口只写 PRF，不参与本层 bypass 优先级；bypass 端口已包含
//   w0–w7 的有效写总线，由 I2 与 `e1_res` 一起排序。
// @agent-caution CSR/SYS 侧信号由 `openpif_ex_sys` 产生并直接引到块边界
//   （`csr_*`/`sys_*`/`ser_*`/`xret_*`/`fcsr_*`）；本层只做 w3 的 ALU/SYS 二选一。
//   把 `mdu_wb`/`lsu_wb` 接到 w4/w5 时不得改变其 `rob_tag`，否则 flush 门控与
//   ROB 对齐会错位。**不要**把 DIV 另接一条写口：w4 是本块唯一可用的乘除写口。
// @agent-caution `sys_valid_i` 与 `alu_valid_i[3]` 必须由发射逻辑保证互斥（同一
//   P3 口）；同时有效时 w3 归 ex_sys、ALU P3 结果被丢弃。`rst_n_i` 必须由
//   core_top 接到全局复位，否则 ex_sys 永远停在复位态（不产生完成脉冲）。

module openpif_exec_top import openpif_params_pkg::*, openpif_types_pkg::*,
    openpif_exec_pkg::*; #(
    // ---- 同拍 load 数据前递（I-7）----------------------------------------
    // 与 `openpif_issue_top` 的同名参数是**同一个逻辑开关**：两者必须同时为 1
    // 才是"load 写回拍消费者即可发射并拿到数据"；任一侧置 0 都回到改动前口径
    // （issue 侧置 0 时本前递不会被任何消费者依赖，也不会改变行为）。
    parameter bit LD_USE_BYPASS = 1'b1,
    // ---- 累加数早唤醒的读口前递（I-584 修复，与 issue_top 同名同逻辑开关）----
    // MAC 的累加数走**读组 7 的 s1**（`rd_addr_i[7][1]`）。`MUL_ACC_WAKE=1` 时 IQ
    // 会在生产者写回（w4）**前 1–2 拍**就唤醒消费者，消费者可能在 w4 写回**同拍**
    // 发射（gap 3）：此时 PRF 读仍是旧值，而 `openpif_mul` 的 M1/E2 晚旁路最早也只
    // 在消费者 M1/E2 拍生效（gap 1/2），**覆盖不到 gap 3** ⇒ 必须由本层把 w4 写总线
    // 前递进读组 7 的 s1。E2/w5 前递本来已覆盖全组（`g != 3`）。
    // 默认 1（与 issue_top 同步，2026-12-02 修好 `th.mac` 后翻回）；回退用
    // `-DQY_MAC_ACC_WAKE_NO`（与 issue_top 是**同一个宏**，两边必须同开同关）。
`ifdef QY_MAC_ACC_WAKE_NO
    parameter bit MUL_ACC_WAKE = 1'b0
`else
    parameter bit MUL_ACC_WAKE = 1'b1
`endif
    ,
    // S2/M4：向量执行面（第 9 发射口 + 第 9 PRF 读组）。仅 +define+OPENPIF_RVV
    // 构建置 1；默认 0 ⇒ 本块所有向量端口/逻辑被常量折叠，网表逐位不变。
    parameter bit VEC_RD_GROUP = 1'b0
) (
    input  logic                                        clk_i,
    // ex_sys 的「已完成 tag」寄存器复位；纯组合叶子不使用（本层原本无复位）
    input  logic                                        rst_n_i,

    // ---- I2 → E1：ALU 四端口（P0/P1/P2 + P3）-------------------------------
    input  logic [3:0]                                  alu_valid_i,
    input  alu_op_e [3:0]                               alu_op_i,
    input  logic [3:0][63:0]                            alu_a_i,
    input  logic [3:0][63:0]                            alu_b_i,
    input  logic [3:0][VA_W-1:0]                        alu_pc_i,
    input  logic [3:0][PREG_W-1:0]                      alu_dst_i,
    input  logic [3:0][ROB_W-1:0]                       alu_rob_i,

    // ---- I2 → E1：分支（lane0 优先 / lane1 次老）---------------------------
    input  logic [1:0]                                  br_valid_i,
    input  br_op_e [1:0]                                br_op_i,
    input  logic [1:0][63:0]                            br_a_i,
    input  logic [1:0][63:0]                            br_b_i,
    input  logic [1:0][VA_W-1:0]                        br_pc_i,
    input  logic [1:0][63:0]                            br_imm_i,
    input  logic [1:0]                                  br_pred_taken_i,
    input  logic [1:0][VA_W-1:0]                        br_pred_target_i,
    input  logic [1:0][BR_ID_W-1:0]                     br_id_i,
    input  logic [1:0][ROB_W-1:0]                       br_rob_i,
    // 分支的目的 preg / 指令长度：JAL/JALR 的链接值 = pc + len（RVC=2，其余 4）。
    // 条件分支 dst=0（exec 侧 x0 门控抑制 PRF 写），但仍要给 ROB 一个完成项。
    input  logic [1:0][PREG_W-1:0]                      br_dst_i,
    input  logic [1:0][2:0]                             br_len_i,   // 字节数：2（RVC）或 4

    // ---- I2 → E1：AGU 双 lane ---------------------------------------------
    input  logic [1:0]                                  agu_valid_i,
    input  logic [1:0][63:0]                            agu_base_i,
    input  logic [1:0][63:0]                            agu_offset_i,
    // I-221：canonical 判定使能（全核唯一出处 = core_top 的 `canon_en`：
    //   Sv39 生效 + 当前特权级非 M）。
    //   **数据侧（AGU）与取指侧（branch）必须分开**：MPRV=1 且 MPP!=M 时，M 态的
    //   load/store 按 MPP 翻译（satp 生效），此时数据 VA 的 canonical 判定必须开；
    //   同一拍的**取指**仍按当前特权 M（不翻译），canonical 判定必须关。
    //   取指侧用 `canon_en_i`，AGU 用 `canon_en_mem_i`（= satp 生效 && 有效特权 != M）。
    input  logic                                        canon_en_i,
    input  logic                                        canon_en_mem_i,
    input  mem_size_e [1:0]                             agu_size_i,
    input  logic [1:0]                                  agu_is_store_i,

    // ---- CSR / SYS（P3 共享口的 FU_CSR/FU_SYS uop；`openpif_ex_sys`）------
    // 该口与 ALU P3 互斥（同一发射口）：sys_valid_i 期间 w3 由 ex_sys 驱动。
    input  logic                                        sys_valid_i,
    input  fu_e                                         sys_fu_i,
    input  logic [11:0]                                 sys_csr_addr_i,
    input  csr_op_e                                     sys_csr_op_i,
    input  logic [63:0]                                 sys_src_i,
    input  logic [PREG_W-1:0]                           sys_dst_i,
    input  logic                                        sys_dst_is_x0_i,
    input  logic [ROB_W-1:0]                            sys_rob_i,
    input  logic [VA_W-1:0]                             sys_pc_i,
    input  logic [31:0]                                 sys_inst_i,
    input  logic                                        sys_is_rob_head_i,
    input  logic                                        sys_is_fence_i,
    input  logic                                        sys_is_fencei_i,
    input  logic                                        sys_is_wfi_i,
    input  logic                                        sys_is_ebreak_i,
    input  logic                                        sys_is_mret_i,
    input  logic                                        sys_is_sret_i,
    input  logic                                        sys_is_dret_i,
    input  logic                                        sys_is_ecall_i,
    input  logic                                        sys_dec_exc_valid_i,
    input  exc_cause_e                                  sys_dec_exc_cause_i,
    input  logic [VA_W-1:0]                             sys_dec_exc_tval_i,
    input  logic [1:0]                                  sys_prv_i,
    input  logic [63:0]                                 sys_mstatus_i,
    // A-169（spec/csr.md:309）：th.*cache.* 的 S/U 态权限门控输入
    input  logic                                        sys_is_xt_cache_i,
    input  logic                                        mcper_sper_i,
    input  logic                                        mx_ucme_i,

    // CSR 读/合法性返回（openpif_csr 组合读口；fcsr 由 core_top 以 ext 认领）
    input  logic [63:0]                                 csr_rdata_i,
    input  logic                                        csr_hit_i,
    input  logic                                        csr_illegal_i,

    // ---- D-RVV-01：vset 族（fu=FU_VEC）经 P3 槽 ---------------------------------
    input  logic [63:0]                                 vec_rs1_val_i,   // GPR[rs1] 原始值
    input  logic [63:0]                                 vec_src2_i,      // GPR[rs2] 原始值
    input  logic [63:0]                                 vec_set_rd_i,    // vec_ctrl.o_set_rd
    input  logic                                        vec_set_wr_rd_i, // vec_ctrl.o_set_wr_rd
    input  logic                                        vec_set_vill_i,  // vec_ctrl.o_set_vill
    output logic                                        vec_set_valid_o,
    output logic [63:0]                                 vec_set_vtype_o,
    output logic [63:0]                                 vec_set_avl_o,
    output logic                                        vec_set_avl_vlmax_o,
    output logic                                        vec_set_rd_x0_o,

    // fence / fence.i / SYNC 排空握手
    input  logic                                        sq_empty_i,
    input  logic                                        fence_ack_i,
    // I-593：行类 icache CMO 的 L1I cacheop（ex_sys 序列化点扩展）
    input  logic                                        sys_is_icmo_line_i,
    output logic                                        sys_icmo_req_o,
    output logic [63:0]                                 sys_icmo_va_o,
    input  logic                                        sys_icmo_done_i,
    // I-594：th.l2cache.* 的 L2 整表 CMO（CIU 口）
    input  logic                                        sys_is_l2cmo_i,
    output logic                                        sys_l2cmo_req_o,
    input  logic                                        sys_l2cmo_done_i,
    // I-595：按行 dcache CMO（L1D 单行引擎 + CIU 按行相位）
    input  logic                                        sys_is_dcmo_i,
    input  logic                                        sys_dcmo_l2_en_i,
    output logic                                        sys_dcmo_req_o,
    output logic [PA_W-1:0]                             sys_dcmo_pa_o,
    input  logic                                        sys_dcmo_done_i,
    output logic                                        sys_dcmo_l2_req_o,
    output logic [PA_W-1:0]                             sys_dcmo_l2_addr_o,
    input  logic                                        sys_dcmo_l2_done_i,

    // fcsr 现状（FPU 持有）
    input  logic [4:0]                                  fflags_i,
    input  logic [2:0]                                  frm_i,

    // ex_sys → core_top：CSR 读查询与 W1 提交侧带
    output logic                                        csr_req_o,
    output logic [11:0]                                 csr_addr_o,
    output csr_op_e                                     csr_op_o,
    output logic [63:0]                                 csr_wdata_o,
    output logic                                        csr_write_o,
    output logic                                        csr_rd_is_x0_o,
    output logic                                        csr_wb_en_o,
    output logic [11:0]                                 csr_wb_addr_o,
    output logic [63:0]                                 csr_wb_wdata_o,
    output logic                                        fcsr_wb_en_o,
    output logic [63:0]                                 fcsr_wb_wdata_o,
    output logic                                        fcsr_we_o,
    output logic [63:0]                                 fcsr_wdata_o,
    output logic [2:0]                                  frm_o,

    // ex_sys → core_top：w3 写回 / 串行化 / SYS
    output logic                                        sys_rd_valid_o,
    output logic [63:0]                                 sys_rd_o,
    output logic                                        sys_wb_valid_o,
    output logic [ROB_W-1:0]                            sys_wb_rob_o,
    output logic                                        ser_req_o,
    output logic                                        ser_done_o,
    output logic                                        fence_req_o,
    output logic                                        fence_ack_o,
    output logic                                        xret_valid_o,
    output logic                                        xret_sret_o,
    output logic                                        wfi_o,
    output logic                                        ebreak_o,
    output logic                                        dret_o,
    output logic                                        sys_exc_valid_o,
    output exc_cause_e                                  sys_exc_cause_o,
    output logic [VA_W-1:0]                             sys_exc_tval_o,

    // ---- flush 门控 --------------------------------------------------------
    input  logic                                        flush_i,
    input  logic [ROB_W-1:0]                            flush_tag_i,
    // I-98：被 squash 的 ROB tag 位图（core_top 维护：flush 置位年轻 tag、
    // rename 重新分配清位）。**迟到的写回**（流水已跨过冲刷拍）在本层用同一张
    // 位图门控 PRF 写；`flush_i/flush_tag_i` 只覆盖"冲刷当拍"这一种情形。
    input  logic [255:0]                                wb_dead_tag_i,

    // ---- 外部写口 w4：MUL/DIV（`openpif_mdu_top.wb_o`）--------------------
    input  logic                                        mdu_wb_valid_i,
    input  wb_pkt_t                                     mdu_wb_i,

    // ---- 外部写口 w5：LSU load / AMO 数据 ---------------------------------
    input  logic                                        lsu_wb_valid_i,
    input  wb_pkt_t                                     lsu_wb_i,

    // ---- E2 提前写回（load-use 3→2）：LSU 在 M1 拍给出的整数 load 结果 ------
    //   `lsu_e2_wb_*` 比 w5（core_top 的 LSU 完成 FIFO 头）早一拍出现，且**不写
    //   PRF**（真正的 PRF 写仍在下一拍的 w5）。本层只用它做读口前递：命中时
    //   `rd_data_o` 直接返回该数据，使消费者能在 load 的 M1 拍发射。
    //   优先级高于 w5：两者不可能命中同一个 preg（同一 preg 一拍之内不会被
    //   重新分配），但 E2 是本拍才产生的更新值。
    input  logic [1:0]                                  lsu_e2_wb_valid_i,
    input  logic [1:0][PREG_W-1:0]                      lsu_e2_wb_preg_i,
    input  logic [1:0][63:0]                            lsu_e2_wb_data_i,

    // ---- I2 PRF 读（PRF_RD_GROUPS 组双源；末组 = P5 整数源，I-10d）----------
    input  logic [PRF_RD_GROUPS-1:0]                    rd_en_i,
    input  logic [PRF_RD_GROUPS-1:0][1:0][PREG_W-1:0]   rd_addr_i,
    output logic [PRF_RD_GROUPS-1:0][1:0][63:0]         rd_data_o,

    // ---- fp PRF 读 / 写（FPU、LSU fp load 数据）----------------------------
    input  logic [PRF_FP_RD_PORTS-1:0]                  fp_rd_en_i,
    input  logic [PRF_FP_RD_PORTS-1:0][FP_PREG_W-1:0]   fp_rd_addr_i,
    output logic [PRF_FP_RD_PORTS-1:0][63:0]            fp_rd_data_o,
    input  logic [PRF_FP_WR_PORTS-1:0]                  fp_wr_en_i,
    input  logic [PRF_FP_WR_PORTS-1:0][FP_PREG_W-1:0]   fp_wr_addr_i,
    input  logic [PRF_FP_WR_PORTS-1:0][63:0]            fp_wr_data_i,
    // fp 写口的 ROB tag：**只供 SIM 影子阵列报错定位**（openpif_prf_shadow），
    // 不进任何数据通路。综合时可接 0（无功能影响）。
    input  logic [PRF_FP_WR_PORTS-1:0][ROB_W-1:0]       fp_wr_tag_i,

    // ---- 写回包 w0–w3（wb_pkt_t，E1 拍内有效）-----------------------------
    output wb_pkt_t [3:0]                               wb_o,

    // ---- 分支解析结果 ------------------------------------------------------
    output logic [1:0]                                  br_taken_o,
    output logic [1:0][VA_W-1:0]                        br_target_o,
    output logic [1:0]                                  br_misp_o,
    output logic [1:0][BR_ID_W-1:0]                     br_id_o,
    output logic [1:0][ROB_W-1:0]                       br_rob_o,
    output logic [1:0]                                  br_exc_valid_o,
    output exc_cause_e [1:0]                            br_exc_cause_o,
    output logic [1:0][VA_W-1:0]                        br_exc_tval_o,
    output logic [1:0][63-VA_W:0]                       br_exc_tval_hi_o,

    // ---- 最老 mispredict 的重定向请求 --------------------------------------
    output logic                                        redirect_valid_o,
    output logic [VA_W-1:0]                             redirect_pc_o,
    output logic [BR_ID_W-1:0]                          redirect_br_id_o,
    output logic [ROB_W-1:0]                            redirect_rob_o,

    // ---- AGU 结果（到 LSU 的 E2 级）---------------------------------------
    output logic [1:0]                                  agu_addr_valid_o,
    output logic [1:0][VA_W-1:0]                        agu_vaddr_o,
    // I-206 数据侧：非 canonical VA 标志与其高位（`agu_vaddr_o` 是截断后的 39 b，
    //   高位只走这两根线，供 LSU 报 cause 13/15 与 64 位 mtval）。
    output logic [1:0]                                  agu_canon_fault_o,
    output logic [1:0][63-VA_W:0]                       agu_vaddr_hi_o,
    output logic [1:0]                                  agu_cross4k_o,
    output logic [1:0]                                  agu_misaligned_o,
    output logic [1:0]                                  agu_is_store_o,

    // ---- I2 bypass：本拍有效写总线（x0 写已抑制）---------------------------
    output logic [PRF_INT_WR_PORTS-1:0]                 bypass_valid_o,
    output logic [PRF_INT_WR_PORTS-1:0][PREG_W-1:0]     bypass_preg_o,
    output logic [PRF_INT_WR_PORTS-1:0][63:0]           bypass_data_o,
    output logic [PRF_FP_WR_PORTS-1:0]                  fp_bypass_valid_o,
    output logic [PRF_FP_WR_PORTS-1:0][FP_PREG_W-1:0]   fp_bypass_preg_o,
    output logic [PRF_FP_WR_PORTS-1:0][63:0]            fp_bypass_data_o,

    // ---- S2/M4：向量执行面（仅 VEC_RD_GROUP=1 时有功能）--------------------
    // 第 9 发射口（P8）→ core_top 的 vu_exec（VU 簇在 core_top：与 fpu_top 同位）
    input  logic                                        vec_valid_i,
    input  uop_t                                        vec_uop_i,
    // 准入门 = core_top vu_exec 的组合 ready（记分板组清零/单飞/串行项门）
    input  logic                                        vu_ready_i,
    output logic                                        vec_ready_o,
    // 请求中继（payload 原样透传；快照/打包由 core_top 的 vu_exec 完成）。
    // rob_tag 也在 uop 内，vu_rob_o 冗余已删（S2）。
    output logic                                        vu_valid_o,
    output uop_t                                        vu_uop_o,
    output logic [63:0]                                 vu_scalar_o,
    // strided 访存的步长 GPR（rp8.s1；非 strided 时无意义）
    output logic [63:0]                                 vu_scalar2_o
);

  localparam int ALU_PORTS = 4;
  localparam int BR_LANES  = 2;

  // ---- ALU results / kill ------------------------------------------------
  logic [ALU_PORTS-1:0][63:0]     alu_res;
  logic [ALU_PORTS-1:0]           alu_kill;

  // ---- 分支结果（内部线网）------------------------------------------------
  logic [BR_LANES-1:0]            br_taken_w;
  logic [BR_LANES-1:0][VA_W-1:0]  br_target_w;
  logic [BR_LANES-1:0]            br_misp_w;
  logic [BR_LANES-1:0][BR_ID_W-1:0] br_id_w;
  logic [BR_LANES-1:0][ROB_W-1:0] br_rob_w;
  logic [BR_LANES-1:0]            br_exc_valid_w;
  exc_cause_e [BR_LANES-1:0]      br_exc_cause_w;
  logic [BR_LANES-1:0][VA_W-1:0]  br_exc_tval_w;
  logic [BR_LANES-1:0][63-VA_W:0] br_exc_tval_hi_w;

  // ---- AGU 结果（内部线网）------------------------------------------------
  logic [1:0]                     agu_addr_valid_w;
  logic [1:0][VA_W-1:0]           agu_vaddr_w;
  logic [1:0]                     agu_canon_fault_w;
  logic [1:0][63-VA_W:0]          agu_vaddr_hi_w;
  logic [1:0]                     agu_cross4k_w;
  logic [1:0]                     agu_misaligned_w;
  logic [1:0]                     agu_is_store_w;

  // ---- PRF 端口 ----------------------------------------------------------
  // 物理 PRF 恒为 9 个双源读组（18 口；`PRF_RD_GROUPS_TOTAL`，与阵列
  // `openpif_sram_prf_int` 的 18R 一致）。第 9 组 rp8 = 向量 `.vx` 的 GPR 标量源，
  // 只在 `VEC_RD_GROUP=1` 的构建里使能；V=0 档该组 en/addr 恒 0（常量条件折叠），
  // 但端口与阵列仍逐位对齐 ⇒ 无位宽截断/未用位告警。
  localparam int RD_GROUPS_C = openpif_exec_pkg::PRF_RD_GROUPS_TOTAL;
  logic [RD_GROUPS_C-1:0]                   rd_en_w;
  logic [RD_GROUPS_C-1:0][1:0][PREG_W-1:0]  rd_addr_w;
  logic [RD_GROUPS_C-1:0][1:0][63:0]        int_rd_data_w /*verilator split_var*/;
  logic [PRF_INT_WR_PORTS-1:0]          int_wr_en /*verilator split_var*/;
  logic [PRF_INT_WR_PORTS-1:0][PREG_W-1:0] int_wr_addr /*verilator split_var*/;
  logic [PRF_INT_WR_PORTS-1:0][63:0]    int_wr_data;
  logic [PRF_FP_RD_PORTS-1:0][63:0]     fp_rd_data_w;

  // ---- 读组展开（rp0..rp7 = 标量 8 组；rp8 = `.vx` 的 GPR 标量源）--------
  // 口完全内聚在本层（en/addr/data 不外露）：标量取值口径 .vx = PRF[rs1]；
  // .vi 的 imm5 扩展选择在 core_top 的 vu_exec（那里同时拿得到 uop.imm）。
  // **单一 always_comb 驱动整向量**（先清零，再按组覆盖）：generate 里再开一个
  // always_comb 会对 rd_en_w/rd_addr_w 形成多驱动（MULTIDRIVEN），且 V=0 档的
  // [8] 索引不存在。此处 `VEC_RD_GROUP` 是常量参数 ⇒ 非向量构建把 if 折叠掉。
  logic [63:0] vec_rd_data_w;
  logic [63:0] vec_rd_data2_w;
  always_comb begin
    rd_en_w   = '0;
    rd_addr_w = '0;
    rd_en_w[openpif_exec_pkg::PRF_RD_GROUPS-1:0]   = rd_en_i;
    rd_addr_w[openpif_exec_pkg::PRF_RD_GROUPS-1:0] = rd_addr_i;
    if (VEC_RD_GROUP) begin
      // lane1（rp8.s1）承载 **strided 访存的步长 GPR**（imm 的 STRIDE 位 +
      // src_preg[2] 的物理号，rename 的整数第三源通路）。lane0 仍是 `.vx`/访存
      // 基址；两者同组使能，故 base=x0 时必须靠 stride 条件保持读口有效
      // （I-2：rd_en=0 ⇒ 输出 0，会把非零步长读成 0）。
      rd_en_w[RD_GROUPS_C-1] =
          vec_valid_i &&
          ((vec_uop_i.imm[UOP_VEC_VX_BIT] && (vec_uop_i.src_preg[0] != 9'd0)) ||
           (vec_uop_i.imm[UOP_VEC_MEM_STRIDE_BIT] && (vec_uop_i.src_preg[2] != 9'd0)));
      rd_addr_w[RD_GROUPS_C-1][0] = vec_uop_i.src_preg[0];
      rd_addr_w[RD_GROUPS_C-1][1] = vec_uop_i.src_preg[2];
    end
  end
  assign vec_rd_data_w = int_rd_data_w[RD_GROUPS_C-1][0];
  assign vec_rd_data2_w = int_rd_data_w[RD_GROUPS_C-1][1];

  // ---- S2/M4：请求中继（发射拍原样透传给 core_top 的 vu_exec）------------
  assign vec_ready_o = vu_ready_i;
  assign vu_valid_o  = VEC_RD_GROUP && vec_valid_i;
  assign vu_uop_o    = vec_uop_i;
  // S5 切片 2b：向量 .vf 的标量源 = FP PRF 第 5 读口（core_top 驱动 fp_rd_*[4]）
  assign vu_scalar_o = (VEC_RD_GROUP && (vec_uop_i.fp_op == UOP_FP_VF_SCALAR))
                       ? fp_rd_data_w[PRF_FP_RD_PORTS-1] : vec_rd_data_w;
  // strided 访存的步长：rp8.s1（src_preg[2]）。非向量构建常量折叠为 0。
  assign vu_scalar2_o = VEC_RD_GROUP ? vec_rd_data2_w : 64'd0;

  // =======================================================================
  // ALU：4 个单拍实例（P0/P1/P2 + P3）
  // =======================================================================
  for (genvar g = 0; g < ALU_PORTS; g++) begin : g_alu
    openpif_alu u_alu (
        .op_i     (alu_op_i[g]),
        .a_i      (alu_a_i[g]),
        .b_i      (alu_b_i[g]),
        .pc_i     (alu_pc_i[g]),
        .result_o (alu_res[g])
    );
  end

  // =======================================================================
  // 分支：2 lane 条件 + 目标
  // =======================================================================
  openpif_branch u_branch (
      .valid_i       (br_valid_i),
      .op_i          (br_op_i),
      .a_i           (br_a_i),
      .b_i           (br_b_i),
      .pc_i          (br_pc_i),
      .imm_i         (br_imm_i),
      .pred_taken_i  (br_pred_taken_i),
      .pred_target_i (br_pred_target_i),
      .br_id_i       (br_id_i),
      .rob_tag_i     (br_rob_i),
      .canon_en_i    (canon_en_i),
      .taken_o       (br_taken_w),
      .target_o      (br_target_w),
      .misp_o        (br_misp_w),
      .br_id_o       (br_id_w),
      .rob_tag_o     (br_rob_w),
      .exc_valid_o   (br_exc_valid_w),
      .exc_cause_o   (br_exc_cause_w),
      .exc_tval_o    (br_exc_tval_w),
      .exc_tval_hi_o (br_exc_tval_hi_w)
  );

`ifndef SYNTHESIS
  // I-206：单分支端口契约（backend.md §3.1）：lane 1 永远没有分支 uop
  // （`core_top` 里 `ebr_valid[1] = 1'b0`）。下面的 WB 装配只把 **lane 0** 的
  // 异常字段装进 w3，lane 1 的 exc 口没有接 WB；一旦将来改成双分支端口，
  // 必须同时补 lane1 → WB 的异常通路，否则 I-206 的 page fault 会被静默吞掉。
  always_comb begin
    if (rst_n_i && br_valid_i[1])
      $error("openpif_exec_top: br_valid_i[1] must be 0 (single branch port)");
  end
`endif

  // =======================================================================
  // AGU：2 lane 地址
  // =======================================================================
  openpif_agu u_agu (
      .valid_i       (agu_valid_i),
      .base_i        (agu_base_i),
      .offset_i      (agu_offset_i),
      .canon_en_i    (canon_en_mem_i),
      .size_i        (agu_size_i),
      .is_store_i    (agu_is_store_i),
      .addr_valid_o  (agu_addr_valid_w),
      .vaddr_o       (agu_vaddr_w),
      .canon_fault_o (agu_canon_fault_w),
      .vaddr_hi_o    (agu_vaddr_hi_w),
      .cross4k_o     (agu_cross4k_w),
      .misaligned_o  (agu_misaligned_w),
      .is_store_o    (agu_is_store_w)
  );

  // =======================================================================
  // CSR / SYS（P3 共享口，串行；写 w3）
  // =======================================================================
  openpif_ex_sys u_ex_sys (
      .clk_i             (clk_i),
      .rst_n_i           (rst_n_i),
      .flush_i           (flush_i),

      .op_valid_i        (sys_valid_i),
      .fu_i              (sys_fu_i),
      .csr_addr_i        (sys_csr_addr_i),
      .csr_op_i          (sys_csr_op_i),
      .src_i             (sys_src_i),
      .dst_is_x0_i       (sys_dst_is_x0_i),
      .rob_tag_i         (sys_rob_i),
      .pc_i              (sys_pc_i),
      .inst_i            (sys_inst_i),
      .is_rob_head_i     (sys_is_rob_head_i),

      .is_fence_inst_i   (sys_is_fence_i),
      .is_fencei_inst_i  (sys_is_fencei_i),
      .is_wfi_i          (sys_is_wfi_i),
      .is_ebreak_i       (sys_is_ebreak_i),
      .is_mret_i         (sys_is_mret_i),
      .is_sret_i         (sys_is_sret_i),
      .is_dret_i         (sys_is_dret_i),
      .is_ecall_i        (sys_is_ecall_i),

      .dec_exc_valid_i   (sys_dec_exc_valid_i),
      .dec_exc_cause_i   (sys_dec_exc_cause_i),
      .dec_exc_tval_i    (sys_dec_exc_tval_i),

      .prv_i             (sys_prv_i),
      .mstatus_i         (sys_mstatus_i),
      .is_xt_cache_i     (sys_is_xt_cache_i),
      .mcper_sper_i      (mcper_sper_i),
      .mx_ucme_i         (mx_ucme_i),

      .rs1_val_i         (vec_rs1_val_i),
      .src2_i            (vec_src2_i),
      .vset_rd_i         (vec_set_rd_i),
      .vset_wr_rd_i      (vec_set_wr_rd_i),
      .vset_vill_i       (vec_set_vill_i),
      .vset_valid_o      (vec_set_valid_o),
      .vset_vtype_o      (vec_set_vtype_o),
      .vset_avl_o        (vec_set_avl_o),
      .vset_avl_vlmax_o  (vec_set_avl_vlmax_o),
      .vset_rd_x0_o      (vec_set_rd_x0_o),
      .i_csr_rdata       (csr_rdata_i),
      .i_csr_hit         (csr_hit_i),
      .i_csr_illegal     (csr_illegal_i),

      .sq_empty_i        (sq_empty_i),
      .fence_ack_i       (fence_ack_i),
      // I-593：行类 icache CMO 的 L1I cacheop
      .is_icmo_line_i    (sys_is_icmo_line_i),
      .icmo_req_o        (sys_icmo_req_o),
      .icmo_va_o         (sys_icmo_va_o),
      .icmo_done_i       (sys_icmo_done_i),
      // I-594：th.l2cache.* 的 L2 整表 CMO
      .is_l2cmo_i        (sys_is_l2cmo_i),
      .l2cmo_req_o       (sys_l2cmo_req_o),
      .l2cmo_done_i      (sys_l2cmo_done_i),
      // I-595：按行 dcache CMO
      .is_dcmo_i         (sys_is_dcmo_i),
      .dcmo_l2_en_i      (sys_dcmo_l2_en_i),
      .dcmo_req_o        (sys_dcmo_req_o),
      .dcmo_pa_o         (sys_dcmo_pa_o),
      .dcmo_done_i       (sys_dcmo_done_i),
      .dcmo_l2_req_o     (sys_dcmo_l2_req_o),
      .dcmo_l2_addr_o    (sys_dcmo_l2_addr_o),
      .dcmo_l2_done_i    (sys_dcmo_l2_done_i),

      .i_fflags          (fflags_i),
      .i_frm             (frm_i),

      .csr_req_o         (csr_req_o),
      .csr_addr_o        (csr_addr_o),
      .csr_op_o          (csr_op_o),
      .csr_wdata_o       (csr_wdata_o),
      .csr_write_o       (csr_write_o),
      .csr_rd_is_x0_o    (csr_rd_is_x0_o),

      .rd_valid_o        (sys_rd_valid_o),
      .rd_o              (sys_rd_o),
      .wb_valid_o        (sys_wb_valid_o),
      .wb_rob_tag_o      (sys_wb_rob_o),
      .wb_csr_en_o       (csr_wb_en_o),
      .wb_csr_addr_o     (csr_wb_addr_o),
      .wb_csr_wdata_o    (csr_wb_wdata_o),
      .wb_fcsr_en_o      (fcsr_wb_en_o),
      .wb_fcsr_wdata_o   (fcsr_wb_wdata_o),

      .ser_req_o         (ser_req_o),
      .ser_done_o        (ser_done_o),
      .fence_req_o       (fence_req_o),
      .fence_ack_o       (fence_ack_o),

      .xret_valid_o      (xret_valid_o),
      .xret_sret_o       (xret_sret_o),
      .wfi_o             (wfi_o),
      .ebreak_o          (ebreak_o),
      .dret_o            (dret_o),

      .exc_valid_o       (sys_exc_valid_o),
      .exc_cause_o       (sys_exc_cause_o),
      .exc_tval_o        (sys_exc_tval_o),

      .fcsr_wdata_o      (fcsr_wdata_o),
      .fcsr_we_o         (fcsr_we_o),
      .frm_o             (frm_o)
  );

  // =======================================================================
  // PRF：PRF_RD_GROUPS 组读 / 8 写（int）+ 4R2W（fp）
  // =======================================================================
  openpif_prf #(.RD_GROUPS(RD_GROUPS_C)) u_prf (
      .clk_i             (clk_i),
      .rd_en_i           (rd_en_w),
      .rd_addr_i         (rd_addr_w),
      .rd_data_o         (int_rd_data_w),
      .wr_en_i           (int_wr_en),
      .wr_addr_i         (int_wr_addr),
      .wr_data_i         (int_wr_data),
      .bypass_valid_o    (bypass_valid_o),
      .bypass_preg_o     (bypass_preg_o),
      .bypass_data_o     (bypass_data_o),
      .fp_rd_en_i        (fp_rd_en_i),
      .fp_rd_addr_i      (fp_rd_addr_i),
      .fp_rd_data_o      (fp_rd_data_w),
      .fp_wr_en_i        (fp_wr_en_i),
      .fp_wr_addr_i      (fp_wr_addr_i),
      .fp_wr_data_i      (fp_wr_data_i),
      .fp_bypass_valid_o (fp_bypass_valid_o),
      .fp_bypass_preg_o  (fp_bypass_preg_o),
      .fp_bypass_data_o  (fp_bypass_data_o)
  );

  // =======================================================================
  // 同拍 load 数据前递（I-7）
  //   读出仍是"读旧值"（PRF 侧不变），但在 w5（LSU load/AMO）写 PRF 的同一拍
  //   命中同 preg 时改由写总线数据回答。命中条件只用 int_wr_en/addr/data[5]：
  //   与 IQ 同拍唤醒同源（都来自 w5 的 flush 门控后的有效写），所以"被唤醒的
  //   消费者一定读到生产者本拍要写的值"，L1 miss/ECC/replay 时 w5 不使能 ⇒
  //   既不唤醒也不前递（消费者继续等）。
  //   只前递 w5：ALU 写口 w0..w3 的结果依赖本层读口，前递它们会引入自反/跨口
  //   组合环；w4（MUL/DIV）没有同拍消费者（MDU 的写回晚于发射）。
  // =======================================================================
  logic [PRF_RD_GROUPS-1:0][1:0] rd_fwd_hit;

  // E2 前递（load-use 3→2）：LSU 在 M1 拍给出的整数 load 结果。
  //   与 w5 前递同一个理由排除 P3 组（`g != 3`）：E2 的 valid 含 flush 门控
  //   （`fl_kill_m1`，来自 LSU），若允许 P3 消费就会形成真实组合环
  //     lsu_e2_wb → rd_data[3] → 分支 mispredict → flush → fl_kill_m1 → lsu_e2_wb。
  //   其余组的前递源是 LSU 的 M1 组合输出，不依赖本层任何读口/写口，无环。
  logic [PRF_RD_GROUPS-1:0][1:0] rd_e2_hit;

  // MUL 早一拍前递（I-8）：w4（MDU）本拍写 PRF 的同 preg 读口改由写总线回答。
  // 门控 = `int_wr_en[4]`（flush/死代/x0 已在内），故"前递 ⇒ 本拍确有这次写"。
  logic [PRF_RD_GROUPS-1:0][1:0] rd_mul_hit;

  // 逐 (组, 源) 的连续赋值（不用整向量 always_comb）：Verilator 的调度会把整条
  // 向量当成一个信号，进而把"第 6 组读出"和"第 3 组读出"耦合在一起，报出
  // UNOPTFLAT 假环（`rd_data_o` → `alu_a[3]` → ...）。逐位赋值后每位独立调度。
  generate
    for (genvar g = 0; g < PRF_RD_GROUPS; g++) begin : g_fwd_hit
      for (genvar s = 0; s < 2; s++) begin : g_fwd_hit_s
        // int_wr_en[5] 已含 flush 门控与 dst_preg != 0，故 preg 0 不会被命中。
        // **P3（组 3 = 分支/CSR）不做同拍前递**：分支在发射拍解析并直接产生
        // flush，而 `int_wr_en[5]` 又受 `flush_i` 门控 ⇒ 若 P3 的操作数也能被
        // w5 前递，就形成真实组合环
        //   int_wr_en[5] → rd_data[3] → 分支结果 → flush → int_wr_en[5]。
        // BR 分区的同拍唤醒本来就是关的（`EARLY_WAKE=0`，见 openpif_iq.sv），
        // 分支从不依赖同拍前递，故去掉它对环路、对时序零代价。
        // **I-637：低优先源按 E2 屏蔽**。`rd_data_o` 的四源「掩码或」只有在
        // `$onehot0({e2,w4,w5})` 时才等价于 mux；E2 与 w5 可以**同拍**命中同一个
        // 读口 —— `L1D_FASTHIT=1` 时一条 load 播两拍（E1 播 + M1 播，见 lsu.sv
        // 的 `e1_fast_v` 与 `e2wb_valid_o`），而 FIFO push 在 E1 那条路径上，于是
        // 它的 M1 播与本条 load 自己的 w5 写会落在同一拍（同 preg、同一个生产者）。
        // 屏蔽后 `rd_data_o` 恒等于**最高优先源**（E2 > w4 > w5 > 阵列），与
        // `openpif_prf_shadow` 的判据优先序逐字一致；「掩码或」结构不动 ⇒
        // 不触发 I-506 记录的 DC 重映射漂移，`g_rd_mux_plain` 分支语义也不变。
        assign rd_fwd_hit[g][s] = LD_USE_BYPASS && (g != 3) && rd_en_i[g] &&
                                  int_wr_en[5] &&
                                  (rd_addr_i[g][s] == int_wr_addr[5]) &&
                                  !rd_e2_hit[g][s];
        // E2：两条 lane 按序号优先（同一 preg 不可能同时出现在两条 lane 上）
        assign rd_e2_hit[g][s] = LD_USE_BYPASS && (g != 3) && rd_en_i[g] &&
                                 ((lsu_e2_wb_valid_i[0] &&
                                   (rd_addr_i[g][s] == lsu_e2_wb_preg_i[0])) ||
                                  (lsu_e2_wb_valid_i[1] &&
                                   (rd_addr_i[g][s] == lsu_e2_wb_preg_i[1])));
        // MUL 早一拍（I-8）：与 `int_wr_en[4]` 同源门控 ⇒ 被 flush/死代杀掉的
        // MUL 不写阵列也不前递（唤醒侧同样取这个使能，见 I-507）。
        // **只做组 0..2（ALU 分区 P0–P2）**：早唤醒只开 ALU 分区（`MUL_W4_WAKE_ALU`），
        // 其余组的项这一拍不可能发射（它们的源就是本拍才写的 preg，`rdy_q` 尚未置位，
        // 也没有同拍唤醒把它们抬起来）⇒ 给它们加臂纯属负载/面积。组 3（P3/分支）
        // 本来就必须排除（读→分支→flush→写使能的真实组合环）。
        //   * I-584：累加数早唤醒（`MUL_ACC_WAKE`）还需要**读组 7 的 s1**（MAC 的
        //     第三源 = 累加数）。IQ 提前 1–2 拍唤醒 ⇒ 消费者可能在 w4 写回**同拍**
        //     发射（gap 3），`openpif_mul` 的 M1/E2 晚旁路覆盖不到，只能由读口前递。
        //     只加 (7,1) 一个读口（P5 整数源 (7,0) / 组 6 不受影响）。
        assign rd_mul_hit[g][s] = ((MUL_W4_BYPASS && (g < 3)) ||
                                   (MUL_ACC_WAKE && (g == PRF_RD_GROUPS-1) && (s == 1))) &&
                                  rd_en_i[g] &&
                                  int_wr_en[4] &&
                                  (rd_addr_i[g][s] == int_wr_addr[4]) &&
                                  !rd_e2_hit[g][s];   // I-637：同上，E2 优先
        // **默认构建（`MUL_W4_BYPASS=0`）走改动前的三源优先级 mux 原文**：
        // 换一种写法（哪怕逻辑等价）也会让 DC 重新映射这 16 个读口，实测块级
        // WNS 会漂 −20 ps（pristine 0.0901 vs 改写 0.0700，非本特性路径）⇒ 默认
        // 口径必须逐字不变。只有开宏才换成四源"掩码或"。
        if (MUL_W4_BYPASS) begin : g_rd_mux_mul
          // 四源互斥（E2 / w4 / w5 / 阵列）⇒ "掩码或"而不是优先级链：DC 映射成
          // AOI22 + INV 两级，与 3:1 同级（I-506 砍级 (a)）。互斥性由 SIM 断言
          // `MUL_W4_HIT_XOR` 兜底；若将来出现同一 preg 两个在飞生产者，那是
          // 架构违约（rename 的 freelist 语义），不是本 mux 的优先级能修的问题。
          assign rd_data_o[g][s] =
              ({64{rd_e2_hit[g][s]}}
               & (lsu_e2_wb_valid_i[0] && (rd_addr_i[g][s] == lsu_e2_wb_preg_i[0])
                  ? lsu_e2_wb_data_i[0] : lsu_e2_wb_data_i[1]))
            | ({64{rd_mul_hit[g][s]}} & int_wr_data[4])
            | ({64{rd_fwd_hit[g][s]}} & int_wr_data[5])
            | ({64{!(rd_e2_hit[g][s] || rd_mul_hit[g][s] || rd_fwd_hit[g][s])}}
               & int_rd_data_w[g][s]);
        end else if (MUL_ACC_WAKE && (g == PRF_RD_GROUPS-1) && (s == 1)) begin : g_rd_mux_acc
          // 累加数早唤醒但 MUL_W4 前递关闭（`-DQY_MUL_W4_NO_BYPASS`）时，读组 7 的
          // s1 仍要能吃 w4：一条四源优先级链（E2 > w4 > w5 > 阵列）。只此一个读口，
          // 其余读口保持改动前三源 mux 原文。
          assign rd_data_o[g][s] = rd_e2_hit[g][s]
                                   ? (lsu_e2_wb_valid_i[0] &&
                                      (rd_addr_i[g][s] == lsu_e2_wb_preg_i[0])
                                      ? lsu_e2_wb_data_i[0] : lsu_e2_wb_data_i[1])
                                   : (rd_mul_hit[g][s] ? int_wr_data[4]
                                   : (rd_fwd_hit[g][s] ? int_wr_data[5]
                                                       : int_rd_data_w[g][s]));
        end else begin : g_rd_mux_plain
          assign rd_data_o[g][s] = rd_e2_hit[g][s]
                                   ? (lsu_e2_wb_valid_i[0] &&
                                      (rd_addr_i[g][s] == lsu_e2_wb_preg_i[0])
                                      ? lsu_e2_wb_data_i[0] : lsu_e2_wb_data_i[1])
                                   : (rd_fwd_hit[g][s] ? int_wr_data[5]
                                                       : int_rd_data_w[g][s]);
        end
      end
    end
  endgenerate


  // =======================================================================
  // flush 门控：younger（rob_younger(tag, flush_tag)）的 E1 结果取消写口与广播
  // =======================================================================
  always_comb begin
    alu_kill = '0;
    for (int g = 0; g < ALU_PORTS; g++) begin
      alu_kill[g] = flush_i && rob_younger(alu_rob_i[g], flush_tag_i);
    end
  end

  // =======================================================================
  // 分支 lane0 的 W1 语义（先声明后用，DC VER-956）
  //   链接值 = pc + 指令长度（RVC=2，其余 4）；本层 flush 只取消比 flush 点年轻的
  //   分支——分支自身的完成项/链接写不得被它自己触发的重定向取消。
  // =======================================================================
  logic [63:0] br_link;
  logic        br_kill;
  // 本层只用分支 lane0（单分支端口，backend.md §3.1）；lane1 字段保留端口对称性，
  // 这里显式消费掉未使用位（不是遗漏）。
  logic        br_lane1_unused;
  assign br_lane1_unused = ^{br_dst_i[1], br_len_i[1]};
  always_comb begin
    // 链接值 = pc + len：pc 必须按 VA_W 符号扩展成 64 位（高半区 VA 的 ra 才是
    // 合法 canonical 值）。零扩展会让 `ret` 的 rs1 落在低半区 ⇒
    // openpif_branch 的 canonical 判定误报 EXC_INST_PAGE_FAULT（tval=目标，
    // exc_epc_from_tval ⇒ sepc=tval），内核 trap 自循环。
    br_link = {{(64 - VA_W) {br_pc_i[0][VA_W-1]}}, br_pc_i[0]} + {61'd0, br_len_i[0]};
    br_kill = flush_i && rob_younger(br_rob_i[0], flush_tag_i);
  end

  // =======================================================================
  // 写回包 w0–w3（wb_pkt_t；整数写回 fflags 恒 0，interface.md §5）
  // =======================================================================
  wb_pkt_t [3:0] wb_comb /*verilator split_var*/;

  always_comb begin
    wb_comb = '0;
    for (int g = 0; g < ALU_PORTS; g++) begin
      wb_comb[g].valid     = alu_valid_i[g] && !alu_kill[g];
      wb_comb[g].rob_tag   = alu_rob_i[g];
      wb_comb[g].dst_preg  = alu_dst_i[g];
      wb_comb[g].data      = alu_res[g];
      wb_comb[g].is_fp     = 1'b0;
      wb_comb[g].fflags    = 5'd0;
      wb_comb[g].exception = 1'b0;
      wb_comb[g].exc_cause = EXC_NONE;
      wb_comb[g].exc_tval  = '0;
      wb_comb[g].exc_tval_hi = '0;
      wb_comb[g].exc_epc_from_tval = 1'b0;
    end

    // w3 与 ALU P3 / CSR·SYS 共享：sys_valid_i 期间由 ex_sys 驱动（单拍完成）。
    // flush 已在 ex_sys 内门控 `fire_c`，这里不再二次比较 tag。
    if (sys_valid_i) begin
      wb_comb[3].valid     = sys_wb_valid_o;
      wb_comb[3].rob_tag   = sys_wb_rob_o;
      wb_comb[3].dst_preg  = sys_dst_i;
      wb_comb[3].data      = sys_rd_o;
      wb_comb[3].is_fp     = 1'b0;
      wb_comb[3].fflags    = 5'd0;
      wb_comb[3].exception = sys_exc_valid_o;
      wb_comb[3].exc_cause = sys_exc_cause_o;
      wb_comb[3].exc_tval  = sys_exc_tval_o;
      // SYS 侧（ebreak/ecall/illegal）只有 VA_W 位 ⇒ 高位按符号扩展（P2 口径）。
      wb_comb[3].exc_tval_hi = {(64-VA_W){sys_exc_tval_o[VA_W-1]}};
    end else if (br_valid_i[0]) begin
      // 分支的 W1 完成项：条件分支没有目的寄存器，但仍必须让 ROB 置完成位
      // （否则分支永不退休）。异常分支不写 PRF，只带异常字段。
      wb_comb[3].valid     = !br_kill;
      wb_comb[3].rob_tag   = br_rob_i[0];
      // I-206 取指侧：非 canonical 目标的 page fault 在参考模型里是**目标取指**的
      //   异常（跳转指令本身已完成）⇒ 链接寄存器必须照常写（ACT 的 fetch-fault 路径
      //   `csrw XEPC, ra` 依赖它）。
      wb_comb[3].dst_preg  = br_dst_i[0];
      wb_comb[3].data      = br_link;
      wb_comb[3].is_fp     = 1'b0;
      wb_comb[3].fflags    = 5'd0;
      wb_comb[3].exception = br_exc_valid_w[0];
      wb_comb[3].exc_cause = br_exc_cause_w[0];
      wb_comb[3].exc_tval  = br_exc_tval_w[0];
      wb_comb[3].exc_tval_hi = br_exc_tval_hi_w[0];
      // I-206 取指侧：非 canonical 目标的 page fault 在参考模型里属于**目标取指**
      //   ⇒ mepc = 该目标（= tval），不是跳转指令的 PC。
      wb_comb[3].exc_epc_from_tval = br_exc_valid_w[0];
    end
  end

  assign wb_o = wb_comb;

  // w4/w5 的异常包由 core_top 直接从 mdu_wb/lsu_wb 取（本层不仲裁这两个口的异常，
  // 见 wb_comb 的注释），但 `wb_pkt_t` 的 `exc_tval_hi`（I-206 P3）必须被视为已读，
  // 否则端口上会多出 25 b 未用位（lint 基线 12 warning）。
  logic unused_wb_hi;
  assign unused_wb_hi = ^{mdu_wb_i.exc_tval_hi, lsu_wb_i.exc_tval_hi,
                        mdu_wb_i.exc_epc_from_tval, lsu_wb_i.exc_epc_from_tval};

  // =======================================================================
  // PRF 写口：w0–w3 = ALU（flush 门控），w4/w5 = 外部 WB，w6/w7 预留
  // =======================================================================
  always_comb begin
    int_wr_en   = '0;
    int_wr_addr = '0;
    int_wr_data = '0;

    for (int g = 0; g < ALU_PORTS; g++) begin
      // dst_preg==0 = 该 uop 没有目的（x0 永不重命名）。`addi x0,...`/`nop` 落在
      // ALU 口上，绝不能写 PRF 的 preg 0，否则 x0 不再是恒零寄存器。
      int_wr_en[g]   = alu_valid_i[g] && !alu_kill[g] && (alu_dst_i[g] != '0) &&
                       !wb_dead_tag_i[alu_rob_i[g]];
      int_wr_addr[g] = alu_dst_i[g];
      int_wr_data[g] = alu_res[g];
    end

    // w3 与 CSR/SYS、BR 共享：sys_valid_i 期间由 ex_sys 的 rd 驱动（rd=x0 时使能为 0）；
    // 其余时间若 P3 上是分支（jal/jalr），链接值 pc+len 走 w3 写 PRF。
    if (sys_valid_i) begin
      int_wr_en[3]   = sys_rd_valid_o && !wb_dead_tag_i[sys_wb_rob_o];
      int_wr_addr[3] = sys_dst_i;
      int_wr_data[3] = sys_rd_o;
    end else if (br_valid_i[0]) begin
      // I-206 取指侧：同 wb_comb 的 dst_preg（跳转指令照常写链接寄存器）
      int_wr_en[3]   = (br_dst_i[0] != 9'd0) && !br_kill &&
                       !wb_dead_tag_i[br_rob_i[0]];
      int_wr_addr[3] = br_dst_i[0];
      int_wr_data[3] = br_link;
    end

    // w4 = MUL/DIV，w5 = LSU load/AMO：吞吐透传 + 本层 flush 复门控（幂等）。
    int_wr_en[4]   = mdu_wb_valid_i && mdu_wb_i.valid && (mdu_wb_i.dst_preg != '0) &&
                     !(flush_i && rob_younger(mdu_wb_i.rob_tag, flush_tag_i)) &&
                     !wb_dead_tag_i[mdu_wb_i.rob_tag];
    int_wr_addr[4] = mdu_wb_i.dst_preg;
    int_wr_data[4] = mdu_wb_i.data;
    int_wr_en[5]   = lsu_wb_valid_i && lsu_wb_i.valid && (lsu_wb_i.dst_preg != '0) &&
                     !(flush_i && rob_younger(lsu_wb_i.rob_tag, flush_tag_i)) &&
                     !wb_dead_tag_i[lsu_wb_i.rob_tag];
    int_wr_addr[5] = lsu_wb_i.dst_preg;
    int_wr_data[5] = lsu_wb_i.data;
    // w6/w7 按 PRF 阵列契约保留，本 block 无驱动源（保持 0 写使能）。
  end

  // =======================================================================
  // SIM：PRF 影子阵列 / 陈旧操作数检查（不参与综合，无功能输出）
  //   挂在**实际写口**（int_wr_* / fp_wr_*）与**实际读口**上，见模块头。
  //   写口的 ROB tag 只用于报错定位，故与写使能同源复用（w3 的 sys/br 二选一
  //   与上面的 int_wr_en[3] mux 严格一致）。
  // =======================================================================
`ifndef SYNTHESIS
  logic [PRF_INT_WR_PORTS-1:0][ROB_W-1:0] shadow_int_tag;
  always_comb begin
    for (int g = 0; g < ALU_PORTS; g++) shadow_int_tag[g] = alu_rob_i[g];
    shadow_int_tag[3] = sys_valid_i ? sys_wb_rob_o : br_rob_i[0];
    shadow_int_tag[4] = mdu_wb_i.rob_tag;
    shadow_int_tag[5] = lsu_wb_i.rob_tag;
    shadow_int_tag[6] = '0;
    shadow_int_tag[7] = '0;
  end

  openpif_prf_shadow #(.LD_USE_BYPASS(LD_USE_BYPASS),
                       .MUL_W4_FWD(MUL_W4_BYPASS)) u_prf_shadow (
      .clk_i          (clk_i),
      .rst_n_i        (rst_n_i),
      .int_wr_en_i    (int_wr_en),
      .int_wr_addr_i  (int_wr_addr),
      .int_wr_data_i  (int_wr_data),
      .int_wr_tag_i   (shadow_int_tag),
      .rd_en_i        (rd_en_i),
      .rd_addr_i      (rd_addr_i),
      .rd_data_i      (rd_data_o),
      .e2_wb_valid_i  (lsu_e2_wb_valid_i),
      .e2_wb_preg_i   (lsu_e2_wb_preg_i),
      .e2_wb_data_i   (lsu_e2_wb_data_i),
      .fp_wr_en_i     (fp_wr_en_i),
      .fp_wr_addr_i   (fp_wr_addr_i),
      .fp_wr_data_i   (fp_wr_data_i),
      .fp_wr_tag_i    (fp_wr_tag_i),
      .fp_rd_en_i     (fp_rd_en_i),
      .fp_rd_addr_i   (fp_rd_addr_i),
      .fp_rd_data_i   (fp_rd_data_o)
  );
`endif

`ifndef SYNTHESIS
  // PRF 写口契约：preg 0（x0）永不被写。`addi x0,...`/`nop`、无目的 store 等
  // 的 dst_preg 都是 0，写使能必须在 exec 侧就按 dest 有效门控。
  // I-187 口径（2026-11-25）：4 态下必须**区分 X 与真 0**。
  //   * 真写 preg 0（`en===1 && addr==='0`，两值均已知）⇒ FAIL；
  //   * 端口正发有效 uop（`*_valid===1`）而 addr 未知 ⇒ "X 且槽有效" ⇒ FAIL（真 X 传播）；
  //   * 其余 X（端口不亮 / 未初始化槽读出）⇒ 只计入 `[PRF0X]`，不判红；
  //   * `!rst_n` 期不计（复位前伪影）。
  longint unsigned prf0x_cnt, prf0x_valid_cnt;
  logic            prf0x_printed;
  function automatic logic port_has_uop(input int g);
    unique case (g)
      0, 1, 2: return (alu_valid_i[g] === 1'b1) && (alu_kill[g] === 1'b0);
      3:       return (sys_valid_i === 1'b1) ? (sys_rd_valid_o === 1'b1)
                                             : (br_valid_i[0] === 1'b1);
      4:       return (mdu_wb_valid_i === 1'b1) && (mdu_wb_i.valid === 1'b1);
      default: return (lsu_wb_valid_i === 1'b1) && (lsu_wb_i.valid === 1'b1);
    endcase
  endfunction
  // 每拍只要有一个写口带 X 就记 1 拍（"X 拍数"口径；按口数会重复记账）。
  logic prf0x_any;
  always_comb begin
    prf0x_any = 1'b0;
    for (int g = 0; g < PRF_INT_WR_PORTS; g++)
      if ($isunknown(int_wr_en[g]) || $isunknown(int_wr_addr[g])) prf0x_any = 1'b1;
  end
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      prf0x_cnt       <= '0;
      prf0x_valid_cnt <= '0;
      prf0x_printed   <= 1'b0;
    end else begin
      if (prf0x_any) prf0x_cnt <= prf0x_cnt + 1;
      for (int g = 0; g < PRF_INT_WR_PORTS; g++) begin
        if ($isunknown(int_wr_en[g]) || $isunknown(int_wr_addr[g])) begin
          if (port_has_uop(g)) prf0x_valid_cnt <= prf0x_valid_cnt + 1;
          if (!prf0x_printed) begin
            prf0x_printed <= 1'b1;
            $display("[PRF0X] first X on int write port %0d at t=%0t: en=%b addr=%b has_uop=%0b",
                     g, $time, int_wr_en[g], int_wr_addr[g], port_has_uop(g));
          end
        end
      end
    end
  end
  final $display("[PRF0X] total_cycles=%0d valid_uop_with_x=%0d (后者必须为 0)", prf0x_cnt, prf0x_valid_cnt);
  always_comb begin
    if (rst_n_i) begin
      for (int g = 0; g < PRF_INT_WR_PORTS; g++) begin
        if (!$isunknown({int_wr_en[g], int_wr_addr[g]}))
          assert (!int_wr_en[g] || (int_wr_addr[g] != '0))
            else $error("exec_top: int PRF write port %0d targets preg 0 (x0)", g);
        assert (!$isunknown(int_wr_addr[g]) || !port_has_uop(g))
          else $error("exec_top: int PRF write port %0d addr is X while issuing a valid uop (real X propagation)", g);
      end
    end
  end

  // ---- I-8 MUL 早一拍：正确性断言（`MUL_W4_BYPASS=1` 时才有意义）----------
  // ① 互斥：同一读口最多命中一个前递源（"掩码或"读 mux 的正确性前提；同一 preg
  //    在飞期只有一个生产者，是 rename/freelist 的架构不变量）。
  // ② 唤醒 ⟺ 写：前递只在 w4 **本拍真的写**这个 preg 时发生（`int_wr_en[4]`
  //    已含 `flush_i && rob_younger`、`wb_dead_tag_i`、`dst_preg != 0`）⇒ 消费者
  //    被唤醒/被选中的那一拍，数据一定在总线上，不会读到阵列旧值。
  // ③ flush / 死代竞态：被杀的 MUL 不产生本拍有效写 ⇒ 不唤醒任何人。
  // ④ 宽度：前递值就是 `mdu_wb_i.data`（最终 64 b）。`mulw` 的 32 b 截断 + sext
  //    在 `openpif_mul` 内完成，本层不重塑 ⇒ 不存在"低 32 位算出、高位未扩展"
  //    的早出版本（那正是被否证的方案 B 的额外 +2 级）。
  longint unsigned mulw4_fwd_cyc;
  logic            mulw4_any_hit;
  always_comb begin
    mulw4_any_hit = 1'b0;
    if (rst_n_i) begin
      for (int g = 0; g < PRF_RD_GROUPS; g++) begin
        for (int s = 0; s < 2; s++) begin
          if (rd_mul_hit[g][s]) mulw4_any_hit = 1'b1;
        end
      end
    end
  end

  // ---------------------------------------------------------------------------
  // I-8 断言**在时钟沿采样稳定态**（2026-12-01，VCS 参考 TB 19 = 19/0/0 修复）
  //   `rd_e2_hit/rd_mul_hit/rd_fwd_hit` 与 `rd_data_o` 都是组合量；在 `always_comb`
  //   里逐 delta 判定，会把"前递命中比较尚未收敛"的中间值当成同拍双生产者：
  //   VCS hello_world 实测 comb 报 4 次（`e2=1 w4=0 w5=1`），而同一判据在
  //   `@(posedge clk_i)` 采样**一次都不报**（74 µs 全程）⇒ delta 瞬态，不是真双写。
  //   改在时钟沿采样后，真双生产者仍会在该沿被抓到（判据本身未放宽）。
  //   真错误检测能力由 `verification/tb/unit/exec/...` 的 `mulw4_hits_ok` 自检保证
  //   （人为传入 (e2,w4,w5)=(1,0,1) 必须判非法）。
  // ---------------------------------------------------------------------------
  function automatic logic mulw4_hits_ok(input logic e2, input logic w4, input logic w5);
    return $onehot0({e2, w4, w5});
  endfunction

  always_ff @(posedge clk_i) begin
    if (rst_n_i) begin
      for (int g = 0; g < PRF_RD_GROUPS; g++) begin
        for (int s = 0; s < 2; s++) begin
          assert (mulw4_hits_ok(rd_e2_hit[g][s], rd_mul_hit[g][s], rd_fwd_hit[g][s]))
            else $error("[MULW4] rd port (grp=%0d src=%0d) matches >1 forward source: e2=%0b w4=%0b w5=%0b",
                        g, s, rd_e2_hit[g][s], rd_mul_hit[g][s], rd_fwd_hit[g][s]);
          // I-637 数据一致（双命中时的真伪判别）：E2 与 w5 **可以**同拍命中同一个
          // 读口 —— 那是**同一条 load 的两条前递路径**（L1D_FASTHIT 的 E1 播 + M1 播
          // 与它自己的 FIFO 写同拍），两路必须是同一个值。不等 ⇒ 真的有两个在飞写者
          // （rename/freelist 违约），mux 的优先序不能掩盖它。
          if (rd_e2_hit[g][s] && rd_fwd_hit[g][s]) begin
            automatic logic [63:0] e2_sel_dat =
                (lsu_e2_wb_valid_i[0] && (rd_addr_i[g][s] == lsu_e2_wb_preg_i[0]))
                ? lsu_e2_wb_data_i[0] : lsu_e2_wb_data_i[1];
            assert (e2_sel_dat == int_wr_data[5])
              else $error("[MULW4] e2+w5 double forward with DIFFERENT data (grp=%0d src=%0d preg=%0d e2=%0h w5=%0h) ⇒ real dual writer",
                          g, s, rd_addr_i[g][s], e2_sel_dat, int_wr_data[5]);
          end
          if (rd_mul_hit[g][s]) begin
            assert (int_wr_en[4] && (rd_addr_i[g][s] == int_wr_addr[4]) &&
                    (rd_data_o[g][s] == int_wr_data[4]))
              else $error("[MULW4] grp=%0d src=%0d forwarded w4 without a matching write (en=%0b read=%0h w4=%0h)",
                          g, s, int_wr_en[4], rd_data_o[g][s], int_wr_data[4]);
          end
        end
        // 只有 ALU 分区的组 0..2 参与 w4 前递（组 3 = 分支真实环；4..6 永不被早唤醒）；
        // I-584：`MUL_ACC_WAKE=1` 额外开 (7,1) —— MAC 的累加数第三源（P5 整数源
        // (7,0) 仍不参与）。
        assert (!(|rd_mul_hit[3]) && !(|rd_mul_hit[4]) && !(|rd_mul_hit[5]) &&
                !(|rd_mul_hit[6]) && !rd_mul_hit[7][0] &&
                !(rd_mul_hit[7][1] && !MUL_ACC_WAKE))
          else $error("[MULW4] only rd groups 0..2 (+7.1 under MUL_ACC_WAKE) may take the w4 forward");
      end
      // ③ 被杀的 MUL（flush 拍或已死代）不许出现本拍有效写
      if (mdu_wb_valid_i && mdu_wb_i.valid) begin
        assert (!(flush_i && rob_younger(mdu_wb_i.rob_tag, flush_tag_i)) || !int_wr_en[4])
          else $error("[MULW4] flushed MUL (tag=%0d flush_tag=%0d) still asserts the w4 write ⇒ would wake a killed consumer",
                      mdu_wb_i.rob_tag, flush_tag_i);
        assert (!wb_dead_tag_i[mdu_wb_i.rob_tag] || !int_wr_en[4])
          else $error("[MULW4] dead-tag MUL (tag=%0d) still asserts the w4 write",
                      mdu_wb_i.rob_tag);
      end
    end
  end
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) mulw4_fwd_cyc <= '0;
    else if (mulw4_any_hit) mulw4_fwd_cyc <= mulw4_fwd_cyc + 1;
  end
  final $display("[MULW4] MUL_W4_BYPASS=%0b w4_forward_cycles=%0d",
                 MUL_W4_BYPASS, mulw4_fwd_cyc);

`ifdef QY_MULW4_DBG
  // 诊断（+define+QY_MULW4_DBG）：在时钟沿采样与 always_comb 相同的 onehot0 判据，
  //   用于区分「delta 瞬态」与「真双生产者」（2026-12-01 VCS 19/0 调查）。
  always_ff @(posedge clk_i) begin
    if (rst_n_i) begin
      for (int g = 0; g < PRF_RD_GROUPS; g++) begin
        for (int s = 0; s < 2; s++) begin
          if (!($onehot0({rd_e2_hit[g][s], rd_mul_hit[g][s], rd_fwd_hit[g][s]}))) begin
            $display("MULW4EDGE t=%0t grp=%0d src=%0d e2=%b w4=%b w5=%b",
                     $time, g, s, rd_e2_hit[g][s], rd_mul_hit[g][s], rd_fwd_hit[g][s]);
          end
        end
      end
    end
  end
`endif

  // 外部写口契约（interface.md §5 / backend.md §4）：w4/w5 只承载 int 写回，
  // 不带 fp 标记、fflags 或异常。字段本身不进数据通路，这里在 SIM 下消费它们
  // 做契约检查（也解释了端口上未使用的 side-band 位）。
  always_comb begin
    if (mdu_wb_valid_i && mdu_wb_i.valid &&
        (mdu_wb_i.is_fp || mdu_wb_i.fflags != 5'd0 ||
         mdu_wb_i.exception || mdu_wb_i.exc_cause != EXC_NONE))
      $error("exec_top: w4 (MUL/DIV) sideband dirty: is_fp=%0b fflags=%0d exc=%0b cause=%0d tval=%0h",
             mdu_wb_i.is_fp, mdu_wb_i.fflags, mdu_wb_i.exception,
             mdu_wb_i.exc_cause, mdu_wb_i.exc_tval);
    if (lsu_wb_valid_i && lsu_wb_i.valid &&
        (lsu_wb_i.is_fp || lsu_wb_i.fflags != 5'd0 ||
         (lsu_wb_i.exc_cause != EXC_NONE && !lsu_wb_i.exception)))
      $error("exec_top: w5 (LSU) sideband dirty: is_fp=%0b fflags=%0d exc=%0b cause=%0d tval=%0h",
             lsu_wb_i.is_fp, lsu_wb_i.fflags, lsu_wb_i.exception,
             lsu_wb_i.exc_cause, lsu_wb_i.exc_tval);
  end
`endif

  // =======================================================================
  // 最老 mispredict 仲裁：rob_older（wrap-safe）者胜
  // =======================================================================
  // 重定向 PC 取决于**实际方向**：预测 taken 而实际 not-taken 时，恢复点是被
  // 预测路径丢掉的顺序后继（pc + 指令长度），不是分支目标。用 `br_target_w`
  // 无条件恢复会把取指拉回分支目标，多执行一整轮循环体（I-30 的第二个真实
  // 分歧：0x946 `bltu t0,t4` 在 t0==t4 时被判 taken，循环多跑一轮）。
  logic [1:0][VA_W-1:0] br_fall_w;
  always_comb begin
    for (int l = 0; l < 2; l++)
      br_fall_w[l] = br_pc_i[l] + VA_W'(br_len_i[l]);
  end

  always_comb begin
    redirect_valid_o = 1'b0;
    redirect_pc_o    = '0;
    redirect_br_id_o = '0;
    redirect_rob_o   = '0;

    if (br_misp_w[1] && (!br_misp_w[0] || rob_older(br_rob_w[1], br_rob_w[0]))) begin
      redirect_valid_o = 1'b1;
      redirect_pc_o    = br_taken_w[1] ? br_target_w[1] : br_fall_w[1];
      redirect_br_id_o = br_id_w[1];
      redirect_rob_o   = br_rob_w[1];
    end else if (br_misp_w[0]) begin
      redirect_valid_o = 1'b1;
      redirect_pc_o    = br_taken_w[0] ? br_target_w[0] : br_fall_w[0];
      redirect_br_id_o = br_id_w[0];
      redirect_rob_o   = br_rob_w[0];
    end
  end

  // =======================================================================
  // 输出直连
  // =======================================================================
  assign br_taken_o     = br_taken_w;
  assign br_target_o    = br_target_w;
  assign br_misp_o      = br_misp_w;
  assign br_id_o        = br_id_w;
  assign br_rob_o       = br_rob_w;
  assign br_exc_valid_o = br_exc_valid_w;
  assign br_exc_cause_o = br_exc_cause_w;
  assign br_exc_tval_o  = br_exc_tval_w;
  assign br_exc_tval_hi_o = br_exc_tval_hi_w;

  assign agu_addr_valid_o = agu_addr_valid_w;
  assign agu_vaddr_o      = agu_vaddr_w;
  // I-206 数据侧：CustMemIdx 的**索引寄存器**形态（`imm[63]=1` marker）真实地址是
  //   `rs1 + (rs2 << imm2)`，而本层 AGU 只加 `imm[39:0]`（marker 不进地址，低段为
  //   0）⇒ 判定会错挂到 `rs1` 上。这一类从 canonical 判定里摘掉（保持原有的截断
  //   行为，不产生假 page fault）；索引形态的正确判定需要把索引值引到本层 AGU，
  //   属独立改动（未覆盖，见 rtl/exec/openpif_agu.sv 文件头）。
  assign agu_canon_fault_o = agu_canon_fault_w &
                             ~{agu_offset_i[1][63], agu_offset_i[0][63]};
  assign agu_vaddr_hi_o   = agu_vaddr_hi_w;
  assign agu_cross4k_o    = agu_cross4k_w;
  assign agu_misaligned_o = agu_misaligned_w;
  assign agu_is_store_o   = agu_is_store_w;

  // rd_data_o 由上面的 PRF 读 + w5 前递 always_comb 驱动（I-7）
  assign fp_rd_data_o = fp_rd_data_w;

endmodule
