// openpif_vu_exec.sv — 向量执行簇（S2/M4）：发射准入门 + VR 堆 + 记分板 + 执行核
//
// 结构（fpu_vector.md §2.2/§5.2、rvv.md 附录 A-1/A-6）：
//   openpif_vregfile（32×128，4R1W：r0=vs1、r1=vs2、r2=vd 旧值、r3=v0）
//   + openpif_vreg_scoreboard（busy 位：grant 置位、VR 写清除、flush 保存活组）
//   + openpif_vec_top（片序执行核）
//   + 本层胶水：发射拍快照（vtype/vl/vstart 来自 openpif_vec_ctrl）、非法判定
//     （vill / 运算类 vstart≠0 / 置换类 LMUL>1 受限）、更老串行项门、完成项
//     （ROB 第 9 lane，flush 按年龄屏蔽）。
//
// 程序序保证（fpu_vector.md §5.1「向量指令按程序序进入向量单元」）：
//   1) IQ_P_VEC 分区 VEC_ORDER_EN=1：只放行最老有效项（源未就绪时整分区不出队）；
//   2) 本层 ready 门：VU 空闲（单条在飞）&& 读写组 busy 全清 && 无更老未完成串行项
//      （vset/csrw vstart 改 vtype/vl/vstart，年轻向量 uop 不得用旧快照发射）；
//   3) 记分板在 grant 拍置写组 busy，VR 写逐片清除。
//
// @spec-ref spec/design/microarch/fpu_vector.md §5
// @spec-ref spec/design/microarch/rvv.md 附录 A-1/A-2/A-6
module openpif_vu_exec
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_vec_alu_pkg::*;
  import openpif_vec_defs_pkg::*;
  import openpif_vdot_pkg::*;
  import openpif_exec_pkg::*;
  import openpif_fpu_pkg::*;
#(
    parameter int VLEN_P   = VLEN,
    parameter int VREG_N   = VEC_VREG
) (
    input  logic                    clk,
    input  logic                    rst_n,

    // ---- flush（W1/E1 广播；标签语义与 wb_arb 的 flush_mask 同源）----------
    input  logic                    flush_i,
    input  logic [7:0]              flush_tag_i,

    // ---- vec_ctrl 状态快照（发射拍采样；串行项门保证不越过 vset/CSR 写）----
    input  logic                    i_vill,
    input  logic                    i_vta,
    input  logic                    i_vma,
    input  logic [2:0]              i_vsew,
    input  logic [2:0]              i_vlmul,
    input  logic [VEC_VL_W-1:0]     i_vl,
    input  logic [VEC_VSTART_W-1:0] i_vstart,

    // ---- 发射侧（openpif_exec_top 第 9 组中继）----------------------------
    // uop_t 是完整结构，本层只取 imm 打包字段/rob_tag/src_preg/inst：未用位由
    // lint_off 豁免（与 issue_pkg 的 uop_to_iq 同口径，不是遗漏）。
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic                    vu_valid_i,
    input  uop_t                    vu_uop_i,
    input  logic [63:0]             vu_scalar_i,   // .vx 的 PRF[rs1]（exec rp8.s0）
    input  logic [63:0]             vu_scalar2_i,  // strided 的步长 GPR（exec rp8.s1）
    // 外部发射门（core_top 的 ROB-head 判据）：1 = 本拍**不得** grant 本项。
    // 必须并进 `vu_ready_o`（而不是只挡 IQ 的 issue_ready）——grant 判据与 IQ 的
    // pop 判据必须同源，否则 VU 会把一项「读过但不 pop」的 uop 执行两次并永久
    // inflight（2026-12-04 m5_rvv 实测：vle32 在非 head 拍被 grant，IQ 不 pop）。
    input  logic                    vu_hold_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic                    vu_ready_o,

    // ---- S3：向量访存的元素口（→ core_top 的 lsu_vec_intf → LSU 组口）------
    // 与 `openpif_vec_mem` 的元素请求流同名同义：单飞、每拍至多 1 个元素请求，
    // 定序器无 rsp ready 口（受理后必收）。
    output logic                    vmem_elem_valid_o,
    input  logic                    vmem_elem_ready_i,
    output logic                    vmem_elem_we_o,
    output logic [63:0]             vmem_elem_va_o,
    output logic [3:0]              vmem_elem_nbytes_o,
    output logic [63:0]             vmem_elem_wdata_o,
    output logic [7:0]              vmem_elem_idx_o,
    input  logic                    vmem_elem_rsp_valid_i,
    input  logic [63:0]             vmem_elem_rsp_data_i,
    input  logic                    vmem_elem_rsp_fault_i,
    // LSU 给出的真实 fault 归因（cause 13/15/5/7…、tval=元素 VA）；定序器只有
    // 「fault 发生」一位，完成项的异常码取这里的捕获值（见 vmem_cause_q）。
    input  logic [4:0]              vmem_elem_rsp_cause_i,
    input  logic [VA_W-1:0]         vmem_elem_rsp_tval_i,
    // ---- 向量访存的 vstart 回写（完成拍脉冲；成功=0 / fault=元素号）--------
    output logic                    vstart_wr_vld_o,
    output logic [VEC_VSTART_W-1:0] vstart_wr_val_o,
    // ---- fault-only-first 的 vl 截断回写（完成拍脉冲；非 FFO 恒 0）--------
    output logic                    vl_wr_vld_o,
    output logic [VEC_VL_W-1:0]     vl_wr_val_o,
    // ---- 在飞向量访存的程序序屏障（→ IQ_P_MEM 的年龄门）-------------------
    // valid=1 时，比 tag 年轻的标量 mem op 一律不得发射（向量访存不占 SQ/LQ，
    // 标量侧的转发/别名检查看不到它）。
    output logic                    vmem_bar_v_o,
    output logic [7:0]              vmem_bar_tag_o,

    // ---- 更老未完成串行项（ROB 导出）--------------------------------------
    input  logic                    ser_pend_valid_i,
    input  logic [7:0]              ser_pend_tag_i,

    // ---- 完成（ROB lane 8；无 PRF 写、无唤醒广播）--------------------------
    output logic                    wb_valid_o,
    output logic [7:0]              wb_tag_o,
    output logic                    wb_exc_valid_o,
    output logic [4:0]              wb_exc_cause_o,
    output logic [38:0]             wb_exc_tval_o,
    input  logic [1:0]              i_rm_hw,       // fpu_top 同口径已解析 frm（core_top 补接
                                                    //   exec_frm_hw；合并过渡期 2 条 PINMISSING
                                                    //   由 VectorMem 的 core_top 两口消除）
    input  logic                    i_rm_rmm,      // A-227 RMM 位（同上，exec_frm_rmm）
    // ---- FV-09：定点舍入 / 饱和标志 -------------------------------------
    // i_vxrm = vcsr.vxrm（core_top 接 vec_ctrl.o_vxrm），vaadd(u)/vsmul 的舍入来源。
    // o_vxsat = 本条（在飞的）数据类向量指令发生了元素饱和；core_top 在合法完成拍
    //   （vu_wb_valid && !exc && !flush）折入 vec_ctrl 的 vxsat sticky。
    input  logic [1:0]              i_vxrm,
    output logic                    o_vxsat,
    output logic [4:0]              wb_fflags_o,   // S5：vf 的 fflags 累计（随退休合并）

    // ---- mstatus.VS 脏脉冲（VR 写）----------------------------------------
    output logic                    vr_dirty_o
);

  // ---- VR 堆（架构号即物理号）--------------------------------------------
  logic [3:0][4:0]   vrf_rd_addr;
  // vec_top 的读地址中转（S5：vf 片推进时由 u_vec_fp 侧接管，见读口 mux）
  logic [4:0]        vtop_rd_vd, vtop_rd_vs2, vtop_rd_vs1;
  logic              vfp_slice_ack;
  logic [3:0][127:0] vrf_rd_data;
  logic              vrf_wr_en;
  logic [4:0]        vrf_wr_addr;
  logic [127:0]      vrf_wr_data;
  logic [VLEN_P/8-1:0] vrf_wr_mask;

  openpif_vregfile #(
      .VREG_N  (VREG_N),
      .VREG_W  (VLEN_P),
      .RD_PORTS(4),
      .WR_BYTES(VLEN_P / 8)
  ) u_vrf (
      .clk       (clk),
      .i_rd_addr (vrf_rd_addr),
      .o_rd_data (vrf_rd_data),
      .i_wr_en   (vrf_wr_en),
      .i_wr_addr (vrf_wr_addr),
      .i_wr_data (vrf_wr_data),
      .i_wr_mask (vrf_wr_mask)
  );

  // ---- 记分板 ------------------------------------------------------------
  logic [VREG_N-1:0] sb_busy;
  logic              sb_set_vld;
  logic [VREG_N-1:0] sb_set_mask;
  logic              sb_clr_vld;
  logic [VREG_N-1:0] sb_clr_mask;
  logic              sb_flush;
  logic [VREG_N-1:0] sb_keep_mask;

  openpif_vreg_scoreboard #(.VREG_N(VREG_N)) u_sb (
      .clk          (clk),
      .rst_n        (rst_n),
      // S2：只走组掩码口；旧单 idx 口不再使用（它会对 idx=0 无条件多设 bit0，
      // 实测 tb_vu_exec 的 masked merge 被误置 busy[v0] 永久拦住后续发射）。
      .i_set_vld    (1'b0),
      .i_set_idx    (5'd0),
      .i_set_mask   (sb_set_vld ? sb_set_mask : '0),
      .i_clr_vld    (sb_clr_vld),
      .i_clr_mask   (sb_clr_mask),
      .i_flush      (sb_flush),
      .i_keep_vld   (1'b0),
      .i_keep_idx   (5'd0),
      .i_keep_mask  (sb_keep_mask),
      .o_busy       (sb_busy)
  );

  // ---- 发射拍静态字段（imm 打包布局 = types_pkg UOP_VEC_*，唯一出处）------
  logic [4:0] req_vd, req_vs1, req_vs2;
  vec_alu_op_e req_op;
  logic       req_vm, req_vx;
  logic [1:0] req_vdot_op;
  logic [4:0] req_fp_op;
  logic [1:0] req_cmp_sel;
  logic       req_cmp_neg, req_neg_prod, req_neg_add;
  assign req_vd  = vu_uop_i.imm[UOP_VEC_VD_LSB +: 5];
  assign req_op  = vec_alu_op_e'(uop_vec_op6(vu_uop_i.imm));
  assign req_vm  = vu_uop_i.imm[UOP_VEC_VM_BIT];
  assign req_vx  = vu_uop_i.imm[UOP_VEC_VX_BIT];
  assign req_vdot_op = vu_uop_i.imm[UOP_VEC_VDOT_LSB +: 2];
  assign req_fp_op   = vu_uop_i.imm[UOP_VEC_VF_LSB +: 5];
  assign req_cmp_sel = vu_uop_i.imm[UOP_VEC_CMP_LSB +: 2];
  assign req_cmp_neg = vu_uop_i.imm[28];
  assign req_neg_prod = vu_uop_i.imm[26];
  assign req_neg_add  = vu_uop_i.imm[27];
  logic is_vf;
  logic req_int_signed;
  logic [1:0] req_int_w;
  logic req_rm_rtz;
  assign req_int_signed = vu_uop_i.imm[30];
  assign req_int_w      = {1'b0, vu_uop_i.imm[29]};
  assign req_rm_rtz     = vu_uop_i.imm[31];
  assign is_vf = (req_op == OP_VF);
  assign req_vs1 = vu_uop_i.src_preg[2][4:0];   // VR 原始号（rename 跳 RAT）
  assign req_vs2 = vu_uop_i.src_preg[1][4:0];

  // ---- S3：向量访存的静态字段（imm 布局 = types_pkg UOP_VEC_*）------------
  // store 的数据向量 = vs2 槽（decode 把编码的 rs2/vs3 域放这里）；load 无 VR 源。
  logic        is_vmem, req_vmem_store;
  logic [2:0]  req_eew;      // EEW 指数（0=e8..3=e64；与 SEW 独立，RVV §7.3）
  logic [1:0]  req_mop;
  logic [2:0]  req_nf;       // NFIELDS-1（segment，§7.5）
  assign is_vmem        = (req_op == OP_VMEM);
  assign req_vmem_store = vu_uop_i.imm[UOP_VEC_MEM_STORE_BIT];
  assign req_eew        = vu_uop_i.imm[UOP_VEC_EEW_LSB +: 3];
  assign req_mop        = vu_uop_i.imm[UOP_VEC_MOP_LSB +: 2];
  assign req_nf         = vu_uop_i.imm[UOP_VEC_NF_LSB +: 3];

  // ---- S3b：整型归约 `vred*.vs`（OP_VRED + imm[UOP_VEC_RED_SEL_LSB +: 3]）---
  // 语义（RVV 1.0 §11.2）：acc = vs1[0] + Σ_{k∈[vstart,vl), 未被掩码} vs2[k]，
  // 结果（按 SEW 截断）只写 **vd[0]**；其余目的元素按 tail 语义（本切片不写，
  // 读它们的软件与 vta=undisturbed 等价；m5 的两个用例只读元素 0）。
  // 元素串行：每拍读一个 vs2 元素（VR 组按 16 B 抽屉，片号 = k*SEW/8/16），
  // 最后一拍读 vs1[0] 并把和写到 vd 的第 0 个字节起（SEW 字节掩码）。
  logic        is_vred, is_vred_live;
  logic [2:0]  req_red_sel;
  assign is_vred     = (req_op == OP_VRED);
  // 归约算子 = 指令 funct6[2:0]（0 sum/1 and/2 or/3 xor/4 minu/5 min/6 maxu/7 max）
  assign req_red_sel = vu_uop_i.imm[UOP_VEC_RED_SEL_LSB +: 3];

  // ---- b 操作数来源：.vx（GPR）与 .vi（imm5）都走「标量广播」-------------
  // decode 契约（`openpif_decode_pkg::dec_vec_data`）：
  //   · OPIVI（f3=011）置 `UOP_VEC_VI_BIT`：vadd.vi/vrsub.vi/vand.vi/vor.vi/
  //     vxor.vi/vms*.vi/vrgather.vi/vmv.v.i 的 b = imm5（vs1 域不是寄存器号）；
  //   · OPIVV 的 vmerge.vvm（vx=0、vm=0，b = vs1 VR）不置 VI；
  //   · vmv.v.x（vx=1、vm=1，b = GPR）。
  // 旧实现只把 vmv.v.i 认成「OP_MERGE && !vx && vm」，其余 .vi 落到 .vv 通路
  // 读 vs1 域（= imm5，例如 3 ⇒ VR#3），m4_alu/m5 实测值错。req_merge_imm 保留
  // 作 vmv.v.i 的兼容判据（与 VI 位互不冲突）。
  logic req_vi, req_merge_imm, req_b_scalar;
  assign req_vi        = vu_uop_i.imm[UOP_VEC_VI_BIT];
  assign req_merge_imm = (req_op == OP_MERGE) && !req_vx && req_vm;
  assign req_b_scalar  = req_vx || req_vi || req_merge_imm;

  // 标量口径：.vx = PRF 数据；.vi 按操作取符号/零扩展（slide/gather 用下标=零扩）
  // imm5 是 **5 bit 有符号数**（RVV §11.1：先符号扩展到 SEW，再参与运算/比较）。
  // 必须先按 bit4 扩到 64，再按 SEW 截/扩——直接零扩到 64 再按 SEW 扩会丢掉
  // 5 bit 自身的符号位（vrsub.vi -3 实测变成 +29，m4_alu/opivi 定向例）。
  logic [4:0]  req_imm5;
  logic [63:0] req_imm5_sext;
  assign req_imm5      = vu_uop_i.imm[UOP_VEC_IMM5_LSB +: 5];
  assign req_imm5_sext = {{59{req_imm5[4]}}, req_imm5};
  // 零扩展口径（RVV §12.5/§11.1）：slide/gather 的下标是 uimm5；vsll/vsrl/vsra.vi
  //   的移位量也是 **uimm5**（0..31）——符号扩展会让 imm≥16 在 SEW=64 时多出 bit5
  //   （sext(5'd16)[5]=1），把移位量放大到 48。其余 .vi 仍按 SEW 符号扩展。
  logic op_zext_imm;
  assign op_zext_imm = (req_op == OP_SLIDEUP) || (req_op == OP_SLIDEDOWN) ||
                       (req_op == OP_GATHER) ||
                       (req_op == OP_SLL) || (req_op == OP_SRL) ||
                       (req_op == OP_SRA);
  logic [63:0] req_scalar;
  always_comb begin
    if (req_vx)
      req_scalar = vu_scalar_i;
    else if (op_zext_imm)
      req_scalar = {59'd0, req_imm5};
    else
      req_scalar = vec_alu_sext(req_imm5_sext, i_vsew);
  end

  // ---- LMUL 组掩码（组首 idx 起 k 个连续号，环绕 32）---------------------
  // ---- 连续位掩码：从 idx 起 n 个连续号（环绕 VREG_N），无循环 ------------------
  // DC 对函数内 for 循环（即使常量上界）会撞 ELAB-900 或内部断言（VER-37，2026-12-04
  // 全核 compile/link 实测），故改用「低位掩码 + 循环移位」：纯移位/OR，可综合且
  // 与逐位迭代等价（写同一位幂等）。
  function automatic logic [VREG_N-1:0] rot_mask(input logic [4:0] idx, input int n);
    automatic logic [VREG_N-1:0] bm;
    automatic int sh;
    bm = (n >= VREG_N) ? '1 : ((VREG_N'(1) << n) - 1'b1);
    sh = (VREG_N - int'(idx)) & (VREG_N - 1);
    return (bm << int'(idx)) | (bm >> sh);
  endfunction

  function automatic logic [VREG_N-1:0] vec_group_mask(input logic [4:0] idx,
                                                       input logic [2:0] lmul);
    automatic int k;
    unique case (lmul)
      3'd1:    k = 2;
      3'd2:    k = 4;
      3'd3:    k = 8;
      default: k = 1;   // m1 / 分数（分数在 decode/vtype 判 vill，防御取 1）
    endcase
    return rot_mask(idx, k);
  endfunction

  // ---- 访存组掩码：按**触及的寄存器**算（EEW/EMUL 与 SEW 解耦）-------------
  // 元素按 data_EEW 连续排在 16 B 抽屉里；segment 的第 f 个字段从组首偏移
  // f*max(1,EMUL) 个寄存器（§7.5，spike `vd + fn*emul`）。故触及寄存器数 =
  // (NFIELDS-1)*field_regs + ceil(vl*data_EW/16)，作为记分板/依赖的**保守下界**
  // 口径（少标一位只会少挡一条本可并行的指令，不会漏挡真实依赖）。
  //
  // 2026-12-08：两处 `int` 乘法（vl*EW、(NF-1)*field_regs）改写成**移位**。
  //   两个因子都是 2 的幂（EW∈{1,2,4,8}、field_regs∈{1,2,4,8}），`int` 形参会让
  //   DC 造 32×32 乘法器：面积大且把「uop 解码 → 组掩码 → 记分板与」这条
  //   grant 组合门（vu_ready_o）拖到 ~0.49 ns（实测 arr 0.59 / -0.25）。
  function automatic logic [2:0] pw2_l2(input logic [5:0] v);
    unique case (v)
      6'd1:    pw2_l2 = 3'd0;
      6'd2:    pw2_l2 = 3'd1;
      6'd4:    pw2_l2 = 3'd2;
      6'd8:    pw2_l2 = 3'd3;
      6'd16:   pw2_l2 = 3'd4;
      default: pw2_l2 = 3'd0;
    endcase
  endfunction

  function automatic logic [VREG_N-1:0] vmem_span(input logic [4:0] base,
                                                  input logic [7:0] vl,
                                                  input logic [3:0] ew_bytes,
                                                  input logic [7:0] nf_fields,
                                                  input logic [5:0] field_regs);
    automatic logic [11:0] vbytes;
    automatic logic [11:0] nreg;
    automatic logic [11:0] span;
    vbytes = 12'(vl) << pw2_l2({2'd0, ew_bytes});          // vl*EW（≤ 128*8 = 1024）
    nreg   = (vbytes + 12'd15) >> 4;                       // ceil(bytes/16)
    if (nreg < 12'd1) nreg = 12'd1;
    span   = (12'(nf_fields - 8'd1) << pw2_l2(field_regs)) + nreg;
    if (span > 12'(VREG_N)) span = 12'(VREG_N);
    return rot_mask(base, int'(span));
  endfunction

  // LMUL 的 1/8 单位（m1=8、m2=16、m4=32、m8=64；mf8=1、mf4=2、mf2=4）
  function automatic int lmul_eighths(input logic [2:0] lmul);
    unique case (lmul)
      3'd0:    return 8;
      3'd1:    return 16;
      3'd2:    return 32;
      3'd3:    return 64;
      3'd5:    return 1;
      3'd6:    return 2;
      3'd7:    return 4;
      default: return 0;   // 保留编码（vtype 已判 vill；防御 0）
    endcase
  endfunction

  // EMUL（1/8 单位）= LMUL*EEW/SEW（§7.2）。EEW<SEW 时向下取整到 1/8 单位；
  // EMUL<1/8 是保留编码（spike `require(vemul >= 0.125)`），由 vmem_form_ok 拒。
  function automatic int emul_eighths(input logic [2:0] lmul, input logic [2:0] eew,
                                      input logic [2:0] sew);
    automatic int le;
    automatic int sh;
    le = lmul_eighths(lmul);
    if (int'(eew) >= int'(sew)) begin
      sh = int'(eew) - int'(sew);
      return le << sh;
    end
    sh = int'(sew) - int'(eew);
    return le >> sh;
  endfunction

  // 段内字段步进（整寄存器数）= max(1, EMUL)。indexed 的**数据**组 EMUL = LMUL
  // （§7.4：indexed 的数据 EEW = SEW），索引组的 EMUL = LMUL*indexEEW/SEW。
  function automatic int emul_regs(input logic [2:0] lmul, input logic [2:0] eew,
                                   input logic [2:0] sew, input logic indexed);
    automatic int ee;
    ee = indexed ? lmul_eighths(lmul) : emul_eighths(lmul, eew, sew);
    if (ee < 8) return 1;
    return ee >> 3;
  endfunction

  // vl 是否落在该指令 EMUL 的组容量内：EMUL = LMUL*EEW/SEW，组字节 = 16*EMUL。
  // 条件 vl*EEW/8 ≤ 16*LMUL*EEW/SEW 约掉 EEW ⇒ vl*SEW/8 ≤ 16*LMUL（以 1/8 LMUL
  // 为单位：m1=8 → 16 B、m2=16 → 32 B，mf2=4 → 8 B…）。越界属保留用法，判非法
  // （与 vdot 的 SEW 口径一致：不静默越写组外寄存器）。
  function automatic logic vmem_vl_ok(input logic [2:0] lmul, input logic [2:0] sew,
                                      input logic [7:0] vl);
    automatic int lmul_e;      // LMUL 的 1/8 单位
    automatic logic [11:0] need;
    unique case (lmul)
      3'd0:    lmul_e = 8;     // m1
      3'd1:    lmul_e = 16;    // m2
      3'd2:    lmul_e = 32;    // m4
      3'd3:    lmul_e = 64;    // m8
      3'd5:    lmul_e = 1;     // mf8
      3'd6:    lmul_e = 2;     // mf4
      3'd7:    lmul_e = 4;     // mf2
      default: lmul_e = 0;     // 保留编码（vtype 已判 vill，防御 0）
    endcase
    // vl*SEW/8 ≤ 16*LMUL  ⟺  (vl << sew) ≤ 16*lmul_e（免乘法器，2026-12-08）
    need = 12'(vl) << sew;
    vmem_vl_ok = (lmul_e != 0) && (need <= 12'(16 * lmul_e));
  endfunction

  // 形式级合法性（RVV §7.2/§7.4/§7.5、spike `VI_CHECK_STORE/ST_INDEX`）：
  //   ① EMUL ∈ [1/8, 8]（非索引 = LMUL*dataEEW/SEW；索引数据组 = LMUL）；
  //   ② 索引组 EMUL = LMUL*idxEEW/SEW 也要在 [1/8, 8] 且不跨 31 号寄存器；
  //   ③ segment：NFIELDS*max(1,EMUL) ≤ 8 且组首 + 该跨度 ≤ 32（组不绕回）。
  // ③ 只对 segment（nf>1）施加，保持 unit-stride 既有口径逐位不变。
  function automatic logic vmem_form_ok(input logic [2:0] lmul, input logic [2:0] sew,
                                        input logic [2:0] eew, input logic indexed,
                                        input logic [2:0] nf, input logic [4:0] data_base,
                                        input logic [4:0] idx_base);
    automatic int le;
    automatic int ee;
    automatic int ie;
    automatic logic [5:0] fregs;
    automatic int iregs;
    automatic int nfields;
    automatic int nf_regs;
    le = lmul_eighths(lmul);
    if (le == 0) return 1'b0;
    ee = indexed ? le : emul_eighths(lmul, eew, sew);
    if ((ee < 1) || (ee > 64)) return 1'b0;          // 1/8 ≤ EMUL ≤ 8
    fregs = (ee < 8) ? 6'd1 : 6'(ee >> 3);
    nfields = int'(nf) + 1;
    if (indexed) begin                                 // 索引组独立成组
      ie = emul_eighths(lmul, eew, sew);              // 索引 EEW = funct3
      if ((ie < 1) || (ie > 64)) return 1'b0;
      iregs = (ie < 8) ? 1 : (ie >> 3);
      if ((int'(idx_base) + iregs) > 32) return 1'b0;
    end
    if (nfields > 1) begin
      // NFIELDS*EMUL（EMUL = 2 的幂 ⇒ 移位，免乘法器；2026-12-08）
      nf_regs = nfields << pw2_l2(6'(fregs));
      if (nf_regs > 8) return 1'b0;                    // NFIELDS*EMUL ≤ 8
      if ((int'(data_base) + nf_regs) > 32) return 1'b0;
    end
    return 1'b1;
  endfunction

  // 访存形式在 grant 拍的组合解析（§7.4：indexed 的 funct3 是**索引**宽度，
  // 数据宽度 = SEW；其余形式 funct3 = 数据宽度）。field_regs 是 segment 内相邻
  // 字段的寄存器步进（= max(1,EMUL)；indexed 数据组 EMUL = LMUL）。
  logic        req_mem_indexed;
  logic [2:0]  req_mem_eew;
  logic [3:0]  req_mem_ew, req_idx_ew;
  logic [5:0]  req_field_regs;
  logic [7:0]  req_nf_fields;
  assign req_mem_indexed = req_mop[0];
  assign req_mem_eew     = req_mem_indexed ? i_vsew : req_eew;
  assign req_mem_ew      = 4'(4'd1) << req_mem_eew;
  assign req_idx_ew      = 4'(4'd1) << req_eew;
  assign req_field_regs  = 6'(emul_regs(i_vlmul, req_eew, i_vsew, req_mem_indexed));
  assign req_nf_fields   = 8'(req_nf) + 8'd1;

  // ---- 非法判定（grant 拍；cause 2、mtval = 编码、vl/vstart 不变）--------
  //   ① vill；② 运算类 vstart≠0（访存支持 vstart 续算，RVV §5.4）；③ 置换类
  //   LMUL>1（M4 受限，A-5b）；④ vdot 的 vtype 保留用法（SEW 必须 e32，LMUL ∈
  //   {mf2,m1,m2,m4,m8}；厂商 QEMU `opivv_x_check` ⇒ cause 2）；
  //   ⑤ 访存的 vl 超出该指令 EMUL 的组容量、vstart>vl；⑥ 访存的 EMUL/段组
  //   越界（保留编码：EMUL∉[1/8,8]、NFIELDS*EMUL>8、组绕回 31 号寄存器）。
  //   访存的形式级门控（mop/nf/mew/lumop）在 decode；这里只剩对动态 vtype 的判据。
  logic vu_illegal;
  assign vu_illegal = i_vill ||
                      ((i_vstart != '0) && !is_vmem && !is_vred) ||
                      (vec_alu_is_lmul1_only(req_op) && (i_vlmul != 3'd0)) ||
                      ((req_op == OP_VDOT) && !vdot_vtype_ok(i_vsew, i_vlmul)) ||
                      (is_vf && (i_vsew < 3'd2)) ||  // FP 只定义 e32/e64
                      (is_vmem && ((8'(i_vstart) > 8'(i_vl)) ||
                                   !vmem_vl_ok(i_vlmul, i_vsew, 8'(i_vl)) ||
                                   !vmem_form_ok(i_vlmul, i_vsew, req_eew, req_mem_indexed,
                                                 req_nf,
                                                 req_vmem_store ? req_vs2 : req_vd,
                                                 req_vs1))) ||
                      (is_vred && (8'(i_vstart) > 8'(i_vl)));

  // ---- 写组（grant 拍组合；供记分板置位与 done 清除）---------------------
  //   读组（rd_group）**不再**参与发射门：单飞 + done 整组清 ⇒ `!inflight_q`
  //   已经蕴含「记分板全空」（见 vreg_scoreboard 的 set/clr/flush 与下方
  //   `sb_clr_mask = wmask_q`），所以发射门只需「整表空」这一条纯 flop 判据
  //   （`sb_busy == 0` 的静态或树，≈0.07）。
  //   原判据 `(sb_busy & (wr_group|rd_group)) == 0` 把 32 位组掩码（vd/vs2/vs1 的
  //   rot_mask + 内存 span 的移位/加法）整串进 vu_ready_o：实测 0.4157 / −0.166
  //   （p4 网表，0.400 档输出口 required 0.2500）。新判据只会**更严格**
  //   （busy 非空时多挡），不会漏挡 ⇒ 正确性单调安全。
  logic [VREG_N-1:0] wr_group;
  logic [VREG_N-1:0] vmem_wr_g;
  assign vmem_wr_g = vmem_span(req_vd, 8'(i_vl), req_mem_ew,
                               req_nf_fields, req_field_regs);
  assign wr_group = is_vmem ?  (req_vmem_store ? '0 : vmem_wr_g)          // store 无 VR 写
                 : is_vred ? (VREG_N'(1) << req_vd)                    // 只写 vd[0]
                 : (vec_alu_is_cmp(req_op)) ? (VREG_N'(1) << req_vd) :  // 掩码形写 vd
                    vec_group_mask(req_vd, i_vlmul);

  // ---- 在飞跟踪 ----------------------------------------------------------
  logic              inflight_q;
  logic [7:0]        inflight_tag_q;
  logic [VREG_N-1:0] wmask_q;        // 本 uop 的写组（grant 拍锁存）
  logic [VREG_N-1:0] written_q;      // 已写回清掉的位（flush keep 用）

  // 更老串行项在飞 ⇒ 年轻向量 uop 不得用旧 vtype/vl/vstart 快照发射
  logic ser_block;
  assign ser_block = ser_pend_valid_i &&
                     rob_younger(vu_uop_i.rob_tag, ser_pend_tag_i);

  // 在飞 uop 比 flush 点年轻才取消（老项继续跑完）
  logic inflight_younger;
  assign inflight_younger = rob_younger(inflight_tag_q, flush_tag_i);
  logic vec_flush;
  assign vec_flush = flush_i && inflight_q && inflight_younger;

  // grant 门（非法项也在 grant 拍放行——即时出异常完成，但不进执行核/记分板）。
  // flush 拍不出 grant：flush 广播当拍 IQ 侧只关 redirect 口，本层若仍放行，
  // vec_top 在无人跟踪的状态起跑（写 VR 无跟踪 + sb set 被 flush 分支吞掉），且与
  // 在飞项的完成拍相撞 ⇒ 死锁/脏写（S2 联调实测）。代价是 flush 拍推迟一拍发射，
  // 无正确性影响。
  // 记分板空闲：32 位 busy 的静态或树（纯 flop 出发，不在 uop 迟路径上）
  logic sb_idle;
  assign sb_idle = (sb_busy == '0);

  assign vu_ready_o = !flush_i &&
                      !vu_hold_i &&
                      !inflight_q &&
                      sb_idle &&
                      !ser_block;
  // ---- 执行核 ------------------------------------------------------------
  logic vtop_done, vtop_wr_en;
  logic vtop_vxsat;       // vec_top 的饱和累积（csr_vxsat 的 sticky 由 CSR 侧做）
  // vec_top 的 o_req_ready 在本层由 vu_ready_o 门控（单飞），不另行消费
  logic unused_vtop_ready;
  logic [4:0] vtop_wr_addr;
  logic [127:0] vtop_wr_data;
  logic [VLEN_P/8-1:0] vtop_wr_mask;

  openpif_vec_top #(
      .VLEN_P (VLEN_P),
      .VREG_N (VREG_N)
  ) u_vtop (
      .clk           (clk),
      .rst_n         (rst_n),
      .flush_i       (vec_flush),
      // 访存 uop 由定序器 `u_vmem` 执行，**不得**同时进 vec_top（OP_VMEM 在
      // vec_top 里没有语义，会把 vd 写成默认值）。
      .i_req_valid   (vu_valid_i && vu_ready_o && !vu_illegal && !is_vmem && !is_vred),
      .o_req_ready   (unused_vtop_ready),
      .i_vd          (req_vd),
      .i_vs2         (req_vs2),
      .i_vs1         (req_vs1),
      .i_scalar      (req_scalar),
      .i_op          (req_op),
      .i_vdot_op     (req_vdot_op),
      .i_vx          (req_b_scalar),
      .i_vm          (req_vm),
      .i_vsew        (i_vsew),
      .i_vlmul       (i_vlmul),
      .i_vta         (i_vta),
      .i_vma         (i_vma),
      .i_vl          (8'(i_vl)),
      .i_vstart      (8'(i_vstart)),
      .i_v0          (vrf_rd_data[3]),        // r3 = v0（恒 addr 0）
      .i_vxrm        (i_vxrm),                // 定点舍入（vaadd(u)/vsmul）
      .o_rd_vd_addr  (vtop_rd_vd),
      .i_rd_vd_data  (vrf_rd_data[2]),
      .o_rd_vs2_addr (vtop_rd_vs2),
      .i_rd_vs2_data (vrf_rd_data[1]),
      .o_rd_vs1_addr (vtop_rd_vs1),
      .i_rd_vs1_data (vrf_rd_data[0]),
      .o_wr_en       (vtop_wr_en),
      .o_wr_addr     (vtop_wr_addr),
      .o_wr_data     (vtop_wr_data),
      .o_wr_mask     (vtop_wr_mask),
      .o_done        (vtop_done),
      .o_vstart_out  (),                      // vstart 由软件/异常路径维护（S2 恒 0）
      .o_vxsat       (vtop_vxsat)
  );
  assign vrf_rd_addr[3] = 5'd0;

  // ---- S5：OP_VF 走 vec_fp（元素串行复用标量 FP 管道）--------------------
  logic is_vf_live;                       // 本条在飞且是 vf
  assign is_vf_live = inflight_q && is_vf;
  logic [3:0][63:0] vfp_elem;
  logic [3:0]       vfp_valid;
  logic             vfp_cmp_wr, vfp_slice_done, vfp_group_done;
  logic [3:0]       vfp_cmp_bits;
  logic [4:0]       vfp_fflags;
  logic [2:0]       vfp_slice;
  logic [7:0]       vfp_base;
  logic             vfp_done_pulse, vfp_done_sent_q;
  logic [4:0]       vf_fflags_acc;
  logic [3:0]       vf_wmask_e;
  logic [127:0]     vf_wr_data, vf_cmp_data;
  logic [VLEN_P/8-1:0] vf_wr_mask_b;

  assign vfp_slice_ack = vfp_slice_done && !flush_i;

  openpif_vec_fp u_vec_fp (
      .clk(clk), .rst_n(rst_n),
      .flush_i(is_vf_live && inflight_younger && flush_i),
      .flush_tag_i(flush_tag_i),
      .i_req_valid (vu_valid_i && vu_ready_o && !vu_illegal && is_vf),
      .o_req_ready (),
      .i_rob_tag   (vu_uop_i.rob_tag),
      .i_fp_op     (req_fp_op),
      .i_cmp_sel   (req_cmp_sel),
      .i_cmp_neg   (req_cmp_neg),
      .i_neg_prod  (req_neg_prod),
      .i_neg_add   (req_neg_add),
      .i_int_signed(req_int_signed),
      .i_int_w     (req_int_w),
      .i_rm_rtz    (req_rm_rtz),
      .i_vm        (req_vm),
      .i_vsew      (i_vsew),
      .i_vlmul     (i_vlmul),
      .i_vta       (i_vta),
      .i_vma       (i_vma),
      .i_vl        (i_vl),
      .i_vstart    ({1'b0, i_vstart}),      // VEC_VSTART_W → 8 bit（vec_fp 口径）
      .i_v0        (vrf_rd_data[3]),        // r3 = v0（恒 addr 0，与 vec_top 同源）
      .i_vd_old    (vrf_rd_data[2]),
      .i_vs2_data  (vrf_rd_data[1]),
      .i_vs1_data  (vrf_rd_data[0]),
      // S5 切片 2b：.vf 标量 = exec_top 的 vu_scalar（.vf 时已由 FP PRF 第 5 口
      //   替换）；交换/FMA add 族取 imm 位（decode 打包）。
      .i_scalar_fp (vu_scalar_i),
      .i_vf        (vu_uop_i.imm[UOP_VEC_VF_BIT]),
      .i_vf_swap   (vu_uop_i.imm[UOP_VEC_VF_SWAP_BIT]),
      .i_fma_add   (vu_uop_i.imm[UOP_VEC_FMA_ADD_BIT]),
      .i_rm_hw     (i_rm_hw),
      .i_rm_rmm    (i_rm_rmm),
      .o_elem_data (vfp_elem),
      .o_elem_valid(vfp_valid),
      .o_cmp_wr    (vfp_cmp_wr),
      .o_cmp_bits  (vfp_cmp_bits),
      .o_fflags    (vfp_fflags),
      .o_slice_done(vfp_slice_done),
      .o_group_done(vfp_group_done),
      .o_slice     (vfp_slice),
      .o_base_elem (vfp_base),
      .i_slice_ack (vfp_slice_ack)
  );

  // vf 完成脉冲：group_done 只发一次（wb/记分板清除用），ack 推进/收尾
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      vfp_done_pulse <= 1'b0;
      vfp_done_sent_q<= 1'b0;
      vf_fflags_acc  <= 5'd0;
    end else if (flush_i && is_vf_live && inflight_younger) begin
      vfp_done_pulse <= 1'b0;
      vfp_done_sent_q<= 1'b0;
      vf_fflags_acc  <= 5'd0;
    end else if (!inflight_q && vu_valid_i && vu_ready_o && !vu_illegal && is_vf) begin
      vfp_done_pulse <= 1'b0;
      vfp_done_sent_q<= 1'b0;
      vf_fflags_acc  <= 5'd0;
    end else if (vfp_slice_done && !vfp_slice_ack) begin
      // 片结果落定拍：累积 fflags（每片一次）
      vf_fflags_acc <= vf_fflags_acc | vfp_fflags;
    end else if (vfp_group_done && !vfp_done_sent_q) begin
      vfp_done_pulse <= 1'b1;
      vfp_done_sent_q<= 1'b1;
    end else if (vfp_slice_ack && !vfp_slice_done) begin
      vfp_done_pulse <= 1'b0;
    end
  end

  // （vrf_rd_addr[2]/[0] 的驱动放在 S3 段声明之后：VCS/DC 要求先声明后使用，
  //   而 r0 的 indexed 分支引用 vmem_* 的在飞状态。）

  // =======================================================================
  // S3：向量访存（unit-stride）——元素定序器 + VR 元素读写 + vstart 回写
  // =======================================================================
  // 契约（`openpif_vec_mem` 头注释）：
  //   * 单飞：一条 uop 在位期间逐元素发请求（每拍至多 1 个）；元素请求经
  //     core_top 的 `u_lsu_vec_intf` → LSU 组口 → DTLB/L1D，响应恰好一次；
  //   * store 的元素数据在**请求拍**由本层从 VR 取（i_st_elem），元素号 =
  //     定序器的 o_elem_idx；load 的元素数据在**响应拍**写回 VR（字节掩码）；
  //   * fault：定序器给元素号（vstart 重入点），cause/tval 取 LSU 的组响应
  //     （access/page fault 由 LSU 归属，本层不重算），完成项走 ROB lane 8 的
  //     异常通道——因此本指令必须**在 ROB head 发射**（core_top 的门），
  //     保证 ① 已完成的元素写/存储不会因冲刷而变成非架构副作用；
  //   * vstart：成功/FFO 截断 ⇒ 0，元素 fault ⇒ 该元素号（RVV §5.4）。
  // 静态字段（store/eew/vd/vs2）在 grant 拍**锁存**：grant 之后 IQ 会 pop 该
  // 项，vu_uop_i 不再属于本条（vec_top/vec_fp 同样在 grant 拍取快照）。
  logic            vmem_store_q, vmem_ffo_q, vmem_indexed_q;
  logic [3:0]      vmem_ew_q, vmem_idx_ew_q;   // 数据/索引元素字节数
  // 2026-12-08：扁平化偏移的**指数**（=log2）随 grant 一起锁存，把
  //   `f*field_bytes + k*ew`（两个 12x12 乘法）换成两次移位。实测
  //   `k_q -> vmem_elem_va_o` / `-> vmem_elem_wdata_o` 的地址锥主体就是这两个乘法。
  logic [3:0]      vmem_fld_l2_q;              // 字段步进 = 16*max(1,EMUL) => l2 = 4+log2(regs)
  logic [2:0]      vmem_eew_q, vmem_idx_eew_q; // 数据/索引 EEW 指数（ew = 1<<eew）
  logic [4:0]      vmem_vd_q, vmem_vs2_q, vmem_idx_vs_q;
  // segment：字段 f 相对组首的寄存器步进（字节）= 16*max(1,EMUL)；组 ≤ 8 寄存器
  // 在飞快照：grant 之后 IQ 会 pop 该项并可能马上呈现**下一条**向量 uop，
  // `vu_uop_i` 不再属于本条 ⇒ 访存路径的在飞判定必须用 grant 拍锁存的标志。
  logic            inflight_vmem_q;
  logic            is_vmem_live;
  assign is_vmem_live = inflight_q && inflight_vmem_q;

  logic [7:0]      vmem_k;             // 定序器当前元素/段号（请求拍 = o_elem_idx）
  logic [2:0]      vmem_cur_f;         // 定序器当前字段号（请求拍 = o_elem_field）
  logic [11:0]     vmem_flat;          // f*字段步进 + k*数据字节（字节偏移）
  logic [4:0]      vmem_slice;         // 组内寄存器偏移（16 B 抽屉）
  logic [3:0]      vmem_boff;          // 片内字节偏移
  logic [63:0]     vmem_st_elem;       // store 元素数据（请求拍有效）

  logic            vmem_ld_valid;
  logic [7:0]      vmem_ld_idx;
  logic [2:0]      vmem_ld_f;
  logic [63:0]     vmem_ld_data;
  logic [11:0]     vmem_ld_flat;
  logic [4:0]      vmem_ld_slice;
  logic [3:0]      vmem_ld_boff;
  logic [127:0]    vmem_ld_wdata;
  logic [15:0]     vmem_ld_wmask;
  logic            vmem_ld_wr;

  // indexed：索引元素 k 在 vs2 组内按**索引 EEW** 排列（§7.4），零扩展到 64 bit
  logic [4:0]      vmem_idx_slice;

  logic            vmem_done_w, vmem_fault_w;
  logic [4:0]      vmem_cause_w;
  logic [63:0]     vmem_tval_w;
  logic [7:0]      vmem_vstart_k_w;
  logic [7:0]      vmem_vl_eff_w;
  logic [4:0]      vmem_cause_q;       // LSU 组响应里的真实 cause/tval
  logic [VA_W-1:0] vmem_tval_q;

  // 元素/字段地址：segment 的字段 f 从 vd/vs3 + f*field_bytes 起（§7.5）
  assign vmem_flat  = 12'(12'(vmem_cur_f) << vmem_fld_l2_q) +
                      12'(12'(vmem_k) << vmem_eew_q);
  assign vmem_slice = 5'(vmem_flat[11:4]);   // mod 32 = 组内寄存器号
  assign vmem_boff  = vmem_flat[3:0];
  // store 元素数据：数据字节在片内 boff 处（EEW 恒整除 16，元素不跨寄存器）
  assign vmem_st_elem = 64'(vrf_rd_data[1] >> (int'(vmem_boff) * 8));

  // 同上：`(k<<eew)>>4` = `k >> (4-eew)`；低 4 位 = `(k<<eew)[3:0]`。
  //   索引 EEW ≤ 8 字节 ⇒ eew ≤ 3，`4-eew ∈ [1,4]`（EEW=16B 时退化为 0，仍正确）。
  // ---- 索引元素 k+1 预取（2026-12-08，p13 残差 8 ps）--------------------
  // 原路径：`k_q -> (k<<idx_ew) -> slice -> +vs_base -> VRF 读 -> 取字节 ->
  //   + base_q -> vmem_elem_va_o`（实测 0.3384 / required 0.3300）。indexed 的 VA 天生
  //   串「地址 → 读索引 → 再加基址」，一拍内吃不下。
  // 改法（**无损**：元素吞吐不变）：
  //   * 当前元素 k 的索引**已在寄存器**（vmem_idx_val_q）⇒ VA = base + idx_q + f*ew，
  //     全是 flop 出发（≈0.12）；
  //   * 同拍把**下一元素 k+1** 的索引读进来（读地址 = k+1 的片号，仍是 flop 出发），
  //     在下一次接受（accept）时落寄存器；未接受则保持（重读幂等）。
  //   * 每条 indexed 指令只多 **1 拍**（首个元素需先把索引读进来，idx_vld_q 门控），
  //     元素级仍是 1 个/拍。
  logic            vmem_idx_vld_q;
  logic [63:0]     vmem_idx_val_q;
  logic [7:0]      vmem_idx_k_rd;      // 本次读的是哪个索引元素（k 或 k+1）
  logic [4:0]      vmem_idx_slice_rd;
  logic [3:0]      vmem_idx_boff_rd;
  logic [63:0]     vmem_idx_val_c;     // 本拍读口取出的索引（待寄存）
  logic            vmem_idx_ok;        // 当前 k 的索引已在寄存器
  logic            vmem_accept;        // 元素 k 被 LSU 接受（= 定序器推进条件）

  assign vmem_idx_k_rd     = vmem_idx_vld_q ? 8'(vmem_k + 8'd1) : vmem_k;
  assign vmem_idx_slice_rd = 5'(vmem_idx_k_rd >> 4'(4 - {1'b0, vmem_idx_eew_q}));
  assign vmem_idx_boff_rd  = 4'(12'(vmem_idx_k_rd) << vmem_idx_eew_q);
  assign vmem_idx_val_c    = 64'(vrf_rd_data[0] >> (int'(vmem_idx_boff_rd) * 8)) &
                             ((64'd1 << (8 * int'(vmem_idx_ew_q))) - 64'd1);
  // 非 indexed 不依赖索引；indexed 时首个元素要等一拍
  assign vmem_idx_ok   = !vmem_indexed_q || vmem_idx_vld_q;
  assign vmem_accept   = vmem_elem_valid_o && vmem_elem_ready_i;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      vmem_idx_vld_q <= 1'b0;
      vmem_idx_val_q <= 64'd0;
    end else if (!is_vmem_live || !vmem_indexed_q) begin
      vmem_idx_vld_q <= 1'b0;              // 每条新 uop 重新起预取
    end else if (!vmem_idx_vld_q) begin
      vmem_idx_vld_q <= 1'b1;              // 首个元素：本拍读 k，下拍可用
      vmem_idx_val_q <= vmem_idx_val_c;
    end else if (vmem_accept) begin
      vmem_idx_val_q <= vmem_idx_val_c;    // 本拍读的是 k+1
    end
  end

  assign vmem_idx_slice = vmem_idx_slice_rd;

  // 元素请求门控：indexed 的首个元素要等索引进寄存器。valid 与「回给定序器的
  //   ready」必须**同一个门**——只门 valid 时 LSU 仍可能拉高 ready，定序器会把
  //   valid && ready 当成已接受而推进（错位）。
  logic vmem_elem_valid_i, vmem_elem_ready_g;
  assign vmem_elem_valid_o = vmem_elem_valid_i && vmem_idx_ok;
  assign vmem_elem_ready_g = vmem_elem_ready_i && vmem_idx_ok;

  assign vmem_ld_flat  = 12'(12'(vmem_ld_f) << vmem_fld_l2_q) +
                         12'(12'(vmem_ld_idx) << vmem_eew_q);
  assign vmem_ld_slice = 5'(vmem_ld_flat[11:4]);
  assign vmem_ld_boff  = vmem_ld_flat[3:0];
  assign vmem_ld_wdata = 128'(vmem_ld_data) << (int'(vmem_ld_boff) * 8);
  assign vmem_ld_wmask = 16'((16'd1 << vmem_ew_q) - 16'd1) << vmem_ld_boff;
  assign vmem_ld_wr    = is_vmem_live && vmem_ld_valid;

  // VR 读地址：vf 的片推进 (r2=vd 旧值 / r0=vs1) 优先；访存 live 期间 r0 改读
  // indexed 的 vs2 索引元素（vec_top 此时空转，不抢读口）。
  assign vrf_rd_addr[2] = is_vf_live ? 5'(req_vd  + 5'(vfp_slice)) : vtop_rd_vd;
  assign vrf_rd_addr[0] = is_vf_live ? 5'(req_vs1 + 5'(vfp_slice))
                        : (is_vmem_live && vmem_indexed_q)
                            ? 5'(vmem_idx_vs_q + vmem_idx_slice)
                            : vtop_rd_vs1;

  // RVV 访存全形式定序器（RVV 原生 mop + nf + FFO + field 旁带）。
  //   静态字段在 accept 拍采样（mop/eew/nf/is_store/is_ffo/vm/v0/vl/vstart/base）；
  //   stride 只在 strided（mop=10）有效；indexed 的偏移每拍由 vs2 元素组合给出。
  openpif_vec_mem_ext #(.VLEN_P(VLEN_P)) u_vmem (
      .clk              (clk),
      .rst_n            (rst_n),
      .flush_i          (vec_flush),        // 只取消更年轻的在飞项（同龄/更老跑完）
      .i_req_valid      (vu_valid_i && vu_ready_o && !vu_illegal && is_vmem),
      .o_req_ready      (),
      .i_is_store       (req_vmem_store),
      .i_is_ffo         (vu_uop_i.imm[UOP_VEC_MEM_FFO_BIT]),  // §7.5 lumop=0b10000
      .i_mop            (req_mop),          // 00=unit 01=idx-unord 10=strided 11=idx-ord
      .i_eew            (req_mem_eew),      // 数据 EEW（indexed = SEW，§7.4）
      .i_nf             (req_nf),           // NFIELDS-1（§7.5）
      .i_vm             (req_vm),
      .i_v0             (vrf_rd_data[3]),
      .i_vl             (8'(i_vl)),
      .i_vstart         (8'(i_vstart)),
      .i_base_va        (vu_scalar_i),      // PRF[rs1]：GPR 基址
      .i_stride         ((req_mop == 2'b10) ? vu_scalar2_i : 64'd0),  // rs2 GPR
      .i_idx_elem       (vmem_indexed_q ? vmem_idx_val_q : 64'd0),    // 预取寄存器
      .i_st_elem        (vmem_st_elem),
      .o_elem_req_valid (vmem_elem_valid_i),
      .i_elem_req_ready (vmem_elem_ready_g),
      .o_elem_va        (vmem_elem_va_o),
      .o_elem_nbytes    (vmem_elem_nbytes_o),
      .o_elem_wdata     (vmem_elem_wdata_o),
      .o_elem_idx       (vmem_k),
      .o_elem_field     (vmem_cur_f),
      .i_elem_rsp_valid (vmem_elem_rsp_valid_i),
      .i_elem_rsp_data  (vmem_elem_rsp_data_i),
      .i_elem_rsp_fault (vmem_elem_rsp_fault_i),
      .o_ld_elem_valid  (vmem_ld_valid),
      .o_ld_elem_idx    (vmem_ld_idx),
      .o_ld_elem_field  (vmem_ld_f),
      .o_ld_elem_data   (vmem_ld_data),
      .o_done           (vmem_done_w),
      .o_fault          (vmem_fault_w),
      .o_fault_cause    (vmem_cause_w),
      .o_fault_tval     (vmem_tval_w),
      .o_vstart_k       (vmem_vstart_k_w),
      .o_vl_eff         (vmem_vl_eff_w)
  );

  // 元素请求的写标志沿用本条锁存的 store 位（定序器不输出 we）；
  // 元素号是定序器当前 k（请求/fault 定位的旁带）
  assign vmem_elem_we_o  = vmem_store_q;
  assign vmem_elem_idx_o = vmem_k;

  // vstart 回写脉冲（完成拍）：fault ⇒ 故障元素号；成功 ⇒ 0
  assign vstart_wr_vld_o = is_vmem_live && vmem_done_w && !flush_i;
  assign vstart_wr_val_o = VEC_VSTART_W'(vmem_fault_w ? vmem_vstart_k_w
                                                     : 8'd0);

  // FFO 的 vl 截断回写（§7.5）：完成拍写 vl=k（k=0 的真实 fault 走异常通道，
  // 此时 o_vl_eff = 原 vl，写回是幂等的）。
  assign vl_wr_vld_o = is_vmem_live && vmem_ffo_q && vmem_done_w && !flush_i;
  assign vl_wr_val_o = VEC_VL_W'(vmem_vl_eff_w);

  // grant 拍锁存静态字段（grant 蕴含 !inflight_q：vu_ready_o 含 !inflight_q）
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      inflight_vmem_q    <= 1'b0;
      vmem_store_q       <= 1'b0;
      vmem_ffo_q         <= 1'b0;
      vmem_indexed_q     <= 1'b0;
      vmem_ew_q          <= 4'd1;
      vmem_idx_ew_q      <= 4'd1;
      vmem_vd_q          <= 5'd0;
      vmem_vs2_q         <= 5'd0;
      vmem_idx_vs_q      <= 5'd0;
      vmem_fld_l2_q      <= 4'd4;
      vmem_eew_q         <= 3'd0;
      vmem_idx_eew_q     <= 3'd0;
    end else if (vu_valid_i && vu_ready_o && !vu_illegal) begin
      inflight_vmem_q <= is_vmem;
      if (is_vmem) begin
        vmem_store_q       <= req_vmem_store;
        vmem_ffo_q         <= vu_uop_i.imm[UOP_VEC_MEM_FFO_BIT];
        vmem_indexed_q     <= req_mem_indexed;
        vmem_ew_q          <= req_mem_ew;
        vmem_idx_ew_q      <= req_idx_ew;
        vmem_vd_q          <= req_vd;
        vmem_vs2_q         <= req_vs2;
        vmem_idx_vs_q      <= req_vs1;
        vmem_fld_l2_q      <= 4'd4 + 4'(pw2_l2(req_field_regs));
        vmem_eew_q         <= req_mem_eew;
        vmem_idx_eew_q     <= req_eew;
      end
    end
  end

  // 故障归因捕获（LSU 组响应给 cause/tval；cause=0 属非法输入，回落定序器口径）
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      vmem_cause_q <= 5'd0;
      vmem_tval_q  <= '0;
    end else if (is_vmem_live && vmem_elem_rsp_valid_i && vmem_elem_rsp_fault_i) begin
      vmem_cause_q <= vmem_elem_rsp_cause_i;
      vmem_tval_q  <= vmem_elem_rsp_tval_i;
    end
  end

  // ---- S3b：求和归约的状态机（元素串行；grant 拍锁存）-------------------
  logic            inflight_vred_q;
  logic            vred_busy_q;
  logic [4:0]      vred_vd_q, vred_vs2_q, vred_vs1_q;
  logic [2:0]      vred_sew_q;
  logic [2:0]      vred_sel_q;       // 归约算子（= funct6[2:0]）
  logic [7:0]      vred_k_q, vred_vl_q;
  logic            vred_vm_q;
  logic [63:0]     vred_acc_q;
  logic [127:0]    vred_v0_q;
  logic [3:0]      vred_ew;
  logic [4:0]      vred_slice;
  logic [3:0]      vred_boff;
  logic [63:0]     vred_elem;
  logic            vred_skip, vred_final, vred_wr;
  logic [63:0]     vred_sum;
  logic [15:0]     vred_wmask;

  assign is_vred_live = inflight_q && inflight_vred_q;
  assign vred_ew      = 4'(4'd1) << vred_sew_q;
  // 2026-12-08：`k*ew`（ew=1<<sew，2 的幂）改**移位** + 片号/片内偏移按移位直接取。
  //   p12 网表 WNS -0.0071 的最差路径就是 `vred_sew_q -> rd_addr -> read ->
  //   trunc -> add -> vred_wdata_q`，其中前段是这颗 4x12 乘法器（路径上 XNR4/XNR2
  //   部分积）。`(k<<sew)>>4` = `k >> (4-sew)`、低 4 位 = `(k<<sew)[3:0]`。
  assign vred_slice   = 5'(vred_k_q >> 4'(4 - {1'b0, vred_sew_q}));
  assign vred_boff    = 4'(12'(vred_k_q) << vred_sew_q);
  // final 拍读的是 vs1 的元素 0（字节偏移 0），**不能**沿用 k=vl 的 vred_boff：
  //   e32/m2/vl=6 时 k=6 ⇒ boff=8，会把 vs1 的元素 2 当成初值（m5_rvv_lmul T5
  //   实测 24 = 21 + 3，期望 22 = 21 + v2[0]）；vl*SEW 是 16 的倍数时该偏移恰好为 0，
  //   所以 m5_rvv 的 T6 没暴露它。
  assign vred_elem    = vred_final
                        ? 64'(vrf_rd_data[1])
                        : 64'(vrf_rd_data[1] >> (int'(vred_boff) * 8));
  assign vred_skip    = !vred_vm_q && !vred_v0_q[32'(vred_k_q)];
  assign vred_final   = (vred_k_q >= vred_vl_q);
  // final 拍：VR 读口已切到 vs1（元素 0）⇒ 本拍的折叠值就是最终值并写 vd[0]。
  //   acc 从 vec_red_identity(sel) 起（无参与元素 ⇒ 结果必须 = vs1[0]），
  //   算子由 funct6[2:0] 选（sum/and/or/xor/min(u)/max(u)）。
  assign vred_sum     = vec_red_combine(vred_sel_q, vred_sew_q,
                                        vred_acc_q, vred_elem);
  assign vred_wr      = is_vred_live && vred_busy_q && vred_final;
  assign vred_wmask   = 16'((16'd1 << vred_ew) - 16'd1);

  // final 拍的「截断 + 写口」寄存一拍（2026-12-08，p9 网表 WNS -0.0278 的收尾：
  //   `vred_sew_q -> u_vrf/vreg_q_reg`）。final 拍的和/写使能先落寄存器，下一拍
  //   才写 VR 并出完成项——与 vec_top 的 S3 同口径（done 与写同拍）。
  logic            vred_wr_q;
  logic [127:0]    vred_wdata_q;
  logic [4:0]      vred_wvd_q;
  logic [15:0]     vred_wmask_q;
  logic [127:0]    vred_wdata_c;
  assign vred_wdata_c = {64'd0, vec_alu_trunc(vred_sum, vred_sew_q)};

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      vred_wr_q    <= 1'b0;
      vred_wdata_q <= '0;
      vred_wvd_q   <= 5'd0;
      vred_wmask_q <= 16'd0;
    end else begin
      vred_wr_q    <= vred_wr && !flush_i;
      vred_wdata_q <= vred_wdata_c;
      vred_wvd_q   <= vred_vd_q;
      vred_wmask_q <= vred_wmask;
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      inflight_vred_q <= 1'b0;
      vred_busy_q     <= 1'b0;
      vred_acc_q      <= '0;
      vred_k_q        <= '0;
      vred_vl_q       <= '0;
      vred_vd_q       <= '0;
      vred_vs2_q      <= '0;
      vred_vs1_q      <= '0;
      vred_sew_q      <= '0;
      vred_sel_q      <= '0;
      vred_vm_q       <= 1'b0;
      vred_v0_q       <= '0;
    end else if (flush_i && inflight_q && inflight_younger) begin
      // 取消：归约无架构副作用（写只发生在 final 拍）
      inflight_vred_q <= 1'b0;
      vred_busy_q     <= 1'b0;
    end else if (vu_valid_i && vu_ready_o && !vu_illegal && !inflight_q) begin
      inflight_vred_q <= is_vred;
      if (is_vred) begin
        vred_busy_q <= 1'b1;
        vred_vd_q   <= req_vd;
        vred_vs2_q  <= req_vs2;
        vred_vs1_q  <= req_vs1;
        vred_sew_q  <= i_vsew;
        vred_k_q    <= 8'(i_vstart);
        vred_vl_q   <= 8'(i_vl);
        vred_vm_q   <= req_vm;
        vred_v0_q   <= vrf_rd_data[3];
        vred_sel_q  <= req_red_sel;
        vred_acc_q  <= vec_red_identity(req_red_sel, i_vsew);
      end
    end else if (is_vred_live && vred_busy_q) begin
      if (vred_final) begin
        vred_busy_q <= 1'b0;
      end else begin
        if (!vred_skip) vred_acc_q <= vred_sum;
        vred_k_q <= vred_k_q + 8'd1;
      end
    end
  end

  // 在飞屏障（供 IQ 的 MEM 分区做年龄门）
  assign vmem_bar_v_o   = is_vmem_live;
  assign vmem_bar_tag_o = inflight_tag_q;

  // vmem 的 VR 读口：store 数据（vs3/vs2 槽 + 片号随元素号推进）
  assign vrf_rd_addr[1] = is_vmem_live ? 5'(vmem_vs2_q + vmem_slice) :
                          is_vred_live ? (vred_final ? vred_vs1_q
                                                     : 5'(vred_vs2_q + vred_slice)) :
                          is_vf_live   ? 5'(req_vs2 + 5'(vfp_slice)) : vtop_rd_vs2;

  // vf 片写合成：数据类（valid 落笔 / 保留 vd_old）；vfcmp（v0 位替换）
  always_comb begin
    vf_wr_data  = vrf_rd_data[2];            // 缺省保留旧值
    vf_cmp_data = vrf_rd_data[3];            // v0 旧值
    vf_wmask_e  = '0;
    if (vfp_cmp_wr) begin
      for (int e = 0; e < 4; e++) begin
        if ((32'(vfp_base) + e) < 128)
          vf_cmp_data[32'(vfp_base) + e] = vfp_cmp_bits[e];
      end
    end else begin
      for (int e = 0; e < 4; e++) begin
        if (vfp_valid[e]) begin
          if (i_vsew == 3'd2) begin
            vf_wr_data[32*e +: 32] = vfp_elem[e][31:0];
            vf_wmask_e[e] = 1'b1;
          end else begin
            vf_wr_data[e*64 +: 64] = vfp_elem[e];
            vf_wmask_e[e*2 +: 2] = 2'b11;
          end
        end
      end
    end
  end
  // 字节掩码展开（数据类：元素掩码 × 元素字节宽）
  always_comb begin
    vf_wr_mask_b = '0;
    if (vfp_cmp_wr) begin
      // vfcmp：v0 位域对应的字节（e32: 片基/8 .. +4；e64: +8——片基按元素算）
      for (int b = 0; b < int'(VLEN_P/8); b++) begin
        if ((b >= int'(vfp_base) / 8) &&
            (b < (int'(vfp_base) + ((i_vsew == 3'd2) ? 4 : 2) + 7) / 8))
          vf_wr_mask_b[b] = 1'b1;
      end
    end else if (i_vsew == 3'd2) begin
      for (int e = 0; e < 4; e++)
        if (vf_wmask_e[e]) vf_wr_mask_b[e*4 +: 4] = 4'hF;
    end else begin
      for (int e = 0; e < 2; e++)
        if (vf_wmask_e[e]) vf_wr_mask_b[e*8 +: 8] = 8'hFF;
    end
  end

  // VR 写口三态：vec_top 直写 / vf 片落定写（数据或 v0）/ 访存 load 元素写
  logic vfp_wr_fire;
  assign vfp_wr_fire = is_vf_live && vfp_slice_done &&
                       (vfp_cmp_wr || (|vf_wmask_e));
  assign vrf_wr_en   = is_vf_live ? vfp_wr_fire :
                       is_vmem_live ? vmem_ld_wr :
                       (vred_wr_q ? 1'b1 : vtop_wr_en);
  assign vrf_wr_addr = is_vf_live ? (vfp_cmp_wr ? 5'd0 : 5'(req_vd + 5'(vfp_slice)))
                     : is_vmem_live ? 5'(vmem_vd_q + vmem_ld_slice)
                     : vred_wr_q ? vred_wvd_q
                     : vtop_wr_addr;
  assign vrf_wr_data = is_vf_live ? (vfp_cmp_wr ? vf_cmp_data : vf_wr_data)
                     : is_vmem_live ? vmem_ld_wdata
                     : vred_wr_q ? vred_wdata_q
                     : vtop_wr_data;
  assign vrf_wr_mask = is_vf_live ? vf_wr_mask_b
                     : is_vmem_live ? vmem_ld_wmask
                     : vred_wr_q ? vred_wmask_q
                     : vtop_wr_mask;

  // done/写事件统一口径（记分板/在飞跟踪/写回共用）
  logic done_eff, wr_eff;
  assign done_eff = is_vmem_live ? (vmem_done_w && !flush_i)
                  : is_vf_live   ? (vfp_done_pulse && !flush_i)
                  : (vred_wr_q ? 1'b1 : vtop_done);
  assign wr_eff   = is_vmem_live ? vmem_ld_wr
                  : is_vf_live   ? vfp_wr_fire
                  : (vred_wr_q ? 1'b1 : vtop_wr_en);
  logic [4:0] wr_eff_addr;
  assign wr_eff_addr = is_vmem_live ? 5'(vmem_vd_q + vmem_ld_slice)
                     : is_vf_live   ? (vfp_cmp_wr ? 5'd0 : 5'(req_vd + 5'(vfp_slice)))
                     : vred_wr_q ? vred_wvd_q
                     : vtop_wr_addr;

  // ---- 记分板连线（非法项不置位——它不产生任何 VR 写）--------------------
  // 清除在 **o_done 拍整组清**：零写回的合法项（如空选择子 vcompress）没有
  // vtop_wr_en，若只按写清除会把 grant 置的 busy 位永久搁浅 ⇒ 后续同 VR 项
  // 永不发射（2026-12-02 m4_alu vdot 前的死锁实测）。单飞结构下组内位在在飞
  // 期间保持 busy 无副作用（下一个 grant 必然发生在 done 之后）。
  assign sb_set_vld  = vu_valid_i && vu_ready_o && !vu_illegal;
  assign sb_set_mask = wr_group;
  assign sb_clr_vld  = done_eff;
  assign sb_clr_mask = wmask_q;
  assign sb_flush    = flush_i;
  // 存活组 = 在飞且比 flush 点老的 uop 的「尚未写回」部分（已写位 busy 已清,
  // 不得用整组恢复;**当拍正在写的位也要排除**——sb 的 flush 分支优先于 clr,
  // 若 keep 含它,完成拍的 busy 位会被 stranded 成永久 busy ⇒ 死锁,S2 联调实测）。
  // **done 拍整组已清**（sb_clr_vld=vtop_done）⇒ keep 必须为 0,否则零写回项
  // 在「flush×done 同拍」时未写位会再次搁浅。
  logic [VREG_N-1:0] sb_cur_wr_bits;
  assign sb_cur_wr_bits = (VREG_N'(vtop_wr_en || vmem_ld_wr) <<
                           (vmem_ld_wr ? 5'(vmem_vd_q + vmem_ld_slice) : vtop_wr_addr));
  assign sb_keep_mask = (flush_i && inflight_q && !inflight_younger && !done_eff)
                        ? (wmask_q & ~written_q & ~sb_cur_wr_bits) : '0;

  // 在飞/写踪状态。**完成优先于取消**：flush 广播与「比 flush 点老」的在飞项的
  // o_done 同拍时，完成必须照常出（wb 已按年龄屏蔽，老项合法完成），若按 flush
  // 分支优先吞掉 done，inflight_q 永不清零 ⇒ VU 永久 busy（S2 联调实测死锁）。
  // 取消只作用于「更年轻」的在飞项（vec_flush 已让 vec_top 不写不出 done）。
  // grant（接受新项）不在 flush 拍发生：vu_ready_o 含 !flush_i（见下），避免
  // vec_top 在无人跟踪的状态起跑（flush 拍本层不锁存 inflight）。
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      inflight_q     <= 1'b0;
      inflight_tag_q <= 8'd0;
      wmask_q        <= '0;
      written_q      <= '0;
    end else if (inflight_q) begin
      if (wr_eff) written_q[wr_eff_addr] <= 1'b1;
      if (done_eff) begin
        inflight_q <= 1'b0;
        written_q  <= '0;
      end else if (flush_i && inflight_younger) begin
        inflight_q <= 1'b0;
        written_q  <= '0;
      end
    end else if (vu_valid_i && vu_ready_o && !vu_illegal) begin
      inflight_q     <= 1'b1;
      inflight_tag_q <= vu_uop_i.rob_tag;
      wmask_q        <= wr_group;
      written_q      <= '0;
    end
  end

  // ---- 完成项（ROB lane 8）----------------------------------------------
  //   正常完成 = o_done（flush 当拍取消的项不出 done——vec_flush 拍 vec_top 不写
  //   但 o_done 组合仍可为 1，按年龄屏蔽）。
  //
  //   非法项的完成项**寄存一拍**（2026-12-08，I-VREG-400 第二刀）：exc_fire 组合
  //   含 uop 解码（vu_illegal）× 记分板/组掩码（vu_ready_o），实测把
  //   `vu_uop_i.imm[36] → wb_tag_o` 拉到 0.4394（0.400 档输出口 required 0.2500，
  //   WNS -0.1894）。寄存后 wb_* 只剩 flop→2:1 mux；非法项无架构副作用，完成晚
  //   一拍对 ROB lane 8 无影响（同一拍至多一条：非法项 grant 不置 inflight，
  //   与 done_eff 互斥）。
  logic done_flush_kill;
  assign done_flush_kill = flush_i && inflight_q && inflight_younger;

  logic exc_fire;
  assign exc_fire = vu_valid_i && vu_ready_o && vu_illegal;

  logic        exc_pend_q;
  logic [7:0]  exc_tag_q;
  logic [38:0] exc_inst_q;
  logic        exc_kill_now;
  assign exc_kill_now = flush_i && rob_younger(exc_tag_q, flush_tag_i);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      exc_pend_q <= 1'b0;
      exc_tag_q  <= 8'd0;
      exc_inst_q <= 39'd0;
    end else begin
      exc_pend_q <= exc_fire;
      if (exc_fire) begin
        exc_tag_q  <= vu_uop_i.rob_tag;
        exc_inst_q <= 39'(vu_uop_i.inst);
      end
    end
  end

  // 访存元素 fault：与非法项共用 ROB lane 8 的异常通道（cause/tval 来自 LSU）。
  // 发射侧的 ROB-head 门（core_top）保证它同时是最老项 ⇒ 精确异常。
  logic vmem_exc_fire;
  logic [4:0]  vmem_fault_cause;
  logic [38:0] vmem_fault_tval;
  /* verilator lint_off UNUSEDSIGNAL */   // 高 24 位在 39 bit 完成项里有意丢弃
  logic [63:0] vmem_tval_sel;
  /* verilator lint_on UNUSEDSIGNAL */
  assign vmem_exc_fire   = is_vmem_live && vmem_done_w && vmem_fault_w &&
                           !flush_i && !done_flush_kill;
  assign vmem_fault_cause = (vmem_cause_q == 5'd0) ? vmem_cause_w : vmem_cause_q;
  // wb 的异常 tval 是既有的 VA[38:0] 宽度（ROB lane 8），先按来源整字取再截；
  // 高位在 39 bit 的完成项里**有意**丢弃（与 exec 侧其它异常口的 VA_W 截断同口径），
  // 故对这处显式截断豁免 UNUSEDSIGNAL。
  assign vmem_tval_sel    = (vmem_cause_q == 5'd0) ? vmem_tval_w
                                                   : 64'(vmem_tval_q);
  assign vmem_fault_tval  = 39'(vmem_tval_sel);

  logic exc_hit;
  assign exc_hit = exc_pend_q && !exc_kill_now;

  assign wb_valid_o     = (done_eff && !done_flush_kill) || exc_hit;
  assign wb_tag_o       = exc_pend_q ? exc_tag_q : inflight_tag_q;
  assign wb_exc_valid_o = exc_hit || vmem_exc_fire;
  assign wb_exc_cause_o = exc_pend_q ? EXC_ILLEGAL : vmem_fault_cause;
  assign wb_exc_tval_o  = exc_pend_q ? exc_inst_q : vmem_fault_tval;
  assign wb_fflags_o    = is_vf ? vf_fflags_acc : 5'd0;   // S5：vf 的 fflags 累计

  assign vr_dirty_o = wr_eff;

  // FV-09：本指令（在飞的数据类向量 uop）是否有元素饱和。vec_top 的累积在下一次
  //   grant 清零，故必须用「在飞类别」门控，避免 vf/vmem/vred 期间透出上一条的值。
  //   CSR 侧的 sticky（vxsat 位）由 vec_ctrl 做（core_top 用合法完成拍折入）。
  assign o_vxsat = inflight_q && !is_vmem_live && !is_vf_live && !is_vred_live &&
                   vtop_vxsat;



`ifndef SYNTHESIS
  // ---- 断言：契约自检 ----------------------------------------------------
  always_ff @(posedge clk) begin
    if (rst_n) begin
      // 单条在飞：在飞期间不得接受新项（vec_top 自身也只收 idle，双保险）
      if (vu_valid_i && vu_ready_o && !vu_illegal && inflight_q)
        $error("vu_exec: grant while in-flight");
      // 完成项与在飞 tag 一致（非法项走 exc_fire 路径，不在本判据内）
      if (done_eff && !done_flush_kill && (wb_tag_o != inflight_tag_q))
        $error("vu_exec: done tag mismatch %0d != %0d", wb_tag_o, inflight_tag_q);
      // 记分板：写的 VR 必在 grant 拍锁存的写组内
      if ((vtop_wr_en || vmem_ld_wr) &&
          !wmask_q[wr_eff_addr])
        $error("vu_exec: VR write outside granted group addr=%0d", wr_eff_addr);
    end
  end
`endif

endmodule
