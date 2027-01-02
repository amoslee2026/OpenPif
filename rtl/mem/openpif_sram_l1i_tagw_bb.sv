// ---------------------------------------------------------------------------
// 本文件由 utils/gen_sram.py 从 rtl/mem/sram_inventory.json 生成，请勿手改。
// 视图: synth（`(* blackbox *)` 端口壳：零存储、零逻辑、无初值块/无 X）
//   端口表与参数表从 rtl/mem/openpif_sram_l1i_tagw.sv 的 module 头原样截取，逐位一致；
//   面积/`clk→data` 同步读弧由工艺库宏的 Liberty 提供。
//   与 utils/synth/gen_sram_blackbox.py 生成到 logs/synth/sram_blackbox/openpif_sram_l1i_tagw.sv 的
//   同名壳同源（module 头 + `(* blackbox *)`），区别只有这里模块名带 `_bb` 后缀。
//   重新生成: python3 utils/gen_sram.py      漂移检查: python3 utils/gen_sram.py --check
// 注意: 用 (* blackbox *) 属性；MUST NOT 写 vendor pragma 注释（DC 报 VER-294）。
// ---------------------------------------------------------------------------
(* blackbox *)
module openpif_sram_l1i_tagw_bb (
    input  logic         clk_i,
    // 读口：单 set 读口，两个宏同址同拍
    input  logic         rd_en_i,
    input  logic [6:0]   rd_addr_i,        // set[6:0]
    output logic [231:0] rd_data_o,        // 8 × {parity, valid, tag[26:0]}
    output logic [7:0]   rd_chk_o,         // 每 way 存储的偶校验位
    output logic [7:0]   rd_par_err_o,     // 每 way 读出数据的校验失配
    input  logic [223:0] bit_flip_i,       // 注入钩子：8 × 28 bit 载荷翻转
    // 写口：fill / invalidate 只覆盖一个 way lane
    input  logic         wr_en_i,
    input  logic [6:0]   wr_addr_i,        // set[6:0]
    input  logic [2:0]   wr_way_i,         // way[2:0]
    input  logic [27:0]  wr_data_i,        // {tag[26:0], valid}
    input  logic         wr_strb_i         // 1 = 覆盖目标 lane
);
  // 黑盒：无逻辑/无存储。面积与 clk→data 同步读弧取宏数据（Liberty）。
endmodule
