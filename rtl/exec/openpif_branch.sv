// openpif_branch.sv — 分支条件评估与目标计算（E1，2 条/拍）
//
// 职责
//   每个 lane 独立完成：条件分支比较（BEQ/BNE/BLT/BGE/BLTU/BGEU）、跳转目标
//   加法（JAL：pc+imm；JALR：rs1+imm 且清 bit0）、与 BPU 预测的比较
//   （`br_misp`），并输出 `br_id`/`rob_tag` 供最老仲裁与 RAT checkpoint 恢复。
//   IALIGN=16（支持 C 扩展）下 JALR 只清 bit0，bit1 不产生异常：目标 bit1=1 是
//   合法的 2 字节对齐地址（misalign 异常仅在 IALIGN=32 时成立，见 RISC-V 特权
//   ISA §3.1.6.1；本核 ENABLE_ZC 之外 decode 侧始终支持 RVC，misa.C=1）。
//
// 时钟 / 复位
//   纯组合模块，无时钟、无复位、无内部状态；`o_*` 在 E1 拍内有效，`br_misp`
//   经 `exec_top` 的最老仲裁后直接驱动重定向（距离 0，backend.md §7）。
//
// 关键不变量
//   - `taken` 已含 valid：`valid=0` 的 lane 恒不 taken、不 mispredict。
//   - 条件分支目标 = pc + imm（B 型偏移，imm 由前端符号扩展到 64 位）；
//     JAL 同式；JALR 目标 = (rs1 + imm)[VA_W-1:1] 拼接 0。
//   - **pc 必须符号扩展**到 64 位再与 imm 相加（I-206）：高半区 canonical VA
//     （va[VA_W-1]=1）的 pc+imm 只有符号扩展才得到正确的 64 位和；零扩展会把
//     跨 2^(VA_W-1) 的合法目标算错，也会把非 canonical 目标误判成 canonical。
//   - **Sv39 canonical 判定只在这里做一次**（`tgt64` 是全核唯一还保留 64 位目标的
//     地方，VA_W 位通路之后再也看不到 va[63:VA_W]）。va[63:VA_W] ≠ 全 va[VA_W-1]
//     ⇒ 非 canonical ⇒ `EXC_INST_PAGE_FAULT`（cause=12），tval = 出错目标地址；
//     且**异常优先**：该 lane 本拍不再产生 mispredict 重定向（去截断地址只会跑
//     错路径，trap 由 ROB 在退休时精确触发）。门控必须用 `tgt_fault` 而不是
//     `canon_ok` —— 未 taken 且被预测 taken 的分支仍须按 fall-through 改道。
//   - mispredict = valid && op != BR_NONE && !tgt_fault && (taken != pred_taken ||
//     (taken && target != pred_target))；未 taken 时预测目标不参与比较。
//   - 分支错误**只走 flush，不走 replay**（backend.md §7）。
//
// @spec-ref spec/design/microarch/backend.md §5.2（`ex_branch` 条件 + 目标加法，同拍 br_misp/br_id/target）
// @spec-ref spec/design/microarch/backend.md §7（乱序解析 + 单点重定向，只按最老 br_rob_tag）
// @spec-ref RISC-V 特权 ISA §4.3.2（Sv39：非 canonical VA ⇒ 取指 page fault，mtval=该 VA）
// @spec-invariant `br_id` 是 checkpoint 标签（BR_ID_W=2，4 个 checkpoint），
//   与 `rob_tag` 一起输出；重定向选择在 `exec_top` 做，不在本模块做。
// @agent-caution `pred_target_i` 必须在同一拍有效（F1 快预测），否则 JALR 的
//   目标比较会把所有间接跳转判成 mispredict；若 BPU 改为晚一拍给目标，本模块
//   需要同步改接口而不是加缓冲（会把距离 0 变成 1）。

module openpif_branch import openpif_params_pkg::*, openpif_types_pkg::*,
    openpif_exec_pkg::*; (
    input  logic [1:0]              valid_i,
    input  br_op_e [1:0]            op_i,
    input  logic [1:0][63:0]        a_i,        // rs1
    input  logic [1:0][63:0]        b_i,        // rs2
    input  logic [1:0][VA_W-1:0]    pc_i,
    input  logic [1:0][63:0]        imm_i,      // 分支/跳转偏移（64 位符号扩展）
    input  logic [1:0]              pred_taken_i,
    input  logic [1:0][VA_W-1:0]    pred_target_i,
    input  logic [1:0][BR_ID_W-1:0] br_id_i,
    input  logic [1:0][ROB_W-1:0]   rob_tag_i,
    // I-221：canonical 判定使能（**全核唯一出处** = core_top 的 `canon_en`：
    //   Sv39 生效 且 当前特权级非 M，与 `openpif_itlb` 的 `translate_en` 同式）。
    //   Bare / M 态下地址就是物理地址，非 canonical 由 PMA/PMP 报 access fault，
    //   本模块不得报 page fault。
    input  logic                    canon_en_i,
    output logic [1:0]              taken_o,
    output logic [1:0][VA_W-1:0]    target_o,
    output logic [1:0]              misp_o,
    output logic [1:0][BR_ID_W-1:0] br_id_o,
    output logic [1:0][ROB_W-1:0]   rob_tag_o,
    output logic [1:0]              exc_valid_o,
    output exc_cause_e [1:0]        exc_cause_o,
    output logic [1:0][VA_W-1:0]    exc_tval_o,
    // I-206（P3）：非 canonical 目标的**高位** `[63:VA_W]`（25 b）。VA_W 位通路装不下，
    // 但 mtval/stval 必须逐位正确（ACT `Sv_sv39_canonical_*` 逐位比对），故与
    // exc_tval_o 一起走异常包送到 trap。
    output logic [1:0][63-VA_W:0]   exc_tval_hi_o
);

  localparam int LANES = 2;

  logic [LANES-1:0]           cond_v;      // 条件（已含 JAL/JALR 的恒 taken）
  logic [LANES-1:0][63:0]     pcoff_v;     // pc + imm
  logic [LANES-1:0][63:0]     ind_v;       // rs1 + imm
  logic [LANES-1:0][VA_W-1:0] tgt_v;
  // I-206：64 位目标（canonical 判定的唯一依据）与判定结果。
  logic [LANES-1:0][63:0]     tgt64_v;
  logic [LANES-1:0]           canon_ok, tgt_fault;

  always_comb begin
    cond_v        = '0;
    pcoff_v       = '0;
    ind_v         = '0;
    tgt_v         = '0;
    tgt64_v       = '0;
    canon_ok      = '0;
    tgt_fault     = '0;
    taken_o       = '0;
    target_o      = '0;
    misp_o        = '0;
    br_id_o       = '0;
    rob_tag_o     = '0;
    exc_cause_o   = '{default: EXC_NONE};   // enum 清零：显式枚举值（VCS ENUMASSIGN）
    exc_tval_o    = '0;
    exc_valid_o   = '0;
    exc_tval_hi_o = '0;

    for (int l = 0; l < LANES; l++) begin
      // I-206：pc 必须**符号扩展**（不是零扩展）——高半区 canonical VA 的
      // (pc + imm) 才有正确的 64 位和；零扩展会让 0xFFFF_FF80_0000_0000 附近
      // 的 JAL/分支跨 2^39 时算成低半区，把合法目标误判成非 canonical（反之亦然）。
      pcoff_v[l] = {{(64 - VA_W) {pc_i[l][VA_W-1]}}, pc_i[l]} + imm_i[l];
      ind_v[l]   = a_i[l] + imm_i[l];

      unique case (op_i[l])
        BR_BEQ:  cond_v[l] = (a_i[l] == b_i[l]);
        BR_BNE:  cond_v[l] = (a_i[l] != b_i[l]);
        BR_BLT:  cond_v[l] = ($signed(a_i[l]) < $signed(b_i[l]));
        BR_BGE:  cond_v[l] = ($signed(a_i[l]) >= $signed(b_i[l]));
        BR_BLTU: cond_v[l] = (a_i[l] < b_i[l]);
        BR_BGEU: cond_v[l] = (a_i[l] >= b_i[l]);
        BR_JAL:  cond_v[l] = 1'b1;
        BR_JALR: cond_v[l] = 1'b1;
        BR_NONE: cond_v[l] = 1'b0;
      endcase

      // JALR 清 bit0；其余（含 JAL/条件分支）都走 pc+imm。
      tgt_v[l] = (op_i[l] == BR_JALR) ? {ind_v[l][VA_W-1:1], 1'b0}
                                      : pcoff_v[l][VA_W-1:0];

      // ---- I-206：Sv39 canonical 判定（唯一仍有 64 位目标的地方）-------------
      // 规范：va[63:39] 必须与 va[38] 全等，否则该地址非 canonical，
      // 任何访问（含取指）都必须是 page fault。
      tgt64_v[l]  = (op_i[l] == BR_JALR) ? ind_v[l] : pcoff_v[l];
      canon_ok[l] = ~|(tgt64_v[l][63:VA_W] ^ {(64 - VA_W) {tgt64_v[l][VA_W-1]}});
      // 只有「本拍真的会去取这个目标」的 lane 才判：未 taken 的条件分支其
      // target 无意义（不能误伤）；`valid_i[1]` 恒 0（单分支端口）也自然排除。
      // I-221：再与全核唯一的 `canon_en` 相与 —— Bare/M 态下这不是 VA，
      //   非 canonical 由 PMA/PMP 报 access fault（1/5/7），不是 page fault。
      tgt_fault[l] = valid_i[l] && cond_v[l] && canon_en_i && !canon_ok[l];

      taken_o[l]   = valid_i[l] && cond_v[l];
      target_o[l]  = tgt_v[l];
      br_id_o[l]   = br_id_i[l];
      rob_tag_o[l] = rob_tag_i[l];

      // IALIGN=16：JALR 目标准确性由 bit0 清除保证，bit1 不构成异常源。
      // 唯一的异常源是非 canonical 目标（I-206）：tval = 出错的目标地址
      // （JALR 已清 bit0），高位单独随异常包送出。
      exc_valid_o[l]   = tgt_fault[l];
      exc_cause_o[l]   = tgt_fault[l] ? EXC_INST_PAGE_FAULT : EXC_NONE;
      exc_tval_o[l]    = tgt_fault[l] ? tgt_v[l] : '0;
      exc_tval_hi_o[l] = tgt_fault[l] ? tgt64_v[l][63:VA_W] : '0;

      // 变体 A：异常优先。该 lane 一旦投异常就不再产生误预测重定向（重定向到
      // 截断后的 VA 只会去错路径；trap 由 ROB 在退休时精确触发）。
      // 注意门控项必须是 `!tgt_fault` 而不是 `canon_ok`：未 taken 且被预测 taken
      // 的分支仍须按 fall-through 改道，否则会丢掉一次合法重定向。
      misp_o[l] = valid_i[l] && (op_i[l] != BR_NONE) && !tgt_fault[l] &&
                  ((cond_v[l] != pred_taken_i[l]) ||
                   (cond_v[l] && (tgt_v[l] != pred_target_i[l])));
    end
  end

endmodule
