// tb_openpif_flush_ctrl.sv — flush 广播单元 TB：优先级矩阵、1 拍脉宽、扇出、sfence 握手
//
// 时序约定：输入在 negedge 驱动；`step` 过一个 posedge 后检查寄存器输出；检查完立即
// 撤源，故每次广播严格 1 拍。
`timescale 1ns/1ps
module tb_openpif_flush_ctrl;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;

  logic clk = 1'b0, rst_n = 1'b0;
  always #1 clk = ~clk;

  int checks = 0, errors = 0;
  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin errors++; $display("FAIL %s", nm); end
  endtask

  task automatic step();
    @(negedge clk); #0.1;
  endtask

  // 源编码与 RTL 的 flush_src_o 一致。3'd7 = fence.i 的 W1 flush 源（I-83）：
  // 它 squash 年轻指令并重定向到 fence_pc+4；单拍 fe_fence_i_flush/bpu_fence_i
  // 副作用脉冲照旧并行发出。
  localparam logic [2:0] SRC_EXC = 3'd1, SRC_INTR = 3'd2, SRC_XRET = 3'd3,
                         SRC_CSR = 3'd4, SRC_SFENCE = 3'd5, SRC_MISP = 3'd6,
                         SRC_FENCEI = 3'd7;

  // ---- 输入 -------------------------------------------------------------
  logic exc_valid, intr_valid, xret_valid, csr_flush_valid, sfence_valid, fence_i_valid;
  logic br_misp_valid;
  logic [7:0] exc_tag, intr_tag, xret_tag, csr_flush_tag, sfence_tag, fence_i_tag, br_misp_tag;
  logic [1:0] exc_br_id, xret_br_id, br_misp_br_id;
  logic [38:0] exc_pc, intr_pc, xret_pc, csr_flush_pc, sfence_va, sfence_pc, br_misp_pc;
  logic [38:0] fence_i_pc;
  logic csr_flush_satp, sfence_all, sfence_ready;
  // 调试重定向源（core_top 的 halt/resume FSM）
  logic dbg_valid;
  logic [7:0] dbg_tag;
  logic [38:0] dbg_pc;
  logic [15:0] sfence_asid;
  logic [2:0] br_misp_way;

  // ---- 输出 -------------------------------------------------------------
  logic flush_valid, redirect_valid, fe_redirect_valid, fe_trap_redirect_valid, fe_fence_i_flush;
  logic w1_ack;
  logic [1:0] flush_kind, flush_br_id, fe_redirect_br_id;
  logic [7:0] flush_tag;
  logic [2:0] flush_src, fe_redirect_way;
  logic [38:0] redirect_pc, fe_redirect_pc, fe_trap_redirect_pc;
  logic ren_flush_valid, ren_br_resolve_valid, ren_br_mispredict, ren_flush_ext_valid;
  logic [1:0] ren_flush_kind, ren_br_resolve_id;
  logic [7:0] ren_flush_tag;
  logic issue_flush_valid, issue_redirect_valid, exec_flush, lsu_flush_valid;
  logic [7:0] issue_flush_tag, exec_flush_tag, lsu_flush_tag;
  logic bpu_restore_valid, bpu_trap_flush, bpu_fence_i, bpu_satp_wr;
  logic [1:0] bpu_restore_br_id;
  logic mmu_sfence_valid, mmu_sfence_all, mmu_satp_wr;
  logic [38:0] mmu_sfence_va;
  logic [15:0] mmu_sfence_asid;

  openpif_flush_ctrl dut (
      .clk_i (clk), .rst_n (rst_n),
      .exc_valid_i (exc_valid), .exc_tag_i (exc_tag), .exc_br_id_i (exc_br_id),
      .exc_pc_i (exc_pc),
      .intr_valid_i (intr_valid), .intr_tag_i (intr_tag), .intr_pc_i (intr_pc),
      .xret_valid_i (xret_valid), .xret_tag_i (xret_tag), .xret_br_id_i (xret_br_id),
      .xret_pc_i (xret_pc),
      .csr_flush_valid_i (csr_flush_valid), .csr_flush_tag_i (csr_flush_tag),
      .csr_flush_satp_i (csr_flush_satp), .csr_flush_pc_i (csr_flush_pc),
      .sfence_valid_i (sfence_valid), .sfence_tag_i (sfence_tag),
      .sfence_va_i (sfence_va), .sfence_asid_i (sfence_asid),
      .sfence_all_i (sfence_all), .sfence_pc_i (sfence_pc),
      .fence_i_valid_i (fence_i_valid), .fence_i_tag_i (fence_i_tag),
      .fence_i_pc_i (fence_i_pc),
      .br_misp_valid_i (br_misp_valid), .br_misp_tag_i (br_misp_tag),
      .br_misp_br_id_i (br_misp_br_id), .br_misp_pc_i (br_misp_pc),
      .br_misp_way_i (br_misp_way),
      .dbg_valid_i (dbg_valid), .dbg_tag_i (dbg_tag), .dbg_pc_i (dbg_pc),
      .sfence_ready_i (sfence_ready),
      .flush_valid_o (flush_valid), .flush_kind_o (flush_kind),
      .flush_tag_o (flush_tag), .flush_br_id_o (flush_br_id),
      .flush_src_o (flush_src), .w1_ack_o (w1_ack),
      .redirect_valid_o (redirect_valid),
      .redirect_pc_o (redirect_pc),
      .fe_redirect_valid_o (fe_redirect_valid), .fe_redirect_pc_o (fe_redirect_pc),
      .fe_redirect_br_id_o (fe_redirect_br_id), .fe_redirect_way_o (fe_redirect_way),
      .fe_trap_redirect_valid_o (fe_trap_redirect_valid),
      .fe_trap_redirect_pc_o (fe_trap_redirect_pc),
      .fe_fence_i_flush_o (fe_fence_i_flush),
      .ren_flush_valid_o (ren_flush_valid), .ren_flush_kind_o (ren_flush_kind),
      .ren_flush_tag_o (ren_flush_tag),
      .ren_br_resolve_valid_o (ren_br_resolve_valid),
      .ren_br_mispredict_o (ren_br_mispredict),
      .ren_br_resolve_id_o (ren_br_resolve_id),
      .ren_flush_ext_valid_o (ren_flush_ext_valid),
      .issue_flush_valid_o (issue_flush_valid), .issue_flush_tag_o (issue_flush_tag),
      .issue_redirect_valid_o (issue_redirect_valid),
      .exec_flush_o (exec_flush), .exec_flush_tag_o (exec_flush_tag),
      .lsu_flush_valid_o (lsu_flush_valid), .lsu_flush_tag_o (lsu_flush_tag),
      .bpu_restore_valid_o (bpu_restore_valid),
      .bpu_restore_br_id_o (bpu_restore_br_id),
      .bpu_trap_flush_o (bpu_trap_flush), .bpu_fence_i_o (bpu_fence_i),
      .bpu_satp_wr_o (bpu_satp_wr),
      .mmu_sfence_valid_o (mmu_sfence_valid), .mmu_sfence_va_o (mmu_sfence_va),
      .mmu_sfence_asid_o (mmu_sfence_asid), .mmu_sfence_all_o (mmu_sfence_all),
      .mmu_satp_wr_o (mmu_satp_wr)
  );

  int n_flush, n_fi, n_sf;
  always_ff @(posedge clk) begin
    if (rst_n) begin
      if (flush_valid)     n_flush <= n_flush + 1;
      if (fe_fence_i_flush) n_fi <= n_fi + 1;
      if (mmu_sfence_valid) n_sf <= n_sf + 1;
    end
  end

  task automatic zero_src();
    exc_valid = 1'b0; intr_valid = 1'b0; xret_valid = 1'b0; csr_flush_valid = 1'b0;
    sfence_valid = 1'b0; fence_i_valid = 1'b0; br_misp_valid = 1'b0;
    csr_flush_satp = 1'b0; sfence_all = 1'b0;
    dbg_valid = 1'b0;
  endtask

  task automatic drive_defaults();
    zero_src();
    sfence_ready = 1'b1;
    exc_tag = 8'h11; exc_br_id = 2'd1; exc_pc = 39'h8000_1000;
    intr_tag = 8'h22; intr_pc = 39'h8000_2000;
    xret_tag = 8'h33; xret_br_id = 2'd0; xret_pc = 39'h8000_3000;
    csr_flush_tag = 8'h44; csr_flush_pc = 39'h8000_4000;
    sfence_tag = 8'h55; sfence_va = 39'h0abc_0000; sfence_asid = 16'h0011;
    sfence_pc = 39'h8000_5000;
    fence_i_tag = 8'h66; fence_i_pc = 39'h8000_1770;
    br_misp_tag = 8'h77; br_misp_br_id = 2'd2; br_misp_pc = 39'h8000_6000;
    br_misp_way = 3'd3;
    dbg_tag = 8'h88; dbg_pc = 39'h1f00_0000;
  endtask

  // 单源脉冲：断言 → 打拍 → 检查 → 撤源 → 检查脉宽 1
  int c0, c1;

  initial begin
    drive_defaults();
    repeat (3) @(negedge clk);
    rst_n = 1'b1;
    step();
    chk(flush_valid === 1'b0 && fe_fence_i_flush === 1'b0 && mmu_sfence_valid === 1'b0,
        "reset: idle");

    // =====================================================================
    // 1) exception
    // =====================================================================
    c0 = n_flush;
    exc_valid = 1'b1;
    step();
    chk(flush_valid === 1'b1, "exc: broadcast");
    chk(flush_kind === 2'b10, "exc: kind full");
    chk(flush_tag === 8'h11 && flush_br_id === 2'd1, "exc: tag/br_id");
    chk(flush_src === SRC_EXC, "exc: src");
    chk(w1_ack === 1'b1, "exc: w1 ack");
    chk(redirect_valid === 1'b1 && redirect_pc === 39'h8000_1000, "exc: redirect");
    chk(fe_redirect_valid === 1'b0, "exc: not mispredict redirect");
    chk(fe_trap_redirect_valid === 1'b1 && fe_trap_redirect_pc === 39'h8000_1000,
        "exc: fe trap redirect");
    chk(ren_flush_valid === 1'b1 && ren_flush_kind === 2'b10, "exc: rename flush");
    chk(ren_flush_ext_valid === 1'b1 && ren_br_resolve_valid === 1'b0, "exc: rename ext");
    chk(issue_flush_valid === 1'b1 && issue_redirect_valid === 1'b1, "exc: issue");
    chk(exec_flush === 1'b1 && lsu_flush_valid === 1'b1, "exc: exec/lsu");
    chk(issue_flush_tag === 8'h11 && exec_flush_tag === 8'h11 && lsu_flush_tag === 8'h11,
        "exc: tags");
    chk(bpu_trap_flush === 1'b1 && bpu_restore_valid === 1'b0, "exc: bpu trap");
    chk(bpu_satp_wr === 1'b0 && mmu_satp_wr === 1'b0, "exc: no satp");
    zero_src();
    step();
    chk(flush_valid === 1'b0, "exc: pulse width 1");
    chk(n_flush - c0 == 1, "exc: one broadcast");

    // =====================================================================
    // 1b) 调试重定向（最高优先；扇出与 intr 同形）
    //     core_top 的 halt/resume：全截断 + fe_trap_redirect 到 dpc + bpu_trap_flush，
    //     且**压过**同拍的异常/中断源（被清掉的项在 resume 后重放，例外不丢）。
    // =====================================================================
    c0 = n_flush;
    dbg_valid = 1'b1; exc_valid = 1'b1; intr_valid = 1'b1; br_misp_valid = 1'b1;
    step();
    chk(flush_valid === 1'b1, "dbg: broadcast");
    chk(flush_kind === 2'b10 && flush_src === SRC_INTR, "dbg: kind/src");
    chk(flush_tag === 8'h88 && redirect_pc === 39'h1f00_0000, "dbg: tag/pc");
    chk(w1_ack === 1'b1, "dbg: w1 ack");
    chk(fe_trap_redirect_valid === 1'b1 && fe_trap_redirect_pc === 39'h1f00_0000,
        "dbg: fe trap redirect");
    chk(fe_redirect_valid === 1'b0 && ren_br_resolve_valid === 1'b0,
        "dbg: no mispredict fanout");
    chk(ren_flush_ext_valid === 1'b1 && issue_flush_valid === 1'b1 &&
        exec_flush === 1'b1 && lsu_flush_valid === 1'b1, "dbg: full squash fanout");
    chk(bpu_trap_flush === 1'b1 && bpu_restore_valid === 1'b0, "dbg: bpu trap flush");
    zero_src(); step();
    chk(n_flush - c0 == 1, "dbg: one broadcast");
    chk(flush_valid === 1'b0, "dbg: pulse width 1");

    // =====================================================================
    // 2) interrupt
    // =====================================================================
    c0 = n_flush;
    intr_valid = 1'b1;
    step();
    chk(flush_valid === 1'b1 && flush_src === SRC_INTR && flush_kind === 2'b10, "intr: broadcast");
    chk(flush_tag === 8'h22 && redirect_pc === 39'h8000_2000, "intr: tag/pc");
    chk(bpu_trap_flush === 1'b1 && fe_trap_redirect_valid === 1'b1, "intr: trap flush");
    zero_src(); step();
    chk(n_flush - c0 == 1, "intr: one broadcast");

    // =====================================================================
    // 3) mret/sret
    // =====================================================================
    xret_valid = 1'b1;
    step();
    chk(flush_valid === 1'b1 && flush_src === SRC_XRET && flush_kind === 2'b10, "xret: broadcast");
    chk(redirect_pc === 39'h8000_3000 && flush_tag === 8'h33, "xret: redirect pc");
    chk(fe_trap_redirect_valid === 1'b1, "xret: fetch restart");
    // xret 的 BPU 扇出：回滚到该 xret 的 checkpoint（br_id=0），并同拍 squash 在飞样本
    // （BPU 契约：restore 回滚历史 + trap_flush 杀掉年轻训练项；xret 后无 SUQ 程序序）
    chk(bpu_restore_valid === 1'b1 && bpu_restore_br_id === xret_br_id,
        "xret: bpu restore with xret checkpoint id");
    chk(bpu_trap_flush === 1'b1, "xret: bpu squash in-flight samples");
    chk(ren_flush_ext_valid === 1'b1 && ren_br_resolve_valid === 1'b0,
        "xret: rename frees checkpoints (ext flush, not branch resolve)");
    zero_src(); step();
    chk(bpu_restore_valid === 1'b0, "xret: bpu restore pulse width 1");

    // =====================================================================
    // 4) CSR 强制重取（satp）
    // =====================================================================
    csr_flush_valid = 1'b1; csr_flush_satp = 1'b1;
    step();
    chk(flush_valid === 1'b1 && flush_src === SRC_CSR, "csr: broadcast");
    chk(redirect_pc === 39'h8000_4000, "csr: refetch pc");
    chk(bpu_satp_wr === 1'b1 && mmu_satp_wr === 1'b1, "csr: satp invalidate");
    zero_src(); step();
    chk(bpu_satp_wr === 1'b0 && mmu_satp_wr === 1'b0, "csr: satp pulse 1");

    // =====================================================================
    // 5) branch mispredict
    // =====================================================================
    c0 = n_flush;
    br_misp_valid = 1'b1;
    step();
    chk(flush_valid === 1'b1 && flush_src === SRC_MISP, "misp: broadcast");
    chk(flush_kind === 2'b01, "misp: kind partial");
    chk(flush_tag === 8'h77 && flush_br_id === 2'd2, "misp: tag/br_id");
    chk(fe_redirect_valid === 1'b1 && fe_redirect_pc === 39'h8000_6000, "misp: fe redirect");
    chk(fe_redirect_br_id === 2'd2 && fe_redirect_way === 3'd3, "misp: br_id/way");
    chk(fe_trap_redirect_valid === 1'b0, "misp: not trap redirect");
    chk(ren_br_resolve_valid === 1'b1 && ren_br_mispredict === 1'b1 &&
        ren_flush_ext_valid === 1'b0, "misp: rename restore");
    chk(ren_br_resolve_id === 2'd2 && ren_flush_tag === 8'h77, "misp: rename id/tag");
    chk(bpu_restore_valid === 1'b1 && bpu_restore_br_id === 2'd2, "misp: bpu restore");
    chk(bpu_trap_flush === 1'b0, "misp: no bpu trap");
    chk(w1_ack === 1'b0, "misp: no w1 ack");
    zero_src(); step();
    chk(n_flush - c0 == 1, "misp: one broadcast");

    // =====================================================================
    // 6) fence.i：作为低优先级 W1 flush 源（squash 年轻指令 + 重定向 pc+4），
    //    同时保留 fe/bpu 两条副作用脉冲
    // =====================================================================
    c0 = n_flush;
    fence_i_valid = 1'b1;
    step();
    chk(flush_valid === 1'b1 && flush_src === SRC_FENCEI, "fence.i: flush broadcast");
    chk(flush_kind === 2'b10 && flush_tag === 8'h66, "fence.i: full kind + commit tag");
    chk(redirect_valid === 1'b1 && redirect_pc === 39'h8000_1770, "fence.i: redirect pc+4");
    chk(fe_trap_redirect_valid === 1'b1 && fe_trap_redirect_pc === 39'h8000_1770,
        "fence.i: fetch redirect pc+4");
    chk(ren_flush_valid === 1'b1 && ren_flush_ext_valid === 1'b1 &&
        issue_flush_valid === 1'b1 && exec_flush === 1'b1 && lsu_flush_valid === 1'b1,
        "fence.i: squash younger (ren/issue/exec/lsu)");
    chk(w1_ack === 1'b1, "fence.i: w1 ack");
    chk(fe_fence_i_flush === 1'b1 && bpu_fence_i === 1'b1, "fence.i: fe/bpu pulse");
    chk(bpu_trap_flush === 1'b0 && bpu_restore_valid === 1'b0,
        "fence.i: no bpu trap/restore");
    zero_src(); step();
    chk(fe_fence_i_flush === 1'b0, "fence.i: pulse width 1");
    chk(flush_valid === 1'b0, "fence.i: broadcast width 1");
    chk(n_flush - c0 == 1, "fence.i: one broadcast");

    // =====================================================================
    // 7) sfence.vma + MMU 握手
    // =====================================================================
    sfence_ready = 1'b0;
    sfence_valid = 1'b1; sfence_all = 1'b1;
    step();
    chk(flush_valid === 1'b1 && flush_src === SRC_SFENCE, "sfence: broadcast");
    chk(redirect_pc === 39'h8000_5000 && flush_tag === 8'h55, "sfence: refetch pc");
    chk(mmu_sfence_valid === 1'b1, "sfence: mmu request");
    chk(mmu_sfence_va === 39'h0abc_0000 && mmu_sfence_asid === 16'h0011, "sfence: va/asid");
    chk(mmu_sfence_all === 1'b1, "sfence: all flag");
    zero_src(); step();
    chk(flush_valid === 1'b0, "sfence: broadcast 1 cycle");
    chk(mmu_sfence_valid === 1'b1, "sfence: mmu holds until ready");
    step();
    chk(mmu_sfence_valid === 1'b1, "sfence: still holding");
    sfence_ready = 1'b1;
    step();
    chk(mmu_sfence_valid === 1'b0, "sfence: released on ready");

    // =====================================================================
    // 8) 优先级矩阵：同拍多源只发最高优先
    // =====================================================================
    // 8a exc + intr + misp → exc
    sfence_ready = 1'b1;
    exc_valid = 1'b1; intr_valid = 1'b1; br_misp_valid = 1'b1;
    step();
    chk(flush_src === SRC_EXC && flush_kind === 2'b10, "prio: exc > intr/misp");
    zero_src(); step(); step();

    // 8b intr + misp → intr
    intr_valid = 1'b1; br_misp_valid = 1'b1;
    step();
    chk(flush_src === SRC_INTR, "prio: intr > misp");
    zero_src(); step(); step();

    // 8c xret + csr → xret
    xret_valid = 1'b1; csr_flush_valid = 1'b1;
    step();
    chk(flush_src === SRC_XRET, "prio: xret > csr");
    zero_src(); step(); step();

    // 8d csr + sfence → csr
    csr_flush_valid = 1'b1; sfence_valid = 1'b1;
    step();
    chk(flush_src === SRC_CSR, "prio: csr > sfence");
    zero_src(); step(); step();

    // 8e sfence + misp → sfence
    sfence_valid = 1'b1; br_misp_valid = 1'b1;
    step();
    chk(flush_src === SRC_SFENCE, "prio: sfence > misp");
    zero_src(); step(); step();

    // 8f misp + fence.i → **fence.i 胜**（fence 更老：它的截断点必须在分支之前，
    //    否则 fence 与分支之间的旧指令不被清掉）；mispredict 被丢弃（必在截断集合内）
    c0 = n_fi;
    c1 = n_flush;
    br_misp_valid = 1'b1; fence_i_valid = 1'b1;
    step();
    chk(flush_src === SRC_FENCEI, "prio: fence.i > misp");
    chk(fe_trap_redirect_pc === 39'h8000_1770, "prio: fence refetch pc");
    chk(fe_redirect_valid === 1'b0, "prio: misp redirect swallowed");
    chk(fe_fence_i_flush === 1'b1, "prio: fence.i side effect kept");
    zero_src(); step();
    chk(n_fi - c0 == 1, "prio: fence.i pulse once");
    chk(n_flush - c1 == 1, "prio: one broadcast (fence)");
    step();

    // 8g fence.i + exc → exc 胜；fence.i 的脉冲不丢，且它的 flush 进 1 项 pending
    //    在下一拍播出（已提交动作的截断不能丢）
    exc_valid = 1'b1; fence_i_valid = 1'b1;
    c1 = n_flush;
    step();
    chk(flush_src === SRC_EXC, "prio: exc > fence.i");
    chk(fe_fence_i_flush === 1'b1, "prio: fence.i pulse with exc");
    zero_src(); step(); step(); step();
    chk(n_flush - c1 == 2, "prio: fence flush deferred, not dropped");
    step(); step();

    // 8h 全源：exception 胜；fence.i 的 flush 同样在之后播出
    exc_valid = 1'b1; intr_valid = 1'b1; xret_valid = 1'b1; csr_flush_valid = 1'b1;
    sfence_valid = 1'b1; br_misp_valid = 1'b1; fence_i_valid = 1'b1;
    c1 = n_flush;
    step();
    chk(flush_src === SRC_EXC && flush_kind === 2'b10, "prio: all -> exc");
    zero_src(); step(); step(); step();
    chk(n_flush - c1 == 2, "prio: all -> exc + deferred fence");
    step(); step();

    // =====================================================================
    // 9) 广播期间到达的新源被丢弃（更年轻），不产生第二次广播
    // =====================================================================
    c0 = n_flush;
    exc_valid = 1'b1;
    step();                    // broadcast for exc
    chk(flush_valid === 1'b1 && flush_src === SRC_EXC, "drop: first bcast");
    exc_valid = 1'b0;
    br_misp_valid = 1'b1;      // arrives while broadcast active
    step();
    chk(flush_valid === 1'b0, "drop: younger source discarded");
    zero_src(); step();
    chk(n_flush - c0 == 1, "drop: only one broadcast");

    // =====================================================================
    // 10) 连续两次 mispredict（隔拍）各发一次
    // =====================================================================
    c0 = n_flush;
    br_misp_valid = 1'b1;
    step();
    br_misp_valid = 1'b0;
    step();
    chk(n_flush - c0 == 1, "b2b: first");
    br_misp_valid = 1'b1;
    step();
    chk(flush_valid === 1'b1 && flush_src === SRC_MISP, "b2b: second");
    br_misp_valid = 1'b0;
    step();
    chk(n_flush - c0 == 2, "b2b: two broadcasts");

    // =====================================================================
    // 11) 广播占用拍到达的 W1 源延迟播出（已提交动作不得丢）
    // =====================================================================
    c0 = n_flush;
    br_misp_valid = 1'b1;
    step();
    chk(flush_valid === 1'b1 && flush_src === SRC_MISP, "defer: misp bcast");
    br_misp_valid = 1'b0; sfence_valid = 1'b1;   // W1 源在广播拍内到达
    step();
    chk(flush_valid === 1'b0, "defer: no bcast while pending");
    chk(w1_ack === 1'b0, "defer: no w1 ack yet");
    zero_src();
    step();
    chk(flush_valid === 1'b1 && flush_src === SRC_SFENCE, "defer: w1 emitted next cycle");
    chk(w1_ack === 1'b1, "defer: w1 ack on emit");
    step();
    chk(flush_valid === 1'b0, "defer: pulse width 1");
    chk(n_flush - c0 == 2, "defer: exactly two broadcasts");
    step();

    // =====================================================================
    // 12) 背靠背 fence.i（连续两拍）→ 连续两拍脉冲，一条都不丢（M-13）
    // =====================================================================
    c0 = n_fi;
    c1 = n_flush;
    fence_i_valid = 1'b1;
    step();
    chk(fe_fence_i_flush === 1'b1 && bpu_fence_i === 1'b1, "fi b2b: first pulse");
    chk(flush_valid === 1'b1 && flush_src === SRC_FENCEI, "fi b2b: first flush broadcast");
    chk(w1_ack === 1'b1 && ren_flush_valid === 1'b1, "fi b2b: w1 ack + rename flush");
    step();
    chk(fe_fence_i_flush === 1'b1 && bpu_fence_i === 1'b1,
        "fi b2b: second pulse not merged/dropped");
    fence_i_valid = 1'b0;
    step();
    chk(fe_fence_i_flush === 1'b0 && bpu_fence_i === 1'b0, "fi b2b: idle after input low");
    chk(n_fi - c0 == 2, "fi b2b: two independent pulses");
    step();
    chk(n_flush - c1 == 2, "fi b2b: two fence flushes (second deferred, not lost)");
    step();

    // =====================================================================
    // 13) 同拍 W1-trap + E1-mispredict：W1 胜，只有一条广播，扇出完整（M-14）
    // =====================================================================
    c0 = n_flush;
    exc_valid     = 1'b1; exc_tag = 8'hA5; exc_br_id = 2'd0;
    br_misp_valid = 1'b1; br_misp_tag = 8'h5A; br_misp_br_id = 2'd2;
    step();
    chk(flush_valid === 1'b1 && flush_src === SRC_EXC, "co-use: single W1 broadcast");
    chk(flush_kind === 2'b10 && flush_tag === 8'hA5, "co-use: full kind + W1 tag");
    chk(flush_br_id === 2'd0, "co-use: W1 br_id, not mispredict id");
    chk(w1_ack === 1'b1, "co-use: w1 ack");
    // 前端：trap 重定向（FTQ flush / loopbuf disarm），不是部分重定向
    chk(fe_trap_redirect_valid === 1'b1 && fe_redirect_valid === 1'b0,
        "co-use: trap redirect only");
    chk(fe_trap_redirect_pc === 39'h8000_1000, "co-use: trap target pc");
    // rename：整组 checkpoint 回滚（ext），不当作分支 resolve
    chk(ren_flush_valid === 1'b1 && ren_flush_kind === 2'b10, "co-use: rename full flush");
    chk(ren_flush_ext_valid === 1'b1 && ren_br_resolve_valid === 1'b0 &&
        ren_br_mispredict === 1'b0, "co-use: no branch resolve on trap");
    // BPU：只做 trap 历史复位，不做 mispredict 回滚（年轻分支已被截断）
    chk(bpu_trap_flush === 1'b1 && bpu_restore_valid === 1'b0,
        "co-use: bpu trap only");
    // issue/exec/LSU 全部按 W1 tag 清
    chk(issue_flush_valid === 1'b1 && exec_flush === 1'b1 && lsu_flush_valid === 1'b1,
        "co-use: issue/exec/lsu flush");
    chk(issue_flush_tag === 8'hA5 && exec_flush_tag === 8'hA5 && lsu_flush_tag === 8'hA5,
        "co-use: flush tags = W1 tag");
    zero_src(); step();
    chk(flush_valid === 1'b0, "co-use: pulse width 1");
    step();
    chk(n_flush - c0 == 1, "co-use: mispredict swallowed, one broadcast");

    // =====================================================================
    // 14) pending W1 启动的同拍到新的 W1 源：重新装入 pending，不得丢（M-14）
    // =====================================================================
    c0 = n_flush;
    br_misp_valid = 1'b1;
    step();
    chk(flush_valid === 1'b1 && flush_src === SRC_MISP, "reload: misp broadcast");
    zero_src(); sfence_valid = 1'b1;      // 广播拍内到达的 W1 → pending
    step();
    chk(flush_valid === 1'b0, "reload: pending waits");
    zero_src(); exc_valid = 1'b1;         // pending 启动的同拍再来一条 W1
    step();
    chk(flush_valid === 1'b1 && flush_src === SRC_SFENCE, "reload: pending sfence emitted");
    chk(w1_ack === 1'b1, "reload: pending sfence ack");
    zero_src();
    step();
    chk(flush_valid === 1'b0, "reload: idle cycle between broadcasts");
    step();
    chk(flush_valid === 1'b1 && flush_src === SRC_EXC, "reload: re-loaded exc emitted");
    chk(w1_ack === 1'b1, "reload: exc ack");
    zero_src(); step();
    chk(flush_valid === 1'b0, "reload: last pulse width 1");
    chk(n_flush - c0 == 3, "reload: three broadcasts, none dropped");

    $display("PASS %0d, FAIL %0d", checks, errors);
    if (errors == 0) $display("RESULT: PASS"); else $display("RESULT: FAIL");
    $finish;
  end

  initial begin
    #200000;
    $display("TIMEOUT");
    $display("PASS %0d, FAIL %0d", checks, errors + 1);
    $finish;
  end

endmodule
