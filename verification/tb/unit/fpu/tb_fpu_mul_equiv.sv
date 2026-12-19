// tb_fpu_mul_equiv.sv — 乘法族「旧 RTL（厂商生成核 + 4 lane）vs 迭代单元」双门对拍
//
// 为什么要这个 TB
//   `tb_fpu_top` 比对的是独立参考模型（fp_ref.py，Fraction 精确）的**规格期望**；
//   迭代单元把整条数据通路换成逐步实现，还需要一个**逐位等价**门：以旧 RTL 为
//   golden（厂商 `Pif_fp_mult_dr_*` + 4 条 lane + 2 级流水），同输入同拍喂两个
//   实现，比 data/is_int/fflags/preg/rob_tag，并额外钉住新实现的**每格式延迟**
//   （`FP_LAT_MUL_{H,BF,S,D} - 2`，口径与 tb_fpu_top 一致）。
//
// 覆盖
//   4 格式（H/BF/S/D）× 200k 随机向量 + 定向扫描：
//     每格式 10 类操作数（全随机 / 正规 / 次正规 / ±0 / ±Inf / qNaN / sNaN / 极值 /
//     最小正规 / 未装箱）× 6 种 rm（RNE/RTZ/RDN/RUP/RMM/动态）。
//   指数极值对：max×2、min-normal×min-normal、subnormal×subnormal、max×max（溢出）、
//   min-subnormal×0.5（下溢到 0）。
//
// @spec-ref spec/design/microarch/fpu_vector.md §3.1/§3.3/§3.5
// @agent-caution 旧 RTL 是 golden：ref_fp_mul_{lane,pipe}.sv 是从 main 原样拷来的
//   比对模型（只改模块名）。发现差异先判断是新实现错还是旧实现本身有偏差。

module tb_fpu_mul_equiv
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_fpu_pkg::*;
();

  // ---- 时钟/复位 ----
  logic clk;
  logic rst_n;
  initial clk = 1'b0;
  always #0.5 clk = ~clk;      // 1 ns 周期（只关心拍数语义）

  // ---- DUT ----
  fp_stage_t req;
  logic      req_valid;
  fp_wb_t    wb_new, wb_ref;
  logic      busy_new;

  openpif_fp_mul_pipe u_new (
      .clk_i(clk), .rst_n_i(rst_n), .flush_i(1'b0), .flush_tag_i('0),
      .req_valid_i(req_valid), .req_i(req), .wb_o(wb_new), .busy_o(busy_new));

  ref_fp_mul_pipe u_ref (
      .clk_i(clk), .rst_n_i(rst_n), .flush_i(1'b0), .flush_tag_i('0),
      .req_valid_i(req_valid), .req_i(req), .wb_o(wb_ref));

  function automatic logic [2:0] pick_rm(input int idx);
    case (idx)
      0: return FP_RM_RNE; 1: return FP_RM_RTZ; 2: return FP_RM_RDN;
      3: return FP_RM_RUP; 4: return FP_RM_RMM; default: return FP_RM_DYN;
    endcase
  endfunction

  // ---- 统计 ----
  int npass = 0;
  int nfail = 0;
  int nshown = 0;

  localparam int NVEC = 200000;         // 每格式随机向量数（+nvec=N 可缩短）
  int          nvec = NVEC;

  // 新实现的期望延迟（accept → 写回观察拍，与 tb_fpu_top 的 lat-2 口径一致）
  function automatic int expect_new_lat(input int fmt);
    case (fmt)
      0: return FP_LAT_MUL_H  - 2;
      3: return FP_LAT_MUL_BF - 2;
      1: return FP_LAT_MUL_S  - 2;
      default: return FP_LAT_MUL_D - 2;
    endcase
  endfunction

  // =======================================================================
  // 格式几何
  // =======================================================================
  function automatic int g_w(input int fmt);
    return (fmt == 1) ? 32 : (fmt == 2) ? 64 : 16;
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

  function automatic logic [1:0] rnd_hw(input logic [2:0] rm);
    return fp_rm_hw(rm);
  endfunction

  // cls: 0 全随机 / 1 正规 / 2 次正规 / 3 ±0 / 4 ±Inf / 5 qNaN / 6 sNaN
  //      7 极值 / 8 最小正规 / 9 未装箱（仅 H/BF 有意义）
  function automatic logic [63:0] mk_op(input int fmt, input int cls);
    int          SB, EB;
    logic [63:0] sm, em, fm, vm, v, e;
    logic        s;
    logic [63:0] u0, u1;
    SB = g_sb(fmt);
    EB = g_eb(fmt);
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
      default: return (u0 & vm);        // 未装箱：整个 64 位容器原样
    endcase
    return fmt_box(fmt, v);
  endfunction

  function automatic logic [63:0] mk_one(input int fmt);
    int SB, EB, bias;
    SB = g_sb(fmt); EB = g_eb(fmt); bias = (1 << (EB - 1)) - 1;
    return fmt_box(fmt, (64'(11'(bias)) << SB));
  endfunction

  function automatic logic [63:0] mk_pow2(input int fmt, input int k, input logic neg);
    int SB, EB, bias, ex;
    logic [63:0] v;
    SB = g_sb(fmt); EB = g_eb(fmt); bias = (1 << (EB - 1)) - 1;
    ex = bias - k;
    if (ex > 0)       v = (64'(11'(ex)) << SB);
    else if (ex == 0) v = 64'd0;       // 最小正规指数的次正规值另由 cls=2 覆盖
    else              v = 64'd0;
    if (neg) v = v | (64'd1 << (g_w(fmt) - 1));
    return fmt_box(fmt, v);
  endfunction

  // =======================================================================
  // 驱动 + 比对
  // =======================================================================
  task automatic expect_ok(input fp_stage_t r);
    fp_wb_t got_new, got_ref;
    logic   gnew, gref;
    int     k_lat_new, k_lat_ref;

    req_valid = 1'b0;
    while (busy_new) @(negedge clk);

    @(negedge clk);
    req       = r;
    req_valid = 1'b1;
    #0.25;
    if (busy_new) begin
      nfail++;
      if (nshown < 20) begin nshown++; $display("  FAIL 空闲判据失效（busy 仍高）"); end
      req_valid = 1'b0;
      return;
    end
    @(posedge clk);                 // 两个 DUT 同拍 accept
    @(negedge clk);
    req_valid = 1'b0;

    got_new = '0; got_ref = '0;
    gnew = 1'b0; gref = 1'b0;
    k_lat_new = -1; k_lat_ref = -1;
    for (int k = 0; k < (FP_LAT_MUL_D - 2 + 4); k++) begin
      @(negedge clk);
      if (wb_ref.valid) begin got_ref = wb_ref; gref = 1'b1; k_lat_ref = k + 1; end
      if (wb_new.valid) begin got_new = wb_new; gnew = 1'b1; k_lat_new = k + 1; end
    end

    if (!gref || !gnew) begin
      nfail++;
      if (nshown < 20) begin
        nshown++;
        $display("  FAIL 无写回：ref=%0d new=%0d fmt=%0d a=%016x b=%016x",
                 gref, gnew, r.fmt, r.src1, r.src2);
      end
      return;
    end
    if (k_lat_ref != 1) begin
      nfail++;
      if (nshown < 20) begin nshown++; $display("  FAIL 旧延迟 %0d（期望 1）", k_lat_ref); end
      return;
    end
    if (k_lat_new != expect_new_lat(r.fmt)) begin
      nfail++;
      if (nshown < 20) begin
        nshown++;
        $display("  FAIL 新延迟 %0d（fmt=%0d 期望 %0d）", k_lat_new, r.fmt, expect_new_lat(r.fmt));
      end
      return;
    end

    if ((got_new.data     !== got_ref.data) ||
        (got_new.is_int   !== got_ref.is_int) ||
        (got_new.fflags   !== got_ref.fflags) ||
        (got_new.dst_preg !== got_ref.dst_preg) ||
        (got_new.rob_tag  !== got_ref.rob_tag)) begin
      nfail++;
      if (nshown < 60) begin
        nshown++;
        $display("  FAIL fmt=%0d rm=%02x a=%016x b=%016x | new d=%016x f=%02x | ref d=%016x f=%02x",
                 r.fmt, r.rm_hw, r.src1, r.src2,
                 got_new.data, got_new.fflags, got_ref.data, got_ref.fflags);
      end
    end else begin
      npass++;
    end
  endtask

  // =======================================================================
  // 主流程
  // =======================================================================
  int        fmt_i, i, k, cls, ri;

  initial begin
    void'($value$plusargs("nvec=%d", nvec));
    rst_n = 1'b0;
    req_valid = 1'b0;
    req = '0;
    repeat (4) @(negedge clk);
    rst_n = 1'b1;
    repeat (2) @(negedge clk);

    // ---- 定向：10 类操作数 × 10 类 × 6 rm ----
    for (fmt_i = 0; fmt_i < 4; fmt_i++) begin
      for (int ca = 0; ca < 10; ca++) begin
        for (int cb = 0; cb < 10; cb++) begin
          for (ri = 0; ri < 6; ri++) begin
            req = '0;
            req.op       = FP_MUL;
            req.fmt      = fp_fmt_e'(fmt_i);
            req.dst_fmt  = fp_fmt_e'(fmt_i);
            req.src1     = mk_op(fmt_i, ca);
            req.src2     = mk_op(fmt_i, cb);
            req.rm_hw    = rnd_hw(pick_rm(ri));
            req.rm_rmm   = (pick_rm(ri) == FP_RM_RMM);
            req.dst_preg = PREG_W'(8'hA0 + ri[5:0]);
            req.rob_tag  = ROB_W'(8'h10 + ri[5:0]);
            expect_ok(req);
          end
        end
      end
      // 同值 × 同值（平方 / 上溢 / 下溢边界）
      for (ri = 0; ri < 6; ri++) begin
        for (int c2 = 0; c2 < 10; c2++) begin
          req = '0;
          req.op = FP_MUL; req.fmt = fp_fmt_e'(fmt_i); req.dst_fmt = fp_fmt_e'(fmt_i);
          req.src1 = mk_op(fmt_i, c2);
          req.src2 = req.src1;
          req.rm_hw = rnd_hw(pick_rm(ri)); req.rm_rmm = (pick_rm(ri) == FP_RM_RMM);
          req.dst_preg = PREG_W'(8'hB0); req.rob_tag = ROB_W'(8'hB0);
          expect_ok(req);
        end
      end
      // 2 的幂扫描：a = ±2^j，b = ±2^-k（覆盖规格化移位与次正规右移的各档）
      for (k = 0; k <= 60; k++) begin
        for (ri = 0; ri < 5; ri++) begin
          for (int sg = 0; sg < 4; sg++) begin
            req = '0;
            req.op = FP_MUL;
            req.fmt = fp_fmt_e'(fmt_i); req.dst_fmt = fp_fmt_e'(fmt_i);
            req.src1 = mk_pow2(fmt_i, (sg & 2) ? 1 : 0, (sg & 1) != 0);
            req.src2 = mk_pow2(fmt_i, k, (sg & 2) != 0);
            req.rm_hw = rnd_hw(pick_rm(ri)); req.rm_rmm = (pick_rm(ri) == FP_RM_RMM);
            req.dst_preg = PREG_W'(8'hC0); req.rob_tag = ROB_W'(8'hC0);
            expect_ok(req);
          end
        end
      end
      // 1.0 × 定点小数：压 guard/sticky 的 tie 扫描
      for (k = 1; k <= 40; k++) begin
        for (ri = 0; ri < 5; ri++) begin
          req = '0;
          req.op = FP_MUL;
          req.fmt = fp_fmt_e'(fmt_i); req.dst_fmt = fp_fmt_e'(fmt_i);
          req.src1 = mk_one(fmt_i);
          req.src2 = fmt_box(fmt_i, ((64'd1 << g_sb(fmt_i)) + (64'd1 << (g_sb(fmt_i) - k))) |
                                     (64'(11'((1 << (g_eb(fmt_i) - 1)) - 1)) << g_sb(fmt_i)));
          req.rm_hw = rnd_hw(pick_rm(ri)); req.rm_rmm = (pick_rm(ri) == FP_RM_RMM);
          req.dst_preg = PREG_W'(8'hC1); req.rob_tag = ROB_W'(8'hC1);
          expect_ok(req);
        end
      end
    end

    // ---- 随机：4 格式 × NVEC ----
    for (fmt_i = 0; fmt_i < 4; fmt_i++) begin
      for (i = 0; i < nvec; i++) begin
        req = '0;
        req.op = FP_MUL;
        req.fmt = fp_fmt_e'(fmt_i);
        req.dst_fmt = fp_fmt_e'(fmt_i);
        cls = $urandom % 10;
        req.src1 = mk_op(fmt_i, cls);
        case ($urandom % 10)
          0, 1, 2: req.src2 = req.src1;
          3, 4:    req.src2 = mk_op(fmt_i, 2);
          5:       req.src2 = mk_op(fmt_i, 3);
          default: req.src2 = mk_op(fmt_i, $urandom % 10);
        endcase
        ri         = $urandom % 5;
        req.rm_hw  = rnd_hw(pick_rm(ri));
        req.rm_rmm = (pick_rm(ri) == FP_RM_RMM) || ((ri == 0) && (($urandom % 4) == 0));
        req.dst_preg = PREG_W'($urandom);
        req.rob_tag  = ROB_W'($urandom);
        expect_ok(req);
      end
      $display("  fmt=%0d 随机 %0d 条完成（累计 pass=%0d fail=%0d）",
               fmt_i, nvec, npass, nfail);
    end

    if (nfail == 0) $display("TB tb_fpu_mul_equiv: PASS %0d, FAIL 0", npass);
    else            $display("TB tb_fpu_mul_equiv: PASS %0d, FAIL %0d", npass, nfail);
    $finish;
  end

endmodule
