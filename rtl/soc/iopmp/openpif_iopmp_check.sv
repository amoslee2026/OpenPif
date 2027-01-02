// =============================================================================
// 文件: rtl/soc/iopmp/openpif_iopmp_check.sv
// 模块: openpif_iopmp_check — IOPMP 规则检查（纯组合，单事务求值）
//
// 判据（一个总线事务 = 一段地址区间 [start_addr, end_addr]）
//   1) 地址 → MD：按 MDCFG 的 TOR 链（key = PA[ADDR_W-1:8]，4 KiB 粒度）求
//      `addr_md`；区域 m = [MDCFG[m-1], MDCFG[m])，MDCFG[-1] = 0。
//   2) 越域：`addr_md(start) != req_md` 或 `addr_md(end) != req_md` ⇒ CAUSE_MD。
//      `req_md = MD[src_id]`（寄存器表 §MD）。
//   3) 条目匹配：条目 i 属于 MD `i / ENTRY_PER_MD`；同一 MD 内按索引升序
//      优先级（首个命中生效）。TOR 的下界是**同 MD 前一条目**的 ADDR 字段
//      （j=0 时下界为 0，与 PMP TOR 链一致）。
//   4) 区间闭合：起止 key 必须落在**同一个条目**内。NAPOT / EXACT4K / TOR 命中
//      区域都是连续区间，故起止同条目 ⇒ 整段被该条目覆盖，无需逐拍重查。
//      跨条目（含跨界到未覆盖区）⇒ CAUSE_NOMATCH（默认拒绝）。
//   5) 权限：写查 CFG.W、取指查 CFG.X（AXI `AxPROT[2]`=1）、其余查 CFG.R。
//      注意 AxPROT[0] 是 privileged 而非 instruction（AMBA AXI）。
//
// 复位后 MDCFG 全 1 ⇒ 所有地址归入最后一个 MD；条目全 OFF ⇒ 默认拒绝。
// enable=0（CFG.en=0）时一律放行、cause=NONE。
//
// @spec-ref rtl/soc/iopmp/openpif_iopmp_pkg.sv 头注释（寄存器表）
module openpif_iopmp_check
  import openpif_iopmp_pkg::*;
#(
    parameter int unsigned ADDR_W       = 40,
    parameter int unsigned MD_NUM       = 4,
    parameter int unsigned ENTRY_PER_MD = 4,
    parameter int unsigned SRC_N        = 8
) (
    input  logic                                  enable_i,
    // 地址只给 4 KiB 粒度的 key（PA[ADDR_W-1:8]）：低 8 位不参与规则匹配
    input  logic [ADDR_W-9:0]                     start_key_i,
    input  logic [ADDR_W-9:0]                     end_key_i,
    input  logic                                  is_write_i,
    input  logic                                  is_instr_i,
    input  logic [$clog2(SRC_N)-1:0]              src_id_i,

    // ---- 配置（来自 openpif_iopmp_regs）-----------------------------------
    input  logic [MD_NUM-1:0][31:0]               mdcfg_i,
    input  logic [SRC_N-1:0][3:0]                 md_map_i,
    input  logic [MD_NUM*ENTRY_PER_MD-1:0][31:0]  ent_cfg_i,
    input  logic [MD_NUM*ENTRY_PER_MD-1:0][31:0]  ent_addr_i,
    input  logic [MD_NUM*ENTRY_PER_MD-1:0][SRC_N-1:0] ent_en_i,

    // ---- 结果 --------------------------------------------------------------
    output logic                                  allow_o,
    output logic [1:0]                            cause_o,
    output logic [$clog2(MD_NUM*ENTRY_PER_MD)-1:0] ent_o,
    output logic [3:0]                            md_o
);

  localparam int unsigned ENTRY_N = MD_NUM * ENTRY_PER_MD;
  localparam int unsigned KEY_W   = ADDR_W - 8;              // 4 KiB 粒度
  localparam int unsigned IDX_W   = (ENTRY_N <= 1) ? 1 : $clog2(ENTRY_N);

  // 复位后 MDCFG 全 1 的兜底：把「没有任何 MDCFG 覆盖」的地址归入最后一个 MD。
  localparam logic [3:0] MD_NONE = 4'hF;

  logic [KEY_W-1:0]     s_key;
  logic [KEY_W-1:0]     e_key;
  logic [3:0]           req_md;
  logic [3:0]           s_md;
  logic [3:0]           e_md;
  logic                 md_ok;
  logic [ENTRY_N-1:0]   cand_s;      // 起址命中（已过 MD / source 过滤）
  logic [ENTRY_N-1:0]   cand_e;      // 止址命中（同上）
  logic                 hit_s;
  logic                 hit_e;
  logic [IDX_W-1:0]     idx_s;
  logic [IDX_W-1:0]     idx_e;
  logic                 perm_ok;
  logic [3:0]           md_t;
  logic [KEY_W-1:0]     prv;    // prev_addr() 结果先落变量（DC 不支持函数调用结果位选 VER-294）
  int                   ent_ix;

  // ---- 地址域查找：自高向低扫，取「最低的、把 key 包住」的 MD -------------
  function automatic logic [3:0] md_lookup(input logic [KEY_W-1:0] key);
    logic [3:0] md;
    md = MD_NONE;
    for (int m = MD_NUM - 1; m >= 0; m--) begin
      if (key < mdcfg_i[m][KEY_W-1:0]) md = m;
    end
    return md;
  endfunction

  // ---- 单一地址的条目地址匹配 ---------------------------------------------
  //   cfg      : 条目 CFG（A 域在 [4:3]）
  //   addr_w   : 条目 ADDR（低 KEY_W 位有效）
  //   prev_w   : 同 MD 前一条目 ADDR（j=0 时由调用方传 0）
  function automatic logic addr_hit(input logic [1:0]       amode,
                                    input logic [KEY_W-1:0] base,
                                    input logic [KEY_W-1:0] prev,
                                    input logic [KEY_W-1:0] key);
    logic [KEY_W-1:0] mask;
    logic [KEY_W-1:0] low;
    // NAPOT：P ^ (P+1) 给出「size-1」掩码，取反后只比较区域外的位
    mask = ~(base ^ (base + 1'b1));
    low  = prev;
    case (amode)
      IOPMP_AMODE_TOR:   addr_hit = (key >= low) && (key < base);
      IOPMP_AMODE_EXACT4K: addr_hit = (key == base);
      IOPMP_AMODE_NAPOT: addr_hit = (((key ^ base) & mask) == '0);
      default:           addr_hit = 1'b0;   // OFF
    endcase
  endfunction

  // 同 MD 前一条目的 ADDR；j=0 → 0（TOR 下界）
  function automatic logic [31:0] prev_addr(input int unsigned i);
    prev_addr = ((i % ENTRY_PER_MD) == 0) ? 32'h0 : ent_addr_i[i-1];
  endfunction

  assign s_key  = start_key_i;
  assign e_key  = end_key_i;
  assign req_md = md_map_i[src_id_i];
  assign s_md   = md_lookup(s_key);
  assign e_md   = md_lookup(e_key);
  assign md_o   = s_md;

  assign md_ok  = (s_md == req_md) && (e_md == req_md) && (s_md != MD_NONE);

  // ---- 候选条目：MD 相符 + source 在 EN 位图内 + 起/止地址命中 -------------
  always_comb begin
    cand_s = '0;
    cand_e = '0;
    for (int m = 0; m < MD_NUM; m++) begin
      md_t = m;
      for (int j = 0; j < ENTRY_PER_MD; j++) begin
        ent_ix = m * ENTRY_PER_MD + j;
        prv = prev_addr(ent_ix);
        if ((md_t == req_md) && (md_t == s_md) && (md_t == e_md) &&
            ent_en_i[ent_ix][src_id_i]) begin
          cand_s[ent_ix] = addr_hit(ent_cfg_i[ent_ix][IOPMP_ECFG_A_LO +: 2],
                                    ent_addr_i[ent_ix][KEY_W-1:0],
                                    prv, s_key);
          cand_e[ent_ix] = addr_hit(ent_cfg_i[ent_ix][IOPMP_ECFG_A_LO +: 2],
                                    ent_addr_i[ent_ix][KEY_W-1:0],
                                    prv, e_key);
        end
      end
    end
  end

  // ---- 优先级：索引小者优先 ------------------------------------------------
  always_comb begin
    hit_s = 1'b0;
    hit_e = 1'b0;
    idx_s = '0;
    idx_e = '0;
    for (int i = ENTRY_N - 1; i >= 0; i--) begin
      if (cand_s[i]) begin
        hit_s = 1'b1;
        idx_s = i[IDX_W-1:0];
      end
      if (cand_e[i]) begin
        hit_e = 1'b1;
        idx_e = i[IDX_W-1:0];
      end
    end
  end

  // ---- 权限：写 → W，取指 → X，其余 → R -----------------------------------
  assign perm_ok = is_write_i ? ent_cfg_i[idx_s][IOPMP_ECFG_W]
                 : is_instr_i ? ent_cfg_i[idx_s][IOPMP_ECFG_X]
                              : ent_cfg_i[idx_s][IOPMP_ECFG_R];

  assign ent_o = idx_s;

  always_comb begin
    if (!enable_i) begin
      allow_o = 1'b1;
      cause_o = IOPMP_CAUSE_NONE;
    end else if (!md_ok) begin
      allow_o = 1'b0;
      cause_o = IOPMP_CAUSE_MD;
    end else if (!hit_s || !hit_e || (idx_s != idx_e)) begin
      allow_o = 1'b0;
      cause_o = IOPMP_CAUSE_NOMATCH;
    end else if (!perm_ok) begin
      allow_o = 1'b0;
      cause_o = IOPMP_CAUSE_PERM;
    end else begin
      allow_o = 1'b1;
      cause_o = IOPMP_CAUSE_NONE;
    end
  end

endmodule
