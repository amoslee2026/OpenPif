// openpif_dec_lane.sv — 单 lane 译码（D1 长度/RVC + D2 uop 生成）
//
// 职责
//   把一个指令槽（可能来自 ibuf 或 loop buffer）变成 `uop_t`：
//     - RVC：`inst[1:0]!=2'b11` 时按 `dec_rvc` 展开成规范 32 bit，再按 32 bit 译码；
//     - 立即数/fu/mem/csr/branch/FP 字段全部由 `dec32` 给出，本层只做映射与
//       前端提示（`pred_i`）合并；执行期操作选择子（alu_op/alu_b_sel/br_op/
//       mdu_op/fp_op/fp_fmt/dst_fmt）同样原样搬运，rename/dispatch/issue 全程
//       透传，不允许下游按 `inst` 重新译码；
//     - 非法编码 → `exc_valid=1, exc_cause=EXC_ILLEGAL, exc_tval=inst`（不静默 NOP）。
//
// 端口口径
//   - `len_i`/`rvc_i` 来自 `openpif_dec_ilen`（`D1` 的唯一权威来源，2 bit 编码：
//     2'd2 = 2 B，2'd0 = 4 B）。本 lane **不再**自己按 `inst[1:0]` 判长/判 RVC：
//     D1 是长度译码的单一事实源（frontend.md §7），`rvc_i` 直接选择 `dec_rvc`
//     展开还是按 32 bit 原样译码。`len_i` 直传 `uop_t.len`。
//   - `pred_i` = 上游预译码提示 {is_branch,is_jalr,is_call,is_ret,is_csr,is_fence_i}
//     （openpif_ibuf 的 wr_pred/rd_pred 格式）。译码以指令编码为准，提示只做两件事：
//       1. `is_call/is_ret` 的补充判定（RAS 动作需与 BPU 训练口径一致）；
//       2. `pred_mismatch_o`：提示与编码不一致（供 PMU/断言定位上游预译码 bug）。
//   - `exc_valid_i/exc_cause_i`：取指异常（ITLB/取指访问故障）。此时 `inst_i` 不可信，
//     优先级**高于**编码非法：输出 uop 只带 valid/pc/inst/rvc/len/uop_cnt/ftq_id 与
//     `exc_valid=1`、`exc_cause=exc_cause_i`、`exc_tval=pc_i`（取指异常的 tval 是出错
//     取指 PC，不是指令编码），功能字段全 0（fu=FU_NOP），任何执行单元都不会看到副作用。
//     `pred_mismatch_o` 在此 lane 上强制 0（提示也无从校验）。
//     `pred_mismatch_o` 在良构输入上恒 0；C.ADDIW 在 RV64 下会被 32 bit 预译码的
//     “C.JAL 分支”误判，因此 is_call 提示只在 JAL/JALR 家族生效。
//
// @spec-ref spec/design/microarch/frontend.md §7（D1/D2）
// @spec-ref spec/design/microarch/interface.md §4（uop_t）
// @spec-ref spec/design/microarch/bpu.md §7（btype/预译码）

module openpif_dec_lane
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_decode_pkg::*;
(
    input  logic                valid_i,
    input  logic [VA_W-1:0]     pc_i,
    input  logic [31:0]         inst_i,
    input  logic [1:0]          len_i,     // D1 权威长度（openpif_dec_ilen）
    input  logic                rvc_i,     // D1 RVC 判定（openpif_dec_ilen）
    input  logic [1:0]          uop_cnt_i,
    input  logic [FTQ_ID_W-1:0]          ftq_id_i,
    input  logic [5:0]          pred_i,
    // I-18：本组 F1 预测（该 lane 就是预测 taken 的分支时 pred_taken=1，
    // 目标 2 B 粒度）；其余 lane pred_taken=0、pred_target 无意义（取 0）。
    input  logic                pred_taken_i,
    input  logic [VA_W-1:0]     pred_target_i,
    // 取指异常（ITLB/取指访问故障）：inst_i 此时不可信，优先级高于编码非法。
    input  logic                exc_valid_i,
    input  logic [4:0]          exc_cause_i,
    // I-230：取指异常的 mtval 相对 mepc 的 +2 标志（跨行 32 bit 指令的高半 parcel
    //   被拒 ⇒ mepc = 低半 pc、mtval = 失败 parcel）。其余取指异常恒 0。
    input  logic                exc_p2_i,
    // 厂商门控（I-130）：MXSTATUS.CUSTISAEE / COPINSTEE，pure-comb 静态位
    input  logic                cust_isa_ee_i,
    input  logic                copin_ste_ee_i,
    // fcsr.frm（I-150）：rm=DYN 的 FP 指令按它判保留舍入模式
    input  logic [2:0]          frm_i,
    output logic                pred_mismatch_o,
    output uop_t                uop_o
);

  dec_rvc_t  rv;
  dec_info_t inf;
  logic [31:0] work_inst;
  logic        is_rvc;
  logic        legal;
  logic        is_jump_fam;
  logic        is_ret_v;
  logic        enc_branch, enc_jalr, enc_csr, enc_fence_i;

  // ---- D1：RVC 判定与展开 ------------------------------------------------
  // 判定由 `openpif_dec_ilen` 给出（单一事实源）；本 lane 只做展开。
  assign is_rvc    = rvc_i;
  assign rv        = dec_rvc(inst_i[15:0]);
  // 保留 RVC 编码送全 0 字给 dec32（opcode 0 = 非法），避免展开残留产生假语义。
  assign work_inst = (!is_rvc)              ? inst_i :
                     (is_rvc && !rv.ok)     ? 32'h0000_0000 : rv.w;

  // ---- D2：译码 ----------------------------------------------------------
  // 门控位与 frm 显式传参（生产路径禁止依赖 dec32 的默认值，I-130/I-150）。
  assign inf   = dec32(work_inst, cust_isa_ee_i, copin_ste_ee_i, frm_i);
  assign legal = inf.legal && (is_rvc ? rv.ok : 1'b1);

  assign is_jump_fam = (work_inst[6:0] == 7'h6f) || (work_inst[6:0] == 7'h67);
  assign enc_branch  = inf.is_branch;
  assign enc_jalr    = (work_inst[6:0] == 7'h67);
  assign enc_csr     = (work_inst[6:0] == 7'h73) && (work_inst[14:12] != 3'b000);
  assign enc_fence_i = (work_inst[6:0] == 7'h0f) && (work_inst[14:12] == 3'b001);

  // ret 提示只在间接跳转家族上生效（与预译码的 C.JR/JALR 口径一致）。
  assign is_ret_v = inf.is_ret || (pred_i[2] && inf.is_indirect && legal);

  always_comb begin
    uop_o = '0;
    uop_o.valid   = valid_i;
    uop_o.pc      = pc_i;
    uop_o.inst    = inst_i;
    uop_o.rvc     = is_rvc;
    uop_o.len     = len_i;
    uop_o.uop_idx = 2'd0;                       // 多 uop 拆分由 rename/dispatch 完成
    uop_o.uop_cnt = (uop_cnt_i == 2'd0) ? 2'd1 : uop_cnt_i;

    if (exc_valid_i) begin
      // 取指异常优先级最高（高于译码得到的“非法”）：此时 inst_i 不可信，不参与
      // 译码。功能字段全部保持 0，任何执行单元都不会看到副作用。
      uop_o.fu        = FU_NOP;
      uop_o.exc_valid = valid_i;
      uop_o.exc_cause = exc_cause_e'(exc_cause_i);
      // 取指异常：tval = 出错取指 PC；I-230 的跨行高半情形 tval = 该 PC + 2
      //   （失败的 2 B parcel 在下一行/页，与 Sail `exception_context(e, PC+2)` 同口径）。
      uop_o.exc_tval  = exc_p2_i ? (pc_i + VA_W'(2)) : pc_i;
    end else begin
      uop_o.fu      = inf.fu;
      uop_o.imm     = inf.imm;
      uop_o.alu_op    = inf.alu_op;
      uop_o.alu_b_sel = inf.alu_b_sel;
      uop_o.br_op     = inf.br_op;
      uop_o.mdu_op    = inf.mdu_op;
      uop_o.fp_op     = inf.fp_op;
      uop_o.fp_fmt    = inf.fp_fmt;
      uop_o.dst_fmt   = inf.dst_fmt;
      // FP 请求旁带（I-10）：原样搬运，rename/dispatch/IQ 全程透传。
      uop_o.fp_cmp_sel    = inf.fp_cmp_sel;
      uop_o.fp_int_signed = inf.fp_int_signed;
      uop_o.fp_int_w      = inf.fp_int_w;
      uop_o.fp_neg_prod   = inf.fp_neg_prod;
      uop_o.fp_neg_add    = inf.fp_neg_add;

      // src_preg[4:0] 在 D2 = 架构源寄存器号（rename 用低 5 bit 直读 RAT：
      // openpif_rename.sv 的 src_arch[l][0/1]），物理号由 rename 回填。
      // src_preg[2] 承载 FMA 的第三个源 rs3（inst[31:27]）：decode 只填架构号，
      // rename 侧按 `src_is_fp()` 逐源换名（`src_preg[2]`→物理号、`src_ready[2]`
      // 取 fp 记分板）；非 FMA 固定 0 / ready=1。RAT_FP 外部读口 12→18（I-10）。
      uop_o.src_preg[0][4:0] = inf.rs1;
      uop_o.src_preg[1][4:0] = inf.rs2;
      uop_o.src_preg[2][4:0] = inf.rs3;
      // I-129/I-132：MAC/CMOV 的 `rd` 旧值是整数第三源（`src_preg[2]` 架构号 = rd，
      // rename 换成 rd 的旧物理号）。非这类指令恒 0（FMA 的 rs3 走同字段的 fp 域）。
      uop_o.uses_src2   = inf.uses_src2;
      uop_o.dst_arch[0] = inf.has_rd ? inf.rd : 5'd0;
      // I-110：第二整数目的（`th.ldd` 的 rd2）。其余指令 `has_rd2=0` ⇒ dst_arch[1]=0，
      // 于是 rename 的"第二目的"通路对普通指令**恒不启用**（dst_preg[1] 恒 0）。
      uop_o.dst_arch[1] = inf.has_rd2 ? inf.rd2 : 5'd0;
      uop_o.dst_arch[2] = 5'd0;

      uop_o.pred_taken   = valid_i && pred_taken_i;
    uop_o.pred_target  = (valid_i && pred_taken_i) ? pred_target_i : '0;
      // LOAD-FP/STORE-FP 只由 opcode 判型（与 LSU 的 `u_is_fp` 同口径，I-10c）：
      // 宽度/格式区分不了 flw vs lw（mem_size 相同），必须在 decode 打标。
      // I-66：判据是**展开后**的 `work_inst`，不是 `inst_i`。`uop.inst` 保留原文，
      //   RVC 的 c.fld/c.fsd 在 `inst_i[6:0]` 里是 16 bit 编码 ⇒ 旧写法把它当整数
      //   访存（结果写 int PRF / store 数据取 int PRF），而 `dec32(work_inst)` 已经
      //   给出 07/27 的 FLD/FSD 语义。
      // I-131：FMemIdx（`th.flrw/flrd/flurw/flurd` / `fsrw/fsrd/fsurw/fsurd`）在
      //   custom-0（0x0b）里、funct3 = 110(load)/111(store)，目的/数据源是 FPR ⇒
      //   必须与 FLW/FLD 打同一个标记（LSU 靠它选 FP 写回域 / FP store 数据口）。
      uop_o.is_fp        = ((work_inst[6:0] == 7'h07) || (work_inst[6:0] == 7'h27)) &&
                           !inf.is_vec ||
                           ((work_inst[6:0] == 7'h0b) &&
                            ((work_inst[14:12] == 3'b110) || (work_inst[14:12] == 3'b111)));
      uop_o.is_load      = inf.is_load;
      uop_o.is_store     = inf.is_store;
      uop_o.mem_size     = inf.mem_size;
      uop_o.mem_unsigned = inf.mem_unsigned;
      uop_o.amo_op       = inf.amo_op;
      uop_o.amo_aq       = inf.amo_aq;
      uop_o.amo_rl       = inf.amo_rl;

      uop_o.csr_addr = inf.csr_addr;
      uop_o.csr_op   = inf.csr_op;

      uop_o.is_branch   = inf.is_branch || (pred_i[5] && legal);
      uop_o.is_indirect = inf.is_indirect;
      uop_o.is_call     = inf.is_call || (pred_i[3] && is_jump_fam && legal);
      uop_o.is_ret      = is_ret_v;
      uop_o.btype       = is_ret_v ? BT_RET : inf.btype;
      uop_o.ftq_id      = ftq_id_i;
      // br_mask 由 BPU 的 F3 掩码在 ibuf 侧随指令携带（bpu.md §8）；本层没有该
      // 端口，留 0 并由 fetch/ibuf 在入口处覆盖（见 module 头 §缺失字段）。

      uop_o.serializing = inf.serializing;
      uop_o.exc_valid   = valid_i && !legal;
      uop_o.exc_cause   = EXC_ILLEGAL;            // exc_valid=0 时该值无意义
      uop_o.exc_tval    = {{(VA_W-32){1'b0}}, inst_i};

      uop_o.fp_rm     = inf.fp_rm;
      uop_o.is_wfi    = inf.is_wfi;
      uop_o.is_ebreak = inf.is_ebreak;
      uop_o.is_dret   = inf.is_dret;

      uop_o.fence_pred = inf.fence_pred;
      uop_o.fence_succ = inf.fence_succ;
      uop_o.fence_tso  = inf.fence_tso;
      uop_o.fence_i    = inf.fence_i;
      uop_o.cbo_op     = inf.cbo_op;
      uop_o.is_cmo     = inf.is_cmo;

      uop_o.lat_class = inf.lat_class;
      uop_o.pred_lat  = inf.pred_lat;

      // rename/dispatch 填充的字段：显式置 0（避免 X 传播到 RAT/ROB）。
      uop_o.src_ready  = 3'd0;
      uop_o.src_ld     = 3'd0;   // 生产者类型由 rename 的 load 位图填
      uop_o.dst_preg   = '0;
      uop_o.rob_tag    = '0;
      uop_o.br_id      = '0;
      uop_o.br_mask    = 16'd0;
      uop_o.iq_part    = 2'd0;
      uop_o.replay_pri = 2'd0;
      uop_o.is_vec     = inf.is_vec;   // S2：数据类向量（fu=FU_VEC、第 9 口）
      uop_o.is_vset    = inf.is_vset;  // RVV 1.0 P1：vset 族标记（见 types_pkg）
      uop_o.vec_ctl    = '0;
    end
  end

  // ---- 预译码提示一致性（良构输入恒 0）-----------------------------------
  assign pred_mismatch_o = valid_i && !exc_valid_i && legal &&
                           ((pred_i[5] ^ enc_branch) |
                            (pred_i[4] ^ enc_jalr)   |
                            (pred_i[1] ^ enc_csr)    |
                            (pred_i[0] ^ enc_fence_i));


endmodule
