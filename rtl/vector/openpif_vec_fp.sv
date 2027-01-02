// openpif_vec_fp.sv — 向量 FP 执行单元（S5 切片 1：FALU/MUL/FMA 族，元素串行）
//
// 范围（fpu_vector.md §5/§6；M4 = V+Zve64d 的 FP32/64 子集）：
//   实现（.vv 形式）：vfadd/vfsub/vfmin/vfmax/vfsgnj(.n/.x)/vfmul/vfmacc 族 8 形/
//   vmfeq/vmfne/vmflt/vmfle（写 v0 掩码位）。
//   复用标量核（fpu_vector.md §1「vec 复用 openpif_fma 的 64-bit 尾数核心」）：
//     · FALU 族 → openpif_fp_add_pipe（ADD/SUB/MIN/MAX/SGNJ/CMP）；
//     · MUL/FMA 族 → openpif_fp_fma_pipe（neg_prod/neg_add 覆盖 vfmacc 8 形）。
//   元素**串行**：每元素 3–4 拍（管道单飞，在飞即背压）。与 §6 表（4 元素/拍）
//   的吞吐偏差登记 as-built——功能正确性优先，提速留后续切片。
//
// 本切片**不做**（decode 保持非法，cause 2 + mtval）：.vf 形式（需要 FP PRF
//   标量读口——core 侧接线走 VectorMem diff）、vfdiv/vfrdiv/vfsqrt（FDSU 定序
//   单独切片）、vfw* 宽化、vfcvt*（cvt pipe）、vfmv.v.f/vfmerge（.vf 同因）、
//   vfmv.f.f（标量搬移走标量 FPU）。e8/e16 的 FP（Zvf/h）不在 M4 范围。
//
// 语义（RVV 1.0 §14）：
//   · 元素窗口/tail/mask 同整型口径（§5）：体部掩码关断（vm=0 且 v0=0）**不
//     参与**（不进管道、不产生 fflags），写保留旧值（o_elem_valid=0）；尾部
//     vta=1 填全 1（结果合成已置 FFFF、valid=1）/ vta=0 保留（valid=0）。
//   · vfcmp：结果写 v0 的扁平位（体部 = 谓词；体部掩掉 = vma；尾部 = vta）。
//   · fflags：全部**参与**元素的 NV/DZ/OF/UF/NX 按位或，随片完成输出。
//   · rm：调用方给**已解析**的 rm_hw/rm_rmm（fpu_top 同口径；frm=111 由 CSR 解析）。
//
// @spec-ref spec/design/microarch/fpu_vector.md §5/§6
// @spec-ref RVV 1.0 §14（vf 算术/比较）、§5（tail/mask）、§12（fflags）
// @spec-ref spec/design/microarch/rvv.md 附录 A-6
module openpif_vec_fp
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_vec_alu_pkg::*;
  import openpif_fpu_pkg::*;
#(
    parameter int VLEN_P = VLEN
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        flush_i,          // 已按年龄门控（在飞比 flush 点年轻才置 1）
    input  logic [7:0]  flush_tag_i,      // 取消点（管道 tag-kill 用）

    // ---- 发射快照 ----------------------------------------------------------
    input  logic        i_req_valid,
    output logic        o_req_ready,      // idle 且管道空
    input  logic [7:0]  i_rob_tag,        // 管道 tag-kill 的年龄键
    input  logic [4:0]  i_fp_op,          // fpu_pkg::fp_op_e
    input  logic [1:0]  i_cmp_sel,        // 0=eq 1=lt 2=le
    input  logic        i_cmp_neg,        // vmfne：谓词取反
    input  logic        i_neg_prod,       // FMA：乘积取负
    input  logic        i_neg_add,        // FMA：加数取负
    input  logic        i_int_signed,     // vfcvt：整数侧符号
    input  logic [1:0]  i_int_w,          // vfcvt：整数宽（0=W 1=L，向量口径 = SEW）
    input  logic        i_rm_rtz,         // vfcvt.rtz：舍入强制 RTZ
    input  logic        i_vm,
    input  logic [2:0]  i_vsew,           // 2=e32 3=e64（其它由 decode 判非法）
    input  logic [2:0]  i_vlmul,
    input  logic        i_vta,
    input  logic        i_vma,
    input  logic [7:0]  i_vl,
    input  logic [7:0]  i_vstart,
    input  logic [127:0] i_v0,
    input  logic [127:0] i_vd_old,        // 本片 vd 旧值（FMA src3 / 保留合成）
    input  logic [127:0] i_vs2_data,      // 本片 vs2（主操作数 a）
    input  logic [127:0] i_vs1_data,      // 本片 vs1（b 操作数）
    // ---- S5 切片 2b：.vf 标量源 / 交换 / FMA add 族 --------------------
    input  logic [63:0] i_scalar_fp,      // f[rs1]（FP PRF 装箱原样，单拍值）
    input  logic        i_vf,             // 1 = .vf（b 操作数 = 标量广播）
    input  logic        i_vf_swap,        // 1 = 交换 a/b（vfrsub/vfrdiv/vmfgt）
    input  logic        i_fma_add,        // 1 = FMA add 族（乘积=vd×vs1，加数=vs2）
    input  logic [1:0]  i_rm_hw,
    input  logic        i_rm_rmm,

    // ---- 片结果（元素粒度；调用方按元素号合成 VR/v0 字节）------------------
    output logic [3:0][63:0] o_elem_data,   // [e] = 元素结果（e32 取 [31:0]）
    output logic [3:0]  o_elem_valid,       // 1 = 该元素有结果落笔（体部参与或 vta/agn 填充）
    output logic        o_cmp_wr,           // 1 = vfcmp：v0 位合成有效
    output logic [3:0]  o_cmp_bits,         // v0 本片位（e32 用 [3:0]、e64 用 [1:0]）
    output logic [4:0]  o_fflags,           // 本片累计（NV/DZ/OF/UF/NX 或）
    output logic        o_slice_done,       // 本片全部元素完成（o_elem_* 有效）
    output logic        o_group_done,       // 最后一片完成（调用方收 done）
    output logic [2:0]  o_slice,            // 当前片号（调用方切 VR 读地址）
    output logic [7:0]  o_base_elem,        // 当前片首元素号（v0 位基）
    input  logic        i_slice_ack         // 调用方收本片（推进/收尾）
);

  // ---- 快照 --------------------------------------------------------------
  logic        busy_q;
  logic [4:0]  fp_op_q;
  logic [1:0]  cmp_sel_q;
  logic        cmp_neg_q, neg_prod_q, neg_add_q;
  logic        int_signed_q, rm_rtz_q;
  logic [1:0]  int_w_q;
  logic        vm_q, vta_q, vma_q;
  logic        vf_q, vf_swap_q, fma_add_q;
  logic [63:0] scalar_q;
  logic [2:0]  sew_q;
  logic [7:0]  vl_q, vstart_q, base_elem_q;
  logic [127:0] v0_q, vs1_q, vs2_q, vd_old_q;
  logic [1:0]  rm_hw_q;
  logic        rm_rmm_q;
  logic [2:0]  slice_q;
  logic [3:0]  nslice_q;
  logic [2:0]  k_issued;                  // 下一个可**发射**的元素（体部未掩码才发）
  logic [2:0]  k_done;                    // 下一个待**落定**的元素（rsp 或 keep 合成）
  /* verilator lint_off UNUSEDSIGNAL */
  // req_k_q[2] 不进 [3:0] 结果阵列索引（片内元素 ≤4 ⇒ 只用 [1:0]），指针位宽
  // 与 k_issued/k_done 对齐保留。
  logic [2:0]  req_k_q;                   // 在飞请求的元素号
  /* verilator lint_on UNUSEDSIGNAL */
  logic        rsp_wait_q;
  logic        slice_done_q;
  logic [4:0]  fflags_q;
  logic [3:0][63:0] elem_q;               // 本片结果
  logic [3:0]  elem_valid_q;
  logic        cmp_wr_q;
  logic [3:0]  cmp_bits_q;

  // 片内元素数：e32=4、e64=2（VLEN=128）；元素号/指针统一 3 bit 位宽
  localparam logic [2:0] ELEMS_M1_E32 = 3'd3;
  localparam logic [2:0] ELEMS_M1_E64 = 3'd1;
  logic [2:0] elems_m1;
  assign elems_m1 = (sew_q == 3'd2) ? ELEMS_M1_E32 : ELEMS_M1_E64;
  logic [7:0] elems;
  assign elems = (sew_q == 3'd2) ? 8'd4 : 8'd2;

  // 片内窗口：组内元素号 [max(vstart,base), min(vl, base+elems)) 的片内偏移。
  // 先在 8 bit 域 clamp 到 [0, elems]，再收窄（直接 3'() 截断 8 bit 值是
  // lint 噪声源——2026-12-02 WIDTHTRUNC 实测）。
  logic [2:0] win_lo_in, win_hi_in;
  logic       slice_empty;
  always_comb begin
    logic [7:0] lo, hi;
    lo = (vstart_q > base_elem_q) ? (vstart_q - base_elem_q) : 8'd0;
    hi = ((vl_q - base_elem_q) > elems) ? elems : (vl_q - base_elem_q);
    slice_empty = (vstart_q >= (base_elem_q + elems)) || (vl_q <= base_elem_q);
    win_lo_in = (lo > elems) ? elems_m1 : lo[2:0];
    win_hi_in = (hi > elems) ? 3'(elems) : hi[2:0];
  end

  // 元素属性按号取（发射/落定两指针共用）
  function automatic logic elem_masked_f(input logic [2:0] k);
    elem_masked_f = !vm_q && !v0_q[32'(base_elem_q) + 32'(k)];
  endfunction
  function automatic logic elem_body_f(input logic [2:0] k);
    elem_body_f = !slice_empty && (k >= win_lo_in) && (k < win_hi_in);
  endfunction
  logic issue_elig;                        // k_issued 指向「要进管道」的元素
  logic done_eq_issue;                     // 落定指针追平发射指针（头是 keep 元素）
  assign issue_elig = busy_q && elem_body_f(k_issued) && !elem_masked_f(k_issued);
  assign done_eq_issue = (k_done == k_issued);

  assign o_req_ready = !busy_q;

  // ---- FP 管道 -----------------------------------------------------------
  logic       add_pipe_busy, fdsu_pipe_busy;
  fp_wb_t     add_wb, fma_wb, cvt_wb_early, cvt_wb_late, fdsu_wb;
  fp_stage_t  fp_req;
  fp_fmt_e    fmt_q;
  assign fmt_q = (sew_q == 3'd3) ? FMT_D : FMT_S;

  // 元素源按标量 fp PRF 的**装箱**口径交管道：fp32 高 32 位补 FFFF（.unpack
  // 对 S 只读低 32 位，但装箱不一致会被 H/BF 路径的盒检查误判——2026-12-02
  // tb_vec_fp 实测 vfsub 未装箱源出 qNaN）。
  function automatic logic [63:0] elem_bits(input logic [127:0] v, input logic [2:0] idx);
    elem_bits = (sew_q == 3'd2) ? {32'hFFFF_FFFF, v[32*int'(idx) +: 32]}
                                : v[64*int'(idx[0]) +: 64];
  endfunction

  logic [63:0] src_a, src_b, src_c;
  logic [63:0] vs2_e, vs1_e, vd_e, scalar_e;
  logic        use_sel;                  // vfmerge.vfm / vfmv.v.f：纯选择，不进管道
  assign use_sel = (fp_op_q == UOP_FP_VEC_MERGE) || (fp_op_q == UOP_FP_VEC_MV);
  always_comb begin
    vs2_e    = elem_bits(vs2_q, k_issued);
    vs1_e    = elem_bits(vs1_q, k_issued);
    vd_e     = elem_bits(vd_old_q, k_issued);
    // 标量装箱口径与管道源一致：e32 补 FFFF 上半（FP PRF 存的就是装箱值，
    // 这里按 SEW 再规范化一次，防 32 位寄存器写入未装箱值）
    scalar_e = (sew_q == 3'd2) ? {32'hFFFF_FFFF, scalar_q[31:0]} : scalar_q;
    if (use_sel) begin
      src_a = vs2_e;
      src_b = scalar_e;
      src_c = vd_e;
    end else if (fma_add_q) begin
      // add 族：vd = (vd × vs1) + vs2（.vf：vs1 → 标量）
      src_a = vd_e;
      src_b = vf_q ? scalar_e : vs1_e;
      src_c = vs2_e;
    end else begin
      // macc 族 / 算术：a = vs2, b = scalar(.vf) 或 vs1(.vv)
      src_a = (!vf_q || !vf_swap_q) ? vs2_e : scalar_e;
      src_b = !vf_q ? vs1_e : (vf_swap_q ? vs2_e : scalar_e);
      src_c = vd_e;
    end
  end

  always_comb begin
    fp_req.op         = fp_op_e'(fp_op_q);
    fp_req.fmt        = fmt_q;
    fp_req.dst_fmt    = fmt_q;
    fp_req.cmp_sel    = cmp_sel_q;
    fp_req.int_signed = int_signed_q;
    fp_req.int_w      = int_w_q;
    // vfcvt.rtz.*：舍入强制 RTZ（RVV §14.3；其余按调用方解析的 frm 口径）
    fp_req.rm_hw      = rm_rtz_q ? 2'd1 : rm_hw_q;   // RTZ = 2'b01（FP_RM_RTZ 数值）
    fp_req.rm_rmm     = rm_rmm_q;
    fp_req.neg_prod   = neg_prod_q;
    fp_req.neg_add    = neg_add_q;
    fp_req.src1       = src_a;
    fp_req.src2       = src_b;
    fp_req.src3       = src_c;
    fp_req.dst_preg   = '0;
    fp_req.rob_tag    = i_rob_tag;
  end

  logic use_fma, use_fdsu, use_cvt;
  assign use_fma  = (fp_op_q == 5'(FP_MUL)) || (fp_op_q == 5'(FP_FMA));
  // S5 切片 2：除/开方 → FDSU 定序器（单飞背压，H/S/D ≈ 8/10/20 拍每元素）；
  // 转换 → cvt pipe（全流水）。FF 跨格式转换（FP_CVT_FF）留后续切片。
  assign use_fdsu = (fp_op_q == 5'(FP_DIV)) || (fp_op_q == 5'(FP_SQRT));
  assign use_cvt  = (fp_op_q == 5'(FP_CVT_I2F)) || (fp_op_q == 5'(FP_CVT_F2I));
  /* verilator lint_off UNUSEDSIGNAL */
  // pipe_wb 的装箱上半（fp32 结果高 32 位）与 is_int 位本单元不消费
  //（vfcmp 只取 data[0]，数据类取 [63:0] 装箱原样写 VR）。
  fp_wb_t pipe_wb;
  /* verilator lint_on UNUSEDSIGNAL */
  logic   pipe_busy;
  // 管道请求**只在发射分支拍**有效（issue_elig && !pipe_busy）：无此门时，
  // keep/落定拍也会向管道漏发请求（窗尾元素被重复计算、真请求的响应被
  // 张冠李戴——2026-12-02 tb_vec_fp 实测 T2 全错的根源）。
  logic issue_cycle;
  assign issue_cycle = busy_q && !rsp_wait_q && !slice_done_q &&
                       issue_elig && !pipe_busy;
  // 管道占用：FMA/CVT 全流水（恒可收）；ADD 11 拍、FDSU 8–20 拍（busy 反压）
  assign pipe_busy = use_sel  ? 1'b0 :
                     use_fma  ? 1'b0 :
                     use_cvt  ? 1'b0 :
                     use_fdsu ? fdsu_pipe_busy : add_pipe_busy;
  always_comb begin
    pipe_wb = add_wb;
    if (use_fma)       pipe_wb = fma_wb;
    else if (use_cvt)  pipe_wb = (fp_op_q == 5'(FP_CVT_I2F)) ? cvt_wb_early
                                                             : cvt_wb_late;
    // cvt 口径随 fpu_top：I2F 走 early 口、FF/F2I 走 late 口
    else if (use_fdsu) pipe_wb = fdsu_wb;
  end
  logic pipe_rsp;
  assign pipe_rsp = rsp_wait_q && pipe_wb.valid;

  // ---- 请求寄存器化：管道请求经 fp_req_q 一拍寄存（发射拍锁存快照+操作数，
  //      req_valid 下一拍才拉高）——消除「fp_req 组合随 k_issued 推进而变、
  //      管道在发射沿采到下一元素」的时序歧义（2026-12-02 tb_vec_fp T4 实测
  //      vfmacc 源错位出 NaN）。代价：每元素 +1 拍。
  fp_stage_t fp_req_q;
  logic      rsp_wait_d_q;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      fp_req_q     <= '0;
      rsp_wait_d_q <= 1'b0;
    end else if (flush_i) begin
      fp_req_q     <= '0;
      rsp_wait_d_q <= 1'b0;
    end else begin
      fp_req_q     <= fp_req;
      rsp_wait_d_q <= issue_cycle;
    end
  end

  openpif_fp_add_pipe u_add_pipe (
      .clk_i(clk), .rst_n_i(rst_n),
      .flush_i(flush_i), .flush_tag_i(flush_tag_i),
      .req_valid_i(rsp_wait_d_q && !use_fma && !use_fdsu && !use_cvt), .req_i(fp_req_q),
      .wb_o(add_wb), .busy_o(add_pipe_busy)
  );

  // ---- S5 切片 2：FDSU（vfdiv/vfsqrt，单飞背压）+ cvt pipe（vfcvt 6 形）----
  openpif_fdsu u_fdsu (
      .clk_i(clk), .rst_n_i(rst_n),
      .flush_i(flush_i), .flush_tag_i(flush_tag_i),
      .req_valid_i(rsp_wait_d_q && use_fdsu), .req_ready_o(),
      .req_i(fp_req_q),
      .wb_o(fdsu_wb), .busy_o(fdsu_pipe_busy)
  );

  // cvt pipe 全流水（无 busy）；早口本单元不用（只收末口定值）
  openpif_fp_cvt_pipe u_cvt_pipe (
      .clk_i(clk), .rst_n_i(rst_n),
      .flush_i(flush_i), .flush_tag_i(flush_tag_i),
      .req_valid_i(rsp_wait_d_q && use_cvt), .req_i(fp_req_q),
      .wb_early_o(cvt_wb_early), .wb_late_o(cvt_wb_late)
  );

  // FMA 通路是**全流水**（每拍可收），无 busy 反压端口；A-232 旁路提示恒关
  //（向量域无 fp PRF 物理号链式追踪）。
  openpif_fp_fma_pipe u_fma_pipe (
      .clk_i(clk), .rst_n_i(rst_n),
      .flush_i(flush_i), .flush_tag_i(flush_tag_i),
      .req_valid_i(rsp_wait_d_q && use_fma), .req_i(fp_req_q),
      .wb_o(fma_wb),
      .acc_hint_i(1'b0), .src3_preg_i('0)
  );

  // ---- 片结果输出 --------------------------------------------------------
  assign o_elem_data  = elem_q;
  assign o_elem_valid = elem_valid_q;
  assign o_cmp_wr     = cmp_wr_q;
  assign o_cmp_bits   = cmp_bits_q;
  assign o_fflags     = fflags_q;
  assign o_slice_done = slice_done_q;
  assign o_group_done = slice_done_q && (int'(slice_q) == int'(nslice_q) - 1);
  assign o_slice      = slice_q;
  assign o_base_elem  = base_elem_q;

  // ---- 拍序 --------------------------------------------------------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      busy_q   <= 1'b0;
      req_k_q  <= 3'd0;
    end else if (flush_i) begin
      busy_q       <= 1'b0;
      rsp_wait_q   <= 1'b0;
      slice_done_q <= 1'b0;
    end else if (!busy_q) begin
      if (i_req_valid && o_req_ready) begin
        k_issued     <= 3'd0;
        k_done       <= 3'd0;
        busy_q       <= 1'b1;
        fp_op_q      <= i_fp_op;
        cmp_sel_q    <= i_cmp_sel;
        cmp_neg_q    <= i_cmp_neg;
        neg_prod_q   <= i_neg_prod;
        neg_add_q    <= i_neg_add;
        int_signed_q <= i_int_signed;
        int_w_q      <= i_int_w;
        rm_rtz_q     <= i_rm_rtz;
        vm_q         <= i_vm;
        vf_q         <= i_vf;
        vf_swap_q    <= i_vf_swap;
        fma_add_q    <= i_fma_add;
        scalar_q     <= i_scalar_fp;
        vta_q        <= i_vta;
        vma_q        <= i_vma;
        sew_q        <= i_vsew;
        vl_q         <= i_vl;
        vstart_q     <= i_vstart;
        v0_q         <= i_v0;
        vs1_q        <= i_vs1_data;
        vs2_q        <= i_vs2_data;
        vd_old_q     <= i_vd_old;
        rm_hw_q      <= i_rm_hw;
        rm_rmm_q     <= i_rm_rmm;
        slice_q      <= 3'd0;
        nslice_q     <= (i_vlmul == 3'd1) ? 4'd2 :
                        (i_vlmul == 3'd2) ? 4'd4 :
                        (i_vlmul == 3'd3) ? 4'd8 : 4'd1;
        base_elem_q  <= 8'd0;
        rsp_wait_q   <= 1'b0;
        slice_done_q <= 1'b0;
        fflags_q     <= 5'd0;
        elem_q       <= '0;
        elem_valid_q <= '0;
        cmp_wr_q     <= 1'b0;
        cmp_bits_q   <= '0;
      end
    end else if (slice_done_q) begin
      if (i_slice_ack) begin
        slice_done_q <= 1'b0;
        if (int'(slice_q) == int'(nslice_q) - 1) begin
          busy_q <= 1'b0;
        end else begin
          slice_q      <= slice_q + 3'd1;
          base_elem_q  <= base_elem_q + elems;
          k_issued     <= 3'd0;
          k_done       <= 3'd0;
          elem_q       <= '0;
          elem_valid_q <= '0;
          cmp_wr_q     <= 1'b0;
          cmp_bits_q   <= '0;
        end
      end
    end else begin
      // 双指针元素循环：k_issued 发射（管道），k_done 落定（rsp/keep）。
      // 落定必须按序：keep 元素只在 k_done 追平 k_issued 时处理（前面没有
      // 在飞管道元素）；否则等 rsp。
      if (rsp_wait_q) begin
        if (pipe_rsp) begin
          rsp_wait_q <= 1'b0;
          fflags_q   <= fflags_q | pipe_wb.fflags;
          if (fp_op_q == 5'(FP_CMP)) begin
            cmp_bits_q[req_k_q[1:0]] <= cmp_neg_q ? !pipe_wb.data[0] : pipe_wb.data[0];
            cmp_wr_q <= 1'b1;
          end else begin
            elem_q[req_k_q[1:0]]       <= pipe_wb.data;
            elem_valid_q[req_k_q[1:0]] <= 1'b1;
          end
          k_done <= k_done + 3'd1;
          if (k_done == elems_m1) slice_done_q <= 1'b1;
        end
      end else if (use_sel && done_eq_issue) begin
        // vfmerge.vfm：体部 = (掩码? 标量 : vs2)；vfmv.v.f：体部 = 标量，
        //   掩掉 = 保留旧值（valid=0）。纯选择，逐元素一拍。
        if (elem_body_f(k_done)) begin
          if (fp_op_q == UOP_FP_VEC_MV) begin
            if (!elem_masked_f(k_done)) begin
              elem_q[k_done[1:0]]       <= scalar_e;
              elem_valid_q[k_done[1:0]] <= 1'b1;
            end
          end else begin
            elem_q[k_done[1:0]]       <= elem_masked_f(k_done) ? vs2_e : scalar_e;
            elem_valid_q[k_done[1:0]] <= 1'b1;
          end
        end
        k_done   <= k_done + 3'd1;
        k_issued <= k_issued + 3'd1;
        if (k_done == elems_m1) slice_done_q <= 1'b1;
      end else if (issue_elig && !pipe_busy) begin
        // 头元素进管道（单飞：rsp 前不办下一个）
        rsp_wait_q <= 1'b1;
        req_k_q    <= k_issued;
        k_issued   <= k_issued + 3'd1;
      end else if (done_eq_issue) begin
        // 头元素 = keep（窗口外/掩掉）：按保留/agnostic 口径落定
        if (fp_op_q == 5'(FP_CMP)) begin
          automatic logic keep;
          keep = v0_q[32'(base_elem_q) + 32'(k_done)];
          if (!elem_body_f(k_done) && vta_q)                        keep = 1'b1;
          else if (elem_body_f(k_done) && elem_masked_f(k_done) && vma_q) keep = 1'b1;
          cmp_bits_q[k_done[1:0]] <= keep;
          cmp_wr_q <= 1'b1;
        end else begin
          if (elem_body_f(k_done) && elem_masked_f(k_done) && vma_q) begin
            elem_q[k_done[1:0]]       <= (sew_q == 3'd2) ? 64'h0000_0000_FFFF_FFFF
                                                       : 64'hFFFF_FFFF_FFFF_FFFF;
            elem_valid_q[k_done[1:0]] <= 1'b1;
          end else if (!elem_body_f(k_done) && vta_q) begin
            elem_q[k_done[1:0]]       <= (sew_q == 3'd2) ? 64'h0000_0000_FFFF_FFFF
                                                       : 64'hFFFF_FFFF_FFFF_FFFF;
            elem_valid_q[k_done[1:0]] <= 1'b1;
          end
          // vta=0：保留旧值 ⇒ valid=0，调用方按 vd_old 合成
        end
        k_done   <= k_done + 3'd1;
        k_issued <= k_issued + 3'd1;
        if (k_done == elems_m1) slice_done_q <= 1'b1;
      end
    end
  end

  // lint：宽化切片的位宽预留
  logic unused_vlenp;
  assign unused_vlenp = ^{1'b0, logic'(VLEN_P[7])};

endmodule
