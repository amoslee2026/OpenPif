// @@GENERATED_BANNER@@
// openpif_sram_l2_tag_bb.sv — L2 tag + 状态阵列（2 bank × 8192 项 × {24 bit tag + 8 bit state}）
//
// 职责
//   L2 的目录体：1024 set × 16 way，按 `PA[6]` 分 2 bank（每 bank 512 set × 16 way = 8192 项）。
//   每项含 24 bit tag（PA[39:16]）与 8 bit {state[1:0], dirty, 6'b0} 状态字，
//   分别存放在两个宏：tag RAM 带 7 位 SEC-DED，state RAM 带 5 位 SEC-DED。
//
// 时钟 / 复位
//   单时钟 `clk_i`；无复位端口（spec/ip/sram_list.md §1.1），复位后由 L2 INIT FSM invalidate。
//
// 固定参数（与 sram_inventory.json 的 L2_TAG 行一致）
//   DEPTH=8192/bank、tag WIDTH=24 + 7 bit ECC、state WIDTH=8 + 5 bit ECC、
//   1R1W/bank、RDLAT=2（`L2_TAG_LAT=2`；`L2_TAG_SETUP_FLOP=1` 在 `l2_tag_bank` 内）。
//
// 关键不变量
//   I-1 tag 与 state 必须同拍同址读写：16 路比较在 tag 读出后进行，state 只在 hit way 上使用；
//       两者若不同步（例如 tag 更新而 state 未更新），会出现「命中但状态为 I」的非法组合。
//   I-2 state 编码 `{state[1:0], dirty}`：I/S/E/M 由 `openpif_ciu` 维护，本阵列只存储。
//   I-3 同 bank 的两笔访问必须由 `openpif_l2_arb` 串行化，本 wrapper 不做冲突检测。
//   I-4 `bit_flip_i` 只翻转 tag 读出值（ECC 注入），state 的注入走各自端口的独立掩码。
//
// @spec-ref spec/design/microarch/l2_bus.md §4（TAG RAM 512×16×24 + 7 bit ECC、Dirty RAM 8 bit）
// @spec-ref spec/ip/sram_list.md §2.1 SRAM-05（L2 TAG RAM）/ SRAM-07（L2 DIRTY RAM）
// @agent-caution l2_bus.md §4 对 Dirty RAM 同时写了「5 b ECC」与「仅 dirty 位复制，无 ECC」，
//   本 wrapper 按 SRAM-07 的「8 bit 粒度 + 5 bit ECC」建模；若最终裁决为复制而非 ECC，
//   需把 state RAM 的 CHK_MODE 改为 0 并同步 inventory（端口宽度会变，属接口变更）。

module openpif_sram_l2_tag_bb (
    input  logic               clk_i,
    // 读口（每 bank 一个；tag 与 state 同址同拍）
    input  logic [1:0]         rd_en_i,
    input  logic [1:0][12:0]   rd_addr_i,        // {way[3:0], set[8:0]}
    output logic [1:0][23:0]   rd_tag_o,
    output logic [1:0][6:0]    tag_chk_rd_o,
    output logic [1:0]         tag_chk_err_o,
    input  logic [1:0]         tag_chk_err_i,
    input  logic [1:0][23:0]   tag_bit_flip_i,
    output logic [1:0][7:0]    rd_state_o,
    output logic [1:0][4:0]    state_chk_rd_o,
    output logic [1:0]         state_chk_err_o,
    input  logic [1:0]         state_chk_err_i,
    input  logic [1:0][7:0]    state_bit_flip_i,
    // 写口
    input  logic [1:0]         wr_en_i,
    input  logic [1:0][12:0]   wr_addr_i,
    input  logic [1:0][23:0]   wr_tag_i,
    input  logic [1:0][6:0]    tag_chk_wr_i,
    input  logic [1:0][7:0]    wr_state_i,
    input  logic [1:0][4:0]    state_chk_wr_i
);

  // ---- bank 组：每 bank = tag RAM（24+7 ECC）+ state RAM（8+5 ECC），同址并行 -------
  for (genvar b = 0; b < 2; b = b + 1) begin : g_bank
    // 16 路 tag：24 bit 载荷 + 7 bit SEC-DED
    openpif_sram_bb #(
        .DEPTH    (8192),
        .WIDTH    (24),
        .RD_PORTS (1),
        .WR_PORTS (1),
        .RDLAT    (2),
        .MASK_GRAN(24),
        .CHK_MODE (2),
        .CHK_GRAN (24),
        .EXT_CHK_W(7),
        .WR_BYPASS(1'b0),
        .INIT_ZERO(1'b1)
    ) u_tag (
        .clk_i       (clk_i),
        .rd_en_i     (rd_en_i[b]),
        .rd_addr_i   ({rd_addr_i[b]}),
        .rd_data_o   (rd_tag_o[b]),
        .rd_data_pre_o(),   // 仅 BPU BTB 消费；本阵列有意不引出
        .rd_chk_o    (tag_chk_rd_o[b]),
        .rd_chk_err_o(tag_chk_err_o[b]),
        .rd_chk_err_i(tag_chk_err_i[b]),
        .rd_flip_i   (tag_bit_flip_i[b]),
        .wr_en_i     (wr_en_i[b]),
        .wr_addr_i   ({wr_addr_i[b]}),
        .wr_data_i   (wr_tag_i[b]),
        .wr_strb_i   (1'b1),
        .wr_chk_i    (tag_chk_wr_i[b])
    );

    // 状态字：8 bit 载荷（MESI + dirty + 保留位）+ 5 bit SEC-DED
    openpif_sram_bb #(
        .DEPTH    (8192),
        .WIDTH    (8),
        .RD_PORTS (1),
        .WR_PORTS (1),
        .RDLAT    (2),
        .MASK_GRAN(8),
        .CHK_MODE (2),
        .CHK_GRAN (8),
        .EXT_CHK_W(5),
        .WR_BYPASS(1'b0),
        .INIT_ZERO(1'b1)
    ) u_state (
        .clk_i       (clk_i),
        .rd_en_i     (rd_en_i[b]),
        .rd_addr_i   ({rd_addr_i[b]}),
        .rd_data_o   (rd_state_o[b]),
        .rd_data_pre_o(),   // 仅 BPU BTB 消费；本阵列有意不引出
        .rd_chk_o    (state_chk_rd_o[b]),
        .rd_chk_err_o(state_chk_err_o[b]),
        .rd_chk_err_i(state_chk_err_i[b]),
        .rd_flip_i   (state_bit_flip_i[b]),
        .wr_en_i     (wr_en_i[b]),
        .wr_addr_i   ({wr_addr_i[b]}),
        .wr_data_i   (wr_state_i[b]),
        .wr_strb_i   (1'b1),
        .wr_chk_i    (state_chk_wr_i[b])
    );
  end

endmodule
