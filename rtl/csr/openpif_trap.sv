// openpif_trap.sv — 异常/中断仲裁、trap 进入/退出、特权与 WFI
//
// 职责
//   在 W1 退休边界汇总：退休槽异常、`ecall`（按当前特权导出 cause）、`ebreak`、
//   特权指令非法（mret/sret/wfi 的模式与 TSR/TW 限制，`sfence.vma` 的 TVM/U 限制）、
//   已仲裁中断。
//   生成 trap 事件（cause/tval/epc/入口/目标特权）与 xret 重定向；维护当前特权
//   与 WFI 睡眠状态。
//
// 时钟 / 复位
//   单时钟 `clk`，异步置位低有效 `rst_n`；复位后特权 = M、WFI 空闲。
//
// 关键不变量
//   - 优先级：同步异常 > 中断（同拍异常优先），见 system.md §11。
//   - 异常 `epc` = 异常指令 PC；中断 `epc` = 下一条指令 PC（exceptions.md §2.2/§2.3）。
//   - `to_s = (prv != M) && medeleg[cause]`；M 态异常永不降级（§3.1）。
//   - `mtvec.MODE` 只对中断生效：异常恒用 Base；MODE=1 时中断入口 = Base + 4×code。
//   - `mtval`：cause 1/12=取指 VA、4/5/13=load VA、6/7/15=store VA、2=指令码、
//     3/8/9/11=0、任意中断=0（表 5.2 + §2.3）；本模块对中断强制 0。
//   - `mret` 仅 M、`sret` 仅 S；`TSR=1` 时 S 执行 `sret`、`TW=1` 时 S 执行 `wfi`
//     均投 cause=2，`mtval` = 指令码。
//   - `sfence.vma`：U 态恒非法、`TVM=1` 时 S 态非法、M 态恒合法（priv §3.1.6.6 /
//     表 4.15），同样投 cause=2 且 `mtval` = 指令码。判据由 `openpif_sfence`
//     给出（`o_sfence_illegal`），本模块只并入上面的特权非法仲裁。
//   - `mepc/sepc` 的 bit0 由 CSR 侧置 0；本模块输出 epc 已按 16 位对齐。
//   - WFI 睡眠（system.md §6）：进入条件是**已提交**的 `wfi`（`i_wfi_exec` =
//     `openpif_retire.wfi_commit_o`，不是 E1 的 `ex_sys.wfi_o` 推测完成脉冲），
//     且进入当拍无待决中断/调试请求；`o_sleep = wfi_q && !irq_pending && !dbg_req`
//     就是 `core_sleep_o` 的唯一来源。唤醒事件（中断待决 / 调试请求 / 复位）同拍
//     撤除 `o_sleep`，`wfi_q` 在下一拍清 0。
//
// @spec-ref spec/design/microarch/system.md §5（trap 进入/退出）、§6（WFI）、§11（冒险）
// @spec-ref spec/ip/exceptions.md §1.3/§1.4、§2.1–§2.6、§3.4/§3.5、§4.2 U-E6/U-E7
// @spec-invariant mret 采用 A-37 规范语义（MPP←U、MPRV←0）；sret 采用 A-38（SPP←0）。
// @agent-caution 中断入口的 `4×code` 加法是本模块唯一宽加法；code ≤ 16，入口只看低 7 位。

module openpif_trap
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_csr_pkg::*;
(
    input  logic             clk,
    input  logic             rst_n,
    // ---- W1 退休槽事件 --------------------------------------------------
    input  logic             i_exc_valid,      // 执行/访问类异常（cause/tval 已定）
    input  logic [4:0]       i_exc_cause,
    input  logic [63:0]      i_exc_tval,
    input  logic [VA_W-1:0]  i_exc_pc,
    input  logic [VA_W-1:0]  i_next_pc,        // 中断用的下一条指令 PC
    input  logic             i_ecall_exec,
    input  logic             i_ebreak_exec,
    input  logic             i_mret_exec,
    input  logic             i_sret_exec,
    input  logic             i_wfi_exec,       // W1 **已提交**的 wfi（retire.wfi_commit_o）
    // sfence.vma 的特权非法判定（来自 `openpif_sfence.o_sfence_illegal`，与本模块
    // 同拍 W1：PRV_U 恒非法；PRV_S 且 mstatus.TVM=1 非法；M 态恒合法）。
    // 判据留在 sfence 模块里当唯一出处（它同时用该信号拒绝非法请求、不做 TLB 刷新），
    // 本模块只把它并入特权非法 trap 的仲裁，不重复实现 TVM/特权的判定。
    input  logic             i_sfence_illegal,
    input  logic [31:0]      i_inst,           // 特权非法时的 mtval（指令码）
    // ---- 中断（已仲裁） -------------------------------------------------
    input  logic             i_irq_valid,
    input  logic             i_irq_to_s,
    input  logic [4:0]       i_irq_code,
    input  logic             i_irq_pending,    // mip & mie 任意位（WFI 唤醒）
    input  logic             i_dbg_req,        // 调试唤醒（debug req / haltreq / resethaltreq）
    // ---- CSR 状态 -------------------------------------------------------
    input  logic [63:0]      i_mstatus,
    input  logic [63:0]      i_mtvec,
    input  logic [63:0]      i_stvec,
    input  logic [63:0]      i_mepc,
    input  logic [63:0]      i_sepc,
    input  logic [63:0]      i_medeleg,
    // ---- 当前特权 -------------------------------------------------------
    output logic [1:0]       o_prv,
    // ---- trap 事件（送 CSR + 前端重定向）-------------------------------
    output logic             o_trap_valid,
    output logic             o_trap_intr,
    output logic             o_trap_to_s,
    output logic [4:0]       o_trap_cause,
    output logic [63:0]      o_trap_tval,
    output logic [VA_W-1:0]  o_trap_epc,
    output logic [63:0]      o_trap_vector,
    output logic             o_trap_flush,
    // ---- xret -----------------------------------------------------------
    output logic             o_xret_valid,
    output logic             o_xret_sret,
    output logic [63:0]      o_xret_pc,
    // ---- 特权指令非法（供 PMU 事件 / 调试）-----------------------------
    output logic             o_priv_illegal,
    // xret 类非法（ill_mret || ill_sret）的**单拍**子集：core_top 用它 (a) 抑制
    // retire 的 xret flush 源（否则前端会被重定向到 sepc/mepc 而不是 mtvec），
    // (b) 把这次 trap 按异常源送进 flush_ctrl。见 spec/design/microarch/system.md §5。
    output logic             o_xret_illegal,
    // ---- WFI ------------------------------------------------------------
    output logic             o_wfi_state,
    output logic             o_sleep
);

  logic [1:0]  prv_q, prv_nxt;
  logic        wfi_q;

  logic        ill_mret, ill_sret, ill_wfi, ill_sfence, priv_illegal;
  logic        exc_valid_eff;
  logic [4:0]  cause_eff;
  logic [63:0] tval_eff;
  logic [VA_W-1:0] epc_eff;
  logic        trap_taken, to_s, intr_taken;
  logic [63:0] vec_eff;
  logic        xret_ok;

  // ---- 特权合法性 / 异常合成 / 委托 / 入口（单一组合块，避免多驱动）----
  always_comb begin
    // 特权指令：mret 仅 M；sret 仅 S 且受 TSR；wfi 在 S 受 TW，U 态非法
    ill_mret = i_mret_exec && (prv_q != PRV_M);
    ill_sret = i_sret_exec && ((prv_q != PRV_S) ||
                               ((prv_q == PRV_S) && i_mstatus[MS_TSR]));
    ill_wfi  = i_wfi_exec && (((prv_q == PRV_S) && i_mstatus[MS_TW]) ||
                              (prv_q == PRV_U));
    // sfence.vma：判据在 `openpif_sfence`（U 恒非法；S 且 TVM 非法；M 合法），
    // 这里只接收结论。`mtval` 与其它特权非法同口径填指令码。
    ill_sfence     = i_sfence_illegal;
    priv_illegal   = ill_mret || ill_sret || ill_wfi || ill_sfence;
    o_priv_illegal = priv_illegal;
    // xret 类非法的"本次 trap 就是它"脉冲：core_top 用它把 retire 的 xret flush 源
    // 换成异常源（否则前端会被带到 sepc/mepc，见 I-218）。`ex_sys` 的 E1 特权检查
    // 已覆盖 mret-in-non-M / sret-in-U / sret-in-S+TSR；**sret-in-M** 只在这里能判，
    // 因此这条输出是那条路径的唯一出口。
    // 注意：这里不能引 `trap_taken`（它在本块后面才赋值，在同一 always_comb 内
    // 读到的是上一拍的旧值）。`ill_*` 为 1 时 `exc_valid_eff` 必然为 1（特权非法是
    // 最低优先级异常源，没有更老的槽异常会和一条**已退休的 xret** 同拍），故等价。
    o_xret_illegal = ill_mret || ill_sret;

    // 异常合成：已定 cause 的槽异常 > ecall > ebreak > 特权非法
    exc_valid_eff = 1'b0;
    cause_eff     = i_exc_cause;
    tval_eff      = i_exc_tval;
    if (i_exc_valid) begin
      exc_valid_eff = 1'b1;
      cause_eff     = i_exc_cause;
      tval_eff      = i_exc_tval;
    end else if (i_ecall_exec) begin
      exc_valid_eff = 1'b1;
      cause_eff     = (prv_q == PRV_U) ? 5'(EXC_ECALL_U) :
                      (prv_q == PRV_S) ? 5'(EXC_ECALL_S) : 5'(EXC_ECALL_M);
      tval_eff      = 64'd0;
    end else if (i_ebreak_exec) begin
      exc_valid_eff = 1'b1;
      cause_eff     = 5'(EXC_BREAKPOINT);
      tval_eff      = 64'd0;
    end else if (priv_illegal) begin
      exc_valid_eff = 1'b1;
      cause_eff     = 5'(EXC_ILLEGAL);
      tval_eff      = {32'd0, i_inst};
    end

    // 委托与入口
    intr_taken = i_irq_valid && !exc_valid_eff;      // 同步异常优先
    trap_taken = exc_valid_eff || intr_taken;
    to_s       = intr_taken ? i_irq_to_s
                            : ((prv_q != PRV_M) && i_medeleg[6'(cause_eff[3:0])] &&
                               (cause_eff != 5'(EXC_BREAKPOINT)) &&
                               (cause_eff != 5'(EXC_ECALL_M)));

    // 异常 epc = 异常指令 PC；中断 epc = 下一条指令 PC（16 位对齐）
    if (exc_valid_eff) epc_eff = i_exc_pc  & ~{{(VA_W-1){1'b0}}, 1'b1};
    else               epc_eff = i_next_pc & ~{{(VA_W-1){1'b0}}, 1'b1};
    if (intr_taken) tval_eff = 64'd0;

    // 入口：异常恒 Base；中断按 MODE=1 加 4×code
    if (to_s) begin
      vec_eff = {i_stvec[63:2], 2'b00};
      if (intr_taken && (i_stvec[1:0] == 2'b01))
        vec_eff = {i_stvec[63:2], 2'b00} + {{57{1'b0}}, i_irq_code, 2'b00};
    end else begin
      vec_eff = {i_mtvec[63:2], 2'b00};
      if (intr_taken && (i_mtvec[1:0] == 2'b01))
        vec_eff = {i_mtvec[63:2], 2'b00} + {{57{1'b0}}, i_irq_code, 2'b00};
    end

    o_trap_valid  = trap_taken;
    o_trap_intr   = intr_taken;
    o_trap_to_s   = to_s;
    o_trap_cause  = intr_taken ? i_irq_code : cause_eff;
    o_trap_tval   = intr_taken ? 64'd0 : tval_eff;
    o_trap_epc    = epc_eff;
    o_trap_vector = vec_eff;
    o_trap_flush  = trap_taken;

    // xret：与 trap 同拍时 trap 优先；非法 xret 不重定向
    xret_ok      = (i_mret_exec && !ill_mret) || (i_sret_exec && !ill_sret);
    o_xret_valid = xret_ok && !trap_taken;
    o_xret_sret  = i_sret_exec;
    o_xret_pc    = i_sret_exec ? i_sepc : i_mepc;

    // 下一特权
    prv_nxt = prv_q;
    if (trap_taken) begin
      prv_nxt = to_s ? PRV_S : PRV_M;
    end else if (xret_ok) begin
      if (i_sret_exec) begin
        prv_nxt = i_mstatus[MS_SPP] ? PRV_S : PRV_U;
      end else begin
        unique case (i_mstatus[MS_MPP_L+:2])
          2'b01:   prv_nxt = PRV_S;
          2'b11:   prv_nxt = PRV_M;
          default: prv_nxt = PRV_U;   // MPP=10 未定义编码，CSR WARL 已收敛；兜底 U
        endcase
      end
    end
  end

  // ---- WFI：进入条件与唤醒 --------------------------------------------
  always_comb begin
    // 退休同拍已 pending（或调试请求）则不进入睡眠；不改变体系结构状态。
    // `i_wfi_exec` 是 retire 的提交脉冲 ⇒ 错误路径上的 wfi 永远不会走到这里。
    o_sleep = wfi_q && !i_irq_pending && !i_dbg_req;
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      prv_q  <= PRV_M;
      wfi_q  <= 1'b0;
    end else begin
      prv_q <= prv_nxt;
      if (wfi_q) begin
        if (i_irq_pending || i_dbg_req) wfi_q <= 1'b0;
      end else if (i_wfi_exec && !ill_wfi && !trap_taken) begin
        if (!i_irq_pending && !i_dbg_req) wfi_q <= 1'b1;
      end
    end
  end

  assign o_prv       = prv_q;
  assign o_wfi_state = wfi_q;

  // synopsys translate_off
`ifndef SYNTHESIS
  // ---- I-198 探针：特权级迁移 + mret 现场（只读 $display，不改行为）------------
  function automatic string prv_str(input logic [1:0] v);
    case (v) 2'b00: prv_str = "U"; 2'b01: prv_str = "S"; 2'b11: prv_str = "M";
      default: prv_str = "?"; endcase
  endfunction
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      // reset 之后 prv=M（Q3 需要看 resume 后是否被写回 S/U，故也打一行）
      if ($test$plusargs("trapdbg")) $display("[priv] t=%0d from=? to=M cause=reset", $time);
    end else begin
      if ($test$plusargs("trapdbg") && i_mret_exec)
        $display("[mret] t=%0d prv=%s mpp=%b mprv=%b ill=%b trap_valid=%b mstatus=0x%0h",
                 $time, prv_str(prv_q), i_mstatus[12:11], i_mstatus[17], ill_mret,
                 o_trap_valid, i_mstatus);
      if ($test$plusargs("trapdbg") && trap_taken)
        $display("[trapin] t=%0d src=%s cause=0x%0h epc_src=0x%0h (exc=0x%0h nxt=0x%0h) prv_before=%s mpp_before=%b next_pc=0x%0h xret_same_cycle=%b exc=%b ill_xret=%b mstatus=0x%0h",
                 $time, intr_taken ? "int" : "exc", {27'd0, o_trap_cause}, o_trap_epc,
                 i_exc_pc, i_next_pc, prv_str(prv_q), i_mstatus[12:11], i_next_pc,
                 ((i_mret_exec || i_sret_exec) && trap_taken), exc_valid_eff,
                 (i_mret_exec && ill_mret) || (i_sret_exec && ill_sret), i_mstatus);
      if ($test$plusargs("trapdbg") && (prv_nxt != prv_q))
        $display("[priv] t=%0d from=%s to=%s cause=%s (trap_taken=%b xret_ok=%b sret=%b mpp=%b)",
                 $time, prv_str(prv_q), prv_str(prv_nxt),
                 trap_taken ? "trap" : (xret_ok ? (i_sret_exec ? "sret" : "mret") : "other"),
                 trap_taken, xret_ok, i_sret_exec, i_mstatus[12:11]);
      if ($test$plusargs("trapdbg") && o_sleep) $display("[priv] t=%0d sleep=1 prv=%s (WFI 生效拍)", $time, prv_str(prv_q));
    end
  end
`endif
  // synopsys translate_on

endmodule
