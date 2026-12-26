// ---------------------------------------------------------------------------
// 本文件由 utils/gen_sram.py 从 rtl/mem/sram_inventory.json 生成，请勿手改。
// 视图: synth（`(* blackbox *)` 端口壳：零存储、零逻辑、无初值块/无 X）
//   端口表与参数表从 rtl/mem/openpif_sram_l1d_data.sv 的 module 头原样截取，逐位一致；
//   面积/`clk→data` 同步读弧由工艺库宏的 Liberty 提供。
//   与 utils/synth/gen_sram_blackbox.py 生成到 logs/synth/sram_blackbox/openpif_sram_l1d_data.sv 的
//   同名壳同源（module 头 + `(* blackbox *)`），区别只有这里模块名带 `_bb` 后缀。
//   重新生成: python3 utils/gen_sram.py      漂移检查: python3 utils/gen_sram.py --check
// 注意: 用 (* blackbox *) 属性；MUST NOT 写 vendor pragma 注释（DC 报 VER-294）。
// ---------------------------------------------------------------------------
(* blackbox *)
module openpif_sram_l1d_data_bb #(
    // 每个读口并行读出的 way 数：必须等于 L1D 的 way 数（L1D 侧显式传 L1D_WAYS）
    parameter int WAY_PAR = 8
) (
    input  logic                       clk_i,
    // 读口 0 / 1（地址不含 way：整组 way 一起读出）
    input  logic                       rd0_en_i,
    input  logic [8:0]      rd0_addr_i,     // {set[6:0], word[1:0]}
    output logic [WAY_PAR*128-1:0]   rd0_data_o,   // way w = [w*128 +: 128]
    output logic [WAY_PAR*28-1:0] rd0_chk_o,    // way w = [w*28 +: 28]
    output logic                       rd0_chk_err_o,
    input  logic                       rd0_chk_err_i,
    input  logic [WAY_PAR*128-1:0]   rd0_bit_flip_i,
    input  logic                       rd1_en_i,
    input  logic [8:0]      rd1_addr_i,
    output logic [WAY_PAR*128-1:0]   rd1_data_o,
    output logic [WAY_PAR*28-1:0] rd1_chk_o,
    output logic                       rd1_chk_err_o,
    input  logic                       rd1_chk_err_i,
    input  logic [WAY_PAR*128-1:0]   rd1_bit_flip_i,
    // 写口（16 B 粒度，地址含 way：只有被选 way 的宏被写）
    input  logic                       wr_en_i,
    input  logic [11:0]                wr_addr_i,      // {set[6:0], way[2:0], word[1:0]}
    input  logic [127:0]         wr_data_i,
    input  logic [15:0]      wr_strb_i,      // 字节写掩码
    input  logic [27:0]       wr_chk_i
);
  // 黑盒：无逻辑/无存储。面积与 clk→data 同步读弧取宏数据（Liberty）。
endmodule
