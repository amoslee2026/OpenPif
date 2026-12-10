// openpif_decode.sv — 译码 block 顶层（D1/D2，6 条/拍进、6 uop/拍出）
//
// 职责
//   把 `openpif_fetch_top` 交付的 6 个指令槽（pc/inst/len/uop_cnt/ftq_id/pred）
//   组合译码成 `uop_t[5:0]` 给 R1（rename）：
//     - RVC 展开（全部 C.*，含 C.LUI/C.ADDI16SP/C.JR/C.JALR/C.LDSP/C.SDSP/
//       C.ADDI4SPN/C.FLD/C.FSD/C.FLDSP/C.FSDSP），`rvc/len` 随 uop 输出；
//     - RV64GC + Zba/Zbb/Zbc/Zbs/Zicond/Zfh 全量译码（见 openpif_decode_pkg 的
//       `dec32`；另含 CustBs `rev`/`revw` 与 CustCmo 的串行化空操作，I-101）；
//       LOAD-FP/STORE-FP + OP-FP 的 F/D/Zfh 全格式；
//     - 非法编码 → `exc_valid=1, exc_cause=2, exc_tval=指令编码`；
//     - 取指异常（`dec_exc_valid_i`，ITLB/取指访问故障）优先于编码非法：uop 只带
//       标识与 `exc_cause=dec_exc_cause_i`、`exc_tval=dec_pc_i`（I-230：`dec_exc_p2_i`
//       为 1 时取 `dec_pc_i+2`——跨行 32 bit 指令高半被拒，mepc 与 mtval 不同源），
//       功能字段全 0；
//     - `lat_class/pred_lat` 按 backend.md §6.1 的唤醒类填默认值。
//
// 流水与握手
//   本模块**纯组合**（无 clk/rst）：D1（长度/RVC）与 D2（uop 表/立即数）在同拍
//   完成，`dec_ready_o` 直通 `dec_ready_i`（R1 是否接收）。这满足 frontend.md §10
//   的反压链「R1 不收 → D2 停 → D1 停 → ibuf 读停」：ibuf 读侧与 R1 之间没有
//   额外状态，因此不需要 flush 端口（重定向由 ibuf/ftq 清空吸收）。
//
// 组规则
//   取指组在**预测 taken** 处截断是 fetch 的职责（ibuf 只写入截断后的指令，见
//   frontend.md §7 与 bpu.md §8 的 br_mask 语义）：decode 不重复截断，只原样
//   透传 `dec_valid_i` 的连续前缀，并把每条的 `ftq_id` 原样带到 `uop.ftq_id`。
//
// 缺失字段（uop_t 内本层无法填，均为 0，需下游按契约补）
//   - `br_mask[15:0]`：BPU 的 F3 32 B 半区 taken 掩码，fetch_top 的 dec_* 端口组
//     未携带（只有 6 bit predecode 提示），由 ibuf/BPU 侧覆盖；
//   - `src_preg/dst_preg/src_ready/rob_tag/br_id/iq_part/replay_pri`：rename/
//     dispatch 的分配结果（interface.md §4）；
//   - `is_vec/vec_ctl`：ENABLE_RVV=0（V 编码按非法指令处理）；
//   - `dst_arch[1]`（fflags 目的）恒 0：rename 只消费 dst_arch[0]，FPU 的 fflags
//     经 `wb_pkt_t.fflags` side-band 写入 ROB（backend.md §5.5）。
//   - `uop_cnt/uop_idx`：`uop_cnt` 透传 fetch 预留的信用（AMO/SD=2），`uop_idx`
//     固定 0；拆分由 rename/dispatch 执行（frontend.md §7）。
//
// @spec-ref spec/design/microarch/frontend.md §7（D1/D2）、§10（反压链）
// @spec-ref spec/design/microarch/interface.md §4（uop_t）、§6（D1/D2 预算）
// @spec-ref spec/design/requirements.md §2.2 / §2.2.1（扩展集合）

module openpif_decode
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_decode_pkg::*;
(
    // ---- D1：取指段（每拍 ≤ CORE_WIDTH 条）------------------------------
    input  logic [CORE_WIDTH-1:0]            dec_valid_i,
    input  logic [CORE_WIDTH-1:0][VA_W-1:0]  dec_pc_i,
    input  logic [CORE_WIDTH-1:0][31:0]      dec_inst_i,
    input  logic [CORE_WIDTH-1:0][1:0]       dec_len_i,
    input  logic [CORE_WIDTH-1:0][1:0]       dec_uop_cnt_i,
    input  logic [CORE_WIDTH-1:0][FTQ_ID_W-1:0]       dec_ftq_id_i,
    input  logic [CORE_WIDTH-1:0][5:0]       dec_pred_i,
    // I-18：条目的"本组预测 taken"方向/目标（前端随条目携带，其余 lane 恒 0）
    input  logic [CORE_WIDTH-1:0]            dec_pred_taken_i,
    input  logic [CORE_WIDTH-1:0][VA_W-1:0]  dec_pred_target_i,
    // 取指异常（ITLB/取指访问故障，tval = 出错取指 PC）。逐 lane 有效，
    // 优先级高于编码非法：见 openpif_dec_lane 的端口口径。
    input  logic [CORE_WIDTH-1:0]            dec_exc_valid_i,
    input  logic [CORE_WIDTH-1:0][4:0]       dec_exc_cause_i,
    // I-230：取指异常的 `mtval = pc + 2` 标志（跨行 32 bit 指令的高半 parcel 被拒：
    //   mepc = 低半 pc、mtval = 失败 parcel）。其余取指异常恒 0（`mtval = pc`）。
    input  logic [CORE_WIDTH-1:0]            dec_exc_p2_i,

    // ---- 与 R1 的握手 -----------------------------------------------------
    input  logic                             dec_ready_i,
    output logic                             dec_ready_o,

    // ---- D2：uop 输出 -----------------------------------------------------
    output logic [CORE_WIDTH-1:0]            dec_valid_o,
    output uop_t [CORE_WIDTH-1:0]            dec_uop_o,

    // ---- 预译码提示一致性（PMU/断言用，良构输入恒 0）---------------------
    output logic [CORE_WIDTH-1:0]            dec_pred_mismatch_o,

    // ---- 厂商门控（I-130；静态 CSR 位，非流水信号）-----------------------
    // Cust* 扩展的合法性与 MXSTATUS 的两个使能位直接相关（isa.md §1.3）：
    //   cust_isa_ee = MXSTATUS.CUSTISAEE(bit22)
    //   copin_ste_ee  = MXSTATUS.COPINSTEE(bit24)
    input  logic                             cust_isa_ee_i,
    input  logic                             copin_ste_ee_i,
    // ---- fcsr.frm（I-150；静态 CSR 位）-----------------------------------
    // rm=DYN 的 FP 指令要用它判「保留舍入模式 ⇒ 非法指令」（与 fpu_top.rm_illegal
    // 同口径）。写 frm 的 CSR 在 W1 提交时会触发全截断重取（retire 的
    // `csr_flush_after` 认 fcsr 家族），故更年轻的指令一定拿到新值。
    input  logic [2:0]                       frm_i
);

  // 无内部缓冲：decode 每拍都能接受 fetch 的整组，握手只反映 R1 的反压。
  assign dec_ready_o = dec_ready_i;

  genvar l;
  generate
    for (l = 0; l < CORE_WIDTH; l++) begin : g_lane
      openpif_dec_lane u_lane (
          .valid_i         (dec_valid_i[l]),
          .pc_i            (dec_pc_i[l]),
          .inst_i          (dec_inst_i[l]),
          .len_i           (dec_len_i[l]),
          .uop_cnt_i       (dec_uop_cnt_i[l]),
          .ftq_id_i        (dec_ftq_id_i[l]),
          .pred_i          (dec_pred_i[l]),
          .pred_taken_i    (dec_pred_taken_i[l]),
          .pred_target_i   (dec_pred_target_i[l]),
          .exc_valid_i     (dec_exc_valid_i[l]),
          .exc_cause_i     (dec_exc_cause_i[l]),
          .exc_p2_i        (dec_exc_p2_i[l]),
          .pred_mismatch_o (dec_pred_mismatch_o[l]),
          .cust_isa_ee_i (cust_isa_ee_i),
          .copin_ste_ee_i  (copin_ste_ee_i),
          .frm_i           (frm_i),
          .uop_o           (dec_uop_o[l])
      );
    end
  endgenerate

  // dec_valid_o 是输入的连续前缀透传（fetch 已在预测 taken 处截断）。
  assign dec_valid_o = dec_valid_i;

endmodule
