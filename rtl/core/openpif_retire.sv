// openpif_retire.sv — W1 退休提交点：异常/中断仲裁、CSR/counter/store/fflags 提交、flush 请求
//
// 职责
//   消费 ROB 已形成的 6-lane 退休组（`ret_valid/ret_entry/ret_num`），完成：
//     1) 精确异常与中断仲裁（最老优先，异常 > 中断），异常指令本身不提交；
//     2) CSR 写提交（每拍至多 1 条，组形成保证串行项后截断）；
//     3) `minstret` 计数提交：每拍一次、按本组实际提交条数加，异常 lane 不计；
//     4) store 提交释放（SQ 的 `cmt_valid/cmt_idx`）与 load 提交通知（LQ 的
//        `ld_cmt_valid/ld_cmt_tag`，单 tag 口 + 退休侧小队列，见文件末尾）；
//     5) FP `fflags` 按 lane 序合并后一次写 `fcsr`；
//     6) `mret/sret` 重定向、`sfence.vma`/`fence.i` 动作、CSR 强制重取；
//     7) 向 `openpif_flush_ctrl` 发出**互斥**的 W1 flush 源脉冲（本模块内部已按
//        优先级选出一条），flush_ctrl 再与 mispredict/fence.i 跨源仲裁并扇出。
//     8) `wfi_commit_o`：本拍提交组内有 `wfi` 的脉冲，是睡眠的**唯一**进入条件
//        （system.md §6）。E1 的 `ex_sys.wfi_o` 是**推测**完成脉冲，错误路径上的
//        wfi 也会拉高它，不能用来进睡眠。
//
// 时钟 / 复位
//   单时钟 `clk_i`，异步置位、同步释放的低有效复位 `rst_n`；全部状态显式复位。
//
// 关键不变量
//   I-1 异常优先于中断：同拍只报一个 W1 事件。异常取 ROB 组内最老 lane，其
//       `rob_tag = head_tag + exc_lane`；中断只在「本组无异常、无串行提交」时接受。
//   I-2 中断 `epc` = 本组提交后最老未退休指令的 PC（`next_pc_i`，ROB 空时由
//       pcgen 当前 PC 提供）；`flush_tag` = 本组最后一条已提交项的 tag，故
//       LSU/IQ 的「tag 比 base 年轻」判定正好清掉未提交的年轻项。
//   I-3 `minstret` 每拍最多一次提交请求（`instret_valid/instret_num`）；本模块不驱动
//       `mcycle`（CSR 自增，单写者），避免双计数。
//   I-4 每个 W1 flush 源发出后拉高 `w1_hold`，挡住下一拍 ROB 组形成
//       （`ret_ready_o=0`）与本模块的重复发源，直到 `flush_ack_i`（flush_ctrl 的
//       1 拍寄存广播）返回；否则 trap 会在 n+1 被重复提交（mstatus.MPIE 被清零）。
//   I-5 `fence.i` 只刷新前端取指通路，不截断 ROB，因此不拉 `w1_hold`。同拍多条
//       fence.i（同组）合成 1 拍脉冲（同一拍失效一次即等价）；**跨拍**连续的 fence.i
//       由 flush_ctrl 逐拍转发为逐拍脉冲，不得合并或丢弃。
//   I-6 CSR 提交与 trap/xret 同拍时 CSR 写被丢弃的语义由 `openpif_csr` 负责；
//       本模块保证中断不会与 CSR 提交同拍接受，避免已提交指令的写丢失。
//   I-7 fence 类动作的**分类**只取 ROB 的 `is_fence`（dispatch 置位），`inst` 位段仅
//       用于在已确认的 fence 项中挑选 fence.i / sfence.vma 子类与 sfence 的 va/asid
//       操作数。`inst` 误存最多让子类判错，不会给非 fence 项造出 flush。
//   I-8 CSR 只有一个提交写口：合法退休组内 CSR 条数 ≤ 1（ROB 对 serializing 项提交后
//       截断），故单口不会丢第二条；SIM 断言监控该契约（见 CSR 提交段）。
//   I-9 load 提交通知只对「本组真正提交」的 lane 产生（`l < cmt_n` 且 `is_load`），
//       每条 load 的 tag 恰好上报一次；队列项在 flush 时**不丢弃**——它们是已提交
//       指令的延迟报告，LQ 里对应项只有收到 tag 才会释放（见文件末尾该段的论证）。
//
// @spec-ref spec/design/microarch/rename_dispatch.md §6（6-wide 退休/异常选取）、§6.1/§6.2、§7
// @spec-ref spec/design/microarch/interface.md §5（ROB 项与恢复）
// @spec-ref spec/design/microarch/backend.md §8/§9（串行提交与异常字段）
// @spec-ref spec/design/microarch/system.md §5（trap 进入/退出）、§6（WFI 睡眠）
// @agent-caution `next_pc_i` 必须是「本组提交后 ROB head 的 PC」，否则中断 epc 错位；
//   本模块无法从 6-lane 组内推出该值（第 k 条不在 `ret_entry_i` 的有效窗口内）。
module openpif_retire
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
(
    input  logic              clk_i,
    input  logic              rst_n,

    // ---- ROB 退休组（W1，组已按 store/串行/未完成截断）--------------------
    input  logic [RETIRE_W-1:0] ret_valid_i,
    input  rob_entry_t [RETIRE_W-1:0] ret_entry_i,
    input  logic [NUM_W-1:0]  ret_num_i,       // ROB 已排除异常 lane 的提交条数
    input  logic [7:0]        head_tag_i,      // ROB head 的 rob_tag[7:0]
    input  logic              exc_commit_i,    // 组内存在异常（最老 lane）
    input  logic [LANE_W-1:0] exc_lane_i,
    input  logic [VA_W-1:0]   exc_pc_i,
    input  logic [4:0]        exc_cause_i,
    input  logic [VA_W-1:0]   exc_tval_i,
    input  logic [63-VA_W:0]  exc_tval_hi_i,   // I-206 P3：tval 高位（直通）
    input  logic              exc_epc_v_i,     // I-206 P3：epc 取 tval（分支非 canonical）
    output logic              ret_ready_o,     // 接 ROB.ret_ready_i

    // ---- 提交结果 ----------------------------------------------------------
    output logic              commit_valid_o,
    output logic [NUM_W-1:0]  commit_num_o,
    // ---- WFI 提交脉冲（睡眠进入条件，system.md §6）-------------------------
    // 1 ⇔ 本拍提交窗口（`l < cmt_n`）内有指令编码 = `wfi`（0x1050_0073）。
    // ROB 组形成对 `serializing` 项「提交后截断」，wfi 恒为组内最后一条提交项，
    // 故该脉冲与「wfi 退休」逐拍同义。
    output logic              wfi_commit_o,
    output logic              instret_valid_o,
    output logic [NUM_W-1:0]  instret_num_o,
    output logic              fflags_we_o,
    output logic [4:0]        fflags_o,

    // ---- CSR W1 提交 -------------------------------------------------------
    input  logic              csr_req_i,      // ROB：本组有 CSR **写**要提交（只读访问为 0）
    input  logic [63:0]       csr_wdata_i,     // ROB 侧缓冲的最终写数据
    output logic              csr_commit_valid_o,
    output logic [11:0]       csr_commit_addr_o,
    output csr_op_e           csr_commit_op_o,
    output logic [63:0]       csr_commit_wdata_o,
    output logic              csr_commit_rd_is_x0_o,

    // ---- store 提交释放 ----------------------------------------------------
    output logic [3:0]        sq_cmt_valid_o,
    output logic [3:0][SQ_W-1:0] sq_cmt_idx_o,

    // ---- load 提交通知（LSU/LQ 的 `ld_cmt_valid_i`/`ld_cmt_tag_i`）--------
    // LQ 每拍只吃一个 rob_tag，故组内多条 load 由本模块的队列按程序序逐拍送出。
    output logic              ld_cmt_valid_o,
    output logic [ROB_W-1:0]  ld_cmt_tag_o,

    // ---- 中断（CSR 已仲裁）-------------------------------------------------
    input  logic              irq_valid_i,
    input  logic [4:0]        irq_code_i,
    input  logic              irq_to_s_i,

    // ---- trap / xret 目标与旁路 -------------------------------------------
    input  logic [VA_W-1:0]   trap_target_i,   // mtvec/stvec（含 MODE 偏移）
    input  logic [VA_W-1:0]   xret_target_i,   // mepc/sepc
    input  logic [VA_W-1:0]   next_pc_i,       // 本组提交后 ROB head / pcgen 当前 PC
    input  logic [VA_W-1:0]   sfence_va_i,
    input  logic [15:0]       sfence_asid_i,
    input  logic              flush_ack_i,     // flush_ctrl 广播已发出（1 拍后）

    // ---- W1 flush 源（互斥；优先级 异常>中断>xret>CSR>xret 见下）---------
    output logic              exc_valid_o,
    output logic [7:0]        exc_tag_o,
    output logic [BR_ID_W-1:0] exc_br_id_o,
    output logic [VA_W-1:0]   exc_redirect_pc_o,
    output logic [4:0]        exc_cause_o,
    output logic [VA_W-1:0]   exc_tval_o,
    output logic [63-VA_W:0]  exc_tval_hi_o,
    output logic              exc_epc_from_tval_o,
    output logic [VA_W-1:0]   exc_epc_o,

    output logic              intr_valid_o,
    output logic [7:0]        intr_tag_o,
    output logic [VA_W-1:0]   intr_redirect_pc_o,
    output logic [VA_W-1:0]   intr_epc_o,
    output logic [4:0]        intr_cause_o,
    output logic              intr_to_s_o,

    output logic              xret_valid_o,
    output logic              xret_sret_o,
    output logic [7:0]        xret_tag_o,
    output logic [BR_ID_W-1:0] xret_br_id_o,
    output logic [VA_W-1:0]   xret_redirect_pc_o,

    output logic              csr_flush_valid_o,
    output logic [7:0]        csr_flush_tag_o,
    output logic              csr_flush_satp_o,
    output logic [VA_W-1:0]   csr_flush_pc_o,

    output logic              sfence_valid_o,
    output logic [7:0]        sfence_tag_o,
    output logic [VA_W-1:0]   sfence_va_o,
    output logic [15:0]       sfence_asid_o,
    output logic              sfence_all_o,
    output logic [VA_W-1:0]   sfence_pc_o,

    output logic              fence_i_valid_o,
    // I-593：fence_i_valid_o 同源子类位 —— 本组最年轻 fence 项是行类 icache CMO
    //（iva/ipa）时为 1，flush_ctrl 据此抑制整表 L1I sweep（单行失效已在 ex_sys 做）
    output logic              fence_i_icmo_line_o,
    output logic [7:0]        fence_i_tag_o,
    // fence.i 提交后的重取 PC（= 该指令 pc + 4）。fence.i 必须让**后续指令重取**：
    // 只清前端不够（更年轻的指令可能已被 patch 前取进 ibuf/rename），所以 flush_ctrl
    // 把 fence.i 当作一条低优先级 W1 flush 源，用这个 PC 做重定向。
    output logic [VA_W-1:0]   fence_i_pc_o
);

  // =====================================================================
  // 常量与译码
  // =====================================================================
  localparam logic [11:0] CSR_SSTATUS  = 12'h100;
  localparam logic [11:0] CSR_SENVCFG  = 12'h10A;
  localparam logic [11:0] CSR_SATP     = 12'h180;
  localparam logic [11:0] CSR_MSTATUS  = 12'h300;
  localparam logic [11:0] CSR_MENVCFG  = 12'h30A;
  localparam logic [11:0] CSR_MXSTATUS = 12'h7C0;   // I-130：厂商门控位所在 CSR
  // I-150：fcsr 家族（frm 决定 DYN 舍入与「保留模式 ⇒ 非法」的判定）
  localparam logic [11:0] CSR_FFLAGS  = 12'h001;
  localparam logic [11:0] CSR_FRM     = 12'h002;
  localparam logic [11:0] CSR_FCSR    = 12'h003;
  localparam logic [11:0] CSR_FXCR    = 12'h800;    // BP16 等 FP 控制位
  localparam logic [11:0] CSR_PMPCFG0  = 12'h3A0;
  localparam logic [11:0] CSR_PMPCFG15 = 12'h3AF;
  localparam logic [11:0] CSR_PMPADDR0  = 12'h3B0;
  localparam logic [11:0] CSR_PMPADDR63 = 12'h3EF;
  localparam logic [11:0] CSR_MSECCFG   = 12'h747;

  // FENCE 子类**选择**（不是分类）：`ret_entry_i[l].is_fence` 是「本项是 fence 类指令」
  // 的唯一权威（dispatch 由 `uop.fence_i | uop.fence_tso | uop.serializing` 置位），
  // W1 不再用 `inst` 位段决定「要不要产生动作」。`inst` 只用来在已确认的 fence 项里
  // 挑子类：fence.i（前端取指刷新）还是 sfence.vma（TLB 失效 + 重取）。
  // 这样即使 `inst` 字段被上游误存，也只会让子类判错（并在函数返回 0 时退化为
  // 「无动作」），不会给非 fence 项凭空造出 flush。
  // sfence.vma 的 va/asid 操作数（rs1/rs2）在 rob_entry_t 里没有字段，只能取
  // `inst[19:15]`/`inst[24:20]`；那是操作数，误存只会让失效集合变宽/变窄。
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic sel_fence_i(input logic [31:0] inst);
    // I-134：CustSync 的指令同步 `sync.i`(0x01a0_000b)/`sync.is`(0x01b0_000b)
    // 语义 ≈ fence.i（后续取指 MUST 看到最新存储内容），复用**同一条**序列：
    // 前端全截断重取 + L1I 整表失效 + BPU 定向失效（flush_ctrl 的唯一入口就是
    // 本脉冲）。编码是 32 bit 精确匹配（与 exec_pkg::sys_is_fencei 同口径）。
    // I-593：icache.iall(0x0100_000b)/ialls(0x0110_000b) 并入同一条序列（整表
    // sweep 就是它们的 cacheop）；icache.iva(ipa)（inst[31:20]=0x030/0x038，
    // rs1 自由）也走本脉冲取「squash 年轻指令 + 前端重取」，但它们的 L1I cacheop
    // 是 ex_sys 在退休**前**做掉的单行失效 —— flush_ctrl 侧用
    // `fence_i_icmo_line_i` 抑制整表 sweep（见 flush_ctrl 的 fencei_op_q）。
    return ((inst[6:0] == 7'b000_1111) && (inst[14:12] == 3'b001)) ||
           (inst == 32'h01a0_000b) || (inst == 32'h01b0_000b) ||
           ((inst[6:0] == 7'h0b) &&
            ((inst == 32'h0100_000b) || (inst == 32'h0110_000b) ||
             (inst[31:20] == 12'h030) || (inst[31:20] == 12'h038)));
  endfunction

  // I-593：行类 icache CMO（iva/ipa）子类选择。与 sel_fence_i 配对：pulse 同源，
  // 只多带「这是单行失效，别再整表 sweep」一位（随 fence_i_* 一起进 flush_ctrl）。
  function automatic logic sel_icmo_line(input logic [31:0] inst);
    return (inst[6:0] == 7'h0b) &&
           ((inst[31:20] == 12'h030) || (inst[31:20] == 12'h038));
  endfunction

  // SFENCE.VMA（funct7=0x09）与 SINVAL.VMA（Svinval 1.0，funct7=0x0b）选择同一
  // 动作：MMU 全量失效 + 前端重取。Svinval 明确允许把 SINVAL.VMA 实现为
  // SFENCE.VMA 的等价物（更强的全量失效是合法超集），因此**不需要**区分两者；
  // 特权检查（U 态恒非法 / TVM=1 的 S 态非法）由 u_sfence 按同一脉冲做，所以
  // sinval.vma 与 sfence.vma 的 cause/mtval 口径逐位一致。
  // SFENCE.W.INVAL / SFENCE.INVAL.IR（同为 funct7=0x0c，rs2=0/1）不在此列：它们是
  // 纯次序语句，本核的 SINVAL.VMA 握手已覆盖其要求 ⇒ decode 按串行化 NOP 放行。
  function automatic logic sel_sfence_vma(input logic [31:0] inst);
    return (inst[6:0] == 7'b111_0011) && (inst[14:12] == 3'b000) &&
           ((inst[31:25] == 7'b0001001) || (inst[31:25] == 7'b0001011));
  endfunction

  // WFI 选择（与 `openpif_exec_pkg::sys_is_wfi` 同编码）：decode 只放行
  // rd=rs1=0 && imm12=0x105，故提交组内合法 wfi 的 `inst` 逐位等于 0x1050_0073。
  localparam logic [31:0] SYS_INST_WFI = 32'h1050_0073;
  function automatic logic sel_wfi(input logic [31:0] inst);
    return (inst == SYS_INST_WFI);
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // 写这些 CSR 后必须全截断并重取（rename_dispatch.md §6.1）
  // I-130：`mxstatus` 里存着 decode 的厂商门控位（CUSTISAEE bit22 / COPINSTEE
  // bit24），CSR 写在实际提交点生效、而更年轻的指令可能早已被 decode ⇒ 不加这条，
  // 「`csrc mxstatus` 后紧邻的 `th.rev`」仍按旧门控值译码（`m3_xt` 段 9 必挂）。
  // I-150：fcsr 家族同理 —— `frm` 决定 FP 指令的舍入方式，且 `rm=DYN` 时要按它判
  // 「保留模式 ⇒ 非法指令」；`fxcr` 的 BP16 也改变同一批 FP 指令的解释。写了这些
  // CSR 之后必须重取更年轻的指令，否则它们会带着旧 frm/BP16 译码并执行（既可能
  // 舍错，也可能把该非法的指令当合法退休）。
  // 与其它条目同口径：**读也触发**（保守、复用同一分支，多一次重取不影响功能）。
  function automatic logic csr_flush_after(input logic [11:0] addr);
    return (addr == CSR_SATP) || (addr == CSR_MSTATUS) || (addr == CSR_SSTATUS) ||
           (addr == CSR_MXSTATUS) ||
           (addr == CSR_FCSR) || (addr == CSR_FFLAGS) || (addr == CSR_FRM) ||
           (addr == CSR_FXCR) ||
           (addr == CSR_MENVCFG) || (addr == CSR_SENVCFG) ||
           ((addr >= CSR_PMPCFG0) && (addr <= CSR_PMPCFG15)) ||
           // PMP 的准入在发射口（I1）用**当前** CSR 状态判定：`pmpaddr` 改 TOR 边界、
           //   `mseccfg` 改 MML/MMWP 语义，写完不重取就会让更年轻的 load/store/取指
           //   带着旧配置得到错误准入（`m3_mmu_cov` M 段实测：`csrw mseccfg` 置
           //   MML=1 后紧跟的 M 态读仍按 MML=0 判 ⇒ 行 1011 误报 cause 5）。
           ((addr >= CSR_PMPADDR0) && (addr <= CSR_PMPADDR63)) ||
           (addr == CSR_MSECCFG);
  endfunction

  // =====================================================================
  // 提交条数与 hold
  // =====================================================================
  logic w1_hold_q;     // 上一拍发出过 W1 flush，等 flush_ctrl 广播确认
  logic cmt_nz;

  logic [NUM_W-1:0] cmt_n;
  always_comb begin
    cmt_n  = w1_hold_q ? '0 : ret_num_i;
    cmt_nz = (cmt_n != '0);
  end

  // ---- LSU load 提交队列（状态在此声明，逻辑见文件末尾「LSU load 提交通知」）--
  // DEPTH 必须 ≥ 组内最大 load 数（CORE_WIDTH）：`ret_ready_o` 按「保留 CORE_WIDTH 个最坏入队量」
  // 放行，这样放行判定只依赖已寄存的占用，不会经 ROB 的 commit_n 形成组合环。
  localparam int LDQ_DEPTH  = 16;
  localparam int LDQ_MAX_IN = CORE_WIDTH;
  localparam int LDQ_AW     = $clog2(LDQ_DEPTH);

  logic [LDQ_AW-1:0] ldq_wr_q, ldq_rd_q;
  logic [4:0]        ldq_cnt_q;                       // 0..LDQ_DEPTH
  logic [ROB_W-1:0]  ldq_tag_q [LDQ_DEPTH];
  logic              ldq_pop, ldq_room;

  assign ldq_pop  = (ldq_cnt_q != 5'd0);              // 非空即出（LSU 侧无反压）
  assign ldq_room = (ldq_cnt_q <= 5'(LDQ_DEPTH - LDQ_MAX_IN));

  assign commit_valid_o = cmt_nz;
  assign commit_num_o   = cmt_n;
  // 每拍一次递增请求，num = 本组实际提交条数（异常 lane 不在其中）
  assign instret_valid_o = cmt_nz;
  assign instret_num_o   = cmt_n;
  assign ret_ready_o     = !w1_hold_q && ldq_room;

  // 本组最后一条提交项的 tag（LSU/IQ 的「比 base 年轻」清窗基准）
  logic [7:0] last_cmt_tag;
  assign last_cmt_tag = head_tag_i + 8'(cmt_n) - 8'd1;

  // =====================================================================
  // lane 扫描：CSR / xret / sfence / fence.i / store / fflags
  // =====================================================================
  logic        csr_v, xret_v, sf_v, fi_v, wfi_v;
  logic [LANE_W-1:0] csr_l, xret_l, sf_l, fi_l;
  logic [NUM_W-1:0]  csr_cnt;      // 提交窗口内的 CSR 条数（单口提交的前提，见下）
  logic        csr_seen;     // 提交窗口内有 CSR lane（**不论有无写意图**）
  logic [LANE_W-1:0] csr_seen_l;
  logic [4:0]  ffl_merge;

  always_comb begin
    csr_v = 1'b0;  xret_v = 1'b0;  sf_v = 1'b0;  fi_v = 1'b0;  wfi_v = 1'b0;
    csr_l = '0;  xret_l = '0;  sf_l = '0;  fi_l = '0;
    csr_cnt = '0;
    csr_seen = 1'b0; csr_seen_l = '0;
    ffl_merge = 5'd0;
    // 串行/特权动作取组内最老 lane（组形成保证至多一条）；倒序扫描使最低 lane 胜出
    for (int l = CORE_WIDTH-1; l >= 0; l--) begin
      if (ret_valid_i[l] && (l < int'(cmt_n))) begin
        ffl_merge |= ret_entry_i[l].fflags;
        // `csr_seen`：本组有 CSR 访问（含只读）。C2 类 CSR（mstatus/satp/... 见
        // `csr_flush_after`）的**读**同样要看最新的 CSR 状态影响后续行为，故保守地
        // 在读后也强制重取（架构上合法：重取只是性能代价）。
        if (ret_entry_i[l].is_csr && !ret_entry_i[l].csr_illegal) begin
          csr_seen   = 1'b1;
          csr_seen_l = LANE_W'(l);
        end
        // `csr_req_i` = ROB 的「本组最老 CSR lane 有写意图」：只读访问（`csrr`、
        // `csrrs rd,csr,x0`）的 `csr_write_o=0` ⇒ ROB 侧表没有该项 ⇒ 本拍不得提交
        // （提交口固定 CSR_RW，会用未命中的 0 覆盖 CSR）。
        if (ret_entry_i[l].is_csr && !ret_entry_i[l].csr_illegal && csr_req_i) begin
          csr_v = 1'b1;
          csr_l = LANE_W'(l);
          csr_cnt = csr_cnt + NUM_W'(1);
        end
        if (ret_entry_i[l].is_mret || ret_entry_i[l].is_sret) begin
          xret_v = 1'b1;
          xret_l = LANE_W'(l);
        end
        // WFI 提交脉冲：serializing ⇒ 组内最后一条提交项（见 PORT 注释）。
        if (sel_wfi(ret_entry_i[l].inst)) wfi_v = 1'b1;
        // fence 动作由 ROB 的 `is_fence` 门控；`inst` 只选子类（见文件头 N-05 说明）
        if (ret_entry_i[l].is_fence && sel_sfence_vma(ret_entry_i[l].inst)) begin
          sf_v = 1'b1;
          sf_l = LANE_W'(l);
        end
        if (ret_entry_i[l].is_fence && sel_fence_i(ret_entry_i[l].inst)) begin
          fi_v = 1'b1;
          // 倒序扫描 ⇒ 循环结束时 `fi_l` 是组内**最年轻**的那条 fence.i；
          // 重定向用它的 pc+4（组内多条 fence.i 时只发一次 flush，最年轻的那条之后
          // 才是需要重取的代码起点）。
          fi_l = LANE_W'(l);
        end
      end
    end
  end

  // store 提交打包：ROB 组形成保证至多 1 条，仍按 LSU 的 4 槽提交口打包
  always_comb begin
    automatic int s = 0;
    sq_cmt_valid_o = 4'd0;
    sq_cmt_idx_o   = '0;
    for (int l = 0; l < CORE_WIDTH; l++) begin
      if (ret_valid_i[l] && (l < int'(cmt_n)) &&
          ret_entry_i[l].is_store && !ret_entry_i[l].store_committed && (s < 4)) begin
        sq_cmt_valid_o[s] = 1'b1;
        sq_cmt_idx_o[s]   = SQ_W'(ret_entry_i[l].sq_idx);
        s = s + 1;
      end
    end
  end

  assign fflags_o    = ffl_merge;
  assign fflags_we_o = (ffl_merge != 5'd0);
  // WFI 提交脉冲（见端口注释）：睡眠进入的唯一条件。
  assign wfi_commit_o = wfi_v;

  // =====================================================================
  // CSR W1 提交
  // =====================================================================
  logic [11:0] csr_addr_sel;
  always_comb begin
    // 有写的 CSR lane 与「只读 CSR lane」都是窗口内最老的那条（csr_l 只有
    // 在 csr_v=1 时才有效）⇒ 统一用 csr_seen_l（无 CSR 时值无意义，被门控）。
    csr_addr_sel = ret_entry_i[csr_seen_l].csr_addr;
  end

  assign csr_commit_valid_o     = csr_v;
  assign csr_commit_addr_o      = csr_addr_sel;
  assign csr_commit_op_o        = CSR_RW;         // wdata 已由 ex_sys 算好
  assign csr_commit_wdata_o     = csr_wdata_i;
  assign csr_commit_rd_is_x0_o  = (ret_entry_i[csr_l].dst_arch[0] == 5'd0);

  // 单口 CSR 提交：`csr_commit_*` 只有**一个**写口，故每拍只提交组内最老（lane 最小）
  // 的一条 CSR。ROB 组形成对 `serializing` 项「提交后截断」（rob.sv `group_scan`），
  // 而 decode 对 opcode 0x73 全类置 `serializing=1`，因此合法退休组内 CSR 条数 ≤ 1，
  // 单口不会丢第二条；lane>0 的 CSR 也只会是组内唯一一条，用该 lane 自己的 `csr_addr`
  // 提交（不被 head lane 覆盖）。
  // 若上游破坏该契约（同组 2 条 CSR），此处显式报错，而不是静默吞掉第二条：
  // 修复点在 ROB 组形成（不得把第二条 CSR 放进同一提交组）与 CSR 写数据口（wb_arb
  // 每拍至多一条 CSR 完成），两者都不在本模块内。
`ifdef SIM
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (rst_n && (csr_cnt > NUM_W'(1)))
      $error("retire: %0d CSR lanes in one retire group, single CSR commit port loses the 2nd",
             csr_cnt);
  end
`endif

  // =====================================================================
  // W1 flush 源仲裁：异常 > 中断 > mret/sret > CSR 强制重取 > sfence.vma > fence.i
  // 同拍只发一个源；fence.i 只影响前端，不截断 ROB。
  // =====================================================================
  logic csr_wr_effect;
  always_comb begin
    // C2 类 CSR 的**访问**（读或写）都强制重取：写要立刻看到新状态，读则保守地让
    // 后续取指基于"读过该 CSR 之后"的状态（例如 mstatus/satp 决定翻译与权限）。
    // 只读访问不产生 CSR 写（`csr_v=0`），但仍按 `csr_seen` 触发重取。
    csr_wr_effect = csr_seen && csr_flush_after(ret_entry_i[csr_seen_l].csr_addr);
  end

  logic exc_fire, intr_fire, xret_fire, csr_fire, sf_fire, fi_fire;

  always_comb begin
    exc_fire  = 1'b0;
    intr_fire = 1'b0;
    xret_fire = 1'b0;
    csr_fire  = 1'b0;
    sf_fire   = 1'b0;
    fi_fire   = 1'b0;
    if (!w1_hold_q) begin
      if (exc_commit_i) begin
        exc_fire = 1'b1;
      end else if (irq_valid_i && !xret_v && !csr_v && !sf_v && !fi_v) begin
        intr_fire = 1'b1;
      end else if (xret_v) begin
        xret_fire = 1'b1;
      end else if (csr_wr_effect) begin
        csr_fire = 1'b1;
      end else if (sf_v) begin
        sf_fire = 1'b1;
      end else if (fi_v) begin
        fi_fire = 1'b1;
      end
    end
  end

  assign exc_valid_o        = exc_fire;
  assign exc_tag_o          = head_tag_i + 8'(exc_lane_i);
  assign exc_br_id_o        = '0;      // 全截断走 am_rat 重建，无需 checkpoint
  assign exc_redirect_pc_o  = trap_target_i;
  assign exc_cause_o        = exc_cause_i;
  assign exc_tval_o         = exc_tval_i;
  assign exc_tval_hi_o      = exc_tval_hi_i;
  assign exc_epc_from_tval_o = exc_epc_v_i;
  assign exc_epc_o          = exc_pc_i;

  assign intr_valid_o       = intr_fire;
  assign intr_tag_o         = last_cmt_tag;
  assign intr_redirect_pc_o = trap_target_i;
  assign intr_epc_o         = next_pc_i;
  assign intr_cause_o       = irq_code_i;
  assign intr_to_s_o        = irq_to_s_i;

  assign xret_valid_o       = xret_fire;
  assign xret_sret_o        = ret_entry_i[xret_l].is_sret;
  assign xret_tag_o         = last_cmt_tag;
  assign xret_br_id_o       = ret_entry_i[xret_l].br_checkpoint;
  assign xret_redirect_pc_o = xret_target_i;

  assign csr_flush_valid_o  = csr_fire;
  assign csr_flush_tag_o    = last_cmt_tag;
  assign csr_flush_satp_o   = csr_fire && (csr_addr_sel == CSR_SATP);
  assign csr_flush_pc_o     = next_pc_i;

  assign sfence_valid_o     = sf_fire;
  assign sfence_tag_o       = last_cmt_tag;
  assign sfence_va_o        = sfence_va_i;
  assign sfence_asid_o      = sfence_asid_i;
  assign sfence_all_o       = sf_fire && (ret_entry_i[sf_l].inst[19:15] == 5'd0) &&
                              (ret_entry_i[sf_l].inst[24:20] == 5'd0);
  assign sfence_pc_o        = next_pc_i;

  assign fence_i_valid_o    = fi_fire;
  // I-593：子类位取 fi_l（组内最年轻 fence 项，与 fence_i_pc_o 同一条目）
  assign fence_i_icmo_line_o = fi_fire && sel_icmo_line(ret_entry_i[fi_l].inst);
  assign fence_i_tag_o      = last_cmt_tag;
  // 重取 PC = 最年轻 fence.i 的 pc + 4（fence.i 无 16 bit 编码，长度恒 4）。
  assign fence_i_pc_o       = fi_fire ? (ret_entry_i[fi_l].pc + VA_W'(4)) : '0;

  // =====================================================================
  // hold：W1 flush 发出后挡住下一拍组形成，直到 flush_ctrl 广播确认
  // =====================================================================
  logic w1_fire;
  // fence.i 也走这条 hold：它的 flush 是「squash 年轻指令 + 重取 fence_pc+4」，
  // 若不在提交后挡住下一组，fence 之后那条（patch 前取到的）指令会在广播落地前
  // 就退休（实测 m3_fencei_patch_next：fence cycle 178、旧 lui cycle 179）。
  assign w1_fire = exc_fire | intr_fire | xret_fire | csr_fire | sf_fire | fi_fire;

  // `flush_ack_i` = flush_ctrl 的 `w1_ack_o`：只有 W1 源真正播出才清 hold，
  // 这样 pending 延迟 1 拍期间 ROB 也不会越过待处理的全截断。
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      w1_hold_q <= 1'b0;
    end else if (w1_fire) begin
      w1_hold_q <= 1'b1;
    end else if (flush_ack_i) begin
      w1_hold_q <= 1'b0;
    end
  end

  // =====================================================================
  // LSU load 提交通知：`ld_cmt_valid_o` + `ld_cmt_tag_o`（LQ 的单 tag 提交口）
  //
  // LQ（`openpif_lq`）每拍只按**一个** `cmt_rob_tag_i` 把匹配项置 `cmt_q`，而一个退休组
  // 可含至多 6 条 load（LSU 有 2 个发射口，但组内可积累多条）。本模块因此配一个小队列：
  // 组内已提交的 load tag 按 lane 升序（= 程序序）入队，之后每拍出队一个，直到排空。
  //
  // 为什么不会上报未提交的 load（无「假提交」）
  //   入队条件 = `ret_valid_i[l] && l < cmt_n && is_load`，即 ROB 本拍**真正提交**的
  //   lane；被异常 lane 截断、被 hold、被 flush 杀掉的 lane 不在 `cmt_n` 窗口内，永不入队。
  //
  // 为什么 flush 不丢队列项（无「丢报告」）
  //   LQ 的 flush 只清「比 `flush_tag` 年轻」的项（`lsu_tag_younger`）。已提交的 load
  //   tag ≤ `flush_tag`，其 LQ 项在 flush 后仍然有效，必须收到提交通知才会释放——
  //   丢掉队列项就等于留下永不释放的 LQ 项（本 bug 的原始形态）。反过来，若 LQ 项确实
  //   被 flush 清掉，陈旧 tag 只是匹配不到任何项（`vld_q[i]` 已为 0），无副作用。
  //
  // 为什么 ROB 环绕不会「误命中同 tag 的新 load」（无「双重报告」）
  //   队列最坏延迟 = LDQ_DEPTH 拍（16）；而下一条同 tag 的 load 要等 ROB tail 再前进
  //   256 项，至少 ceil(256/6) = 43 拍才能被 dispatch（进位宽 6 条/拍），且还要先分配
  //   LQ 项。16 < 43 ⇒ 陈旧 tag 不可能命中下一代同 tag 的 load；同组 tag 互不相同，
  //   每个 tag 只入队一次、只出队一次。
  //
  // 反压
  //   单 tag 口吞吐 1 条/拍 < 组内最多 6 条 load，队列满时必须挡住组形成：
  //   `ret_ready_o = !w1_hold_q && (ldq_cnt_q <= LDQ_DEPTH - 6)`，只依赖已寄存的占用。
  //   代价是 load 密集代码的退休吞吐被 LSU 的 1 tag/口限制（≈1 load/拍）；根治要么给
  //   LQ 一个 tag 向量口，要么在 LQ 侧加 skid——两者都在 lsu/ 内，不在本模块范围。
  // =====================================================================
  logic [RETIRE_W-1:0]     ld_in_en;         // 本组已提交的 load lane
  logic [NUM_W-1:0]        ld_in_n;          // 本组 load 条数（0..CORE_WIDTH）
  logic [LDQ_AW-1:0]       ld_in_wr_addr[CORE_WIDTH]; // 每条 load 的入队地址（lane 升序）

  always_comb begin
    for (int l = 0; l < CORE_WIDTH; l++) begin
      ld_in_en[l] = ret_valid_i[l] && (l < int'(cmt_n)) && ret_entry_i[l].is_load;
    end
    ld_in_n = '0;
    for (int l = 0; l < CORE_WIDTH; l++) ld_in_n = ld_in_n + NUM_W'(ld_in_en[l]);
  end

  always_comb begin
    automatic logic [LDQ_AW-1:0] base = ldq_wr_q;
    for (int l = 0; l < CORE_WIDTH; l++) begin
      ld_in_wr_addr[l] = base;
      if (ld_in_en[l]) base = base + 1'b1;
    end
  end

  assign ld_cmt_valid_o = ldq_pop;
  assign ld_cmt_tag_o   = ldq_tag_q[ldq_rd_q];

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      ldq_wr_q  <= '0;
      ldq_rd_q  <= '0;
      ldq_cnt_q <= '0;
    end else begin
      // 入队：组内 lane 升序 = 程序序（`ret_ready_o` 已保证 ldq_cnt_q + ld_in_n ≤ DEPTH）
      for (int l = 0; l < CORE_WIDTH; l++) begin
        if (ld_in_en[l]) ldq_tag_q[ld_in_wr_addr[l]] <= head_tag_i + ROB_W'(l);
      end
      ldq_wr_q  <= ldq_wr_q + LDQ_AW'(ld_in_n);
      if (ldq_pop) ldq_rd_q <= ldq_rd_q + 1'b1;
      ldq_cnt_q <= ldq_cnt_q - 5'(ldq_pop) + 5'(ld_in_n);
    end
  end

`ifdef SIM
  // 契约：占用不越界；ROB 必须尊重 `ret_ready_o`（放行时队列一定装得下整组）；
  // 同一 tag 不得在队列里出现两次（环绕误命中/重复入队的兜底）
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (rst_n) begin
      if (!ldq_room && (ld_in_n != '0))
        $error("retire: load-commit queue push without room (ROB ignored ret_ready_o)");
      if (ldq_cnt_q > 5'(LDQ_DEPTH))
        $error("retire: load-commit queue overflow (%0d)", ldq_cnt_q);
      for (int a = 0; a < int'(ldq_cnt_q); a++) begin
        for (int b = a + 1; b < int'(ldq_cnt_q); b++) begin
          if (ldq_tag_q[(ldq_rd_q + LDQ_AW'(a)) % LDQ_DEPTH] ==
              ldq_tag_q[(ldq_rd_q + LDQ_AW'(b)) % LDQ_DEPTH])
            $error("retire: duplicate rob_tag in load-commit queue");
        end
      end
    end
  end
`endif

endmodule
