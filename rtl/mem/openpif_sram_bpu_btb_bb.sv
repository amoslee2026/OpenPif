// ---------------------------------------------------------------------------
// 本文件由 utils/gen_sram.py 从 rtl/mem/sram_inventory.json 生成，请勿手改。
// 视图: synth（`(* blackbox *)` 端口壳：零存储、零逻辑、无初值块/无 X）
//   端口表与参数表从 rtl/mem/openpif_sram_bpu_btb.sv 的 module 头原样截取，逐位一致；
//   面积/`clk→data` 同步读弧由工艺库宏的 Liberty 提供。
//   与 utils/synth/gen_sram_blackbox.py 生成到 logs/synth/sram_blackbox/openpif_sram_bpu_btb.sv 的
//   同名壳同源（module 头 + `(* blackbox *)`），区别只有这里模块名带 `_bb` 后缀。
//   重新生成: python3 utils/gen_sram.py      漂移检查: python3 utils/gen_sram.py --check
// 注意: 用 (* blackbox *) 属性；MUST NOT 写 vendor pragma 注释（DC 报 VER-294）。
// ---------------------------------------------------------------------------
(* blackbox *)
module openpif_sram_bpu_btb_bb (
    input  logic                      clk_i,
    // 读口：[bank][way]
    input  logic [3:0]                rd_en_i,
    input  logic [3:0][8:0]           rd_addr_i,      // 组索引 pc[14:6]
    output logic [3:0][1:0][114:0]    rd_data_o,
    // I-310：预寄存组合读出（RDLAT=1 输出寄存器之前的原始读数，读出同拍可见）。
    // 仅供 BTB way_hit 的 F2 预比较消费；其余消费者禁止使用。
    output logic [3:0][1:0][114:0]    rd_data_pre_o,
    input  logic [3:0][1:0][114:0]    bit_flip_i,
    // 写口：[bank][way]
    input  logic [3:0][1:0]           wr_en_i,
    input  logic [3:0][8:0]           wr_addr_i,
    input  logic [3:0][1:0][114:0]    wr_data_i
);
  // 黑盒：无逻辑/无存储。面积与 clk→data 同步读弧取宏数据（Liberty）。
endmodule
