// =============================================================================
// 文件: verification/testcases/directed/m5_dft_cfg/cfg/m5_cfg_top.sv
// 模块: m5_cfg_top — 可配置项「声明期参数」探针（-G 覆盖编译的验收载体）
//
// 用途:
//   UM 表 1.1「可配置选项」的每一项在 RTL 里的落点是**声明期参数**：
//     * 跨 block 位宽（PA40/PA48、SV39/SV48）→ `openpif_params_pkg` 的编译宏；
//     * 容量/项数/延时（L1 32K/64K、L2 256K..8M、PMP 8/16/32/64、L2 RAM 延时）
//       → 顶层模块参数，到各 block 的同名参数。
//   本模块就是这些参数的**唯一出口**：把每个配置项解析成可观测的几何量（端口
//   输出），并实例化**真实**的 `openpif_pmp`、`openpif_pma_cfg`、`openpif_sram_macro`，
//   使 `-G` 覆盖不仅改变一个数字，而是真正改变 elaboration 结果（端口位宽、
//   表项数、阵列深度、鉴权行为）。
//
//   验收方式（run_m5_dft_cfg.sh）：
//     命令：verilator 以 --binary 编译，用 -G L1_KB=64 -G PMP_ENTRIES=64 覆盖 tb_m5_cfg
//   由 `tb_m5_cfg.sv` 逐项核对端口值 = 参数推导值，并跑通 PMP/阵列功能探针。
//
// 时钟/复位: 只有一个 SRAM 探针用 `i_clk`（其余为纯组合/常量）。
// 延迟: 端口上的几何量是 localparam（0 拍）；SRAM 探针读延迟 1 拍。
//
// @spec-ref: inputs_docs/user_manual_r3s1/user_manual_r3s1.md 表 1.1（PDF p30–31）
// @spec-ref: spec/ip/params.md §2（可配置矩阵 → 参数/宏的映射表）
// =============================================================================

module m5_cfg_top #(
  // ---- 可配置项（默认 = 参数包的 W0 值；可用 -G 覆盖）----
  parameter int  L1_KB              = openpif_params_pkg::L1D_KB,
  parameter int  PMP_ENTRIES        = openpif_params_pkg::PMP_ENTRIES,
  parameter int  L2_KB              = openpif_params_pkg::L2_KB,
  parameter int  L2_TAG_LAT         = openpif_params_pkg::L2_TAG_LAT,
  parameter int  L2_DATA_LAT        = openpif_params_pkg::L2_DATA_LAT,
  parameter int  L2_TAG_SETUP_FLOP  = openpif_params_pkg::L2_TAG_SETUP_FLOP,
  parameter int  L2_DATA_SETUP_FLOP = openpif_params_pkg::L2_DATA_SETUP_FLOP,
  parameter int  PAW                = openpif_params_pkg::PA_W,
  parameter bit  SV48               = openpif_params_pkg::SV48_EN,
  parameter bit  ECC_L1I            = openpif_params_pkg::ECC_L1I_EN,
  parameter bit  ECC_L1D            = openpif_params_pkg::ECC_L1D_EN,
  parameter bit  ECC_L2             = openpif_params_pkg::ECC_L2_EN,
  parameter bit  TEE                = openpif_params_pkg::TEE_EN
) (
  // ---- 解析出的几何量（TB 逐项核对）----
  output int    o_l1_kb,
  output int    o_l1_sets,
  output int    o_l1_idx_w,
  output int    o_l1_ways,
  output int    o_l2_kb,
  output int    o_l2_sets,
  output int    o_l2_idx_w,
  output int    o_pmp_entries,
  output int    o_pmp_cfg_w,
  output int    o_pmp_addr_w,
  output int    o_pa_w,
  output int    o_va_w,
  output int    o_vpn_w,
  output int    o_ppn_w,
  output int    o_l2_tag_lat,
  output int    o_l2_data_lat,
  output int    o_l2_tag_setup,
  output int    o_l2_data_setup,
  output logic  o_l2_clk_div_en,
  output logic  o_ecc_l1i,
  output logic  o_ecc_l1d,
  output logic  o_ecc_l2,
  output logic  o_tee,
  output logic [11:0] o_cfg_err,     // openpif_cfg_legal() 的错误位图
  // ---- 功能探针：PMP（真实模块，表项数随 PMP_ENTRIES）----
  input  logic [PAW-1:0] i_chk_pa,
  input  logic [1:0]     i_chk_priv,
  output logic           o_pmp_allow,
  output logic           o_pmp_match,
  // ---- 功能探针：PMA 属性端口 ----
  input  logic [openpif_params_pkg::PA_W-1:0] i_pma_pa,
  output logic           o_pma_so,
  output logic           o_pma_nc,
  output logic           o_pma_sh,
  output logic [1:0]     o_pma_flg,
  output logic           o_pma_c,
  // ---- 功能探针：L1 阵列（深度 = L1_SETS，随 L1_KB 变）----
  input  logic           i_clk,
  input  logic           i_sram_wr,
  input  logic [31:0]    i_sram_d,
  input  logic [L1_IDX_W-1:0] i_sram_idx, // 索引直接给到阵列（位宽随 L1_KB 变）
  output logic [31:0]    o_sram_q,
  output logic           o_sram_chk,
  output logic           o_pmp_locked
);

  // ---------------------------------------------------------------------------
  // 1. 几何推导（与 `openpif_params_pkg` 对 L1/L2 的公式逐式相同）
  // ---------------------------------------------------------------------------
  localparam int L1_SETS   = (L1_KB * 1024) /
                             (openpif_params_pkg::L1_WAYS * openpif_params_pkg::L1_LINE_BYTES);
  localparam int L1_IDX_W  = openpif_params_pkg::openpif_clog2(L1_SETS);
  localparam int L2_SETS   = (L2_KB * 1024) /
                             (openpif_params_pkg::L2_WAYS * openpif_params_pkg::L2_LINE_BYTES);
  localparam int L2_IDX_W  = openpif_params_pkg::openpif_clog2(L2_SETS);
  localparam int VAW       = SV48 ? 48 : 39;
  localparam int VPN_W     = VAW - openpif_params_pkg::PAGE_SHIFT;
  localparam int PPN_W     = PAW - openpif_params_pkg::PAGE_SHIFT;
  localparam int PMP_AW    = PAW - 2;
  localparam bit  L2_DIV   = (L2_TAG_LAT > 1) || (L2_DATA_LAT > 1);

  // 配置包 + 机检（合法值表见 openpif_params_pkg::CFG_*_LEGAL）
  localparam openpif_params_pkg::openpif_cfg_t CFG = '{
    l1i_kb:             L1_KB,
    l1d_kb:             L1_KB,
    l2_kb:              L2_KB,
    pmp_entries:        PMP_ENTRIES,
    btb_entries:        openpif_params_pkg::BTB_ENTRIES,
    l2_tag_setup_flop:  L2_TAG_SETUP_FLOP,
    l2_data_setup_flop: L2_DATA_SETUP_FLOP,
    l2_tag_lat:         L2_TAG_LAT,
    l2_data_lat:        L2_DATA_LAT,
    pa_w:               PAW,
    va_w:               VAW,
    epmp_en:            openpif_params_pkg::EPMP_EN,
    ecc_l1i_en:         ECC_L1I,
    ecc_l1d_en:         ECC_L1D,
    ecc_l2_en:          ECC_L2,
    ecc_jtlb_en:        openpif_params_pkg::ECC_JTLB_EN,
    tee_en:             TEE
  };
  localparam logic [11:0] CFG_ERR = openpif_params_pkg::openpif_cfg_legal(CFG);

  assign o_l1_kb        = L1_KB;
  assign o_l1_sets      = L1_SETS;
  assign o_l1_idx_w     = L1_IDX_W;
  assign o_l1_ways      = openpif_params_pkg::L1_WAYS;
  assign o_l2_kb        = L2_KB;
  assign o_l2_sets      = L2_SETS;
  assign o_l2_idx_w     = L2_IDX_W;
  assign o_pmp_entries  = PMP_ENTRIES;
  assign o_pmp_cfg_w    = PMP_ENTRIES * 8;
  assign o_pmp_addr_w   = PMP_ENTRIES * PMP_AW;
  assign o_pa_w         = PAW;
  assign o_va_w         = VAW;
  assign o_vpn_w        = VPN_W;
  assign o_ppn_w        = PPN_W;
  assign o_l2_tag_lat   = L2_TAG_LAT;
  assign o_l2_data_lat  = L2_DATA_LAT;
  assign o_l2_tag_setup = L2_TAG_SETUP_FLOP;
  assign o_l2_data_setup= L2_DATA_SETUP_FLOP;
  assign o_l2_clk_div_en= L2_DIV;
  assign o_ecc_l1i      = ECC_L1I;
  assign o_ecc_l1d      = ECC_L1D;
  assign o_ecc_l2       = ECC_L2;
  assign o_tee          = TEE;
  assign o_cfg_err      = CFG_ERR;

  // ---------------------------------------------------------------------------
  // 2. PMP 探针（真实 `openpif_pmp`，表项数 = PMP_ENTRIES）
  //    固定表配置（组合常量，TB 只驱动地址/特权）：
  //      项 0            : OFF（addr = 0）
  //      项 PMP_ENTRIES-2: pmpaddr = 0x8000_0000 >> 2（TOR 下界）
  //      项 PMP_ENTRIES-1: A=TOR, RWX=111, pmpaddr = 全 1（TOR 上界 = 段顶）
  //    ⇒ 有效可执行区域 = [0x8000_0000, 2^PAW)。落在表项数**最后一个**索引上，
  //      因此 PMP_ENTRIES=8/16/64 都能验证「向量真的这么长」。
  // ---------------------------------------------------------------------------
  logic [PMP_ENTRIES*8-1:0]                 pmp_cfg;
  logic [PMP_ENTRIES*PMP_AW-1:0]            pmp_addr;
  logic [0:0]                               pmp_chk_vld;
  logic [0:0][PAW-1:0]                      pmp_chk_pa;
  logic [0:0][1:0]                          pmp_chk_priv;
  logic [0:0][1:0]                          pmp_chk_type;
  logic [0:0]                               pmp_allow;
  logic [0:0]                               pmp_match;
  logic [PMP_ENTRIES-1:0]                   pmp_cfg_locked;
  logic [PMP_ENTRIES-1:0]                   pmp_addr_locked;
  logic [2:0]                               pmp_mseccfg_locked;

  always_comb begin
    pmp_cfg  = '0;
    pmp_addr = '0;
    pmp_cfg[0 +: 8] = 8'h00;                                   // 项 0 = OFF
    pmp_cfg[(PMP_ENTRIES-2)*8 +: 8] = 8'h00;                   // 项 N-2 = OFF（只做下界）
    pmp_cfg[(PMP_ENTRIES-1)*8 +: 8] = 8'b0000_1111;            // A=TOR, X=W=R=1
    pmp_addr[(PMP_ENTRIES-2)*PMP_AW +: PMP_AW] = PMP_AW'(PAW'(40'h8000_0000) >> 2);
    pmp_addr[(PMP_ENTRIES-1)*PMP_AW +: PMP_AW] = {PMP_AW{1'b1}};
  end

  assign pmp_chk_vld  = 1'b1;
  assign pmp_chk_pa   = i_chk_pa;
  assign pmp_chk_priv = i_chk_priv;
  assign pmp_chk_type = 2'b01;   // 读

  openpif_pmp #(
    .PA_W       (PAW),
    .PMP_ENTRIES(PMP_ENTRIES),
    .EPMP_EN    (openpif_params_pkg::EPMP_EN),
    .NA4_EN     (1'b0),
    .N_PORTS    (1)
  ) u_pmp (
    .cfg_i            (pmp_cfg),
    .addr_i           (pmp_addr),
    .mseccfg_i        (3'b000),
    .chk_vld_i        (pmp_chk_vld),
    .chk_pa_i         (pmp_chk_pa),
    .chk_priv_i       (pmp_chk_priv),
    .chk_type_i       (pmp_chk_type),
    .chk_allow_o      (pmp_allow),
    .chk_match_o      (pmp_match),
    .cfg_locked_o     (pmp_cfg_locked),
    .addr_locked_o    (pmp_addr_locked),
    .mseccfg_locked_o (pmp_mseccfg_locked)
  );

  assign o_pmp_allow = pmp_allow[0];
  assign o_pmp_match = pmp_match[0];
  // 锁定派生只做「已接线」观测口（探针不校验其值）
  assign o_pmp_locked = (|pmp_cfg_locked) | (|pmp_addr_locked) | (|pmp_mseccfg_locked);

  // ---------------------------------------------------------------------------
  // 3. PMA 属性端口探针（表参数化；默认表 = 原常量）
  // ---------------------------------------------------------------------------
  openpif_pma_cfg #(
    .SEG_TAB(openpif_params_pkg::SYSMAP_W0),
    .NC_TAB (openpif_params_pkg::SYSMAP_NC_W0),
    .SH_LO  (openpif_params_pkg::SHARE_BASE),
    .SH_HI  (openpif_params_pkg::SHARE_END)
  ) u_pma (
    .pa_i (i_pma_pa),
    .so_o (o_pma_so),
    .c_o  (o_pma_c),
    .nc_o (o_pma_nc),
    .sh_o (o_pma_sh),
    .flg_o(o_pma_flg)
  );

  // ---------------------------------------------------------------------------
  // 4. L1 阵列探针（真实 `openpif_sram_macro`；深度 = L1_SETS，地址位宽随 -G 变）
  // ---------------------------------------------------------------------------
  logic              sram_cen_n;
  logic [31:0]       sram_wen_n;
  logic [L1_IDX_W-1:0] sram_a;
  logic              sram_chk_s;
  logic              sram_chk_d;

  assign sram_cen_n = 1'b0;
  assign sram_wen_n = i_sram_wr ? 32'd0 : {32{1'b1}};
  assign sram_a     = i_sram_idx;
  assign o_sram_chk = sram_chk_s | sram_chk_d;

  openpif_sram_macro #(
    .DEPTH     (L1_SETS),
    .WIDTH     (32),
    .BIT_WEN   (1'b1),
    .Q_HOLD    (1'b1),
    .LATENCY   (1),
    .CHK_MODE  (2),
    .CHK_GRAIN (32),
    .IMPL_MACRO(openpif_params_pkg::RAM_IMPL_MACRO),
    .MAC_KIND  (4)
  ) u_l1_array (
    .clk              (i_clk),
    .cen_n            (sram_cen_n),
    .wen_n            (sram_wen_n),
    .a                (sram_a),
    .d                (i_sram_d),
    .q                (o_sram_q),
    .o_chk_single_err (sram_chk_s),
    .o_chk_double_err (sram_chk_d)
  );

endmodule : m5_cfg_top
