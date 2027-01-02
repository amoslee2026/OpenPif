// =============================================================================
// 文件: verification/testcases/directed/m5_dft_cfg/tb_m5_pma.sv
// 模块: tb_m5_pma — SYSMAP 地址属性「端口/参数」与原 RTL 常量逐值等价 TB
//
// 判据:
//   A. `openpif_pma_cfg`（表参数化、端口输出）的 so/nc/sh 必须与
//      `openpif_core_defs_pkg::openpif_pma_so()/openpif_pma_nc()/openpif_pma_sh()`
//      （原 RTL 常量实现）在下列地址集合上**逐点相同**：
//        A1 8 段边界 ±{1, 0x1000}（无符号饱和）；
//        A2 7 个 NC 窗口 lo/hi ±1（含首末字节，验证闭区间口径）；
//        A3 SHARE 区间边界 ±1；
//        A4 低 4 GiB 全 4KB 步进扫描（覆盖段 0–3 与全部低位 NC 窗口）；
//        A5 全 PA 空间伪随机抽样（LCG，覆盖高段与段外）。
//   B. 表参数化真的生效（不是把常量塞进模块）：换一张表（段 0 改成 Device、
//      段 3 改成 Device）后端口输出必须跟着变。
//   C. `openpif_sysmap_valid()`：W0 表合法（bitmask=0）；构造非法表（未升序 /
//      未对齐 / FLG=2'b11 / 窗口反向）时对应位必须置 1。
//
// 运行：run_m5_dft_cfg.sh 的 pma 步骤（PA40 与 PA48 两种宏配置各跑一次）。
//
// @spec-ref: spec/ip/params.md §3（SYSMAP 表与逐值口径）
// @spec-ref: rtl/core/pkg/openpif_core_defs_pkg.sv（openpif_pma_so/nc/sh，比对基准）
// =============================================================================

`timescale 1ns/1ps

module tb_m5_pma;

  import openpif_params_pkg::*;

  localparam int PW = openpif_params_pkg::PA_W;

  // ---- DUT：默认表 ----
  logic [PW-1:0] pa;
  logic          so, c, nc, sh;
  logic [1:0]    flg;

  openpif_pma_cfg #(
    .SEG_TAB(SYSMAP_W0),
    .NC_TAB (SYSMAP_NC_W0),
    .SH_LO  (SHARE_BASE),
    .SH_HI  (SHARE_END)
  ) u_pma (
    .pa_i (pa),
    .so_o (so),
    .c_o  (c),
    .nc_o (nc),
    .sh_o (sh),
    .flg_o(flg)
  );

  // ---- DUT2：换表（段 0 → Device；段 3 → Device）----
  localparam openpif_sysmap_seg_t TAB_ALT [SYSMAP_SEGS] = '{
    0: '{base: PA_W'(40'h00_0100_0000), c: 1'b0, so: 1'b1},   // 原 cacheable → Device
    1: '{base: PA_W'(40'h00_0200_0000), c: 1'b0, so: 1'b1},
    2: '{base: PA_W'(40'h00_8000_0000), c: 1'b0, so: 1'b1},
    3: '{base: PA_W'(40'h00_B000_0000), c: 1'b0, so: 1'b1},   // 原 cacheable → Device
    4: '{base: PA_W'(40'h00_FFFF_F000), c: 1'b0, so: 1'b1},
    5: '{base: PA_W'(40'h40_0000_0000), c: 1'b1, so: 1'b0},
    6: '{base: PA_W'(40'h50_0000_0000), c: 1'b0, so: 1'b1},
    7: '{base: PA_W'(40'hFF_FFFF_F000), c: 1'b1, so: 1'b0}
  };

  logic so_alt, nc_alt, sh_alt;

  openpif_pma_cfg #(
    .SEG_TAB(TAB_ALT),
    .NC_TAB (SYSMAP_NC_W0),
    .SH_LO  (SHARE_BASE),
    .SH_HI  (SHARE_END)
  ) u_pma_alt (
    .pa_i (pa),
    .so_o (so_alt),
    .c_o  (),
    .nc_o (nc_alt),
    .sh_o (sh_alt),
    .flg_o()
  );

  // ---------------------------------------------------------------------------
  // 比对工具
  // ---------------------------------------------------------------------------
  int   errs;
  int   cmp_n;
  int   fp_err;                       // 端口输出与常量实现不一致的地址数

  task automatic cmp(input logic [PW-1:0] a);
    logic ref_so, ref_nc, ref_sh;
    begin
      pa = a;
      #1;   // 让组合端口稳定后再采样（--timing 下 #0 会采到旧值）
      ref_so = openpif_core_defs_pkg::openpif_pma_so(a);
      ref_nc = openpif_core_defs_pkg::openpif_pma_nc(a);
      ref_sh = openpif_core_defs_pkg::openpif_pma_sh(a);
      cmp_n = cmp_n + 1;
      if ((so !== ref_so) || (nc !== ref_nc) || (sh !== ref_sh)) begin
        if (fp_err < 10) begin
          $display("[unit] MISMATCH pa=%0h: 端口(so=%0b nc=%0b sh=%0b) vs 常量(so=%0b nc=%0b sh=%0b)",
                   a, so, nc, sh, ref_so, ref_nc, ref_sh);
        end
        fp_err = fp_err + 1;
      end
      // flg 必须 = {so, c}
      if (flg !== {so, c}) begin
        $display("[unit] MISMATCH flg pa=%0h flg=%0b {so,c}={%0b,%0b}", a, flg, so, c);
        fp_err = fp_err + 1;
      end
    end
  endtask

  task automatic chk(input string name, input bit cond);
    begin
      if (cond) $display("[unit] check %-52s PASS", name);
      else begin
        $display("[unit] check %-52s FAIL", name);
        errs = errs + 1;
      end
    end
  endtask

  // ---------------------------------------------------------------------------
  // 地址集合
  // ---------------------------------------------------------------------------
  logic [31:0] lcg;
  logic [31:0] lcg2;

  // 全 PA 宽度伪随机（PA48 时补高位，避免只覆盖低 40 bit）
  function automatic logic [PW-1:0] next_rand();
    begin
      lcg  = lcg  * 32'd1664525 + 32'd1013904223;
      lcg2 = lcg2 * 32'd22695477 + 32'd1;
      next_rand = (PW <= 32) ? lcg[PW-1:0] : {lcg2[PW-33:0], lcg};
    end
  endfunction

  integer i;
  logic [PW-1:0] b;
  logic [PW-1:0] t;
  logic [3:0]    valid_err;
  logic [3:0]    valid_err_bad;

  initial begin
    errs     = 0;
    cmp_n    = 0;
    fp_err   = 0;
    lcg      = 32'h1234_5678;
    lcg2     = 32'h9E37_79B9;
    pa       = '0;
    #1;

    // ---- A1：8 段边界 ±1 / ±0x1000 ----
    for (i = 0; i < SYSMAP_SEGS; i++) begin
      b = SYSMAP_W0[i].base;
      cmp(b);                                          // 边界本身（归入下一段）
      if (b != '0) begin
        cmp(b - 1);
        cmp(b - PW'(1));
        if (b > PW'(40'h1000)) cmp(b - PW'(40'h1000));
      end
      cmp(b + 1);
      cmp(b + PW'(1));
      if (b < {PW{1'b1}} - PW'(40'h1000)) cmp(b + PW'(40'h1000));
    end

    // ---- A2：NC 窗口 lo/hi ±1（闭区间口径）----
    for (i = 0; i < SYSMAP_NC_WINS; i++) begin
      t = SYSMAP_NC_W0[i].lo;
      cmp(t);
      if (t != '0) cmp(t - 1);
      t = SYSMAP_NC_W0[i].hi;
      cmp(t);
      if (t != {PW{1'b1}}) cmp(t + 1);
    end

    // ---- A3：SHARE 边界 ----
    cmp(SHARE_BASE);
    cmp(SHARE_BASE - 1);
    cmp(SHARE_END - 1);
    cmp(SHARE_END);
    cmp(SHARE_END + 1);

    // ---- A4：低 4 GiB 全 4KB 步进（1M 点，覆盖段 0–3 与全部低位 NC 窗口）----
    for (i = 0; i < 32'h10_0000; i++) begin
      cmp(PW'(i) << 12);
    end

    // ---- A5：全空间伪随机（40 万点）----
    for (i = 0; i < 400000; i++) begin
      cmp(next_rand());
    end

    $display("[unit] 比对点数 = %0d，不一致点 = %0d", cmp_n, fp_err);
    chk("A: 端口输出 ≡ openpif_pma_so/nc/sh 常量实现", fp_err == 0);

    // ---- B：换表生效 ----
    pa = PW'(40'h00_0000_1000);       // 段 0（默认 cacheable，ALT 表 Device）
    #1;
    chk("B: 换表后段 0 so=1（参数化生效）", so_alt == 1'b1);
    chk("B: 换表后段 0 nc=1（SO 折进 NC）", nc_alt == 1'b1);
    chk("B: 默认表同址 so=0（未被污染）",  so     == 1'b0);
    pa = PW'(40'h00_8000_4000);       // 段 3（默认 cacheable，ALT 表 Device）
    #1;
    chk("B: 换表后段 3 so=1",              so_alt == 1'b1);
    chk("B: 换表后段 3 nc=1",              nc_alt == 1'b1);
    chk("B: 默认表段 3 nc=0",              nc     == 1'b0);

    // ---- C：表合法性机检 ----
    valid_err = openpif_sysmap_valid(SYSMAP_W0, SYSMAP_NC_W0);
    $display("[unit] W0 表 valid bitmask = 4'b%04b", valid_err);
    chk("C: W0 表合法（bitmask=0）", valid_err == 4'b0000);

    // 非法表 1：段 1 的 base 小于段 0（未升序）+ 未 4KB 对齐 + FLG=2'b11
    begin
      openpif_sysmap_seg_t bad [SYSMAP_SEGS];
      openpif_pma_range_t  badw[SYSMAP_NC_WINS];
      bad    = SYSMAP_W0;
      badw   = SYSMAP_NC_W0;
      bad[0].base = PA_W'(40'h00_0200_0001);   // 非 4KB 对齐 且 大于段 1
      bad[0].so   = 1'b1;                      // FLG = 2'b11
      bad[0].c    = 1'b1;
      badw[0].lo  = PA_W'(40'h00_9000_0000);   // 窗口反向
      badw[0].hi  = PA_W'(40'h00_8000_0000);
      valid_err_bad = openpif_sysmap_valid(bad, badw);
      $display("[unit] 非法表 valid bitmask = 4'b%04b（期望 bit0/1/2/3 全 1）", valid_err_bad);
      chk("C: 非法表被机检（升序/对齐/FLG/窗口）", valid_err_bad == 4'b1111);
    end

    if (errs == 0) $display("RESULT m5_pma PASS (%0d 点比对)", cmp_n);
    else           $display("RESULT m5_pma FAIL (%0d errors)", errs);
    $finish;
  end

endmodule : tb_m5_pma
