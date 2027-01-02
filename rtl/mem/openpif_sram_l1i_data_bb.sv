// ---------------------------------------------------------------------------
// 本文件由 utils/gen_sram.py 从 rtl/mem/sram_inventory.json 生成，请勿手改。
// 视图: synth（`(* blackbox *)` 端口壳：零存储、零逻辑、无初值块/无 X）
//   端口表与参数表从 rtl/mem/openpif_sram_l1i_data.sv 的 module 头原样截取，逐位一致；
//   面积/`clk→data` 同步读弧由工艺库宏的 Liberty 提供。
//   与 utils/synth/gen_sram_blackbox.py 生成到 logs/synth/sram_blackbox/openpif_sram_l1i_data.sv 的
//   同名壳同源（module 头 + `(* blackbox *)`），区别只有这里模块名带 `_bb` 后缀。
//   重新生成: python3 utils/gen_sram.py      漂移检查: python3 utils/gen_sram.py --check
// 注意: 用 (* blackbox *) 属性；MUST NOT 写 vendor pragma 注释（DC 报 VER-294）。
// ---------------------------------------------------------------------------
(* blackbox *)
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
  // 黑盒：无逻辑/无存储。面积与 clk→data 同步读弧取宏数据（Liberty）。
endmodule
