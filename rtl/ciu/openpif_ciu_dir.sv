// openpif_ciu_dir.sv — CIU 目录阵列（snoop filter：行状态 + 共享者位图）
//
// 职责
//   1) 组合查表：给定行地址，返回命中 way、状态（I/S/M）、共享者位图；
//   2) 置换候选：同 set 的首个 invalid way，否则 round-robin 指针（不实现 LRU：
//      目录是过滤器，淘汰代价只是"多一次探针+写回"，见 `spec/ip/ace.md` §4.3）；
//   3) 单写口（FSM 串行化）：分配/升级/清行。写口一拍完成，下一拍可见。
//
// 关键不变量
//   I-1 目录是 **snoop filter**，不是一致性真相源：真相源是各 L1D + 共享 L2。
//       漏记会造成漏探针（禁止）；多记只造成多余探针（允许）——因此 WB 不反标
//       目录（`openpif_ciu_top` 论证），L1D 静默驱逐 clean 行同样安全。
//   I-2 一行最多一个 way 命中（tag 唯一性由 FSM 保证：分配前先淘汰同地址旧项）。
//   I-3 S 态 ⇒ 所有 sharer 的副本都是 clean；M 态 ⇒ 恰一个 sharer 且可能为脏。
//       这条由"任何 store 必须先经 OWN 授予"维持（见 ace.md §4.4）。
//   I-4 异步复位低有效（与全树复位风格一致）；FSM 在复位期间不发起查表，
//       见 openpif_ciu_top 的 rst 门。
//
// @spec-ref spec/ip/ace.md §4.2（结构/容量/替换/溢出）
// @spec-ref spec/design/ace_if.md §3（目录端口）
module openpif_ciu_dir
  import openpif_params_pkg::*;
  import openpif_ciu_pkg::*;
#(
    parameter int HART_N = CIU_HART_N,
    parameter int SETS   = CIU_DIR_SETS,
    parameter int WAYS   = CIU_DIR_WAYS,
    parameter int WAY_W  = (WAYS > 1) ? $clog2(WAYS) : 1
) (
    input  logic                  clk_i,
    input  logic                  rst_n_i,
    // ---- 查表（组合；地址寄存由调用方负责）-------------------------------
    input  logic [PA_W-1:0]       lk_addr_i,
    output logic                  lk_hit_o,
    output logic [WAY_W-1:0]      lk_way_o,
    output logic [1:0]            lk_state_o,
    output logic [HART_N-1:0]     lk_sharers_o,
    // ---- 置换候选（与查表同 set）-----------------------------------------
    output logic [WAY_W-1:0]      victim_way_o,
    output logic                  victim_valid_o,
    output logic [1:0]            victim_state_o,
    output logic [HART_N-1:0]     victim_sharers_o,
    output logic [PA_W-1:0]       victim_addr_o,
    // ---- 写口（FSM 串行化；wr_en 一拍）-----------------------------------
    input  logic                  wr_en_i,
    input  logic [PA_W-1:0]       wr_addr_i,
    input  logic [WAY_W-1:0]      wr_way_i,
    input  logic                  wr_valid_i,
    input  logic [1:0]            wr_state_i,
    input  logic [HART_N-1:0]     wr_sharers_i
);

  localparam int SET_W = (SETS > 1) ? $clog2(SETS) : 1;
  localparam int TAG_W = PA_W - SET_W - 6;

  logic                ent_valid_q   [SETS][WAYS];
  logic [TAG_W-1:0]    ent_tag_q     [SETS][WAYS];
  logic [1:0]          ent_state_q   [SETS][WAYS];
  logic [HART_N-1:0]   ent_sharers_q [SETS][WAYS];
  logic [WAY_W-1:0]    rr_q           [SETS];

  logic [SET_W-1:0] lk_set;
  logic [TAG_W-1:0] lk_tag;
  logic [SET_W-1:0] wr_set;
  logic [TAG_W-1:0] wr_tag;

  assign lk_set = lk_addr_i[SET_W+5:6];
  assign lk_tag = lk_addr_i[PA_W-1:SET_W+6];
  assign wr_set = wr_addr_i[SET_W+5:6];
  assign wr_tag = wr_addr_i[PA_W-1:SET_W+6];

  // 行内低 6 bit 按行对齐口径不使用（调用方传行基址）。
  logic unused_line_off;
  assign unused_line_off = &{1'b0, lk_addr_i[5:0], wr_addr_i[5:0]};

  // ---- 组合查表 + 置换候选 ------------------------------------------------
  always_comb begin
    lk_hit_o        = 1'b0;
    lk_way_o        = '0;
    lk_state_o      = 2'(CIU_ST_I);
    lk_sharers_o    = '0;
    victim_way_o    = rr_q[lk_set];
    victim_valid_o  = ent_valid_q[lk_set][rr_q[lk_set]];
    victim_state_o  = ent_state_q[lk_set][rr_q[lk_set]];
    victim_sharers_o= ent_sharers_q[lk_set][rr_q[lk_set]];
    victim_addr_o   = {ent_tag_q[lk_set][rr_q[lk_set]], lk_set, 6'd0};
    for (int w = WAYS - 1; w >= 0; w--) begin
      if (ent_valid_q[lk_set][w] && (ent_tag_q[lk_set][w] == lk_tag)) begin
        lk_hit_o     = 1'b1;
        lk_way_o     = WAY_W'(w);
        lk_state_o   = ent_state_q[lk_set][w];
        lk_sharers_o = ent_sharers_q[lk_set][w];
      end
    end
  end

  // ---- 写口 + 轮转指针 ----------------------------------------------------
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      for (int s = 0; s < SETS; s++) begin
        rr_q[s] <= '0;
        for (int w = 0; w < WAYS; w++) begin
          ent_valid_q[s][w]   <= 1'b0;
          ent_tag_q[s][w]     <= '0;
          ent_state_q[s][w]   <= 2'(CIU_ST_I);
          ent_sharers_q[s][w] <= '0;
        end
      end
    end else if (wr_en_i) begin
      ent_valid_q[wr_set][wr_way_i]   <= wr_valid_i;
      ent_tag_q[wr_set][wr_way_i]     <= wr_tag;
      ent_state_q[wr_set][wr_way_i]   <= wr_state_i;
      ent_sharers_q[wr_set][wr_way_i] <= wr_valid_i ? wr_sharers_i : '0;
      rr_q[wr_set] <= (wr_way_i == WAY_W'(WAYS - 1)) ? '0
                                                    : (wr_way_i + WAY_W'(1));
    end
  end

endmodule
