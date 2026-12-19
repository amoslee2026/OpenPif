// openpif_pmu_evt_pkg.sv — PMU 事件号定义（编码器与 TB/软件共用的唯一来源）
//
// 事件号 = `openpif_pmu_evt` 输出的 `evt_o` 位索引，也是软件写进 `mhpmevent_n[5:0]`
// 的选择值。0x02..0x28 沿用 OpenPif 手册表 15.9；0x2B..0x3E 是本实现扩展（表 15.9
// 中 ≥0x2B 未定义）。完整来源表见 `rtl/core/openpif_pmu_evt.sv` 文件头与
// `spec/ip/pmu.md` §4.4（0x38..0x3E 的 FE 事件行为 I-06 新增）。
//
// @spec-ref spec/ip/pmu.md §4
package openpif_pmu_evt_pkg;
  // 表 15.9 架构事件号（只列本模块驱动/直通的）
  localparam int PE_L1I_MISS        = 2;
  localparam int PE_ITLB_MISS       = 3;
  localparam int PE_L1D_LD_MISS     = 13;
  localparam int PE_L1D_ST_MISS     = 15;
  localparam int PE_LSU_OTHER_STALL = 18;
  localparam int PE_MISALIGNED      = 34;
  localparam int PE_STALL_FE        = 39;
  localparam int PE_STALL_BE        = 40;

  // 本实现扩展（表 15.9 ≥0x2B 未定义）
  localparam int PE_FE_STALL_CODE0  = 43;  // 码 1..8 → 0x2B..0x32
  localparam int PE_IQ_EMPTY        = 51;
  localparam int PE_LSU_REPLAY      = 52;
  localparam int PE_LOAD_USE        = 53;
  localparam int PE_REDIRECT        = 54;  // 0x36 all redirect events (misp + trap/CSR/sfence)
  localparam int PE_MISP_REDIRECT   = 55;  // 0x37 SRC_MISP only

  // 前端微架构事件（frontend.md §11 的 FE 事件流 `pmu_fe_evt_{valid,id}`）。
  // fetch_top 每拍按"稀有→常见"给出**一个** id，所以每个 id 给一个独立扩展位，
  // 不与 0x02/0x03/0x2B..0x32 的架构/停顿口径混用（那些位的源是脉冲或 stall 码，
  // 混进同一位会让既有事件计数失真）。
  localparam int PE_FE_ICACHE_MISS  = 56;  // 0x38 FE_ICACHE_MISS（L1I miss 拍）
  localparam int PE_FE_ITLB_MISS    = 57;  // 0x39 FE_ITLB_MISS（ITLB miss 拍）
  localparam int PE_FE_WAY_MISPRED  = 58;  // 0x3A FE_WAY_MISPRED（路预测错重放拍）
  localparam int PE_FE_LOOP_HIT     = 59;  // 0x3B FE_LOOP_HIT（loop buffer 命中拍）
  localparam int PE_FE_RVC_STITCH   = 60;  // 0x3C FE_RVC_STITCH（跨 16 B/32 B 拼接）
  localparam int PE_FE_PAGE_CROSS   = 61;  // 0x3D FE_PAGE_CROSS（跨页取指）
  localparam int PE_FE_REDIRECT     = 62;  // 0x3E FE_REDIRECT（前端重定向）
endpackage
