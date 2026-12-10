// @@GENERATED_BANNER@@
// openpif_sram_l1i_data_bb.sv — L1I 数据阵列（4 bank × 1024 项 × 128 bit + parity）
//
// 职责
//   L1I 的 64 KB 数据体：128 set × 8 way × 64 B 行，按 16 B 切成 4 个 bank，
//   每个 bank 是独立的 1R1W 宏（1024 项 × 128 bit）。F3 同拍读 4 个 bank 得 512 bit/拍。
//
// 时钟 / 复位
//   单时钟 `clk_i`；无复位端口——宏契约（spec/ip/sram_list.md §1.1），
//   L1I 内容的清空只走硬件 invalidate / `fence.i`，模型未初始化读为 X。
//
// 固定参数（不开放覆盖，与 rtl/mem/sram_inventory.json 的 L1I_DATA 行一致）
//   NBANK=4、BANK_DEPTH=1024、BANK_W=128、RDLAT=1、MASK_GRAN=8（字节写）、
//   parity 每 32 bit 1 位（CHK_GRAN=32 → 每 bank 4 位）。
//
// 关键不变量
//   I-1 四个 bank 共用一个 10 bit 地址 {way[2:0], set[6:0]}，同拍同址并行；不允许只写部分 bank
//       （refill 在单拍写满 4×16 B，frontend.md §3）。
//   I-2 `rd_en_i=0` 时读数据保持（宏的 Q 保持要求），消费方必须在 F3 之前有效 `rd_en_i`。
//   I-3 写为整行写：`wr_strb_i` 按字节给出，位写使能粒度是字节（模型 MASK_GRAN=8）；
//       parity 在写后按整字重算，部分写不会留下失配的校验位。
//   I-4 `bit_flip_i` 只翻转读出值用于 parity 注入，不改阵列内容。
//
// @spec-ref spec/design/microarch/frontend.md §3（几何/4 bank/parity）
// @spec-ref spec/ip/sram_list.md §2.1 SRAM-02（L1 I-Cache DATA RAM）
// @agent-caution 4 个 bank 的写使能是同一个信号：若未来需要按 bank 单独写（例如单 bank 修补），
//   必须扩展端口并同步 inventory，否则会出现半个 bank 更新、半个保持的静默不一致。

module openpif_sram_l1i_data_bb (
    input  logic                clk_i,
    // 读口（4 bank 共用地址）
    input  logic                rd_en_i,
    input  logic [9:0]          rd_addr_i,        // {way[2:0], set[6:0]}
    output logic [511:0]        rd_data_o,        // 4 × 16 B
    // 写口（fill：单拍写满整行）
    input  logic                wr_en_i,
    input  logic [9:0]          wr_addr_i,
    input  logic [511:0]        wr_data_i,
    input  logic [63:0]         wr_strb_i,        // 4 bank × 16 B
    // parity / 注入钩子（每 bank 4 位，对应 32 bit 粒度）
    output logic [15:0]         chk_rd_o,
    output logic [3:0]          chk_err_o,
    input  logic [3:0]          chk_err_i,
    input  logic [3:0][127:0]   bit_flip_i,
    input  logic [15:0]         chk_wr_i
);

  localparam int NBANK = 4;
  localparam int BANK_W = 128;
  localparam int CHK_W = 4;

  // ---- bank 组：4 个 1R1W 宏并行，地址相同、数据/校验/注入按 bank 切片 -------------
  for (genvar b = 0; b < NBANK; b = b + 1) begin : g_bank
    openpif_sram_bb #(
        .DEPTH    (1024),
        .WIDTH    (128),
        .RD_PORTS (1),
        .WR_PORTS (1),
        .RDLAT    (1),
        .MASK_GRAN(8),
        .CHK_MODE (1),
        .CHK_GRAN (32),
        .EXT_CHK_W(0),
        .WR_BYPASS(1'b0),
        .INIT_ZERO(1'b1)
    ) u_bank (
        .clk_i       (clk_i),
        .rd_en_i     (rd_en_i),
        .rd_addr_i   ({rd_addr_i}),
        .rd_data_o   (rd_data_o[b*BANK_W +: BANK_W]),
        .rd_data_pre_o(),   // 仅 BPU BTB 消费；本阵列有意不引出
        .rd_chk_o    (chk_rd_o[b*CHK_W +: CHK_W]),
        .rd_chk_err_o(chk_err_o[b]),
        .rd_chk_err_i(chk_err_i[b]),
        .rd_flip_i   (bit_flip_i[b]),
        .wr_en_i     (wr_en_i),
        .wr_addr_i   ({wr_addr_i}),
        .wr_data_i   (wr_data_i[b*BANK_W +: BANK_W]),
        .wr_strb_i   (wr_strb_i[b*16 +: 16]),
        .wr_chk_i    (chk_wr_i[b*CHK_W +: CHK_W])
    );
  end

endmodule
