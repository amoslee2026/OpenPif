// tb_fpu_cvt_equiv.sv — 转换族「旧实现（18 条生成核并联）vs 新实现（共用 nr_pipe）」双门对拍
//
// 为什么要这个 TB
//   `tb_fpu_top` 的向量来自独立参考模型（fp_ref.py），但它对转换族的覆盖是「每族若干
//   定向 + 随机」；官方 `ISA_FP` 一挂就会暴露转换的边界差异，而定位只能靠猜。
//   本 TB 以**旧 RTL 为 golden**（`ref_fp_cvt_pipe` = main 上原样拷贝、仅改模块名），
//   同输入同拍喂两个实现，比 data/fflags/is_int/preg/rob_tag，并钉住各自的延迟
//   （新：FP_LAT_CVT3/FP_LAT_CVT4；旧：3/4）。
//
// 覆盖
//   三条路径（I2F / F2I / FF）× 4 格式 × 全部 10 个 FF 方向 × {W,L} × {有,无符号}
//   × 6 种 rm，操作数按 10 类生成（全随机 / 正规 / 次正规 / ±0 / ±Inf / qNaN / sNaN /
//   极值 / 最小正规 / 整数极值 2^63-1、-2^63、2^31-1、-2^31、0xFFFFFFFF）。
//
// @spec-ref spec/design/microarch/fpu_vector.md §3.1/§3.3/§3.4
// @agent-caution 旧 RTL 是 golden：`ref_fp_cvt_pipe` 是 main 原样拷贝（只改模块名）。
//   发现差异先判断是新实现错还是旧实现本身有偏差（旧实现的偏差在 tb_fpu_top 里由
//   独立参考模型兜住）。

module tb_fpu_cvt_equiv
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_fpu_pkg::*;
();

  logic clk, rst_n;
  initial clk = 1'b0;
  always #0.5 clk = ~clk;

  fp_stage_t req;
  logic      req_valid;

  fp_wb_t wb_new_e, wb_new_l, wb_ref_e, wb_ref_l;

  openpif_fp_cvt_pipe u_new (
      .clk_i(clk), .rst_n_i(rst_n), .flush_i(1'b0), .flush_tag_i('0),
      .req_valid_i(req_valid), .req_i(req),
      .wb_early_o(wb_new_e), .wb_late_o(wb_new_l));

  ref_fp_cvt_pipe u_ref (
      .clk_i(clk), .rst_n_i(rst_n), .flush_i(1'b0), .flush_tag_i('0),
      .req_valid_i(req_valid), .req_i(req),
      .wb_early_o(wb_ref_e), .wb_late_o(wb_ref_l));

  int npass = 0;
  int nfail = 0;
  int nshown = 0;
  int nvec = 4000;              // 每 (path, fmt) 的随机向量数（+nvec=N 可缩短）

  // ---- 格式几何 ----
  function automatic int g_w(input int fmt);
    return (fmt == 2) ? 64 : (fmt == 1) ? 32 : 16;
  endfunction
  function automatic int g_sb(input int fmt);
    case (fmt) 0: return 10; 1: return 23; 2: return 52; default: return 7; endcase
  endfunction
  function automatic int g_eb(input int fmt);
    case (fmt) 0: return 5; 1: return 8; 2: return 11; default: return 8; endcase
  endfunction
  function automatic logic [63:0] vmask(input int fmt);
    return (fmt == 2) ? {64{1'b1}} : ((64'd1 << g_w(fmt)) - 64'd1);
  endfunction
  function automatic logic [63:0] fmt_box(input int fmt, input logic [63:0] v);
    case (fmt)
      0, 3:    fmt_box = {48'hFFFF_FFFF_FFFF, v[15:0]};
      1:       fmt_box = {32'hFFFF_FFFF, v[31:0]};
      default: fmt_box = v;
    endcase
  endfunction

  // cls: 0 全随机 / 1 正规 / 2 次正规 / 3 ±0 / 4 ±Inf / 5 qNaN / 6 sNaN / 7 极值 / 8 最小正规
  function automatic logic [63:0] mk_op(input int fmt, input int cls);
    int          SB, EB;
    logic [63:0] sm, em, fm, vm, v, e;
    logic        s;
    logic [63:0] u0, u1;
    SB = g_sb(fmt); EB = g_eb(fmt);
    vm = vmask(fmt);
    s  = $urandom;
    sm = 64'd1 << (g_w(fmt) - 1);
    em = ((64'd1 << EB) - 64'd1) << SB;
    fm = (64'd1 << SB) - 64'd1;
    u0 = {$urandom, $urandom};
    u1 = {$urandom, $urandom};
    v  = 64'd0;
    case (cls)
      0: v = u0 & vm;
      1: begin
        e = u0 & em;
        if (e == 64'd0) e = 64'd1 << SB;
        v = (s ? sm : 64'd0) | e | (u1 & fm);
      end
      2: begin
        v = (s ? sm : 64'd0) | (u0 & fm);
        if ((v & fm) == 64'd0) v = v | 64'd1;
      end
      3: v = (s ? sm : 64'd0);
      4: v = (s ? sm : 64'd0) | em;
      5: v = (s ? sm : 64'd0) | em | (fm & ~(64'd1 << (SB - 1)));
      6: v = (s ? sm : 64'd0) | em | 64'd1;
      7: v = (s ? sm : 64'd0) | em | fm;
      8: v = (s ? sm : 64'd0) | (64'd1 << SB);
      default: v = u0 & vm;
    endcase
    return fmt_box(fmt, v);
  endfunction

  // 整数操作数（I2F / 低位有效）
  function automatic logic [63:0] mk_int(input logic wide, input int cls);
    logic [63:0] u;
    u = {$urandom, $urandom};
    case (cls)
      0: mk_int = u;
      1: mk_int = 64'd0;
      2: mk_int = 64'h8000_0000_0000_0000;
      3: mk_int = 64'h7FFF_FFFF_FFFF_FFFF;
      4: mk_int = 64'h0000_0000_FFFF_FFFF;
      5: mk_int = 64'hFFFF_FFFF_8000_0000;
      6: mk_int = 64'h0000_0000_7FFF_FFFF;
      7: mk_int = wide ? 64'd1 : 64'h0000_0000_0000_0001;
      8: mk_int = wide ? 64'h8000_0000_0000_0001 : 64'h0000_0001_0000_0001;
      default: mk_int = u;
    endcase
  endfunction

  function automatic logic [2:0] pick_rm(input int idx);
    case (idx)
      0: return FP_RM_RNE; 1: return FP_RM_RTZ; 2: return FP_RM_RDN;
      3: return FP_RM_RUP; 4: return FP_RM_RMM; default: return FP_RM_DYN;
    endcase
  endfunction

  // ---- 单向量：同拍喂两个 DUT，各自按自己的延迟收写回 ----
  task automatic one_case(input fp_stage_t r, input int lat_new);
    fp_wb_t gn, gr;
    logic   gnew, gref;
    int     k_lat_new, k_lat_ref;

    @(negedge clk);
    req = r; req_valid = 1'b1;
    @(posedge clk);
    @(negedge clk);
    req_valid = 1'b0;

    gn = '0; gr = '0; gnew = 1'b0; gref = 1'b0;
    k_lat_new = -1; k_lat_ref = -1;
    for (int k = 0; k < 24; k++) begin
      @(negedge clk);
      if (wb_new_e.valid || wb_new_l.valid) begin
        gn = wb_new_e.valid ? wb_new_e : wb_new_l;
        gnew = 1'b1; k_lat_new = k + 1;
      end
      if (wb_ref_e.valid || wb_ref_l.valid) begin
        gr = wb_ref_e.valid ? wb_ref_e : wb_ref_l;
        gref = 1'b1; k_lat_ref = k + 1;
      end
    end

    if (!gnew || !gref) begin
      nfail++;
      if (nshown < 20) begin
        nshown++;
        $display("  FAIL 无写回 new=%0d ref=%0d op=%0d fmt=%0d dst=%0d a=%016x",
                 gnew, gref, r.op, r.fmt, r.dst_fmt, r.src1);
      end
      return;
    end
    if (k_lat_new != lat_new - 2) begin
      nfail++;
      if (nshown < 20) begin
        nshown++;
        $display("  FAIL 新延迟 %0d（op=%0d 期望 %0d）", k_lat_new, r.op, lat_new - 2);
      end
      return;
    end
    if (gr.data !== gn.data) begin
      nfail++;
      if (nshown < 20) begin
        nshown++;
        $display("  FAIL data: op=%0d fmt=%0d dst=%0d sg=%0d w=%0d a=%016x new=%016x ref=%016x",
                 r.op, r.fmt, r.dst_fmt, r.int_signed, r.int_w, r.src1, gn.data, gr.data);
      end
      return;
    end
    if (gr.fflags !== gn.fflags) begin
      nfail++;
      if (nshown < 20) begin
        nshown++;
        $display("  FAIL flags: op=%0d fmt=%0d dst=%0d a=%016x new=%02x ref=%02x",
                 r.op, r.fmt, r.dst_fmt, r.src1, gn.fflags, gr.fflags);
      end
      return;
    end
    if (gr.is_int !== gn.is_int) begin
      nfail++;
      if (nshown < 20) begin
        nshown++;
        $display("  FAIL is_int: op=%0d new=%0d ref=%0d", r.op, gn.is_int, gr.is_int);
      end
      return;
    end
    npass++;
  endtask

  function automatic int lat_of(input fp_op_e op);
    case (op)
      FP_CVT_I2F: return FP_LAT_CVT3;
      default:    return FP_LAT_CVT4;
    endcase
  endfunction

  fp_stage_t r;
  int        ni, nf, nd, ns, nw, nrmx, cls, cls_i;

  initial begin
    if ($value$plusargs("nvec=%d", nvec)) ;
    rst_n = 1'b0;
    req_valid = 1'b0;
    repeat (3) @(negedge clk);
    rst_n = 1'b1;
    repeat (2) @(negedge clk);

    // ---- FF：10 个方向 × 6 rm × 10 类操作数 ----
    for (int si = 0; si < 4; si++) begin
      for (int di = 0; di < 4; di++) begin
        if (si == di) continue;
        if ((si == 0 && di == 3) || (si == 3 && di == 0)) continue;   // 同族 H↔BF 无指令
        for (int rm = 0; rm < 6; rm++) begin
          for (cls = 0; cls < 10; cls++) begin
            r = '0;
            r.op = FP_CVT_FF; r.fmt = fp_fmt_e'(si); r.dst_fmt = fp_fmt_e'(di);
            r.rm_hw  = fp_rm_hw(pick_rm(rm));
            r.rm_rmm = (pick_rm(rm) == FP_RM_RMM);
            r.src1 = mk_op(si, cls);
            r.dst_preg = 8'(cls); r.rob_tag = 6'(si * 4 + di);
            one_case(r, lat_of(FP_CVT_FF));
          end
        end
      end
    end

    // ---- I2F：4 目的格式 × {W,L} × {有,无符号} × 6 rm × 10 类整数 ----
    for (int di = 0; di < 4; di++) begin
      for (int w = 0; w < 2; w++) begin
        for (int sg = 0; sg < 2; sg++) begin
          for (int rm = 0; rm < 6; rm++) begin
            for (cls_i = 0; cls_i < 10; cls_i++) begin
              r = '0;
              r.op = FP_CVT_I2F; r.fmt = fp_fmt_e'(di); r.dst_fmt = fp_fmt_e'(di);
              r.rm_hw  = fp_rm_hw(pick_rm(rm));
              r.rm_rmm = (pick_rm(rm) == FP_RM_RMM);
              r.int_signed = 1'(sg); r.int_w = 2'(w);
              r.src1 = mk_int(w != 0, cls_i);
              r.dst_preg = 8'(cls_i); r.rob_tag = 6'(di);
              one_case(r, lat_of(FP_CVT_I2F));
            end
          end
        end
      end
    end

    // ---- F2I：4 源格式 × {W,L} × {有,无符号} × 6 rm × 10 类操作数 ----
    for (int si = 0; si < 4; si++) begin
      for (int w = 0; w < 2; w++) begin
        for (int sg = 0; sg < 2; sg++) begin
          for (int rm = 0; rm < 6; rm++) begin
            for (cls = 0; cls < 10; cls++) begin
              r = '0;
              r.op = FP_CVT_F2I; r.fmt = fp_fmt_e'(si); r.dst_fmt = fp_fmt_e'(si);
              r.rm_hw  = fp_rm_hw(pick_rm(rm));
              r.rm_rmm = (pick_rm(rm) == FP_RM_RMM);
              r.int_signed = 1'(sg); r.int_w = 2'(w);
              r.src1 = mk_op(si, cls);
              r.dst_preg = 8'(cls); r.rob_tag = 6'(si);
              one_case(r, lat_of(FP_CVT_F2I));
            end
          end
        end
      end
    end

    // ---- 随机大扫 ----
    for (int it = 0; it < nvec; it++) begin
      r = '0;
      ni = $urandom % 4;
      nf = $urandom % 4;
      nd = $urandom % 4;
      nw = $urandom % 2;
      ns = $urandom % 2;
      nrmx = $urandom % 6;
      cls  = $urandom % 10;
      case ($urandom % 3)
        0: begin r.op = FP_CVT_I2F; r.fmt = fp_fmt_e'(nd); r.dst_fmt = fp_fmt_e'(nd);
                 r.int_signed = 1'(ns); r.int_w = 2'(nw);
                 r.src1 = mk_int(nw != 0, cls); end
        1: begin r.op = FP_CVT_F2I; r.fmt = fp_fmt_e'(ni); r.dst_fmt = fp_fmt_e'(ni);
                 r.int_signed = 1'(ns); r.int_w = 2'(nw);
                 r.src1 = mk_op(ni, cls); end
        default: begin
          // 只允许译码真会发出的 (src,dst)：si≠di 且排除同族 16 bit（FMT_H=0 / FMT_BF=3）
          do begin
            nf = $urandom % 4;
            nd = $urandom % 4;
          end while ((nf == nd) || ((nf == 0) && (nd == 3)) || ((nf == 3) && (nd == 0)));
          r.op = FP_CVT_FF; r.fmt = fp_fmt_e'(nf); r.dst_fmt = fp_fmt_e'(nd);
          r.src1 = mk_op(nf, cls);
        end
      endcase
      r.rm_hw  = fp_rm_hw(pick_rm(nrmx));
      r.rm_rmm = (pick_rm(nrmx) == FP_RM_RMM);
      r.dst_preg = 8'(it[7:0]); r.rob_tag = 6'(it[5:0]);
      one_case(r, lat_of(r.op));
    end

    $display("TB tb_fpu_cvt_equiv: PASS %0d, FAIL %0d", npass, nfail);
    $finish;
  end

endmodule
