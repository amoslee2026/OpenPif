// openpif_fpu_top.sv — 标量浮点单元顶层（F/D/Zfh）
//
// 职责
//   把 5 条执行通路与 1 个串行 FDSU 组成 FPU block 边界（backend.md §2 的
//   `P5` / `fw0`）：单 fp 发射口接收 1 条 uop/拍，按操作类分发到
//     add   (3)  FADD/FSUB/FMIN/FMAX/FSGNJ*/CMP/FCLASS/FMV
//     mul   (3)  FMUL
//     fma   (4)  FMADD/FMSUB/FNMSUB/FNMADD
//     cvt   (3/4) FCVT.*（int↔FP、格式互转）
//     fdsu  (8/6/14/29 div, 8/7/15/29 sqrt) FDIV/FSQRT（单条在飞）
//   并按 `wb_pkt_t` 口径给出 fp 写回（fw0）与整数写回（比较/转换走 M1 int WB）、
//   `fflags` 旁带、`mstatus.FS` 脏钩子、非法 `rm` 报告。
//
// 关键不变量
//   - **写口预约**：每条被接收的 uop 在接收拍就预约其完成拍的写回端口
//     （`fp_occ[]`/`int_occ[]`，下标 = 延迟-2）。若目标口已被预约，`req_ready_o`
//     立刻拉低，uop 留在 IQ 等待。这样流水线不需要 valid/ready 反压，延迟恒定。
//   - `fflags` 旁带随写回同拍有效（`fp_wb_fflags_o` / `int_wb_fflags_o`），
//     由 ROB/CSR 在退休边界合并；本层不持有 fflags 状态。
//   - `rm` 解析：`111` 取 `frm_i`；解析后为 101/110（或 `frm` 为 111）视为非法，
//     只报 `illegal_o` 脉冲，不进任何通路、不写回（与「译码期 cause=2」一致）。
//   - FP load/store 数据通路属 LSU：本层只提供 `fp_ld_*`→`fw1` 的写回转接与
//     `fp_st_data_o` 的按格式低位切分，不产生地址、不做对齐。
//   - `fs_dirty_o` 在「有任何 uop 进入执行」时置 1（W1 若需按退休判定，由 CSR
//     用自己的 retire 门控，不改变本层的语义）。
//   - **flush 取消（I-68）**：`flush_i`/`flush_tag_i` 一拍广播，进入每条流水的
//     每个级寄存器，只清掉 `rob_tag` 严格年轻于 `flush_tag_i` 的项；`flush_i`
//     当拍不接受新请求（`req_ready_o=0`），之后新发射的项不受影响（它们的 tag
//     虽然更年轻，但不在 flush 拍的在飞集合里）。FDSU 用 `kill_q` 只压写回、
//     不打断生成核游标（见 openpif_fdsu 的 @agent-caution）。
//
// @spec-ref spec/design/microarch/fpu_vector.md §2.1（`openpif_fpu_top` 端口）
// @spec-ref spec/design/microarch/fpu_vector.md §3.1（延迟表）
// @spec-ref spec/design/microarch/fpu_vector.md §3.3（rm/fflags/非法指令）
// @spec-ref spec/design/microarch/fpu_vector.md §3.5（flush 取消）
// @spec-ref spec/design/microarch/backend.md §2（P5/fw0 写回与 2 个 fp 写口）
// @agent-caution `fp_occ`/`int_occ` 的下标口径是「k+1 拍后完成」，注入与检查
//   必须用同一个下标（延迟-2）。改成「延迟-1」会让两条不同延迟的指令在同拍
//   抢同一个写口，表现为偶发的结果覆盖，仿真难查。

module openpif_fpu_top
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_fpu_pkg::*;
(
    input  logic                  clk_i,
    input  logic                  rst_n_i,

    // ---- redirect 取消（I-68）：按 rob_tag 取消比 flush 点年轻的在飞项 ----
    // 广播只有一拍，但固定延迟流水的 s1..s3 / FDSU 里的项会晚几拍到十几拍才
    // 完成；只在写回当拍用 flush 屏蔽（wb_arb 的 flush_mask）不够 —— 后续拍
    // 的迟到写回会落到已被复用的 preg 上。因此本层把 flush 传进每条流水，
    // 在每个级寄存器上按 tag 清 valid；FDSU 用 kill 标记抵掉完成拍。
    input  logic                  flush_i,
    input  logic [ROB_W-1:0]      flush_tag_i,

    // ---- I2 → FPU：单发射口 ----------------------------------------------
    input  logic                  req_valid_i,
    output logic                  req_ready_o,
    input  fp_req_t               req_i,
    input  logic [2:0]            frm_i,          // fcsr.frm（动态舍入）
    // FXCR.BP16：=1 时 16 bit 操作数/结果按 bfloat16（8/7，bias 127）解释；
    // 只改 fmt==FMT_H 的指令，S/D 逐位不受影响（D-MAS-BE-23 / A-145）。
    // 端口**不带默认值**（DC 的 SV parser 报 VER-721，见
    //   spec/design/rtl_coding_constraints.md）：core_top 接 `csr_fxcr_bp16`、tb_fpu_top
    //   接自己的 `fmt_bf16`；未接线即为错误用法，不得再靠具名默认值掩盖。
    input  logic                  fmt_bf16_i,

    // ---- fp 写回（fw0）---------------------------------------------------
    output logic                  fp_wb_valid_o,
    output logic [FP_PREG_W-1:0]  fp_wb_preg_o,
    output logic [ROB_W-1:0]      fp_wb_rob_o,
    output logic [63:0]           fp_wb_data_o,
    output logic [4:0]            fp_wb_fflags_o,

    // ---- 整数写回（FP→int / 比较 / fclass / fmv.x）------------------------
    output logic                  int_wb_valid_o,
    output logic [63:0]           int_wb_data_o,
    output logic [ROB_W-1:0]      int_wb_rob_o,
    output logic [4:0]            int_wb_fflags_o,
    // 整数目的的物理号（9 b，I-10b）：rename 给这类指令分配**整数** preg，
    // 写回必须落到 int PRF；只有 `int_wb_valid_o` 拍有效。
    output logic [PREG_W-1:0]     int_wb_preg_o,

    // ---- 非法 rm / FS 脏 --------------------------------------------------
    output logic                  illegal_o,
    output logic [ROB_W-1:0]      illegal_rob_o,
    output logic                  fs_dirty_o,

    // ---- FDSU 占用（IQ 用它抑制同 tag 的第二条）--------------------------
    output logic                  fdsu_busy_o,

    // ---- FP load/store 数据通路（LSU 拥有）-------------------------------
    input  logic                  fp_ld_valid_i,
    input  logic [FP_PREG_W-1:0]  fp_ld_preg_i,
    input  logic [ROB_W-1:0]      fp_ld_rob_i,
    input  logic [63:0]           fp_ld_data_i,
    output logic                  fp_wb1_valid_o,
    output logic [FP_PREG_W-1:0]  fp_wb1_preg_o,
    output logic [ROB_W-1:0]      fp_wb1_rob_o,
    output logic [63:0]           fp_wb1_data_o,
    input  logic [63:0]           fp_st_data_i,
    input  fp_fmt_e               fp_st_fmt_i,
    output logic [63:0]           fp_st_data_o
);

  // =======================================================================
  // 操作分类与延迟
  // =======================================================================
  logic       op_is_add, op_is_mul, op_is_fma, op_is_cvt_e, op_is_cvt_l, op_is_fdsu;
  logic       op_is_int;
  logic [5:0] op_lat;   // 6 bit：FP_LAT_MUL_D=35 已超 5 bit（I-241）
  // 有效格式：译码只发 H/S/D，16 bit 的两种解释在这里一次定型（下游只认一个 fmt）
  fp_fmt_e    efmt;

  assign efmt = fp_efmt(req_i.fmt, fmt_bf16_i);

  always_comb begin
    op_is_add   = 1'b0;
    op_is_mul   = 1'b0;
    op_is_fma   = 1'b0;
    op_is_cvt_e = 1'b0;
    op_is_cvt_l = 1'b0;
    op_is_fdsu  = 1'b0;
    op_is_int   = 1'b0;
    op_lat      = 6'(FP_LAT_ADD);

    case (req_i.op)
      FP_ADD, FP_SUB: begin
        op_is_add = 1'b1;
        op_lat    = 6'(FP_LAT_ADD);          // 走完整迭代链（10 步）
      end
      FP_MIN, FP_MAX,
      FP_SGNJ, FP_SGNJN, FP_SGNJX,
      FP_CMP, FP_CLASS, FP_MV_XF, FP_MV_FX: begin
        op_is_add = 1'b1;
        op_lat    = 6'(FP_LAT_ADD_FAST);     // 非算术族：S_HEAD 后第 3 步即写回
        op_is_int = (req_i.op == FP_CMP) || (req_i.op == FP_CLASS) ||
                    (req_i.op == FP_MV_XF);
      end
      FP_MUL: begin
        op_is_mul = 1'b1;
        // 乘法族共享迭代单元：步数随格式（Booth 位数）变，写口预约必须按格式算
        case (efmt)
          FMT_H:   op_lat = 6'(FP_LAT_MUL_H);
          FMT_BF:  op_lat = 6'(FP_LAT_MUL_BF);
          FMT_S:   op_lat = 6'(FP_LAT_MUL_S);
          default: op_lat = 6'(FP_LAT_MUL_D);
        endcase
      end
      FP_FMA, FP_FMA_ACC: begin
        op_is_fma = 1'b1;
        op_lat    = 6'(FP_LAT_FMA);
      end
      FP_CVT_I2F: begin
        op_is_cvt_e = 1'b1;
        op_lat      = 6'(FP_LAT_CVT3);
      end
      FP_CVT_FF: begin
        op_is_cvt_l = 1'b1;
        op_lat      = 6'(FP_LAT_CVT4);
      end
      FP_CVT_F2I: begin
        op_is_cvt_l = 1'b1;
        op_lat      = 6'(FP_LAT_CVT4);
        op_is_int   = 1'b1;
      end
      FP_DIV: begin
        op_is_fdsu = 1'b1;
        case (efmt)
          FMT_H:   op_lat = 6'(FP_FDSU_H);
          FMT_BF:  op_lat = 6'(FP_FDSU_BF);
          FMT_S:   op_lat = 6'(FP_FDSU_S);
          default: op_lat = 6'(FP_FDSU_D);
        endcase
      end
      default: begin   // FP_SQRT
        op_is_fdsu = 1'b1;
        case (efmt)
          FMT_H:   op_lat = 6'(FP_SQRT_LAT_H);
          FMT_BF:  op_lat = 6'(FP_SQRT_LAT_BF);
          FMT_S:   op_lat = 6'(FP_SQRT_LAT_S);
          default: op_lat = 6'(FP_SQRT_LAT_D);
        endcase
      end
    endcase
  end

  // =======================================================================
  // rm 解析与合法性
  // =======================================================================
  logic [2:0] rm_eff;
  logic       rm_illegal;

  always_comb begin
    rm_eff     = (req_i.rm == FP_RM_DYN) ? frm_i : req_i.rm;
    rm_illegal = !fp_rm_legal(rm_eff) || (rm_eff == FP_RM_DYN);
  end

  // =======================================================================
  // 写口预约（见文件头不变量；下标 = 延迟-2）
  // =======================================================================
  logic [63:0] fp_occ, int_occ;   // 64 槽：写口预约下标 = lat-2，lat 上限 63（I-241）
  logic [5:0]  occ_set, occ_chk;
  logic        slot_free, accept, dispatch;

  logic fdsu_free;
  logic add_busy;          // 加法类共享迭代单元（单条在飞，见 openpif_fp_add_pipe）
  logic mul_busy;          // 乘法类共享迭代单元（单条在飞，见 openpif_fp_mul_pipe）
  assign fdsu_free = !fdsu_busy_o;
  // 预约数组在写回侧是「本拍写入、下一拍可见」，故注入下标与检查下标差 1：
  //   注入 = lat-2（写回拍 = accept + lat - 2）
  //   检查 = lat-1（撞车条件 t+L == c+L' 恰好落在检查下标上）
  // @agent-caution 两者都用 lat-2 会漏掉「长延迟在前、短延迟紧跟」的撞车
  //   （FMA 后一拍发 ADD，两条写回同拍），tb_fpu_top 的 t_slot_conflict 覆盖。
  // I-241：lat 常量必须容得下 slot 预约下标（lat-2），否则 6'(...) 会静默截断。
  // 这里在 time 0 对各族常量做上界检查（综合时剔除）。
`ifndef SYNTHESIS
  initial begin
    if (FP_LAT_ADD      > 63) $error("FP_LAT_ADD=%0d exceeds op_lat[5:0] (I-241)", FP_LAT_ADD);
    if (FP_LAT_ADD_FAST > 63) $error("FP_LAT_ADD_FAST=%0d exceeds op_lat[5:0] (I-241)", FP_LAT_ADD_FAST);
    if (FP_LAT_MUL_D    > 63) $error("FP_LAT_MUL_D=%0d exceeds op_lat[5:0] (I-241)", FP_LAT_MUL_D);
    if (FP_LAT_MUL_S    > 63) $error("FP_LAT_MUL_S=%0d exceeds op_lat[5:0] (I-241)", FP_LAT_MUL_S);
    if (FP_LAT_MUL_BF   > 63) $error("FP_LAT_MUL_BF=%0d exceeds op_lat[5:0] (I-241)", FP_LAT_MUL_BF);
    if (FP_LAT_MUL_H    > 63) $error("FP_LAT_MUL_H=%0d exceeds op_lat[5:0] (I-241)", FP_LAT_MUL_H);
    if (FP_LAT_FMA      > 63) $error("FP_LAT_FMA=%0d exceeds op_lat[5:0] (I-241)", FP_LAT_FMA);
    if (FP_FDSU_D       > 63) $error("FP_FDSU_D=%0d exceeds op_lat[5:0] (I-241)", FP_FDSU_D);
    if (FP_SQRT_LAT_H   > 63) $error("FP_SQRT_LAT_H=%0d exceeds op_lat[5:0] (I-241)", FP_SQRT_LAT_H);
    if (FP_SQRT_LAT_BF  > 63) $error("FP_SQRT_LAT_BF=%0d exceeds op_lat[5:0] (I-241)", FP_SQRT_LAT_BF);
    if (FP_SQRT_LAT_S   > 63) $error("FP_SQRT_LAT_S=%0d exceeds op_lat[5:0] (I-241)", FP_SQRT_LAT_S);
    if (FP_SQRT_LAT_D   > 63) $error("FP_SQRT_LAT_D=%0d exceeds op_lat[5:0] (I-241)", FP_SQRT_LAT_D);
  end
`endif
  assign occ_set   = op_lat - 6'd2;
  assign occ_chk   = op_lat - 6'd1;
  assign slot_free = op_is_int ? !int_occ[occ_chk] : !fp_occ[occ_chk];
  assign accept    = req_valid_i && req_ready_o;
  assign dispatch  = accept && !rm_illegal;
  // FDSU 单条在飞：忙时整口反压（迟到的第二条留在 IQ）。
  // I-68：flush 拍不接受任何新项（该拍发射的项可能比 flush 点年轻）。IQ 看到
  //   `issue_flush_valid` 会撤销自己的请求/清除年轻项，故这里拉低 ready 不会
  //   丢指令；flush 之后新发射的项（tag 更年轻但晚于 flush 拍）照常接收。
  assign req_ready_o = slot_free && !(op_is_fdsu && !fdsu_free) &&
                       !(op_is_add && add_busy) && !(op_is_mul && mul_busy) &&
                       !flush_i;

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      fp_occ  <= '0;
      int_occ <= '0;
    end else begin
      fp_occ  <= {1'b0, fp_occ[63:1]};   // 64 槽占用向量整体右移
      int_occ <= {1'b0, int_occ[63:1]};
      if (dispatch) begin
        if (op_is_int) int_occ[occ_set] <= 1'b1;
        else           fp_occ[occ_set]  <= 1'b1;
      end
    end
  end

  assign illegal_o     = accept && rm_illegal;
  assign illegal_rob_o = req_i.rob_tag;
  assign fs_dirty_o    = dispatch;

  // =======================================================================
  // 分发到各通路
  // =======================================================================
  fp_stage_t stage;
  always_comb begin
    stage          = '0;
    stage.op       = req_i.op;
    stage.fmt      = efmt;
    stage.dst_fmt  = fp_efmt(req_i.dst_fmt, fmt_bf16_i);
    stage.cmp_sel  = req_i.cmp_sel;
    stage.int_signed = req_i.int_signed;
    stage.int_w    = req_i.int_w;
    stage.rm_hw    = fp_rm_hw(rm_eff);
    stage.rm_rmm   = (rm_eff == FP_RM_RMM);
    stage.neg_prod = req_i.neg_prod;
    stage.neg_add  = req_i.neg_add;
    stage.src1     = req_i.src1;
    stage.src2     = req_i.src2;
    stage.src3     = req_i.src3;
    stage.dst_preg = req_i.dst_preg;
    stage.rob_tag  = req_i.rob_tag;
  end

  fp_wb_t w_add, w_mul, w_fma, w_cvt_e, w_cvt_l, w_fdsu;

  openpif_fp_add_pipe u_add_pipe (
      .clk_i(clk_i), .rst_n_i(rst_n_i),
      .flush_i(flush_i), .flush_tag_i(flush_tag_i),
      .req_valid_i(dispatch && op_is_add), .req_i(stage), .wb_o(w_add),
      .busy_o(add_busy));

  openpif_fp_mul_pipe u_mul_pipe (
      .clk_i(clk_i), .rst_n_i(rst_n_i),
      .flush_i(flush_i), .flush_tag_i(flush_tag_i),
      .req_valid_i(dispatch && op_is_mul), .req_i(stage), .wb_o(w_mul),
      .busy_o(mul_busy));

  openpif_fp_fma_pipe u_fma_pipe (
      .clk_i(clk_i), .rst_n_i(rst_n_i),
      .flush_i(flush_i), .flush_tag_i(flush_tag_i),
      .req_valid_i(dispatch && op_is_fma), .req_i(stage), .wb_o(w_fma),
      // A-232：th.fma.acc 的累加早唤醒提示 + 第三源物理号（同拍请求携带）。
      .acc_hint_i(req_i.op == FP_FMA_ACC),
      .src3_preg_i(req_i.src3_preg[FP_PREG_W-1:0]));

  openpif_fp_cvt_pipe u_cvt_pipe (
      .clk_i(clk_i), .rst_n_i(rst_n_i),
      .flush_i(flush_i), .flush_tag_i(flush_tag_i),
      .req_valid_i(dispatch && (op_is_cvt_e || op_is_cvt_l)), .req_i(stage),
      .wb_early_o(w_cvt_e), .wb_late_o(w_cvt_l));

  /* verilator lint_off PINCONNECTEMPTY */  // FDSU 的 ready 已由 busy_o 表达
  openpif_fdsu u_fdsu (
      .clk_i(clk_i), .rst_n_i(rst_n_i),
      .flush_i(flush_i), .flush_tag_i(flush_tag_i),
      .req_valid_i(dispatch && op_is_fdsu), .req_ready_o(),
      .req_i(stage), .wb_o(w_fdsu), .busy_o(fdsu_busy_o));
  /* verilator lint_on PINCONNECTEMPTY */

  // =======================================================================
  // 写回汇聚（每个端口同拍至多 1 条，冲突已在接收拍排除）
  // =======================================================================
  /* verilator lint_off UNUSEDSIGNAL */
  // `fp_wb_t` 是 fp/int 两路共用的载体：`dst_preg` 两种目的都用（9 b，见 fpu_pkg），
  // `is_int` 在下面的选择树里已分流，故 fp 路的 `is_int` 位不被使用。
  fp_wb_t fp_sel, int_sel;

  always_comb begin
    fp_sel  = '0;
    int_sel = '0;

    // fp 口优先级：FDSU > cvt(late) > cvt(early) > FMA > MUL > ADD
    if (w_fdsu.valid && !w_fdsu.is_int)       fp_sel = w_fdsu;
    else if (w_cvt_l.valid && !w_cvt_l.is_int) fp_sel = w_cvt_l;
    else if (w_cvt_e.valid && !w_cvt_e.is_int) fp_sel = w_cvt_e;
    else if (w_fma.valid && !w_fma.is_int)     fp_sel = w_fma;
    else if (w_mul.valid && !w_mul.is_int)     fp_sel = w_mul;
    else if (w_add.valid && !w_add.is_int)     fp_sel = w_add;

    // 整数口优先级：cvt(late) > ADD（cmp/fclass/fmv.x）
    if (w_cvt_l.valid && w_cvt_l.is_int)      int_sel = w_cvt_l;
    else if (w_cvt_e.valid && w_cvt_e.is_int) int_sel = w_cvt_e;
    else if (w_add.valid && w_add.is_int)     int_sel = w_add;
  end

  assign fp_wb_valid_o   = fp_sel.valid;
  // fp PRF 只有 8 b 地址（160 项）：高 1 位是整数目的的残留，必须切掉。
  assign fp_wb_preg_o    = fp_sel.dst_preg[FP_PREG_W-1:0];
  assign fp_wb_rob_o     = fp_sel.rob_tag;
  assign fp_wb_data_o    = fp_sel.data;
  assign fp_wb_fflags_o  = fp_sel.fflags;

  assign int_wb_valid_o  = int_sel.valid;
  assign int_wb_data_o   = int_sel.data;
  assign int_wb_rob_o    = int_sel.rob_tag;
  assign int_wb_fflags_o = int_sel.fflags;
  assign int_wb_preg_o   = int_sel.dst_preg;
  /* verilator lint_on UNUSEDSIGNAL */

  // =======================================================================
  // FP load/store 数据通路（LSU 拥有；本层只转接 + 切分）
  // =======================================================================
  assign fp_wb1_valid_o = fp_ld_valid_i;
  assign fp_wb1_preg_o  = fp_ld_preg_i;
  assign fp_wb1_rob_o   = fp_ld_rob_i;
  assign fp_wb1_data_o  = fp_ld_data_i;

  always_comb begin
    case (fp_st_fmt_i)
      FMT_H:   fp_st_data_o = {48'h0, fp_st_data_i[15:0]};
      FMT_BF:  fp_st_data_o = {48'h0, fp_st_data_i[15:0]};   // 存储按容器位宽切分
      FMT_S:   fp_st_data_o = {32'h0, fp_st_data_i[31:0]};
      default: fp_st_data_o = fp_st_data_i;
    endcase
  end

endmodule
