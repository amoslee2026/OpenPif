// =============================================================================
// 文件: verification/testcases/directed/m5_dft_cfg/tb_m5_cfg.sv
// 模块: tb_m5_cfg — 可配置项「-G 覆盖」验收 TB（m5_cfg_top 的逐项核对）
//
// 判据（每项一行 `[unit] check`，末尾 `RESULT ... PASS/FAIL`）：
//   1. 几何解析：L1 32K/64K → 256/512 set、索引 8/9；L2 容量 → set/索引；
//      PMP 8/16/32/64 → cfg 位宽 = 8N / addr 位宽 = (PA-2)N。
//   2. 配置机检 `openpif_cfg_legal()`：除「与编译宏不一致」位（bit11）外全 0。
//   3. PMP 功能：真实 `openpif_pmp` 的**最后一个**表项（index PMP_ENTRIES-1）被
//      驱动成 TOR 区间，S/U 态在该区间内允许、区间外拒绝，M 态默认放行。
//   4. PMA 属性端口：默认表下 so/nc/sh/flg 与手工预期一致。
//   5. L1 阵列：向 index L1_SETS-1 与 0 写入并读回（证明深度真的变了）。
//
// 运行（run_m5_dft_cfg.sh 会跑以下 4 组）：
//   默认（32K/16）| L1_KB=64 | PMP_ENTRIES=64 | 两者都覆盖
//
// @spec-ref: spec/ip/params.md §2（可配置矩阵）§3（SYSMAP）
// =============================================================================

`timescale 1ns/1ps

module tb_m5_cfg #(
  parameter int  L1_KB       = openpif_params_pkg::L1D_KB,
  parameter int  PMP_ENTRIES = openpif_params_pkg::PMP_ENTRIES,
  parameter int  L2_KB       = openpif_params_pkg::L2_KB,
  parameter int  L2_TAG_LAT  = openpif_params_pkg::L2_TAG_LAT,
  parameter int  L2_DATA_LAT = openpif_params_pkg::L2_DATA_LAT,
  parameter int  PAW         = openpif_params_pkg::PA_W,
  parameter bit  SV48        = openpif_params_pkg::SV48_EN,
  parameter bit  ECC_L1I     = openpif_params_pkg::ECC_L1I_EN,
  parameter bit  ECC_L1D     = openpif_params_pkg::ECC_L1D_EN,
  parameter bit  ECC_L2      = openpif_params_pkg::ECC_L2_EN,
  parameter bit  TEE         = openpif_params_pkg::TEE_EN
);

  import openpif_params_pkg::*;

  // ---- 期望值（与 m5_cfg_top 的推导**独立**重算，避免同源自证）----
  localparam int EXP_L1_SETS  = (L1_KB * 1024) / (2 * 64);
  localparam int EXP_L1_IDX_W = (EXP_L1_SETS == 256) ? 8 :
                                (EXP_L1_SETS == 512) ? 9 : -1;
  localparam int EXP_L2_SETS  = (L2_KB * 1024) / (16 * 64);
  localparam int EXP_L2_IDX_W = (EXP_L2_SETS == 256) ? 8 :
                                (EXP_L2_SETS == 512) ? 9 :
                                (EXP_L2_SETS == 1024) ? 10 :
                                (EXP_L2_SETS == 2048) ? 11 :
                                (EXP_L2_SETS == 4096) ? 12 :
                                (EXP_L2_SETS == 8192) ? 13 : -1;
  localparam int EXP_VA_W     = SV48 ? 48 : 39;

  logic clk;
  logic [PAW-1:0]           chk_pa;
  logic [1:0]               chk_priv;
  logic [PA_W-1:0]          pma_pa;
  logic [EXP_L1_IDX_W-1:0]  sram_idx;
  logic                     sram_wr;
  logic [31:0]              sram_d;

  int   l1_kb, l1_sets, l1_idx_w, l1_ways;
  int   l2_kb, l2_sets, l2_idx_w;
  int   pmp_entries, pmp_cfg_w, pmp_addr_w;
  int   pa_w, va_w, vpn_w, ppn_w;
  int   l2_tag_lat, l2_data_lat, l2_tag_setup, l2_data_setup;
  logic l2_clk_div_en, ecc_l1i, ecc_l1d, ecc_l2, tee;
  logic [11:0] cfg_err;
  logic pmp_allow, pmp_match, pmp_locked;
  logic pma_so, pma_nc, pma_sh, pma_c;
  logic [1:0] pma_flg;
  logic [31:0] sram_q;
  logic        sram_chk;

  m5_cfg_top #(
    .L1_KB     (L1_KB),
    .PMP_ENTRIES(PMP_ENTRIES),
    .L2_KB     (L2_KB),
    .L2_TAG_LAT(L2_TAG_LAT),
    .L2_DATA_LAT(L2_DATA_LAT),
    .L2_TAG_SETUP_FLOP(openpif_params_pkg::L2_TAG_SETUP_FLOP),
    .L2_DATA_SETUP_FLOP(openpif_params_pkg::L2_DATA_SETUP_FLOP),
    .PAW       (PAW),
    .SV48      (SV48),
    .ECC_L1I   (ECC_L1I),
    .ECC_L1D   (ECC_L1D),
    .ECC_L2    (ECC_L2),
    .TEE       (TEE)
  ) dut (
    .o_l1_kb        (l1_kb),
    .o_l1_sets      (l1_sets),
    .o_l1_idx_w     (l1_idx_w),
    .o_l1_ways      (l1_ways),
    .o_l2_kb        (l2_kb),
    .o_l2_sets      (l2_sets),
    .o_l2_idx_w     (l2_idx_w),
    .o_pmp_entries  (pmp_entries),
    .o_pmp_cfg_w    (pmp_cfg_w),
    .o_pmp_addr_w   (pmp_addr_w),
    .o_pa_w         (pa_w),
    .o_va_w         (va_w),
    .o_vpn_w        (vpn_w),
    .o_ppn_w        (ppn_w),
    .o_l2_tag_lat   (l2_tag_lat),
    .o_l2_data_lat  (l2_data_lat),
    .o_l2_tag_setup (l2_tag_setup),
    .o_l2_data_setup(l2_data_setup),
    .o_l2_clk_div_en(l2_clk_div_en),
    .o_ecc_l1i      (ecc_l1i),
    .o_ecc_l1d      (ecc_l1d),
    .o_ecc_l2       (ecc_l2),
    .o_tee          (tee),
    .o_cfg_err      (cfg_err),
    .i_chk_pa       (chk_pa),
    .i_chk_priv     (chk_priv),
    .o_pmp_allow    (pmp_allow),
    .o_pmp_match    (pmp_match),
    .o_pmp_locked   (pmp_locked),
    .i_pma_pa       (pma_pa),
    .o_pma_so       (pma_so),
    .o_pma_nc       (pma_nc),
    .o_pma_sh       (pma_sh),
    .o_pma_flg      (pma_flg),
    .o_pma_c        (pma_c),
    .i_clk          (clk),
    .i_sram_wr      (sram_wr),
    .i_sram_d       (sram_d),
    .i_sram_idx     (sram_idx),
    .o_sram_q       (sram_q),
    .o_sram_chk     (sram_chk)
  );

  always #5 clk = ~clk;

  int errs;
  task automatic chk(input string name, input bit cond);
    begin
      if (cond) begin
        $display("[unit] check %-46s PASS", name);
      end else begin
        $display("[unit] check %-46s FAIL", name);
        errs = errs + 1;
      end
    end
  endtask

  task automatic sram_roundtrip(input logic [EXP_L1_IDX_W-1:0] idx,
                                input logic [31:0] data, input string name);
    begin
      @(negedge clk);
      sram_idx = idx;
      sram_d   = data;
      sram_wr  = 1'b1;
      @(negedge clk);
      sram_wr  = 1'b0;              // 同地址读（写周期 Q 不保证）
      @(negedge clk);
      #1;
      chk(name, (sram_q == data));
    end
  endtask

  initial begin
    errs     = 0;
    clk      = 1'b0;
    chk_pa   = '0;
    chk_priv = 2'b01;
    pma_pa   = '0;
    sram_idx = '0;
    sram_wr  = 1'b0;
    sram_d   = 32'd0;
    #1;

    $display("[unit] ---- 配置组: L1_KB=%0d PMP_ENTRIES=%0d L2_KB=%0d PA=%0d VA=%0d ----",
             L1_KB, PMP_ENTRIES, L2_KB, PAW, EXP_VA_W);

    // ---- 1. 几何解析 ----
    chk("L1_KB 传递",              l1_kb == L1_KB);
    chk("L1 set 数 = f(L1_KB)",    l1_sets == EXP_L1_SETS);
    chk("L1 索引位宽 = log2(set)", l1_idx_w == EXP_L1_IDX_W);
    chk("L1 路数 = 2",             l1_ways == 2);
    chk("L2 容量传递",             l2_kb == L2_KB);
    chk("L2 set 数 = f(L2_KB)",    l2_sets == EXP_L2_SETS);
    chk("L2 索引位宽",             l2_idx_w == EXP_L2_IDX_W);
    chk("PMP 项数传递",            pmp_entries == PMP_ENTRIES);
    chk("PMP cfg 位宽 = 8*N",      pmp_cfg_w == PMP_ENTRIES * 8);
    chk("PMP addr 位宽 = (PA-2)*N",pmp_addr_w == PMP_ENTRIES * (PAW - 2));
    chk("PA 位宽",                 pa_w == PAW);
    chk("VA 位宽 = 39/48",         va_w == EXP_VA_W);
    chk("VPN 位宽 = VA-12",        vpn_w == EXP_VA_W - 12);
    chk("PPN 位宽 = PA-12",        ppn_w == PAW - 12);
    chk("L2 tag 延时传递",         l2_tag_lat == L2_TAG_LAT);
    chk("L2 data 延时传递",        l2_data_lat == L2_DATA_LAT);
    chk("L2 setup flop 传递",      l2_tag_setup == openpif_params_pkg::L2_TAG_SETUP_FLOP &&
                                  l2_data_setup == openpif_params_pkg::L2_DATA_SETUP_FLOP);
    chk("L2 分频使能 = lat>1",      l2_clk_div_en == ((L2_TAG_LAT > 1) || (L2_DATA_LAT > 1)));
    chk("ECC 开关传递",            (ecc_l1i == ECC_L1I) && (ecc_l1d == ECC_L1D) && (ecc_l2 == ECC_L2));
    chk("TEE 开关传递",            tee == TEE);

    // ---- 2. 配置机检：只有「与编译宏不一致」位允许置位 ----
    begin
      logic exp_bit11;
      exp_bit11 = (PAW != openpif_params_pkg::PA_W) || (EXP_VA_W != openpif_params_pkg::VA_W);
      $display("[unit] cfg_legal bitmask = 12'b%012b (期望 bit11=%0b)", cfg_err, exp_bit11);
      chk("cfg_legal 除 bit11 外全 0", (cfg_err & 12'b0111_1111_1111) == 12'b0);
      chk("cfg_legal bit11 = 宏一致性", cfg_err[11] == exp_bit11);
    end

    // ---- 3. PMP 功能（真实 pmp，最后一个表项 = TOR [0x8000_0000, 2^PA)）----
    //  S 态在区间内：match=1 allow=1
    chk_pa   = PAW'(40'h00_8000_1000);
    chk_priv = 2'b01;
    #1;
    chk("PMP S 态区间内 match=1",  pmp_match == 1'b1);
    chk("PMP S 态区间内 allow=1",  pmp_allow == 1'b1);
    //  S 态在区间外：match=0 allow=0
    chk_pa = PAW'(40'h00_0000_1000);
    #1;
    chk("PMP S 态区间外 match=0",  pmp_match == 1'b0);
    chk("PMP S 态区间外 allow=0",  pmp_allow == 1'b0);
    //  M 态区间外：无匹配但默认放行
    chk_priv = 2'b11;
    #1;
    chk("PMP M 态表外 allow=1",    pmp_allow == 1'b1);
    //  U 态区间内：表项 RWX 全 1 → allow
    chk_pa   = PAW'(40'h00_8000_2000);
    chk_priv = 2'b00;
    #1;
    chk("PMP U 态区间内 allow=1",  pmp_allow == 1'b1);
    chk("PMP 未锁定",              pmp_locked == 1'b0);

    // ---- 4. PMA 属性端口（默认表逐值）----
    pma_pa = PA_W'(40'h00_8000_1000);   // signature：NC + shareable + cacheable 段
    #1;
    chk("PMA 0x8000_1000 so=0",    pma_so == 1'b0);
    chk("PMA 0x8000_1000 c=1",     pma_c  == 1'b1);
    chk("PMA 0x8000_1000 nc=1",    pma_nc == 1'b1);
    chk("PMA 0x8000_1000 sh=1",    pma_sh == 1'b1);
    chk("PMA 0x8000_1000 flg=01",  pma_flg == 2'b01);
    pma_pa = PA_W'(40'h00_8000_4000);   // 段 3 数据区：可缓存、非 NC
    #1;
    chk("PMA 0x8000_4000 so=0 nc=0",(pma_so == 1'b0) && (pma_nc == 1'b0));
    chk("PMA 0x8000_4000 sh=1",     pma_sh == 1'b1);
    pma_pa = PA_W'(40'h00_B000_1000);   // PLIC：Device 段 + NC 窗口
    #1;
    chk("PMA 0xB000_1000 so=1 nc=1",(pma_so == 1'b1) && (pma_nc == 1'b1));
    chk("PMA 0xB000_1000 flg=10",   pma_flg == 2'b10);
    pma_pa = PA_W'(40'h00_1000_0000);   // 段 2 APB：Device
    #1;
    chk("PMA 0x1000_0000 so=1",     pma_so == 1'b1);

    // ---- 5. L1 阵列深度（写读往返于末索引与 0 索引）----
    sram_roundtrip(EXP_L1_IDX_W'({EXP_L1_IDX_W{1'b1}}), 32'hA5A5_1234, "L1 阵列末索引往返");
    sram_roundtrip(EXP_L1_IDX_W'(0),                    32'h5A5A_4321, "L1 阵列 0 索引往返");
    chk("L1 阵列校验无错",          sram_chk == 1'b0);

    if (errs == 0) $display("RESULT m5_cfg( L1=%0d PMP=%0d ) PASS", L1_KB, PMP_ENTRIES);
    else           $display("RESULT m5_cfg( L1=%0d PMP=%0d ) FAIL (%0d errors)", L1_KB, PMP_ENTRIES, errs);
    $finish;
  end

endmodule : tb_m5_cfg
