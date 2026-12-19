// openpif_pmu_evt.sv — PMU 事件汇聚（事件号 → i_evt_pulse 位索引）
//
// 职责
//   把 core_top 里散落的可观测事件源编码成 `i_evt_pulse[63:0]`（bit[n] = 事件号 n
//   本拍发生一次），供 `openpif_csr` 的 mhpmcounter3..10 按 `mhpmevent_n[5:0]` 选择计数。
//   这里**只做编码**，不做计数、不看 mcountinhibit（抑制/写优先/溢出都在 csr 里）。
//
// 事件号
//   0x02–0x28（十进制 2..40）沿用 OpenPif 手册表 15.9 的架构事件号，其中由本 RTL
//   有源的那些见下表；未接的位恒 0（软件选了也只读 0，不会误计数）。
//   0x2B–0x37（十进制 43..55）是**本实现扩展**（表 15.9 中 ≥0x2B 未定义），
//   给"按 stall 码分类的取指停顿 / 队列空 / replay / load-use"这些表里没有的
//   微架构量用独立事件号，避免多个量挤在一个位上丢失信息。见 pmu.md §4.4。
//
//   | 事件号 | 名称 | 来源（core_top 连线） |
//   |--------|------|------------------------|
//   | 0x02 | L1 ICache Miss | `l1i_miss_i`：L1I demand 行请求脉冲（每次 miss 一次） |
//   | 0x03 | I-UTLB Miss | `fe_stall_i==3` 的上升沿（每次 miss 一次） |
//   | 0x06/0x07 | 条件分支预测错 / 条件分支 | `bpu_evt_i`（表 15.9 抽头，见 bpu.md §11） |
//   | 0x08/0x09 | 间接预测错 / 间接分支 | 同上 |
//   | 0x0D | L1 DCache load miss | `lsu_ld_miss_i` |
//   | 0x0F | L1 DCache store miss | `lsu_st_miss_i` |
//   | 0x12 | LSU Other Stall | `lsu_stall_i`（LSU 保守阻塞或 MSHR 满） |
//   | 0x1B | IFU 分支目标预测错 | `bpu_evt_i[27]` |
//   | 0x1C | IFU 预测 taken 的分支数 | `bpu_evt_i[28]` |
//   | 0x22 | Misaligned load/store | `misaligned_i`（AGU 地址非对齐拍） |
//   | 0x26 | LongJump | `bpu_evt_i[38]` |
//   | 0x27 | Stalled Cycles Frontend | `fe_stall_i != 0`（取指流水停拍） |
//   | 0x28 | Stalled Cycles Backend | `iq_nogrant_i`（分区非空但本拍无 grant） |
//   | 0x2B..0x32 | FE stall by code 1..8 | `fe_stall_i == code`（见 frontend.md §10 表） |
//   | 0x33 | IQ Empty | `iq_empty_i`（五个分区全空） |
//   | 0x34 | LSU Replay | `lsu_replay_i`（M1 重放脉冲） |
//   | 0x35 | Load-use stall | `lduse_i`（IQ 里的源生产者是在飞 load 且未就绪） |
//   | 0x36 | Redirect events | `redirect_i`（所有 flush 广播：misp + trap/CSR/sfence/xret） |
//   | 0x37 | Mispredict redirect | `misp_redirect_i`（仅 `SRC_MISP`，架构口径） |
//   | 0x38..0x3E | **扩展**：FE 事件流 | `fe_evt_valid_i`/`fe_evt_id_i`：每 id 一位
//          （1→0x38 icache miss 拍、2→0x39 itlb miss 拍、3→0x3A way 重放拍、
//           5→0x3B loop 命中拍、6→0x3C RVC 拼接、7→0x3D 跨页取指、9→0x3E 前端重定向；I-06）
//
// 时钟 / 复位
//   单时钟；只有 I-UTLB miss 的上升沿检测用了 1 个 4 b 寄存器（`stall_q`），
//   其余全是组合。复位异步低有效（与全树一致）。
//
// 关键不变量
//   - 事件号 0 恒 0（csr 侧 `mhpmevent==0` 本来就不计数，这里也不驱动 bit0）。
//   - 同一拍多个事件各自置位（互不抑制）；同一事件一拍只置一位（软件选同一号
//     的多个计数器同拍各加一，属允许行为）。
//   - `bpu_evt_i` 直通（BPU 自己的事件号已按表 15.9 对齐），本模块不重编号。
//
// @spec-ref spec/ip/pmu.md §4
// @spec-ref spec/design/microarch/bpu.md §11
// @spec-ref spec/design/microarch/frontend.md §10/§11

// 事件号定义在 openpif_pmu_evt_pkg.sv（文件名必须与 package 同名）。
// 来源表见本文件头与 spec/ip/pmu.md §4.4。

module openpif_pmu_evt
  import openpif_pmu_evt_pkg::*;
(
    input  logic        clk_i,
    input  logic        rst_n,

    // ---- 前端 -------------------------------------------------------------
    input  logic        l1i_miss_i,     // L1I demand 行请求（每次 miss 一个脉冲）
    input  logic [3:0]  fe_stall_i,     // frontend.md §10 stall 码（0 = 不停）
    input  logic        misaligned_i,   // AGU 非对齐 load/store
    // frontend.md §11 的 FE 事件流（单拍单事件；core_top 直连 fetch_top 的
    // `pmu_fe_evt_{valid,id}`）。ID 编码见 frontend.md §11 表。
    input  logic        fe_evt_valid_i,
    input  logic [3:0]  fe_evt_id_i,

    // ---- BPU（表 15.9 事件号直通）-----------------------------------------
    input  logic [63:0] bpu_evt_i,

    // ---- LSU --------------------------------------------------------------
    input  logic        lsu_ld_miss_i,
    input  logic        lsu_st_miss_i,
    input  logic        lsu_stall_i,    // 保守阻塞 / MSHR 满
    input  logic        lsu_replay_i,   // M1 重放脉冲

    // ---- 发射 / 重定向 ----------------------------------------------------
    input  logic        iq_empty_i,     // 五个分区全空
    input  logic        iq_nogrant_i,   // 有项但本拍无 grant
    input  logic        lduse_i,        // load-use stall 拍
    input  logic        redirect_i,     // 所有 redirect/flush 事件
    input  logic        misp_redirect_i,// 仅 SRC_MISP（架构误预测）

    output logic [63:0] evt_o
);

  localparam logic [3:0] ST_ITLB_MISS = 4'd3;

  // frontend.md §11 FE 事件 ID（fetch_top 的 `pmu_fe_evt_id_o`）
  localparam logic [3:0] FE_ICACHE_MISS = 4'd1;
  localparam logic [3:0] FE_ITLB_MISS   = 4'd2;
  localparam logic [3:0] FE_WAY_MISPRED = 4'd3;
  localparam logic [3:0] FE_LOOP_HIT    = 4'd5;
  localparam logic [3:0] FE_RVC_STITCH  = 4'd6;
  localparam logic [3:0] FE_PAGE_CROSS  = 4'd7;
  localparam logic [3:0] FE_REDIRECT    = 4'd9;

  logic [3:0] stall_q;
  logic       itlb_miss_rise;

  always_comb begin
    itlb_miss_rise = (fe_stall_i == ST_ITLB_MISS) && (stall_q != ST_ITLB_MISS);
  end

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) stall_q <= 4'd0;
    else        stall_q <= fe_stall_i;
  end

  always_comb begin
    evt_o = '0;
    // BPU 抽头（0x06/0x07/0x08/0x09/0x1B/0x1C/0x26）
    evt_o = bpu_evt_i;

    if (l1i_miss_i)        evt_o[PE_L1I_MISS]        = 1'b1;
    if (itlb_miss_rise)    evt_o[PE_ITLB_MISS]       = 1'b1;
    if (lsu_ld_miss_i)     evt_o[PE_L1D_LD_MISS]     = 1'b1;
    if (lsu_st_miss_i)     evt_o[PE_L1D_ST_MISS]     = 1'b1;
    if (lsu_stall_i)       evt_o[PE_LSU_OTHER_STALL] = 1'b1;
    if (lsu_replay_i)      evt_o[PE_LSU_REPLAY]      = 1'b1;
    if (misaligned_i)      evt_o[PE_MISALIGNED]      = 1'b1;
    if (fe_stall_i != 4'd0) evt_o[PE_STALL_FE]       = 1'b1;
    if (iq_nogrant_i)      evt_o[PE_STALL_BE]        = 1'b1;
    if (iq_empty_i)        evt_o[PE_IQ_EMPTY]        = 1'b1;
    if (lduse_i)           evt_o[PE_LOAD_USE]        = 1'b1;
    if (redirect_i)        evt_o[PE_REDIRECT]        = 1'b1;
    if (misp_redirect_i)   evt_o[PE_MISP_REDIRECT]   = 1'b1;

    // 前端 FE 事件流（I-06）：每个 id 一个独立扩展位，不与 0x02/0x03/0x2B.. 混用
    // （那些位的源是脉冲或 stall 码；混进同一位会让既有事件计数失真）。
    if (fe_evt_valid_i) begin
      case (fe_evt_id_i)
        FE_ICACHE_MISS: evt_o[PE_FE_ICACHE_MISS] = 1'b1;
        FE_ITLB_MISS:   evt_o[PE_FE_ITLB_MISS]   = 1'b1;
        FE_WAY_MISPRED: evt_o[PE_FE_WAY_MISPRED] = 1'b1;
        FE_LOOP_HIT:    evt_o[PE_FE_LOOP_HIT]    = 1'b1;
        FE_RVC_STITCH:  evt_o[PE_FE_RVC_STITCH]  = 1'b1;
        FE_PAGE_CROSS:  evt_o[PE_FE_PAGE_CROSS]  = 1'b1;
        FE_REDIRECT:    evt_o[PE_FE_REDIRECT]    = 1'b1;
        default:        ;   // 0/4/8/10/11：由其它端口承载或不驱动
      endcase
    end

    // 按 stall 码分类的取指停顿拍（码 1..8 → 0x2B..0x32）
    for (int c = 1; c <= 8; c++) begin
      if (fe_stall_i == 4'(c)) evt_o[PE_FE_STALL_CODE0 + (c - 1)] = 1'b1;
    end
  end

endmodule
