// ---------------------------------------------------------------------------
// 本文件由 utils/gen_sram.py 从 rtl/mem/sram_inventory.json 生成，请勿手改。
// 视图: synth（`(* blackbox *)` 端口壳：零存储、零逻辑、无初值块/无 X）
//   端口表与参数表从 rtl/mem/openpif_sram_bpu_aux_ras_stack.sv 的 module 头原样截取，逐位一致；
//   面积/`clk→data` 同步读弧由工艺库宏的 Liberty 提供。
//   与 utils/synth/gen_sram_blackbox.py 生成到 logs/synth/sram_blackbox/openpif_sram_bpu_aux_ras_stack.sv 的
//   同名壳同源（module 头 + `(* blackbox *)`），区别只有这里模块名带 `_bb` 后缀。
//   重新生成: python3 utils/gen_sram.py      漂移检查: python3 utils/gen_sram.py --check
// 注意: 用 (* blackbox *) 属性；MUST NOT 写 vendor pragma 注释（DC 报 VER-294）。
// ---------------------------------------------------------------------------
(* blackbox *)
module openpif_sram_bpu_aux_ras_stack_bb (
    input  logic                  clk_i,
    // 读口（4）：F1 四块各查栈顶
    input  logic [3:0]            rd_en_i,
    input  logic [3:0][4:0]       rd_addr_i,       // clog2(32) = 5
    output logic [3:0][37:0]      rd_data_o,
    input  logic [3:0][37:0]      bit_flip_i,
    // 正常写口（4）：push / 恢复写
    input  logic [3:0]            wr_en_i,
    input  logic [3:0][4:0]       wr_addr_i,
    input  logic [3:0][37:0]      wr_data_i,
    // 撤销写口（8）：重定向回放被覆盖的旧栈项（restore 拍使用）
    input  logic [7:0]            undo_en_i,
    input  logic [7:0][4:0]       undo_addr_i,
    input  logic [7:0][37:0]      undo_data_i
);
  // 黑盒：无逻辑/无存储。面积与 clk→data 同步读弧取宏数据（Liberty）。
endmodule
